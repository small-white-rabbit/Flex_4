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

typedef NS_ENUM(NSInteger, FLEXingSmartCenterSection) {
    FLEXingSmartCenterSectionOverview = 0,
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

@end

@implementation FLEXingSmartCenterController

- (instancetype)initWithView:(UIView *)view bundleID:(NSString *)bundleID {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _targetView = view;
        _bundleID = [bundleID copy] ?: @"";
        _loading = YES;
        _mapRows = @[];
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

// ─── 表格数据源 ──────────────────────────────────────────────────────────────

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return FLEXingSmartCenterSectionCount;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case FLEXingSmartCenterSectionOverview: return @"概览";
        case FLEXingSmartCenterSectionMap:      return @"元素地图（父链 → 当前 → 子树）";
        case FLEXingSmartCenterSectionMethods:  return @"方法候选";
        case FLEXingSmartCenterSectionGlobalClasses: return @"全局类";
        case FLEXingSmartCenterSectionSDK:      return @"广告 SDK";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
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
        if (strongSelf.onQuickAdd) strongSelf.onQuickAdd(view);
    }]];
    if (node.hasRule) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"查看已有规则…"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf.onRequestRuleList) strongSelf.onRequestRuleList();
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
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
