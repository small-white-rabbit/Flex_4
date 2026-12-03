//
//  FLEXingElementPriors.m
//  FlexPatch — 元素智能分析的静态先验表
//

#import "FLEXingElementPriors.h"

@interface FLEXingElementPriors ()
+ (BOOL)_matchesProtectedClassOfView:(UIView *)view;
+ (BOOL)_matchesProtectedAncestorClassOfView:(UIView *)view;
@end

// ─── 保护名单 ────────────────────────────────────────────────────────────────

/// 命中即保护（含子类）：系统关键容器，误删会破坏整个界面。
static NSArray<NSString *> *FLEXingProtectedExactClasses(void) {
    return @[
        @"UIWindow", @"UINavigationBar", @"UITabBar", @"UIToolbar",
        @"UIStatusBar", @"_UIAlertControllerView",
    ];
}

/// 仅精确类名匹配（不含自定义子类）：列表容器本身是宿主，但自定义子类可能
/// 就是用户真正想处理的滚动广告位，过度保护会削弱推荐效果。
static NSArray<NSString *> *FLEXingProtectedSubclassClasses(void) {
    return @[@"UITableView", @"UICollectionView"];
}

/// 可疑命名的高误判词：先排除，避免 Ad 命中 LoadView / ShadowView / GradientView
/// 以及 AddressView 这类正常业务类。
static NSArray<NSString *> *FLEXingSuspiciousFalsePositiveTokens(void) {
    return @[@"Load", @"Shadow", @"Gradient", @"Navigation", @"Header", @"Thread", @"Add"];
}

/// 复合词命中优先（大小写不敏感包含）。
/// 后两行是信息流里最常见的广告 SDK 容器类名，命中后可直接隐藏该子视图兜底。
static NSArray<NSString *> *FLEXingSuspiciousCompositeWords(void) {
    return @[
        @"AdBanner", @"AdView", @"AdCell", @"SplashView", @"PopupView",
        @"RewardAd", @"InterstitialAd", @"FloatBall", @"FloatWindow",
        @"Advert", @"Sponsored", @"Promoted",
        @"GADBanner", @"GADNative", @"GDTUnified", @"BUNative", @"BUFeed",
        @"CSJNative", @"KSAd", @"BaiduMobAds", @"Sigmob", @"Mintegral",
        @"Pangle", @"AppLovin", @"Mopub", @"InMobi", @"Vungle", @"Chartboost",
        @"NativeAd", @"ExpressAd",
    ];
}

/// 类名前缀命中（大小写不敏感）。
static NSArray<NSString *> *FLEXingSuspiciousPrefixes(void) {
    return @[
        @"Ad", @"Banner", @"Splash", @"Popup", @"Interstitial",
        @"Reward", @"FloatBall", @"FloatWindow", @"Guide", @"Tip",
        @"GAD", @"GDT", @"CSJ", @"KSAd", @"BaiduMobAds", @"Sigmob",
        @"Mintegral", @"Pangle", @"AppLovin", @"Mopub", @"InMobi",
        @"Vungle", @"Chartboost",
    ];
}

// ─── 分级关键词 ──────────────────────────────────────────────────────────────
// 强：几乎只出现在广告/拦截场景；中：会员/签到类营销；弱：正常 UI 也大量出现。

static NSArray<NSString *> *FLEXingStrongKeywords(void) {
    return @[@"跳过广告", @"关闭广告", @"跳过", @"广告"];
}

static NSArray<NSString *> *FLEXingMediumKeywords(void) {
    return @[@"会员", @"VIP", @"签到", @"弹窗", @"开通", @"限时", @"福利"];
}

static NSArray<NSString *> *FLEXingWeakKeywords(void) {
    return @[@"关闭", @"活动", @"优惠", @"立即", @"马上"];
}

static BOOL FLEXingStringContains(NSString *haystack, NSString *needle) {
    if (haystack.length == 0 || needle.length == 0) return NO;
    return [haystack rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound;
}

/// 返回命中的第一个关键词；level 输出 3=强 / 2=中 / 1=弱。
static NSString * _Nullable FLEXingFirstMatchedKeyword(NSString *text, NSInteger *level) {
    if (text.length == 0) return nil;

    for (NSString *keyword in FLEXingStrongKeywords()) {
        if (FLEXingStringContains(text, keyword)) {
            if (level) *level = 3;
            return keyword;
        }
    }
    for (NSString *keyword in FLEXingMediumKeywords()) {
        if (FLEXingStringContains(text, keyword)) {
            if (level) *level = 2;
            return keyword;
        }
    }
    for (NSString *keyword in FLEXingWeakKeywords()) {
        if (FLEXingStringContains(text, keyword)) {
            if (level) *level = 1;
            return keyword;
        }
    }
    return nil;
}

static NSString *FLEXingLevelName(NSInteger level) {
    switch (level) {
        case 3: return @"强";
        case 2: return @"中";
        case 1: return @"弱";
        default: return @"";
    }
}

@implementation FLEXingElementPriors

+ (BOOL)isSystemClassName:(NSString *)className {
    if (className.length == 0) return NO;
    return [className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"];
}

+ (BOOL)isProtectedView:(UIView *)view {
    if (!view) return NO;

    // 自身命中保护名单（精确类含子类 + 列表容器精确类名）。
    if ([self _matchesProtectedClassOfView:view]) return YES;

    // 祖先只检查"系统关键容器"（UITabBar / UINavigationBar 等）：
    // 它们内部的按钮不应被推荐。不做祖先检查的 UITableView / UICollectionView
    // 是有意的——列表里的每个 cell 都挂在这两类下面，若一并保护会让整个列表
    // 的候选全部被钳制，失去推荐意义。
    UIView *current = view.superview;
    NSInteger depth = 0;
    while (current && depth < 4) {
        if ([self _matchesProtectedAncestorClassOfView:current]) return YES;
        current = current.superview;
        depth++;
    }
    return NO;
}

+ (BOOL)_matchesProtectedClassOfView:(UIView *)view {
    NSString *className = NSStringFromClass(view.class);

    for (NSString *name in FLEXingProtectedExactClasses()) {
        Class cls = NSClassFromString(name);
        if (cls != nil) {
            if ([view isKindOfClass:cls]) return YES;
        } else if ([className hasPrefix:name]) {
            // 私有类在部分系统版本上取不到 Class，退回字符串前缀比较。
            return YES;
        }
    }
    for (NSString *name in FLEXingProtectedSubclassClasses()) {
        if ([className isEqualToString:name]) return YES;
    }
    return NO;
}

+ (BOOL)_matchesProtectedAncestorClassOfView:(UIView *)view {
    NSString *className = NSStringFromClass(view.class);
    for (NSString *name in FLEXingProtectedExactClasses()) {
        Class cls = NSClassFromString(name);
        if (cls != nil) {
            if ([view isKindOfClass:cls]) return YES;
        } else if ([className hasPrefix:name]) {
            return YES;
        }
    }
    return NO;
}

+ (BOOL)isSuspiciousClassName:(NSString *)className {
    if (className.length == 0) return NO;

    for (NSString *token in FLEXingSuspiciousFalsePositiveTokens()) {
        if (FLEXingStringContains(className, token)) return NO;
    }
    for (NSString *word in FLEXingSuspiciousCompositeWords()) {
        if (FLEXingStringContains(className, word)) return YES;
    }
    for (NSString *prefix in FLEXingSuspiciousPrefixes()) {
        if ([className rangeOfString:prefix
                             options:NSCaseInsensitiveSearch | NSAnchoredSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

+ (CGFloat)keywordScoreForText:(NSString *)text hitReason:(NSString * _Nullable * _Nullable)hitReason {
    NSInteger level = 0;
    NSString *keyword = FLEXingFirstMatchedKeyword(text, &level);
    if (!keyword) {
        if (hitReason) *hitReason = nil;
        return 0.0;
    }

    if (hitReason) {
        *hitReason = [NSString stringWithFormat:@"命中%@关键词「%@」", FLEXingLevelName(level), keyword];
    }
    switch (level) {
        case 3: return 1.0;
        case 2: return 0.7;
        default: return 0.4;
    }
}

+ (CGFloat)keywordScoreForViewSubtree:(UIView *)view
                                depth:(NSInteger)depth
                            hitReason:(NSString * _Nullable * _Nullable)hitReason {
    if (!view) return 0.0;
    if (depth <= 0) depth = 3;

    CGFloat best = 0.0;
    NSString *bestReason = nil;

    // 前序 DFS：自身 + 至多 depth 层子视图。
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:view];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@(0)];
    while (stack.count > 0) {
        UIView *current = stack.lastObject;
        NSInteger currentDepth = depths.lastObject.integerValue;
        [stack removeLastObject];
        [depths removeLastObject];

        NSMutableArray<NSString *> *texts = [NSMutableArray array];
        if ([current isKindOfClass:UILabel.class]) {
            UILabel *label = (UILabel *)current;
            if (label.text.length > 0) [texts addObject:label.text];
            if (label.attributedText.string.length > 0) [texts addObject:label.attributedText.string];
        } else if ([current isKindOfClass:UIButton.class]) {
            UIButton *button = (UIButton *)current;
            if (button.currentTitle.length > 0) [texts addObject:button.currentTitle];
        } else if ([current isKindOfClass:UITextField.class]) {
            UITextField *field = (UITextField *)current;
            if (field.text.length > 0) [texts addObject:field.text];
        }
        if (current.accessibilityLabel.length > 0) [texts addObject:current.accessibilityLabel];

        for (NSString *text in texts) {
            NSString *reason = nil;
            CGFloat score = [self keywordScoreForText:text hitReason:&reason];
            if (score > best) {
                best = score;
                bestReason = reason;
            }
        }

        if (currentDepth >= depth) continue;
        for (UIView *subview in current.subviews) {
            [stack addObject:subview];
            [depths addObject:@(currentDepth + 1)];
        }
    }

    if (hitReason) *hitReason = bestReason;
    return best;
}

@end
