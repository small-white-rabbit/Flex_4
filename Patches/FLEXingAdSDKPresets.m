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
              @"classPrefixes": @[@"GDT"],
              @"frameworkHints": @[@"GDTMobSDK"]},
            @{@"sdkKey": @"ks", @"displayName": @"快手",
              @"classPrefixes": @[@"KS"],
              @"frameworkHints": @[@"KSAdSDK", @"Kwai"]},
            @{@"sdkKey": @"baidu", @"displayName": @"百度",
              @"classPrefixes": @[@"BaiduMob", @"BDM"],
              @"frameworkHints": @[@"BaiduMobAdSDK"]},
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

/// 校验单个预设：类 + 方法 + 签名都可用时才返回可安装条目。
+ (NSDictionary<NSString *, id> *)_validatedPreset:(NSDictionary<NSString *, id> *)preset {
    NSString *className = preset[@"className"];
    NSString *selectorName = preset[@"selector"];
    if (className.length == 0 || selectorName.length == 0) return nil;

    Class cls = NSClassFromString(className);
    if (!cls) return nil;

    SEL sel = NSSelectorFromString(selectorName);
    // 不要用 [cls respondsToSelector:]，它会向类对象发消息并触发 +initialize；
    // 智能分析在后台队列调用本方法，若 SDK 类的 +initialize 里创建了 UIKit 视图，
    // 会因主队列断言直接闪退。直接查方法列表即可，语义与类方法判断一致。
    Method classMethod = class_getClassMethod(cls, sel);
    Method instanceMethod = class_getInstanceMethod(cls, sel);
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
