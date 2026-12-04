//
//  FLEXingElementScorer.m
//  FlexPatch — 候选元素评分器
//

#import "FLEXingElementScorer.h"
#import "FLEXingElementPriors.h"
#import "FLEXingRuleModel.h"
#import "FLEXingRuleStore.h"

NSString * const FLEXingElementScoreDimensionText        = @"text";
NSString * const FLEXingElementScoreDimensionClass       = @"class";
NSString * const FLEXingElementScoreDimensionArea        = @"area";
NSString * const FLEXingElementScoreDimensionInteraction = @"interaction";
NSString * const FLEXingElementScoreDimensionHistory     = @"history";

@interface FLEXingElementScore ()
@property (nonatomic, weak) UIView *view;
@property (nonatomic) CGFloat totalScore;
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *dimensionScores;
@property (nonatomic, copy) NSArray<NSString *> *reasons;
@property (nonatomic) BOOL isProtected;
@end

@implementation FLEXingElementScore
@end

@interface FLEXingElementScorer ()
/// 批量评分时复用一份同类规则快照，避免每个候选都去拷贝一次 store 数组。
@property (nonatomic, copy, nullable) NSSet<NSString *> *batchActiveRuleKeys;
- (FLEXingElementScore *)_scoreView:(UIView *)view activeRuleKeys:(NSSet<NSString *> *)keys;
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
    if (!view) {
        FLEXingElementScore *empty = [FLEXingElementScore new];
        empty.totalScore = 0;
        empty.dimensionScores = @{};
        empty.reasons = @[];
        empty.isProtected = NO;
        return empty;
    }

    NSSet<NSString *> *keys = self.batchActiveRuleKeys;
    if (!keys) {
        keys = [self _activeRuleKeysForBundle:NSBundle.mainBundle.bundleIdentifier ?: @""];
    }
    return [self _scoreView:view activeRuleKeys:keys];
}

- (FLEXingElementScore *)_scoreView:(UIView *)view activeRuleKeys:(NSSet<NSString *> *)keys {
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
    score.dimensionScores = @{
        FLEXingElementScoreDimensionText:        @(textScore),
        FLEXingElementScoreDimensionClass:       @(classScore),
        FLEXingElementScoreDimensionArea:        @(areaScore),
        FLEXingElementScoreDimensionInteraction: @(interactionScore),
        FLEXingElementScoreDimensionHistory:     @(historyScore),
    };
    score.reasons = reasons;

    CGFloat total = textScore * 0.30
                  + classScore * 0.20
                  + areaScore * 0.20
                  + interactionScore * 0.15
                  + historyScore * 0.15;
    total *= 100.0;
    total = MAX(0.0, MIN(100.0, total));
    if (isProtected) total = MIN(total, 15.0);
    score.totalScore = total;

    return score;
}

// ─── 批量收集 + 排序 ─────────────────────────────────────────────────────────

- (NSArray<FLEXingElementScore *> *)rankCandidatesUnderView:(UIView *)root
                                                    maxDepth:(NSInteger)maxDepth
                                                    maxCount:(NSInteger)maxCount {
    if (!root) return @[];
    if (maxDepth <= 0) maxDepth = 6;
    if (maxCount <= 0) maxCount = 300;

    self.batchActiveRuleKeys = [self _activeRuleKeysForBundle:NSBundle.mainBundle.bundleIdentifier ?: @""];

    NSMutableArray<UIView *> *views = [NSMutableArray array];
    [self _collectSubviewsOfView:root depth:1 maxDepth:maxDepth maxCount:maxCount into:views];

    NSMutableArray<FLEXingElementScore *> *scores = [NSMutableArray arrayWithCapacity:views.count];
    for (UIView *view in views) {
        if (!view) continue;
        [scores addObject:[self _scoreView:view activeRuleKeys:self.batchActiveRuleKeys ?: [NSSet set]]];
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
    if (views.count == 0) return @[];

    NSSet<NSString *> *keys = [self _activeRuleKeysForBundle:NSBundle.mainBundle.bundleIdentifier ?: @""];
    NSMutableArray<FLEXingElementScore *> *scores = [NSMutableArray arrayWithCapacity:views.count];
    for (UIView *view in views) {
        if (!view) continue;
        [scores addObject:[self _scoreView:view activeRuleKeys:keys]];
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
