//
//  FLEXingRuleExportViewController.m
//  FLEXingManager
//
//  规则导出范围选择：默认「全部本地规则」，也可只导出指定 App 的规则（支持多选）。
//
//  设计要点：
//  · 默认勾选「全部本地规则」，与原来的「导出全部本地规则（文件）」行为完全一致。
//  · 切到「仅指定 App」后展开所有「已有规则」的 App，可勾选一个或多个，导出所选合集。
//  · 本页只回传范围，不碰序列化 / 写文件 / 分享，导出格式依然是顶层规则数组。
//

#import "FLEXingRuleExportViewController.h"
#import "FLEXingDesignSystem.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingPathSearch.h"
#import "../Patches/FLEXingRuleModel.h"

// ─── 一个 App 分组（仅用于展示与选择）───────────────────────────────────────
@interface FLEXingRuleExportAppGroup : NSObject
/// 空串代表 bundleIdentifier 未填写的「未知应用」分组
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic) NSUInteger ruleCount;
@end

@implementation FLEXingRuleExportAppGroup
@end

@interface FLEXingRuleExportViewController () <UISearchResultsUpdating>

@property (nonatomic, copy) NSArray<FLEXingRule *> *allRules;
@property (nonatomic, copy) NSArray<FLEXingRuleExportAppGroup *> *groups;
@property (nonatomic, copy) NSArray<FLEXingRuleExportAppGroup *> *filteredGroups;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *appNames;
@property (nonatomic, copy) NSString *query;
/// 默认 YES：导出全部本地规则
@property (nonatomic) BOOL exportAll;
/// gzip 压缩导出（.json.gz），默认 NO；规则字段与中文说明重复度高，压缩后通常只有 1/10。
@property (nonatomic) BOOL compressExport;
/// 「仅指定 App」模式下已勾选的 bundleID 集合；空串是合法的「未知应用」分组
@property (nonatomic, strong) NSMutableSet<NSString *> *selectedBundleIDs;
@property (nonatomic, strong) UISearchController *searchController;

@end

@implementation FLEXingRuleExportViewController

- (instancetype)initWithLocalRules:(NSArray<FLEXingRule *> *)rules {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _allRules = [rules copy] ?: @[];
        _groups = @[];
        _filteredGroups = @[];
        _appNames = @{};
        _query = @"";
        _exportAll = YES;
        _compressExport = NO;
        _selectedBundleIDs = [NSMutableSet set];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"导出本地规则";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                             target:self
                             action:@selector(cancelTapped)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"导出"
                style:UIBarButtonItemStyleDone
               target:self
               action:@selector(exportTapped)];

    [self setupSearch];
    [self rebuildGroups];
    [self setExportAllMode:YES];
    // App 名称枚举可能较慢（会扫描 bundle / 调用 LSApplicationWorkspace），放后台执行。
    [self loadAppNames];
}

#pragma mark - Search

- (void)setupSearch {
    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.searchController.hidesNavigationBarDuringPresentation = NO;
    self.searchController.searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.searchController.searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    self.definesPresentationContext = YES;
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    // 「全部」模式下不参与过滤，避免出现一个看似生效实则无效的搜索框。
    self.query = self.exportAll ? @"" : (searchController.searchBar.text ?: @"");
    [self applyFilter];
    [self.tableView reloadData];
}

#pragma mark - Data

/// 按 bundleIdentifier 聚合，保持「已有规则的 App」这一语义；空 ID 也单独成组。
- (void)rebuildGroups {
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    for (FLEXingRule *rule in self.allRules) {
        NSString *bundleID = rule.bundleIdentifier ?: @"";
        counts[bundleID] = @(counts[bundleID].unsignedIntegerValue + 1);
    }

    NSMutableArray<FLEXingRuleExportAppGroup *> *groups = [NSMutableArray arrayWithCapacity:counts.count];
    for (NSString *bundleID in counts) {
        FLEXingRuleExportAppGroup *group = [[FLEXingRuleExportAppGroup alloc] init];
        group.bundleID = bundleID;
        group.ruleCount = counts[bundleID].unsignedIntegerValue;
        group.displayName = [self displayNameForBundle:bundleID];
        [groups addObject:group];
    }
    // 按 App 名排序，「未知应用」永远沉底，方便按名字点选。
    [groups sortUsingComparator:^NSComparisonResult(FLEXingRuleExportAppGroup *a, FLEXingRuleExportAppGroup *b) {
        if (a.bundleID.length == 0 && b.bundleID.length > 0) return NSOrderedDescending;
        if (b.bundleID.length == 0 && a.bundleID.length > 0) return NSOrderedAscending;
        NSComparisonResult result = [a.displayName localizedStandardCompare:b.displayName];
        if (result != NSOrderedSame) return result;
        return [a.bundleID compare:b.bundleID];
    }];

    self.groups = groups;
    [self applyFilter];
}

- (void)applyFilter {
    NSArray<NSString *> *tokens = [FLEXingPathSearch tokensForQuery:self.query];
    if (tokens.count == 0) {
        self.filteredGroups = self.groups;
        return;
    }
    NSMutableArray<FLEXingRuleExportAppGroup *> *rows = [NSMutableArray array];
    for (FLEXingRuleExportAppGroup *group in self.groups) {
        // 一级 App 名 → 二级 Bundle ID。
        if ([FLEXingPathSearch matchesTokens:tokens
                                     levels:@[group.displayName ?: @"", group.bundleID ?: @""]]) {
            [rows addObject:group];
        }
    }
    self.filteredGroups = rows;
}

- (NSString *)displayNameForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return @"未知应用";
    NSString *name = self.appNames[bundleID];
    if (name.length > 0) return name;
    if ([bundleID isEqualToString:@"com.apple.springboard"]) return @"SpringBoard";
    return bundleID;
}

- (NSUInteger)ruleCountForBundle:(NSString *)bundleID {
    for (FLEXingRuleExportAppGroup *group in self.groups) {
        if ([group.bundleID isEqualToString:bundleID]) return group.ruleCount;
    }
    return 0;
}

- (void)loadAppNames {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<FLEXingAppInfo *> *applications = [FLEXingAppEnumerator installedApplications] ?: @[];
        NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionary];
        for (FLEXingAppInfo *application in applications) {
            if (application.bundleIdentifier.length == 0) continue;
            names[application.bundleIdentifier] = application.displayName ?: application.bundleIdentifier;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.appNames = names;
            [strongSelf rebuildGroups];
            [strongSelf.tableView reloadData];
            [strongSelf refreshState];
        });
    });
}

#pragma mark - State

- (void)setExportAllMode:(BOOL)exportAll {
    self.exportAll = exportAll;
    [self.selectedBundleIDs removeAllObjects];
    self.query = @"";
    self.searchController.searchBar.text = @"";
    self.searchController.active = NO;
    self.searchController.searchBar.userInteractionEnabled = !exportAll;
    self.searchController.searchBar.placeholder = exportAll
        ? @"切到「仅指定 App」后可搜索"
        : @"空格分层：App 名 Bundle ID";
    [self applyFilter];
    [self.tableView reloadData];
    [self refreshState];
}

/// 已勾选 App 的规则条数之和（按 App 分组里的快照计数）。
- (NSUInteger)selectedRuleCount {
    NSUInteger count = 0;
    for (NSString *bundleID in self.selectedBundleIDs) {
        count += [self ruleCountForBundle:bundleID];
    }
    return count;
}

/// 按列表展示顺序输出已选 bundleID，保证导出顺序稳定、文件名可预期。
- (NSArray<NSString *> *)orderedSelectedBundleIDs {
    NSMutableArray<NSString *> *ordered = [NSMutableArray array];
    for (FLEXingRuleExportAppGroup *group in self.groups) {
        if ([self.selectedBundleIDs containsObject:group.bundleID]) {
            [ordered addObject:group.bundleID];
        }
    }
    return ordered;
}

- (void)refreshState {
    NSUInteger count = 0;
    if (self.exportAll) {
        count = self.allRules.count;
    } else {
        count = [self selectedRuleCount];
    }
    self.navigationItem.rightBarButtonItem.enabled = (count > 0);

    if (self.exportAll) {
        self.navigationItem.prompt = [NSString stringWithFormat:@"将导出全部 %lu 条规则",
                                      (unsigned long)self.allRules.count];
    } else if (count > 0) {
        self.navigationItem.prompt = [NSString stringWithFormat:@"将导出 %lu 个 App 的 %lu 条规则",
                                      (unsigned long)self.selectedBundleIDs.count,
                                      (unsigned long)count];
    } else {
        self.navigationItem.prompt = @"点选一个或多个 App 后即可导出";
    }
}

#pragma mark - Actions

- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)exportTapped {
    if (self.exportAll) {
        if (self.allRules.count == 0) return;
        if (self.onExport) self.onExport(nil, nil, (NSInteger)self.allRules.count, self.compressExport);
        return;
    }
    NSArray<NSString *> *bundleIDs = [self orderedSelectedBundleIDs];
    if (bundleIDs.count == 0) return;
    NSUInteger count = [self selectedRuleCount];
    if (count == 0) return;
    NSString *appName = bundleIDs.count == 1
        ? [self displayNameForBundle:bundleIDs.firstObject] : nil;
    if (self.onExport) self.onExport(bundleIDs, appName, (NSInteger)count, self.compressExport);
}

- (void)compressSwitchChanged:(UISwitch *)sender {
    self.compressExport = sender.isOn;
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    // 0 导出范围 / 1 导出选项 / 2 选择 App（「全部」时不需要 App 列表）。
    return self.exportAll ? 2 : 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 2;
    if (section == 1) return 1;
    return self.filteredGroups.count > 0 ? (NSInteger)self.filteredGroups.count : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"导出范围";
    if (section == 1) return @"导出选项";
    return @"选择 App（仅含已有本地规则的 App，可多选）";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return [NSString stringWithFormat:
                @"共 %lu 条本地规则，分布在 %lu 个 App。导出为紧凑 JSON 顶层规则数组（省略默认字段，导入端自动补齐，读回值不变），与「从文件导入规则」完全兼容，可原样导回。",
                (unsigned long)self.allRules.count, (unsigned long)self.groups.count];
    }
    if (section == 1) {
        return @"开启后输出 .json.gz：规则字段与说明文字重复度高，体积通常只有原来的 1/10 左右；Flex 导入时按文件头自动解压，其它工具需先解压再读。";
    }
    return @"点选一个或多个 App 即可导出它们的规则合集；只选一个时文件名会带上 App 名称，多选时带上数量。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"RuleExportCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"RuleExportCell"];
    }
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.text = nil;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"全部本地规则";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"共 %lu 条规则 · %lu 个 App（默认）",
                                         (unsigned long)self.allRules.count, (unsigned long)self.groups.count];
            cell.accessoryType = self.exportAll ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        } else {
            cell.textLabel.text = @"仅指定 App";
            cell.detailTextLabel.text = @"勾选一个或多个 App，导出它们的规则合集";
            cell.accessoryType = self.exportAll ? UITableViewCellAccessoryNone : UITableViewCellAccessoryCheckmark;
        }
        return cell;
    }

    if (indexPath.section == 1) {
        cell.textLabel.text = @"gzip 压缩（.json.gz）";
        cell.detailTextLabel.text = @"体积约 1/10 · Flex 导入自动解压";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *toggle = [[UISwitch alloc] init];
        toggle.on = self.compressExport;
        [toggle addTarget:self action:@selector(compressSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        return cell;
    }

    if (self.filteredGroups.count == 0) {
        cell.textLabel.text = [FLEXingPathSearch isEmptyQuery:self.query] ? @"暂无带规则的 App" : @"没有匹配的 App";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }

    FLEXingRuleExportAppGroup *group = self.filteredGroups[(NSUInteger)indexPath.row];
    cell.textLabel.text = group.displayName;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu 条规则 · %@",
                                 (unsigned long)group.ruleCount,
                                 group.bundleID.length > 0 ? group.bundleID : @"未填写 Bundle ID"];
    BOOL selected = !self.exportAll &&
                    [self.selectedBundleIDs containsObject:group.bundleID];
    cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0) {
        BOOL exportAll = (indexPath.row == 0);
        if (exportAll != self.exportAll) [self setExportAllMode:exportAll];
        return;
    }
    if (indexPath.section == 1) return;

    if (self.filteredGroups.count == 0) return;
    FLEXingRuleExportAppGroup *group = self.filteredGroups[(NSUInteger)indexPath.row];
    // 多选：点一下勾选，再点一下取消。
    if ([self.selectedBundleIDs containsObject:group.bundleID]) {
        [self.selectedBundleIDs removeObject:group.bundleID];
    } else {
        [self.selectedBundleIDs addObject:group.bundleID];
    }
    [self.tableView reloadData];
    [self refreshState];
}

@end
