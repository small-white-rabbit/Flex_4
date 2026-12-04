//
//  FLEXingSmartReport.m
//  FlexPatch — 智能识别中心的数据组装
//

#import "FLEXingSmartReport.h"
#import "FLEXingElementScorer.h"
#import "FLEXingOcclusionAnalyzer.h"
#import "FLEXingMethodAnalyzer.h"
#import "FLEXingAdSDKPresets.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingRuleStore.h"

@implementation FLEXingSDKPresence

- (NSString *)confidenceText {
    switch (self.confidence) {
        case FLEXingSDKConfidenceStrong: return @"已集成";
        case FLEXingSDKConfidenceMedium: return @"可能存在";
        case FLEXingSDKConfidenceWeak:   return @"仅单类命中";
        default:                         return @"未检测到";
    }
}

@end

@implementation FLEXingElementMapNode

- (NSString *)classNameText {
    UIView *view = self.view;
    return view ? NSStringFromClass(view.class) : @"（已释放）";
}

@end

@implementation FLEXingSmartReport

- (NSUInteger)keyPointCount {
    NSUInteger count = 0;
    for (FLEXingElementMapNode *node in self.ancestorNodes) {
        if (node.isKeyPoint) count++;
    }
    if (self.targetNode.isKeyPoint) count++;
    return count + [self _countKeyPointsInNodes:self.descendantRoots];
}

- (NSUInteger)_countKeyPointsInNodes:(NSArray<FLEXingElementMapNode *> *)nodes {
    NSUInteger count = 0;
    for (FLEXingElementMapNode *node in nodes) {
        if (node.isKeyPoint) count++;
        count += [self _countKeyPointsInNodes:node.children];
    }
    return count;
}

@end

// ─── 文案辅助 ────────────────────────────────────────────────────────────────

static NSString *FLEXingMapRoleText(FLEXingOcclusionRole role) {
    switch (role) {
        case FLEXingOcclusionRoleTarget:           return @"当前元素";
        case FLEXingOcclusionRolePureWrapper:      return @"纯包裹容器";
        case FLEXingOcclusionRoleStackArrangedChild: return @"Stack 排列子项";
        case FLEXingOcclusionRoleVisibleContentCarrier: return @"有可见内容的容器";
        case FLEXingOcclusionRoleSharedContainerStop: return @"共享容器（停止点）";
        case FLEXingOcclusionRoleConstraintShared: return @"约束共享层";
        default:                                   return @"普通层";
    }
}

static NSString *FLEXingMapRecommendationText(FLEXingOcclusionRecommendation recommendation) {
    switch (recommendation) {
        case FLEXingOcclusionRecommendationHidden:            return @"建议隐藏本层";
        case FLEXingOcclusionRecommendationReclaimConstraints: return @"建议回收宽高约束";
        case FLEXingOcclusionRecommendationReclaimFrame:      return @"建议回收 frame";
        case FLEXingOcclusionRecommendationManualConfirm:     return @"需人工确认";
        default:                                              return @"";
    }
}

static NSString *FLEXingRuleActionDisplayText(FLEXingRuleAction action) {
    switch (action) {
        case FLEXingRuleActionHidden:              return @"隐藏";
        case FLEXingRuleActionAlphaZero:           return @"透明";
        case FLEXingRuleActionDisableInteraction:  return @"禁用交互";
        case FLEXingRuleActionRemoveFromSuperview: return @"从父级移除";
        case FLEXingRuleActionPersistentHidden:    return @"持久隐藏";
        case FLEXingRuleActionReclaimConstraints:  return @"回收约束";
        case FLEXingRuleActionReclaimFrame:        return @"回收 frame";
        case FLEXingRuleActionReturnValue:         return @"返回值";
        case FLEXingRuleActionSetArgument:         return @"修改参数";
        case FLEXingRuleActionSkip:                return @"跳过调用";
        case FLEXingRuleActionFilterAdItems:       return @"过滤广告条目";
        case FLEXingRuleActionAutoCleanAdSubviews: return @"自动清扫";
        case FLEXingRuleActionBlockAdHosts:        return @"域名拦截";
        default:                                   return @"处理";
    }
}

// ─── 报告构建 ────────────────────────────────────────────────────────────────

@implementation FLEXingSmartReportBuilder

+ (FLEXingSmartReport *)buildReportForView:(UIView *)view bundleID:(NSString *)bundleID {
    FLEXingSmartReport *report = [FLEXingSmartReport new];
    report.bundleID = bundleID ?: @"";
    report.targetView = view;
    report.createdAt = [NSDate date];
    report.rulesByKey = [FLEXingRuleLookup rulesByDeduplicationKeyForBundle:report.bundleID];
    report.warnings = @[];
    report.ancestorNodes = @[];
    report.descendantRoots = @[];
    report.methodCandidates = @[];
    report.sdkPresences = @[];
    if (!view) return report;

    FLEXingElementScorer *scorer = [FLEXingElementScorer sharedScorer];
    FLEXingOcclusionAnalyzer *occlusion = [FLEXingOcclusionAnalyzer sharedAnalyzer];

    report.selfScore = [scorer scoreView:view];
    report.siblingRelation = [occlusion analyzeSiblingsForView:view];

    // ── 父链：analyzeChain 返回 target → root，反转成 root → target ──────────
    NSArray<FLEXingOcclusionNode *> *chain = [occlusion analyzeChainForView:view maxDepth:6];
    NSMutableArray<FLEXingElementMapNode *> *ancestors = [NSMutableArray array];
    NSInteger chainCount = (NSInteger)chain.count;
    for (NSInteger i = chainCount - 1; i >= 0; i--) {
        FLEXingOcclusionNode *occNode = chain[(NSUInteger)i];
        FLEXingElementMapNode *node = [self _mapNodeForOcclusionNode:occNode
                                                               depth:(i - (chainCount - 1))
                                                            bundleID:report.bundleID
                                                       rulesByKey:report.rulesByKey];
        if (i == 0) {
            node.relation = FLEXingElementMapRelationSelf;
            node.score = report.selfScore.totalScore;
            node.dimensionScores = report.selfScore.dimensionScores;
            node.reasons = report.selfScore.reasons;
            node.protectedElement = report.selfScore.isProtected;
            node.isKeyPoint = YES;
            report.targetNode = node;
        } else {
            node.relation = FLEXingElementMapRelationAncestor;
            node.isKeyPoint = node.hasRule ||
                occNode.recommendation != FLEXingOcclusionRecommendationNone;
        }
        [ancestors addObject:node];
    }
    // 目标视图本身可能不在父链里（异常情况），补一个兜底节点。
    if (!report.targetNode) {
        FLEXingElementMapNode *node = [FLEXingElementMapNode new];
        node.view = view;
        node.relation = FLEXingElementMapRelationSelf;
        node.depth = 0;
        node.score = report.selfScore.totalScore;
        node.dimensionScores = report.selfScore.dimensionScores;
        node.reasons = report.selfScore.reasons;
        node.protectedElement = report.selfScore.isProtected;
        node.isKeyPoint = YES;
        [ancestors addObject:node];
        report.targetNode = node;
    }
    report.ancestorNodes = ancestors;

    // ── 子树：按评分排序后重建父子关系，形成可折叠树 ────────────────────────
    NSArray<FLEXingElementScore *> *scores =
        [scorer rankCandidatesUnderView:view maxDepth:6 maxCount:300];
    NSMutableDictionary<NSValue *, FLEXingElementMapNode *> *nodeByView = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSValue *, NSMutableArray<FLEXingElementMapNode *> *> *childrenByView =
        [NSMutableDictionary dictionary];

    for (FLEXingElementScore *score in scores) {
        UIView *itemView = score.view;
        if (!itemView) continue;
        NSValue *key = [NSValue valueWithNonretainedObject:itemView];
        if (nodeByView[key]) continue;

        FLEXingElementMapNode *node = [self _mapNodeForScore:score bundleID:report.bundleID
                                                   rulesByKey:report.rulesByKey];
        node.relation = FLEXingElementMapRelationDescendant;
        nodeByView[key] = node;
        childrenByView[key] = [NSMutableArray array];
    }

    NSMutableArray<FLEXingElementMapNode *> *roots = [NSMutableArray array];
    for (FLEXingElementScore *score in scores) {
        UIView *itemView = score.view;
        if (!itemView) continue;
        NSValue *key = [NSValue valueWithNonretainedObject:itemView];
        FLEXingElementMapNode *node = nodeByView[key];
        if (!node) continue;

        // 向上找最近的、已纳入地图的祖先；找不到就挂到根。
        UIView *parentView = itemView.superview;
        FLEXingElementMapNode *parentNode = nil;
        while (parentView && parentView != view) {
            NSValue *parentKey = [NSValue valueWithNonretainedObject:parentView];
            parentNode = nodeByView[parentKey];
            if (parentNode) break;
            parentView = parentView.superview;
        }
        if (parentNode) {
            NSValue *parentKey = [NSValue valueWithNonretainedObject:parentView];
            [childrenByView[parentKey] addObject:node];
        } else {
            [roots addObject:node];
        }
    }

    // 回填 children 并按分数降序（关键点自然靠前）。
    for (NSValue *key in nodeByView) {
        FLEXingElementMapNode *node = nodeByView[key];
        NSArray<FLEXingElementMapNode *> *children = childrenByView[key] ?: @[];
        node.children = [children sortedArrayUsingComparator:^NSComparisonResult(FLEXingElementMapNode *a,
                                                                                FLEXingElementMapNode *b) {
            if (a.score == b.score) return NSOrderedSame;
            return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
        }];
    }

    // 计算相对深度并标记关键点。
    for (FLEXingElementMapNode *root in roots) {
        [self _assignDepth:1 toNode:root];
    }
    report.descendantRoots =
        [roots sortedArrayUsingComparator:^NSComparisonResult(FLEXingElementMapNode *a,
                                                              FLEXingElementMapNode *b) {
        if (a.score == b.score) return NSOrderedSame;
        return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
    }];

    // ── 方法候选 ─────────────────────────────────────────────────────────────
    NSArray<FLEXingMethodCandidate *> *methods =
        [FLEXingMethodAnalyzer rankCandidatesForView:view maxSuperclassDepth:3 maxCount:80];
    for (FLEXingMethodCandidate *candidate in methods) {
        FLEXingRule *probe = [FLEXingRule newLocalRuleForBundle:report.bundleID];
        probe.layer = FLEXingRuleLayerL1;
        probe.className = candidate.className;
        probe.selector = candidate.selector;
        probe.isClassMethod = candidate.isClassMethod;
        FLEXingRule *rule = probe.deduplicationKey.length > 0
            ? report.rulesByKey[probe.deduplicationKey] : nil;
        candidate.hasRule = (rule != nil);
        candidate.ruleEnabled = rule.enabled;
        candidate.ruleUUID = rule.ruleUUID;
    }
    report.methodCandidates = methods;

    // ── 广告 SDK ─────────────────────────────────────────────────────────────
    report.sdkPresences = [FLEXingAdSDKPresets detectPresencesForBundle:report.bundleID];

    return report;
}

+ (FLEXingElementMapNode *)_mapNodeForOcclusionNode:(FLEXingOcclusionNode *)occNode
                                               depth:(NSInteger)depth
                                            bundleID:(NSString *)bundleID
                                          rulesByKey:(NSDictionary<NSString *, FLEXingRule *> *)rulesByKey {
    FLEXingElementMapNode *node = [FLEXingElementMapNode new];
    node.view = occNode.view;
    node.depth = depth;
    node.roleText = FLEXingMapRoleText(occNode.role);
    node.recommendationText = FLEXingMapRecommendationText(occNode.recommendation);
    node.reasons = occNode.reasonText.length > 0 ? @[occNode.reasonText] : @[];
    node.children = @[];
    [self _applyRuleLinkageToNode:node bundleID:bundleID rulesByKey:rulesByKey];
    node.sdkName = occNode.view
        ? [FLEXingAdSDKPresets sdkNameForClassName:NSStringFromClass(occNode.view.class)]
        : nil;

    // ── 控制链路理解：这一层是什么、能控制什么、为什么子元素会一起生效 ──
    UIView *layerView = occNode.view;
    if (layerView) {
        NSString *layerClassName = NSStringFromClass(layerView.class);
        BOOL adRelated = [FLEXingAdControlHeuristics classNameLooksLikeAdRelated:layerClassName];
        FLEXingAdControlRole controlRole =
            [FLEXingAdControlHeuristics roleForClassName:layerClassName];

        if (adRelated && controlRole != FLEXingAdControlRoleGenericContainer) {
            node.roleText = [NSString stringWithFormat:@"%@ · %@",
                             [FLEXingAdControlHeuristics roleDisplayName:controlRole],
                             [FLEXingAdControlHeuristics scopeTextForRole:controlRole]];
            NSString *explanation = [FLEXingAdControlHeuristics explanationForRole:controlRole];
            NSMutableArray<NSString *> *reasons = [node.reasons mutableCopy] ?: [NSMutableArray array];
            if (explanation.length > 0) [reasons insertObject:explanation atIndex:0];
            node.reasons = reasons;
            node.isKeyPoint = YES;
            if (node.recommendationText.length == 0) {
                node.recommendationText = @"建议优先在这一层生成规则，可覆盖其下所有广告子元素";
            }
        } else if ([layerView.nextResponder isKindOfClass:[UIViewController class]]) {
            // 该层是页面控制器的根视图：整条链路里权限最高的可操作层级。
            UIViewController *hostController = (UIViewController *)layerView.nextResponder;
            NSString *controllerName = NSStringFromClass(hostController.class);
            node.roleText = [NSString stringWithFormat:@"页面控制点 · %@", controllerName];
            NSMutableArray<NSString *> *reasons = [node.reasons mutableCopy] ?: [NSMutableArray array];
            [reasons insertObject:@"该层挂载页面控制器，是这条链路里权限最高的可操作层级；在此处理可覆盖整页广告"
                          atIndex:0];
            node.reasons = reasons;
            node.isKeyPoint = YES;
            if (node.recommendationText.length == 0) {
                node.recommendationText = @"页面级控制点：优先在此生成规则";
            }
        }
    }
    return node;
}

+ (FLEXingElementMapNode *)_mapNodeForScore:(FLEXingElementScore *)score
                                   bundleID:(NSString *)bundleID
                                 rulesByKey:(NSDictionary<NSString *, FLEXingRule *> *)rulesByKey {
    FLEXingElementMapNode *node = [FLEXingElementMapNode new];
    node.view = score.view;
    node.score = score.totalScore;
    node.dimensionScores = score.dimensionScores;
    node.reasons = score.reasons;
    node.protectedElement = score.isProtected;
    node.roleText = score.isProtected ? @"系统保护" : @"子元素";
    node.recommendationText = @"";
    node.children = @[];
    node.sdkName = score.view
        ? [FLEXingAdSDKPresets sdkNameForClassName:NSStringFromClass(score.view.class)]
        : nil;
    [self _applyRuleLinkageToNode:node bundleID:bundleID rulesByKey:rulesByKey];

    // 广告相关子元素：直接标注它是什么、能控制的范围。
    if (!score.isProtected && score.view) {
        NSString *className = NSStringFromClass(score.view.class);
        if ([FLEXingAdControlHeuristics classNameLooksLikeAdRelated:className]) {
            FLEXingAdControlRole role = [FLEXingAdControlHeuristics roleForClassName:className];
            node.roleText = [NSString stringWithFormat:@"%@ · %@",
                             [FLEXingAdControlHeuristics roleDisplayName:role],
                             [FLEXingAdControlHeuristics scopeTextForRole:role]];
            node.reasons = @[[FLEXingAdControlHeuristics explanationForRole:role]];
        }
    }

    node.isKeyPoint = (score.totalScore >= 60.0 || score.isProtected ||
                       node.hasRule || node.sdkName.length > 0);
    return node;
}

+ (void)_applyRuleLinkageToNode:(FLEXingElementMapNode *)node
                       bundleID:(NSString *)bundleID
                     rulesByKey:(NSDictionary<NSString *, FLEXingRule *> *)rulesByKey {
    UIView *view = node.view;
    if (!view) return;

    NSString *key = [[FLEXingElementScorer sharedScorer] deduplicationKeyForView:view bundleID:bundleID];
    FLEXingRule *rule = key.length > 0 ? rulesByKey[key] : nil;
    if (!rule) {
        // 父链节点可能已有 L3 回收规则（只按类名去重）。
        NSString *className = NSStringFromClass(view.class);
        NSString *l3Key = [NSString stringWithFormat:@"%@|L3:%@", bundleID ?: @"", className];
        rule = rulesByKey[l3Key];
    }
    if (!rule) return;

    node.hasRule = YES;
    node.ruleUUID = rule.ruleUUID;
    node.ruleEnabled = rule.enabled;
    node.ruleActionText = FLEXingRuleActionDisplayText(rule.action);
}

+ (void)_assignDepth:(NSInteger)depth toNode:(FLEXingElementMapNode *)node {
    node.depth = depth;
    for (FLEXingElementMapNode *child in node.children) {
        [self _assignDepth:depth + 1 toNode:child];
    }
}

@end

// ─── 规则联动查询 ────────────────────────────────────────────────────────────

@implementation FLEXingRuleLookup

+ (NSDictionary<NSString *, FLEXingRule *> *)rulesByDeduplicationKeyForBundle:(NSString *)bundleID {
    NSArray<FLEXingRule *> *rules =
        [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID ?: @""];
    NSMutableDictionary<NSString *, FLEXingRule *> *map = [NSMutableDictionary dictionary];
    for (FLEXingRule *rule in rules) {
        NSString *key = [rule deduplicationKey];
        if (key.length == 0) continue;
        FLEXingRule *existing = map[key];
        // 同一键有多条时优先展示启用中的那条。
        if (!existing || (!existing.enabled && rule.enabled)) {
            map[key] = rule;
        }
    }
    return map;
}

+ (FLEXingRule *)ruleForClass:(NSString *)className
                     selector:(NSString *)selector
                isClassMethod:(BOOL)isClassMethod
                     bundleID:(NSString *)bundleID {
    if (className.length == 0 || selector.length == 0) return nil;

    FLEXingRule *probe = [FLEXingRule newLocalRuleForBundle:bundleID ?: @""];
    probe.layer = FLEXingRuleLayerL1;
    probe.className = className;
    probe.selector = selector;
    probe.isClassMethod = isClassMethod;

    NSString *key = [probe deduplicationKey];
    if (key.length == 0) return nil;
    return [self rulesByDeduplicationKeyForBundle:bundleID][key];
}

+ (FLEXingRule *)ruleForView:(UIView *)view bundleID:(NSString *)bundleID {
    if (!view) return nil;
    NSString *key = [[FLEXingElementScorer sharedScorer] deduplicationKeyForView:view
                                                                        bundleID:bundleID ?: @""];
    if (key.length == 0) return nil;
    return [self rulesByDeduplicationKeyForBundle:bundleID][key];
}

+ (NSArray<FLEXingRule *> *)rulesMatchingView:(UIView *)view bundleID:(NSString *)bundleID {
    if (!view) return @[];
    NSMutableArray<FLEXingRule *> *result = [NSMutableArray array];

    FLEXingRule *exact = [self ruleForView:view bundleID:bundleID];
    if (exact) [result addObject:exact];

    NSString *className = NSStringFromClass(view.class);
    NSString *l3Key = [NSString stringWithFormat:@"%@|L3:%@", bundleID ?: @"", className];
    FLEXingRule *reclaim = [self rulesByDeduplicationKeyForBundle:bundleID][l3Key];
    if (reclaim && reclaim != exact) [result addObject:reclaim];

    return result;
}

@end
