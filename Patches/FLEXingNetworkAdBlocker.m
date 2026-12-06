//
//  FLEXingNetworkAdBlocker.m
//  FlexPatch — 网络层广告拦截 + WKWebView 内 H5 广告隐藏
//
//  针对「内容页底部 WKCompositingView 广告」：
//  WKCompositingView 以下是 WebCore 渲染的 DOM，不是 UIView，FLEX 视图选择器与
//  原生视图树都钻不进去，L2/L3 动作物理上无效。这里用「用户在广告上点选的坐标」
//  做 document.elementFromPoint，拿到真实元素并只写回 CSS 隐藏选择器。
//
//  安全红线：探测结果绝不自动进入域名拦截列表。域名拦截只认内置高置信列表、
//  用户在规则里手动填写的 adFilterKeys，以及用户显式添加的自定义名单；
//  探测页必须用户手动点「加入拦截名单」才会写入，且需显式打开开关才生效。
//
//  启动期红线（重启闪退修复）：这里绝不 swizzle WKWebView 的 initWithFrame:/loadRequest:
//  等核心加载方法，也绝不在进程启动后的安全窗口内对任何 WebView 调用
//  evaluateJavaScript:。全局 method_setImplementation + 启动早期求值会让 App 一创建
//  WebView 就重入未就绪的 WebKit，触发信号级崩溃（@catch 拦不住），与「域名误拦」
//  同属启动期干预核心路径。注入只在启动安全窗口之后对在屏 WebView 执行。
//

#import "FLEXingNetworkAdBlocker.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <WebKit/WebKit.h>
#import "FLEXingRuleStore.h"
#import "FLEXingRuleModel.h"
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingAppConfig.h"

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

/// 生效状态 = 规则里的 BlockAdHosts（gRule*）+ 用户显式填写的自定义名单（gCustom*）。
/// gFLEXingAdHostKeywords / gFLEXingAdBlockEnabled 是合成后的最终状态，供协议读取。
static NSArray<NSString *> *gFLEXingRuleKeywords;
static BOOL gFLEXingRuleBlockEnabled = NO;
static NSArray<NSString *> *gFLEXingCustomHosts;
static BOOL gFLEXingCustomBlockEnabled = NO;
static NSArray<NSString *> *gFLEXingAdHostKeywords;
static BOOL gFLEXingAdBlockEnabled = NO;
static BOOL gFLEXingAdProtocolRegistered = NO;
/// WKWebView CSS 注入开关与选择器：唯一权威来源是规则库里的 HideWebAd 规则，
/// 由 FLEXingRuleInstaller 在每次 reloadRules 时传进来。
static NSArray<NSString *> *gFLEXingWebAdSelectors;
static BOOL gFLEXingH5InjectionEnabled = NO;
/// 本次进程内需要忽略的旧探测域名：即使规则文件还没刷新，也绝不拿它们拦请求。
static NSMutableSet<NSString *> *gLegacyBadHosts;

// ─── 启动期 WebKit 安全窗口 ───────────────────────────────────────────────────
//  1.5.1 只拆掉了 WKWebView swizzle，却仍在 constructor 安装链里同步 / 下一个 runloop
//  对 WebView 调 evaluateJavaScript: —— 这才是重启闪退的真凶：WebKit 尚未就绪时求值
//  触发信号级崩溃，Objective-C 的 @catch 根本拦不住。
//  铁律：进程启动 kFLEXingWebKitSafeWindow 秒内，任何路径都不得 evaluateJavaScript。
//  注入改为「登记一次延迟任务，等安全窗口结束后再做」，用户运行中点选探测不受影响。
static NSDate *gFLEXingProcessBootDate;
static BOOL gFLEXingInjectionScheduled = NO;
static const NSTimeInterval kFLEXingWebKitSafeWindow = 3.0;

static NSTimeInterval FLEXingProcessUptime(void) {
    // +initialize 一定在首次类方法调用前设置；极端情况未设置时按「已稳定」处理，
    // 避免把用户运行时的正常注入误推迟。
    if (!gFLEXingProcessBootDate) return kFLEXingWebKitSafeWindow + 1.0;
    return -[gFLEXingProcessBootDate timeIntervalSinceNow];
}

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

// ─── 域名拦截状态合成：规则域名 + 用户自定义名单 ───────────────────────────────
// 两条来源互不自动触发：探测只记录；规则里的 BlockAdHosts 要用户自己启用；
// 自定义名单要用户自己开开关、自己加域名。任一条满足才注册拦截协议。
static void FLEXingUpdateAdBlockState(void) {
    BOOL ruleEnabled;
    BOOL customEnabled;
    NSArray *ruleKeywords;
    NSArray *customHosts;
    [FLEXingAdBlockLock() lock];
    ruleEnabled = gFLEXingRuleBlockEnabled;
    customEnabled = gFLEXingCustomBlockEnabled;
    ruleKeywords = gFLEXingRuleKeywords;
    customHosts = gFLEXingCustomHosts;
    [FLEXingAdBlockLock() unlock];

    NSMutableArray<NSString *> *keywords = [NSMutableArray array];
    if (ruleEnabled) {
        if (ruleKeywords.count > 0) [keywords addObjectsFromArray:ruleKeywords];
        else [keywords addObjectsFromArray:FLEXingDefaultAdHostKeywords()];
    }
    if (customEnabled) {
        [keywords addObjectsFromArray:(customHosts ?: @[])];
    }
    if (gLegacyBadHosts.count > 0 && keywords.count > 0) {
        NSMutableArray<NSString *> *safe = [NSMutableArray array];
        for (NSString *keyword in keywords) {
            if ([keyword isKindOfClass:NSString.class] &&
                [gLegacyBadHosts containsObject:[keyword lowercaseString]]) continue;
            [safe addObject:keyword];
        }
        keywords = safe;
    }
    NSArray<NSString *> *effective = keywords.copy;
    BOOL shouldEnable = ruleEnabled || (customEnabled && customHosts.count > 0);

    [FLEXingAdBlockLock() lock];
    gFLEXingAdHostKeywords = effective;
    BOOL registrationChanged = (gFLEXingAdBlockEnabled != shouldEnable);
    gFLEXingAdBlockEnabled = shouldEnable;
    [FLEXingAdBlockLock() unlock];

    if (!registrationChanged) return;
    if (shouldEnable) {
        if (!gFLEXingAdProtocolRegistered) {
            [NSURLProtocol registerClass:[FLEXingAdBlockURLProtocol class]];
            gFLEXingAdProtocolRegistered = YES;
        }
        NSLog(@"[FlexPatch] 已启用域名拦截：%lu 条关键词（规则=%@ 自定义=%@）",
              (unsigned long)effective.count,
              ruleEnabled ? @"ON" : @"OFF",
              customEnabled ? @"ON" : @"OFF");
    } else if (gFLEXingAdProtocolRegistered) {
        [NSURLProtocol unregisterClass:[FLEXingAdBlockURLProtocol class]];
        gFLEXingAdProtocolRegistered = NO;
        NSLog(@"[FlexPatch] 已关闭域名拦截");
    }
}

// ─── 只读域名探测协议 ─────────────────────────────────────────────────────────
// 只观察 host 和次数，canInitWithRequest 永远返回 NO：不接管、不改写、不断开请求。
// 与拦截协议互不依赖——即使拦截开着，探测也能看到被拦的 host。
// 上限保护：最多 300 个域名，超出后只给已记录域名计数，不无限增长。

static NSMutableDictionary<NSString *, NSNumber *> *gFLEXingObservedHosts;
static BOOL gFLEXingDomainProbeRunning = NO;
static NSUInteger gFLEXingProbeToken = 0;
static const NSUInteger kFLEXingProbeMaxHosts = 300;
static const NSTimeInterval kFLEXingProbeDuration = 45.0;

static NSLock *FLEXingProbeLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSLock new];
        gFLEXingObservedHosts = [NSMutableDictionary dictionary];
    });
    return lock;
}

@interface FLEXingDomainProbeURLProtocol : NSURLProtocol
@end

@implementation FLEXingDomainProbeURLProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if (!gFLEXingDomainProbeRunning) return NO;
    NSString *host = request.URL.host.lowercaseString;
    if (host.length < 4 || host.length > 120) return NO;
    if ([host rangeOfString:@"."].location == NSNotFound) return NO;

    NSLock *lock = FLEXingProbeLock();
    [lock lock];
    NSNumber *existing = gFLEXingObservedHosts[host];
    if (existing) {
        gFLEXingObservedHosts[host] = @(existing.unsignedIntegerValue + 1);
    } else if (gFLEXingObservedHosts.count < kFLEXingProbeMaxHosts) {
        gFLEXingObservedHosts[host] = @1;
    }
    [lock unlock];
    return NO;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {}
- (void)stopLoading {}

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

// ─── WKWebView 注入（无全局 hook，且严格避开启动窗口）────────────────────────
//
// 历史：这里曾用 method_setImplementation 全局 hook WKWebView 的四个加载方法，
// 并在 load 前同步 evaluateJavaScript。1.5.1 拆了 swizzle，但 setWebAdSelectors 仍
// 在 constructor 安装链里同步 / 下一 runloop 求值，所以「还是一样的闪退」。
// 真凶是启动期的 evaluateJavaScript 本身，而不是 swizzle。现在两层保险：
//   ① scheduleWebAdInjectionIfNeeded 只在安全窗口之后才发起注入；
//   ② FLEXingPrepareWebView / reapplyToVisibleWebViews 内部再查一次窗口，双门禁。

/// 只对已经可见、已经完成布局的 WKWebView 注入脚本。
/// 内置启动门禁：即使调用方漏判，这里也绝不 early-evaluate。
static void FLEXingPrepareWebView(WKWebView *webView) {
    if (!webView || !gFLEXingH5InjectionEnabled) return;
    if (FLEXingProcessUptime() < kFLEXingWebKitSafeWindow) return;
    if (webView.window == nil || webView.hidden || webView.alpha <= 0.01) return;
    FLEXingTraceLaunch(@"webad.eval.begin",
        [NSString stringWithFormat:@"uptime=%.1f webView=%p", FLEXingProcessUptime(), webView]);
    @try {
        [webView evaluateJavaScript:FLEXingAdBlockScriptSource() completionHandler:nil];
    } @catch (NSException *exception) {
        FLEXingTraceLaunch(@"webad.eval.exception", exception.reason ?: @"unknown");
        return;
    }
    FLEXingTraceLaunch(@"webad.eval.done",
        [NSString stringWithFormat:@"webView=%p", webView]);
}

@implementation FLEXingNetworkAdBlocker

+ (void)initialize {
    if (self == FLEXingNetworkAdBlocker.class) {
        // 首次类方法调用（constructor 安装链）时记录进程起点，用于 WebKit 安全窗口。
        if (!gFLEXingProcessBootDate) gFLEXingProcessBootDate = [NSDate date];
        // 旧域名清理可能改写规则文件并触发 Darwin 热重载通知；constructor 阶段做这件事
        // 等于在 App 启动最脆弱的时刻制造IO与重入，推迟到主线程安全窗口之后再跑。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(kFLEXingWebKitSafeWindow * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            FLEXingCleanupLegacyProbeHostsIfNeeded();
        });
    }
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
    // 只要规则库里当前没有启用中的 BlockAdHosts 规则，就绝不开「规则来源」拦截。
    // 用户显式打开的自定义名单走另一条独立来源，不受这里影响。
    if (enabled) {
        BOOL hasEnabledRule = NO;
        NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
        for (FLEXingRule *r in [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID]) {
            if (r.enabled && r.action == FLEXingRuleActionBlockAdHosts) { hasEnabledRule = YES; break; }
        }
        if (!hasEnabledRule) enabled = NO;
    }
    [FLEXingAdBlockLock() lock];
    gFLEXingRuleKeywords = keywords.count > 0 ? [keywords copy] : nil;
    gFLEXingRuleBlockEnabled = enabled;
    [FLEXingAdBlockLock() unlock];
    FLEXingUpdateAdBlockState();
}

+ (void)setCustomBlockedHosts:(NSArray<NSString *> *)hosts enabled:(BOOL)enabled {
    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *raw in (hosts ?: @[])) {
        NSString *host = FLEXingNormalizeBlockedHost(raw);
        if (!host || [seen containsObject:host]) continue;
        [seen addObject:host];
        [clean addObject:host];
        if (clean.count >= 50) break;
    }
    [FLEXingAdBlockLock() lock];
    gFLEXingCustomHosts = clean.copy;
    gFLEXingCustomBlockEnabled = enabled && clean.count > 0;
    [FLEXingAdBlockLock() unlock];
    FLEXingUpdateAdBlockState();
}

+ (NSArray<NSString *> *)customBlockedHosts {
    return FLEXingCustomBlockedHosts();
}

+ (BOOL)isCustomDomainBlockEnabled {
    return FLEXingIsCustomDomainBlockEnabled();
}

+ (void)addCustomBlockedHost:(NSString *)host {
    NSString *normalized = FLEXingNormalizeBlockedHost(host);
    if (!normalized) return;
    NSMutableArray<NSString *> *hosts = [FLEXingCustomBlockedHosts() mutableCopy];
    if (![hosts containsObject:normalized]) [hosts addObject:normalized];
    FLEXingSaveCustomBlockedHosts(hosts);
    // Darwin 通知会让 installer 重新下发；这里同步一次保证当前进程立即生效。
    [self setCustomBlockedHosts:hosts enabled:FLEXingIsCustomDomainBlockEnabled()];
}

+ (void)removeCustomBlockedHost:(NSString *)host {
    NSMutableArray<NSString *> *hosts = [FLEXingCustomBlockedHosts() mutableCopy];
    [hosts removeObject:host.lowercaseString];
    FLEXingSaveCustomBlockedHosts(hosts);
    [self setCustomBlockedHosts:hosts enabled:FLEXingIsCustomDomainBlockEnabled()];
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
    FLEXingTraceLaunch(@"webad.set.selectors",
        [NSString stringWithFormat:@"count=%lu uptime=%.1f",
            (unsigned long)clean.count, FLEXingProcessUptime()]);

    // 这里只登记状态，绝不 evaluate。注入由下面的调度器在 WebKit 安全窗口之后执行。
    // 1.5.1 在此处同步 + 下一 runloop 调 reapplyToVisibleWebViews，是重启闪退真凶。
    [FLEXingNetworkAdBlocker scheduleWebAdInjectionIfNeeded];
}

/// 启动期禁止求值：若仍在安全窗口内，只登记一次延迟任务，等窗口结束再注入；
/// 若 App 早已稳定运行，则下一 runloop 注入（用户保存规则后仍即时生效）。
+ (void)scheduleWebAdInjectionIfNeeded {
    if (!gFLEXingH5InjectionEnabled) return;

    NSTimeInterval uptime = FLEXingProcessUptime();
    if (uptime < kFLEXingWebKitSafeWindow) {
        if (gFLEXingInjectionScheduled) {
            FLEXingTraceLaunch(@"webad.schedule.dedup", @"already scheduled");
            return;
        }
        gFLEXingInjectionScheduled = YES;
        NSTimeInterval delay = kFLEXingWebKitSafeWindow - uptime;
        FLEXingTraceLaunch(@"webad.schedule.deferred",
            [NSString stringWithFormat:@"delay=%.1f uptime=%.1f", delay, uptime]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            gFLEXingInjectionScheduled = NO;
            if (!gFLEXingH5InjectionEnabled) return;
            [FLEXingNetworkAdBlocker reapplyToVisibleWebViews];
        });
        return;
    }

    // 稳定期：主队列下一次 tick 注入即可；重复调度只会重复写同一份 CSS，幂等。
    FLEXingTraceLaunch(@"webad.schedule.now",
        [NSString stringWithFormat:@"uptime=%.1f", uptime]);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gFLEXingH5InjectionEnabled) return;
        [FLEXingNetworkAdBlocker reapplyToVisibleWebViews];
    });
}

+ (void)reapplyToVisibleWebViews {
    if (!gFLEXingH5InjectionEnabled) return;
    // 双门禁：任何调用路径（含外部直接调用）都不允许在启动窗口内碰 WebKit。
    if (FLEXingProcessUptime() < kFLEXingWebKitSafeWindow) {
        FLEXingTraceLaunch(@"webad.reapply.blocked-by-window",
            [NSString stringWithFormat:@"uptime=%.1f", FLEXingProcessUptime()]);
        return;
    }
    NSArray<WKWebView *> *webViews = FLEXingVisibleWebViews();
    FLEXingTraceLaunch(@"webad.reapply.begin",
        [NSString stringWithFormat:@"count=%lu", (unsigned long)webViews.count]);
    for (WKWebView *webView in webViews) {
        FLEXingPrepareWebView(webView);
    }
    FLEXingTraceLaunch(@"webad.reapply.done",
        [NSString stringWithFormat:@"count=%lu", (unsigned long)webViews.count]);
}

+ (void)probeAdAtScreenPoint:(CGPoint)point
                  completion:(FLEXingAdProbeCompletion)completion {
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

#pragma mark - 只读域名探测 + 自定义名单

+ (void)startDomainProbe {
    NSLock *lock = FLEXingProbeLock();
    [lock lock];
    [gFLEXingObservedHosts removeAllObjects];
    gFLEXingProbeToken++;
    NSUInteger token = gFLEXingProbeToken;
    gFLEXingDomainProbeRunning = YES;
    [lock unlock];

    dispatch_async(dispatch_get_main_queue(), ^{
        [lock lock];
        BOOL valid = (token == gFLEXingProbeToken) && gFLEXingDomainProbeRunning;
        [lock unlock];
        if (valid) [NSURLProtocol registerClass:[FLEXingDomainProbeURLProtocol class]];
    });
    // 硬超时：绝不常驻轮询，45 秒后自动停止。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kFLEXingProbeDuration * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [lock lock];
        BOOL valid = (token == gFLEXingProbeToken);
        [lock unlock];
        if (valid) [FLEXingNetworkAdBlocker stopDomainProbe];
    });
}

+ (void)stopDomainProbe {
    NSLock *lock = FLEXingProbeLock();
    [lock lock];
    gFLEXingProbeToken++;
    gFLEXingDomainProbeRunning = NO;
    [lock unlock];
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSURLProtocol unregisterClass:[FLEXingDomainProbeURLProtocol class]];
    });
}

+ (BOOL)isDomainProbeRunning {
    NSLock *lock = FLEXingProbeLock();
    [lock lock];
    BOOL running = gFLEXingDomainProbeRunning;
    [lock unlock];
    return running;
}

+ (void)clearDomainProbe {
    NSLock *lock = FLEXingProbeLock();
    [lock lock];
    [gFLEXingObservedHosts removeAllObjects];
    [lock unlock];
}

+ (NSArray<NSDictionary *> *)domainProbeSnapshot {
    NSLock *lock = FLEXingProbeLock();
    [lock lock];
    NSArray *pairs = [gFLEXingObservedHosts allKeys];
    NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:pairs.count];
    for (NSString *host in pairs) {
        NSNumber *count = gFLEXingObservedHosts[host];
        if ([host isKindOfClass:NSString.class] && count) {
            [out addObject:@{@"host": host, @"count": count}];
        }
    }
    [lock unlock];
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger ca = [a[@"count"] integerValue], cb = [b[@"count"] integerValue];
        if (ca != cb) return cb < ca ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"host"] compare:b[@"host"]];
    }];
    return out.copy;
}

@end

#pragma mark - 探测结果 UI（只展示，加入名单必须用户手动点）

@interface FLEXingDomainProbeViewController : UITableViewController
@property (nonatomic, strong) UISwitch *customBlockSwitch;
@property (nonatomic, strong) NSTimer *refreshTimer;
@end

@implementation FLEXingDomainProbeViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) self.title = @"网络域名探测";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                             target:self action:@selector(manualAddHost)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.5
        target:self selector:@selector(tick) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

- (void)tick {
    if (![FLEXingNetworkAdBlocker isDomainProbeRunning]) {
        [self.refreshTimer invalidate];
        self.refreshTimer = nil;
    }
    [self.tableView reloadData];
}

- (NSArray<NSDictionary *> *)rows {
    return [FLEXingNetworkAdBlocker domainProbeSnapshot];
}

- (void)showMessage:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"网络域名探测"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)toggleProbe {
    if ([FLEXingNetworkAdBlocker isDomainProbeRunning]) {
        [FLEXingNetworkAdBlocker stopDomainProbe];
        [self showMessage:@"已停止记录。结果仍保留在本页，可逐条加入拦截名单。"];
    } else {
        [self.tableView reloadData];
        [FLEXingNetworkAdBlocker startDomainProbe];
        [self.refreshTimer invalidate];
        self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.5
            target:self selector:@selector(tick) userInfo:nil repeats:YES];
    }
    [self.tableView reloadData];
}

- (void)customSwitchChanged:(UISwitch *)sender {
    FLEXingSaveCustomDomainBlockEnabled(sender.isOn);
    [FLEXingNetworkAdBlocker setCustomBlockedHosts:FLEXingCustomBlockedHosts() enabled:sender.isOn];
    [self.tableView reloadData];
}

- (void)manualAddHost {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"手动添加域名"
        message:@"只接受纯域名（如 ulogs.umeng.com），不会把路径或参数带进拦截规则。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"ulogs.umeng.com";
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.keyboardType = UIKeyboardTypeURL;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"加入" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *raw = alert.textFields.firstObject.text ?: @"";
        NSString *host = FLEXingNormalizeBlockedHost(raw);
        if (!host) {
            [self showMessage:@"域名格式不合法。请输入形如 example.com 的纯域名。"];
            return;
        }
        [FLEXingNetworkAdBlocker addCustomBlockedHost:host];
        [self.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showActionsForHost:(NSString *)host {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:host
        message:@"探测只记录域名，不会自动拦截。加入名单后需打开「自定义域名拦截」开关才生效。"
        preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"加入自定义拦截名单"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [FLEXingNetworkAdBlocker addCustomBlockedHost:host];
        [self showMessage:[NSString stringWithFormat:@"已加入：%@\n请确认「自定义域名拦截」开关已打开。", host]];
        [self.tableView reloadData];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制域名"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = host;
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
        CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 1) return @"本次探测到的域名（按次数排序）";
    if (section == 2) return @"自定义拦截名单";
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"探测 45 秒后自动停止，只记录 App 自身请求的域名与次数，不改包、不断网。WKWebView 子资源走独立网络进程，这里看不到。";
    }
    if (section == 1) return @"点域名可手动加入拦截名单；探测本身绝不修改名单。";
    if (section == 2) return @"名单对所有已注入 App 生效；只拦 NSURLSession / NSURLConnection / UIWebView 请求，不影响 WKWebView 子资源。";
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 2;
    if (section == 1) {
        NSUInteger count = [self rows].count;
        return count > 0 ? count : 1;
    }
    NSUInteger count = FLEXingCustomBlockedHosts().count;
    return count > 0 ? count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"DomainProbeCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"DomainProbeCell"];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.text = nil;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            BOOL running = [FLEXingNetworkAdBlocker isDomainProbeRunning];
            cell.textLabel.text = running ? @"停止探测" : @"开始 45 秒域名探测";
            cell.textLabel.textColor = running ? UIColor.systemRedColor : UIColor.systemBlueColor;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.detailTextLabel.text = [NSString stringWithFormat:@"已记录 %lu 个域名",
                                         (unsigned long)[self rows].count];
        } else {
            cell.textLabel.text = @"自定义域名拦截";
            cell.detailTextLabel.text = @"只拦名单里的域名；需手动加入";
            if (!self.customBlockSwitch) {
                self.customBlockSwitch = [[UISwitch alloc] init];
                [self.customBlockSwitch addTarget:self
                    action:@selector(customSwitchChanged:)
                          forControlEvents:UIControlEventValueChanged];
            }
            self.customBlockSwitch.on = FLEXingIsCustomDomainBlockEnabled();
            cell.accessoryView = self.customBlockSwitch;
        }
        return cell;
    }

    NSArray<NSString *> *hosts;
    if (indexPath.section == 1) {
        NSArray<NSDictionary *> *rows = [self rows];
        if (rows.count == 0) {
            cell.textLabel.text = @"暂无记录，点上面开始探测";
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
            return cell;
        }
        NSDictionary *row = rows[indexPath.row];
        cell.textLabel.text = row[@"host"];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ 次", row[@"count"]];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    hosts = FLEXingCustomBlockedHosts();
    if (hosts.count == 0) {
        cell.textLabel.text = @"名单为空，可手动添加或从探测结果加入";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        return cell;
    }
    cell.textLabel.text = hosts[indexPath.row];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0 && indexPath.row == 0) {
        [self toggleProbe];
        return;
    }
    if (indexPath.section == 1) {
        NSArray<NSDictionary *> *rows = [self rows];
        if (indexPath.row < rows.count) [self showActionsForHost:rows[indexPath.row][@"host"]];
    }
}

@end

// presentDomainProbeFromHost: 需要引用下面才定义的 FLEXingDomainProbeViewController，
// 所以只能放在文件末尾。这里用分类实现，避免与主 @implementation 重名
// （同名 @implementation 出现两次会报 reimplementation of class）。
// 方法已在 .h 的主接口声明，调用方无感知。
@implementation FLEXingNetworkAdBlocker (DomainProbePresentation)

+ (void)presentDomainProbeFromHost:(UIViewController *)host {
    if (![host isKindOfClass:UIViewController.class]) return;
    FLEXingDomainProbeViewController *probe = [[FLEXingDomainProbeViewController alloc] init];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (host.navigationController) {
            [host.navigationController pushViewController:probe animated:YES];
            return;
        }
        if (host.presentedViewController) return;
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:probe];
        [host presentViewController:nav animated:YES completion:nil];
    });
}

@end
