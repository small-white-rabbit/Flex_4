//
//  FLEXingGlobalClassPickerController.m
//  FlexPatch — 全局类深度扫描结果
//

#import "FLEXingGlobalClassPickerController.h"
#import "FLEXingSmartReport.h"

static NSString * const FLEXingGlobalGroupMain = @"主程序";
static NSString * const FLEXingGlobalGroupFramework = @"内嵌 Framework";
static NSString * const FLEXingGlobalGroupSDK = @"广告 SDK";

/// 高分候选（≥80）不设数量上限，全部展示；低分候选默认只展示前 100 条，
/// 用户可点「显示全部」展开，避免一次渲染几千行拖慢主线程。
static const NSInteger FLEXingGlobalHighScoreThreshold = 80;
static const NSUInteger FLEXingGlobalLowScoreDefaultLimit = 100;

static NSInteger FLEXingGroupRank(NSString *title) {
    if ([title isEqualToString:FLEXingGlobalGroupMain]) return 0;
    if ([title isEqualToString:FLEXingGlobalGroupFramework]) return 1;
    if ([title isEqualToString:FLEXingGlobalGroupSDK]) return 2;
    return 3;
}

@interface FLEXingGlobalClassPickerController () <UISearchResultsUpdating, UISearchControllerDelegate>

@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSArray<FLEXingMethodCandidate *> *allCandidates;
@property (nonatomic, copy) NSArray<FLEXingMethodCandidate *> *filteredCandidates;
@property (nonatomic) BOOL showAllLowScores;
@property (nonatomic, assign) BOOL scanning;
@property (atomic) BOOL cancelled;
@property (nonatomic) NSUInteger scannedCount;
@property (nonatomic) NSUInteger totalCount;
@property (nonatomic) NSUInteger foundCount;
@property (nonatomic, copy) NSString *progressText;

@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, strong) UIBarButtonItem *scanItem;
@property (nonatomic, strong) UIBarButtonItem *batchToggleItem;
@property (nonatomic, strong) UIBarButtonItem *selectAllItem;
@property (nonatomic, strong) UIBarButtonItem *addSelectedItem;
@property (nonatomic, assign) BOOL lastAllSelected;

@end

@implementation FLEXingGlobalClassPickerController

- (instancetype)initWithBundleID:(NSString *)bundleID {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _bundleID = [bundleID copy] ?: @"";
        _allCandidates = @[];
        _filteredCandidates = @[];
        _showAllLowScores = NO;
        _progressText = @"";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"智能识别 · 全局类";
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    self.tableView.allowsMultipleSelection = NO;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64.0;

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.delegate = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    // 默认值为 YES：搜索激活时会把整条导航栏收起，搜索框上移盖住左右两侧的
    // 「关闭 / 批量」按钮。保持导航栏可见，搜索框只占用导航栏下方的位置。
    self.searchController.hidesNavigationBarDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"搜索类名 / 方法名 / SDK";
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    self.scanItem = [[UIBarButtonItem alloc] initWithTitle:@"停止"
                                                     style:UIBarButtonItemStylePlain
                                                    target:self
                                                    action:@selector(_stopOrClose)];
    self.batchToggleItem = [[UIBarButtonItem alloc] initWithTitle:@"批量"
                                                            style:UIBarButtonItemStylePlain
                                                           target:self
                                                          action:@selector(_toggleBatchMode)];
    self.batchToggleItem.enabled = NO;
    self.navigationItem.leftBarButtonItem = self.scanItem;
    self.navigationItem.rightBarButtonItem = self.batchToggleItem;

    self.selectAllItem = [[UIBarButtonItem alloc] initWithTitle:@"全选"
                                                          style:UIBarButtonItemStylePlain
                                                         target:self
                                                         action:@selector(_toggleSelectAll)];
    self.addSelectedItem = [[UIBarButtonItem alloc] initWithTitle:@"添加所选"
                                                            style:UIBarButtonItemStyleDone
                                                           target:self
                                                          action:@selector(_commitBatchSelection)];
    self.addSelectedItem.enabled = NO;
    self.toolbarItems = @[
        self.selectAllItem,
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                      target:nil action:nil],
        self.addSelectedItem,
    ];
    [self.navigationController setToolbarHidden:YES animated:NO];

    [self _startScan];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!self.tableView.editing) {
        [self.navigationController setToolbarHidden:YES animated:NO];
    }
}

// ─── 扫描 ────────────────────────────────────────────────────────────────────

- (void)_startScan {
    // 每次打开/重扫都丢弃旧缓存，让新写入的案例库立即参与多维评分。
    [FLEXingMethodAnalyzer invalidateGlobalClassCache];
    self.scanning = YES;
    self.cancelled = NO;
    self.scannedCount = 0;
    self.totalCount = 0;
    self.foundCount = 0;
    self.progressText = @"正在扫描主程序、内嵌 Framework 与广告 SDK…";
    [self _applyProgress];
    [self _reloadAll];

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<FLEXingMethodCandidate *> *result =
            [FLEXingMethodAnalyzer rankCandidatesForGlobalClasses:0
                progress:^(NSUInteger scanned, NSUInteger total, NSArray<FLEXingMethodCandidate *> *partial) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        __strong typeof(weakSelf) strongSelf = weakSelf;
                        if (!strongSelf) return;
                        strongSelf.scannedCount = scanned;
                        strongSelf.totalCount = total;
                        strongSelf.foundCount = partial.count;
                        strongSelf.progressText = [NSString stringWithFormat:
                            @"正在扫描… %lu / %lu，已发现 %lu 条候选",
                            (unsigned long)scanned, (unsigned long)total,
                            (unsigned long)partial.count];
                        [strongSelf _applyProgress];
                    });
                }
                cancelled:^BOOL{
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    return strongSelf ? strongSelf.cancelled : YES;
                }];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf _finishScanWithCandidates:result];
        });
    });
}

- (void)_finishScanWithCandidates:(NSArray<FLEXingMethodCandidate *> *)candidates {
    self.scanning = NO;
    [self _applyRuleLinkage:candidates];
    self.allCandidates = candidates ?: @[];
    // 扫描期间用户可能已经在搜索框里输入了关键词，这里必须沿用当前关键词重新过滤，
    // 否则扫描结束会把筛选结果重置成全量，看起来就像搜索没生效。
    [self updateSearchResultsForSearchController:self.searchController];
    self.batchToggleItem.enabled = (self.allCandidates.count > 0);
    self.scanItem.title = @"关闭";
    self.progressText = [NSString stringWithFormat:
        @"已找到 %lu 条候选（评分 ≥ %ld 全部显示，低分可展开）",
        (unsigned long)self.allCandidates.count,
        (long)FLEXingGlobalHighScoreThreshold];
    if (self.cancelled) {
        self.progressText = [NSString stringWithFormat:@"已停止：保留 %lu 条候选",
                             (unsigned long)self.allCandidates.count];
    }
    [self _applyProgress];
    [self _reloadAll];
}

- (void)_applyRuleLinkage:(NSArray<FLEXingMethodCandidate *> *)candidates {
    // 一次性建索引，避免每个候选都全量拷贝规则数组。
    NSDictionary<NSString *, FLEXingRule *> *rulesByKey =
        [FLEXingRuleLookup rulesByDeduplicationKeyForBundle:self.bundleID];
    for (FLEXingMethodCandidate *candidate in candidates) {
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

- (void)_applyProgress {
    // 搜索激活期间不挂 prompt：它会在导航栏上方再占一行，把左右按钮挤出可视区。
    if (self.searchController.isActive) return;
    self.navigationItem.prompt = self.progressText;
}

- (void)_stopOrClose {
    if (self.scanning) {
        self.cancelled = YES;
        self.scanItem.enabled = NO;
        self.progressText = @"正在停止…（保留已扫描结果）";
        [self _applyProgress];
        return;
    }
    [self dismissViewControllerAnimated:YES completion:nil];
}

// ─── 分组 / 分页 ─────────────────────────────────────────────────────────────

- (NSArray<FLEXingMethodCandidate *> *)_visibleCandidates {
    if (self.filteredCandidates.count == 0) return @[];
    NSMutableArray<FLEXingMethodCandidate *> *visible =
        [NSMutableArray arrayWithCapacity:self.filteredCandidates.count];
    NSUInteger lowScoreShown = 0;
    for (FLEXingMethodCandidate *candidate in self.filteredCandidates) {
        if (candidate.score >= FLEXingGlobalHighScoreThreshold) {
            [visible addObject:candidate];
            continue;
        }
        if (self.showAllLowScores || lowScoreShown < FLEXingGlobalLowScoreDefaultLimit) {
            [visible addObject:candidate];
            lowScoreShown++;
        }
    }
    return visible;
}

- (NSUInteger)_hiddenLowScoreCount {
    if (self.showAllLowScores) return 0;
    NSUInteger lowScoreTotal = 0;
    for (FLEXingMethodCandidate *candidate in self.filteredCandidates) {
        if (candidate.score < FLEXingGlobalHighScoreThreshold) lowScoreTotal++;
    }
    return lowScoreTotal > FLEXingGlobalLowScoreDefaultLimit
        ? lowScoreTotal - FLEXingGlobalLowScoreDefaultLimit : 0;
}

- (NSArray<NSDictionary<NSString *, id> *> *)_visibleSections {
    if (self.filteredCandidates.count == 0) return @[];

    NSArray<FLEXingMethodCandidate *> *visible = [self _visibleCandidates];

    NSMutableDictionary<NSString *, NSMutableArray<FLEXingMethodCandidate *> *> *grouped =
        [NSMutableDictionary dictionary];
    for (FLEXingMethodCandidate *candidate in visible) {
        NSString *title = candidate.groupTitle.length > 0 ? candidate.groupTitle : FLEXingGlobalGroupMain;
        if (!grouped[title]) grouped[title] = [NSMutableArray array];
        [grouped[title] addObject:candidate];
    }

    NSArray<NSString *> *titles = [grouped.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a,
                                                                                                NSString *b) {
        NSInteger ra = FLEXingGroupRank(a);
        NSInteger rb = FLEXingGroupRank(b);
        if (ra != rb) return ra < rb ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];

    NSMutableArray<NSDictionary<NSString *, id> *> *sections = [NSMutableArray array];
    for (NSString *title in titles) {
        [sections addObject:@{@"title": title, @"candidates": grouped[title]}];
    }
    return sections;
}

- (NSUInteger)_totalCountForGroupTitle:(NSString *)title {
    NSUInteger count = 0;
    for (FLEXingMethodCandidate *candidate in self.filteredCandidates) {
        NSString *candidateTitle = candidate.groupTitle.length > 0
            ? candidate.groupTitle : FLEXingGlobalGroupMain;
        if ([candidateTitle isEqualToString:title]) count++;
    }
    return count;
}

- (void)_reloadAll {
    [self.tableView reloadData];
}

// ─── 表格 ────────────────────────────────────────────────────────────────────

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    // 空结果也保留一个占位 section，避免用户看到一片空白误以为搜索失效。
    return MAX((NSInteger)self._visibleSections.count, 1);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSArray *sections = [self _visibleSections];
    if (section >= (NSInteger)sections.count) return nil;
    NSString *title = sections[(NSUInteger)section][@"title"];
    NSUInteger total = [self _totalCountForGroupTitle:title];
    return [NSString stringWithFormat:@"%@（%lu）", title, (unsigned long)total];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSArray *sections = [self _visibleSections];
    if (sections.count == 0) return 1;
    if (section >= (NSInteger)sections.count) return 0;
    NSArray *candidates = sections[(NSUInteger)section][@"candidates"];
    BOOL isLast = (section == (NSInteger)sections.count - 1);
    BOOL hasMore = ([self _hiddenLowScoreCount] > 0);
    return (NSInteger)candidates.count + (isLast && hasMore ? 1 : 0);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *sections = [self _visibleSections];
    if (sections.count == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"EmptyCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                          reuseIdentifier:@"EmptyCell"];
            cell.textLabel.textAlignment = NSTextAlignmentCenter;
            cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        }
        NSString *query = self.searchController.searchBar.text ?: @"";
        if (self.scanning) {
            cell.textLabel.text = @"正在扫描…";
        } else if (query.length > 0) {
            cell.textLabel.text = [NSString stringWithFormat:@"没有匹配「%@」的候选", query];
        } else {
            cell.textLabel.text = @"没有找到候选";
        }
        return cell;
    }
    if (indexPath.section >= (NSInteger)sections.count) return [UITableViewCell new];

    NSArray<FLEXingMethodCandidate *> *candidates = sections[(NSUInteger)indexPath.section][@"candidates"];
    BOOL isLast = (indexPath.section == (NSInteger)sections.count - 1);
    BOOL hasMore = ([self _hiddenLowScoreCount] > 0);

    if (isLast && hasMore && indexPath.row >= (NSInteger)candidates.count) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"MoreCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                          reuseIdentifier:@"MoreCell"];
        }
        cell.textLabel.text = [NSString stringWithFormat:@"显示全部低分候选（还有 %lu 条，评分 < %ld）",
                               (unsigned long)[self _hiddenLowScoreCount],
                               (long)FLEXingGlobalHighScoreThreshold];
        cell.textLabel.textColor = UIColor.linkColor;
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    if (indexPath.row >= (NSInteger)candidates.count) return [UITableViewCell new];

    FLEXingMethodCandidate *candidate = candidates[(NSUInteger)indexPath.row];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"GlobalClassCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"GlobalClassCell"];
    }
    cell.accessoryType = tableView.editing ? UITableViewCellAccessoryNone
                                           : UITableViewCellAccessoryDisclosureIndicator;
    cell.detailTextLabel.numberOfLines = 4;
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];

    NSString *badge = @"⚪";
    if (candidate.score >= 70) badge = @"🔴";
    else if (candidate.score >= 40) badge = @"🟠";

    NSString *ruleTag = @"";
    if (candidate.hasRule) {
        ruleTag = candidate.ruleEnabled ? @"  ✅已添加" : @"  ⚠️已添加（已停用）";
    }
    cell.textLabel.text = [NSString stringWithFormat:@"%@ %.0f · %@%@%@",
                           badge, candidate.score,
                           candidate.isClassMethod ? @"+" : @"-",
                           candidate.selector, ruleTag];
    cell.textLabel.textColor = candidate.hasRule ? UIColor.secondaryLabelColor : UIColor.labelColor;

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (candidate.ownerClassName.length > 0) [parts addObject:candidate.ownerClassName];
    if (candidate.sdkName.length > 0) [parts addObject:candidate.sdkName];
    if (candidate.purposeText.length > 0) {
        [parts addObject:[@"用途：" stringByAppendingString:candidate.purposeText]];
    }
    if (candidate.reasonText.length > 0) [parts addObject:candidate.reasonText];
    if (candidate.riskText.length > 0) {
        [parts addObject:[@"风险：" stringByAppendingString:candidate.riskText]];
    }
    cell.detailTextLabel.text = [parts componentsJoinedByString:@" · "];
    return cell;
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *sections = [self _visibleSections];
    if (indexPath.section >= (NSInteger)sections.count) return nil;
    NSArray *candidates = sections[(NSUInteger)indexPath.section][@"candidates"];
    BOOL isLast = (indexPath.section == (NSInteger)sections.count - 1);
    BOOL hasMore = ([self _hiddenLowScoreCount] > 0);
    if (isLast && hasMore && indexPath.row >= (NSInteger)candidates.count) return indexPath;
    if (indexPath.row >= (NSInteger)candidates.count) return nil;
    return indexPath;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *sections = [self _visibleSections];
    if (indexPath.section >= (NSInteger)sections.count) return;

    NSArray<FLEXingMethodCandidate *> *candidates = sections[(NSUInteger)indexPath.section][@"candidates"];
    BOOL isLast = (indexPath.section == (NSInteger)sections.count - 1);
    BOOL hasMore = ([self _hiddenLowScoreCount] > 0);

    if (isLast && hasMore && indexPath.row >= (NSInteger)candidates.count) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        self.showAllLowScores = YES;
        [self _reloadAll];
        return;
    }

    if (tableView.editing) {
        [self _updateBatchState];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row >= (NSInteger)candidates.count) return;

    FLEXingMethodCandidate *candidate = candidates[(NSUInteger)indexPath.row];
    void (^onConfirm)(NSArray<FLEXingMethodCandidate *> *) = self.onConfirm;
    [self dismissViewControllerAnimated:YES completion:^{
        if (onConfirm) onConfirm(@[candidate]);
    }];
}

// ─── 批量 ────────────────────────────────────────────────────────────────────

- (void)_toggleBatchMode {
    BOOL entering = !self.tableView.editing;
    [self.tableView setEditing:entering animated:YES];
    if (!entering) {
        for (NSIndexPath *indexPath in [self.tableView.indexPathsForSelectedRows copy]) {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    }
    self.batchToggleItem.title = entering ? @"取消" : @"批量";
    [self.navigationController setToolbarHidden:!entering animated:YES];
    self.title = entering ? @"批量选择" : @"智能识别 · 全局类";
    if (entering) _lastAllSelected = NO;
    [self.tableView reloadData];
    [self _updateBatchState];
}

- (NSUInteger)_visibleSelectableCount {
    NSUInteger count = 0;
    for (NSDictionary *section in [self _visibleSections]) {
        count += [(NSArray *)section[@"candidates"] count];
    }
    return count;
}

- (void)_updateBatchState {
    NSUInteger selectedCount = self.tableView.indexPathsForSelectedRows.count;
    NSUInteger selectableCount = [self _visibleSelectableCount];
    BOOL editing = self.tableView.editing;

    // 「全选 / 全不选」的标题必须跟着实际勾选数量走，否则点完全选按钮仍显示
    // 「全选」、再点一次才清空，用户会以为第一次点击没生效。
    BOOL allSelected = (selectableCount > 0 && selectedCount >= selectableCount);
    self.selectAllItem.title = allSelected ? @"全不选" : @"全选";
    self.selectAllItem.enabled = (editing && selectableCount > 0);

    self.addSelectedItem.enabled = (selectedCount > 0);
    self.addSelectedItem.title = selectedCount > 0
        ? [NSString stringWithFormat:@"添加所选（%lu）", (unsigned long)selectedCount]
        : @"添加所选";
}

- (void)_toggleSelectAll {
    if (!self.tableView.editing) return;
    NSUInteger selectableCount = [self _visibleSelectableCount];
    if (selectableCount == 0) return;

    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows;
    BOOL allSelected = (selected.count >= selectableCount);
    if (allSelected) {
        for (NSIndexPath *indexPath in [selected copy]) {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    } else {
        NSArray *sections = [self _visibleSections];
        for (NSInteger s = 0; s < (NSInteger)sections.count; s++) {
            NSArray *candidates = sections[(NSUInteger)s][@"candidates"];
            for (NSInteger r = 0; r < (NSInteger)candidates.count; r++) {
                [self.tableView selectRowAtIndexPath:[NSIndexPath indexPathForRow:r inSection:s]
                                            animated:NO
                                      scrollPosition:UITableViewScrollPositionNone];
            }
        }
    }
    [self _updateBatchState];
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.editing) [self _updateBatchState];
}

- (void)_commitBatchSelection {
    NSArray<NSIndexPath *> *selectedRows = self.tableView.indexPathsForSelectedRows;
    if (selectedRows.count == 0) return;

    NSArray *sections = [self _visibleSections];
    NSMutableArray<FLEXingMethodCandidate *> *selected = [NSMutableArray array];
    for (NSIndexPath *indexPath in [selectedRows sortedArrayUsingSelector:@selector(compare:)]) {
        if (indexPath.section >= (NSInteger)sections.count) continue;
        NSArray<FLEXingMethodCandidate *> *candidates = sections[(NSUInteger)indexPath.section][@"candidates"];
        if (indexPath.row >= (NSInteger)candidates.count) continue;
        [selected addObject:candidates[(NSUInteger)indexPath.row]];
    }
    if (selected.count == 0) return;

    void (^onConfirm)(NSArray<FLEXingMethodCandidate *> *) = self.onConfirm;
    [self dismissViewControllerAnimated:YES completion:^{
        if (onConfirm) onConfirm(selected);
    }];
}

// ─── 搜索 ────────────────────────────────────────────────────────────────────

- (BOOL)_candidate:(FLEXingMethodCandidate *)candidate matchesQuery:(NSString *)query {
    // 列表里展示的是 ownerClassName / SDK / 推荐理由，只匹配 selector 和 className
    // 会让用户按界面上看到的文字搜索时全部落空。
    NSMutableArray<NSString *> *fields = [NSMutableArray arrayWithCapacity:12];
    if (candidate.selector.length > 0) [fields addObject:candidate.selector];
    if (candidate.className.length > 0) [fields addObject:candidate.className];
    if (candidate.ownerClassName.length > 0) [fields addObject:candidate.ownerClassName];
    if (candidate.sdkName.length > 0) [fields addObject:candidate.sdkName];
    if (candidate.reasonText.length > 0) [fields addObject:candidate.reasonText];
    if (candidate.purposeText.length > 0) [fields addObject:candidate.purposeText];
    if (candidate.groupTitle.length > 0) [fields addObject:candidate.groupTitle];
    if (candidate.matchedKeywords.count > 0) [fields addObjectsFromArray:candidate.matchedKeywords];

    // 完整路径兜底：除了单字段子串匹配，还支持把「类名 + 方法名」当成一个整体搜索，
    // 例如 owner.selector、owner-selector，或按空格拆成多个片段分别命中不同字段。
    NSString *owner = candidate.ownerClassName.length > 0
        ? candidate.ownerClassName : (candidate.className ?: @"");
    NSString *selector = candidate.selector ?: @"";
    NSString *sign = candidate.isClassMethod ? @"+" : @"-";
    if (owner.length > 0 || selector.length > 0) {
        [fields addObject:[NSString stringWithFormat:@"%@.%@%@", owner, sign, selector]];
        [fields addObject:[NSString stringWithFormat:@"%@%@%@", owner, sign, selector]];
        [fields addObject:[NSString stringWithFormat:@"%@.%@", owner, selector]];
    }
    if (candidate.sdkName.length > 0 && selector.length > 0) {
        [fields addObject:[NSString stringWithFormat:@"%@.%@", candidate.sdkName, selector]];
    }

    // 多个关键词按 AND 匹配：每个片段都要能在任一字段里找到，允许片段分布在不同字段。
    NSArray<NSString *> *tokens = [query componentsSeparatedByCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    for (NSString *token in tokens) {
        if (token.length == 0) continue;
        BOOL hit = NO;
        for (NSString *field in fields) {
            if ([field rangeOfString:token options:NSCaseInsensitiveSearch].location != NSNotFound) {
                hit = YES;
                break;
            }
        }
        if (!hit) return NO;
    }
    return YES;
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *query = [searchController.searchBar.text
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    if (query.length == 0) {
        self.filteredCandidates = self.allCandidates;
    } else {
        NSMutableArray<FLEXingMethodCandidate *> *filtered = [NSMutableArray array];
        for (FLEXingMethodCandidate *candidate in self.allCandidates) {
            if ([self _candidate:candidate matchesQuery:query]) [filtered addObject:candidate];
        }
        self.filteredCandidates = filtered;
    }
    self.showAllLowScores = NO;
    // 过滤会改变行索引，保留旧选择会让批量提交取到错的候选。
    if (self.tableView.isEditing && self.tableView.indexPathsForSelectedRows.count > 0) {
        for (NSIndexPath *indexPath in [self.tableView.indexPathsForSelectedRows copy]) {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
        [self _updateBatchState];
    }
    [self _reloadAll];
}

// ─── UISearchControllerDelegate ──────────────────────────────────────────────

- (void)willPresentSearchController:(UISearchController *)searchController {
    // prompt 会在导航栏上方额外加一行；与搜索栏叠加时会把左右按钮顶出可视区。
    self.navigationItem.prompt = nil;
}

- (void)didDismissSearchController:(UISearchController *)searchController {
    [self _applyProgress];
}

@end
