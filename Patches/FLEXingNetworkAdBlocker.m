//
//  FLEXingNetworkAdBlocker.m
//  FlexPatch — 网络层广告拦截 + WKWebView 内 H5 广告隐藏
//
//  针对「内容页底部 WKCompositingView 广告」：
//  WKCompositingView 以下是 WebCore 渲染的 DOM，不是 UIView，FLEX 视图选择器与
//  原生视图树都钻不进去，L2/L3 视图动作物理上无效。唯一可行路径是在 WKWebView
//  内部处理，且不能靠猜 CSS 选择器 —— 因此这里提供只读 DOM 探针，让用户点一下
//  就能拿到真实广告元素的精确选择器与资源域名，自动写回注入脚本。
//

#import "FLEXingNetworkAdBlocker.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <WebKit/WebKit.h>

static NSString * const kFLEXingAdBlockHandledKey = @"FLEXingAdBlockHandled";
static NSString * const kCustomSelectorsKey = @"FLEXingAdBlockCustomSelectors";
static NSString * const kCustomHostsKey = @"FLEXingAdBlockCustomHosts";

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

static NSArray<NSString *> *FLEXingCustomSelectorList(void) {
    NSArray *list = [NSUserDefaults.standardUserDefaults arrayForKey:kCustomSelectorsKey];
    return [list isKindOfClass:NSArray.class] ? list : @[];
}

static NSArray<NSString *> *FLEXingCustomHostList(void) {
    NSArray *list = [NSUserDefaults.standardUserDefaults arrayForKey:kCustomHostsKey];
    return [list isKindOfClass:NSArray.class] ? list : @[];
}

/// 生成注入脚本的前缀：把探测到的精确选择器作为 JS 变量 EXTRA 带进去。
/// 选择器里可能出现的单引号/换行会剔除，避免破坏 JS 字符串字面量。
static NSString *FLEXingCustomSelectorsJS(void) {
    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    for (NSString *raw in FLEXingCustomSelectorList()) {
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

/// 只读 DOM 探针：找出「底部 / 固定浮层 / 含 iframe / 命中广告词」的元素，
/// 返回可直接用于 CSS 的精确选择器，以及页面里出现的第三方资源域名。
/// 不含反斜杠，避免 ObjC 字符串转义；元素与域名数量均有硬上限。
static NSString *FLEXingAdProbeScriptSource(void) {
    return @"(function(){"
           @"try{"
           @"var out={candidates:[],hosts:[],pageHost:location.host||'',"
           @"url:(location.href||'').slice(0,200),count:0};"
           @"var W=/ad|advert|sponsor|promot|guanggao|banner|tuiguang/i;"
           @"var hs={};"
           @"function hostOf(v){"
           @"if(!v||typeof v!=='string')return '';"
           @"var p=v.indexOf('://');if(p<0)return '';"
           @"var s=v.slice(p+3);var e=s.length;"
           @"for(var i=0;i<s.length;i++){var c=s.charAt(i);"
           @"if(c==='/'||c==='?'||c==='#'||c===':'){e=i;break}}"
           @"return s.slice(0,e).toLowerCase();"
           @"}"
           @"function grab(sel,attr){"
           @"var ns=document.querySelectorAll(sel);"
           @"for(var i=0;i<ns.length&&i<300;i++){"
           @"var v=ns[i].getAttribute?ns[i].getAttribute(attr):'';"
           @"var h=hostOf(v);if(h&&h!==out.pageHost)hs[h]=1;"
           @"}"
           @"}"
           @"grab('script[src]','src');grab('iframe[src]','src');"
           @"grab('img[src]','src');grab('a[href]','href');"
           @"out.hosts=Object.keys(hs).slice(0,40);"
           @"function clean(s){"
           @"var r='';"
           @"for(var i=0;i<s.length;i++){var c=s.charAt(i);"
           @"if((c>='a'&&c<='z')||(c>='A'&&c<='Z')||(c>='0'&&c<='9')||c==='-'||c==='_')r+=c}"
           @"return r;"
           @"}"
           @"function path(e){"
           @"if(e.id)return '#'+clean(e.id);"
           @"var s=e.tagName.toLowerCase();"
           @"var cn=(typeof e.className==='string'?e.className:'').trim().split(' ');"
           @"var used=0;"
           @"for(var i=0;i<cn.length&&used<2;i++){var c=clean(cn[i]);"
           @"if(c.length>0){s+='.'+c;used++}}"
           @"var p=e.parentElement;"
           @"if(p){var same=0,idx=0;"
           @"for(var j=0;j<p.children.length;j++){"
           @"if(p.children[j].tagName===e.tagName){same++;if(p.children[j]===e)idx=same}}"
           @"if(same>1&&idx>0)s+=':nth-of-type('+idx+')'}"
           @"return s;"
           @"}"
           @"var all=document.body?document.body.querySelectorAll('*'):[];"
           @"out.count=all.length;"
           @"var lim=all.length>3000?3000:all.length;"
           @"var vh=window.innerHeight||800;"
           @"for(var i=0;i<lim;i++){"
           @"var e=all[i];if(e.nodeType!==1)continue;"
           @"var r;try{r=e.getBoundingClientRect()}catch(x){continue}"
           @"if(!r||r.width<180||r.height<40||r.height>500)continue;"
           @"if(r.bottom<vh-200&&r.top<vh*0.55)continue;"
           @"var marker=(e.id||'')+' '+(typeof e.className==='string'?e.className:'')+' '+e.tagName;"
           @"var hit=W.test(marker);"
           @"var iframe=e.querySelector?e.querySelector('iframe'):null;"
           @"var cs;try{cs=window.getComputedStyle(e)}catch(x){continue}"
           @"var fixed=cs&&(cs.position==='fixed'||cs.position==='sticky');"
           @"if(!hit&&!iframe&&!fixed)continue;"
           @"if(out.candidates.length>=12)break;"
           @"out.candidates.push({"
           @"selector:path(e),tag:e.tagName.toLowerCase(),id:e.id||'',"
           @"cls:(typeof e.className==='string'?e.className:'').slice(0,80),"
           @"rect:{x:Math.round(r.left),y:Math.round(r.top),"
           @"w:Math.round(r.width),h:Math.round(r.height)},"
           @"position:fixed?(cs?cs.position:''):'',zIndex:cs?cs.zIndex:'',"
           @"adWordHit:hit,hasIframe:!!iframe,"
           @"html:(e.outerHTML||'').slice(0,160)"
           @"});"
           @"}"
           @"return out;"
           @"}catch(e){return {error:String(e),candidates:[],hosts:[]}}"
           @"})();";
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
    if (!webView || !gFLEXingAdBlockEnabled) return;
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
                if (gFLEXingAdBlockEnabled) FLEXingInjectUserScriptsIntoConfiguration(config);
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

+ (NSArray<NSString *> *)defaultHostKeywords {
    return FLEXingDefaultAdHostKeywords();
}

+ (BOOL)isEnabled {
    return gFLEXingAdBlockEnabled;
}

+ (NSArray<NSString *> *)customSelectors {
    return FLEXingCustomSelectorList();
}

+ (NSArray<NSString *> *)customHosts {
    return FLEXingCustomHostList();
}

+ (void)setEnabled:(BOOL)enabled hostKeywords:(NSArray<NSString *> *)keywords {
    NSArray<NSString *> *effective = keywords.count > 0
        ? [keywords copy] : FLEXingDefaultAdHostKeywords();
    // 探测到的域名也纳入关键词（即使规则里没写 adFilterKeys）。
    NSArray<NSString *> *probeHosts = [self customHosts];
    if (probeHosts.count > 0) effective = [effective arrayByAddingObjectsFromArray:probeHosts];

    [FLEXingAdBlockLock() lock];
    gFLEXingAdHostKeywords = effective;
    BOOL wasEnabled = gFLEXingAdBlockEnabled;
    gFLEXingAdBlockEnabled = enabled;
    [FLEXingAdBlockLock() unlock];

    if (enabled) {
        if (!wasEnabled) {
            [NSURLProtocol registerClass:[FLEXingAdBlockURLProtocol class]];
            NSLog(@"[FlexPatch] 已启用广告域名拦截：%lu 条关键词",
                  (unsigned long)effective.count);
        }
        FLEXingInstallWKWebViewHookIfNeeded();
        [self reapplyToVisibleWebViews];
        // constructor 阶段 WebKit 可能尚未加载；延迟到下一个主线程 runloop 重试安装，
        // 避免「规则是 persistent 但重启后 hook 没装上」。
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!gFLEXingAdBlockEnabled) return;
            FLEXingInstallWKWebViewHookIfNeeded();
            [FLEXingNetworkAdBlocker reapplyToVisibleWebViews];
        });
    } else if (wasEnabled) {
        [NSURLProtocol unregisterClass:[FLEXingAdBlockURLProtocol class]];
        NSLog(@"[FlexPatch] 已关闭广告域名拦截");
    }
}

+ (void)reapplyToVisibleWebViews {
    if (!gFLEXingAdBlockEnabled) return;
    FLEXingInstallWKWebViewHookIfNeeded();
    for (WKWebView *webView in FLEXingVisibleWebViews()) {
        // 补上持久化 userScript（配置阶段没 hook 到时），并立即用最新脚本
        // （含探测到的精确选择器）注入当前已加载的文档。
        FLEXingPrepareWebView(webView);
    }
}

+ (void)probeAdsWithCompletion:(FLEXingAdProbeCompletion)completion {
    // 探测时 WKWebView 必然已加载，顺带补齐可能漏装的 hook。
    FLEXingInstallWKWebViewHookIfNeeded();
    NSArray<WKWebView *> *webViews = FLEXingVisibleWebViews();
    if (webViews.count == 0) {
        NSError *e = [NSError errorWithDomain:@"FLEXingAdProbe" code:1
            userInfo:@{NSLocalizedDescriptionKey:
                @"当前屏幕没有在屏 WKWebView。请先打开广告真实显示的内容页，等广告渲染出来后再探测。"}];
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(@[], @[], e); });
        return;
    }

    __block NSUInteger remaining = webViews.count;
    __block BOOL done = NO;
    NSMutableArray *allCandidates = [NSMutableArray array];
    NSMutableSet *allHosts = [NSMutableSet set];
    NSMutableArray *errors = [NSMutableArray array];
    NSString *script = FLEXingAdProbeScriptSource();

    void (^finish)(void) = ^{
        if (done) return;
        done = YES;
        NSError *err = nil;
        if (errors.count > 0 && allCandidates.count == 0 && allHosts.count == 0) {
            err = [NSError errorWithDomain:@"FLEXingAdProbe" code:2
                userInfo:@{NSLocalizedDescriptionKey:[errors componentsJoinedByString:@"; "]}];
        }
        if (completion) {
            completion([allCandidates copy],
                       [[allHosts allObjects] sortedArrayUsingSelector:@selector(compare:)], err);
        }
    };

    for (WKWebView *webView in webViews) {
        @try {
            [webView evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (error) [errors addObject:error.localizedDescription ?: @"JS 执行失败"];
                    if ([result isKindOfClass:NSDictionary.class]) {
                        NSDictionary *d = result;
                        NSArray *c = d[@"candidates"];
                        if ([c isKindOfClass:NSArray.class]) [allCandidates addObjectsFromArray:c];
                        NSArray *h = d[@"hosts"];
                        if ([h isKindOfClass:NSArray.class]) [allHosts addObjectsFromArray:h];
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
        }
    }
    // WKWebView 回调可能永不返回（页面被销毁），3 秒兜底保证 completion 一定触发。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), finish);
}

+ (void)applyProbeSelectors:(NSArray<NSString *> *)selectors hosts:(NSArray<NSString *> *)hosts {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    for (NSString *raw in selectors) {
        if (![raw isKindOfClass:NSString.class]) continue;
        NSString *s = [raw stringByTrimmingCharactersInSet:
                       NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (s.length > 0 && s.length < 200 && clean.count < 30) [clean addObject:s];
    }
    // 空结果不覆盖已有选择器，避免「一次没探到就抹掉之前精确的代价」；
    // 真正清空请使用 resetCustomProbeResult。
    if (clean.count > 0) [ud setObject:clean forKey:kCustomSelectorsKey];

    NSMutableArray<NSString *> *merged = [NSMutableArray arrayWithArray:[self customHosts]];
    for (NSString *raw in hosts) {
        if (![raw isKindOfClass:NSString.class]) continue;
        NSString *h = [[raw stringByTrimmingCharactersInSet:
                        NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
        if (h.length > 0 && h.length < 120 && ![merged containsObject:h] && merged.count < 60) {
            [merged addObject:h];
        }
    }
    [ud setObject:merged forKey:kCustomHostsKey];
    [ud synchronize];
    [self reapplyToVisibleWebViews];
}

+ (void)resetCustomProbeResult {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud removeObjectForKey:kCustomSelectorsKey];
    [ud removeObjectForKey:kCustomHostsKey];
    [ud synchronize];
    [self reapplyToVisibleWebViews];
}

@end
