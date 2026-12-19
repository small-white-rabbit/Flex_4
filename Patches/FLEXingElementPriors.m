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

/// 作为「独立单词」出现才成立的广告词。
/// 关键：不再用 ad 做子串匹配，load / add / address / adapter / admin 都不会命中。
static NSSet<NSString *> *FLEXingAdWordTokens(void) {
    static NSSet *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = [NSSet setWithArray:@[
            @"ad", @"ads", @"advert", @"advertisement", @"advertising",
            @"advertiser", @"advertorial", @"banner", @"splash",
            @"interstitial", @"rewarded", @"reward", @"sponsor",
            @"sponsored", @"promotion", @"promoted", @"commercial",
            @"monetize", @"monetization", @"preroll", @"popup",
            @"floatball", @"floatwindow",
        ]];
    });
    return tokens;
}

/// 广告 SDK 名称：必须整词匹配，避免 gad 命中 gadget、gdt 命中普通缩写。
static NSSet<NSString *> *FLEXingAdSDKTokens(void) {
    static NSSet *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = [NSSet setWithArray:@[
            @"gdt", @"gad", @"csj", @"ksad", @"pangle", @"applovin",
            @"vungle", @"ironsource", @"mintegral", @"sigmob", @"baidumob",
            @"inmobi", @"mopub", @"chartboost", @"tapjoy", @"adcolony",
            @"fyber", @"kwai", @"unityads",
        ]];
    });
    return tokens;
}

/// ad 作为前缀时，后面只有接这些业务词才算广告（AdView / AdLoader / AdSlot ...）。
/// 这样 Address / Adapter / Admin / Adult 这类单词天然被排除，不用维护超长黑名单。
static NSSet<NSString *> *FLEXingAdLeadingSuffixes(void) {
    static NSSet *suffixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        suffixes = [NSSet setWithArray:@[
            @"view", @"cell", @"slot", @"unit", @"banner", @"container",
            @"manager", @"loader", @"sdk", @"request", @"item", @"list",
            @"feed", @"config", @"policy", @"service", @"provider", @"engine",
            @"cache", @"handler", @"controller", @"page", @"layer", @"window",
            @"panel", @"helper", @"space", @"holder", @"presenter",
            @"interactor", @"model", @"data", @"info", @"source",
        ]];
    });
    return suffixes;
}

/// 英文里以 ad 结尾、但不是广告的常见单词。
/// 只在这个明确的词表里排除，其余以 ad 结尾的 token（NativeAd / MyAd ...）仍然算广告。
static NSSet<NSString *> *FLEXingAdTrailingFalseWords(void) {
    static NSSet *words;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        words = [NSSet setWithArray:@[
            @"load", @"download", @"upload", @"payload", @"overload", @"reload",
            @"thread", @"spread", @"read", @"head", @"ahead", @"dead", @"lead",
            @"bread", @"dread", @"broad", @"abroad", @"road", @"toad", @"goad",
            @"bad", @"dad", @"sad", @"mad", @"glad", @"pad", @"quad", @"squad",
            @"cad", @"wad", @"shad", @"clad", @"grad", @"brad", @"bead", @"mead",
            @"plead", @"tread", @"stead", @"instead",
        ]];
    });
    return words;
}

/// CamelCase / 下划线 / 数字分词并转小写。
/// GDTUnifiedBannerView → gdt / unified / banner / view；AddFriendView → add / friend / view。
static NSArray<NSString *> *FLEXingClassTokens(NSString *className) {
    if (className.length == 0) return @[];

    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    NSMutableString *current = [NSMutableString string];
    NSUInteger length = className.length;

    for (NSUInteger index = 0; index < length; index++) {
        unichar ch = [className characterAtIndex:index];
        BOOL isUpper = (ch >= 'A' && ch <= 'Z');
        BOOL isLower = (ch >= 'a' && ch <= 'z');
        BOOL isDigit = (ch >= '0' && ch <= '9');

        if (!isUpper && !isLower && !isDigit) {
            if (current.length > 0) {
                [tokens addObject:current.lowercaseString];
                [current setString:@""];
            }
            continue;
        }

        unichar previous = current.length > 0
            ? [current characterAtIndex:current.length - 1] : 0;
        BOOL prevUpper = (previous >= 'A' && previous <= 'Z');
        BOOL prevLower = (previous >= 'a' && previous <= 'z');
        BOOL prevDigit = (previous >= '0' && previous <= '9');
        unichar next = (index + 1 < length) ? [className characterAtIndex:index + 1] : 0;
        BOOL nextLower = (next >= 'a' && next <= 'z');

        if (current.length > 0) {
            // 小写/数字 → 大写：Ad|View
            BOOL lowerToUpper = isUpper && (prevLower || prevDigit);
            // 连续大写后接小写：GDT|Unified
            BOOL acronymEnd = isUpper && prevUpper && nextLower;
            // 字母 → 数字：Ad|2
            BOOL letterToDigit = isDigit && !prevDigit;
            if (lowerToUpper || acronymEnd || letterToDigit) {
                [tokens addObject:current.lowercaseString];
                [current setString:@""];
            }
        }
        [current appendFormat:@"%C", ch];
    }

    if (current.length > 0) [tokens addObject:current.lowercaseString];
    return tokens;
}

// ─── 分级关键词 ──────────────────────────────────────────────────────────────
// 强：几乎只出现在广告/拦截场景；中：会员/签到类营销；弱：正常 UI 也大量出现。

static NSArray<NSString *> *FLEXingAdMarkerTexts(void) {
    static NSArray *list; static dispatch_once_t once;
    dispatch_once(&once, ^{ list = @[@"广告", @"推广", @"赞助", @"商业推广", @"品牌广告", @"广告主",
        @"Sponsored", @"Promoted", @"Advertisement", @"Advertorial"]; });
    return list;
}
static NSArray<NSString *> *FLEXingNegativeBoundaryTexts(void) {
    static NSArray *list; static dispatch_once_t once;
    dispatch_once(&once, ^{ list = @[@"非广告", @"不是广告", @"无广告", @"不含广告", @"不展示广告",
        @"广告设置", @"广告管理", @"广告偏好", @"广告政策", @"广告说明", @"广告服务条款",
        @"广告隐私", @"广告追踪设置", @"广告标识符", @"关闭广告个性化"]; });
    return list;
}
static NSArray<NSString *> *FLEXingCTATexts(void) {
    static NSArray *list; static dispatch_once_t once;
    dispatch_once(&once, ^{ list = @[@"立即下载", @"下载应用", @"查看详情", @"去看看", @"了解详情",
        @"立即打开", @"立即安装", @"立即领取", @"立即体验", @"打开看看", @"马上下载", @"去逛逛",
        @"Install", @"Download", @"Learn More", @"Get it"]; });
    return list;
}
static NSArray<NSString *> *FLEXingSkipTexts(void) {
    static NSArray *list; static dispatch_once_t once;
    dispatch_once(&once, ^{ list = @[@"跳过", @"跳过广告", @"关闭广告", @"Skip", @"Skip Ad", @"倒计时", @"秒后"]; });
    return list;
}
static NSArray<NSString *> *FLEXingStrictSkipTexts(void) {
    static NSArray *list; static dispatch_once_t once;
    dispatch_once(&once, ^{ list = @[@"跳过", @"跳過", @"略过", @"略過",
        @"跳过广告", @"跳過廣告", @"略过广告", @"略過廣告", @"关闭广告", @"關閉廣告",
        @"skip", @"skipad", @"skipads", @">>"]; });
    return list;
}
static NSArray<NSString *> *FLEXingCloseSymbols(void) {
    static NSArray *list; static dispatch_once_t once;
    dispatch_once(&once, ^{ list = @[@"×", @"✕", @"✖", @"✗", @"✘", @"╳"]; });
    return list;
}
static NSArray<NSString *> *FLEXingBusinessClassTokens(void) {
    static NSArray *list; static dispatch_once_t once;
    dispatch_once(&once, ^{ list = @[@"navigationbar", @"tabbar", @"toolbar", @"statusbar", @"searchbar",
        @"textfield", @"textview", @"collectionviewcell", @"tableviewcell", @"contentview", @"scrollview",
        @"webview", @"player", @"login", @"checkout", @"cart", @"payment", @"profile", @"settings"]; });
    return list;
}
static NSSet<NSString *> *FLEXingCloseMethodNames(void) {
    static NSSet *set; static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSSet setWithArray:@[@"closeAd", @"closeSelf", @"dismissAd", @"dismissSelf",
        @"skipAd", @"hideAd", @"removeAd", @"closeInterstitial", @"dismissInterstitial", @"closeSplash",
        @"dismissSplash", @"skipSplash",
        // 2026-12-19 七猫（com.yueyou.cyreader）实测：自研 QMAd 开屏跳过入口是
        // QMAd.YYSkipTimerView 的 0 参 tapSkip（分析包 candidateSelectors 亦把它列为
        // 结束候选）；JADSplashView 的实际关闭方法是 removeSplashView。之前白名单只有
        // closeAd/skipAd 一套命名，这两类真实入口一个都命中不了，备用跳过因此完全失效。
        // 仍限定「广告类对象 + 精确名 + 无参 + 非禁用词」，绝不改成前缀匹配。
        @"tapSkip", @"tapToSkip", @"skipTap", @"closeAdView", @"removeSplashView",
        @"skipSplashView", @"dismissSplashView", @"removeAdView", @"closeIconTap"]]; });
    return set;
}
static NSArray<NSString *> *FLEXingStrongKeywords(void) {
    NSMutableOrderedSet *set = [NSMutableOrderedSet orderedSetWithArray:FLEXingAdMarkerTexts()];
    for (NSString *word in @[@"跳过广告", @"关闭广告", @"跳过", @"Skip", @"Skip Ad"]) [set addObject:word];
    return set.array;
}
static NSArray<NSString *> *FLEXingMediumKeywords(void) {
    NSMutableOrderedSet *set = [NSMutableOrderedSet orderedSetWithArray:FLEXingCTATexts()];
    for (NSString *word in @[@"会员", @"VIP", @"签到", @"弹窗", @"开通", @"限时", @"福利", @"倒计时", @"秒后"]) [set addObject:word];
    return set.array;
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
    for (NSString *keyword in FLEXingNegativeBoundaryTexts()) {
        if (FLEXingStringContains(text, keyword)) {
            if (level) *level = 0;
            return keyword;
        }
    }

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

+ (NSArray<NSString *> *)adMarkerTexts { return FLEXingAdMarkerTexts(); }
+ (NSArray<NSString *> *)negativeBoundaryTexts { return FLEXingNegativeBoundaryTexts(); }
+ (NSArray<NSString *> *)ctaTexts { return FLEXingCTATexts(); }
+ (NSArray<NSString *> *)skipTexts { return FLEXingSkipTexts(); }
+ (NSArray<NSString *> *)strictSkipTexts { return FLEXingStrictSkipTexts(); }
+ (NSArray<NSString *> *)closeSymbols { return FLEXingCloseSymbols(); }
+ (NSArray<NSString *> *)businessClassTokens { return FLEXingBusinessClassTokens(); }
+ (NSSet<NSString *> *)closeMethodNames { return FLEXingCloseMethodNames(); }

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

    NSString *lower = className.lowercaseString;
    // 本工程自身的类不参与广告判定。
    if ([lower hasPrefix:@"flexing"] || [lower hasPrefix:@"flexpatch"] ||
        [lower hasPrefix:@"flex"] || [lower hasPrefix:@"fhs"]) {
        return NO;
    }

    // 1) 分词后整词匹配：ad / ads / banner / gdt ...
    NSSet<NSString *> *adWords = FLEXingAdWordTokens();
    NSSet<NSString *> *sdkWords = FLEXingAdSDKTokens();
    NSSet<NSString *> *leadingSuffixes = FLEXingAdLeadingSuffixes();
    NSSet<NSString *> *trailingFalseWords = FLEXingAdTrailingFalseWords();

    for (NSString *token in [self classTokensForName:className]) {
        // AdView / AdLoader / AdSlot：ad 前缀 + 业务词。
        if ([adWords containsObject:token] || [sdkWords containsObject:token]) return YES;

        if (token.length > 2 && [token hasPrefix:@"ad"]) {
            NSString *rest = [token substringFromIndex:2];
            if ([leadingSuffixes containsObject:rest]) return YES;
        }

        // NativeAd / MyAd / RewardAd：以 ad 结尾；只排除明确的英文单词。
        if (token.length > 2 && [token hasSuffix:@"ad"]) {
            if (![trailingFalseWords containsObject:token]) return YES;
        }
    }
    return NO;
}

+ (NSArray<NSString *> *)classTokensForName:(NSString *)className {
    return FLEXingClassTokens(className);
}

+ (CGFloat)keywordScoreForText:(NSString *)text hitReason:(NSString * _Nullable * _Nullable)hitReason {
    NSInteger level = 0;
    NSString *keyword = FLEXingFirstMatchedKeyword(text, &level);
    if (!keyword) {
        if (hitReason) *hitReason = nil;
        return 0.0;
    }

    if (hitReason) {
        *hitReason = level == 0
            ? [NSString stringWithFormat:@"命中非广告语义边界「%@」", keyword]
            : [NSString stringWithFormat:@"命中%@关键词「%@」", FLEXingLevelName(level), keyword];
    }
    switch (level) {
        case 0: return 0.0;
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
            NSString *attributedTitle = [button attributedTitleForState:button.state].string;
            if (attributedTitle.length > 0) [texts addObject:attributedTitle];
        } else if ([current isKindOfClass:UITextField.class]) {
            UITextField *field = (UITextField *)current;
            if (field.text.length > 0) [texts addObject:field.text];
        } else if ([current isKindOfClass:UITextView.class]) {
            UITextView *textView = (UITextView *)current;
            if (textView.text.length > 0) [texts addObject:textView.text];
            if (textView.attributedText.string.length > 0) [texts addObject:textView.attributedText.string];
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
