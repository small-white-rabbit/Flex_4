//
//  FLEXingNetworkAdBlocker.m
//  FlexPatch — 网络层广告拦截 + WKWebView 内 H5 广告隐藏
//
//  针对「内容页底部 WKCompositingView 广告」：
//  WKCompositingView 以下是 WebCore 渲染的 DOM，不是 UIView，FLEX 视图选择器与
//  原生视图树都钻不进去，L2/L3 动作物理上无效。这里用「用户在广告上点选的坐标」
//  做 document.elementFromPoint，拿到真实元素并只写回 CSS 隐藏选择器。
//
//  安全红线：网页广告探测只写 CSS 隐藏选择器，绝不自动创建域名拦截规则、
//  也不改自定义名单。域名拦截功能已整体下线，installer 每次恒传关闭 + 空名单，
//  旧 BlockAdHosts 规则不再产生实际拦截。
//
//  启动期红线（重启闪退修复）：启动安全窗口内绝不对任何 WebView 调用
//  evaluateJavaScript:（历史上 App 一创建 WebView 就重入未就绪的 WebKit，
//  触发信号级崩溃，@catch 拦不住）。隐藏脚本改为 document-start UserScript：
//  在 WKWebView 创建时挂进 configuration，由 WebKit 在页面文档创建时执行，
//  不经过宿主进程求值；只替换 init IMP 加脚本、透明包裹 navigationDelegate，
//  绝不 hook loadRequest: 等加载方法。运行中新保存选择器仍走 evaluate 兜底，
//  并受启动安全窗口门禁约束。
//

#import "FLEXingNetworkAdBlocker.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#import <WebKit/WebKit.h>
#import "FLEXingRuleStore.h"
#import "FLEXingRuleModel.h"
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingAppConfig.h"
#import "Shared/FLEXingProcessIdentity.h"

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
///  · document-start 注入时 head/body 可能还不存在：先 guard，再挂监听/观察器；
///  · style() 每次覆盖 textContent：探测到新选择器后重新执行即可生效；
///  · MutationObserver 只注册一次并节流，覆盖「滚动到底部才插入」的广告；
///  · 广告词做分隔符/驼峰边界匹配，避免 header / gradient / download 被误伤。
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
           @"var W=/(^|[\\s_\\-])(ad|ads|adv|advert|advertisement|sponsor|sponsored|promot|promotion|guanggao|banner)(?=$|[\\s_\\-])/;"
           @"function style(){"
           @"var root=document.head||document.documentElement;"
           @"if(!root)return;"
           @"var s=document.getElementById('__flexing_adblock_style__');"
           @"if(!s){s=document.createElement('style');s.id='__flexing_adblock_style__';"
           @"s.type='text/css';root.appendChild(s)}"
           @"if(s.textContent!==CSS)s.textContent=CSS;"
           @"}"
           @"function fixed(){"
           @"if(!document.body)return;"
           @"var c=document.body.querySelectorAll('[id],[class],[data-ad],[data-adid]');"
           @"var n=c.length>600?600:c.length;"
           @"for(var i=0;i<n;i++){"
           @"var e=c[i];var m=(e.id||'')+' '+(typeof e.className==='string'?e.className:'');"
           @"m=m.replace(/([a-z0-9])([A-Z])/g,'$1 $2').toLowerCase();"
           @"if(!W.test(m))continue;"
           @"var cs;try{cs=window.getComputedStyle(e)}catch(x){continue}"
           @"if(cs&&(cs.position==='fixed'||cs.position==='sticky'))"
           @"e.style.setProperty('display','none','important');"
           @"}"
           @"}"
           @"function sweep(){try{style()}catch(e){}try{fixed()}catch(e){}}"
           @"if(!window.__flexingAdBlockHooks__){"
           @"window.__flexingAdBlockHooks__=1;"
           @"if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',sweep);"
           @"document.addEventListener('readystatechange',sweep);"
           @"window.addEventListener('load',sweep);"
           @"}"
           @"if(!window.__flexingAdBlockObserver__){"
           @"try{"
           @"var pending=false;"
           @"var mo=new MutationObserver(function(){"
           @"if(pending)return;pending=true;"
           @"setTimeout(function(){pending=false;sweep()},200);"
           @"});"
           @"mo.observe(document,{childList:true,subtree:true});"
           @"window.__flexingAdBlockObserver__=mo;"
           @"}catch(e){}"
           @"}"
           @"sweep();"
           @"setTimeout(sweep,0);setTimeout(sweep,150);setTimeout(sweep,600);"
           @"}catch(e){}"
           @"})();";
}

static NSString *FLEXingAdBlockScriptSource(void) {
    return [FLEXingCustomSelectorsJS() stringByAppendingString:FLEXingAdBlockBaseScript()];
}

// ─── document-start UserScript（解决「过早闪退 / 过晚广告已渲染」）──────────────
//
// 历史方案只在规则保存时对「当前在屏」的 WKWebView 调 evaluateJavaScript：
//   · 启动期求值会重入尚未就绪的 WebKit（信号级崩溃，@catch 拦不住）；
//   · 等安全窗口结束再求值，帖子详情页的广告早已画出来，看起来像没屏蔽。
// 现在把同一段脚本在 WKWebView 创建时挂进 configuration.userContentController，
// 由 WebKit 在 document-start 自行执行，不经过宿主进程的 evaluate：
//   · 页面一解析就带 CSS，动态插入的广告由 MutationObserver 立即收掉；
//   · 每次导航 / 新 WebView 自动生效，不再「只在保存规则那一刻有效」；
//   · 启动阶段完全不调用任何 WebKit 求值接口，避开历史闪退路径。
// 运行中修改选择器仍走 evaluate（此时进程早已稳定），只作为当前页的兜底。

static BOOL FLEXingConfigurationHasWebAdScript(WKWebViewConfiguration *configuration) {
    WKUserContentController *controller = configuration.userContentController;
    if (!controller) return NO;
    for (WKUserScript *script in controller.userScripts) {
        if ([script.source containsString:@"__flexing_adblock_style__"]) return YES;
    }
    return NO;
}

static void FLEXingAddWebAdScriptToConfiguration(WKWebViewConfiguration *configuration) {
    if (!configuration || !gFLEXingH5InjectionEnabled) return;
    if (FLEXingConfigurationHasWebAdScript(configuration)) return;
    NSString *source = FLEXingAdBlockScriptSource();
    if (source.length == 0) return;
    WKUserContentController *controller = configuration.userContentController;
    if (!controller) {
        controller = [WKUserContentController new];
        configuration.userContentController = controller;
    }
    WKUserScript *script = [[WKUserScript alloc]
        initWithSource:source
        injectionTime:WKUserScriptInjectionTimeAtDocumentStart
        forMainFrameOnly:NO];
    [controller addUserScript:script];
    FLEXingTraceLaunch(@"webad.userScript.add",
        [NSString stringWithFormat:@"len=%lu", (unsigned long)source.length]);
}

/// 只判断方法是否由该类自己实现，避免把继承自 UIView 的 initWithFrame: 也改掉。
static BOOL FLEXingClassDefinesSelector(Class cls, SEL selector) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (!methods) return NO;
    BOOL found = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) { found = YES; break; }
    }
    free(methods);
    return found;
}

static IMP gFLEXingOrigInitWithFrameConfiguration = NULL;
static IMP gFLEXingOrigInitWithFrame = NULL;

static id FLEXingWebViewInitWithFrameConfiguration(WKWebView *self, SEL _cmd,
                                                   CGRect frame,
                                                   WKWebViewConfiguration *configuration) {
    @try {
        FLEXingAddWebAdScriptToConfiguration(configuration);
    } @catch (NSException *exception) {
        FLEXingTraceLaunch(@"webad.userScript.exception", exception.reason ?: @"unknown");
    }
    return ((id (*)(id, SEL, CGRect, WKWebViewConfiguration *))
        gFLEXingOrigInitWithFrameConfiguration)(self, _cmd, frame, configuration);
}

static id FLEXingWebViewInitWithFrame(WKWebView *self, SEL _cmd, CGRect frame) {
    if (gFLEXingH5InjectionEnabled && gFLEXingOrigInitWithFrameConfiguration) {
        @try {
            WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
            FLEXingAddWebAdScriptToConfiguration(configuration);
            return ((id (*)(id, SEL, CGRect, WKWebViewConfiguration *))
                gFLEXingOrigInitWithFrameConfiguration)(
                    self, @selector(initWithFrame:configuration:), frame, configuration);
        } @catch (NSException *exception) {
            FLEXingTraceLaunch(@"webad.userScript.exception", exception.reason ?: @"unknown");
        }
    }
    return ((id (*)(id, SEL, CGRect))gFLEXingOrigInitWithFrame)(self, _cmd, frame);
}

static void FLEXingInstallNavigationDelegateHook(void);

/// 启动时安装两条透明钩子（+load 与 +initialize 都会调用，内部只装一次）：
///   · init：给新 WKWebView 的 configuration 挂 document-start 隐藏脚本；
///   · navigationDelegate：包一层代理，页面每次提交/完成都补一次注入。
/// 运行中新增规则时，旧 WebView 的 configuration 已复制、无法补脚本，但它的
/// navigationDelegate 在启动时就被代理接管了，后续页面仍能持续隐藏。
static _Atomic(BOOL) gFLEXingWebAdHooksInstalled = NO;

static void FLEXingInstallWebAdHooks(void) {
    // 1.7.31：原子「抢占」安装权。原来是非原子 BOOL：+load 与后台线程触发的 +initialize
    // 并发时可能各装一次，第二次 gFLEXingOrig* 捕获到的是自己的钩子 → 原实现链成环 → 无限递归。
    // WKWebView 类暂时取不到时把标志还回去，之后仍可重试。
    if (atomic_exchange(&gFLEXingWebAdHooksInstalled, YES)) return;
    Class cls = NSClassFromString(@"WKWebView");
    if (!cls) {
        atomic_store(&gFLEXingWebAdHooksInstalled, NO);
        return;
    }

    SEL designated = @selector(initWithFrame:configuration:);
    if (FLEXingClassDefinesSelector(cls, designated)) {
        Method method = class_getInstanceMethod(cls, designated);
        if (method) {
            gFLEXingOrigInitWithFrameConfiguration = method_getImplementation(method);
            method_setImplementation(method, (IMP)FLEXingWebViewInitWithFrameConfiguration);
        }
    }
    SEL frameOnly = @selector(initWithFrame:);
    if (FLEXingClassDefinesSelector(cls, frameOnly)) {
        Method method = class_getInstanceMethod(cls, frameOnly);
        if (method) {
            gFLEXingOrigInitWithFrame = method_getImplementation(method);
            method_setImplementation(method, (IMP)FLEXingWebViewInitWithFrame);
        }
    }
    FLEXingInstallNavigationDelegateHook();
    FLEXingTraceLaunch(@"webad.userScript.hook",
        [NSString stringWithFormat:@"designated=%@ frameOnly=%@",
            gFLEXingOrigInitWithFrameConfiguration ? @"YES" : @"NO",
            gFLEXingOrigInitWithFrame ? @"YES" : @"NO"]);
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

// ─── WKWebView 注入（document-start 为主，evaluate 兜底）──────────────────────
//
// 主动路径：FLEXingAddWebAdScriptToConfiguration 在 WebView 创建时把脚本挂进
// configuration（见上方 document-start 段），页面解析阶段就隐藏，解决「过晚」。
// 兜底路径：运行中新保存选择器、或规则启用前就已存在的旧 WebView，用
// evaluateJavaScript 补一次；这里保留启动安全窗口门禁，绝不在启动期求值
// （历史上的信号级闪退正是启动期 evaluate 引起的）。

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

// ─── 导航代理：每次页面提交 / 完成都补一次注入 ───────────────────────────────
//
// 规则往往是运行中才创建的：此时 App 的 WKWebView 早已创建、navigationDelegate
// 也已设置，document-start UserScript 无法再补进旧 configuration。这里在启动时
// 就把 navigationDelegate 透明包一层，页面每次 didCommit / didFinish（含前进、
// 后退、刷新、JS 跳转）都对当前文档注入一次，解决「只有第一个页面有效」。
// 其余代理方法通过 respondsToSelector / forwardingTarget 原样转发给 App 自己。

@interface FLEXingWKWebViewNavigationProxy : NSObject <WKNavigationDelegate>
@property (nonatomic, weak) id<WKNavigationDelegate> target;
@end

@implementation FLEXingWKWebViewNavigationProxy

- (BOOL)respondsToSelector:(SEL)aSelector {
    if ([super respondsToSelector:aSelector]) return YES;
    id<WKNavigationDelegate> target = self.target;
    return target ? [target respondsToSelector:aSelector] : NO;
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    id<WKNavigationDelegate> target = self.target;
    if (target && [target respondsToSelector:aSelector]) return target;
    return [super forwardingTargetForSelector:aSelector];
}

- (void)webView:(WKWebView *)webView didCommitNavigation:(WKNavigation *)navigation {
    FLEXingPrepareWebView(webView);
    id<WKNavigationDelegate> target = self.target;
    if ([target respondsToSelector:_cmd]) [target webView:webView didCommitNavigation:navigation];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    FLEXingPrepareWebView(webView);
    id<WKNavigationDelegate> target = self.target;
    if ([target respondsToSelector:_cmd]) [target webView:webView didFinishNavigation:navigation];
}

@end

static IMP gFLEXingOrigSetNavigationDelegate = NULL;
static IMP gFLEXingOrigNavigationDelegate = NULL;
static void *kFLEXingNavigationProxyKey = &kFLEXingNavigationProxyKey;

static void FLEXingWebViewSetNavigationDelegate(WKWebView *self, SEL _cmd,
                                                id<WKNavigationDelegate> delegate) {
    FLEXingWKWebViewNavigationProxy *proxy =
        objc_getAssociatedObject(self, kFLEXingNavigationProxyKey);
    if (delegate == nil) {
        proxy.target = nil;
        ((void (*)(id, SEL, id))gFLEXingOrigSetNavigationDelegate)(self, _cmd, nil);
        return;
    }
    if ([delegate isKindOfClass:FLEXingWKWebViewNavigationProxy.class]) {
        ((void (*)(id, SEL, id))gFLEXingOrigSetNavigationDelegate)(self, _cmd, delegate);
        return;
    }
    if (!proxy) {
        proxy = [FLEXingWKWebViewNavigationProxy new];
        objc_setAssociatedObject(self, kFLEXingNavigationProxyKey, proxy,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    proxy.target = delegate;
    ((void (*)(id, SEL, id))gFLEXingOrigSetNavigationDelegate)(self, _cmd, proxy);
}

static id FLEXingWebViewNavigationDelegate(WKWebView *self, SEL _cmd) {
    FLEXingWKWebViewNavigationProxy *proxy =
        objc_getAssociatedObject(self, kFLEXingNavigationProxyKey);
    if (proxy) return proxy.target;
    return ((id (*)(id, SEL))gFLEXingOrigNavigationDelegate)(self, _cmd);
}

static void FLEXingInstallNavigationDelegateHook(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"WKWebView");
        if (!cls) return;
        SEL setter = NSSelectorFromString(@"setNavigationDelegate:");
        SEL getter = NSSelectorFromString(@"navigationDelegate");
        if (FLEXingClassDefinesSelector(cls, setter)) {
            Method method = class_getInstanceMethod(cls, setter);
            if (method) {
                gFLEXingOrigSetNavigationDelegate = method_getImplementation(method);
                method_setImplementation(method, (IMP)FLEXingWebViewSetNavigationDelegate);
            }
        }
        if (FLEXingClassDefinesSelector(cls, getter)) {
            Method method = class_getInstanceMethod(cls, getter);
            if (method) {
                gFLEXingOrigNavigationDelegate = method_getImplementation(method);
                method_setImplementation(method, (IMP)FLEXingWebViewNavigationDelegate);
            }
        }
        FLEXingTraceLaunch(@"webad.nav.hook",
            [NSString stringWithFormat:@"set=%@ get=%@",
                gFLEXingOrigSetNavigationDelegate ? @"YES" : @"NO",
                gFLEXingOrigNavigationDelegate ? @"YES" : @"NO"]);
    });
}

/// 1.7.30：控制范围 —— 这个进程本来就该装补丁吗？
/// +load 早于一切门禁（%ctor、share 扩展早退、未授权早退），原来它无条件替换
/// WKWebView 的两个 init IMP：**任何**被注入的进程都会动到宿主的 WebView 创建路径，
/// 哪怕这个 App 从没在「应用加载」里授权、一条网页广告规则都没有。
/// 这与「开关关着还在跑」是同一类问题（门禁只做在 ctor 里，而更早的钩子漏掉了）。
/// 现在：扩展 / XPC / 未授权 bundle 一概不碰，钩子推迟到确实有网页广告规则时再装
/// （installer 的 setWebAdSelectors: 走同一条路径，仍然早于 App 创建 WebView）。
///
/// 1.7.31：进程类型判据统一走 Shared/FLEXingProcessIdentity.h（F3-2，与 Tweak.xm 的
/// %ctor 第一道闸同一份实现）；授权判定不再 dispatch_once 永久缓存 —— 以前第一次
/// 调用发生在未授权的 %ctor 里，之后运行中打开开关也永远装不上 WKWebView 钩子。
/// 调用点只有 +initialize 与 installer 的热重载，频次极低，每次重读偏好即可。
static BOOL FLEXingWebAdHooksAllowedInThisProcess(void) {
    if (FLEXingProcessIsServiceOrExtension()) {
        return NO;
    }
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    return FLEXingIsBundleAdmittedForPatches(bundleID);
}

@implementation FLEXingNetworkAdBlocker

+ (void)load {
    // 1.7.31：+load 只记时间戳，绝不读盘、绝不装钩子。它早于 %ctor 的 share-service
    // 早退与准入门禁，在被注入的**每一个** UIKit 进程里都会跑；在这里读偏好 plist
    // 等于让系统 App / 分享面板宿主也替我们做一次 IO。装钩子推迟到 +initialize
    // （installer 在准入门禁之后显式触发 armHooksIfAllowed，仍早于 App 创建任何 WKWebView）。
    // 进程刚加载时记录真实起点；这样运行中才创建规则时，安全窗口已经过去，
    // 当前页可以立即 evaluate，不会把「首次使用类的时刻」误当成进程起点。
    if (!gFLEXingProcessBootDate) gFLEXingProcessBootDate = [NSDate date];
}

+ (void)initialize {
    if (self == FLEXingNetworkAdBlocker.class) {
        // 首次类方法调用（constructor 安装链）时记录进程起点，用于 WebKit 安全窗口。
        if (!gFLEXingProcessBootDate) gFLEXingProcessBootDate = [NSDate date];
        [self armHooksIfAllowed];
        // 旧域名清理可能改写规则文件并触发 Darwin 热重载通知；constructor 阶段做这件事
        // 等于在 App 启动最脆弱的时刻制造IO与重入，推迟到主线程安全窗口之后再跑。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(kFLEXingWebKitSafeWindow * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            // 未授权进程（撤销授权路径的 _teardownAllModules 也会触发 +initialize）
            // 绝不碰规则文件：清理只属于确实在跑补丁的进程。
            if (!FLEXingWebAdHooksAllowedInThisProcess()) return;
            FLEXingCleanupLegacyProbeHostsIfNeeded();
        });
    }
}

/// 1.7.31：由 installer 在准入门禁之后显式调用，保证零规则进程也在 App 创建
/// WebView 之前装好两条透明钩子（运行中新增网页广告规则时旧 WebView 才能被接管）。
+ (void)armHooksIfAllowed {
    // +load 早于 App 创建任何 WKWebView：授权进程里先把 init 与 navigationDelegate
    // 两条透明钩子装好，运行中新增规则也能覆盖到已经存在的旧 WebView。
    // 未授权 / 扩展进程什么都不装（见 FLEXingWebAdHooksAllowedInThisProcess 注释）。
    if (FLEXingWebAdHooksAllowedInThisProcess()) {
        FLEXingInstallWebAdHooks();
    }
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

/// 已下线：域名拦截实现仅保留用于旧规则兼容；installer 恒传 NO，
/// 不会再注册 NSURLProtocol，也不影响 WKWebView CSS 注入。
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

    // 状态先落内存：新建 WebView 在 init 时读选择器挂 document-start 脚本；
    // 已在屏的旧 WebView 由下面的调度器在安全窗口之后 evaluate 兜底。
    // 绝不在启动期同步 / 下一 runloop 求值（1.5.1 的重启闪退真凶）。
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

@end
