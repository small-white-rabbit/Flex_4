//
//  FLEXingElementScorer.m
//  FlexPatch — 候选元素评分器
//

#import "FLEXingElementScorer.h"
#import "FLEXingElementPriors.h"
#import "FLEXingRuleModel.h"
#import "FLEXingRuleStore.h"
#import "FLEXingAdEvidenceModel.h"
#import "FLEXingAdSDKPresets.h"
#import "Shared/FLEXingExternalAdLexicon.h"
#import "FLEXingOcclusionAnalyzer.h"
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

#pragma mark - 外部插件已验证的广告方法（2026-12-09，规则 v2 · P1-4）

/// 类（含 ≤2 层父类）是否实现了三方插件实际 hook 过的广告控制方法。
/// 只对「活视图的具体类」调用（已初始化），主线程、class_copyMethodList、按类名缓存，
/// 不走 class_getInstanceMethod（MEMORY §8）。
static BOOL FLEXingScorerClassHasVerifiedAdMethod(Class cls) {
    if (!cls) return NO;
    static NSCache<NSString *, NSNumber *> *cache;
    static NSSet<NSString *> *verified;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 2048;
        verified = [NSSet setWithArray:@[
            @"isAdValid", @"adValid", @"setAdModel:", @"setAdSlot:", @"setAdslot:",
            @"setAdType:", @"setAdManager:", @"setNativeAd:", @"loadAdData", @"loadAd",
            @"loadAd:", @"showAd:", @"showAd", @"skipAd", @"closeAd", @"setSplashView:",
            @"setAdInfo:", @"setSplashAd:", @"setAdView:", @"setAdItem:", @"showSplashAd",
            @"refreshAd", @"setAdConfig:", @"setAdvert:", @"setAds:",
        ]];
    });
    NSString *name = NSStringFromClass(cls);
    if (name.length == 0) return NO;
    NSNumber *cached = [cache objectForKey:name];
    if (cached) return cached.boolValue;
    BOOL hit = NO;
    Class cursor = cls;
    NSInteger guard = 0;
    while (cursor && guard++ < 3 && !hit) {
        const char *cn = class_getName(cursor);
        if (cn && (strncmp(cn, "UI", 2) == 0 || strncmp(cn, "_UI", 3) == 0 ||
                   strncmp(cn, "NS", 2) == 0)) break;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cursor, &count);
        for (unsigned int i = 0; i < count; i++) {
            NSString *sel = NSStringFromSelector(method_getName(methods[i]));
            if (sel && [verified containsObject:sel]) { hit = YES; break; }
        }
        free(methods);
        cursor = class_getSuperclass(cursor);
    }
    [cache setObject:@(hit) forKey:name];
    return hit;
}

NSString * const FLEXingElementScoreDimensionText        = @"text";
NSString * const FLEXingElementScoreDimensionClass       = @"class";
NSString * const FLEXingElementScoreDimensionArea        = @"area";
NSString * const FLEXingElementScoreDimensionInteraction = @"interaction";
NSString * const FLEXingElementScoreDimensionHistory     = @"history";

@interface FLEXingElementScore ()
@property (nonatomic, weak) UIView *view;
@property (nonatomic) CGFloat totalScore;
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *dimensionScores;
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *multiDimensionScores;
@property (nonatomic, copy) NSArray<NSString *> *multiDimensionReasons;
@property (nonatomic) BOOL behaviorEvidenceCollected;
@property (nonatomic, copy) NSArray<NSString *> *reasons;
@property (nonatomic) BOOL isProtected;
@end

@implementation FLEXingElementScore
@end

#pragma mark - 14 维证据采集辅助（只读，不触发任何方法调用）

/// D14 业务正向词：这些类名承载正常业务，命中即硬钳制 ≤40。
static BOOL FLEXingScorerIsBusinessPositiveClassName(NSString *name) {
    if (name.length == 0) return NO;
    NSString *lower = name.lowercaseString;
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"navigationbar", @"tabbar", @"toolbar", @"statusbar", @"searchbar",
                   @"textfield", @"textview", @"collectionviewcell", @"tableviewcell",
                   @"contentview", @"scrollview", @"webview", @"player", @"login",
                   @"checkout", @"cart", @"payment", @"profile", @"settings"];
    });
    for (NSString *token in tokens) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

static NSString *FLEXingScorerReadOnlyText(UIView *view) {
    @try {
        if ([view isKindOfClass:UILabel.class]) return ((UILabel *)view).text ?: @"";
        if ([view isKindOfClass:UIButton.class]) return ((UIButton *)view).titleLabel.text ?: @"";
        return view.accessibilityLabel ?: @"";
    } @catch (__unused NSException *exception) {
        return @"";
    }
}

/// D2 内部元素配方：只看直接子视图及其下一层（深度 ≤2、节点 ≤24），
/// 命中内置配方返回 0.65~0.9，未命中返回中性 0.5。
static CGFloat FLEXingScorerCompositionScore(UIView *view,
                                             BOOL *webViewOnly,
                                             BOOL *strongComposition) {
    if (webViewOnly) *webViewOnly = NO;
    if (strongComposition) *strongComposition = NO;

    NSArray<UIView *> *children = view.subviews ?: @[];
    if (children.count == 0) return 0.5;

    BOOL hasLargeImage = NO, hasBadgeText = NO, hasCountdown = NO;
    BOOL hasTopRightClose = NO, hasWebView = NO, hasControl = NO;
    NSInteger visited = 0;
    CGFloat parentWidth = MAX(1.0, CGRectGetWidth(view.bounds));

    NSMutableArray<UIView *> *stack = [children mutableCopy];
    while (stack.count > 0 && visited < 24) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        visited++;
        NSString *cn = NSStringFromClass(v.class) ?: @"";
        NSString *text = FLEXingScorerReadOnlyText(v);

        if ([v isKindOfClass:UIImageView.class] &&
            CGRectGetWidth(v.bounds) > parentWidth * 0.5) hasLargeImage = YES;
        if ([cn containsString:@"WKWebView"] || [cn containsString:@"UIWebView"]) hasWebView = YES;
        if ([v isKindOfClass:UIControl.class]) hasControl = YES;

        if (text.length > 0) {
            NSString *lower = text.lowercaseString;
            if ([lower containsString:@"广告"] || [lower containsString:@"推广"] ||
                [lower containsString:@"sponsor"] || [lower containsString:@"广告"] ||
                [text containsString:@"赞助"]) hasBadgeText = YES;
            // 倒计时：数字 + 秒单位，不做「含数字且含 s」的宽松判断。
            NSRange digit = [text rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet];
            if (digit.location != NSNotFound &&
                ([text containsString:@"s"] || [text containsString:@"秒"] ||
                 [text containsString:@"S"])) hasCountdown = YES;
            if (text.length <= 3 && ([text containsString:@"×"] || [text containsString:@"✕"] ||
                                     [text containsString:@"✖"] || [text containsString:@"关闭"])) {
                CGFloat rightInset = parentWidth - CGRectGetMaxX(v.frame);
                if (rightInset < parentWidth * 0.3 && CGRectGetMaxY(v.frame) < CGRectGetHeight(view.bounds) * 0.35) {
                    hasTopRightClose = YES;
                }
            }
        }
        if (visited < 12) [stack addObjectsFromArray:v.subviews ?: @[]];
    }

    NSInteger webViewChildren = 0;
    for (UIView *v in children) {
        NSString *cn = NSStringFromClass(v.class) ?: @"";
        if ([cn containsString:@"WKWebView"] || [cn containsString:@"UIWebView"]) webViewChildren++;
    }
    BOOL singleWebView = (hasWebView && webViewChildren >= 1 && children.count <= 2);
    if (webViewOnly) *webViewOnly = singleWebView;

    // 配方 1：大图 + 广告角标；配方 2：倒计时 + 右上角关闭。
    if ((hasLargeImage && hasBadgeText) || (hasCountdown && hasTopRightClose)) {
        if (strongComposition) *strongComposition = YES;
        return 0.9;
    }
    // 配方 3：单 WebView 占满容器（中证据，§4.4 在无语义旁证时降权 50%）。
    if (singleWebView) return 0.7;
    // 配方 4：纯图片标准广告位（无子视图的大图 + 标准尺寸）。
    if (children.count == 0 && hasLargeImage) return 0.65;
    if (hasLargeImage && hasControl) return 0.6;
    return 0.5;
}

/// D5 子树形态：浅宽（≤3 层且 ≤12 节点）加分，深或节点多且含正文降权。
static CGFloat FLEXingScorerSubtreeShapeScore(UIView *view) {
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:view];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    NSInteger maxDepth = 0, nodes = 0, textNodes = 0;
    BOOL inProtectedScroll = NO;
    while (stack.count > 0 && nodes < 60) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        NSInteger d = depths.lastObject.integerValue;
        [depths removeLastObject];
        nodes++;
        maxDepth = MAX(maxDepth, d);
        NSString *cn = NSStringFromClass(v.class) ?: @"";
        if ([cn containsString:@"UITableView"] || [cn containsString:@"UICollectionView"] ||
            [cn containsString:@"UIScrollView"]) inProtectedScroll = YES;
        if (FLEXingScorerReadOnlyText(v).length > 0) textNodes++;
        if (d >= 6) continue;
        for (UIView *sub in v.subviews ?: @[]) {
            [stack addObject:sub];
            [depths addObject:@(d + 1)];
        }
    }
    if (!inProtectedScroll && maxDepth <= 3 && nodes <= 12) return 0.8;
    if (maxDepth > 3 || (nodes >= 30 && textNodes >= 3)) return 0.3;
    return 0.5;
}

/// D4 窗口/呈现层级：纯 windowLevel 高不足以构成证据，必须联合其它维度命中。
static CGFloat FLEXingScorerWindowLevelScore(UIView *view, BOOL jointEvidence, BOOL *available) {
    if (available) *available = NO;
    UIWindow *window = [view isKindOfClass:UIWindow.class] ? (UIWindow *)view : view.window;
    if (!window) return 0.5;   // 证据缺失：中性分，不因 window 为 nil 整体判负
    if (available) *available = YES;
    BOOL highLevel = window.windowLevel > UIWindowLevelNormal + 0.5;
    BOOL separate = !window.isKeyWindow;
    if ((highLevel || separate) && jointEvidence) return 0.85;
    if (highLevel || separate) return 0.55;
    return 0.4;
}

@interface FLEXingElementScorer ()
/// 批量评分时复用一份同类规则快照，避免每个候选都去拷贝一次 store 数组。
@property (nonatomic, copy, nullable) NSSet<NSString *> *batchActiveRuleKeys;
- (FLEXingElementScore *)_scoreView:(UIView *)view
                    activeRuleKeys:(NSSet<NSString *> *)keys
                  behaviorSession:(nullable FLEXingNavigationObservationSession *)session;
- (NSString *)_deduplicationKeyForView:(UIView *)view bundleID:(NSString *)bundleID;
- (CGFloat)_areaDimensionScoreForView:(UIView *)view didOcclude:(BOOL *)didOcclude;
- (NSSet<NSString *> *)_activeRuleKeysForBundle:(NSString *)bundleID;
- (void)_collectSubviewsOfView:(UIView *)view
                         depth:(NSInteger)depth
                      maxDepth:(NSInteger)maxDepth
                      maxCount:(NSInteger)maxCount
                          into:(NSMutableArray<UIView *> *)views;
@end

@implementation FLEXingElementScorer

+ (instancetype)sharedScorer {
    static FLEXingElementScorer *scorer;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ scorer = [FLEXingElementScorer new]; });
    return scorer;
}

// ─── 单视图评分 ──────────────────────────────────────────────────────────────

- (FLEXingElementScore *)scoreView:(UIView *)view {
    return [self scoreView:view behaviorSession:nil];
}

- (FLEXingElementScore *)scoreView:(UIView *)view
                  behaviorSession:(FLEXingNavigationObservationSession *)session {
    if (!view) {
        FLEXingElementScore *empty = [FLEXingElementScore new];
        empty.totalScore = 0;
        empty.dimensionScores = @{};
        empty.multiDimensionScores = @{};
        empty.multiDimensionReasons = @[];
        empty.behaviorEvidenceCollected = NO;
        empty.reasons = @[];
        empty.isProtected = NO;
        return empty;
    }

    NSSet<NSString *> *keys = self.batchActiveRuleKeys;
    if (!keys) {
        keys = [self _activeRuleKeysForBundle:NSBundle.mainBundle.bundleIdentifier ?: @""];
    }
    return [self _scoreView:view activeRuleKeys:keys behaviorSession:session];
}

- (FLEXingElementScore *)_scoreView:(UIView *)view
                    activeRuleKeys:(NSSet<NSString *> *)keys
                  behaviorSession:(FLEXingNavigationObservationSession *)session {
    FLEXingElementScore *score = [FLEXingElementScore new];
    score.view = view;

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSString *className = NSStringFromClass(view.class);
    NSMutableArray<NSString *> *reasons = [NSMutableArray array];

    // ── 维度 1：文本关键词 ────────────────────────────────────────────────────
    NSString *textReason = nil;
    CGFloat textScore = [FLEXingElementPriors keywordScoreForViewSubtree:view
                                                                   depth:3
                                                               hitReason:&textReason];
    if (textReason.length > 0) [reasons addObject:textReason];

    // ── 维度 2：类型先验 ──────────────────────────────────────────────────────
    BOOL isProtected = [FLEXingElementPriors isProtectedView:view];
    CGFloat classScore = 0.5;
    if (isProtected) {
        // 保护名单强制负分，总分最后钳制到 15；保留用户决定权而不是直接隐藏。
        classScore = -1.0;
        [reasons insertObject:@"系统保护" atIndex:0];
    } else if ([FLEXingElementPriors isSuspiciousClassName:className]) {
        classScore = 1.0;
        [reasons addObject:@"类名疑似广告/弹窗容器"];
    } else if (([view isKindOfClass:UILabel.class] || [view isKindOfClass:UIImageView.class]) &&
               view.subviews.count == 0) {
        classScore = 0.3;
    }

    // ── 维度 3：面积 + 遮挡 ──────────────────────────────────────────────────
    BOOL didOcclude = NO;
    CGFloat areaScore = [self _areaDimensionScoreForView:view didOcclude:&didOcclude];
    if (didOcclude) [reasons addObject:@"与更早绘制的兄弟视图重叠"];

    // ── 维度 4：交互 ──────────────────────────────────────────────────────────
    CGFloat interactionScore = 0.0;
    if ([view isKindOfClass:UIControl.class]) interactionScore += 0.4;
    if (view.gestureRecognizers.count > 0) interactionScore += 0.3;
    CGFloat width = CGRectGetWidth(view.bounds);
    CGFloat height = CGRectGetHeight(view.bounds);
    if (width >= 18 && width <= 48 && height >= 18 && height <= 48) interactionScore += 0.3;
    interactionScore = MIN(1.0, interactionScore);
    if (interactionScore >= 0.7) [reasons addObject:@"可交互的小尺寸控件"];

    // ── 维度 5：历史反馈 ──────────────────────────────────────────────────────
    CGFloat historyScore = 0.5;
    NSString *dedupKey = [self _deduplicationKeyForView:view bundleID:bundleID];
    if ([[FLEXingRuleStore sharedStore] wasEverDeletedForDeduplicationKey:dedupKey bundleID:bundleID]) {
        historyScore = -0.6;
        [reasons addObject:@"曾被删除过同类规则"];
    } else if ([keys containsObject:dedupKey]) {
        [reasons addObject:@"已有同类规则"];
    }

    score.isProtected = isProtected;
    // 旧五维 key 的算法与取值原样保留：既有 UI 读取这些 key 时不会看到任何漂移。
    score.dimensionScores = @{
        FLEXingElementScoreDimensionText:        @(textScore),
        FLEXingElementScoreDimensionClass:       @(classScore),
        FLEXingElementScoreDimensionArea:        @(areaScore),
        FLEXingElementScoreDimensionInteraction: @(interactionScore),
        FLEXingElementScoreDimensionHistory:     @(historyScore),
    };

    // ── 14 维新证据（D2 / D4 / D5 / D6 / D7 / D8 / D9 / D11 / D13） ──────────
    BOOL webViewOnly = NO, strongComposition = NO;
    CGFloat compositionScore = FLEXingScorerCompositionScore(view, &webViewOnly, &strongComposition);
    CGFloat shapeScore = FLEXingScorerSubtreeShapeScore(view);

    NSString *sdkName = [FLEXingAdSDKPresets sdkNameForClassName:className];
    if (sdkName.length == 0) {
        UIView *ancestor = view.superview;
        NSInteger depth = 0;
        while (ancestor && depth < 4) {
            sdkName = [FLEXingAdSDKPresets sdkNameForClassName:NSStringFromClass(ancestor.class)];
            if (sdkName.length > 0) break;
            ancestor = ancestor.superview;
            depth++;
        }
    }
    BOOL sdkHit = sdkName.length > 0;
    CGFloat sdkScore = sdkHit ? 0.9 : 0.5;
    // P1-4：实现了外部插件验证过的广告方法 → SDK 命中时加强为方法级证据；
    // 只有方法、没有 SDK 前缀时给 D1/D11 中等加分，不豁免 D14 钳制。
    BOOL verifiedAdMethod = FLEXingScorerClassHasVerifiedAdMethod(view.class);
    if (verifiedAdMethod) {
        if (sdkHit) {
            sdkScore = 1.0;
        } else {
            sdkScore = MAX(sdkScore, 0.72);
            if (classScore >= 0.0) classScore = MAX(classScore, 0.65);   // 负向/保护类不抬分
        }
        [reasons addObject:@"实现了外部插件验证过的广告方法（isAdValid / setAdModel: / loadAdData …）"];
    }
    // P2：外部情报库（三方插件实际 hook 过的精确类名）。只作评分证据，不写记忆。
    if (FLEXingExternalLexiconIsKnownAdClass(bundleID, className)) {
        sdkScore = MAX(sdkScore, sdkHit ? 1.0 : 0.85);
        if (classScore >= 0.0) classScore = MAX(classScore, 0.8);
        [reasons addObject:@"外部情报库：三方去广告插件处理过的广告类"];
    }
    BOOL classSDKOverlap = sdkHit && classScore >= 0.8;

    // D4 必须联合 D1/D2/D10/D11 任一命中才给出高分（§8 风险边界）。
    BOOL jointForWindow = (classScore >= 0.8 || strongComposition ||
                           compositionScore >= 0.65 || textScore >= 0.7 || sdkHit);
    CGFloat windowScore = FLEXingScorerWindowLevelScore(view, jointForWindow, NULL);

    FLEXingSiblingRelation *relation =
        [[FLEXingOcclusionAnalyzer sharedAnalyzer] analyzeSiblingsForView:view];
    NSInteger sameClassSiblings = relation ? relation.sameClassSiblingCount : 0;
    CGFloat siblingScore = sameClassSiblings == 1 ? 0.7
                         : (sameClassSiblings >= 3 ? 0.25 : 0.5);

    // D13 采纳率：样本 ≥2 才覆盖历史维度，单次操作不放大。
    CGFloat multiHistory = MAX(0.0, MIN(1.0, historyScore));
    FLEXingRuleOutcomeSummary *outcome = [[FLEXingRuleStore sharedStore]
        outcomeSummaryForDeduplicationKey:dedupKey bundleID:bundleID];
    if (outcome && outcome.hasEnoughSamples) {
        multiHistory = outcome.acceptanceRate;
        [reasons addObject:outcome.summaryText];
    }

    NSMutableDictionary<NSString *, NSNumber *> *multi = [@{
        FLEXingElementScoreDimensionClass:       @(MAX(0.0, MIN(1.0, classScore))),
        FLEXingElementScoreDimensionComposition: @(compositionScore),
        FLEXingElementScoreDimensionArea:        @(MAX(0.0, MIN(1.0, areaScore))),
        FLEXingElementScoreDimensionWindowLevel: @(windowScore),
        FLEXingElementScoreDimensionSubtreeShape: @(shapeScore),
        FLEXingElementScoreDimensionSiblingRecurrence: @(siblingScore),
        FLEXingElementScoreDimensionText:        @(MAX(0.0, MIN(1.0, textScore))),
        FLEXingElementScoreDimensionSDKFingerprint: @(sdkScore),
        FLEXingElementScoreDimensionInteraction: @(MAX(0.0, MIN(1.0, interactionScore))),
        FLEXingElementScoreDimensionHistory:     @(multiHistory),
    } mutableCopy];

    // D7/D8/D9：只有观察窗覆盖到 ≥2 个不同宿主页面才算「已采集」。
    // 用户没切页面时整组记未采集，由 §4.3 重分配权重，绝不当成「不是广告」。
    BOOL behaviorCollected = NO;
    if (session && [session observedHostPageCount] >= 2) {
        NSString *fingerprint = FLEXingAdFingerprintForView(view, view.window);
        NSInteger hostCount = [session hostPageCountForFingerprint:fingerprint];
        BOOL crossPage = hostCount >= 2;
        BOOL reappear = [session didDisappearAndReappearForFingerprint:fingerprint];
        BOOL timing = [session didCountdownDecreaseForFingerprint:fingerprint] ||
                      [session didAutoDisappearForFingerprint:fingerprint];
        multi[FLEXingElementScoreDimensionNavigationPersistence] =
            @(reappear ? 0.9 : (crossPage ? 0.7 : 0.35));
        multi[FLEXingElementScoreDimensionLifecycleTiming] = @(timing ? 0.9 : 0.4);
        multi[FLEXingElementScoreDimensionCrossPageRecurrence] = @(crossPage ? 0.9 : 0.35);
        behaviorCollected = YES;
        [reasons addObject:[NSString stringWithFormat:
            @"深度扫描：该指纹出现于 %ld 个宿主页面%@%@", (long)hostCount,
            reappear ? @"，页面切换后重新加载" : @"",
            timing ? @"，倒计时递减/自动消失" : @""]];
    }

    FLEXingAdDimensionEvidence *evidence = [FLEXingAdDimensionEvidence new];
    evidence.values = multi;
    evidence.classSDKOverlap = classSDKOverlap;
    evidence.webViewWithoutSemantic = webViewOnly && textScore < 0.4 && !sdkHit;
    evidence.soloSiblingAndCrossPage =
        (sameClassSiblings == 1 &&
         [multi[FLEXingElementScoreDimensionCrossPageRecurrence] doubleValue] >= 0.9);
    evidence.sdkMethodEvidence = sdkHit;
    BOOL businessPositive = FLEXingScorerIsBusinessPositiveClassName(className);
    if (isProtected) {
        evidence.protectionLevel = FLEXingAdProtectionLevelProtected;
    } else if (businessPositive) {
        evidence.protectionLevel = FLEXingAdProtectionLevelBusinessPositive;
        [reasons addObject:@"类名命中业务正向词（正常业务模块）"];
    }
    if (sdkHit && !classSDKOverlap) {
        [reasons addObject:[NSString stringWithFormat:@"SDK 预设命中：%@", sdkName]];
    }

    // totalScore 改按 §4.1 组权重公式计算（下游阈值已按新分档同步校准）。
    score.totalScore = [evidence synthesizedScore];
    score.multiDimensionScores = [multi copy];
    score.multiDimensionReasons = [evidence synthesisReasons];
    score.behaviorEvidenceCollected = behaviorCollected;
    [reasons addObjectsFromArray:[evidence synthesisReasons]];
    score.reasons = reasons;

    return score;
}

// ─── 批量收集 + 排序 ─────────────────────────────────────────────────────────

- (NSArray<FLEXingElementScore *> *)rankCandidatesUnderView:(UIView *)root
                                                    maxDepth:(NSInteger)maxDepth
                                                    maxCount:(NSInteger)maxCount {
    return [self rankCandidatesUnderView:root maxDepth:maxDepth maxCount:maxCount
                        behaviorSession:nil];
}

- (NSArray<FLEXingElementScore *> *)rankCandidatesUnderView:(UIView *)root
                                                   maxDepth:(NSInteger)maxDepth
                                                   maxCount:(NSInteger)maxCount
                                           behaviorSession:(FLEXingNavigationObservationSession *)session {
    if (!root) return @[];
    if (maxDepth <= 0) maxDepth = 6;
    if (maxCount <= 0) maxCount = 300;

    self.batchActiveRuleKeys = [self _activeRuleKeysForBundle:NSBundle.mainBundle.bundleIdentifier ?: @""];

    NSMutableArray<UIView *> *views = [NSMutableArray array];
    [self _collectSubviewsOfView:root depth:1 maxDepth:maxDepth maxCount:maxCount into:views];

    NSMutableArray<FLEXingElementScore *> *scores = [NSMutableArray arrayWithCapacity:views.count];
    for (UIView *view in views) {
        if (!view) continue;
        [scores addObject:[self _scoreView:view
                           activeRuleKeys:self.batchActiveRuleKeys ?: [NSSet set]
                         behaviorSession:session]];
    }
    self.batchActiveRuleKeys = nil;

    [scores sortUsingComparator:^NSComparisonResult(FLEXingElementScore *a, FLEXingElementScore *b) {
        if (a.totalScore == b.totalScore) return NSOrderedSame;
        return a.totalScore > b.totalScore ? NSOrderedAscending : NSOrderedDescending;
    }];
    return scores;
}

- (NSString *)deduplicationKeyForView:(UIView *)view bundleID:(NSString *)bundleID {
    if (!view) return @"";
    return [self _deduplicationKeyForView:view bundleID:bundleID ?: @""];
}

- (NSArray<FLEXingElementScore *> *)scoreViews:(NSArray<UIView *> *)views {
    return [self scoreViews:views behaviorSession:nil];
}

- (NSArray<FLEXingElementScore *> *)scoreViews:(NSArray<UIView *> *)views
                              behaviorSession:(FLEXingNavigationObservationSession *)session {
    if (views.count == 0) return @[];

    NSSet<NSString *> *keys = [self _activeRuleKeysForBundle:NSBundle.mainBundle.bundleIdentifier ?: @""];
    NSMutableArray<FLEXingElementScore *> *scores = [NSMutableArray arrayWithCapacity:views.count];
    for (UIView *view in views) {
        if (!view) continue;
        [scores addObject:[self _scoreView:view activeRuleKeys:keys behaviorSession:session]];
    }
    return scores;
}

- (void)_collectSubviewsOfView:(UIView *)view
                         depth:(NSInteger)depth
                      maxDepth:(NSInteger)maxDepth
                      maxCount:(NSInteger)maxCount
                          into:(NSMutableArray<UIView *> *)views {
    if (depth > maxDepth || views.count >= (NSUInteger)maxCount) return;

    for (UIView *subview in view.subviews) {
        if (views.count >= (NSUInteger)maxCount) return;
        NSString *className = NSStringFromClass(subview.class);
        // 必须跳过 FLEX 面板自身 UI，否则推荐列表会被自己的控件占满。
        if ([className hasPrefix:@"FLEX"] ||
            [className hasPrefix:@"FLEXing"] ||
            [className hasPrefix:@"FlexPatch"]) {
            continue;
        }
        [views addObject:subview];
        [self _collectSubviewsOfView:subview
                               depth:depth + 1
                            maxDepth:maxDepth
                            maxCount:maxCount
                                into:views];
    }
}

// ─── 辅助 ────────────────────────────────────────────────────────────────────

- (NSSet<NSString *> *)_activeRuleKeysForBundle:(NSString *)bundleID {
    NSMutableSet<NSString *> *keys = [NSMutableSet set];
    for (FLEXingRule *rule in [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID]) {
        if (!rule.enabled) continue;
        NSString *key = [rule deduplicationKey];
        if (key.length > 0) [keys addObject:key];
    }
    return keys;
}

- (NSString *)_deduplicationKeyForView:(UIView *)view bundleID:(NSString *)bundleID {
    FLEXingRule *probe = [FLEXingRule newLocalRuleForBundle:bundleID];
    probe.layer = FLEXingRuleLayerL2;
    probe.className = NSStringFromClass(view.class);

    NSMutableArray<NSString *> *ancestors = [NSMutableArray array];
    UIView *current = view.superview;
    NSInteger depth = 0;
    while (current && depth < 4) {
        [ancestors addObject:NSStringFromClass(current.class)];
        current = current.superview;
        depth++;
    }
    probe.ancestorSignature = [ancestors componentsJoinedByString:@">"];
    probe.preciseTargeting = YES;

    // 与 draftL2RuleFromView 保持一致：父级有同类兄弟时，去重键会带上序号，
    // 否则历史删除留痕和已有规则都匹配不到这个元素。
    NSInteger sameClassCount = 0;
    NSInteger sameClassIndex = 0;
    if (view.superview) {
        NSString *viewClass = NSStringFromClass(view.class);
        for (UIView *sibling in view.superview.subviews) {
            if (![NSStringFromClass(sibling.class) isEqualToString:viewClass]) continue;
            if (sibling == view) sameClassIndex = sameClassCount;
            sameClassCount++;
        }
    }
    probe.sameClassIndex = sameClassIndex;
    probe.siblingIndexTargeting = (sameClassCount > 1);

    return [probe deduplicationKey];
}

- (CGFloat)_areaDimensionScoreForView:(UIView *)view didOcclude:(BOOL *)didOcclude {
    if (didOcclude) *didOcclude = NO;

    UIView *window = view.window;
    if (!window) return 0.5;

    CGRect rectInWindow = [view convertRect:view.bounds toView:window];
    CGFloat area = CGRectGetWidth(rectInWindow) * CGRectGetHeight(rectInWindow);
    CGFloat windowArea = CGRectGetWidth(window.bounds) * CGRectGetHeight(window.bounds);

    CGFloat areaScore = 0.5;
    if (windowArea > 0 && area >= 25.0 &&
        MIN(CGRectGetWidth(rectInWindow), CGRectGetHeight(rectInWindow)) >= 5.0) {
        CGFloat ratio = MAX(0.0, MIN(1.0, area / windowArea));
        areaScore = 1.0 - sqrt(ratio);
    }

    // 遮挡：与同容器内更早绘制、仍然可见的兄弟 frame 相交。
    // 限制比较数量，避免扁平容器内 O(n²) 的坐标转换拖慢主线程。
    BOOL occluded = NO;
    UIView *superview = view.superview;
    if (superview) {
        NSUInteger index = [superview.subviews indexOfObjectIdenticalTo:view];
        if (index != NSNotFound && index > 0) {
            NSUInteger start = index > 20 ? index - 20 : 0;
            for (NSUInteger i = start; i < index; i++) {
                UIView *sibling = superview.subviews[i];
                if (sibling.hidden || sibling.alpha <= 0.01) continue;
                CGRect siblingRect = [sibling convertRect:sibling.bounds toView:window];
                if (CGRectIsEmpty(siblingRect)) continue;
                if (CGRectIntersectsRect(rectInWindow, siblingRect)) {
                    occluded = YES;
                    break;
                }
            }
        }
    }

    if (didOcclude) *didOcclude = occluded;
    CGFloat score = areaScore * 0.85 + (occluded ? 1.0 : 0.0) * 0.15;
    return MIN(1.0, score);
}

@end
