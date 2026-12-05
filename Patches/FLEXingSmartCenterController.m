//
//  FLEXingSmartCenterController.m
//  FlexPatch — 统一「智能识别中心」
//

#import "FLEXingSmartCenterController.h"
#import "FLEXingSmartReport.h"
#import "FLEXingOcclusionAnalyzer.h"
#import "FLEXingElementScorer.h"
#import "FLEXingAdSDKPresets.h"
#import "FLEXingRuleStore.h"
#import "FLEXingAdCandidate.h"
#import "FLEXingAdClassifier.h"
#import "FLEXingStrategyPlanner.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingViewEngine.h"
#import "FLEXingAdVerification.h"
#import "FLEXingAdCaseStore.h"

typedef NS_ENUM(NSInteger, FLEXingSmartCenterSection) {
    FLEXingSmartCenterSectionOverview = 0,
    FLEXingSmartCenterSectionStrategy,   // 骨架新增：处置优先级（仅展示，不自动执行）
    FLEXingSmartCenterSectionMap,
    FLEXingSmartCenterSectionMethods,
    FLEXingSmartCenterSectionGlobalClasses,
    FLEXingSmartCenterSectionSDK,
    FLEXingSmartCenterSectionCount,
};

@interface FLEXingSmartCenterController ()

@property (nonatomic, strong) UIView *targetView;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, strong, nullable) FLEXingSmartReport *report;
@property (nonatomic) BOOL loading;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *mapRows;
@property (nonatomic, strong) NSMutableSet<NSValue *> *expandedViews;
// 骨架新增：处置优先级分区的数据源与分类结果缓存。
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *strategyRows;
@property (nonatomic, strong, nullable) FLEXingAdCandidate *strategyCandidate;
/// 当前 bundle / 版本 / 目标视图命中的「已验证通过」历史案例，用于复用提示。
@property (nonatomic, strong, nullable) FLEXingAdCase *reusableCase;
- (void)_reloadReusableCase;
- (nullable FLEXingAdCase *)_recordCaseForRule:(FLEXingRule *)rule
                                          view:(UIView *)view
                                  verification:(FLEXingAdVerificationReport *)report;

@end

@implementation FLEXingSmartCenterController

- (instancetype)initWithView:(UIView *)view bundleID:(NSString *)bundleID {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _targetView = view;
        _bundleID = [bundleID copy] ?: @"";
        _loading = YES;
        _mapRows = @[];
        _strategyRows = @[];
        _expandedViews = [NSMutableSet set];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"智能识别中心";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 62.0;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_rulesDidChange)
                                                 name:FLEXingRuleStoreDidReloadNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_rulesDidChange)
                                                 name:FLEXingRulesChangedNotification
                                               object:nil];

    [self _startBuild];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

// ─── 构建 / 刷新 ─────────────────────────────────────────────────────────────

- (void)_startBuild {
    self.loading = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        FLEXingSmartReport *report =
            [FLEXingSmartReportBuilder buildReportForView:strongSelf.targetView
                                                 bundleID:strongSelf.bundleID];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) innerSelf = weakSelf;
            if (!innerSelf) return;
            innerSelf.report = report;
            innerSelf.loading = NO;
            [innerSelf _rebuildMapRows];
            [innerSelf _rebuildStrategyRows];
            [innerSelf.tableView reloadData];
        });
    });
}

- (void)_rulesDidChange {
    // 规则热重载后只刷新联动标识与 SDK pending，不重建整棵地图。
    NSString *bundleID = self.bundleID;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary<NSString *, FLEXingRule *> *rulesByKey =
            [FLEXingRuleLookup rulesByDeduplicationKeyForBundle:bundleID];
        NSArray<FLEXingSDKPresence *> *presences =
            [FLEXingAdSDKPresets detectPresencesForBundle:bundleID];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.report) return;
            strongSelf.report.rulesByKey = rulesByKey;
            strongSelf.report.sdkPresences = presences;
            [strongSelf _refreshLinkageWithRules:rulesByKey];
            [strongSelf _rebuildMapRows];
            [strongSelf.tableView reloadData];
        });
    });
}

- (void)_refreshLinkageWithRules:(NSDictionary<NSString *, FLEXingRule *> *)rulesByKey {
    FLEXingElementScorer *scorer = [FLEXingElementScorer sharedScorer];

    NSMutableArray<FLEXingElementMapNode *> *nodes = [NSMutableArray array];
    [nodes addObjectsFromArray:self.report.ancestorNodes];
    [self _collectNodes:self.report.descendantRoots into:nodes];

    for (FLEXingElementMapNode *node in nodes) {
        UIView *view = node.view;
        if (!view) continue;
        NSString *key = [scorer deduplicationKeyForView:view bundleID:self.bundleID];
        FLEXingRule *rule = key.length > 0 ? rulesByKey[key] : nil;
        if (!rule) {
            NSString *l3Key = [NSString stringWithFormat:@"%@|L3:%@",
                               self.bundleID, NSStringFromClass(view.class)];
            rule = rulesByKey[l3Key];
        }
        node.hasRule = (rule != nil);
        node.ruleUUID = rule.ruleUUID;
        node.ruleEnabled = rule.enabled;
        node.ruleActionText = rule ? [self _actionTextForRule:rule] : nil;
    }

    for (FLEXingMethodCandidate *candidate in self.report.methodCandidates) {
        FLEXingRule *probe = [FLEXingRule newLocalRuleForBundle:self.bundleID];
        probe.layer = FLEXingRuleLayerL1;
        probe.className = candidate.className;
        probe.selector = candidate.selector;
        probe.isClassMethod = candidate.isClassMethod;
        FLEXingRule *rule = probe.deduplicationKey.length > 0
            ? rulesByKey[probe.deduplicationKey] : nil;
        candidate.hasRule = (rule != nil);
        candidate.ruleEnabled = rule.enabled;
        candidate.ruleUUID = rule.ruleUUID;
    }
}

- (void)_collectNodes:(NSArray<FLEXingElementMapNode *> *)nodes
                 into:(NSMutableArray<FLEXingElementMapNode *> *)result {
    for (FLEXingElementMapNode *node in nodes) {
        [result addObject:node];
        [self _collectNodes:node.children into:result];
    }
}

- (NSString *)_actionTextForRule:(FLEXingRule *)rule {
    switch (rule.action) {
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

// ─── 地图行 ──────────────────────────────────────────────────────────────────

- (void)_rebuildMapRows {
    NSMutableArray<NSDictionary<NSString *, id> *> *rows = [NSMutableArray array];
    FLEXingSmartReport *report = self.report;
    if (!report) {
        self.mapRows = rows;
        return;
    }

    NSArray<FLEXingElementMapNode *> *ancestors = report.ancestorNodes;
    for (NSUInteger i = 0; i < ancestors.count; i++) {
        [rows addObject:@{@"node": ancestors[i], @"indent": @(i)}];
    }
    if (ancestors.count == 0 && report.targetNode) {
        [rows addObject:@{@"node": report.targetNode, @"indent": @(0)}];
    }

    NSInteger childIndent = MAX(1, (NSInteger)ancestors.count);
    [self _appendNodes:report.descendantRoots indent:childIndent rows:rows];

    if (rows.count > 150) {
        NSArray *prefix = [rows subarrayWithRange:NSMakeRange(0, 150)];
        NSMutableArray *trimmed = [prefix mutableCopy];
        [trimmed addObject:@{@"capped": @YES}];
        self.mapRows = trimmed;
        return;
    }
    self.mapRows = rows;
}

- (void)_appendNodes:(NSArray<FLEXingElementMapNode *> *)nodes
              indent:(NSInteger)indent
                rows:(NSMutableArray<NSDictionary<NSString *, id> *> *)rows {
    if (rows.count > 150) return;
    for (FLEXingElementMapNode *node in nodes) {
        [rows addObject:@{@"node": node, @"indent": @(indent)}];
        if (node.children.count == 0) continue;
        UIView *view = node.view;
        if (!view) continue;
        NSValue *key = [NSValue valueWithNonretainedObject:view];
        if ([self.expandedViews containsObject:key]) {
            [self _appendNodes:node.children indent:indent + 1 rows:rows];
        }
    }
}

- (BOOL)_isExpandedNode:(FLEXingElementMapNode *)node {
    UIView *view = node.view;
    if (!view) return NO;
    return [self.expandedViews containsObject:[NSValue valueWithNonretainedObject:view]];
}

// ─── 处置优先级（骨架，仅展示）─────────────────────────────────────────
// 批次 0：复用现有识别信号计算一次置信度，并把设计文档 §5.2/§6.3 的两条固定
// 优先级链原样罗列出来供参考；不生成规则、不提交任何动作。场景判定（到底该
// 看启动链还是信息流链）留给批次 1/2 的结构分析器接通后再自动收窄。

- (void)_rebuildStrategyRows {
    FLEXingSmartReport *report = self.report;
    NSMutableArray<NSDictionary<NSString *, id> *> *rows = [NSMutableArray array];
    if (!report) {
        self.strategyRows = rows;
        self.strategyCandidate = nil;
        return;
    }

    FLEXingAdCandidate *candidate = [FLEXingAdClassifier candidateFromView:report.targetView
                                                                    bundleID:self.bundleID
                                                                   selfScore:report.selfScore
                                                                sdkPresences:report.sdkPresences];
    self.strategyCandidate = candidate;
    [self _reloadReusableCase];
    [rows addObject:@{@"kind": @"summary"}];

    // 案例库复用提示（§7.4）：同 bundle / 场景 / 版本且验证通过的案例。
    if (self.reusableCase) {
        [rows addObject:@{@"kind": @"reusableCase", @"case": self.reusableCase}];
    }

    // 批次 1：信息流列表架构判定 + 插入点候选（§6.1 / §6.3 F0），纯展示。
    [rows addObject:@{@"kind": @"feedStructure"}];

    // 批次 2：启动广告控制对象 + 结束/跳过 selector 候选（§5.1 L-R2/L-R3），纯展示。
    [rows addObject:@{@"kind": @"launchLifecycle"}];

    for (FLEXingAdStrategyPlan *plan in [FLEXingStrategyPlanner launchStrategyChain]) {
        [rows addObject:@{@"kind": @"plan", @"chain": @"launch", @"plan": plan}];
    }
    for (FLEXingAdStrategyPlan *plan in [FLEXingStrategyPlanner feedStrategyChain]) {
        [rows addObject:@{@"kind": @"plan", @"chain": @"feed", @"plan": plan}];
    }
    self.strategyRows = rows;
}

// ─── 案例库（§7.4）：验证后落盘 + 同版本复用 ──────────────────────────────

- (NSString *)_currentAppVersion {
    NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
    return version.length > 0 ? version : @"";
}

- (NSString *)_currentIOSVersion {
    return UIDevice.currentDevice.systemVersion ?: @"";
}

/// 从策略等级 / 动作推断广告场景；推不出来就返回 None，由调用方决定是否放弃复用。
- (FLEXingAdType)_adTypeForRank:(FLEXingAdStrategyRank)rank
                         action:(FLEXingRuleAction)action {
    switch (rank) {
        case FLEXingAdStrategyRankS0:
        case FLEXingAdStrategyRankS1:
        case FLEXingAdStrategyRankS2:
        case FLEXingAdStrategyRankS3:
        case FLEXingAdStrategyRankS4:
            return FLEXingAdTypeLaunch;
        case FLEXingAdStrategyRankF0:
        case FLEXingAdStrategyRankF1:
        case FLEXingAdStrategyRankF2:
        case FLEXingAdStrategyRankF3:
        case FLEXingAdStrategyRankF4:
        case FLEXingAdStrategyRankF5:
        case FLEXingAdStrategyRankF6:
            return FLEXingAdTypeFeed;
        default:
            break;
    }
    if (action == FLEXingRuleActionInvokeAdFinish) return FLEXingAdTypeLaunch;
    if (action == FLEXingRuleActionSkipAdInsertion ||
        action == FLEXingRuleActionCollapseAdCell) return FLEXingAdTypeFeed;
    return FLEXingAdTypeNone;
}

/// 报告级场景推断：只认明确识别出的启动控制对象 / 信息流容器，不猜测。
- (FLEXingAdType)_reportAdType {
    if (self.report.launchControlObjectClassName.length > 0) return FLEXingAdTypeLaunch;
    NSString *container = self.report.containerTypeText;
    if (container.length > 0 && ![container isEqualToString:@"未识别"]) return FLEXingAdTypeFeed;
    return FLEXingAdTypeNone;
}

/// 按 §7.4 查同 bundle + 同场景 + 同版本 + 验证通过的案例。
- (void)_reloadReusableCase {
    self.reusableCase = nil;
    if (!self.report || self.bundleID.length == 0) return;

    FLEXingAdType adType = [self _reportAdType];
    if (adType == FLEXingAdTypeNone) return;

    NSString *appVersion = [self _currentAppVersion];
    NSString *iosVersion = [self _currentIOSVersion];
    NSMutableArray<NSString *> *anchors = [NSMutableArray array];

    // 规则可能挂在选中视图本身，也可能挂在某个父容器/控制对象上；逐个作为
    // modelClassName 锚点查询，任一命中即复用（版本等其余维度仍严格匹配）。
    UIView *view = self.report.targetView;
    NSInteger depth = 0;
    while (view && depth < 8) {
        NSString *name = NSStringFromClass(view.class);
        if (name.length > 0 && ![anchors containsObject:name]) [anchors addObject:name];
        view = view.superview;
        depth++;
    }
    if (self.report.launchControlObjectClassName.length > 0) {
        [anchors addObject:self.report.launchControlObjectClassName];
    }

    FLEXingAdCaseStore *store = [FLEXingAdCaseStore sharedStore];
    for (NSString *anchor in anchors) {
        FLEXingAdCase *adCase = [store reusableCaseForBundle:self.bundleID
                                                      adType:adType
                                              modelClassName:anchor
                                                  appVersion:appVersion
                                                  iosVersion:iosVersion];
        if (adCase) {
            self.reusableCase = adCase;
            return;
        }
    }
}

- (nullable NSString *)_sdkKeyForRule:(FLEXingRule *)rule view:(UIView *)view {
    NSString *className = rule.className ?: (view ? NSStringFromClass(view.class) : nil);
    if (className.length == 0) return nil;
    for (FLEXingSDKPresence *presence in self.report.sdkPresences) {
        if (!presence.isIntegrated) continue;
        if ([presence.matchedClasses containsObject:className]) return presence.sdkKey;
    }
    return nil;
}

/// 验证结束后写入 / 更新案例。写入案例库不会发规则变更通知，也不影响验证结论。
- (nullable FLEXingAdCase *)_recordCaseForRule:(FLEXingRule *)rule
                                          view:(UIView *)view
                                  verification:(FLEXingAdVerificationReport *)report {
    if (!rule || !report) return nil;

    FLEXingAdCaseStore *store = [FLEXingAdCaseStore sharedStore];
    FLEXingAdCase *adCase = nil;
    for (FLEXingAdCase *existing in [store allCases]) {
        if (rule.ruleUUID.length > 0 &&
            [existing.strategyRuleUUID isEqualToString:rule.ruleUUID]) {
            adCase = existing;
            break;
        }
    }
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (!adCase) {
        adCase = [FLEXingAdCase newCaseForBundle:self.bundleID];
        adCase.createdAt = now;
    }

    adCase.strategyRuleUUID = rule.ruleUUID;
    adCase.appVersion = [self _currentAppVersion];
    adCase.iosVersion = [self _currentIOSVersion];
    adCase.sdkKey = [self _sdkKeyForRule:rule view:view];
    adCase.adType = [self _adTypeForRank:rule.strategyRank action:rule.action];
    if (adCase.adType == FLEXingAdTypeNone) adCase.adType = [self _reportAdType];
    adCase.viewClassName = view ? NSStringFromClass(view.class) : nil;
    adCase.modelClassName = rule.className ?: adCase.viewClassName;
    adCase.adMarkerKeys = rule.adFilterKeys;
    adCase.insertionSelector = rule.action == FLEXingRuleActionSkipAdInsertion
        ? rule.selector : nil;
    adCase.strategyRank = rule.strategyRank;
    adCase.strategyAction = rule.action;
    adCase.strategySelector = rule.selector;
    adCase.detectionConfidence = rule.detectionConfidence;
    adCase.executionSafety = rule.executionSafety;
    adCase.verificationResult = report.overallResult;
    adCase.lastVerifiedAt = now;

    if (report.overallResult == FLEXingAdVerificationResultFail ||
        report.overallResult == FLEXingAdVerificationResultCrashed) {
        NSMutableArray<NSString *> *failures = [NSMutableArray array];
        for (FLEXingAdVerificationItem *item in report.items) {
            if (item.result == FLEXingAdVerificationResultFail ||
                item.result == FLEXingAdVerificationResultCrashed) {
                [failures addObject:[NSString stringWithFormat:@"%@：%@",
                                     item.title, item.detailText ?: @""]];
            }
        }
        adCase.failureReason = failures.count > 0
            ? [failures componentsJoinedByString:@"；"] : @"验证未通过";
    } else {
        adCase.failureReason = nil;
    }

    NSError *error = nil;
    if (![store saveCase:adCase error:&error]) {
        NSLog(@"[FlexPatch] 案例库写入失败：%@", error.localizedDescription ?: @"未知错误");
        return nil;
    }
    return adCase;
}

/// 案例复用只针对视图层动作：它们只依赖类名，不需要重新推导 typeEncoding/参数。
- (BOOL)_canDraftFromReusableCase:(FLEXingAdCase *)adCase {
    if (adCase.viewClassName.length == 0 && adCase.modelClassName.length == 0) return NO;
    switch (adCase.strategyAction) {
        case FLEXingRuleActionHidden:
        case FLEXingRuleActionAlphaZero:
        case FLEXingRuleActionDisableInteraction:
        case FLEXingRuleActionRemoveFromSuperview:
        case FLEXingRuleActionPersistentHidden:
        case FLEXingRuleActionCollapseAdCell:
            return YES;
        default:
            return NO;
    }
}

- (void)_presentReusableCase:(FLEXingAdCase *)adCase {
    if (!adCase) return;

    NSString *details = [NSString stringWithFormat:
        @"场景：%@ · 策略：%@\n动作：%@\n置信度：%ld / 100\nApp %@ · iOS %@\n最近验证：%@",
        FLEXingAdTypeDisplayName(adCase.adType),
        FLEXingAdStrategyRankShortName(adCase.strategyRank),
        FLEXingRuleActionDisplayName(adCase.strategyAction),
        (long)adCase.detectionConfidence,
        adCase.appVersion.length > 0 ? adCase.appVersion : @"未知",
        adCase.iosVersion.length > 0 ? adCase.iosVersion : @"未知",
        FLEXingAdVerificationResultDisplayName(adCase.verificationResult)];

    if (![self _canDraftFromReusableCase:adCase]) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"历史案例（已验证通过）"
                             message:[details stringByAppendingString:
                                 @"\n\n该动作属于方法层，复用前需要在「方法候选」里重新确认签名，"
                                 @"因此这里只展示、不自动生成草稿。"]
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                   style:UIAlertActionStyleCancel
                                                 handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"复用历史案例？"
                         message:[details stringByAppendingString:
                             @"\n\n将按此案例生成一条「禁用」状态的类级规则草稿，"
                             @"可能作用于同类元素；请核对后再到规则列表手动启用。"]
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"生成草稿" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf _saveDraftFromReusableCase:adCase];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)_saveDraftFromReusableCase:(FLEXingAdCase *)adCase {
    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:self.bundleID];
    rule.layer = FLEXingRuleLayerL2;
    rule.action = adCase.strategyAction;
    rule.className = adCase.modelClassName.length > 0
        ? adCase.modelClassName : adCase.viewClassName;
    rule.selector = adCase.strategySelector;
    if (rule.action == FLEXingRuleActionPersistentHidden && rule.selector.length == 0) {
        rule.selector = @"layoutSubviews";
    }
    rule.strategyRank = adCase.strategyRank;
    rule.adType = adCase.adType;
    rule.detectionConfidence = adCase.detectionConfidence;
    rule.executionSafety = adCase.executionSafety == FLEXingAdExecutionSafetyBlocked
        ? FLEXingAdExecutionSafetyConditional : adCase.executionSafety;
    rule.verificationResult = adCase.verificationResult;
    rule.caseID = adCase.caseID;
    rule.recoverable = YES;
    rule.enabled = NO;
    rule.name = [NSString stringWithFormat:@"复用案例 %@ · %@",
                 FLEXingAdStrategyRankShortName(adCase.strategyRank),
                 FLEXingRuleActionDisplayName(adCase.strategyAction)];

    NSString *message = nil;
    NSString *validation = [rule validationError];
    if (validation.length > 0) {
        message = [NSString stringWithFormat:@"案例无法生成规则：%@", validation];
    } else {
        NSError *error = nil;
        BOOL ok = [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&error];
        message = ok
            ? @"已生成「禁用」状态的规则草稿；请到规则列表核对后手动启用。"
            : [NSString stringWithFormat:@"保存失败：%@", error.localizedDescription ?: @"未知错误"];
    }

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"案例复用"
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                               style:UIAlertActionStyleCancel
                                             handler:nil]];
    // 来自上一个 alert 的动作回调，等其完全收起再弹结果。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self presentViewController:alert animated:YES completion:nil];
    });
}

// ─── 表格数据源 ─────────────────────────────────────────────────────────

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return FLEXingSmartCenterSectionCount;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case FLEXingSmartCenterSectionOverview: return @"概览";
        case FLEXingSmartCenterSectionStrategy: return @"处置优先级（骨架·仅供参考）";
        case FLEXingSmartCenterSectionMap:      return @"元素地图（父链 → 当前 → 子树）";
        case FLEXingSmartCenterSectionMethods:  return @"方法候选";
        case FLEXingSmartCenterSectionGlobalClasses: return @"全局类";
        case FLEXingSmartCenterSectionSDK:      return @"广告 SDK";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == FLEXingSmartCenterSectionStrategy && self.report) {
        return @"场景判定尚未接通（批次 1/2），同时列出启动与信息流两条固定链供参考；"
               @"点击任意一条查看完整准入条件 / 预期效果 / 可能遗留 / 降级目标，均不会自动生成规则。";
    }
    if (section == FLEXingSmartCenterSectionMap && self.report) {
        return @"点击行可为该元素添加规则；右侧 ⓘ 展开 / 折叠子节点。";
    }
    if (section == FLEXingSmartCenterSectionMethods && self.report) {
        return @"只展示相关度最高的前 8 条；「查看全部」可打开完整批量选择。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.loading) return section == 0 ? 1 : 0;
    FLEXingSmartReport *report = self.report;
    if (!report) return section == 0 ? 1 : 0;

    switch (section) {
        case FLEXingSmartCenterSectionOverview:
            return 5;
        case FLEXingSmartCenterSectionStrategy:
            return self.strategyRows.count > 0 ? (NSInteger)self.strategyRows.count : 1;
        case FLEXingSmartCenterSectionMap:
            return self.mapRows.count > 0 ? (NSInteger)self.mapRows.count : 1;
        case FLEXingSmartCenterSectionMethods:
            return (NSInteger)MIN((NSUInteger)8, report.methodCandidates.count) + 1;
        case FLEXingSmartCenterSectionGlobalClasses:
            return 1;
        case FLEXingSmartCenterSectionSDK: {
            return (NSInteger)[self _integratedPresences].count + 1;
        }
        default:
            return 0;
    }
}

- (NSArray<FLEXingSDKPresence *> *)_integratedPresences {
    NSMutableArray<FLEXingSDKPresence *> *result = [NSMutableArray array];
    for (FLEXingSDKPresence *presence in self.report.sdkPresences) {
        if (presence.isIntegrated) [result addObject:presence];
    }
    return result;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                   reuseIdentifier:nil];
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.numberOfLines = 3;
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.textLabel.textColor = UIColor.labelColor;

    if (self.loading) {
        cell.textLabel.text = @"正在识别当前元素…";
        cell.detailTextLabel.text = @"构建父链、子树关键点、方法候选与 SDK 集成情况";
        return cell;
    }
    if (!self.report) {
        cell.textLabel.text = @"无法分析当前元素";
        cell.detailTextLabel.text = @"视图可能已释放，请重新选择一个元素";
        return cell;
    }

    switch (indexPath.section) {
        case FLEXingSmartCenterSectionOverview:
            [self _configureOverviewCell:cell row:indexPath.row];
            break;
        case FLEXingSmartCenterSectionStrategy:
            [self _configureStrategyCell:cell row:indexPath.row];
            break;
        case FLEXingSmartCenterSectionMap:
            [self _configureMapCell:cell row:indexPath.row];
            break;
        case FLEXingSmartCenterSectionMethods:
            [self _configureMethodCell:cell row:indexPath.row];
            break;
        case FLEXingSmartCenterSectionGlobalClasses:
            [self _configureGlobalClassCell:cell];
            break;
        case FLEXingSmartCenterSectionSDK:
            [self _configureSDKCell:cell row:indexPath.row];
            break;
        default:
            break;
    }
    return cell;
}

- (void)_configureOverviewCell:(UITableViewCell *)cell row:(NSInteger)row {
    FLEXingSmartReport *report = self.report;
    UIView *view = report.targetView;
    if (!view) {
        cell.textLabel.text = @"目标视图已释放";
        cell.detailTextLabel.text = @"无法继续分析";
        return;
    }
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    if (row == 0) {
        cell.textLabel.text = NSStringFromClass(view.class);
        cell.detailTextLabel.text = [NSString stringWithFormat:@"父级：%@ · %.0f×%.0f",
                                     view.superview ? NSStringFromClass(view.superview.class) : @"（窗口）",
                                     CGRectGetWidth(view.bounds), CGRectGetHeight(view.bounds)];
    } else if (row == 1) {
        FLEXingElementScore *score = report.selfScore;
        NSString *reason = score.reasons.firstObject;
        cell.textLabel.text = [NSString stringWithFormat:@"自身评分：%.0f / 100%@",
                               score.totalScore, score.isProtected ? @"（系统保护）" : @""];
        cell.detailTextLabel.text = reason.length > 0 ? reason : @"按文本 / 类型 / 面积 / 交互 / 历史五维评分";
    } else if (row == 2) {
        FLEXingSiblingRelation *relation = report.siblingRelation;
        cell.textLabel.text = @"兄弟关系";
        cell.detailTextLabel.text = relation.sameClassHideAffectsSiblings
            ? relation.summaryText
            : @"父级内没有同类兄弟，按类隐藏不会误伤其它元素";
    } else if (row == 3) {
        FLEXingRule *rule = [self _targetRule];
        if (rule) {
            cell.textLabel.text = [NSString stringWithFormat:@"已有规则：%@（%@）",
                                   rule.name ?: @"规则", rule.enabled ? @"启用中" : @"已停用"];
            cell.detailTextLabel.text = @"点此查看 / 编辑已有规则";
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            cell.textLabel.text = @"规则：尚未添加";
            cell.detailTextLabel.text = @"可从下方地图 / 方法候选 / SDK 预设一键添加";
        }
    } else {
        cell.textLabel.text = [NSString stringWithFormat:@"关键点：%lu 个",
                               (unsigned long)[report keyPointCount]];
        NSInteger integrated = (NSInteger)[self _integratedPresences].count;
        cell.detailTextLabel.text = integrated > 0
            ? [NSString stringWithFormat:@"检测到 %ld 个已集成广告 SDK，可在下方直接添加", (long)integrated]
            : @"未检测到已集成广告 SDK；可在「查看全部预设」中确认";
    }
}

- (void)_configureStrategyCell:(UITableViewCell *)cell row:(NSInteger)row {
    if (row >= (NSInteger)self.strategyRows.count) return;
    NSDictionary *entry = self.strategyRows[(NSUInteger)row];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = UITableViewCellAccessoryNone;

    if ([entry[@"kind"] isEqualToString:@"summary"]) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        FLEXingAdCandidate *candidate = self.strategyCandidate;
        if (!candidate || candidate.evidences.count == 0) {
            cell.textLabel.text = @"识别置信度：暂无可用证据";
            cell.detailTextLabel.text = @"骨架阶段仅接入 SDK 集成度 / 控制点角色 / 元素评分三类现有信号";
        } else {
            cell.textLabel.text = [NSString stringWithFormat:@"识别置信度：%ld / 100",
                                   (long)candidate.detectionConfidence];
            NSMutableArray<NSString *> *reasons = [NSMutableArray array];
            for (FLEXingAdEvidence *e in candidate.evidences) {
                [reasons addObject:[NSString stringWithFormat:@"%@:%@", e.sourceTag, e.text]];
            }
            if (candidate.conflictNote.length > 0) [reasons addObject:candidate.conflictNote];
            cell.detailTextLabel.text = [reasons componentsJoinedByString:@" · "];
        }
        return;
    }

    if ([entry[@"kind"] isEqualToString:@"reusableCase"]) {
        FLEXingAdCase *adCase = entry[@"case"];
        cell.textLabel.text = [NSString stringWithFormat:
            @"历史案例（已验证通过）：%@ %@",
            FLEXingAdStrategyRankShortName(adCase.strategyRank),
            FLEXingRuleActionDisplayName(adCase.strategyAction)];
        cell.detailTextLabel.text = [NSString stringWithFormat:
            @"%@ · 置信度 %ld · iOS %@ / App %@ · 点此按案例生成禁用草稿",
            FLEXingAdTypeDisplayName(adCase.adType),
            (long)adCase.detectionConfidence,
            adCase.iosVersion.length > 0 ? adCase.iosVersion : @"未知",
            adCase.appVersion.length > 0 ? adCase.appVersion : @"未知"];
        cell.textLabel.textColor = UIColor.labelColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return;
    }

    if ([entry[@"kind"] isEqualToString:@"feedStructure"]) {
        NSInteger count = (NSInteger)self.report.insertionCandidates.count;
        cell.selectionStyle = count > 0
            ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
        cell.textLabel.text = [NSString stringWithFormat:@"列表架构：%@",
                               self.report.containerTypeText ?: @"未识别"];
        NSString *detail = count > 0
            ? [NSString stringWithFormat:@"发现 %ld 条插入点候选（F0 · 骨架仅展示）· %@",
               (long)count, self.report.cellToModelLinkText ?: @""]
            : [NSString stringWithFormat:@"暂未发现插入点候选 · %@", self.report.cellToModelLinkText ?: @""];
        cell.detailTextLabel.text = detail;
        cell.accessoryType = count > 0 ? UITableViewCellAccessoryDisclosureIndicator
                                        : UITableViewCellAccessoryNone;
        return;
    }

    if ([entry[@"kind"] isEqualToString:@"launchLifecycle"]) {
        NSString *controlClass = self.report.launchControlObjectClassName;
        NSInteger count = (NSInteger)self.report.launchFinishCandidates.count;
        cell.selectionStyle = count > 0
            ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
        cell.textLabel.text = [NSString stringWithFormat:@"启动控制对象：%@",
                               controlClass ?: @"未找到"];
        cell.detailTextLabel.text = count > 0
            ? [NSString stringWithFormat:@"发现 %ld 条结束/跳过 selector 候选（S2 · 均未验证，骨架仅展示）",
               (long)count]
            : @"暂未发现结束/跳过 selector 候选";
        cell.accessoryType = count > 0 ? UITableViewCellAccessoryDisclosureIndicator
                                        : UITableViewCellAccessoryNone;
        return;
    }

    FLEXingAdStrategyPlan *plan = entry[@"plan"];
    NSString *chain = entry[@"chain"];
    NSString *chainTag = [chain isEqualToString:@"launch"] ? @"启动" : @"信息流";
    NSString *safetyBadge = @"⚪️";
    if (plan.safety == FLEXingAdExecutionSafetyPass) safetyBadge = @"🟢";
    else if (plan.safety == FLEXingAdExecutionSafetyConditional) safetyBadge = @"🟡";

    cell.textLabel.text = [NSString stringWithFormat:@"%@ [%@] %@", safetyBadge, chainTag, plan.title];
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.text = plan.expectedEffectText;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
}

- (FLEXingRule *)_targetRule {
    UIView *view = self.report.targetView;
    if (!view) return nil;
    NSString *key = [[FLEXingElementScorer sharedScorer] deduplicationKeyForView:view
                                                                        bundleID:self.bundleID];
    FLEXingRule *rule = key.length > 0 ? self.report.rulesByKey[key] : nil;
    if (rule) return rule;

    NSString *l3Key = [NSString stringWithFormat:@"%@|L3:%@", self.bundleID,
                       NSStringFromClass(view.class)];
    return self.report.rulesByKey[l3Key];
}

- (void)_configureMapCell:(UITableViewCell *)cell row:(NSInteger)row {
    if (row >= (NSInteger)self.mapRows.count) return;
    NSDictionary *entry = self.mapRows[(NSUInteger)row];
    if ([entry[@"capped"] boolValue]) {
        cell.textLabel.text = @"地图较大，仅显示前 150 个节点";
        cell.detailTextLabel.text = @"可回到 FLEX 中逐个选中子元素再打开智能识别中心";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return;
    }

    FLEXingElementMapNode *node = entry[@"node"];
    NSInteger indent = [entry[@"indent"] integerValue];
    cell.indentationLevel = MIN(indent, 10);
    cell.indentationWidth = 10.0;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    UIView *view = node.view;
    if (!view) {
        cell.textLabel.text = @"（已释放）";
        cell.detailTextLabel.text = @"视图已释放，无法再操作";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return;
    }

    NSString *icon = @"⚪";
    if (node.relation == FLEXingElementMapRelationSelf) {
        icon = @"📍";
    } else if (node.relation == FLEXingElementMapRelationAncestor) {
        icon = @"↑";
    } else if (node.protectedElement) {
        icon = @"🔒";
    } else if (node.score >= 70) {
        icon = @"🔴";
    } else if (node.score >= 40) {
        icon = @"🟠";
    }

    NSString *scoreText = node.score > 0 ? [NSString stringWithFormat:@" %.0f", node.score] : @"";
    NSString *ruleTag = @"";
    if (node.hasRule) {
        ruleTag = node.ruleEnabled
            ? [NSString stringWithFormat:@"  ✅已添加·%@", node.ruleActionText ?: @"规则"]
            : @"  ⚠️已添加（已停用）";
    }
    cell.textLabel.text = [NSString stringWithFormat:@"%@ %@%@%@",
                           icon, NSStringFromClass(view.class), scoreText, ruleTag];
    cell.textLabel.textColor = node.hasRule ? UIColor.secondaryLabelColor : UIColor.labelColor;

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (node.relation == FLEXingElementMapRelationAncestor) [parts addObject:@"父级"];
    if (node.relation == FLEXingElementMapRelationSelf) [parts addObject:@"当前"];
    if (node.roleText.length > 0) [parts addObject:node.roleText];
    if (node.recommendationText.length > 0) [parts addObject:node.recommendationText];
    if (node.sdkName.length > 0) [parts addObject:[NSString stringWithFormat:@"SDK:%@", node.sdkName]];
    NSString *reason = node.reasons.firstObject;
    if (reason.length > 0) [parts addObject:reason];
    cell.detailTextLabel.text = [parts componentsJoinedByString:@" · "];

    cell.accessoryType = node.children.count > 0
        ? UITableViewCellAccessoryDetailButton
        : UITableViewCellAccessoryDisclosureIndicator;
}

- (void)_configureMethodCell:(UITableViewCell *)cell row:(NSInteger)row {
    NSArray<FLEXingMethodCandidate *> *candidates = self.report.methodCandidates;
    NSInteger shown = (NSInteger)MIN((NSUInteger)8, candidates.count);

    if (row >= shown) {
        cell.textLabel.text = @"查看全部方法候选…";
        cell.detailTextLabel.text = @"打开完整 METHODS 选择器（批量选择 / 全部方法列表）";
        cell.textLabel.textColor = UIColor.linkColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return;
    }

    FLEXingMethodCandidate *candidate = candidates[(NSUInteger)row];
    NSString *badge = candidate.score >= 70 ? @"🔴" : (candidate.score >= 40 ? @"🟠" : @"⚪");
    NSString *ruleTag = candidate.hasRule
        ? (candidate.ruleEnabled ? @"  ✅已添加" : @"  ⚠️已停用")
        : @"";
    cell.textLabel.text = [NSString stringWithFormat:@"%@ %.0f · %@%@%@",
                           badge, candidate.score,
                           candidate.isClassMethod ? @"+" : @"-",
                           candidate.selector, ruleTag];
    cell.textLabel.textColor = candidate.hasRule ? UIColor.secondaryLabelColor : UIColor.labelColor;

    NSString *suggestion = [self _suggestionTextForCandidate:candidate];
    NSString *groupTag = candidate.groupTitle.length > 0
        ? [NSString stringWithFormat:@"[%@] ", candidate.groupTitle] : @"";
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%@ · %@ · %@",
                                 groupTag,
                                 suggestion,
                                 candidate.reasonText ?: @"",
                                 candidate.ownerClassName ?: candidate.className];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
}

- (NSString *)_suggestionTextForCandidate:(FLEXingMethodCandidate *)candidate {
    if (candidate.suggestedAction == FLEXingRuleActionReturnValue) {
        return [candidate.returnTypeName isEqualToString:@"BOOL"]
            ? @"建议：返回值 NO" : @"建议：返回值 0";
    }
    if (candidate.suggestedAction == FLEXingRuleActionSetArgument) {
        return [NSString stringWithFormat:@"建议：强制参数 = %@",
                [candidate.suggestedValue isEqualToString:@"1"] ? @"YES" : @"NO"];
    }
    if (candidate.suggestedAction == FLEXingRuleActionFilterAdItems) {
        return @"建议：过滤广告条目";
    }
    return @"建议：跳过调用";
}

- (void)_configureGlobalClassCell:(UITableViewCell *)cell {
    cell.textLabel.text = @"全局类深度扫描…";
    cell.detailTextLabel.text = @"主程序 / 内嵌 Framework / 广告 SDK 分组，支持搜索与分批加载全部结果";
    cell.textLabel.textColor = UIColor.linkColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
}

- (void)_configureSDKCell:(UITableViewCell *)cell row:(NSInteger)row {
    NSArray<FLEXingSDKPresence *> *presences = [self _integratedPresences];

    if (row >= (NSInteger)presences.count) {
        cell.textLabel.text = @"查看全部预设…";
        cell.detailTextLabel.text = presences.count == 0
            ? @"当前 App 未检测到已集成的广告 SDK；可查看全部预设确认"
            : @"包含未集成 / 已添加的预设，标注状态后仅供确认";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return;
    }

    FLEXingSDKPresence *presence = presences[(NSUInteger)row];
    NSString *title = [NSString stringWithFormat:@"%@（%@）",
                       presence.displayName, [presence confidenceText]];
    NSString *state = [NSString stringWithFormat:@"已添加 %ld / 共 %lu 条",
                       (long)presence.addedCount, (unsigned long)presence.presets.count];
    if (presence.pendingPresets.count > 0) {
        state = [state stringByAppendingFormat:@" · 可添加 %lu 条",
                 (unsigned long)presence.pendingPresets.count];
    } else if (presence.presets.count > 0) {
        state = [state stringByAppendingString:@" · 已全部添加"];
    } else {
        state = @"检测到 SDK，但当前版本没有可安装的预设方法";
    }
    cell.textLabel.text = title;
    cell.detailTextLabel.text = state;
    cell.textLabel.textColor = presence.pendingPresets.count > 0
        ? UIColor.labelColor : UIColor.secondaryLabelColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
}

// ─── 交互 ────────────────────────────────────────────────────────────────────

- (void)tableView:(UITableView *)tableView accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != FLEXingSmartCenterSectionMap) return;
    if (indexPath.row >= (NSInteger)self.mapRows.count) return;
    NSDictionary *entry = self.mapRows[(NSUInteger)indexPath.row];
    FLEXingElementMapNode *node = entry[@"node"];
    UIView *view = node.view;
    if (!view) return;

    NSValue *key = [NSValue valueWithNonretainedObject:view];
    if ([self.expandedViews containsObject:key]) {
        [self.expandedViews removeObject:key];
    } else {
        [self.expandedViews addObject:key];
    }
    [self _rebuildMapRows];
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:FLEXingSmartCenterSectionMap]
                  withRowAnimation:UITableViewRowAnimationAutomatic];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (self.loading || !self.report) return;

    switch (indexPath.section) {
        case FLEXingSmartCenterSectionOverview: {
            if (indexPath.row == 3 && [self _targetRule]) {
                if (self.onRequestRuleList) self.onRequestRuleList();
            }
            break;
        }
        case FLEXingSmartCenterSectionStrategy:
            [self _handleStrategySelectionAtIndexPath:indexPath];
            break;
        case FLEXingSmartCenterSectionMap:
            [self _handleMapSelectionAtIndexPath:indexPath];
            break;
        case FLEXingSmartCenterSectionMethods:
            [self _handleMethodSelectionAtIndexPath:indexPath];
            break;
        case FLEXingSmartCenterSectionGlobalClasses:
            if (self.onPresentGlobalClasses) self.onPresentGlobalClasses();
            break;
        case FLEXingSmartCenterSectionSDK:
            [self _handleSDKSelectionAtIndexPath:indexPath];
            break;
        default:
            break;
    }
}

- (void)_handleStrategySelectionAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row >= (NSInteger)self.strategyRows.count) return;
    NSDictionary *entry = self.strategyRows[(NSUInteger)indexPath.row];

    if ([entry[@"kind"] isEqualToString:@"reusableCase"]) {
        [self _presentReusableCase:entry[@"case"]];
        return;
    }

    if ([entry[@"kind"] isEqualToString:@"feedStructure"]) {
        NSArray<FLEXingAdControlSuggestion *> *candidates = self.report.insertionCandidates;
        if (candidates.count == 0) return;
        // 批次 3：从"仅展示"升级为"可选择生成规则草稿"——草稿默认禁用，
        // 真正执行前仍需用户在规则列表里手动启用，不绕过执行前确认。
        [self _presentInsertionCandidateChooser:candidates];
        return;
    }

    if ([entry[@"kind"] isEqualToString:@"launchLifecycle"]) {
        NSArray<FLEXingMethodCandidate *> *candidates = self.report.launchFinishCandidates;
        if (candidates.count == 0) return;
        NSMutableString *message = [NSMutableString stringWithFormat:
            @"控制对象：%@\n\n", self.report.launchControlObjectClassName ?: @"未知"];
        NSInteger shown = MIN((NSInteger)candidates.count, 10);
        for (NSInteger i = 0; i < shown; i++) {
            FLEXingMethodCandidate *c = candidates[i];
            [message appendFormat:@"%ld. -%@（%.0f 分）\n   %@\n\n",
             (long)(i + 1), c.selector, c.score, c.reasonText];
        }
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"结束/跳过 selector 候选（S2 · 仅展示）"
                             message:message
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                   style:UIAlertActionStyleCancel
                                                 handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    if (![entry[@"kind"] isEqualToString:@"plan"]) return;
    FLEXingAdStrategyPlan *plan = entry[@"plan"];

    NSString *message = [NSString stringWithFormat:
        @"安全度：%@\n\n准入条件：\n%@\n\n预期效果：\n%@\n\n可能遗留：\n%@\n\n风险/说明：\n%@\n\n失败后降级至：%@",
        FLEXingAdExecutionSafetyDisplayName(plan.safety),
        plan.prerequisiteText, plan.expectedEffectText, plan.residualEffectText, plan.riskText,
        FLEXingAdStrategyRankShortName(plan.fallbackRank)];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:plan.title
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了（骨架阶段不会生成规则）"
                                               style:UIAlertActionStyleCancel
                                             handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// ─── 批次 3 新增：F0 插入点候选 → 规则草稿（默认禁用，需用户手动启用） ────────

- (void)_presentInsertionCandidateChooser:(NSArray<FLEXingAdControlSuggestion *> *)candidates {
    NSUInteger shown = MIN(candidates.count, (NSUInteger)8);
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"插入点候选（F0）"
                         message:[NSString stringWithFormat:
                                  @"选择一条生成规则草稿；草稿默认禁用，需在规则列表中手动启用才会"
                                  @"真正生效（%@候选较多时仅展示前 %lu 条）",
                                  candidates.count > shown ? @"" : @"不绕过执行前确认；",
                                  (unsigned long)shown]
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    for (NSUInteger i = 0; i < shown; i++) {
        FLEXingAdControlSuggestion *suggestion = candidates[i];
        NSString *title = [NSString stringWithFormat:@"%@ %@%@", suggestion.className,
                           suggestion.isClassMethod ? @"+" : @"-", suggestion.selector];
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf _draftAndSaveInsertionRule:suggestion];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect =
            CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 1, 1);
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_draftAndSaveInsertionRule:(FLEXingAdControlSuggestion *)suggestion {
    FLEXingRule *rule = [FLEXingAdControlHeuristics draftRuleFromSuggestion:suggestion bundleID:self.bundleID];
    NSString *message;
    if (!rule) {
        message = @"生成规则草稿失败（签名不支持），请改用「方法候选」手动选择其它方法。";
    } else {
        // 默认禁用：识别置信度只决定进入评估，执行安全度/用户确认才决定能不能
        // 执行（§4.1 决策铁律）。这里不替用户做"是否启用"的决定。
        rule.enabled = NO;
        rule.strategyRank = FLEXingAdStrategyRankF0;
        rule.executionSafety = FLEXingAdExecutionSafetyConditional;
        NSError *error = nil;
        BOOL ok = [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&error];
        message = ok
            ? @"已保存为「禁用」状态的规则草稿；请到规则列表核对准入条件后手动启用。"
            : [NSString stringWithFormat:@"保存失败：%@", error.localizedDescription ?: @"未知错误"];
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"插入点规则草稿"
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
    // 该弹窗来自 action sheet 的点击回调，立即 present 会撞上收起的转场中间态
    // （布局异常/按钮点不动），延迟到 action sheet 完全收起后再弹。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self presentViewController:alert animated:YES completion:nil];
    });
}

- (void)_handleMapSelectionAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row >= (NSInteger)self.mapRows.count) return;
    NSDictionary *entry = self.mapRows[(NSUInteger)indexPath.row];
    if ([entry[@"capped"] boolValue]) return;

    FLEXingElementMapNode *node = entry[@"node"];
    UIView *view = node.view;
    if (!view) return;

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:NSStringFromClass(view.class)
                         message:[NSString stringWithFormat:@"%@%@",
                                  node.roleText ?: @"",
                                  node.recommendationText.length > 0
                                      ? [NSString stringWithFormat:@" · %@", node.recommendationText]
                                      : @""]
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"为此元素添加 / 修改规则…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        // 当前 action sheet 还没完全收起，立刻 present 会被 Bridge 的
        // “已有 presentedViewController” 守卫挡掉，表现为点了没反应。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (strongSelf.onQuickAdd) strongSelf.onQuickAdd(view);
        });
    }]];
    if (node.hasRule) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"查看已有规则…"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf.onRequestRuleList) strongSelf.onRequestRuleList();
        }]];
        // 批次 3 新增：验证（只读观察，不执行任何新动作）。
        [sheet addAction:[UIAlertAction actionWithTitle:@"运行验证（§10.1，只读观察）…"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf _verifyRuleForNode:node view:view];
        }]];
        // 批次 3 新增：一键撤销（仅 L2/L3，L1 规则仍走规则编辑器禁用流程）。
        [sheet addAction:[UIAlertAction actionWithTitle:@"撤销此规则（尝试恢复原状）…"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf _revertRuleForNode:node view:view];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

// ─── 批次 3 新增：验证 + 一键撤销（§10.1 / §10.3），均不生成新规则 ──────────

- (nullable FLEXingRule *)_ruleForUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    for (FLEXingRule *r in self.report.rulesByKey.allValues) {
        if ([r.ruleUUID isEqualToString:uuid]) return r;
    }
    return nil;
}

- (void)_verifyRuleForNode:(FLEXingElementMapNode *)node view:(UIView *)view {
    FLEXingRule *rule = [self _ruleForUUID:node.ruleUUID];
    if (!rule) return;
    FLEXingAdVerificationReport *report =
        [FLEXingAdVerification verifyRule:rule appliedToView:view bundleID:self.bundleID];

    // §7.4：验证结果写入案例库（独立文件，不发规则变更通知）；Pass 的案例
    // 之后可在同版本环境里直接复用。
    FLEXingAdCase *savedCase = [self _recordCaseForRule:rule view:view verification:report];
    [self _rebuildStrategyRows];
    [self.tableView reloadData];

    NSMutableString *message = [NSMutableString string];
    for (FLEXingAdVerificationItem *item in report.items) {
        [message appendFormat:@"%@：%@\n   %@\n\n",
         item.title, FLEXingAdVerificationResultDisplayName(item.result), item.detailText];
    }
    [message appendString:report.summaryText ?: @""];
    if (savedCase) {
        [message appendFormat:@"\n\n已写入案例库：%@ %@（%@）",
         FLEXingAdStrategyRankShortName(savedCase.strategyRank),
         FLEXingRuleActionDisplayName(savedCase.strategyAction),
         FLEXingAdVerificationResultDisplayName(savedCase.verificationResult)];
    } else {
        [message appendString:@"\n\n案例库写入失败（不影响本次验证结果）。"];
    }

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"验证结果：%@",
                                  FLEXingAdVerificationResultDisplayName(report.overallResult)]
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self presentViewController:alert animated:YES completion:nil];
    });
}

- (void)_revertRuleForNode:(FLEXingElementMapNode *)node view:(UIView *)view {
    FLEXingRule *rule = [self _ruleForUUID:node.ruleUUID];
    if (!rule) return;

    if (rule.layer == FLEXingRuleLayerL1) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"该规则是方法层（L1）规则"
                             message:@"一键撤销目前仅支持视图层（L2/L3）规则；"
                                     @"请在规则编辑器中禁用这条规则。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self presentViewController:alert animated:YES completion:nil];
        });
        return;
    }

    BOOL needsReboot = NO;
    BOOL ok = [[FLEXingViewEngine sharedEngine] revertRule:rule forView:view needsReboot:&needsReboot];

    NSString *message;
    if (!ok) {
        message = needsReboot
            ? @"该动作不可恢复（例如已从视图树移除），需要重启目标 App 才能看到原状。"
            : @"撤销未成功，规则可能并未真正生效。";
    } else {
        // 撤销成功后禁用规则，避免视图下次出现/下次热重载时再次被应用。
        rule.enabled = NO;
        NSError *error = nil;
        [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&error];
        message = needsReboot
            ? @"已撤销当前视图上的改动并停用该规则；部分效果可能需要重启目标 App 才能完全恢复。"
            : @"已撤销当前视图上的改动并停用该规则。";
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"撤销结果"
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self presentViewController:alert animated:YES completion:nil];
    });
}

- (void)_handleMethodSelectionAtIndexPath:(NSIndexPath *)indexPath {
    NSArray<FLEXingMethodCandidate *> *candidates = self.report.methodCandidates;
    NSInteger shown = (NSInteger)MIN((NSUInteger)8, candidates.count);
    if (indexPath.row >= shown) {
        if (self.onPresentMethodPicker && self.targetView) {
            self.onPresentMethodPicker(self.targetView);
        }
        return;
    }

    FLEXingMethodCandidate *candidate = candidates[(NSUInteger)indexPath.row];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"%@%@",
                                  candidate.isClassMethod ? @"+" : @"-", candidate.selector]
                         message:candidate.reasonText
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:[self _suggestionTextForCandidate:candidate]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf.onCommitMethodCandidates) {
            strongSelf.onCommitMethodCandidates(@[candidate]);
        }
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"查看全部方法候选…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf.onPresentMethodPicker && strongSelf.targetView) {
            strongSelf.onPresentMethodPicker(strongSelf.targetView);
        }
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_handleSDKSelectionAtIndexPath:(NSIndexPath *)indexPath {
    NSArray<FLEXingSDKPresence *> *presences = [self _integratedPresences];
    if (indexPath.row >= (NSInteger)presences.count) {
        if (self.onPresentAllSDKPresets) self.onPresentAllSDKPresets();
        return;
    }

    FLEXingSDKPresence *presence = presences[(NSUInteger)indexPath.row];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:presence.displayName
                         message:[NSString stringWithFormat:@"%@ · 已添加 %ld / 共 %lu 条",
                                  [presence confidenceText],
                                  (long)presence.addedCount,
                                  (unsigned long)presence.presets.count]
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    if (presence.pendingPresets.count > 0) {
        [sheet addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:@"添加剩余 %lu 条预设",
                             (unsigned long)presence.pendingPresets.count]
                      style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf.onCommitSDKPresets) {
                strongSelf.onCommitSDKPresets(presence.pendingPresets);
            }
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"查看全部预设…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf.onPresentAllSDKPresets) strongSelf.onPresentAllSDKPresets();
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

@end
