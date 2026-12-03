//
//  FLEXingAdSDKPresets.m
//  FlexPatch — 常见广告 SDK 的一键拦截预设
//
//  只收录「0~2 个简单参数」的方法：引擎阶段1不支持 block / 结构体参数，
//  带 completionHandler 的现代 API 无法 Hook，因此优先拦截真正发起加载的方法。
//

#import "FLEXingAdSDKPresets.h"
#import "FLEXingTypeEncoding.h"
#import <objc/runtime.h>

@implementation FLEXingAdSDKPresets

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)allPresets {
    return @[
        // ── Google AdMob ─────────────────────────────────────────────────────
        @{@"sdk": @"Google AdMob", @"className": @"GADBannerView",
          @"selector": @"loadRequest:", @"note": @"横幅 / 原生广告请求"},
        @{@"sdk": @"Google AdMob", @"className": @"GADInterstitialAd",
          @"selector": @"loadWithAdUnitID:request:completionHandler:",
          @"note": @"插屏广告（参数含 block，通常无法安装）"},

        // ── 穿山甲 / Pangle ─────────────────────────────────────────────────
        @{@"sdk": @"穿山甲", @"className": @"BUAdSDKManager",
          @"selector": @"setAppID:", @"note": @"SDK 初始化（类方法）"},
        @{@"sdk": @"穿山甲", @"className": @"BUNativeAd",
          @"selector": @"loadAdData", @"note": @"信息流原生广告加载"},
        @{@"sdk": @"穿山甲", @"className": @"BUNativeExpressAdManager",
          @"selector": @"loadAdData", @"note": @"模板渲染广告加载"},
        @{@"sdk": @"穿山甲", @"className": @"BUSplashAd",
          @"selector": @"loadAdData", @"note": @"开屏广告加载"},
        @{@"sdk": @"穿山甲", @"className": @"BUNativeExpressFullscreenVideoAd",
          @"selector": @"loadAdData", @"note": @"全屏视频广告加载"},

        // ── 优量汇 ──────────────────────────────────────────────────────────
        @{@"sdk": @"优量汇", @"className": @"GDTUnifiedNativeAd",
          @"selector": @"loadAdData", @"note": @"信息流原生广告加载"},
        @{@"sdk": @"优量汇", @"className": @"GDTNativeExpressAd",
          @"selector": @"loadAd:", @"note": @"模板渲染广告加载"},
        @{@"sdk": @"优量汇", @"className": @"GDTSplashAd",
          @"selector": @"loadAdAndShowInWindow:", @"note": @"开屏广告加载并展示"},
        @{@"sdk": @"优量汇", @"className": @"GDTInterstitialAd",
          @"selector": @"loadAd", @"note": @"插屏广告加载"},

        // ── 快手 ────────────────────────────────────────────────────────────
        @{@"sdk": @"快手", @"className": @"KSAdNativeAd",
          @"selector": @"loadAdData", @"note": @"信息流广告加载"},
        @{@"sdk": @"快手", @"className": @"KSSplashAdView",
          @"selector": @"loadAdData", @"note": @"开屏广告加载"},

        // ── 百度 ────────────────────────────────────────────────────────────
        @{@"sdk": @"百度", @"className": @"BaiduMobAdNative",
          @"selector": @"requestNativeAds", @"note": @"信息流广告请求"},
        @{@"sdk": @"百度", @"className": @"BaiduMobAdInterstitial",
          @"selector": @"loadAd", @"note": @"插屏广告加载"},
    ];
}

+ (NSArray<NSDictionary<NSString *, id> *> *)availablePresets {
    NSMutableArray<NSDictionary<NSString *, id> *> *result = [NSMutableArray array];

    for (NSDictionary<NSString *, NSString *> *preset in [self allPresets]) {
        NSString *className = preset[@"className"];
        NSString *selectorName = preset[@"selector"];
        if (className.length == 0 || selectorName.length == 0) continue;

        Class cls = NSClassFromString(className);
        if (!cls) continue;

        SEL sel = NSSelectorFromString(selectorName);
        BOOL isClassMethod = [cls respondsToSelector:sel];
        Method method = isClassMethod
            ? class_getClassMethod(cls, sel)
            : class_getInstanceMethod(cls, sel);
        if (!method) continue;

        const char *encoding = method_getTypeEncoding(method);
        if (!encoding) continue;

        NSString *typeEncoding = [NSString stringWithUTF8String:encoding] ?: @"";
        // 引擎阶段1不支持的签名（block / 结构体 / 3+ 参数）不生成规则。
        if ([FLEXingTypeEncoding unsupportedReasonForTypeEncoding:typeEncoding]) continue;

        NSMutableDictionary *entry = [preset mutableCopy];
        entry[@"isClassMethod"] = @(isClassMethod);
        entry[@"typeEncoding"] = typeEncoding;
        [result addObject:entry];
    }
    return result;
}

@end
