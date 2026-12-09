//
//  FLEXingAdSDKPresets.m
//  FlexPatch — 常见广告 SDK 的一键拦截预设
//
//  只收录「0~2 个简单参数」的方法：引擎阶段1不支持 block / 结构体参数，
//  带 completionHandler 的现代 API 无法 Hook，因此优先拦截真正发起加载的方法。
//

#import "FLEXingAdSDKPresets.h"
#import "FLEXingRuleStore.h"
#import "FLEXingTypeEncoding.h"
#import <objc/runtime.h>
#import <mach-o/dyld.h>

// ─── SDK 分组表（类名前缀 + 镜像关键词）─────────────────────────────────────

static NSArray<NSDictionary<NSString *, id> *> *FLEXingSDKGroups(void) {
    static NSArray *groups;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        groups = @[
            @{@"sdkKey": @"admob", @"displayName": @"Google AdMob",
              @"classPrefixes": @[@"GAD"],
              @"frameworkHints": @[@"GoogleMobileAds"]},
            @{@"sdkKey": @"pangle", @"displayName": @"穿山甲 / Pangle",
              @"classPrefixes": @[@"BU", @"PAG", @"CSJ"],
              @"frameworkHints": @[@"BUAdSDK", @"Pangle", @"CSJAdSDK"]},
            @{@"sdkKey": @"gdt", @"displayName": @"优量汇",
              // 2026-12-09：QAD/Qad/TGGDT = 腾讯视频 / QQ / 企鹅号内部的 GDT 封装（外部插件 31 类验证）。
              @"classPrefixes": @[@"GDT", @"QAD", @"Qad", @"TGGDT"],
              @"frameworkHints": @[@"GDTMobSDK"]},
            @{@"sdkKey": @"ks", @"displayName": @"快手",
              // 2026-12-09：裸「KS」会把 KSCrash / KSUserVip / KSChildrenLock 等误认成快手广告，
              // 收紧为快手联盟真实前缀（外部插件 10 个 KS 广告类全部覆盖）。
              @"classPrefixes": @[@"KSAd", @"KSSplash", @"KSFeedAd", @"KSInterstitial",
                                  @"KSRewardedVideo", @"KSRewardVideo", @"KSNativeExpress",
                                  @"KSFullscreen", @"KSDrawAd", @"KSNativeAd", @"KSBannerAd"],
              @"frameworkHints": @[@"KSAdSDK", @"Kwai"]},
            @{@"sdkKey": @"baidu", @"displayName": @"百度",
              // 2026-12-09：BDNC*Advertise* = 百度网盘 / 百度系 App 的开屏广告框架；
              // BD*Adapter / BDSplashAdLoader = 聚合层里的百度适配器（精确名，不用裸 BD）。
              @"classPrefixes": @[@"BaiduMob", @"BDM", @"BDNCAdvertise", @"BDNCSplashAdvertise",
                                  @"BDNCUIAdvertises", @"BDNCBUSplashAdvertise", @"BDNCPrologueAdvertise",
                                  @"BDNCMobileLeavesAdvertise", @"BDNCLastAdvertise",
                                  @"BDSplashAdapter", @"BDNativeAdapter", @"BDInterstitialAdapter",
                                  @"BDRewardVideoAdapter", @"BDFullVideoAdapter", @"BDSplashAdLoader",
                                  @"BDAdLoader"],
              @"frameworkHints": @[@"BaiduMobAdSDK"]},

            // ── 海外 / 聚合 ─────────────────────────────────────────────────
            @{@"sdkKey": @"applovin", @"displayName": @"AppLovin MAX",
              @"classPrefixes": @[@"ALSdk", @"MAAd", @"MAInterstitial", @"MARewarded",
                                  @"MAAdView", @"ALInterstitial", @"ALIncentivized"],
              @"frameworkHints": @[@"AppLovinSDK", @"AppLovin"]},
            @{@"sdkKey": @"mintegral", @"displayName": @"Mintegral",
              @"classPrefixes": @[@"MTG"],
              @"frameworkHints": @[@"MintegralAdSDK", @"MTGSDK"]},
            @{@"sdkKey": @"sigmob", @"displayName": @"Sigmob",
              // 2026-12-09：Sigmob 的 Wind 系列（不用裸 Wind，会命中 Window*）。
              @"classPrefixes": @[@"Sigmob", @"WindAd", @"WindSplash", @"WindReward",
                                  @"WindInterstitial", @"WindNative", @"WindIntersititial", @"SMAd"],
              @"frameworkHints": @[@"SigmobAdSDK", @"Sigmob"]},
            @{@"sdkKey": @"unityads", @"displayName": @"Unity Ads",
              @"classPrefixes": @[@"UnityAds", @"UADS"],
              @"frameworkHints": @[@"UnityAds", @"UnityAdsSDK"]},
            @{@"sdkKey": @"ironsource", @"displayName": @"ironSource",
              @"classPrefixes": @[@"IronSource", @"ISInterstitial", @"ISRewardedVideo",
                                  @"ISBanner", @"ISNativeAd"],
              @"frameworkHints": @[@"IronSource", @"IronSourceSDK"]},
            @{@"sdkKey": @"chartboost", @"displayName": @"Chartboost",
              @"classPrefixes": @[@"CHB", @"Chartboost"],
              @"frameworkHints": @[@"Chartboost"]},
            @{@"sdkKey": @"inmobi", @"displayName": @"InMobi",
              @"classPrefixes": @[@"IMInterstitial", @"IMBanner", @"IMNative", @"InMobi"],
              @"frameworkHints": @[@"InMobi"]},
            @{@"sdkKey": @"vungle", @"displayName": @"Vungle / Liftoff",
              @"classPrefixes": @[@"Vungle"],
              @"frameworkHints": @[@"VungleSDK", @"Vungle"]},
            @{@"sdkKey": @"topon", @"displayName": @"TopOn",
              @"classPrefixes": @[@"ATInterstitial", @"ATRewarded", @"ATBanner",
                                  @"ATNative", @"ATAdManager"],
              @"frameworkHints": @[@"AnyThinkSDK", @"TopOn"]},
            @{@"sdkKey": @"gromore", @"displayName": @"穿山甲 GroMore",
              // 2026-12-09：GroMore 新版 GM* 前缀（不用裸 GM）。
              @"classPrefixes": @[@"ABU", @"GMSplash", @"GMNativeExpress", @"GMReward",
                                  @"GMInterstitial", @"GMNativeAd", @"GMBannerAd"],
              @"frameworkHints": @[@"Ads-CN", @"ABUAdSDK"]},

            // ── 国内厂商 ────────────────────────────────────────────────────
            @{@"sdkKey": @"huawei", @"displayName": @"华为广告",
              @"classPrefixes": @[@"PPS", @"HwAds"],
              @"frameworkHints": @[@"HMSAds", @"HiAd"]},
            @{@"sdkKey": @"xiaomi", @"displayName": @"小米广告",
              @"classPrefixes": @[@"MiAd"],
              @"frameworkHints": @[@"MiAdSDK"]},

            // ── 2026-12-09 外部插件规则 v2 补充（SDK 类覆盖 201 → 310 / 338，0 新增误判）──
            @{@"sdkKey": @"jd", @"displayName": @"京东广告 JAD",
              @"classPrefixes": @[@"JAD", @"JDSplashAdapter", @"JDBannerAdapter",
                                  @"JDInterstitialAdapter", @"JDExpressFeedAdapter"],
              @"frameworkHints": @[@"JADYun", @"JADYunSDK"]},
            @{@"sdkKey": @"tanx", @"displayName": @"阿里 Tanx",
              @"classPrefixes": @[@"Tanx", @"ALISplashAdapter", @"ALIInterstitialAdapter"],
              @"frameworkHints": @[@"TanxSDK"]},
            @{@"sdkKey": @"wh", @"displayName": @"聚合 WH",
              @"classPrefixes": @[@"WHAD", @"WHAd", @"WH_BUAD", @"WH_GM", @"WH_HYAD",
                                  @"WH_HYInterstitial", @"WHBase", @"WHTanx", @"WHNativeSplash",
                                  @"WHDrawVideo", @"WHVideoPatch", @"WHFullVideoAd",
                                  @"WHRewardVideoAd", @"WHTemplateInterstitialAd"],
              @"frameworkHints": @[@"WHAdSDK"]},
            @{@"sdkKey": @"ms", @"displayName": @"聚合 MS（美数）",
              @"classPrefixes": @[@"MSAd", @"MSSplash", @"MSBD", @"MSBU", @"MSBaseAd"],
              @"frameworkHints": @[@"MSAdSDK"]},
            @{@"sdkKey": @"adjg", @"displayName": @"聚合 ADJg / BeiZi / NAD / QS",
              @"classPrefixes": @[@"ADJg", @"ADSuyi", @"BeiZi", @"NADNative", @"NADLaunch",
                                  @"NADSplash", @"QSSplashAdapter", @"QSFullVideoAdapter",
                                  @"QSInterstitialAdapter", @"QSRewardVideoAdapter",
                                  @"QSNativeInterstitialAdapter", @"QSQADSplash"],
              @"frameworkHints": @[@"ADJgSDK", @"BeiZiSDK", @"ADSuyiSDK"]},
        ];
    });
    return groups;
}

// ─── 运行时类 / 镜像快照（进程内只扫一次）───────────────────────────────────

static NSArray<NSString *> *gFLEXingRuntimeClassNames;
static NSDictionary<NSString *, NSString *> *gFLEXingImageByClassName;
static NSArray<NSString *> *gFLEXingBundleImagePaths;

static void FLEXingLoadRuntimeSnapshot(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSString *> *images = [NSMutableDictionary dictionary];

        int classCount = objc_getClassList(NULL, 0);
        if (classCount > 0) {
            Class *classes = (Class *)malloc(sizeof(Class) * (NSUInteger)classCount);
            if (classes) {
                classCount = objc_getClassList(classes, classCount);
                for (int i = 0; i < classCount; i++) {
                    Class cls = classes[i];
                    if (!cls) continue;
                    const char *image = class_getImageName(cls);
                    if (!image) continue;
                    NSString *path = [NSString stringWithUTF8String:image];
                    if (!path) continue;
                    // 只看当前 App bundle（含内嵌 Frameworks）里的类。
                    if (bundlePath.length > 0 && ![path hasPrefix:bundlePath]) continue;
                    NSString *name = NSStringFromClass(cls);
                    if (name.length == 0) continue;
                    [names addObject:name];
                    images[name] = path;
                }
                free(classes);
            }
        }

        NSMutableOrderedSet<NSString *> *imagePaths = [NSMutableOrderedSet orderedSet];
        @try {
            uint32_t imageCount = _dyld_image_count();
            for (uint32_t i = 0; i < imageCount; i++) {
                const char *name = _dyld_get_image_name(i);
                if (!name) continue;
                NSString *path = [NSString stringWithUTF8String:name];
                if (path.length == 0) continue;
                if (bundlePath.length > 0 && ![path hasPrefix:bundlePath]) continue;
                [imagePaths addObject:path];
            }
        } @catch (NSException *exception) {
            // _dyld_* 在个别环境不可用；降级为仅类检测。
        }

        gFLEXingRuntimeClassNames = [names copy];
        gFLEXingImageByClassName = [images copy];
        gFLEXingBundleImagePaths = [imagePaths.array copy];
    });
}

@implementation FLEXingAdSDKPresets

+ (NSArray<NSDictionary<NSString *, id> *> *)allPresets {
    return @[
        // ── Google AdMob ─────────────────────────────────────────────────────
        @{@"sdk": @"Google AdMob", @"sdkKey": @"admob", @"className": @"GADBannerView",
          @"selector": @"loadRequest:", @"note": @"横幅 / 原生广告请求"},
        @{@"sdk": @"Google AdMob", @"sdkKey": @"admob", @"className": @"GADInterstitialAd",
          @"selector": @"loadWithAdUnitID:request:completionHandler:",
          @"note": @"插屏广告（参数含 block，通常无法安装）"},

        // ── 穿山甲 / Pangle ─────────────────────────────────────────────────
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"BUAdSDKManager",
          @"selector": @"setAppID:", @"note": @"SDK 初始化（类方法）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"BUNativeAd",
          @"selector": @"loadAdData", @"note": @"信息流原生广告加载"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"BUNativeExpressAdManager",
          @"selector": @"loadAdData", @"note": @"模板渲染广告加载"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"BUSplashAd",
          @"selector": @"loadAdData", @"note": @"开屏广告加载"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"BUNativeExpressFullscreenVideoAd",
          @"selector": @"loadAdData", @"note": @"全屏视频广告加载"},

        // ── 优量汇 ──────────────────────────────────────────────────────────
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTUnifiedNativeAd",
          @"selector": @"loadAdData", @"note": @"信息流原生广告加载"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTNativeExpressAd",
          @"selector": @"loadAd:", @"note": @"模板渲染广告加载"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTSplashAd",
          @"selector": @"loadAdAndShowInWindow:", @"note": @"开屏广告加载并展示"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTInterstitialAd",
          @"selector": @"loadAd", @"note": @"插屏广告加载"},

        // ── 快手 ────────────────────────────────────────────────────────────
        @{@"sdk": @"快手", @"sdkKey": @"ks", @"className": @"KSAdNativeAd",
          @"selector": @"loadAdData", @"note": @"信息流广告加载"},
        @{@"sdk": @"快手", @"sdkKey": @"ks", @"className": @"KSSplashAdView",
          @"selector": @"loadAdData", @"note": @"开屏广告加载"},

        // ── 百度 ────────────────────────────────────────────────────────────
        @{@"sdk": @"百度", @"sdkKey": @"baidu", @"className": @"BaiduMobAdNative",
          @"selector": @"requestNativeAds", @"note": @"信息流广告请求"},
        @{@"sdk": @"百度", @"sdkKey": @"baidu", @"className": @"BaiduMobAdInterstitial",
          @"selector": @"loadAd", @"note": @"插屏广告加载"},

        // ── AppLovin MAX ────────────────────────────────────────────────────
        @{@"sdk": @"AppLovin MAX", @"sdkKey": @"applovin", @"className": @"MAInterstitialAd",
          @"selector": @"loadAd", @"note": @"插屏广告加载"},
        @{@"sdk": @"AppLovin MAX", @"sdkKey": @"applovin", @"className": @"MARewardedAd",
          @"selector": @"loadAd", @"note": @"激励视频加载"},
        @{@"sdk": @"AppLovin MAX", @"sdkKey": @"applovin", @"className": @"MAAdView",
          @"selector": @"loadAd", @"note": @"横幅 / 自适应广告加载"},
        @{@"sdk": @"AppLovin MAX", @"sdkKey": @"applovin", @"className": @"ALInterstitialAd",
          @"selector": @"show", @"note": @"旧版插屏展示"},

        // ── Mintegral ───────────────────────────────────────────────────────
        @{@"sdk": @"Mintegral", @"sdkKey": @"mintegral", @"className": @"MTGInterstitialAd",
          @"selector": @"loadAd", @"note": @"插屏广告加载"},
        @{@"sdk": @"Mintegral", @"sdkKey": @"mintegral", @"className": @"MTGSplashAD",
          @"selector": @"loadAd", @"note": @"开屏广告加载"},

        // ── Sigmob ──────────────────────────────────────────────────────────
        @{@"sdk": @"Sigmob", @"sdkKey": @"sigmob", @"className": @"SigmobInterstitialAd",
          @"selector": @"loadAd", @"note": @"插屏广告加载"},
        @{@"sdk": @"Sigmob", @"sdkKey": @"sigmob", @"className": @"SigmobRewardedVideoAd",
          @"selector": @"loadAd", @"note": @"激励视频加载"},
        @{@"sdk": @"Sigmob", @"sdkKey": @"sigmob", @"className": @"SigmobSplashAd",
          @"selector": @"loadAd", @"note": @"开屏广告加载"},

        // ── Unity Ads ───────────────────────────────────────────────────────
        @{@"sdk": @"Unity Ads", @"sdkKey": @"unityads", @"className": @"UnityAds",
          @"selector": @"show:", @"note": @"广告展示（类方法）"},
        @{@"sdk": @"Unity Ads", @"sdkKey": @"unityads", @"className": @"UnityAds",
          @"selector": @"isReady:", @"note": @"广告就绪判断（类方法，返回 NO）"},

        // ── ironSource ──────────────────────────────────────────────────────
        @{@"sdk": @"ironSource", @"sdkKey": @"ironsource", @"className": @"IronSource",
          @"selector": @"showInterstitialWithViewController:", @"note": @"插屏展示（类方法）"},
        @{@"sdk": @"ironSource", @"sdkKey": @"ironsource", @"className": @"IronSource",
          @"selector": @"showRewardedVideoWithViewController:", @"note": @"激励视频展示（类方法）"},
        @{@"sdk": @"ironSource", @"sdkKey": @"ironsource", @"className": @"IronSource",
          @"selector": @"isInterstitialReady", @"note": @"插屏就绪判断（返回 NO）"},
        @{@"sdk": @"ironSource", @"sdkKey": @"ironsource", @"className": @"IronSource",
          @"selector": @"isRewardedVideoAvailable", @"note": @"激励视频就绪判断（返回 NO）"},

        // ── Chartboost ──────────────────────────────────────────────────────
        @{@"sdk": @"Chartboost", @"sdkKey": @"chartboost", @"className": @"CHBInterstitial",
          @"selector": @"cache", @"note": @"插屏预加载"},
        @{@"sdk": @"Chartboost", @"sdkKey": @"chartboost", @"className": @"CHBRewarded",
          @"selector": @"cache", @"note": @"激励视频预加载"},
        @{@"sdk": @"Chartboost", @"sdkKey": @"chartboost", @"className": @"Chartboost",
          @"selector": @"showInterstitial:", @"note": @"插屏展示（类方法）"},
        @{@"sdk": @"Chartboost", @"sdkKey": @"chartboost", @"className": @"Chartboost",
          @"selector": @"showRewardedVideo:", @"note": @"激励视频展示（类方法）"},

        // ── InMobi ──────────────────────────────────────────────────────────
        @{@"sdk": @"InMobi", @"sdkKey": @"inmobi", @"className": @"IMInterstitial",
          @"selector": @"load", @"note": @"插屏广告加载"},
        @{@"sdk": @"InMobi", @"sdkKey": @"inmobi", @"className": @"IMBanner",
          @"selector": @"load", @"note": @"横幅广告加载"},
        @{@"sdk": @"InMobi", @"sdkKey": @"inmobi", @"className": @"IMNative",
          @"selector": @"load", @"note": @"原生广告加载"},

        // ── Vungle / Liftoff ────────────────────────────────────────────────
        @{@"sdk": @"Vungle / Liftoff", @"sdkKey": @"vungle", @"className": @"VungleSDK",
          @"selector": @"loadAd:options:", @"note": @"广告预加载"},

        // ── TopOn ───────────────────────────────────────────────────────────
        @{@"sdk": @"TopOn", @"sdkKey": @"topon", @"className": @"ATInterstitial",
          @"selector": @"loadAd", @"note": @"插屏广告加载"},
        @{@"sdk": @"TopOn", @"sdkKey": @"topon", @"className": @"ATRewardedVideo",
          @"selector": @"loadAd", @"note": @"激励视频加载"},
        @{@"sdk": @"TopOn", @"sdkKey": @"topon", @"className": @"ATBannerView",
          @"selector": @"loadAd", @"note": @"横幅广告加载"},

        // ── 穿山甲 GroMore ──────────────────────────────────────────────────
        @{@"sdk": @"穿山甲 GroMore", @"sdkKey": @"gromore", @"className": @"ABUInterstitialAd",
          @"selector": @"loadAdData", @"note": @"插屏广告加载"},
        @{@"sdk": @"穿山甲 GroMore", @"sdkKey": @"gromore", @"className": @"ABURewardedVideoAd",
          @"selector": @"loadAdData", @"note": @"激励视频加载"},
        @{@"sdk": @"穿山甲 GroMore", @"sdkKey": @"gromore", @"className": @"ABUSplashAd",
          @"selector": @"loadAdData", @"note": @"开屏广告加载"},
        @{@"sdk": @"穿山甲 GroMore", @"sdkKey": @"gromore", @"className": @"ABUNativeAdsManager",
          @"selector": @"loadAdData", @"note": @"信息流广告加载"},

        // ── 华为广告 ────────────────────────────────────────────────────────
        @{@"sdk": @"华为广告", @"sdkKey": @"huawei", @"className": @"PPSSplashAdLoader",
          @"selector": @"loadAd", @"note": @"开屏广告加载"},
        @{@"sdk": @"华为广告", @"sdkKey": @"huawei", @"className": @"PPSInterstitialAd",
          @"selector": @"loadAd", @"note": @"插屏广告加载"},
        @{@"sdk": @"华为广告", @"sdkKey": @"huawei", @"className": @"PPSNativeAd",
          @"selector": @"loadAd", @"note": @"原生广告加载"},

        // ── 小米广告 ────────────────────────────────────────────────────────
        @{@"sdk": @"小米广告", @"sdkKey": @"xiaomi", @"className": @"MiAdInterstitialAd",
          @"selector": @"loadAd", @"note": @"插屏广告加载"},
        @{@"sdk": @"小米广告", @"sdkKey": @"xiaomi", @"className": @"MiAdSplashAd",
          @"selector": @"loadAd", @"note": @"开屏广告加载"},

        // ── 2026-12-09 外部插件规则 v2：已验证的 SDK 控制点 ──────────────────────
        // isAdValid / adValid 是三方插件最常用、风险最低的 SDK 控制点（195 次）：
        // 无参 BOOL，返回 NO 后 SDK / 聚合层认为「广告不可展示」，直接走无广告分支。
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTSplashAd",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTRewardVideoAd",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTUnifiedInterstitialAd",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTNativeExpressAdView",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTNativeExpressAdViewImp",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTSplashAdImp",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTSplashAdAdapter",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTSplashAdMediator",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTRewardVideoAdAdapter",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTRewardVideoAdMediator",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTRewardVideoAdImp",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTUnifiedInterstitialAdImp",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTUnifiedInterstitialAdAdapter",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTUnifiedInterstitialAdMediator",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTUnifiedBannerAdMediator",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTRewardVideoAd",
          @"selector": @"loadAd", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTSplashAd",
          @"selector": @"loadAd", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"优量汇", @"sdkKey": @"gdt", @"className": @"GDTUnifiedNativeAdImp",
          @"selector": @"loadAd", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"CSJSplashView",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"CSJNativeExpressRewardedVideoAd",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"CSJNativeExpressFullscreenVideoAd",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"BUSplashAdView",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"BUNativeExpressSplashView",
          @"selector": @"isAdValid", @"note": @"广告有效性判定 → NO（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"CSJSplashAd",
          @"selector": @"loadAdData", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"CSJNativeAd",
          @"selector": @"loadAdData", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"CSJNativeExpressAdManager",
          @"selector": @"loadAdData", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"CSJNativeExpressBannerView",
          @"selector": @"loadAdData", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"CSJNativeExpressRewardedVideoAd",
          @"selector": @"loadAdData", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"CSJSplashViewModel",
          @"selector": @"loadAdData", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"穿山甲 / Pangle", @"sdkKey": @"pangle", @"className": @"CSJAdSlot",
          @"selector": @"setAdType:", @"note": @"广告位类型写入（外部插件验证 8 次）"},
        @{@"sdk": @"穿山甲 GroMore", @"sdkKey": @"gromore", @"className": @"ABUSplashAd",
          @"selector": @"loadAdData", @"note": @"开屏加载（外部插件验证）"},
        @{@"sdk": @"聚合 WH", @"sdkKey": @"wh", @"className": @"WHBaseAd",
          @"selector": @"isAdValid", @"note": @"聚合层广告有效性 → NO（外部插件验证）"},
        @{@"sdk": @"聚合 WH", @"sdkKey": @"wh", @"className": @"WHBaseAd",
          @"selector": @"adValid", @"note": @"聚合层广告有效性 → NO（外部插件验证）"},
        @{@"sdk": @"聚合 WH", @"sdkKey": @"wh", @"className": @"WH_BUADExpressBannerAdapter",
          @"selector": @"isAdValid", @"note": @"聚合层广告有效性 → NO（外部插件验证）"},
        @{@"sdk": @"聚合 WH", @"sdkKey": @"wh", @"className": @"WH_BUADExpressFeedAdapter",
          @"selector": @"isAdValid", @"note": @"聚合层广告有效性 → NO（外部插件验证）"},
        @{@"sdk": @"聚合 WH", @"sdkKey": @"wh", @"className": @"WHADFullVideo",
          @"selector": @"isAdValid", @"note": @"聚合层广告有效性 → NO（外部插件验证）"},
        @{@"sdk": @"聚合 WH", @"sdkKey": @"wh", @"className": @"WHADSplash",
          @"selector": @"isAdValid", @"note": @"聚合层广告有效性 → NO（外部插件验证）"},
        @{@"sdk": @"聚合 WH", @"sdkKey": @"wh", @"className": @"WHADRewardedVideo",
          @"selector": @"isAdValid", @"note": @"聚合层广告有效性 → NO（外部插件验证）"},
        @{@"sdk": @"聚合 WH", @"sdkKey": @"wh", @"className": @"WHADInterstitial",
          @"selector": @"isAdValid", @"note": @"聚合层广告有效性 → NO（外部插件验证）"},
        @{@"sdk": @"聚合 WH", @"sdkKey": @"wh", @"className": @"WHADNativeInterstitial",
          @"selector": @"isAdValid", @"note": @"聚合层广告有效性 → NO（外部插件验证）"},
        @{@"sdk": @"聚合 WH", @"sdkKey": @"wh", @"className": @"WHADDrawVideo",
          @"selector": @"isAdValid", @"note": @"聚合层广告有效性 → NO（外部插件验证）"},
        @{@"sdk": @"聚合 MS（美数）", @"sdkKey": @"ms", @"className": @"MSSplashAd",
          @"selector": @"loadAd", @"note": @"开屏加载（外部插件验证）"},
        @{@"sdk": @"聚合 MS（美数）", @"sdkKey": @"ms", @"className": @"MSAdSplash",
          @"selector": @"loadAd", @"note": @"开屏加载（外部插件验证）"},
        @{@"sdk": @"京东广告 JAD", @"sdkKey": @"jd", @"className": @"JADSplashView",
          @"selector": @"loadAd", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"京东广告 JAD", @"sdkKey": @"jd", @"className": @"JADNativeAd",
          @"selector": @"loadAd", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"京东广告 JAD", @"sdkKey": @"jd", @"className": @"JADInterstitialAd",
          @"selector": @"loadAd", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"快手", @"sdkKey": @"ks", @"className": @"KSSplashAdView",
          @"selector": @"loadAdData", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"快手", @"sdkKey": @"ks", @"className": @"KSRewardVideoAd",
          @"selector": @"loadAdData", @"note": @"广告加载（外部插件验证）"},
        @{@"sdk": @"快手", @"sdkKey": @"ks", @"className": @"KSInterstitialAd",
          @"selector": @"loadAdData", @"note": @"广告加载（外部插件验证）"},
    ];
}

+ (nullable NSString *)sdkNameForClassName:(NSString *)className {
    if (className.length == 0) return nil;
    for (NSDictionary<NSString *, id> *group in FLEXingSDKGroups()) {
        for (NSString *prefix in group[@"classPrefixes"]) {
            if ([className hasPrefix:prefix]) return group[@"displayName"];
        }
    }
    return nil;
}

/// 只读方法列表找方法（本类）。
static Method FLEXingPresetOwnMethod(Class cls, SEL sel) {
    if (!cls) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) {
            found = methods[i];
            break;
        }
    }
    free(methods);
    return found;
}

/// 沿继承链找方法。全程只用 class_copyMethodList / class_getSuperclass：
/// 绝不在后台线程调用 class_getInstanceMethod / class_getClassMethod —— 它们会走
/// lookUpImpOrForward → resolveInstanceMethod: → +initialize（§8 铁律；静听/茄子/菜鸟的
/// watchdog 0x8BADF00D 事故根因之一就是后台线程抢跑 +initialize / dispatch_once）。
static Method FLEXingPresetMethodUpChain(Class cls, SEL sel) {
    NSInteger guard = 0;
    while (cls && guard++ < 16) {
        Method found = FLEXingPresetOwnMethod(cls, sel);
        if (found) return found;
        cls = class_getSuperclass(cls);
    }
    return NULL;
}

/// 校验单个预设：类 + 方法 + 签名都可用时才返回可安装条目。
+ (NSDictionary<NSString *, id> *)_validatedPreset:(NSDictionary<NSString *, id> *)preset {
    NSString *className = preset[@"className"];
    NSString *selectorName = preset[@"selector"];
    if (className.length == 0 || selectorName.length == 0) return nil;

    // NSClassFromString 只查类表，不触发 +initialize。
    Class cls = NSClassFromString(className);
    if (!cls) return nil;

    SEL sel = NSSelectorFromString(selectorName);
    // 不要用 [cls respondsToSelector:] / class_get*Method —— 它们会触发 +initialize 与
    // resolveInstanceMethod:；智能分析在后台队列调用本方法，若 SDK 类的 +initialize 里
    // 创建了 UIKit 视图，会因主队列断言直接闪退。只读方法列表（含父类链）。
    // 1.7.31：原注释声称「直接查方法列表」，实际调用的仍是 class_getClassMethod /
    // class_getInstanceMethod，这里把实现改成与注释一致。
    Method classMethod = FLEXingPresetMethodUpChain(object_getClass(cls), sel);
    Method instanceMethod = FLEXingPresetMethodUpChain(cls, sel);
    BOOL isClassMethod = (classMethod != NULL);
    Method method = isClassMethod ? classMethod : instanceMethod;
    if (!method) return nil;

    const char *encoding = method_getTypeEncoding(method);
    if (!encoding) return nil;

    NSString *typeEncoding = [NSString stringWithUTF8String:encoding] ?: @"";
    if ([FLEXingTypeEncoding unsupportedReasonForTypeEncoding:typeEncoding]) return nil;

    NSMutableDictionary *entry = [preset mutableCopy];
    entry[@"isClassMethod"] = @(isClassMethod);
    entry[@"typeEncoding"] = typeEncoding;
    return entry;
}

+ (NSArray<NSDictionary<NSString *, id> *> *)availablePresets {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSMutableArray<NSDictionary<NSString *, id> *> *result = [NSMutableArray array];
    for (FLEXingSDKPresence *presence in [self detectPresencesForBundle:bundleID]) {
        if (!presence.isIntegrated) continue;
        [result addObjectsFromArray:presence.pendingPresets];
    }
    return result;
}

+ (NSArray<FLEXingSDKPresence *> *)detectPresencesForBundle:(NSString *)bundleID {
    FLEXingLoadRuntimeSnapshot();

    NSDictionary<NSString *, FLEXingRule *> *rulesByKey =
        [FLEXingRuleLookup rulesByDeduplicationKeyForBundle:bundleID ?: @""];
    NSArray<NSDictionary<NSString *, id> *> *presets = [self allPresets];

    NSMutableArray<FLEXingSDKPresence *> *result = [NSMutableArray array];

    for (NSDictionary<NSString *, id> *group in FLEXingSDKGroups()) {
        NSString *sdkKey = group[@"sdkKey"];
        NSArray<NSString *> *prefixes = group[@"classPrefixes"];
        NSArray<NSString *> *hints = group[@"frameworkHints"];

        NSMutableArray<NSString *> *matched = [NSMutableArray array];
        NSInteger classCount = 0;
        for (NSString *className in gFLEXingRuntimeClassNames) {
            BOOL hit = NO;
            for (NSString *prefix in prefixes) {
                if ([className hasPrefix:prefix]) { hit = YES; break; }
            }
            if (!hit) continue;
            classCount++;
            if (matched.count < 40) [matched addObject:className];
        }

        NSMutableOrderedSet<NSString *> *paths = [NSMutableOrderedSet orderedSet];
        for (NSString *className in matched) {
            NSString *path = gFLEXingImageByClassName[className];
            if (path.length > 0) [paths addObject:path];
        }
        BOOL frameworkHit = NO;
        for (NSString *path in gFLEXingBundleImagePaths) {
            for (NSString *hint in hints) {
                if ([path rangeOfString:hint].location != NSNotFound) {
                    [paths addObject:path];
                    frameworkHit = YES;
                    break;
                }
            }
        }

        FLEXingSDKConfidence confidence = FLEXingSDKConfidenceNone;
        if (classCount >= 2 && frameworkHit) {
            confidence = FLEXingSDKConfidenceStrong;
        } else if (classCount >= 2) {
            confidence = FLEXingSDKConfidenceMedium;
        } else if (classCount == 1) {
            confidence = FLEXingSDKConfidenceWeak;
        }

        // 该类 + 方法 + 签名都可用、且属于本 SDK 的预设。
        NSMutableArray<NSDictionary<NSString *, id> *> *validated = [NSMutableArray array];
        NSMutableArray<NSDictionary<NSString *, id> *> *pending = [NSMutableArray array];
        for (NSDictionary<NSString *, id> *preset in presets) {
            if (![preset[@"sdkKey"] isEqualToString:sdkKey]) continue;
            NSDictionary<NSString *, id> *entry = [self _validatedPreset:preset];
            if (!entry) continue;
            [validated addObject:entry];

            FLEXingRule *probe = [FLEXingRule newLocalRuleForBundle:bundleID ?: @""];
            probe.layer = FLEXingRuleLayerL1;
            probe.className = entry[@"className"];
            probe.selector = entry[@"selector"];
            probe.isClassMethod = [entry[@"isClassMethod"] boolValue];
            NSString *key = [probe deduplicationKey];
            if (key.length == 0 || !rulesByKey[key]) {
                [pending addObject:entry];
            }
        }

        FLEXingSDKPresence *presence = [FLEXingSDKPresence new];
        presence.sdkKey = sdkKey;
        presence.displayName = group[@"displayName"];
        presence.confidence = confidence;
        presence.matchedClasses = matched;
        presence.classCount = classCount;
        presence.frameworkPaths = paths.array;
        presence.presets = validated;
        presence.pendingPresets = pending;
        presence.addedCount = (NSInteger)validated.count - (NSInteger)pending.count;
        presence.isIntegrated = (confidence != FLEXingSDKConfidenceNone);
        [result addObject:presence];
    }

    [result sortUsingComparator:^NSComparisonResult(FLEXingSDKPresence *a, FLEXingSDKPresence *b) {
        if (a.confidence == b.confidence) {
            return [a.displayName compare:b.displayName];
        }
        return a.confidence > b.confidence ? NSOrderedAscending : NSOrderedDescending;
    }];
    return result;
}

@end
