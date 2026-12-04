//
//  FLEXingGlobalClassPickerController.m
//  FlexPatch — 全局类深度扫描结果
//

#import "FLEXingGlobalClassPickerController.h"
#import "FLEXingSmartReport.h"

static NSString * const FLEXingGlobalGroupMain = @"主程序";
static NSString * const FLEXingGlobalGroupFramework = @"内嵌 Framework";
static NSString * const FLEXingGlobalGroupSDK = @"广告 SDK";

static NSInteger FLEXingGroupRank(NSString *title) {
    if ([title isEqualToString:FLEXingGlobalGroupMain]) return 0;
    if ([title isEqualToString:FLEXingGlobalGroupFramework]) return 1;
    if ([title isEqualToString:FLEXingGlobalGroupSDK]) return 2;
    return 3;
}

@interface FLEXingGlobalClassPickerController () <UISearchResultsUpdating>

@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSArray<FLEXingMethodCandidate *> *allCandidates;
@property (nonatomic, copy) NSArray<FLEXingMethodCandidate *> *filteredCandidates;
@property (nonatomic) NSUInteger displayedCount;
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
        _displayedCount = 100;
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
    self.searchController.obscuresBackgroundDuringPresentation = NO;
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
    self.filteredCandidates = self.allCandidates;
    self.displayedCount = MIN((NSUInteger)100, self.allCandidates.count);
    self.batchToggleItem.enabled = (self.allCandidates.count > 0);
    self.scanItem.title = @"关闭";
    self.progressText = [NSString stringWithFormat:@"已找到 %lu 条候选（搜索 / 分批加载可查看全部）",
                         (unsigned long)self.allCandidates.count];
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

- (NSArray<NSDictionary<NSString *, id> *> *)_visibleSections {
    if (self.filteredCandidates.count == 0) return @[];

    NSUInteger count = MIN(self.displayedCount, self.filteredCandidates.count);
    NSArray<FLEXingMethodCandidate *> *visible =
        [self.filteredCandidates subarrayWithRange:NSMakeRange(0, count)];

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
    return (NSInteger)self._visibleSections.count;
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
    if (section >= (NSInteger)sections.count) return 0;
    NSArray *candidates = sections[(NSUInteger)section][@"candidates"];
    BOOL isLast = (section == (NSInteger)sections.count - 1);
    BOOL hasMore = self.filteredCandidates.count > self.displayedCount;
    return (NSInteger)candidates.count + (isLast && hasMore ? 1 : 0);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *sections = [self _visibleSections];
    if (indexPath.section >= (NSInteger)sections.count) return [UITableViewCell new];

    NSArray<FLEXingMethodCandidate *> *candidates = sections[(NSUInteger)indexPath.section][@"candidates"];
    BOOL isLast = (indexPath.section == (NSInteger)sections.count - 1);
    BOOL hasMore = self.filteredCandidates.count > self.displayedCount;

    if (isLast && hasMore && indexPath.row >= (NSInteger)candidates.count) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"MoreCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                          reuseIdentifier:@"MoreCell"];
        }
        cell.textLabel.text = [NSString stringWithFormat:@"加载更多（已显示 %lu / %lu）",
                               (unsigned long)MIN(self.displayedCount, self.filteredCandidates.count),
                               (unsigned long)self.filteredCandidates.count];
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
    cell.detailTextLabel.numberOfLines = 3;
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
    if (candidate.reasonText.length > 0) [parts addObject:candidate.reasonText];
    cell.detailTextLabel.text = [parts componentsJoinedByString:@" · "];
    return cell;
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *sections = [self _visibleSections];
    if (indexPath.section >= (NSInteger)sections.count) return nil;
    NSArray *candidates = sections[(NSUInteger)indexPath.section][@"candidates"];
    BOOL isLast = (indexPath.section == (NSInteger)sections.count - 1);
    BOOL hasMore = self.filteredCandidates.count > self.displayedCount;
    if (isLast && hasMore && indexPath.row >= (NSInteger)candidates.count) return indexPath;
    if (indexPath.row >= (NSInteger)candidates.count) return nil;
    return indexPath;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *sections = [self _visibleSections];
    if (indexPath.section >= (NSInteger)sections.count) return;

    NSArray<FLEXingMethodCandidate *> *candidates = sections[(NSUInteger)indexPath.section][@"candidates"];
    BOOL isLast = (indexPath.section == (NSInteger)sections.count - 1);
    BOOL hasMore = self.filteredCandidates.count > self.displayedCount;

    if (isLast && hasMore && indexPath.row >= (NSInteger)candidates.count) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        self.displayedCount = MIN(self.displayedCount + 100, self.filteredCandidates.count);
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

- (void)_updateBatchState {
    NSUInteger selectedCount = self.tableView.indexPathsForSelectedRows.count;
    self.addSelectedItem.enabled = (selectedCount > 0);
    self.addSelectedItem.title = selectedCount > 0
        ? [NSString stringWithFormat:@"添加所选（%lu）", (unsigned long)selectedCount]
        : @"添加所选";
}

- (void)_toggleSelectAll {
    if (!self.tableView.editing) return;
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows;
    if (selected.count > 0) {
        for (NSIndexPath *indexPath in [selected copy]) {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
        [self _updateBatchState];
        return;
    }
    NSArray *sections = [self _visibleSections];
    for (NSInteger s = 0; s < (NSInteger)sections.count; s++) {
        NSArray *candidates = sections[(NSUInteger)s][@"candidates"];
        for (NSInteger r = 0; r < (NSInteger)candidates.count; r++) {
            [self.tableView selectRowAtIndexPath:[NSIndexPath indexPathForRow:r inSection:s]
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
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

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *query = searchController.searchBar.text ?: @"";
    if (query.length == 0) {
        self.filteredCandidates = self.allCandidates;
    } else {
        NSMutableArray<FLEXingMethodCandidate *> *filtered = [NSMutableArray array];
        for (FLEXingMethodCandidate *candidate in self.allCandidates) {
            BOOL hit = [candidate.selector rangeOfString:query
                                                 options:NSCaseInsensitiveSearch].location != NSNotFound ||
                       [candidate.className rangeOfString:query
                                                  options:NSCaseInsensitiveSearch].location != NSNotFound ||
                       [candidate.sdkName rangeOfString:query
                                                 options:NSCaseInsensitiveSearch].location != NSNotFound;
            if (hit) [filtered addObject:candidate];
        }
        self.filteredCandidates = filtered;
    }
    self.displayedCount = MIN((NSUInteger)100, self.filteredCandidates.count);
    [self _reloadAll];
}

@end
