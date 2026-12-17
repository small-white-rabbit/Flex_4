//
//  FLEXingSmartReport.m
//  FlexPatch — 智能识别中心的数据组装
//

#import "FLEXingSmartReport.h"
#import <objc/runtime.h>
#import "FLEXingLaunchLifecycleAnalyzer.h"
#import "FLEXingFeedStructureAnalyzer.h"
#import "FLEXingElementScorer.h"
#import "FLEXingAdEvidenceModel.h"
#import "FLEXingOcclusionAnalyzer.h"
#import "FLEXingMethodAnalyzer.h"
#import "FLEXingAdSDKPresets.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingRuleStore.h"
#import "FLEXingViewEngine.h"
#import "FLEXingAdControlChainAnalyzer.h"
#import "FLEXingDataFlowAnalyzer.h"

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
        case FLEXingRuleActionHideWebAd:           return @"网页广告隐藏";
        default:                                   return @"处理";
    }
}

// ─── 报告构建 ────────────────────────────────────────────────────────────────

@interface FLEXingSmartReportBuilder ()
/// 信息流根治：从视图出发，旁路收集 cell / 列表 dataSource / delegate / 模型 / VC / ivar 里的关键类。
+ (NSArray<FLEXingMethodCandidate *> *)_environmentCandidatesForView:(UIView *)view
                                                           bundleID:(NSString *)bundleID;
+ (void)_collectEnvironmentClasses:(NSMutableOrderedSet<NSString *> *)out
                        fromObject:(id)object
                          maxDepth:(NSInteger)maxDepth
                              seen:(NSMutableSet<NSValue *> *)seen
                            budget:(NSInteger *)budget
                           binding:(NSString *)binding
                          distance:(NSInteger)distance
                    bindingByClass:(NSMutableDictionary<NSString *, NSDictionary *> *)bindingByClass;
+ (BOOL)_isUsableEnvironmentClass:(NSString *)className;
@end

@implementation FLEXingSmartReportBuilder

+ (FLEXingSmartReport *)buildReportForView:(UIView *)view bundleID:(NSString *)bundleID {
    return [self buildReportForView:view bundleID:bundleID behaviorSession:nil];
}

+ (FLEXingSmartReport *)buildReportForView:(UIView *)view
                                  bundleID:(NSString *)bundleID
                           behaviorSession:(FLEXingNavigationObservationSession *)session {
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
    report.containerTypeText = @"未识别";
    report.insertionCandidates = @[];
    report.cellToModelLinkText = @"";
    report.launchControlObjectClassName = nil;
    report.launchFinishCandidates = @[];
    report.controlChainCandidates = @[];
    report.listContext = nil;
    report.modelBindings = @[];
    report.dataOutletMatches = @[];
    report.evidenceVerdicts = @[];
    report.protectedNeighbors = @[];
    report.actionRiskNotes = @[];
    if (!view) return report;

    FLEXingElementScorer *scorer = [FLEXingElementScorer sharedScorer];
    FLEXingOcclusionAnalyzer *occlusion = [FLEXingOcclusionAnalyzer sharedAnalyzer];

    report.selfScore = [scorer scoreView:view behaviorSession:session];
    report.siblingRelation = [occlusion analyzeSiblingsForView:view];

    // ── 父链：analyzeChain 返回 target → root，反转成 root → target ──────────
    NSArray<FLEXingOcclusionNode *> *chain = [occlusion analyzeChainForView:view maxDepth:10];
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
            node.multiDimensionScores = report.selfScore.multiDimensionScores;
            node.multiDimensionReasons = report.selfScore.multiDimensionReasons;
            node.interactionSummary = report.selfScore.interactionSummary;
            node.reasons = report.selfScore.reasons;
            node.protectedElement = report.selfScore.isProtected;
            node.isKeyPoint = (node.score >= FLEXingAdScoreThresholdKeyPoint ||
                               node.hasRule || node.sdkName.length > 0);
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
        node.multiDimensionScores = report.selfScore.multiDimensionScores;
        node.multiDimensionReasons = report.selfScore.multiDimensionReasons;
        node.interactionSummary = report.selfScore.interactionSummary;
        node.reasons = report.selfScore.reasons;
        node.protectedElement = report.selfScore.isProtected;
        node.sdkName = [FLEXingAdSDKPresets sdkNameForClassName:NSStringFromClass(view.class)];
        node.isKeyPoint = (node.score >= FLEXingAdScoreThresholdKeyPoint ||
                           node.hasRule || node.sdkName.length > 0);
        [ancestors addObject:node];
        report.targetNode = node;
    }
    report.ancestorNodes = ancestors;

    // ── 子树：按评分排序后重建父子关系，形成可折叠树 ────────────────────────
    NSArray<FLEXingElementScore *> *scores =
        [scorer rankCandidatesUnderView:view maxDepth:8 maxCount:600 behaviorSession:session];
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
    report.controlChainCandidates = [FLEXingAdControlChainAnalyzer candidatesForView:view
        maxDepth:8 maxCount:24];

    report.descendantRoots =
        [roots sortedArrayUsingComparator:^NSComparisonResult(FLEXingElementMapNode *a,
                                                              FLEXingElementMapNode *b) {
        if (a.score == b.score) return NSOrderedSame;
        return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
    }];

    // ── 方法候选：类链（深度 5）+ 环境关键类（信息流根治）────────────────────
    NSArray<FLEXingMethodCandidate *> *methods =
        [FLEXingMethodAnalyzer rankCandidatesForView:view maxSuperclassDepth:5 maxCount:120];
    NSMutableArray<FLEXingMethodCandidate *> *merged = [methods mutableCopy];

    // 信息流广告的关键控制点往往不在选中视图的类链上，而在：
    // 宿主 cell、列表 dataSource/delegate、cell 的 model、页面 VC、以及它们的 ivar 里。
    NSArray<FLEXingMethodCandidate *> *environment =
        [self _environmentCandidatesForView:view bundleID:report.bundleID];
    NSMutableSet<NSString *> *seenCandidateKeys = [NSMutableSet set];
    for (FLEXingMethodCandidate *candidate in merged) {
        [seenCandidateKeys addObject:[NSString stringWithFormat:@"%d|%@|%@",
                                      candidate.isClassMethod ? 1 : 0,
                                      candidate.className ?: @"",
                                      candidate.selector ?: @""]];
    }
    for (FLEXingMethodCandidate *candidate in environment) {
        NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                         candidate.isClassMethod ? 1 : 0,
                         candidate.className ?: @"",
                         candidate.selector ?: @""];
        if ([seenCandidateKeys containsObject:key]) continue;
        [seenCandidateKeys addObject:key];
        [merged addObject:candidate];
    }

    // ── 元素绑定 + 用途 + 控制力：统一打分，再按「同家族同一用途」去重 ──
    for (FLEXingMethodCandidate *candidate in merged) {
        if (candidate.bindingText.length == 0) {
            // 类链候选：superclassDepth = 0 就是选中元素自身，越往上离元素越远。
            candidate.bindingText = candidate.superclassDepth <= 0
                ? @"选中元素自身"
                : [NSString stringWithFormat:@"选中元素父类（%ld 层）", (long)candidate.superclassDepth];
            candidate.bindingDistance = MIN(MAX(candidate.superclassDepth, 0), 5);
        }
        if (candidate.effectText.length == 0) {
            candidate.effectText =
                [FLEXingAdControlHeuristics effectTextForSelector:candidate.selector
                                                           action:candidate.suggestedAction];
        }
        if (candidate.controlText.length == 0) {
            candidate.controlText =
                [FLEXingAdControlHeuristics controlTextForSelector:candidate.selector
                                                      typeEncoding:candidate.typeEncoding];
        }
        // 综合分 = 角色基础分 35% + 元素绑定 40 + 用途 30 + 控制力 15，封顶 100。
        CGFloat base = MIN(MAX(candidate.score, 0), 100) * 0.35;
        CGFloat evidence = MAX(0, 40 - 7 * MIN(MAX(candidate.bindingDistance, 0), 5));
        NSInteger effectRank = [FLEXingAdControlHeuristics effectRankForSelector:candidate.selector
                                                                         action:candidate.suggestedAction];
        CGFloat effect = MAX(0, 30 - 6 * effectRank);
        NSInteger controlRank = [FLEXingAdControlHeuristics controlRankForSelector:candidate.selector
                                                                      typeEncoding:candidate.typeEncoding];
        CGFloat control = controlRank == 0 ? 15 : (controlRank == 1 ? 10 : 4);
        candidate.priorityScore = MIN(100, base + evidence + effect + control);
        candidate.score = candidate.priorityScore;
    }

    [merged sortUsingComparator:^NSComparisonResult(FLEXingMethodCandidate *a,
                                                    FLEXingMethodCandidate *b) {
        if (a.priorityScore != b.priorityScore) {
            return a.priorityScore > b.priorityScore ? NSOrderedAscending : NSOrderedDescending;
        }
        if (a.bindingDistance != b.bindingDistance) {
            return a.bindingDistance < b.bindingDistance ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a.className compare:b.className];
    }];

    // 同一 SDK 家族 + 同一用途最多保留 2 条，避免「同分行、只差类名」的一长串候选。
    NSMutableArray<FLEXingMethodCandidate *> *deduped =
        [NSMutableArray arrayWithCapacity:merged.count];
    NSMutableDictionary<NSString *, NSNumber *> *familyEffectCounts = [NSMutableDictionary dictionary];
    for (FLEXingMethodCandidate *candidate in merged) {
        NSString *family = [FLEXingAdControlHeuristics classNameFamilyKey:candidate.className];
        if (family.length == 0) family = (candidate.className ?: @"").lowercaseString;
        NSString *dedupeKey = [NSString stringWithFormat:@"%@|%@", family, candidate.effectText ?: @""];
        NSInteger kept = [familyEffectCounts[dedupeKey] integerValue];
        if (kept >= 2) continue;
        familyEffectCounts[dedupeKey] = @(kept + 1);
        [deduped addObject:candidate];
    }
    merged = deduped;

    for (FLEXingMethodCandidate *candidate in merged) {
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
    report.methodCandidates = merged;

    // ── 广告 SDK ─────────────────────────────────────────────────────────────
    report.sdkPresences = [FLEXingAdSDKPresets detectPresencesForBundle:report.bundleID];

    // ── 批次 1：信息流列表架构判定 + 插入点候选（§6.1 / §6.3 F0）────────
    FLEXingFeedContainerType containerType = [FLEXingFeedStructureAnalyzer containerTypeForView:view];
    report.containerTypeText = FLEXingFeedContainerTypeDisplayName(containerType);
    report.insertionCandidates = [FLEXingFeedStructureAnalyzer insertionCandidatesForView:view maxCount:20];
    report.cellToModelLinkText = [FLEXingFeedStructureAnalyzer cellToModelLinkDescriptionForView:view];

    // ── 批次 2：启动广告控制对象 + 结束/跳过 selector 候选（§5.1 L-R2/L-R3）───
    id launchControlObject = [FLEXingLaunchLifecycleAnalyzer controlObjectCandidateForView:view];
    if (launchControlObject) {
        report.launchControlObjectClassName = NSStringFromClass([launchControlObject class]);
        report.launchFinishCandidates =
            [FLEXingLaunchLifecycleAnalyzer finishCandidatesForControlObject:launchControlObject maxCount:15];
    }

    // ── 2026-12 审查：列表 / 数据证据 + 五问结论（只读，任何异常降级为空）────
    @try {
        [self _buildListEvidenceForView:view report:report];
    } @catch (__unused NSException *exception) {
    }

    return report;
}

#pragma mark - 列表 / 数据证据（只读）

static BOOL FLEXingSmartIsListView(UIView *view) {
    return [view isKindOfClass:UITableView.class] || [view isKindOfClass:UICollectionView.class];
}

static BOOL FLEXingSmartIsListCell(UIView *view) {
    return [view isKindOfClass:UITableViewCell.class] || [view isKindOfClass:UICollectionViewCell.class];
}

static BOOL FLEXingSmartFieldsTruthyAd(NSArray *fields) {
    for (NSDictionary *field in [fields isKindOfClass:NSArray.class] ? fields : @[]) {
        if (![field isKindOfClass:NSDictionary.class]) continue;
        NSString *name = [field[@"name"] isKindOfClass:NSString.class] ? [field[@"name"] lowercaseString] : @"";
        BOOL strongName = NO;
        for (NSString *word in @[@"isad", @"advert", @"sponsor", @"promot", @"commercial"]) {
            if ([name containsString:word]) { strongName = YES; break; }
        }
        if (!strongName) continue;
        id value = field[@"value"];
        if ([value isKindOfClass:NSNumber.class] && [value doubleValue] != 0) return YES;
        if ([value isKindOfClass:NSString.class]) {
            NSString *lower = [(NSString *)value lowercaseString];
            if (lower.length > 0 && ![lower isEqualToString:@"0"] && ![lower isEqualToString:@"false"] &&
                ![lower isEqualToString:@"no"]) return YES;
        }
    }
    return NO;
}

static NSString *FLEXingSmartFieldsText(NSArray *fields, NSUInteger limit) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSDictionary *field in [fields isKindOfClass:NSArray.class] ? fields : @[]) {
        if (parts.count >= limit) break;
        if (![field isKindOfClass:NSDictionary.class]) continue;
        [parts addObject:[NSString stringWithFormat:@"%@=%@", field[@"name"] ?: @"?", field[@"value"] ?: @""]];
    }
    return [parts componentsJoinedByString:@", "];
}

/// 相邻可见 Cell（cellForRowAtIndexPath / cellForItemAtIndexPath 只返回可见 Cell，不会触发数据源创建）。
static UIView *FLEXingSmartVisibleCell(UIView *list, NSInteger section, NSInteger row) {
    if (section < 0 || row < 0) return nil;
    NSIndexPath *indexPath = [NSIndexPath indexPathForRow:row inSection:section];
    if ([list isKindOfClass:UITableView.class]) {
        UITableView *table = (UITableView *)list;
        if (section >= table.numberOfSections || row >= [table numberOfRowsInSection:section]) return nil;
        return [table cellForRowAtIndexPath:indexPath];
    }
    if ([list isKindOfClass:UICollectionView.class]) {
        UICollectionView *collection = (UICollectionView *)list;
        if (section >= collection.numberOfSections || row >= [collection numberOfItemsInSection:section]) return nil;
        return [collection cellForItemAtIndexPath:[NSIndexPath indexPathForItem:row inSection:section]];
    }
    return nil;
}

static BOOL FLEXingSmartRuleHidesView(FLEXingRule *rule) {
    switch (rule.action) {
        case FLEXingRuleActionHidden:
        case FLEXingRuleActionAlphaZero:
        case FLEXingRuleActionRemoveFromSuperview:
        case FLEXingRuleActionPersistentHidden:
        case FLEXingRuleActionCollapseAdCell:
        case FLEXingRuleActionReclaimFrame:
        case FLEXingRuleActionReclaimConstraints:
            return YES;
        default:
            return NO;
    }
}

+ (void)_buildListEvidenceForView:(UIView *)view report:(FLEXingSmartReport *)report {
    // ── 定位宿主 Cell 与列表 ──
    UIView *cellView = nil;
    UIView *list = nil;
    NSInteger guard = 0;
    for (UIView *cursor = view; cursor && guard < 16; cursor = cursor.superview, guard++) {
        if (!cellView && FLEXingSmartIsListCell(cursor)) cellView = cursor;
        if (FLEXingSmartIsListView(cursor)) { list = cursor; break; }
    }

    NSString *cellClass = cellView ? (NSStringFromClass(cellView.class) ?: @"") : @"";
    NSInteger section = -1, row = -1;
    NSMutableDictionary *context = nil;
    if (list) {
        BOOL isTable = [list isKindOfClass:UITableView.class];
        id dataSource = isTable ? ((UITableView *)list).dataSource : ((UICollectionView *)list).dataSource;
        id delegate = isTable ? ((UITableView *)list).delegate : ((UICollectionView *)list).delegate;
        NSIndexPath *indexPath = nil;
        if (cellView && isTable && [cellView isKindOfClass:UITableViewCell.class]) {
            indexPath = [(UITableView *)list indexPathForCell:(UITableViewCell *)cellView];
        } else if (cellView && !isTable && [cellView isKindOfClass:UICollectionViewCell.class]) {
            indexPath = [(UICollectionView *)list indexPathForCell:(UICollectionViewCell *)cellView];
        }
        if (indexPath.length >= 2) {
            section = (NSInteger)[indexPath indexAtPosition:0];
            row = (NSInteger)[indexPath indexAtPosition:1];
        }
        NSInteger sections = isTable ? [(UITableView *)list numberOfSections] : [(UICollectionView *)list numberOfSections];
        NSInteger totalRows = 0;
        for (NSInteger s = 0; s < sections && s < 50; s++) {
            totalRows += isTable ? [(UITableView *)list numberOfRowsInSection:s] : [(UICollectionView *)list numberOfItemsInSection:s];
        }
        NSInteger rowsInSection = -1;
        if (section >= 0 && section < sections) {
            rowsInSection = isTable ? [(UITableView *)list numberOfRowsInSection:section]
                                    : [(UICollectionView *)list numberOfItemsInSection:section];
        }
        NSString *host = @"";
        UIResponder *responder = list.nextResponder;
        NSInteger depth = 0;
        while (responder && depth++ < 64) {
            if ([responder isKindOfClass:UIViewController.class]) { host = NSStringFromClass(responder.class) ?: @""; break; }
            responder = responder.nextResponder;
        }
        context = [NSMutableDictionary dictionary];
        context[@"listClass"] = NSStringFromClass(list.class) ?: @"";
        context[@"kind"] = isTable ? @"UITableView" : @"UICollectionView";
        context[@"dataSourceClass"] = dataSource ? (NSStringFromClass([dataSource class]) ?: @"") : @"";
        context[@"delegateClass"] = delegate ? (NSStringFromClass([delegate class]) ?: @"") : @"";
        context[@"hostViewController"] = host;
        context[@"cellClass"] = cellClass;
        context[@"section"] = @(section);
        context[@"row"] = @(row);
        context[@"rowsInSection"] = @(rowsInSection);
        context[@"numberOfSections"] = @(sections);
        context[@"totalRows"] = @(totalRows);
        context[@"targetIsCell"] = @(cellView == view);
        NSDictionary *observation = FLEXingDataFlowListObservationForList(list);
        if (observation) context[@"observation"] = observation;
        context[@"observationActive"] = @(FLEXingDataFlowListObservationActive());
        report.listContext = context;
    }

    // ── Cell ↔ Model 绑定 ──
    NSArray<NSDictionary *> *bindings = cellView ? (FLEXingDataFlowModelBindingsForCell(cellView) ?: @[]) : @[];
    report.modelBindings = bindings;

    // ── 数据出口匹配 ──
    NSDictionary *diagnostics = FLEXingDataFlowDiagnosticsForBundle(report.bundleID) ?: @{};
    NSMutableArray *matches = [NSMutableArray array];
    NSMutableSet<NSString *> *modelClasses = [NSMutableSet set];
    for (NSDictionary *binding in bindings) {
        NSString *modelClass = binding[@"runtimeClass"];
        if (modelClass.length > 0) [modelClasses addObject:modelClass];
        NSDictionary *registered = [binding[@"dataFlowMatch"] isKindOfClass:NSDictionary.class] ? binding[@"dataFlowMatch"] : nil;
        if (registered) {
            [matches addObject:@{@"kind": @"pointer", @"modelClass": modelClass ?: @"",
                                 @"objectId": registered[@"objectId"] ?: @"",
                                 @"selector": registered[@"source"] ?: @"",
                                 @"index": registered[@"index"] ?: @0,
                                 @"eventId": registered[@"eventId"] ?: @""}];
        }
    }
    NSArray *events = [diagnostics[@"events"] isKindOfClass:NSArray.class] ? diagnostics[@"events"] : @[];
    NSMutableSet<NSString *> *seenOutlets = [NSMutableSet set];
    for (NSDictionary *event in events.reverseObjectEnumerator) {
        if (matches.count >= 8) break;
        NSMutableArray *objects = [NSMutableArray array];
        [objects addObjectsFromArray:[event[@"adLikeObjects"] isKindOfClass:NSArray.class] ? event[@"adLikeObjects"] : @[]];
        [objects addObjectsFromArray:[event[@"insertedObjects"] isKindOfClass:NSArray.class] ? event[@"insertedObjects"] : @[]];
        for (NSDictionary *object in objects) {
            NSString *className = object[@"className"];
            if (![modelClasses containsObject:className ?: @""]) continue;
            NSString *key = [NSString stringWithFormat:@"%@|%@", event[@"hostClass"] ?: @"", event[@"selector"] ?: @""];
            if ([seenOutlets containsObject:key]) break;
            [seenOutlets addObject:key];
            [matches addObject:@{@"kind": @"sameClassEvent", @"modelClass": className ?: @"",
                                 @"hostClass": event[@"hostClass"] ?: @"", @"selector": event[@"selector"] ?: @"",
                                 @"index": object[@"index"] ?: @0, @"eventId": event[@"eventId"] ?: @"",
                                 @"eventType": event[@"eventType"] ?: @"",
                                 @"beforeCount": event[@"beforeCount"] ?: @0, @"afterCount": event[@"afterCount"] ?: @0}];
            break;
        }
    }
    report.dataOutletMatches = matches;

    // ── 相邻行（必须保留的正常内容）──
    NSMutableArray *neighbors = [NSMutableArray array];
    NSUInteger normalNeighbors = 0;
    if (list && section >= 0 && row >= 0) {
        for (NSInteger delta = -1; delta <= 1; delta += 2) {
            UIView *other = FLEXingSmartVisibleCell(list, section, row + delta);
            if (!other) continue;
            NSString *otherClass = NSStringFromClass(other.class) ?: @"";
            NSArray *otherBindings = FLEXingDataFlowModelBindingsForCell(other) ?: @[];
            NSDictionary *first = otherBindings.firstObject;
            NSString *otherModel = first[@"runtimeClass"] ?: @"";
            BOOL otherAd = FLEXingDataFlowClassNameLooksLikeAd(otherClass) || FLEXingDataFlowClassNameLooksLikeAd(otherModel) ||
                           FLEXingSmartFieldsTruthyAd(first[@"fields"]);
            if (!otherAd) normalNeighbors++;
            [neighbors addObject:@{@"section": @(section), @"row": @(row + delta), @"cellClass": otherClass,
                                   @"modelClass": otherModel, @"looksLikeAd": @(otherAd),
                                   @"sameCellClass": @([otherClass isEqualToString:cellClass])}];
        }
    }
    report.protectedNeighbors = neighbors;

    // ── 五问结论 ──
    NSMutableArray *verdicts = [NSMutableArray array];
    CGFloat score = report.selfScore.totalScore;
    BOOL cellAdName = cellClass.length > 0 && FLEXingDataFlowClassNameLooksLikeAd(cellClass);
    NSInteger viewLevel = score >= FLEXingAdScoreThresholdRecommend ? 3
                        : (score >= FLEXingAdScoreThresholdKeyPoint ? 2 : (score >= FLEXingAdScoreThresholdSuspect ? 1 : 0));
    if (cellAdName && viewLevel < 2) viewLevel = 2;
    NSArray *viewWords = @[@"不像广告", @"可疑", @"可能是广告", @"很可能是广告"];
    [verdicts addObject:@{
        @"id": @"isAdObject", @"question": @"这个视图是广告吗？",
        @"verdict": viewWords[(NSUInteger)viewLevel], @"level": @(viewLevel),
        @"detail": [NSString stringWithFormat:@"14 维评分 %.0f%@%@。只代表视图层特征，不代表可以安全屏蔽。", score,
                    report.selfScore.isProtected ? @"（系统保护元素）" : @"",
                    cellAdName ? [NSString stringWithFormat:@"；宿主 Cell %@ 类名带广告语义", cellClass] : @""]
    }];

    NSDictionary *adBinding = nil;
    BOOL adBindingTruthy = NO;
    for (NSDictionary *binding in bindings) {
        BOOL truthy = FLEXingSmartFieldsTruthyAd(binding[@"fields"]);
        if ([binding[@"classLooksLikeAd"] boolValue] || truthy) { adBinding = binding; adBindingTruthy = truthy; break; }
    }
    BOOL pointerMatched = NO;
    for (NSDictionary *match in matches) if ([match[@"kind"] isEqualToString:@"pointer"]) { pointerMatched = YES; break; }
    NSInteger modelLevel = 0;
    NSString *modelVerdict = nil;
    NSString *modelDetail = nil;
    if (!cellView) {
        modelVerdict = @"不适用";
        modelDetail = @"当前元素不在列表 Cell 里，没有可读取的绑定模型。";
    } else if (bindings.count == 0) {
        modelVerdict = @"未找到绑定模型";
        modelDetail = @"Cell 的 strong / copy 属性里没有业务模型对象（模型可能放在 weak 属性、字典或子视图里）。可启动列表运行时观察后再分析。";
    } else if (adBinding) {
        modelLevel = (adBindingTruthy && [adBinding[@"classLooksLikeAd"] boolValue]) || pointerMatched ? 3 : 2;
        modelVerdict = modelLevel == 3 ? @"很可能是广告数据" : @"可能是广告数据";
        NSString *fieldText = FLEXingSmartFieldsText(adBinding[@"fields"], 4);
        modelDetail = [NSString stringWithFormat:@"%@.%@ → %@%@%@", adBinding[@"ownerClass"] ?: @"", adBinding[@"property"] ?: @"",
                       adBinding[@"runtimeClass"] ?: @"",
                       fieldText.length > 0 ? [NSString stringWithFormat:@"（%@）", fieldText] : @"",
                       pointerMatched ? @"；同一对象出现在数据出口里（最强证据）" : @""];
    } else {
        NSDictionary *first = bindings.firstObject;
        modelVerdict = @"绑定模型无广告特征";
        NSString *fieldText = FLEXingSmartFieldsText(first[@"fields"], 4);
        modelDetail = [NSString stringWithFormat:@"%@ → %@%@。广告可能靠类型字段区分，请核对字段值。", first[@"property"] ?: @"",
                       first[@"runtimeClass"] ?: @"",
                       fieldText.length > 0 ? [NSString stringWithFormat:@"（%@）", fieldText] : @""];
    }
    [verdicts addObject:@{@"id": @"isAdDataModel", @"question": @"它绑定的是广告数据模型吗？",
                          @"verdict": modelVerdict, @"level": @(modelLevel), @"detail": modelDetail ?: @""}];

    NSDictionary *outletMatch = nil;
    for (NSDictionary *match in matches) {
        if ([match[@"kind"] isEqualToString:@"sameClassEvent"] || [match[@"selector"] length] > 0) { outletMatch = match; break; }
    }
    NSInteger insertionLevel = 0;
    NSString *insertionVerdict = @"未知";
    NSString *insertionDetail = @"还没有数据出口证据。数据出口只在 FilterAdItems 或外部情报模板接管的方法上记录。";
    if (outletMatch) {
        insertionLevel = 3;
        insertionVerdict = @"已观察到数据入口";
        NSString *host = outletMatch[@"hostClass"] ?: @"";
        insertionDetail = [NSString stringWithFormat:@"%@%@ 返回的数组第 %@ 位出现 %@；可在该出口上用 FilterAdItems(13)。",
                           host.length > 0 ? [NSString stringWithFormat:@"-[%@ ", host] : @"-",
                           host.length > 0 ? [NSString stringWithFormat:@"%@]", outletMatch[@"selector"] ?: @""] : (outletMatch[@"selector"] ?: @""),
                           outletMatch[@"index"] ?: @0, outletMatch[@"modelClass"] ?: @""];
    } else if ([context[@"dataSourceClass"] length] > 0) {
        insertionLevel = 1;
        insertionVerdict = @"仅知展示侧数据源";
        insertionDetail = [NSString stringWithFormat:@"列表数据源 %@ 是展示侧，不是已证实的插入点。需在它返回数组的方法上做数据流观察后才能确认上游入口。",
                           context[@"dataSourceClass"]];
    }
    [verdicts addObject:@{@"id": @"isInsertionPoint", @"question": @"广告数据从哪个方法进入列表？",
                          @"verdict": insertionVerdict, @"level": @(insertionLevel), @"detail": insertionDetail}];

    NSInteger locationLevel = 0;
    NSString *locationVerdict = @"不在列表中";
    NSString *locationDetail = @"当前元素不属于 UITableView / UICollectionView，按普通视图处理。";
    if (context) {
        locationLevel = section >= 0 ? 3 : 1;
        locationVerdict = section >= 0 ? [NSString stringWithFormat:@"第 %ld 组第 %ld 行", (long)section, (long)row] : @"在列表中，行号未知";
        locationDetail = [NSString stringWithFormat:@"%@ 里的 %@（本组共 %@ 行，全表 %@ 行），宿主页面 %@。",
                          context[@"listClass"], cellClass.length > 0 ? cellClass : @"（列表本身）",
                          context[@"rowsInSection"], context[@"totalRows"],
                          [context[@"hostViewController"] length] > 0 ? context[@"hostViewController"] : @"未知"];
    }
    [verdicts addObject:@{@"id": @"isDisplayLocation", @"question": @"它显示在哪里？",
                          @"verdict": locationVerdict, @"level": @(locationLevel), @"detail": locationDetail}];

    // ── 动作风险 ──
    NSMutableArray<NSString *> *riskNotes = [NSMutableArray array];
    NSInteger riskLevel = 0;
    if (cellView) {
        riskLevel = MAX(riskLevel, 2);
        [riskNotes addObject:[NSString stringWithFormat:
            @"%@ 是列表 Cell：隐藏 Cell 不会删除对应 Row，复用 / 刷新时相邻 Cell 可能错位或被一起隐藏。"
            @"不要用 Hidden / PersistentHidden；优先在数据出口用 FilterAdItems(13)，其次在插入点用 SkipAdInsertion(17)。", cellClass]];
    }
    if (normalNeighbors > 0) {
        riskLevel = 3;
        [riskNotes addObject:[NSString stringWithFormat:@"相邻有 %lu 个正常内容行，屏蔽后必须确认它们仍在且位置正确。", (unsigned long)normalNeighbors]];
    }
    for (NSDictionary *neighbor in neighbors) {
        if ([neighbor[@"sameCellClass"] boolValue] && ![neighbor[@"looksLikeAd"] boolValue]) {
            riskLevel = 3;
            [riskNotes addObject:@"相邻正常行和它是同一个 Cell 类：按类名隐藏会误伤正常内容，只能靠数据字段区分。"];
            break;
        }
    }
    if (report.selfScore.isProtected) {
        riskLevel = 3;
        [riskNotes addObject:@"该元素命中系统保护（导航 / 输入 / 播放器等），不建议任何视图层屏蔽。"];
    }
    if (report.siblingRelation.sameClassHideAffectsSiblings) {
        riskLevel = MAX(riskLevel, 2);
        [riskNotes addObject:@"父级内有同类兄弟：按类隐藏会同时作用于兄弟元素。"];
    }
    NSArray<FLEXingRule *> *rules = [[FLEXingRuleStore sharedStore] localRulesForBundle:report.bundleID] ?: @[];
    NSString *viewClass = NSStringFromClass(view.class) ?: @"";
    for (FLEXingRule *rule in rules) {
        if (!FLEXingSmartRuleHidesView(rule)) continue;
        BOOL onCell = cellClass.length > 0 && [rule.className isEqualToString:cellClass];
        BOOL onView = [rule.className isEqualToString:viewClass];
        if (!onCell && !(onView && cellView)) continue;
        riskLevel = 3;
        [riskNotes addObject:[NSString stringWithFormat:@"已有规则「%@」（%@，%@）在列表 Cell 上做视图层隐藏，建议停用并改为数据层规则。",
                              rule.name ?: rule.className ?: @"", FLEXingRuleActionDisplayName(rule.action) ?: @"",
                              rule.enabled ? @"启用中" : @"已停用"]];
        if (riskNotes.count >= 8) break;
    }
    if (riskNotes.count == 0) [riskNotes addObject:@"未发现明显误伤风险；仍建议先停用状态试装，确认效果后再启用。"];
    report.actionRiskNotes = riskNotes;
    NSArray *riskWords = @[@"低", @"偏低", @"中", @"高"];
    [verdicts addObject:@{@"id": @"actionRisk", @"question": @"屏蔽它会影响正常内容吗？",
                          @"verdict": [NSString stringWithFormat:@"风险%@", riskWords[(NSUInteger)riskLevel]],
                          @"level": @(riskLevel), @"detail": [riskNotes componentsJoinedByString:@"\n"]}];
    report.evidenceVerdicts = verdicts;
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
    node.multiDimensionScores = score.multiDimensionScores;
    node.multiDimensionReasons = score.multiDimensionReasons;
    node.interactionSummary = score.interactionSummary;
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

    // 总分改用 14 维组权重后，关键点门槛由旧的 60 对齐到 §4.2
    // 「60~79 较高概率」起点（数值不变，语义改为显式分档常量）。
    // 【优化点】保护对象不等于广告关键点；保留“已有规则/SDK/高分候选”分类。
    node.isKeyPoint = (score.totalScore >= FLEXingAdScoreThresholdKeyPoint ||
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
    if (rule && ![[FLEXingViewEngine sharedEngine] rule:rule matchesView:view]) rule = nil;
    if (!rule) {
        NSString *classKey = [NSString stringWithFormat:@"%@|L2:%@", bundleID ?: @"", NSStringFromClass(view.class) ?: @""];
        rule = rulesByKey[classKey];
    }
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

// ─── 信息流根治：环境关键类探测 ─────────────────────────────────────────────
// 信息流广告的“根”通常不是选中视图本身，而是：
//   · 宿主 cell（可能同名复用）
//   · 列表的 dataSource / delegate（决定行数与数据）
//   · cell 的 model / viewModel（isAd 字段在这里）
//   · 页面 VC 及其 ivar 里的 adManager / request
// 这里沿 KVC 字段、对象型 ivar、响应链和列表数据源做有限深度的旁路扫描。

static NSString *FLEXingEnvironmentReturnTypeName(NSString *encoding) {
    if (encoding.length == 0) return @"";
    switch ([encoding characterAtIndex:0]) {
        case 'v': return @"void";
        case '@': return @"id";
        case 'B': case 'c': return @"BOOL";
        case 'q': case 'i': case 'I': case 'Q':
        case 'l': case 'L': case 's': case 'S': return @"NSInteger";
        case 'f': case 'd': return @"CGFloat";
        default: return @"";
    }
}

+ (BOOL)_isUsableEnvironmentClass:(NSString *)className {
    if (className.length == 0 || [className isEqualToString:@"NSObject"]) return NO;

    NSArray<NSString *> *badPrefixes = @[
        @"UI", @"_UI", @"NS", @"CA", @"CF", @"OS_", @"__",
        @"FLEX", @"FHS", @"FlexPatch"
    ];
    for (NSString *prefix in badPrefixes) {
        if ([className hasPrefix:prefix]) return NO;
    }

    Class cls = NSClassFromString(className);
    if (!cls) return NO;
    const char *image = class_getImageName(cls);
    if (!image) return NO;
    NSString *imagePath = @(image);
    if ([imagePath hasPrefix:@"/System/Library/"] ||
        [imagePath hasPrefix:@"/usr/lib/"]) {
        return NO;
    }
    return YES;
}

/// 记录「这个类是从哪来的」：只保留更近的一次绑定，避免同一类被更远的来源覆盖。
+ (void)_recordEnvironmentBinding:(NSMutableDictionary<NSString *, NSDictionary *> *)map
                        className:(NSString *)className
                             text:(NSString *)text
                         distance:(NSInteger)distance {
    if (!map || className.length == 0) return;
    NSDictionary *existing = map[className];
    if (existing && [existing[@"distance"] integerValue] <= distance) return;
    map[className] = @{@"text": text ?: @"", @"distance": @(distance)};
}

+ (void)_collectEnvironmentClasses:(NSMutableOrderedSet<NSString *> *)out
                        fromObject:(id)object
                          maxDepth:(NSInteger)maxDepth
                              seen:(NSMutableSet<NSValue *> *)seen
                            budget:(NSInteger *)budget
                           binding:(NSString *)binding
                          distance:(NSInteger)distance
                    bindingByClass:(NSMutableDictionary<NSString *, NSDictionary *> *)bindingByClass {
    if (!object || maxDepth < 0 || *budget <= 0 || out.count >= 48) return;
    if ([object isKindOfClass:NSNumber.class] || [object isKindOfClass:NSString.class] ||
        [object isKindOfClass:NSNull.class]) {
        return;
    }

    NSValue *objectKey = [NSValue valueWithNonretainedObject:object];
    if ([seen containsObject:objectKey]) return;
    [seen addObject:objectKey];
    (*budget)--;

    // 数组只看前几项，避免遍历大列表。
    if ([object isKindOfClass:NSArray.class]) {
        NSArray *array = (NSArray *)object;
        NSInteger inspected = 0;
        for (id item in array) {
            if (inspected++ >= 3) break;
            [self _collectEnvironmentClasses:out fromObject:item
                                    maxDepth:maxDepth - 1 seen:seen budget:budget
                                     binding:binding distance:distance bindingByClass:bindingByClass];
        }
        return;
    }
    if ([object isKindOfClass:NSDictionary.class]) return;

    NSString *className = NSStringFromClass([object class]);
    if ([self _isUsableEnvironmentClass:className]) {
        [out addObject:className];
        [self _recordEnvironmentBinding:bindingByClass className:className text:binding distance:distance];
    }

    // 列表 / 表格的 dataSource、delegate 往往才是数据层根节点。
    if ([object isKindOfClass:UITableView.class]) {
        UITableView *tableView = (UITableView *)object;
        NSString *listName = className ?: @"UITableView";
        [self _collectEnvironmentClasses:out fromObject:tableView.dataSource
                                maxDepth:maxDepth - 1 seen:seen budget:budget
                                 binding:[NSString stringWithFormat:@"列表的 dataSource（%@）", listName]
                                distance:distance + 1 bindingByClass:bindingByClass];
        [self _collectEnvironmentClasses:out fromObject:tableView.delegate
                                maxDepth:maxDepth - 1 seen:seen budget:budget
                                 binding:[NSString stringWithFormat:@"列表的 delegate（%@）", listName]
                                distance:distance + 1 bindingByClass:bindingByClass];
    } else if ([object isKindOfClass:UICollectionView.class]) {
        UICollectionView *collectionView = (UICollectionView *)object;
        NSString *listName = className ?: @"UICollectionView";
        [self _collectEnvironmentClasses:out fromObject:collectionView.dataSource
                                maxDepth:maxDepth - 1 seen:seen budget:budget
                                 binding:[NSString stringWithFormat:@"列表的 dataSource（%@）", listName]
                                distance:distance + 1 bindingByClass:bindingByClass];
        [self _collectEnvironmentClasses:out fromObject:collectionView.delegate
                                maxDepth:maxDepth - 1 seen:seen budget:budget
                                 binding:[NSString stringWithFormat:@"列表的 delegate（%@）", listName]
                                distance:distance + 1 bindingByClass:bindingByClass];
    }

    // 响应链上的页面控制器。
    if ([object isKindOfClass:UIResponder.class]) {
        UIResponder *responder = (UIResponder *)object;
        NSInteger hops = 0;
        while (responder && hops++ < 10) {
            if ([responder isKindOfClass:UIViewController.class]) {
                NSString *vcName = NSStringFromClass([responder class]);
                if ([self _isUsableEnvironmentClass:vcName]) {
                    [out addObject:vcName];
                    [self _recordEnvironmentBinding:bindingByClass className:vcName
                                               text:@"页面控制器（响应链）" distance:distance + 1];
                }
            }
            responder = responder.nextResponder;
        }
    }

    if (maxDepth <= 0) return;

    // 常见模型 / 数据源字段。
    NSString *derivedBinding = [NSString stringWithFormat:@"%@ · 关联对象", binding ?: @"环境对象"];
    NSArray<NSString *> *keys = @[
        @"data", @"model", @"viewModel", @"item", @"entity", @"dataModel",
        @"adModel", @"adInfo", @"adData", @"currentModel", @"cellModel",
        @"dataSource", @"delegate"
    ];
    for (NSString *key in keys) {
        if (*budget <= 0) break;
        id value = nil;
        @try {
            value = [object valueForKey:key];
        } @catch (NSException *exception) {
            value = nil;
        }
        if (!value || value == object) continue;
        [self _collectEnvironmentClasses:out fromObject:value
                                maxDepth:maxDepth - 1 seen:seen budget:budget
                                 binding:derivedBinding distance:distance + 1
                          bindingByClass:bindingByClass];
    }

    // 对象型 ivar：找出没有通过 KVC 暴露的 adManager / request / model。
    Class cursor = [object class];
    for (NSInteger depth = 0; cursor && depth < 3 && *budget > 0; depth++) {
        if (cursor == [NSObject class]) break;
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cursor, &count);
        if (!ivars) {
            cursor = class_getSuperclass(cursor);
            continue;
        }
        for (unsigned int i = 0; i < count && *budget > 0; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            if (type[1] == '?') continue; // block 不展开
            // 1.7.31（审查 F2-9）：不再 object_getIvar 解引用（weak / 未初始化 ivar 直接
            // SIGSEGV，@try 拦不住）。改走 KVC，按 ivar 名取值；与上面 KVC 段偶有重复，
            // 代价只是一次取值，结果由 seen 去重。
            const char *ivarName = ivar_getName(ivars[i]);
            if (!ivarName) continue;
            id value = nil;
            @try {
                value = [object valueForKey:[NSString stringWithUTF8String:ivarName]];
            } @catch (NSException *exception) {
                value = nil;
            }
            if (!value || value == object) continue;
            [self _collectEnvironmentClasses:out fromObject:value
                                    maxDepth:maxDepth - 1 seen:seen budget:budget
                                     binding:derivedBinding distance:distance + 1
                              bindingByClass:bindingByClass];
        }
        free(ivars);
        cursor = class_getSuperclass(cursor);
    }
}

+ (NSArray<FLEXingMethodCandidate *> *)_environmentCandidatesForView:(UIView *)view
                                                           bundleID:(NSString *)bundleID {
    (void)bundleID;
    if (!view) return @[];

    NSMutableOrderedSet<NSString *> *classNames = [NSMutableOrderedSet orderedSet];
    NSMutableSet<NSValue *> *seenObjects = [NSMutableSet set];
    NSInteger budget = 80;

    NSMutableDictionary<NSString *, NSDictionary *> *bindingByClass = [NSMutableDictionary dictionary];

    // 先沿父链收集宿主 cell / 列表，并把列表的 dataSource、delegate 拉进来。
    // 信息流的根几乎都在这一层，而不是选中的广告视图本身。
    UIView *cursor = view;
    NSInteger hops = 0;
    while (cursor && hops < 15) {
        NSString *name = NSStringFromClass([cursor class]);
        if ([self _isUsableEnvironmentClass:name]) {
            [classNames addObject:name];
            NSString *text;
            if (hops == 0) {
                text = @"选中元素自身";
            } else if ([cursor isKindOfClass:UITableView.class] ||
                       [cursor isKindOfClass:UICollectionView.class]) {
                text = [NSString stringWithFormat:@"宿主列表（%@）", name];
            } else {
                text = [NSString stringWithFormat:@"祖先容器（%ld 层）", (long)hops];
            }
            [self _recordEnvironmentBinding:bindingByClass className:name text:text distance:hops];
        }

        if ([cursor isKindOfClass:UITableView.class]) {
            UITableView *tableView = (UITableView *)cursor;
            [self _collectEnvironmentClasses:classNames fromObject:tableView.dataSource
                                    maxDepth:1 seen:seenObjects budget:&budget
                                     binding:[NSString stringWithFormat:@"宿主列表的 dataSource（%@）", name]
                                    distance:hops + 1 bindingByClass:bindingByClass];
            [self _collectEnvironmentClasses:classNames fromObject:tableView.delegate
                                    maxDepth:1 seen:seenObjects budget:&budget
                                     binding:[NSString stringWithFormat:@"宿主列表的 delegate（%@）", name]
                                    distance:hops + 1 bindingByClass:bindingByClass];
        } else if ([cursor isKindOfClass:UICollectionView.class]) {
            UICollectionView *collectionView = (UICollectionView *)cursor;
            [self _collectEnvironmentClasses:classNames fromObject:collectionView.dataSource
                                    maxDepth:1 seen:seenObjects budget:&budget
                                     binding:[NSString stringWithFormat:@"宿主列表的 dataSource（%@）", name]
                                    distance:hops + 1 bindingByClass:bindingByClass];
            [self _collectEnvironmentClasses:classNames fromObject:collectionView.delegate
                                    maxDepth:1 seen:seenObjects budget:&budget
                                     binding:[NSString stringWithFormat:@"宿主列表的 delegate（%@）", name]
                                    distance:hops + 1 bindingByClass:bindingByClass];
        }
        cursor = cursor.superview;
        hops++;
    }

    // 最近的复用 cell：它的 model / viewModel 通常带 isAd 字段。
    UIView *cell = view;
    while (cell &&
           ![cell isKindOfClass:UITableViewCell.class] &&
           ![cell isKindOfClass:UICollectionViewCell.class] &&
           ![cell isKindOfClass:UICollectionReusableView.class]) {
        cell = cell.superview;
    }
    if (cell) {
        NSString *cellName = NSStringFromClass([cell class]);
        [self _collectEnvironmentClasses:classNames fromObject:cell
                                maxDepth:1 seen:seenObjects budget:&budget
                                 binding:[NSString stringWithFormat:@"宿主 Cell（%@）", cellName]
                                distance:MAX(1, hops) bindingByClass:bindingByClass];
    }

    [self _collectEnvironmentClasses:classNames fromObject:view
                            maxDepth:2 seen:seenObjects budget:&budget
                             binding:@"选中元素的属性 / ivar" distance:1
                      bindingByClass:bindingByClass];

    NSMutableArray<FLEXingMethodCandidate *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seenMethods = [NSMutableSet set];

    for (NSString *className in classNames) {
        if (result.count >= 80) break;
        Class cls = NSClassFromString(className);
        if (!cls) continue;

        NSMutableArray<FLEXingAdControlSuggestion *> *suggestions = [NSMutableArray array];
        // 数据层过滤优先：同类同 selector 只能保留一条规则，FilterAdItems 比“返回 nil”更安全。
        [suggestions addObjectsFromArray:
            [FLEXingAdControlHeuristics dataFilterSuggestionsForClass:cls maxCount:3]];
        [suggestions addObjectsFromArray:
            [FLEXingAdControlHeuristics suggestionsForClass:cls maxCount:3]];

        for (FLEXingAdControlSuggestion *suggestion in suggestions) {
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                             suggestion.isClassMethod ? 1 : 0,
                             suggestion.className ?: @"",
                             suggestion.selector ?: @""];
            if ([seenMethods containsObject:key]) continue;
            [seenMethods addObject:key];

            NSDictionary *binding = bindingByClass[className];
            FLEXingMethodCandidate *candidate = [FLEXingMethodCandidate new];
            candidate.className = suggestion.className;
            candidate.ownerClassName = suggestion.className;
            candidate.selector = suggestion.selector;
            candidate.typeEncoding = suggestion.typeEncoding;
            candidate.isClassMethod = suggestion.isClassMethod;
            candidate.superclassDepth = 0;
            candidate.score = suggestion.authority;
            candidate.reasonText = suggestion.explanation;
            candidate.groupTitle = @"信息流关键控制点";
            candidate.suggestedAction = suggestion.action;
            candidate.suggestedValueType = suggestion.valueType;
            candidate.suggestedValue = suggestion.value;
            candidate.suggestedArgumentIndex = suggestion.argumentIndex;
            candidate.returnTypeName =
                FLEXingEnvironmentReturnTypeName(suggestion.typeEncoding);
            candidate.bindingText = binding[@"text"] ?: @"环境对象";
            candidate.bindingDistance = binding ? [binding[@"distance"] integerValue] : 6;
            candidate.effectText =
                [FLEXingAdControlHeuristics effectTextForSelector:candidate.selector
                                                           action:candidate.suggestedAction];
            candidate.controlText =
                [FLEXingAdControlHeuristics controlTextForSelector:candidate.selector
                                                      typeEncoding:candidate.typeEncoding];
            [result addObject:candidate];

            if (result.count >= 80) break;
        }
    }
    return result;
}

@end

// ─── 规则联动查询 ────────────────────────────────────────────────────────────

@implementation FLEXingRuleLookup

+ (NSDictionary<NSString *, FLEXingRule *> *)rulesByDeduplicationKeyForBundle:(NSString *)bundleID {
    // 【优化点】与安装器/评分器统一使用本地的已启用快照。
    NSArray<FLEXingRule *> *rules =
        [[FLEXingRuleStore sharedStore] mergedSnapshotForBundle:bundleID ?: @""].rules;
    NSMutableDictionary<NSString *, FLEXingRule *> *map = [NSMutableDictionary dictionary];
    for (FLEXingRule *rule in rules) {
        NSString *key = [rule deduplicationKey];
        if (key.length == 0) continue;
        map[key] = rule;
        // 【优化点】类级 L2 规则增加类名索引，解决 scorer 生成精准 key 后漏关联类级规则。
        if (rule.layer == FLEXingRuleLayerL2 && !rule.preciseTargeting && rule.className.length > 0) {
            NSString *classKey = [NSString stringWithFormat:@"%@|L2:%@", bundleID ?: @"", rule.className];
            if (!map[classKey]) map[classKey] = rule;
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
    NSDictionary<NSString *, FLEXingRule *> *map = [self rulesByDeduplicationKeyForBundle:bundleID];
    FLEXingRule *exact = key.length > 0 ? map[key] : nil;
    if (exact && [[FLEXingViewEngine sharedEngine] rule:exact matchesView:view]) return exact;
    // 【优化点】当前 View 生成的是精准 key，类级 L2 规则必须通过 class key 回退关联。
    NSString *classKey = [NSString stringWithFormat:@"%@|L2:%@", bundleID ?: @"", NSStringFromClass(view.class) ?: @""];
    return map[classKey];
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
