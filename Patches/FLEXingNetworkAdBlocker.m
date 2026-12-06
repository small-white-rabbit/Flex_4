//
//  FLEXingNetworkAdBlocker.m
//  FlexPatch — 网络层广告拦截 + WKWebView 内 H5 广告隐藏
//
//  针对「内容页底部 WKCompositingView 广告」：
//  WKCompositingView 以下是 WebCore 渲染的 DOM，不是 UIView，FLEX 视图选择器与
//  原生视图树都钻不进去，L2/L3 动作物理上无效。这里用「用户在广告上点选的坐标」
//  做 document.elementFromPoint，拿到真实元素并只写回 CSS 隐藏选择器。
//
//  安全红线：探测结果绝不进入域名拦截列表。域名拦截只认内置高置信列表，以及
//  用户在规则里手动填写的 adFilterKeys（不经过探测自动写入）。
//

#import "FLEXingNetworkAdBlocker.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <WebKit/WebKit.h>
#import "FLEXingRuleStore.h"
#import "FLEXingRuleModel.h"

static NSString * const kFLEXingAdBlockHandledKey = @"FLEXingAdBlockHandled";
/// 旧版探测把选择器藏在 NSUserDefaults 里（规则库看不到），现已废弃，仅用于一次性清理。
static NSString * const kLegacyCustomSelectorsKey = @"FLEXingAdBlockCustomSelectors";
/// 旧版探测写入的域名关键词（现已废弃，仅用于一次性清理）。
static NSString * const kLegacyCustomHostsKey = @"FLEXingAdBlockCustomHosts";
/// V2：上一轮清理只摘了域名、没停用探测自动建/启用的域名规则；
/// 换 key 保证升级到本版时一定再跑一次，把那条规则也停掉。
static NSString * const kLegacyProbeCleanupKey = @"FLEXingAdProbeCleanupV2Done";

// 高置信广告域名：命中即中断请求。刻意保持保守，避免误伤正常业务接口。
// 注意：WKWebView 的子资源请求走独立网络进程，NSURLProtocol 覆盖不到；
// 这部分主要作用于 App 自身的 NSURLSession / NSURLConnection / UIWebView。
// WKWebView 内的广告靠下面的 CSS 注入（display:none => 不可见且不可触控）。
static NSArray<NSString *> *FLEXingDefaultAdHostKeywords(void) {
    static NSArray *list;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        list = @[
            @"doubleclick.net", @"googlesyndication.com", @"googleadservices.com",
            @"adservice.google.com", @"gdt.qq.com", @"pgdt.gtimg.cn", @"gdtimg.com",
            @"pangolin-sdk-toutiao.com", @"pglstatp-toutiao.com", @"csjplatform.com",
            @"mobads.baidu.com", @"mobads-logs.baidu.com", @"tanx.com",
            @"alimama.com", @"mmstat.com", @"sigmob.cn", @"mintegral.com",
            @"pangle.io", @"applovin.com", @"chartboost.com", @"inmobi.com",
            @"vungle.com", @"mopub.com", @"unityads.unity3d.com",
            @"pos.baidu.com", @"cpro.baidu.com", @"union.baidu.com",
            @"ad.toutiao.com", @"admaster.com.cn", @"miaozhen.com", @"ipinyou.com"
        ];
    });
    return list;
}

static NSLock *FLEXingAdBlockLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSArray<NSString *> *gFLEXingAdHostKeywords;
static BOOL gFLEXingAdBlockEnabled = NO;
/// WKWebView CSS 注入开关与选择器：唯一权威来源是规则库里的 HideWebAd 规则，
/// 由 FLEXingRuleInstaller 在每次 reloadRules 时传进来。
static NSArray<NSString *> *gFLEXingWebAdSelectors;
static BOOL gFLEXingH5InjectionEnabled = NO;
/// 本次进程内需要忽略的旧探测域名：即使规则文件还没刷新，也绝不拿它们拦请求。
static NSMutableSet<NSString *> *gLegacyBadHosts;

/// 旧版「探测网页广告」有两个遗留问题，升级后一次性清理：
///  ① 把页面里所有第三方域名（含 App 自己的 API/CDN）写进 customHosts / adFilterKeys，
///     NSURLProtocol 拦掉后 App 闪退；
///  ② 探测后自动创建并启用 action=16 域名拦截规则，导致「还是会自动域名拦截」。
/// 清理动作：移除污染域名、停用由探测自动创建的域名规则、丢弃 NSUserDefaults 里
/// 看不见的选择器缓存（新实现以规则库为唯一权威）。用户手动填的其它关键词保留。
static void FLEXingCleanupLegacyProbeHostsIfNeeded(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud boolForKey:kLegacyProbeCleanupKey]) return;
    NSArray *legacy = [ud arrayForKey:kLegacyCustomHostsKey];
    NSMutableSet<NSString *> *bad = [NSMutableSet set];
    for (id h in (legacy ?: @[])) {
        if ([h isKindOfClass:NSString.class] && ((NSString *)h).length > 0) {
            [bad addObject:[(NSString *)h lowercaseString]];
        }
    }
    if (bad.count > 0) gLegacyBadHosts = [bad mutableCopy];

    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    NSArray<FLEXingRule *> *rules = [store allLocalRules];
    NSMutableArray<FLEXingRule *> *updated = [NSMutableArray arrayWithArray:rules];
    BOOL changed = NO;
    for (NSUInteger i = 0; i < rules.count; i++) {
        FLEXingRule *rule = rules[i];
        if (rule.action != FLEXingRuleActionBlockAdHosts) continue;
        BOOL thisChanged = NO;
        NSMutableArray<NSString *> *keys = [NSMutableArray array];
        for (NSString *part in [rule.adFilterKeys componentsSeparatedByString:@","]) {
            NSString *t = [part stringByTrimmingCharactersInSet:
                           NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (t.length == 0) continue;
            if ([bad containsObject:[t lowercaseString]]) { thisChanged = YES; continue; }
            [keys addObject:t];
        }
        // 两版探测自动建/启用的规则各带一种 note；用户手动开的规则不带，别误伤。
        BOOL autoCreatedByProbe =
            [rule.note containsString:@"由「探测网页广告」自动生成/更新"] ||
            [rule.note containsString:@"由网页广告探测自动创建"];
        if (!thisChanged && !(autoCreatedByProbe && rule.enabled)) continue;
        FLEXingRule *copy = [rule copy];
        copy.adFilterKeys = keys.count > 0 ? [keys componentsJoinedByString:@", "] : nil;
        if (autoCreatedByProbe) copy.enabled = NO;
        [updated replaceObjectAtIndex:i withObject:copy];
        changed = YES;
    }
    if (changed) [store saveLocalRules:updated error:nil];

    [ud removeObjectForKey:kLegacyCustomHostsKey];
    [ud removeObjectForKey:kLegacyCustomSelectorsKey];
    [ud setBool:YES forKey:kLegacyProbeCleanupKey];
    [ud synchronize];
}

// ─── NSURLProtocol：按域名拦截主进程请求 ─────────────────────────────────────

@interface FLEXingAdBlockURLProtocol : NSURLProtocol
@end

@implementation FLEXingAdBlockURLProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if (!gFLEXingAdBlockEnabled) return NO;
    if ([NSURLProtocol propertyForKey:kFLEXingAdBlockHandledKey inRequest:request]) return NO;

    NSString *host = request.URL.host.lowercaseString;
    NSString *url = request.URL.absoluteString.lowercaseString;
    if (host.length == 0 && url.length == 0) return NO;

    NSArray<NSString *> *keywords;
    [FLEXingAdBlockLock() lock];
    keywords = gFLEXingAdHostKeywords;
    [FLEXingAdBlockLock() unlock];

    for (NSString *keyword in keywords) {
        if (host.length > 0 && [host rangeOfString:keyword].location != NSNotFound) return YES;
        if (url.length > 0 && [url rangeOfString:keyword].location != NSNotFound) return YES;
    }
    return NO;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain
                                         code:NSURLErrorCancelled
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    @"FLEXing: ad request blocked"}];
    [self.client URLProtocol:self didFailWithError:error];
}

- (void)stopLoading {
}

@end

// ─── 自定义精确选择器（DOM 探针结果持久化） ───────────────────────────────────

/// 选择器来自规则库（HideWebAd 规则），不是 NSUserDefaults 缓存。
static NSArray<NSString *> *FLEXingWebAdSelectorList(void) {
    NSArray *list;
    [FLEXingAdBlockLock() lock];
    list = gFLEXingWebAdSelectors ?: @[];
    [FLEXingAdBlockLock() unlock];
    return list;
}

/// 生成注入脚本的前缀：把规则里的精确选择器作为 JS 变量 EXTRA 带进去。
/// 选择器里可能出现的单引号/换行会剔除，避免破坏 JS 字符串字面量。
static NSString *FLEXingCustomSelectorsJS(void) {
    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    for (NSString *raw in FLEXingWebAdSelectorList()) {
        if (![raw isKindOfClass:NSString.class]) continue;
        NSString *s = [[raw stringByReplacingOccurrencesOfString:@"'" withString:@""]
                          stringByReplacingOccurrencesOfString:@"\n" withString:@""];
        s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@""];
        if (s.length > 0 && s.length < 200 && clean.count < 30) [clean addObject:s];
    }
    if (clean.count == 0) return @"var EXTRA='';";
    NSString *joined = [clean componentsJoinedByString:@","];
    return [@"var EXTRA='" stringByAppendingString:[joined stringByAppendingString:@"';"]];
}

/// 隐藏脚本本体。全部字符串用单引号、CSS 属性选择器值用无引号 ident，
/// 避免 ObjC 字符串里出现大量转义。
///  · style() 每次覆盖 textContent：探测到新选择器后重新执行即可生效；
///  · MutationObserver 只注册一次并节流，覆盖「滚动到底部才插入」的广告；
///  · CSS 变化才写 DOM，避免 observer 自触发死循环。
static NSString *FLEXingAdBlockBaseScript(void) {
    return @"(function(){"
           @"try{"
           @"var SEL='[id^=ad-],[id^=ad_],[id*=_ad_],"
           @"[class^=ad-],[class^=ad_],[class*=advert],[class*=sponsor],[class*=promotion],"
           @"[data-ad],[data-adid],[data-ad-type],[data-ad-slot],"
           @"iframe[src*=doubleclick],iframe[src*=googlesyndication],"
           @"iframe[src*=gdt],iframe[src*=pangolin]';"
           @"var EX=(typeof EXTRA==='string')?EXTRA:'';"
           @"var CSS=SEL+(EX.length>0?','+EX:'')+'{display:none !important;"
           @"visibility:hidden !important;height:0 !important;min-height:0 !important;"
           @"margin:0 !important;padding:0 !important;overflow:hidden !important;"
           @"pointer-events:none !important;}';"
           @"var W=/ad|advert|sponsor|promot|guanggao|banner/i;"
           @"function style(){"
           @"var s=document.getElementById('__flexing_adblock_style__');"
           @"if(!s){s=document.createElement('style');s.id='__flexing_adblock_style__';"
           @"s.type='text/css';(document.head||document.documentElement).appendChild(s)}"
           @"if(s.textContent!==CSS)s.textContent=CSS;"
           @"}"
           @"function fixed(){"
           @"if(!document.body)return;"
           @"var c=document.body.querySelectorAll('[id],[class],[data-ad],[data-adid]');"
           @"var n=c.length>600?600:c.length;"
           @"for(var i=0;i<n;i++){"
           @"var e=c[i];var m=(e.id||'')+' '+(typeof e.className==='string'?e.className:'');"
           @"if(!W.test(m))continue;"
           @"var cs;try{cs=window.getComputedStyle(e)}catch(x){continue}"
           @"if(cs&&(cs.position==='fixed'||cs.position==='sticky'))"
           @"e.style.setProperty('display','none','important');"
           @"}"
           @"}"
           @"function sweep(){style();fixed()}"
           @"sweep();"
           @"if(!window.__flexingAdBlockV2__){"
           @"window.__flexingAdBlockV2__=1;"
           @"if(document.readyState==='loading')"
           @"document.addEventListener('DOMContentLoaded',sweep,{once:true});"
           @"window.addEventListener('load',sweep,{once:true});"
           @"}"
           @"if(!window.__flexingAdBlockObserver__){"
           @"try{"
           @"var pending=false;"
           @"var mo=new MutationObserver(function(){"
           @"if(pending)return;pending=true;"
           @"setTimeout(function(){pending=false;sweep()},250);"
           @"});"
           @"mo.observe(document.documentElement||document.body,{childList:true,subtree:true});"
           @"window.__flexingAdBlockObserver__=mo;"
           @"}catch(e){}"
           @"}"
           @"}catch(e){}"
           @"})();";
}

static NSString *FLEXingAdBlockScriptSource(void) {
    return [FLEXingCustomSelectorsJS() stringByAppendingString:FLEXingAdBlockBaseScript()];
}

/// 坐标命中探针：对用户在屏幕上点选的位置执行 document.elementFromPoint，
/// 返回命中元素与最多 4 层祖先的精确 CSS 选择器、rect、outerHTML 片段。
/// 只做读取，不修改 DOM，不收集域名。x/y 由 ObjC 以数字注入，无字符串拼接风险。
static NSString *FLEXingAdProbeScriptSource(CGFloat x, CGFloat y) {
    return [NSString stringWithFormat:
        @"(function(){"
        @"try{"
        @"var e=document.elementFromPoint(%.1f,%.1f);"
        @"if(!e||e.nodeType!==1)return {candidates:[],error:'该坐标没有命中网页元素'};"
        @"function clean(s){var r='';for(var i=0;i<s.length;i++){var c=s.charAt(i);"
        @"if((c>='a'&&c<='z')||(c>='A'&&c<='Z')||(c>='0'&&c<='9')||c==='-'||c==='_')r+=c}"
        @"return r}"
        @"function path(el){"
        @"if(!el||el.nodeType!==1)return '';"
        @"if(el.id){var id=clean(el.id);if(id)return '#'+id}"
        @"var parts=[],node=el;"
        @"for(var d=0;d<4&&node&&node.nodeType===1;d++){"
        @"var seg=node.tagName.toLowerCase();"
        @"var cn=(typeof node.className==='string'?node.className:'').trim().split(/\\s+/);"
        @"for(var i=0;i<cn.length&&i<2;i++){var c=clean(cn[i]);if(c)seg+='.'+c}"
        @"if(node.parentElement){var p=node.parentElement,same=0,idx=0;"
        @"for(var j=0;j<p.children.length;j++){"
        @"if(p.children[j].tagName===node.tagName){same++;if(p.children[j]===node)idx=same}}"
        @"if(same>1&&idx>0)seg+=':nth-of-type('+idx+')'}"
        @"parts.unshift(seg);"
        @"if(node.id){var nid=clean(node.id);if(nid){parts[0]='#'+nid;break}}"
        @"node=node.parentElement;"
        @"if(node&&(node===document.body||node===document.documentElement))break}"
        @"return parts.join(' ')}"
        @"var out=[],cur=e;"
        @"for(var k=0;k<4&&cur&&cur.nodeType===1;k++){"
        @"var r=cur.getBoundingClientRect();"
        @"if(r.width>=20&&r.height>=10){"
        @"var cs;try{cs=window.getComputedStyle(cur)}catch(x){}"
        @"out.push({selector:path(cur),tag:cur.tagName.toLowerCase(),"
        @"id:cur.id||'',cls:(typeof cur.className==='string'?cur.className:'').slice(0,80),"
        @"rect:{x:Math.round(r.left),y:Math.round(r.top),"
        @"w:Math.round(r.width),h:Math.round(r.height)},"
        @"position:cs?cs.position:'',zIndex:cs?cs.zIndex:'',"
        @"html:(cur.outerHTML||'').slice(0,160)})} cur=cur.parentElement}"
        @"return {candidates:out,url:(location.href||'').slice(0,200)}"
        @"}catch(err){return {error:String(err),candidates:[]}}"
        @"})();", x, y];
}

// ─── 视图树里找「在屏」WKWebView ─────────────────────────────────────────────

static void FLEXingCollectWebViews(UIView *view, CGRect screen, NSMutableArray *out) {
    if (!view || view.hidden || view.alpha <= 0.01 || out.count >= 8) return;
    if ([view isKindOfClass:WKWebView.class]) {
        CGRect r = [view convertRect:view.bounds toView:nil];
        if (r.size.width >= 44 && r.size.height >= 44 && CGRectIntersectsRect(r, screen)) {
            [out addObject:view];
        }
        return; // WKWebView 内部不再向下遍历（WKCompositingView 没有可用信息）
    }
    for (UIView *sub in view.subviews) FLEXingCollectWebViews(sub, screen, out);
}

static NSArray<WKWebView *> *FLEXingVisibleWebViews(void) {
    NSMutableArray *out = [NSMutableArray array];
    CGRect screen = UIScreen.mainScreen.bounds;
    @try {
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            if (window.hidden || window.alpha <= 0.01) continue;
            FLEXingCollectWebViews(window, screen, out);
        }
    } @catch (NSException *exception) { }
    return out;
}

// ─── WKWebView 注入与 hook ───────────────────────────────────────────────────

static IMP gFLEXingOrigInitWithFrameConfiguration = NULL;
static IMP gFLEXingOrigWKLoadRequest = NULL;
static IMP gFLEXingOrigWKLoadHTMLString = NULL;
static IMP gFLEXingOrigWKLoadFileURL = NULL;
static const void *kFLEXingWebViewInjectedKey = &kFLEXingWebViewInjectedKey;
static const void *kFLEXingConfigInjectedKey = &kFLEXingConfigInjectedKey;

/// 关键修复：在 WKWebView 初始化「之前」把 userScript 加进 configuration。
/// WKWebView 创建时会 copy configuration，之后再对 webView.configuration
/// addUserScript 对已加载/即将加载的文档往往已经太晚，这正是旧实现无效的根因。
static void FLEXingInjectUserScriptsIntoConfiguration(WKWebViewConfiguration *config) {
    if (!config) return;
    if (objc_getAssociatedObject(config, kFLEXingConfigInjectedKey)) return;
    objc_setAssociatedObject(config, kFLEXingConfigInjectedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    WKUserContentController *controller = config.userContentController;
    if (!controller) {
        controller = [WKUserContentController new];
        config.userContentController = controller;
    }
    WKUserScript *script = [[WKUserScript alloc]
        initWithSource:FLEXingAdBlockScriptSource()
         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
      forMainFrameOnly:NO];
    [controller addUserScript:script];
}

/// 对已经存在的 WKWebView 补注入（配置阶段没 hook 到、或自定义选择器刚更新）。
/// 持久化脚本仍 add 一次；每次都 evaluateJavaScript 最新脚本，保证 EXTRA 立即生效。
static void FLEXingPrepareWebView(WKWebView *webView) {
    if (!webView || !gFLEXingH5InjectionEnabled) return;
    if (!objc_getAssociatedObject(webView, kFLEXingWebViewInjectedKey)) {
        objc_setAssociatedObject(webView, kFLEXingWebViewInjectedKey, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        WKUserContentController *controller = webView.configuration.userContentController;
        if (controller) {
            WKUserScript *script = [[WKUserScript alloc]
                initWithSource:FLEXingAdBlockScriptSource()
                 injectionTime:WKUserScriptInjectionTimeAtDocumentStart
              forMainFrameOnly:NO];
            [controller addUserScript:script];
        }
    }
    @try {
        [webView evaluateJavaScript:FLEXingAdBlockScriptSource() completionHandler:nil];
    } @catch (NSException *exception) { }
}

static BOOL FLEXingSwizzleWKMethod(SEL selector, id block, IMP *outOriginal) {
    Class cls = NSClassFromString(@"WKWebView");
    if (!cls) return NO;
    if (*outOriginal != NULL) return YES; // 已 hook，可重入
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    IMP original = method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(block);
    if (!replacement) return NO;
    *outOriginal = original;
    method_setImplementation(method, replacement);
    return YES;
}

/// 可重试安装：constructor 阶段 WebKit 可能尚未加载，NSClassFromString 返回 nil，
/// dispatch_once 会把这次失败「固化」。改为按 IMP 指针记录成功状态，每次调用重试未完成的。
static void FLEXingInstallWKWebViewHookIfNeeded(void) {
    if (NSClassFromString(@"WKWebView") == Nil) return;

    // ① 初始化前注入：最可靠的时机
        FLEXingSwizzleWKMethod(@selector(initWithFrame:configuration:),
            ^id(id self, CGRect frame, WKWebViewConfiguration *configuration) {
                WKWebViewConfiguration *config = configuration ?: [WKWebViewConfiguration new];
                if (gFLEXingH5InjectionEnabled) FLEXingInjectUserScriptsIntoConfiguration(config);
                if (gFLEXingOrigInitWithFrameConfiguration) {
                    return ((id (*)(id, SEL, CGRect, id))gFLEXingOrigInitWithFrameConfiguration)(
                        self, @selector(initWithFrame:configuration:), frame, config);
                }
                return self;
            }, &gFLEXingOrigInitWithFrameConfiguration);

        // ② 三个加载入口兜底：覆盖配置 hook 未命中的 WebView，并立即注入当前文档
        FLEXingSwizzleWKMethod(@selector(loadRequest:),
            ^id(WKWebView *webView, NSURLRequest *request) {
                FLEXingPrepareWebView(webView);
                if (gFLEXingOrigWKLoadRequest) {
                    return ((id (*)(id, SEL, id))gFLEXingOrigWKLoadRequest)(
                        webView, @selector(loadRequest:), request);
                }
                return nil;
            }, &gFLEXingOrigWKLoadRequest);

        FLEXingSwizzleWKMethod(@selector(loadHTMLString:baseURL:),
            ^id(WKWebView *webView, NSString *string, NSURL *baseURL) {
                FLEXingPrepareWebView(webView);
                if (gFLEXingOrigWKLoadHTMLString) {
                    return ((id (*)(id, SEL, id, id))gFLEXingOrigWKLoadHTMLString)(
                        webView, @selector(loadHTMLString:baseURL:), string, baseURL);
                }
                return nil;
            }, &gFLEXingOrigWKLoadHTMLString);

        FLEXingSwizzleWKMethod(@selector(loadFileURL:allowingReadAccessToURL:),
            ^id(WKWebView *webView, NSURL *URL, NSURL *readAccessURL) {
                FLEXingPrepareWebView(webView);
                if (gFLEXingOrigWKLoadFileURL) {
                    return ((id (*)(id, SEL, id, id))gFLEXingOrigWKLoadFileURL)(
                        webView, @selector(loadFileURL:allowingReadAccessToURL:), URL, readAccessURL);
                }
                return nil;
            }, &gFLEXingOrigWKLoadFileURL);
}

@implementation FLEXingNetworkAdBlocker

+ (void)initialize {
    if (self == FLEXingNetworkAdBlocker.class) FLEXingCleanupLegacyProbeHostsIfNeeded();
}

+ (NSArray<NSString *> *)defaultHostKeywords {
    return FLEXingDefaultAdHostKeywords();
}

+ (BOOL)isEnabled {
    return gFLEXingAdBlockEnabled;
}

+ (NSArray<NSString *> *)webAdSelectors {
    return FLEXingWebAdSelectorList();
}

+ (BOOL)isWebAdInjectionEnabled {
    return gFLEXingH5InjectionEnabled;
}

/// 开关 A：NSURLProtocol 域名拦截。只由「手动创建并启用的 BlockAdHosts 规则」驱动，
/// 探测与网页广告隐藏规则永远不会打开它，也不会碰 WKWebView 注入。
+ (void)setEnabled:(BOOL)enabled hostKeywords:(NSArray<NSString *> *)keywords {
    // 架构保险：即使某一轮 installer 拿的是旧 snapshot（历史规则还没被清理），
    // 只要规则库里当前没有启用中的 BlockAdHosts 规则，就绝不开拦截。
    if (enabled) {
        BOOL hasEnabledRule = NO;
        NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
        for (FLEXingRule *r in [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID]) {
            if (r.enabled && r.action == FLEXingRuleActionBlockAdHosts) { hasEnabledRule = YES; break; }
        }
        if (!hasEnabledRule) enabled = NO;
    }
    NSArray<NSString *> *effective = keywords.count > 0
        ? [keywords copy] : FLEXingDefaultAdHostKeywords();
    // 同一启动里规则文件可能还是旧的，这里再按旧探测域名黑名单过滤一次。
    if (gLegacyBadHosts.count > 0 && effective.count > 0) {
        NSMutableArray<NSString *> *safe = [NSMutableArray array];
        for (NSString *keyword in effective) {
            if ([keyword isKindOfClass:NSString.class] &&
                [gLegacyBadHosts containsObject:[keyword lowercaseString]]) continue;
            [safe addObject:keyword];
        }
        effective = safe;
    }
    [FLEXingAdBlockLock() lock];
    gFLEXingAdHostKeywords = effective;
    BOOL wasEnabled = gFLEXingAdBlockEnabled;
    gFLEXingAdBlockEnabled = enabled;
    [FLEXingAdBlockLock() unlock];

    if (enabled && !wasEnabled) {
        [NSURLProtocol registerClass:[FLEXingAdBlockURLProtocol class]];
        NSLog(@"[FlexPatch] 已启用广告域名拦截：%lu 条关键词",
              (unsigned long)effective.count);
    } else if (!enabled && wasEnabled) {
        [NSURLProtocol unregisterClass:[FLEXingAdBlockURLProtocol class]];
        NSLog(@"[FlexPatch] 已关闭广告域名拦截");
    }
}

/// 开关 B：WKWebView CSS 注入。选择器来自规则库里启用中的 HideWebAd 规则，
/// 由 FLEXingRuleInstaller 每次 reloadRules 传入；不注册 NSURLProtocol、不拦任何请求。
+ (void)setWebAdSelectors:(NSArray<NSString *> *)selectors {
    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    for (NSString *raw in selectors) {
        if (![raw isKindOfClass:NSString.class]) continue;
        NSString *s = [[[[raw stringByTrimmingCharactersInSet:
                            NSCharacterSet.whitespaceAndNewlineCharacterSet]
                        stringByReplacingOccurrencesOfString:@"'" withString:@""]
                        stringByReplacingOccurrencesOfString:@"\n" withString:@""]
                        stringByReplacingOccurrencesOfString:@"\r" withString:@""];
        if (s.length > 0 && s.length < 200 && clean.count < 30) [clean addObject:s];
    }
    [FLEXingAdBlockLock() lock];
    gFLEXingWebAdSelectors = [clean copy];
    gFLEXingH5InjectionEnabled = (clean.count > 0);
    [FLEXingAdBlockLock() unlock];

    if (!gFLEXingH5InjectionEnabled) return;
    FLEXingInstallWKWebViewHookIfNeeded();
    [self reapplyToVisibleWebViews];
    // constructor 阶段 WebKit 可能尚未加载；延迟到下一个主线程 runloop 重试安装。
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gFLEXingH5InjectionEnabled) return;
        FLEXingInstallWKWebViewHookIfNeeded();
        [FLEXingNetworkAdBlocker reapplyToVisibleWebViews];
    });
}

+ (void)reapplyToVisibleWebViews {
    if (!gFLEXingH5InjectionEnabled) return;
    FLEXingInstallWKWebViewHookIfNeeded();
    for (WKWebView *webView in FLEXingVisibleWebViews()) {
        // 补上持久化 userScript（配置阶段没 hook 到时），并立即用最新脚本
        // （含探测到的精确选择器）注入当前已加载的文档。
        FLEXingPrepareWebView(webView);
    }
}

+ (void)probeAdAtScreenPoint:(CGPoint)point
                  completion:(FLEXingAdProbeCompletion)completion {
    FLEXingInstallWKWebViewHookIfNeeded();
    NSMutableArray<WKWebView *> *targets = [NSMutableArray array];
    for (WKWebView *webView in FLEXingVisibleWebViews()) {
        CGPoint local = [webView convertPoint:point fromView:nil];
        if (CGRectContainsPoint(webView.bounds, local)) [targets addObject:webView];
    }
    if (targets.count == 0) {
        NSError *e = [NSError errorWithDomain:@"FLEXingAdProbe" code:1
            userInfo:@{NSLocalizedDescriptionKey:
                @"点选位置不在当前在屏 WKWebView 内。请先在广告上点一下选中它，再点「＋ 添加到规则 → 探测网页广告」；原生广告请改用视图选择器。"}];
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(@[], e); });
        return;
    }

    __block NSUInteger remaining = targets.count;
    __block BOOL done = NO;
    NSMutableArray *allCandidates = [NSMutableArray array];
    NSMutableArray *errors = [NSMutableArray array];

    void (^finish)(void) = ^{
        if (done) return;
        done = YES;
        NSError *err = nil;
        if (errors.count > 0 && allCandidates.count == 0) {
            err = [NSError errorWithDomain:@"FLEXingAdProbe" code:2
                userInfo:@{NSLocalizedDescriptionKey:[errors componentsJoinedByString:@"; "]}];
        }
        if (completion) {
            completion([allCandidates copy], err);
        }
    };

    for (WKWebView *webView in targets) {
        CGPoint local = [webView convertPoint:point fromView:nil];
        NSString *script = FLEXingAdProbeScriptSource(local.x, local.y);
        @try {
            [webView evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (error) [errors addObject:error.localizedDescription ?: @"JS 执行失败"];
                    if ([result isKindOfClass:NSDictionary.class]) {
                        NSDictionary *d = result;
                        NSArray *c = d[@"candidates"];
                        if ([c isKindOfClass:NSArray.class]) [allCandidates addObjectsFromArray:c];
                        NSString *jsErr = d[@"error"];
                        if ([jsErr isKindOfClass:NSString.class] && jsErr.length) [errors addObject:jsErr];
                    }
                    if (remaining > 0) remaining--;
                    if (remaining == 0) finish();
                });
            }];
        } @catch (NSException *exception) {
            [errors addObject:exception.reason ?: @"探测异常"];
            if (remaining > 0) remaining--;
            if (remaining == 0) finish();
        }
    }
    // WKWebView 回调可能永不返回（页面被销毁），3 秒兜底保证 completion 一定触发。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), finish);
}

@end
