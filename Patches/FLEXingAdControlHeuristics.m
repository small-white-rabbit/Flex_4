//
//  FLEXingAdControlHeuristics.m
//  FlexPatch — 广告控制点识别经验库
//

#import "FLEXingAdControlHeuristics.h"
#import "FLEXingMethodAnalyzer.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingElementPriors.h"
#import <objc/runtime.h>

@implementation FLEXingAdControlSuggestion
@end

// ─── 词表（从真实 Flex3 补丁中归纳）─────────────────────────────────────────

static NSArray<NSString *> *FLEXingAdTokens(void) {
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"advert", @"advertis", @"advertise", @"admanager", @"adsdk",
                   @"nativead", @"feedad", @"splashad", @"launchad", @"bannerad",
                   @"rewarded", @"rewardad", @"interstitial", @"preroll",
                   @"sponsor", @"promote", @"promotion", @"commercial",
                   @"monetiz", @"recommend", @"adsplash", @"adview", @"adcell",
                   @"adcontainer", @"adslot", @"adtype", @"adloader", @"adloader",
                   @"adrequest", @"adhandler", @"adconfig", @"adpolicy",
                   @"adservice", @"adprovider", @"adengine", @"adcache",
                   @"splash", @"adunit", @"aditem", @"adlist", @"adfeed",
                   @"gdt", @"gad", @"csj", @"pangle", @"applovin", @"unityads",
                   @"vungle", @"ironsource", @"mintegral", @"sigmob",
                   @"baidumob", @"inmobi", @"mopub", @"chartboost", @"tapjoy",
                   @"adcolony", @"fyber", @"kwai", @"ksad"];
    });
    return tokens;
}

static NSArray<NSString *> *FLEXingDataTokens(void) {
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"model", @"item", @"info", @"data", @"response", @"result",
                   @"entity", @"dto", @"card", @"list", @"array", @"feed",
                   @"config", @"slot", @"unit", @"advert", @"object"];
    });
    return tokens;
}

static NSArray<NSString *> *FLEXingViewTokens(void) {
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"view", @"cell", @"banner", @"button", @"label", @"imageview",
                   @"webview", @"player"];
    });
    return tokens;
}

static NSArray<NSString *> *FLEXingContainerTokens(void) {
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"container", @"layout", @"section", @"header", @"footer",
                   @"panel", @"overlay", @"mask", @"wrapper", @"holder", @"area",
                   @"zone", @"box", @"card"];
    });
    return tokens;
}

static NSSet<NSString *> *FLEXingAdTokenSet(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSSet setWithArray:FLEXingAdTokens()]; });
    return set;
}

static BOOL FLEXingNameContainsAny(NSString *lower, NSArray<NSString *> *tokens) {
    for (NSString *token in tokens) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

static NSString *FLEXingLower(NSString *text) {
    return text.lowercaseString ?: @"";
}

/// 从 typeEncoding 里取第一个参数的类型字符，例如 "v24@0:8B16" → 'B'。
static char FLEXingFirstArgumentType(NSString *encoding) {
    if (encoding.length == 0) return 0;
    NSRange colon = [encoding rangeOfString:@":"];
    if (colon.location == NSNotFound) return 0;
    NSUInteger index = colon.location + 1;
    while (index < encoding.length) {
        unichar ch = [encoding characterAtIndex:index];
        if (ch < '0' || ch > '9') break;
        index++;
    }
    return index < encoding.length ? (char)[encoding characterAtIndex:index] : 0;
}

// 下面两个判定实现在文件后段（选择器词表 / 开屏命名词表），这里先声明，
// 供前段的启动链路打分与家族收敛使用。
static BOOL FLEXingSelectorLooksLikeCountdownControl(NSString *selector);
static BOOL FLEXingClassNameLooksLikeLaunch(NSString *className);

/// 只认当前 App 自身镜像（含内嵌 Frameworks）里的类。
/// 全类表里有大量系统框架类也带 Splash / Launch / Welcome 命名
/// （OBPrivacySplashController、PXCloudPhotoWelcomeViewController…），
/// 它们不是目标 App 的广告，混进方法控制点会把「启动广告」清单撑到几十上百条。
static BOOL FLEXingAdClassInMainBundle(Class cls) {
    if (!cls) return NO;
    const char *image = class_getImageName(cls);
    if (!image) return NO;
    if (strstr(image, "/System/Library/") || strstr(image, "/usr/lib")) return NO;
    NSString *path = [NSString stringWithUTF8String:image];
    if (path.length == 0) return NO;
    NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
    if (bundlePath.length == 0) return YES;
    return [path hasPrefix:bundlePath];
}

/// 家族键：XHLaunchAd / XHLaunchAdButton / XHLaunchAdCache / XHLaunchAdController
/// 归为同一族（xhlaunchad）。同一个开屏广告的这些类只是同一实例的不同层，
/// 不应各自产出一条「启动广告」建议。
static NSString *FLEXingAdFamilyKey(NSString *className) {
    if (className.length == 0) return @"";
    NSString *name = className;
    NSRange dot = [name rangeOfString:@"." options:NSBackwardsSearch];
    if (dot.location != NSNotFound) name = [name substringFromIndex:dot.location + 1];
    static NSArray<NSString *> *suffixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 角色后缀必须覆盖 SDK 常见的中转层：GDTSplashAd / GDTSplashAdImp /
        // GDTSplashAdMediator / GDTSplashAdAdapter 其实是同一个开屏实例的四个层。
        // 旧词表只认 Adapter/View/Controller，导致多 SDK 聚合 App 里同一个开屏
        // 被拆成十几个「家族」，潜在类清单因此重新膨胀到几十条。
        suffixes = @[@"Implementation", @"Implement", @"ViewController", @"Controller",
                     @"Manager", @"Service", @"Provider", @"Mediator", @"Adapter", @"Adaptor",
                     @"Downloader", @"Download", @"Configuration", @"Config", @"ImageView",
                     @"ViewModel", @"View", @"Button", @"Label", @"Cell", @"Cache",
                     @"Handler", @"Engine", @"Loader", @"Helper", @"Model", @"Item", @"Info",
                     @"Data", @"Request", @"Response", @"Task", @"Window", @"Page",
                     @"Screen", @"Layer", @"Delegate", @"Wrapper", @"Bridge", @"Connector",
                     @"Coordinator", @"Interactor", @"Presenter", @"Factory", @"Builder",
                     @"Creator", @"Recorder", @"Tracker", @"Reporter", @"Processor",
                     @"Context", @"Session", @"Imp", @"Impl", @"VM",
                     // 尾部 Ad / Ads 也要剥掉：CSJSplashAd 与 CSJSplashView 属于同一开屏。
                     // 同时覆盖全大写 AD / ADS（LaunchADView vs LaunchAdManager）。
                     // 只有完整 CamelCase 词才剥（大小写敏感），不会误伤 Download / Broad。
                     @"Ads", @"Ad", @"ADS", @"AD"];
    });
    BOOL changed = YES;
    while (changed && name.length > 0) {
        changed = NO;
        for (NSString *suffix in suffixes) {
            if (name.length > suffix.length + 2 && [name hasSuffix:suffix]) {
                name = [name substringToIndex:name.length - suffix.length];
                changed = YES;
                break;
            }
        }
    }
    return name.lowercaseString ?: name;
}

/// 纯埋点 / 统计 / 上报方法：拦掉它们对开屏是否出现没有任何影响。
/// 启动链路只有 3 个名额，绝不能被 xxxADTrackHelper -report 这类方法占掉。
static BOOL FLEXingSelectorLooksLikeTracking(NSString *selector) {
    NSString *lower = FLEXingLower(selector);
    if (lower.length == 0) return YES;
    // 不用裸 "stat" / "event"：会误伤 status（含 stat）、prevent（含 event）
    // 这类正常生命周期方法。
    NSArray<NSString *> *tokens = @[@"track", @"report", @"analytic", @"stats",
                                    @"statistic", @"logger", @"log:", @"monitor",
                                    @"exposure", @"impression", @"clickmonitor",
                                    @"metric", @"beacon", @"telemetry"];
    for (NSString *token in tokens) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

/// 根点语义分：越靠近「开屏根本不启动 / 立即结束」的分越高。
/// setupLaunchAd / setupSplash 排最前，其次倒计时、展示、请求、启动流程、结束。
/// 构建设置类（setup/build/create/make）再加权：跳过它，广告对象和整棵子视图
/// 根本不会被创建，这是雪球 XHLaunchAd -setupLaunchAd 验证过的有效口径。
static NSInteger FLEXingAdLaunchRootScore(NSString *selector, FLEXingRuleAction action) {
    NSString *lower = FLEXingLower(selector);
    NSInteger score = 0;
    if ([lower containsString:@"setuplaunch"] || [lower containsString:@"setupsplash"] ||
        [lower containsString:@"launchad"] || [lower containsString:@"splash"]) {
        score += 100;
    }
    if ([lower containsString:@"setup"] || [lower containsString:@"build"] ||
        [lower containsString:@"create"] || [lower containsString:@"make"] ||
        [lower containsString:@"construct"] || [lower containsString:@"assemble"] ||
        [lower containsString:@"adview"] || [lower containsString:@"adcontainer"] ||
        [lower containsString:@"adcontent"]) {
        score += 30;
    }
    if ([lower containsString:@"show"] || [lower containsString:@"present"] ||
        [lower containsString:@"display"]) {
        score += 80;
    }
    if ([lower containsString:@"load"] || [lower containsString:@"request"] ||
        [lower containsString:@"preload"] || [lower containsString:@"fetch"] ||
        [lower containsString:@"prepare"]) {
        score += 70;
    }
    if ([lower containsString:@"start"] || [lower containsString:@"boot"] ||
        [lower containsString:@"coldstart"]) {
        score += 60;
    }
    if (FLEXingSelectorLooksLikeCountdownControl(selector)) score += 90;
    if ([lower containsString:@"finish"] || [lower containsString:@"dismiss"] ||
        [lower containsString:@"close"] || [lower containsString:@"end"] ||
        [lower containsString:@"complete"] || [lower containsString:@"skip"] ||
        [lower containsString:@"stop"] || [lower containsString:@"timeup"]) {
        score += 45;
    }
    // 纯配置 setter（setAdType / setAdSize / setTimeout…）不是开关：把类型设成 0
    // 不等于广告不启动。降一档，避免它们和 setupLaunchAd 同分抢名额。
    // 注意 setupLaunchAd 也以 set 开头，但它第 4 位是小写 u，不是 setter。
    BOOL configurationSetter = selector.length > 3 && [selector hasPrefix:@"set"] &&
        [[NSCharacterSet uppercaseLetterCharacterSet]
            characterIsMember:[selector characterAtIndex:3]];
    if (configurationSetter && !FLEXingSelectorLooksLikeCountdownControl(selector)) {
        score -= 25;
    }
    if (action == FLEXingRuleActionSkip) score += 12;
    else if (action == FLEXingRuleActionReturnValue) score += 10;
    else if (action == FLEXingRuleActionSetArgument) score += 8;
    return score;
}

@implementation FLEXingAdControlHeuristics

+ (BOOL)classNameLooksLikeAdRelated:(NSString *)className {
    NSString *lower = FLEXingLower(className);
    if (lower.length == 0) return NO;
    if ([lower hasPrefix:@"flexing"] || [lower hasPrefix:@"flexpatch"] ||
        [lower hasPrefix:@"fhs"]) {
        return NO;
    }
    // 先按 CamelCase 整词匹配（ad / gdt / banner / recommend ...），
    // 避免 "ad" 子串把 Load / Add / Address 误判成广告。
    NSArray<NSString *> *tokens = [FLEXingElementPriors classTokensForName:className];
    NSSet<NSString *> *adTokens = FLEXingAdTokenSet();
    for (NSString *token in tokens) {
        if ([adTokens containsObject:token]) return YES;
    }
    // 连写复合词（adloader / nativead / splashad ...）交由统一规则兜底。
    return [FLEXingElementPriors isSuspiciousClassName:className];
}

+ (BOOL)classNameLooksLikeAdManager:(NSString *)className {
    NSString *lower = FLEXingLower(className);
    // 传原始类名：分词依赖 CamelCase 边界，传小写串会丢掉边界。
    if (![self classNameLooksLikeAdRelated:className]) return NO;
    if ([self classNameLooksLikePageController:className]) return NO;
    // 只认真正的控制/加载器命名，避免把 GDTSplashAd 这类广告对象误判成管理器。
    NSArray<NSString *> *strict = @[@"manager", @"service", @"provider", @"preloader",
                                    @"loader", @"engine", @"policy", @"handler",
                                    @"request", @"config", @"api", @"helper",
                                    @"downloader", @"scheduler", @"dispatcher",
                                    @"mediator", @"coordinator", @"tracker"];
    return FLEXingNameContainsAny(lower, strict);
}

+ (BOOL)classNameLooksLikeAdData:(NSString *)className {
    NSString *lower = FLEXingLower(className);
    if (![self classNameLooksLikeAdRelated:className]) return NO;
    if (FLEXingNameContainsAny(lower, FLEXingViewTokens()) ||
        FLEXingNameContainsAny(lower, FLEXingContainerTokens())) {
        return NO;
    }
    if (FLEXingNameContainsAny(lower, FLEXingDataTokens())) return YES;
    // 形如 GDTSplashAd / MTGSplashAD 这类「广告对象」也归入数据层。
    return [lower hasSuffix:@"ad"] || [lower hasSuffix:@"ads"];
}

+ (BOOL)classNameLooksLikePageController:(NSString *)className {
    NSString *lower = FLEXingLower(className);
    if (lower.length == 0) return NO;
    BOOL looksLikeVC = [lower containsString:@"viewcontroller"] ||
                       [lower hasSuffix:@"controller"] ||
                       [lower hasSuffix:@"vc"];
    if (!looksLikeVC) return NO;
    return [self classNameLooksLikeAdRelated:className] ||
           [lower containsString:@"splash"] ||
           [lower containsString:@"fullscreen"] ||
           [lower containsString:@"interstitial"] ||
           [lower containsString:@"reward"];
}

+ (FLEXingAdControlRole)roleForClassName:(NSString *)className {
    NSString *lower = FLEXingLower(className);
    if (lower.length == 0) return FLEXingAdControlRoleUnknown;

    if ([self classNameLooksLikePageController:className]) {
        return FLEXingAdControlRolePage;
    }
    if ([self classNameLooksLikeAdManager:className]) {
        return FLEXingAdControlRoleManager;
    }
    if ([self classNameLooksLikeAdData:className]) {
        return FLEXingAdControlRoleDataModel;
    }
    if ([self classNameLooksLikeAdRelated:className]) {
        if (FLEXingNameContainsAny(lower, FLEXingContainerTokens())) {
            return FLEXingAdControlRoleAdContainer;
        }
        if (FLEXingNameContainsAny(lower, FLEXingViewTokens())) {
            return FLEXingAdControlRoleAdView;
        }
        return FLEXingAdControlRoleDataModel;
    }
    return FLEXingAdControlRoleGenericContainer;
}

+ (NSString *)classNameFamilyKey:(NSString *)className {
    return FLEXingAdFamilyKey(className);
}

+ (NSInteger)authorityForRole:(FLEXingAdControlRole)role {
    switch (role) {
        case FLEXingAdControlRoleManager:          return 100;
        case FLEXingAdControlRoleDataModel:        return 80;
        case FLEXingAdControlRolePage:             return 60;
        case FLEXingAdControlRoleAdContainer:      return 45;
        case FLEXingAdControlRoleAdView:           return 30;
        case FLEXingAdControlRoleGenericContainer: return 20;
        case FLEXingAdControlRoleLeafView:         return 10;
        case FLEXingAdControlRoleUnknown:          return 0;
    }
    return 0;
}

+ (NSString *)roleDisplayName:(FLEXingAdControlRole)role {
    switch (role) {
        case FLEXingAdControlRoleManager:          return @"广告控制器";
        case FLEXingAdControlRoleDataModel:        return @"广告数据层";
        case FLEXingAdControlRolePage:             return @"广告页面";
        case FLEXingAdControlRoleAdContainer:      return @"广告容器";
        case FLEXingAdControlRoleAdView:           return @"广告视图";
        case FLEXingAdControlRoleGenericContainer: return @"自定义容器";
        case FLEXingAdControlRoleLeafView:         return @"普通视图";
        case FLEXingAdControlRoleUnknown:          return @"未知";
    }
    return @"未知";
}

+ (NSString *)scopeTextForRole:(FLEXingAdControlRole)role {
    switch (role) {
        case FLEXingAdControlRoleManager:   return @"全局 · 阻止载入/展示";
        case FLEXingAdControlRoleDataModel: return @"数据层 · 不创建广告对象";
        case FLEXingAdControlRolePage:      return @"页面级 · 影响整页广告子树";
        case FLEXingAdControlRoleAdContainer: return @"子树级 · 隐藏容器即清理全部子元素";
        case FLEXingAdControlRoleAdView:    return @"视图级 · 抗复用持久隐藏";
        case FLEXingAdControlRoleGenericContainer: return @"子树级";
        case FLEXingAdControlRoleLeafView:  return @"单元素级";
        case FLEXingAdControlRoleUnknown:   return @"";
    }
    return @"";
}

+ (NSString *)explanationForRole:(FLEXingAdControlRole)role {
    switch (role) {
        case FLEXingAdControlRoleManager:
            return @"它管理广告的请求/展示，权限最高：拦住它，App 内所有由该 SDK 派生的广告都不会出现。";
        case FLEXingAdControlRoleDataModel:
            return @"它是广告数据来源：让数组为空/数量为 0，列表与容器就不会创建广告子元素。";
        case FLEXingAdControlRolePage:
            return @"它是广告页面/控制器：在它这一层处理，页面内所有广告子元素一起失效。";
        case FLEXingAdControlRoleAdContainer:
            return @"它是承载广告的容器：隐藏/清扫这一层，其下所有广告子元素同时消失。";
        case FLEXingAdControlRoleAdView:
            return @"它是广告视图本身：持久隐藏该类可防止复用后重新出现。";
        case FLEXingAdControlRoleGenericContainer:
            return @"自定义容器，可能承载广告子树；如需整体处理，优先在它这一层生成规则。";
        case FLEXingAdControlRoleLeafView:
            return @"普通叶子视图，只能影响自身，容易被重建覆盖。";
        case FLEXingAdControlRoleUnknown:
            return @"";
    }
    return @"";
}

// ─── 选择器学习 ─────────────────────────────────────────────────────────────

+ (BOOL)selectorLooksLikeAdControl:(NSString *)selector {
    NSString *lower = FLEXingLower(selector);
    if (lower.length == 0) return NO;
    NSArray<NSString *> *hints = @[
        @"loadad", @"loadadwith", @"loadrequest", @"requestad", @"requesturl",
        @"requestbanner", @"preload", @"downloadimages", @"showad", @"showstartad",
        @"showsplash", @"displaysplash", @"attemp", @"canpresent", @"toleratetimeout",
        @"setupviews", @"setupview", @"setupsplash", @"setuplaunchad", @"initcontrols",
        @"refreshrecommend", @"checkshow", @"shouldshow", @"setupdata",
        @"visibleviewarray", @"bannerview", @"numberofsections", @"numberofrows",
        @"succ", @"isshowad", @"adtime", @"launchadtype", @"shouldshowads",
        @"sponsoredpost", @"istracking", @"canpopupdate", @"isvip", @"ispremium",
        @"adtype", @"adslot", @"adview", @"aditem", @"adlist", @"recommendlist",
        @"setadtype", @"setadslot", @"setadsize", @"settimeout", @"sethiderecommend",
        @"setbannerview", @"setisshowad", @"setadtime", @"setlaunchadtype",
        // 启动广告「时间层」：跳过倒计时 / 剩余时间 / 计时器。让时间失效比盖住画面根治：
        // 归零后下一帧倒计时自己走完就 dismiss，不需要命中那个可能被混淆的跳过按钮。
        @"countdown", @"adcountdown", @"launchcountdown", @"skipseco", @"skiptime",
        @"remainingtime", @"remainseconds", @"lefttime", @"leftseconds",
        @"waitingtime", @"launchdelay", @"adinterval", @"ontick", @"tick:",
        @"timerfire", @"starttimer", @"stoptimer", @"invalidatetimer", @"schedulertimer",
        // 启动广告「根除层」：请求 / 预加载 / 启动流程。拦住后广告对象根本不创建。
        @"requestlaunch", @"loadlaunch", @"launchrequest", @"launchadrequest",
        @"fetchad", @"initad", @"setupad", @"preparead", @"startrequest",
        @"preloadlaunchad", @"requeststartad", @"canlaunchad", @"shouldlaunchad",
        @"show", @"dismiss",
        // 通用广告判定 / 计时 / 结束 / 写入类语义
        @"isadvalid", @"advalid", @"adtimeout", @"loadtimeout", @"refreshtimer",
        @"ontimer", @"skipad", @"closead", @"skipaction", @"setadmodel",
        @"setadmanager", @"setadinfo", @"setsplash", @"canshowad", @"needshowad",
        @"isadshowing", @"isnoad", @"hasad", @"setnativead", @"refreshad",
        @"autorefresh", @"setrefreshinterval", @"setrefreshtime", @"updateskipbutton"
    ];
    for (NSString *hint in hints) {
        if ([lower containsString:hint]) return YES;
    }
    return NO;
}

/// 这些选择器要么会让对象失效、要么会破坏基础布局，绝不能批量生成规则。
static BOOL FLEXingSuggestionSelectorUnsafe(NSString *selector) {
    NSString *lower = FLEXingLower(selector);
    NSArray<NSString *> *blocked = @[
        @"init", @"shared", @"default", @"dealloc", @"cxx_destruct",
        @"setdelegate", @"setframe", @"sethidden", @"setalpha", @"setuserinteraction",
        @"addsubview", @"removefromsuperview", @"layoutsubviews", @"didmoveto",
        @"awakefromnib", @"encodewith", @"copywithzone", @"isEqual",
        @"description", @"hash", @"class", @"superclass"
    ];
    for (NSString *b in blocked) {
        if ([lower hasPrefix:b]) return YES;
    }
    return NO;
}

/// 开屏命名（与探索侧 FLEXingScoutClassLooksLaunchRelated 使用同一套词表）。
static BOOL FLEXingClassNameLooksLikeLaunch(NSString *className) {
    NSString *lower = FLEXingLower(className);
    NSArray<NSString *> *hints = @[@"splash", @"launch", @"openscreen", @"openingscreen",
                                   @"flashscreen", @"kaiping", @"boot",
                                   @"welcome", @"startup", @"startview", @"startad",
                                   @"startpage", @"openad", @"coldstart", @"adstart"];
    for (NSString *hint in hints) {
        if ([lower containsString:hint]) return YES;
    }
    return NO;
}

/// 启动广告倒计时 / 剩余时间（「跳过倒计时」的真正控制点）。
/// 归零类方法（setter、getter）才安全；void 的 tick / countDown 动作整体跳过原实现
/// 会把倒计时冻住、开屏永远不结束，所以下面单独排除。
static BOOL FLEXingSelectorLooksLikeCountdownControl(NSString *selector) {
    NSString *lower = FLEXingLower(selector);
    if (lower.length == 0) return NO;
    NSArray<NSString *> *hints = @[
        @"countdown", @"remain", @"lefttime", @"leftsecond", @"skipseco", @"skiptime",
        @"waitingtime", @"launchdelay", @"adtime", @"adinterval", @"duration",
        @"totaltime", @"ontick", @"tick:", @"timerfire"
    ];
    for (NSString *hint in hints) {
        if ([lower containsString:hint]) return YES;
    }
    return NO;
}

static NSInteger FLEXingSelectorPriority(NSString *selector) {
    NSString *lower = FLEXingLower(selector);
    // 时间层最高优先：开屏最想要的是「倒计时归零 / 跳过」，不是盖住画面。
    if (FLEXingSelectorLooksLikeCountdownControl(selector)) return 0;
    if ([lower containsString:@"load"] || [lower containsString:@"request"] ||
        [lower containsString:@"preload"] || [lower containsString:@"download"]) return 1;
    if ([lower containsString:@"show"] || [lower containsString:@"present"] ||
        [lower containsString:@"display"] || [lower containsString:@"attemp"]) return 2;
    if ([lower containsString:@"numberof"] || [lower containsString:@"array"] ||
        [lower containsString:@"list"] || [lower containsString:@"succ"] ||
        [lower containsString:@"showad"]) return 3;
    if ([lower hasPrefix:@"set"]) return 4;
    return 5;
}

+ (nullable FLEXingAdControlSuggestion *)_suggestionForClassName:(NSString *)className
                                                        selector:(NSString *)selector
                                                     encodingStr:(NSString *)encoding
                                                   isClassMethod:(BOOL)isClassMethod
                                                            role:(FLEXingAdControlRole)role {
    if (className.length == 0 || selector.length == 0) return nil;
    NSString *lower = FLEXingLower(selector);
    char ret = encoding.length > 0 ? [encoding characterAtIndex:0] : 'v';
    BOOL countdown = FLEXingSelectorLooksLikeCountdownControl(selector);

    // 倒计时驱动动作（tick / countDown / timerFire 这类 void 方法）不能跳过原实现：
    // 停掉它等于把倒计时冻住，开屏永远不结束。但 skipCountdown / endCountdown /
    // finishCountdown 这类「立刻结束」的 void 方法应当放行（跳过 = 马上收广告）。
    if (countdown && ret == 'v' && ![lower hasPrefix:@"set"]) {
        BOOL isEndAction = [lower containsString:@"skip"] || [lower containsString:@"end"] ||
                           [lower containsString:@"finish"] || [lower containsString:@"complete"] ||
                           [lower containsString:@"stop"] || [lower containsString:@"timeup"];
        if (!isEndAction) return nil;
    }
    // 倒计时若以对象形式返回（NSDate / 包装对象），置 nil 会让上层算出 NaN 时间，
    // 同样不自动生成，留给人工在方法选择器里自行处理。
    if (countdown && ret == '@') return nil;

    FLEXingAdControlSuggestion *s = [FLEXingAdControlSuggestion new];
    s.className = className;
    s.selector = selector;
    s.typeEncoding = encoding;
    s.isClassMethod = isClassMethod;
    s.role = role;
    s.authority = [self authorityForRole:role];
    // 开屏类统一抬权：全局扫描有 120 条上限，开屏类若排在几十条信息流数据层建议
    // 之后会被直接截掉，探索页就永远看不到「不启动 / 倒计时归零」这些关键点。
    if (FLEXingClassNameLooksLikeLaunch(className)) {
        s.authority = MAX(s.authority, 92);
    }
    s.argumentIndex = 1;

    if ([lower hasPrefix:@"set"] && [selector containsString:@":"]) {
        // 配置型方法：强制写入“关闭/隐藏”参数。只处理 BOOL / 整数参数，
        // 对象/结构体参数无法安全构造字面量，直接跳过。
        char argType = FLEXingFirstArgumentType(encoding);
        BOOL boolArg = (argType == 'B' || argType == 'c');
        BOOL intArg = (argType == 'q' || argType == 'i' || argType == 'I' ||
                       argType == 'Q' || argType == 'l' || argType == 'L' ||
                       argType == 's' || argType == 'S');
        BOOL floatArg = (argType == 'f' || argType == 'd');
        if (!boolArg && !intArg && !floatArg) return nil;

        if (countdown) {
            // 开屏倒计时/剩余时间归零：最接近「让时间失效」的根除点。
            s.action = FLEXingRuleActionSetArgument;
            s.valueType = boolArg ? FLEXingRuleValueTypeBoolean
                         : floatArg ? FLEXingRuleValueTypeFloating
                                    : FLEXingRuleValueTypeInteger;
            s.value = boolArg ? @"NO" : @"0";
            s.explanation = @"把启动广告的倒计时 / 剩余时间写成 0：下一帧计时逻辑自己走完就结束，不用去点可能被混淆的跳过按钮（时间层，最接近根治）。";
            s.riskText = @"低：只把时间置零，建议一次只启用 1 条";
            return s;
        }

        s.action = FLEXingRuleActionSetArgument;
        s.valueType = boolArg ? FLEXingRuleValueTypeBoolean
                    : floatArg ? FLEXingRuleValueTypeFloating
                               : FLEXingRuleValueTypeInteger;
        BOOL hideIntent = [lower containsString:@"hide"] || [lower containsString:@"hidden"] ||
                          [lower containsString:@"recommend"];
        if (boolArg) {
            hideIntent = hideIntent ||
                [[FLEXingMethodAnalyzer suggestedBooleanLiteralForSelector:selector] isEqualToString:@"YES"];
            s.value = hideIntent ? @"YES" : @"NO";
        } else {
            s.value = hideIntent ? @"1" : @"0";
        }
        s.explanation = @"改写广告配置参数，让广告开关/尺寸/超时等配置失效（配置层，影响该配置所管理的广告子树）。";
        s.riskText = @"低：只改配置值";
        return s;
    }

    switch (ret) {
        case 'v':
            s.action = FLEXingRuleActionSkip;
            s.valueType = FLEXingRuleValueTypeVoid;
            s.value = nil;
            break;
        case '@':
            s.action = FLEXingRuleActionReturnValue;
            s.valueType = FLEXingRuleValueTypeNull;
            s.value = nil;
            break;
        case 'B':
        case 'c':
            s.action = FLEXingRuleActionReturnValue;
            s.valueType = FLEXingRuleValueTypeBoolean;
            s.value = [FLEXingMethodAnalyzer suggestedBooleanLiteralForSelector:selector];
            break;
        case 'f':
        case 'd':
            s.action = FLEXingRuleActionReturnValue;
            s.valueType = FLEXingRuleValueTypeFloating;
            s.value = @"0";
            break;
        case 'q': case 'i': case 'I': case 'Q': case 'l': case 'L': case 's': case 'S':
            s.action = FLEXingRuleActionReturnValue;
            s.valueType = FLEXingRuleValueTypeInteger;
            s.value = @"0";
            break;
        default:
            return nil; // 结构体/联合体/函数指针等复杂签名不自动生成
    }

    if (countdown) {
        s.explanation = @"启动广告倒计时 / 剩余时间返回 0：跳过按钮立即可用或开屏直接走完结束（时间层，最接近根治）。";
    } else if ([lower containsString:@"load"] || [lower containsString:@"request"] ||
        [lower containsString:@"preload"] || [lower containsString:@"download"]) {
        s.explanation = @"在广告请求阶段直接拦截：广告对象不会创建，App 内所有由它派生的广告视图都不会出现（全局）。";
    } else if ([lower containsString:@"show"] || [lower containsString:@"present"] ||
               [lower containsString:@"display"] || [lower containsString:@"attemp"]) {
        s.explanation = @"拦截广告展示：素材/弹窗/开屏不会出现，但不会影响页面其它内容（展示层）。";
    } else if ([lower containsString:@"numberof"] || [lower containsString:@"array"] ||
               [lower containsString:@"list"] || [lower containsString:@"succ"] ||
               [lower containsString:@"isshowad"] || [lower containsString:@"adtime"]) {
        s.explanation = @"让数据源返回空/0：列表或容器根本不会创建广告子元素，是最稳定的去广告方式（数据层）。";
    } else if ([lower containsString:@"setup"] || [lower containsString:@"initcontrols"] ||
               [lower containsString:@"refresh"] || [lower containsString:@"layout"]) {
        s.explanation = @"跳过构建设置流程：该容器及其所有子元素都不会被创建或更新（子树级）。";
    } else {
        s.explanation = @"拦截该控制方法，影响它所管理的广告子树。";
    }

    switch (role) {
        case FLEXingAdControlRoleManager:
            s.riskText = @"高：全局拦截 SDK 行为，建议单条启用并验证";
            break;
        case FLEXingAdControlRoleDataModel:
            s.riskText = @"中：通常最安全，建议优先使用";
            break;
        case FLEXingAdControlRolePage:
            s.riskText = @"中：影响整页广告子树";
            break;
        default:
            s.riskText = @"低";
            break;
    }
    return s;
}

+ (NSArray<FLEXingAdControlSuggestion *> *)suggestionsForClass:(Class)cls
                                                      maxCount:(NSUInteger)maxCount {
    if (!cls || maxCount == 0) return @[];
    // 只分析目标 App 自身镜像：系统框架里的 Splash / Welcome 控制器不是它的广告。
    if (!FLEXingAdClassInMainBundle(cls)) return @[];
    NSString *className = NSStringFromClass(cls);
    if (![self classNameLooksLikeAdRelated:className]) return @[];
    // 开屏类多留两条：请求 / 预加载、展示、倒计时、剩余时间经常同时存在，
    // maxCount=3 会把「倒计时」这条最关键的截掉。
    if (FLEXingClassNameLooksLikeLaunch(className)) maxCount = MAX(maxCount, 6);
    FLEXingAdControlRole role = [self roleForClassName:className];

    NSMutableArray<FLEXingAdControlSuggestion *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    for (NSInteger pass = 0; pass < 2; pass++) {
        Class target = pass == 0 ? cls : object_getClass(cls);
        BOOL isClassMethod = (pass == 1);
        unsigned int count = 0;
        Method *methods = class_copyMethodList(target, &count);
        if (!methods) continue;
        for (unsigned int i = 0; i < count; i++) {
            NSString *selector = NSStringFromSelector(method_getName(methods[i]));
            if (selector.length == 0) continue;
            if (![self selectorLooksLikeAdControl:selector]) continue;
            if (FLEXingSuggestionSelectorUnsafe(selector)) continue;
            if ([seen containsObject:selector]) continue;

            const char *enc = method_getTypeEncoding(methods[i]);
            NSString *encoding = enc ? [NSString stringWithUTF8String:enc] : @"";
            FLEXingAdControlSuggestion *s = [self _suggestionForClassName:className
                                                                 selector:selector
                                                              encodingStr:encoding
                                                            isClassMethod:isClassMethod
                                                                     role:role];
            if (!s) continue;
            [seen addObject:selector];
            [result addObject:s];
        }
        free(methods);
    }

    [result sortUsingComparator:^NSComparisonResult(FLEXingAdControlSuggestion *a,
                                                    FLEXingAdControlSuggestion *b) {
        NSInteger pa = FLEXingSelectorPriority(a.selector);
        NSInteger pb = FLEXingSelectorPriority(b.selector);
        if (pa != pb) return pa < pb ? NSOrderedAscending : NSOrderedDescending;
        return [a.selector compare:b.selector];
    }];

    if (result.count > maxCount) {
        return [result subarrayWithRange:NSMakeRange(0, maxCount)];
    }
    return result;
}

/// 信息流数据源常见 getter：返回数组，供列表按条取数据。
static BOOL FLEXingSelectorLooksLikeDataArrayGetter(NSString *selector) {
    if (selector.length == 0 || [selector containsString:@":"]) return NO;
    NSString *lower = FLEXingLower(selector);
    if ([lower hasPrefix:@"set"] || [lower hasPrefix:@"_"]) return NO;

    NSArray<NSString *> *hints = @[
        @"array", @"list", @"items", @"datas", @"models", @"feeddata",
        @"feedlist", @"feeditems", @"feedmodels", @"listdata", @"dataarray",
        @"datalist", @"adlist", @"aditems", @"nativeads", @"feedads", @"sponsored",
        @"promoted", @"recommendlist",
        // 短剧 / 阅读流（红果一类）：剧集、章节、系列的数据出口常叫
        // episodeList / chapterList / seriesItems / dramaModels。
        @"episodes", @"chapters", @"series", @"dramas", @"storylist", @"videolist",
    ];
    for (NSString *hint in hints) {
        if ([lower containsString:hint]) return YES;
    }
    return NO;
}

+ (NSArray<FLEXingAdControlSuggestion *> *)dataFilterSuggestionsForClass:(Class)cls
                                                                maxCount:(NSUInteger)maxCount {
    if (!cls || maxCount == 0) return @[];
    // 系统框架不是目标 App 的广告；与 suggestionsForClass 保持同一收缩口径。
    if (!FLEXingAdClassInMainBundle(cls)) return @[];
    NSString *className = NSStringFromClass(cls);
    if (className.length == 0) return @[];
    if ([className hasPrefix:@"FLEX"] || [className hasPrefix:@"FHS"] ||
        [className hasPrefix:@"FlexPatch"]) {
        return @[];
    }

    // 视图类自己的数组属性不是信息流数据源，避免生成无关规则。
    Class viewCursor = cls;
    while (viewCursor) {
        if (viewCursor == [UIView class]) return @[];
        viewCursor = class_getSuperclass(viewCursor);
    }

    FLEXingAdControlRole role = [self classNameLooksLikePageController:className]
        ? FLEXingAdControlRolePage : FLEXingAdControlRoleDataModel;

    NSMutableArray<FLEXingAdControlSuggestion *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    Class cursor = cls;
    for (NSInteger depth = 0; cursor && depth < 3; depth++, cursor = class_getSuperclass(cursor)) {
        if (cursor == [NSObject class]) break;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cursor, &count);
        if (!methods) continue;

        for (unsigned int i = 0; i < count; i++) {
            NSString *selector = NSStringFromSelector(method_getName(methods[i]));
            if ([seen containsObject:selector]) continue;
            if (!FLEXingSelectorLooksLikeDataArrayGetter(selector)) continue;
            if (FLEXingSuggestionSelectorUnsafe(selector)) continue;

            const char *enc = method_getTypeEncoding(methods[i]);
            NSString *encoding = enc ? [NSString stringWithUTF8String:enc] : @"";
            char ret = encoding.length > 0 ? [encoding characterAtIndex:0] : 'v';
            if (ret != '@') continue;
            // 排除返回 block 的签名（@?）。
            if (encoding.length > 1 && [encoding characterAtIndex:1] == '?') continue;

            FLEXingAdControlSuggestion *s = [FLEXingAdControlSuggestion new];
            s.className = className;
            s.selector = selector;
            s.typeEncoding = encoding;
            s.isClassMethod = NO;
            s.role = role;
            s.authority = [self authorityForRole:role];
            s.action = FLEXingRuleActionFilterAdItems;
            s.valueType = FLEXingRuleValueTypeNull;
            s.value = nil;
            s.argumentIndex = 0;
            s.explanation = @"这是信息流的数据源数组：在这里按 isAd/adType 等字段过滤条目，广告行会直接从列表消失，不留空白行（数据层，最接近根治）。";
            s.riskText = @"中：只移除带广告标记的条目；没有广告时原样返回数组";

            [seen addObject:selector];
            [result addObject:s];
            if (result.count >= maxCount) break;
        }
        free(methods);
        if (result.count >= maxCount) break;
    }

    [result sortUsingComparator:^NSComparisonResult(FLEXingAdControlSuggestion *a,
                                                    FLEXingAdControlSuggestion *b) {
        NSInteger pa = FLEXingSelectorPriority(a.selector);
        NSInteger pb = FLEXingSelectorPriority(b.selector);
        if (pa != pb) return pa < pb ? NSOrderedAscending : NSOrderedDescending;
        return [a.selector compare:b.selector];
    }];
    return result;
}

// ─── 批次 1：信息流插入点识别（§6.3 F0）───────────────────────────────

static NSArray<NSString *> *FLEXingInsertionMutatorTokens(void) {
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"insert", @"addobject", @"addobjects", @"append", @"appenditem",
                   @"appenditems", @"merge", @"mergeitems", @"prepend", @"union",
                   @"addentries", @"additem", @"additems"];
    });
    return tokens;
}

/// 插入方法的判定：必须带参数（不含冒号的方法不可能接收待插入条目），
/// 不是 setter，命中 insert/addObject/append/merge 等词表。
/// 与 FLEXingSelectorLooksLikeDataArrayGetter（F1，无参 getter）刻意互斥，
/// 两者服务于不同的策略等级（F0 插入点 vs F1 数据源过滤）。
static BOOL FLEXingSelectorLooksLikeInsertionMutator(NSString *selector) {
    if (selector.length == 0 || ![selector containsString:@":"]) return NO;
    NSString *lower = FLEXingLower(selector);
    if ([lower hasPrefix:@"set"] || [lower hasPrefix:@"_"]) return NO;
    return FLEXingNameContainsAny(lower, FLEXingInsertionMutatorTokens());
}

/// 系统结构性方法黑名单：UIView 的 addSubview: / insertSubview: 等绝不能被当成
/// "插入数据条目"拦截，否则会直接破坏视图树、约束、手势等基础设施。
static BOOL FLEXingInsertionSelectorIsSystemStructural(NSString *selector) {
    NSString *lower = FLEXingLower(selector);
    NSArray<NSString *> *blocked = @[
        @"addsubview", @"insertsubview", @"addlayoutguide", @"addconstraint",
        @"addgesturerecognizer", @"addobserver", @"addchildviewcontroller",
        @"addanimation", @"addsublayer", @"insertsublayer", @"addarrangedsubview"
    ];
    for (NSString *b in blocked) {
        if ([lower hasPrefix:b]) return YES;
    }
    return NO;
}

+ (NSArray<FLEXingAdControlSuggestion *> *)insertionSuggestionsForClass:(Class)cls
                                                                maxCount:(NSUInteger)maxCount {
    if (!cls || maxCount == 0) return @[];
    // 系统框架不是目标 App 的广告；与 suggestionsForClass 保持同一收缩口径。
    if (!FLEXingAdClassInMainBundle(cls)) return @[];
    NSString *className = NSStringFromClass(cls);
    if (className.length == 0) return @[];
    if ([className hasPrefix:@"FLEX"] || [className hasPrefix:@"FHS"] ||
        [className hasPrefix:@"FlexPatch"]) {
        return @[];
    }
    // 广告插入点应该落在数据层对象（dataSource/model/数组持有者）上，
    // 不是视图本身：宿主类是 UIView 及其子类时直接拒绝。
    Class viewCursor = cls;
    while (viewCursor) {
        if (viewCursor == [UIView class]) return @[];
        viewCursor = class_getSuperclass(viewCursor);
    }

    FLEXingAdControlRole role = [self classNameLooksLikePageController:className]
        ? FLEXingAdControlRolePage : FLEXingAdControlRoleDataModel;

    NSMutableArray<FLEXingAdControlSuggestion *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    Class cursor = cls;
    for (NSInteger depth = 0; cursor && depth < 3; depth++, cursor = class_getSuperclass(cursor)) {
        if (cursor == [NSObject class]) break;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cursor, &count);
        if (!methods) continue;

        for (unsigned int i = 0; i < count; i++) {
            NSString *selector = NSStringFromSelector(method_getName(methods[i]));
            if ([seen containsObject:selector]) continue;
            if (!FLEXingSelectorLooksLikeInsertionMutator(selector)) continue;
            if (FLEXingInsertionSelectorIsSystemStructural(selector)) continue;

            const char *enc = method_getTypeEncoding(methods[i]);
            NSString *encoding = enc ? [NSString stringWithUTF8String:enc] : @"";
            if (encoding.length == 0) continue;
            char ret = [encoding characterAtIndex:0];
            // 只接受插入语义明确的返回类型：void（最常见）或 BOOL（插入是否成功）。
            if (ret != 'v' && ret != 'B' && ret != 'c') continue;

            NSUInteger userArgCount = method_getNumberOfArguments(methods[i]) - 2;
            if (userArgCount == 0 || userArgCount > 2) continue;

            BOOL hasObjectArg = NO;
            BOOL allArgsWhitelisted = YES;
            for (NSUInteger a = 0; a < userArgCount; a++) {
                char *argType = method_copyArgumentType(methods[i], 2 + a);
                char at = argType ? argType[0] : '\0';
                free(argType);
                if (at == '@') {
                    hasObjectArg = YES;
                } else if (at != 'B' && at != 'c' && at != 'i' && at != 'l' && at != 'q' &&
                           at != 'I' && at != 'L' && at != 'Q' && at != 's') {
                    allArgsWhitelisted = NO;
                    break;
                }
            }
            if (!hasObjectArg || !allArgsWhitelisted) continue;

            FLEXingAdControlSuggestion *s = [FLEXingAdControlSuggestion new];
            s.className = className;
            s.selector = selector;
            s.typeEncoding = encoding;
            s.isClassMethod = NO;
            s.role = role;
            s.authority = [self authorityForRole:role];
            s.action = FLEXingRuleActionSkipAdInsertion;
            s.valueType = FLEXingRuleValueTypeVoid;
            s.value = nil;
            s.argumentIndex = 0;
            s.explanation = @"这是信息流的插入方法：当待插入条目命中广告标记字段时直接跳过，"
                             @"广告 model 不会进入数组，列表 diff 后对应 section/行直接不存在，不留空白（数据层，拦截插入点）。";
            s.riskText = @"中：仅对象参数命中广告标记的调用会被跳过，其余调用正常执行原实现";

            [seen addObject:selector];
            [result addObject:s];
            if (result.count >= maxCount) break;
        }
        free(methods);
        if (result.count >= maxCount) break;
    }

    [result sortUsingComparator:^NSComparisonResult(FLEXingAdControlSuggestion *a,
                                                    FLEXingAdControlSuggestion *b) {
        NSInteger pa = FLEXingSelectorPriority(a.selector);
        NSInteger pb = FLEXingSelectorPriority(b.selector);
        if (pa != pb) return pa < pb ? NSOrderedAscending : NSOrderedDescending;
        return [a.selector compare:b.selector];
    }];
    return result;
}

+ (NSArray<FLEXingAdControlSuggestion *> *)scanGlobalControlSuggestionsWithLimit:(NSUInteger)limit {
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return @[];

    NSMutableArray<FLEXingAdControlSuggestion *> *all = [NSMutableArray array];
    NSMutableSet<NSString *> *seenClass = [NSMutableSet set];

    for (unsigned int i = 0; i < classCount; i++) {
        @autoreleasepool {
            Class cls = classes[i];
            if (!cls) continue;
            NSString *className = NSStringFromClass(cls);
            if (className.length == 0) continue;
            if ([className hasPrefix:@"FLEX"] || [className hasPrefix:@"FHS"] ||
                [className hasPrefix:@"FlexPatch"]) {
                continue;
            }
            // 系统框架类即使名字里有 Splash / Launch，也不是目标 App 的开屏广告。
            if (!FLEXingAdClassInMainBundle(cls)) continue;
            if (![self classNameLooksLikeAdRelated:className]) continue;
            if ([seenClass containsObject:className]) continue;
            [seenClass addObject:className];

            FLEXingAdControlRole role = [self roleForClassName:className];
            if (role != FLEXingAdControlRoleManager &&
                role != FLEXingAdControlRoleDataModel &&
                role != FLEXingAdControlRolePage &&
                role != FLEXingAdControlRoleAdContainer) {
                continue;
            }
            NSMutableArray<FLEXingAdControlSuggestion *> *items =
                [NSMutableArray arrayWithArray:[self suggestionsForClass:cls maxCount:3]];
            // 插入式广告（剧集中间插广告 / 直播间 / 商品卡）的关键控制点通常是
            // 广告管理器 / 插入器的方法，而不是展示方法。全局扫描原来只看展示类
            // 模板，导致这类类名命中却找不到 insert/ad 方法；这里补一次插入点扫描。
            NSMutableSet<NSString *> *seenSelectors = [NSMutableSet set];
            for (FLEXingAdControlSuggestion *existing in items) {
                [seenSelectors addObject:existing.selector ?: @""];
            }
            for (FLEXingAdControlSuggestion *insertion in
                 [self insertionSuggestionsForClass:cls maxCount:2]) {
                if ([seenSelectors containsObject:insertion.selector ?: @""]) continue;
                [seenSelectors addObject:insertion.selector ?: @""];
                [items addObject:insertion];
            }
            if (items.count > 0) {
                [all addObjectsFromArray:items];
            }
        }
    }
    free(classes);

    [all sortUsingComparator:^NSComparisonResult(FLEXingAdControlSuggestion *a,
                                                 FLEXingAdControlSuggestion *b) {
        if (a.authority != b.authority) {
            return a.authority > b.authority ? NSOrderedAscending : NSOrderedDescending;
        }
        NSComparisonResult classCompare = [a.className compare:b.className];
        if (classCompare != NSOrderedSame) return classCompare;
        NSInteger pa = FLEXingSelectorPriority(a.selector);
        NSInteger pb = FLEXingSelectorPriority(b.selector);
        if (pa != pb) return pa < pb ? NSOrderedAscending : NSOrderedDescending;
        return [a.selector compare:b.selector];
    }];

    if (limit > 0 && all.count > limit) {
        NSMutableArray<FLEXingAdControlSuggestion *> *kept =
            [[all subarrayWithRange:NSMakeRange(0, limit)] mutableCopy];
        NSMutableSet<NSString *> *keys = [NSMutableSet set];
        for (FLEXingAdControlSuggestion *s in kept) {
            [keys addObject:[NSString stringWithFormat:@"%d|%@|%@",
                             s.isClassMethod ? 1 : 0, s.className, s.selector]];
        }
        // 启动链路的方法常常排不进前 120 条（被大量信息流 Manager 挤掉）。
        // 这里把被截断部分里的开屏方法补回来，交给探索页的「≤3 根点」收敛；
        // 不补的话，多 SDK App 里链路家族可能连一个候选都进不了。
        for (FLEXingAdControlSuggestion *s in all) {
            if (kept.count >= limit + 80) break;
            if (!FLEXingClassNameLooksLikeLaunch(s.className)) continue;
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                             s.isClassMethod ? 1 : 0, s.className, s.selector];
            if ([keys containsObject:key]) continue;
            [keys addObject:key];
            [kept addObject:s];
        }
        return kept;
    }
    return all;
}

/// 把一批候选按「家族去重 + 根点语义」排成启动链路。
/// 种子类 / 种子家族额外加权：屏上真实出现的开屏类优先级最高。
static NSArray<FLEXingAdControlSuggestion *> *FLEXingAdRankLaunchChain(
    NSArray<FLEXingAdControlSuggestion *> *suggestions,
    NSSet<NSString *> *seeds,
    NSSet<NSString *> *seedFamilies,
    NSUInteger limit) {
    if (limit == 0 || suggestions.count == 0) return @[];
    // 先由「开屏命名」的类反推整个链路家族，再按家族收人。这样
    // GDTSplashAd / GDTSplashAdImp / GDTSplashAdMediator 会归为同一族，
    // 且族里不带 splash/launch 字样的中转层方法也能进入候选——否则真正
    // 决定开屏不启动的方法常常就在这些中转层上，永远选不中。
    NSMutableSet<NSString *> *launchFamilies = [NSMutableSet set];
    if (seedFamilies.count > 0) [launchFamilies unionSet:seedFamilies];
    for (FLEXingAdControlSuggestion *s in suggestions) {
        if (s.className.length == 0) continue;
        if (!FLEXingClassNameLooksLikeLaunch(s.className)) continue;
        NSString *family = FLEXingAdFamilyKey(s.className);
        if (family.length > 0) [launchFamilies addObject:family];
    }
    if (launchFamilies.count == 0) return @[];

    NSMutableDictionary<NSString *, NSDictionary<NSString *, id> *> *bestByFamily =
        [NSMutableDictionary dictionary];
    for (FLEXingAdControlSuggestion *s in suggestions) {
        if (s.className.length == 0 || s.selector.length == 0) continue;
        NSString *family = FLEXingAdFamilyKey(s.className);
        if (family.length == 0) family = s.className.lowercaseString;
        BOOL launchNamed = FLEXingClassNameLooksLikeLaunch(s.className);
        if (![launchFamilies containsObject:family] && !launchNamed) continue;
        // 埋点 / 上报 / 曝光统计不是开关，拦掉不影响开屏显示，不占 3 个名额。
        if (FLEXingSelectorLooksLikeTracking(s.selector)) continue;
        BOOL seeded = [seeds containsObject:s.className] ||
                      (family.length > 0 && [seedFamilies containsObject:family]);
        NSInteger rootScore = FLEXingAdLaunchRootScore(s.selector, s.action);
        // 纯配置 setter（setAdType / setAdSize…）根点分可能为负：除非它就是
        // 屏上种子类的唯一线索，否则不放进链路。
        if (rootScore < 28 && !seeded) continue;
        NSInteger score = rootScore + MIN(MAX(s.authority, 0), 100) / 10;
        if (seeded) score += 1000;
        NSDictionary *existing = bestByFamily[family];
        if (existing && [existing[@"score"] integerValue] >= score) continue;
        bestByFamily[family] = @{@"score": @(score), @"suggestion": s};
    }

    NSArray<NSDictionary<NSString *, id> *> *ranked = [bestByFamily.allValues
        sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger sa = [a[@"score"] integerValue];
            NSInteger sb = [b[@"score"] integerValue];
            if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
            FLEXingAdControlSuggestion *x = a[@"suggestion"];
            FLEXingAdControlSuggestion *y = b[@"suggestion"];
            return [x.className compare:y.className];
        }];

    NSMutableArray<FLEXingAdControlSuggestion *> *out = [NSMutableArray array];
    for (NSDictionary *row in ranked) {
        FLEXingAdControlSuggestion *s = row[@"suggestion"];
        if (s) [out addObject:s];
        if (out.count >= limit) break;
    }
    return out;
}

static NSSet<NSString *> *FLEXingAdSeedFamilies(NSSet<NSString *> *seeds) {
    NSMutableSet<NSString *> *families = [NSMutableSet set];
    for (NSString *seed in seeds) {
        NSString *family = FLEXingAdFamilyKey(seed);
        if (family.length > 0) [families addObject:family];
    }
    return families;
}

+ (NSInteger)launchRootScoreForSelector:(NSString *)selector
                                 action:(FLEXingRuleAction)action {
    return FLEXingAdLaunchRootScore(selector ?: @"", action);
}

/// 从已有候选里收敛启动链路（探索页用：全局扫描结果已经拿到，不重复扫类表）。
+ (NSArray<FLEXingAdControlSuggestion *> *)launchChainFromSuggestions:(NSArray<FLEXingAdControlSuggestion *> *)suggestions
                                                          seedClasses:(NSArray<NSString *> *)seedClasses
                                                                limit:(NSUInteger)limit {
    NSSet<NSString *> *seeds = [NSSet setWithArray:seedClasses ?: @[]];
    return FLEXingAdRankLaunchChain(suggestions ?: @[], seeds,
                                    FLEXingAdSeedFamilies(seeds), limit);
}

/// 启动广告链路收敛：一个开屏实例通常有十几个同名族类（AdView / Button / Cache /
/// Download / Config / Controller…），但真正决定「广告出现 / 结束」的开关只有 1~3 个。
/// 这里按家族去重，再按根点语义排序，只输出最有决定性的 limit 条。
+ (NSArray<FLEXingAdControlSuggestion *> *)launchChainSuggestionsWithSeedClasses:(NSArray<NSString *> *)seedClasses
                                                                           limit:(NSUInteger)limit {
    if (limit == 0) return @[];
    NSSet<NSString *> *seeds = [NSSet setWithArray:seedClasses ?: @[]];
    // 同一家族的种子（XHLaunchAdImageView → xhlaunchad）也要视为命中：
    // 屏上看到的是族里的视图类，真正决定开关的往往是同族的 XHLaunchAd。
    NSSet<NSString *> *seedFamilies = FLEXingAdSeedFamilies(seeds);
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return @[];

    NSMutableArray<FLEXingAdControlSuggestion *> *all = [NSMutableArray array];
    NSMutableSet<NSString *> *seenClass = [NSMutableSet set];

    for (unsigned int i = 0; i < classCount; i++) {
        @autoreleasepool {
            Class cls = classes[i];
            if (!cls) continue;
            if (!FLEXingAdClassInMainBundle(cls)) continue;
            NSString *className = NSStringFromClass(cls);
            if (className.length == 0) continue;
            if ([className hasPrefix:@"FLEX"] || [className hasPrefix:@"FHS"] ||
                [className hasPrefix:@"FlexPatch"]) {
                continue;
            }
            if ([seenClass containsObject:className]) continue;
            [seenClass addObject:className];

            NSString *family = FLEXingAdFamilyKey(className);
            BOOL seeded = [seeds containsObject:className] ||
                          (family.length > 0 && [seedFamilies containsObject:family]);
            BOOL launchNamed = FLEXingClassNameLooksLikeLaunch(className);
            if (!launchNamed && !seeded) continue;
            // 非种子类还必须是广告相关类：避免 SNBLaunchModule / SNBStartupTool
            // 这类「启动流程但非广告」的业务类混进来。
            if (!seeded && ![self classNameLooksLikeAdRelated:className]) continue;

            // 开屏类多留几条：setup / load / show / 倒计时 / 结束经常同时存在，
            // 每类只取前几条容易把真正起决定作用的 setupLaunchAd 截掉。
            [all addObjectsFromArray:[self suggestionsForClass:cls maxCount:12]];
        }
    }
    free(classes);
    return FLEXingAdRankLaunchChain(all, seeds, seedFamilies, limit);
}

+ (NSArray<FLEXingAdControlSuggestion *> *)launchChainSuggestionsWithLimit:(NSUInteger)limit {
    return [self launchChainSuggestionsWithSeedClasses:nil limit:limit];
}

+ (FLEXingRule *)draftRuleFromSuggestion:(FLEXingAdControlSuggestion *)suggestion
                                bundleID:(NSString *)bundleID {
    if (!suggestion) return nil;
    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:bundleID ?: @""];
    rule.layer = FLEXingRuleLayerL1;
    rule.className = suggestion.className;
    rule.selector = suggestion.selector;
    rule.isClassMethod = suggestion.isClassMethod;
    rule.typeEncoding = suggestion.typeEncoding;
    rule.action = suggestion.action;
    rule.valueType = suggestion.valueType;
    rule.value = suggestion.value;
    rule.argumentIndex = suggestion.argumentIndex;
    rule.name = [NSString stringWithFormat:@"%@ %@", suggestion.isClassMethod ? @"+" : @"-",
                 suggestion.selector];
    rule.note = suggestion.explanation;
    rule.abiValidated = YES;
    NSString *unsupported = [FLEXingUnitEngine unsupportedReasonForTypeEncoding:suggestion.typeEncoding];
    if (unsupported) {
        rule.installStatus = [NSString stringWithFormat:@"⚠ %@", unsupported];
    }
    return rule;
}

#pragma mark - 方法用途 / 控制力（方法候选排序共用）

+ (NSString *)effectTextForSelector:(NSString *)selector action:(FLEXingRuleAction)action {
    switch (action) {
        case FLEXingRuleActionFilterAdItems:        return @"删除广告条目（列表不留空白）";
        case FLEXingRuleActionSkipAdInsertion:      return @"拦截插入（广告不进列表）";
        case FLEXingRuleActionAutoCleanAdSubviews:  return @"清扫广告子视图";
        case FLEXingRuleActionInvokeAdFinish:       return @"让广告提前结束";
        case FLEXingRuleActionPersistentHidden:     return @"类级持久隐藏（抗复用）";
        case FLEXingRuleActionHidden:               return @"隐藏元素并回收占位";
        case FLEXingRuleActionAlphaZero:            return @"透明化并回收占位";
        case FLEXingRuleActionRemoveFromSuperview:  return @"从父视图移除";
        case FLEXingRuleActionCollapseAdCell:       return @"广告 Cell 坍陷收行高";
        case FLEXingRuleActionHideWebAd:            return @"隐藏网页广告元素";
        case FLEXingRuleActionDisableInteraction:   return @"只禁用交互";
        case FLEXingRuleActionReclaimConstraints:
        case FLEXingRuleActionReclaimFrame:
        case FLEXingRuleActionReclaimRowHeight:     return @"旧版占位回收（已下线）";
        case FLEXingRuleActionBlockAdHosts:         return @"拦截广告域名（已下线）";
        default: break;
    }
    // 方法层动作（覆盖返回值 / 跳过 / 改参数 / 调用后覆盖）按 selector 语义归类：
    // 同一个 ReturnValue，作用在 numberOfRows 与作用在 isHidden 上完全不是一回事。
    NSString *lower = FLEXingLower(selector);
    if (lower.length == 0) return @"影响该控制点";
    if (FLEXingNameContainsAny(lower, @[@"loadad", @"loadrequest", @"request", @"preload", @"fetch",
                                        @"prepare", @"setupad", @"initad", @"startad"])) {
        return @"阻止广告创建";
    }
    if (FLEXingNameContainsAny(lower, @[@"numberof", @"rows", @"count", @"array", @"list",
                                        @"items", @"insert", @"append"])) {
        return @"控制条目 / 行数";
    }
    if (FLEXingNameContainsAny(lower, @[@"show", @"present", @"display", @"attemp", @"canpresent"])) {
        return @"阻止广告展示";
    }
    if (FLEXingNameContainsAny(lower, @[@"countdown", @"remaining", @"skiptime", @"skipsec",
                                        @"second", @"timer", @"interval"])) {
        return @"让广告提前结束";
    }
    if (FLEXingNameContainsAny(lower, @[@"skip", @"finish", @"dismiss", @"close", @"end"])) {
        return @"让广告提前结束";
    }
    if (FLEXingNameContainsAny(lower, @[@"hidden", @"hide", @"alpha", @"frame", @"height", @"constraint"])) {
        return @"只做视觉隐藏";
    }
    return @"影响该控制点";
}

+ (NSInteger)effectRankForSelector:(NSString *)selector action:(FLEXingRuleAction)action {
    NSString *text = [self effectTextForSelector:selector action:action];
    if ([text hasPrefix:@"删除广告条目"] || [text hasPrefix:@"拦截插入"] ||
        [text hasPrefix:@"控制条目"] || [text hasPrefix:@"阻止广告创建"]) {
        return 0;
    }
    if ([text hasPrefix:@"清扫"] || [text hasPrefix:@"让广告提前结束"] ||
        [text hasPrefix:@"阻止广告展示"] || [text hasPrefix:@"隐藏网页广告元素"]) {
        return 1;
    }
    if ([text hasPrefix:@"隐藏元素"] || [text hasPrefix:@"类级持久隐藏"] ||
        [text hasPrefix:@"透明化"] || [text hasPrefix:@"从父视图移除"] ||
        [text hasPrefix:@"广告 Cell 坍陷"]) {
        return 2;
    }
    if ([text hasPrefix:@"只做视觉隐藏"]) return 3;
    return 4;
}

+ (NSInteger)controlRankForSelector:(NSString *)selector typeEncoding:(NSString *)typeEncoding {
    NSString *lower = FLEXingLower(selector);
    NSString *enc = typeEncoding ?: @"";
    if ([enc containsString:@"NSArray"] || [enc containsString:@"NSMutableArray"] ||
        [lower containsString:@"numberof"] || [lower containsString:@"rows"] ||
        [lower containsString:@"count"] || [lower containsString:@"itemlist"]) {
        return 0;
    }
    if ([enc hasPrefix:@"B"] || [enc hasPrefix:@"c"] ||
        [lower containsString:@"show"] || [lower containsString:@"present"] ||
        [lower containsString:@"display"] || [lower containsString:@"load"] ||
        [lower containsString:@"request"] || [lower containsString:@"attemp"]) {
        return 1;
    }
    return 2;
}

+ (NSString *)controlTextForSelector:(NSString *)selector typeEncoding:(NSString *)typeEncoding {
    NSInteger rank = [self controlRankForSelector:selector typeEncoding:typeEncoding];
    if (rank == 0) return @"能直接控制条目 / 行数（广告不进列表、不留空白）";
    if (rank == 1) return @"能控制对象创建 / 展示";
    NSString *lower = FLEXingLower(selector);
    if (FLEXingNameContainsAny(lower, @[@"hidden", @"hide", @"alpha", @"frame", @"height", @"constraint"])) {
        return @"只能视觉隐藏（元素仍占位，F6 会再收行高）";
    }
    return @"只影响该方法自身的副作用";
}

@end