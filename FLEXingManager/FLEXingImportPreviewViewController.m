//
//  FLEXingImportPreviewViewController.m
//  FLEXingManager
//

#import "FLEXingImportPreviewViewController.h"
#import "FLEXingDesignSystem.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Shared/FLEXingUIStyle.h"
#import "../Shared/FLEXingNoticePanel.h"

static NSString * const FLEXingImportPreviewCellIdentifier = @"FLEXingImportPreviewCell";

@interface FLEXingImportPreviewViewController ()

@property (nonatomic, copy) NSArray<FLEXingRule *> *rules;
@property (nonatomic, copy) NSString *sourceName;
@property (nonatomic, assign) NSUInteger skippedCount;
@property (nonatomic, copy) NSArray<FLEXingRule *> *existingRules;
@property (nonatomic, copy) NSArray<NSNumber *> *conflictIndexes;
@property (nonatomic, strong) NSMutableIndexSet *selectedIndexes;
@property (nonatomic, strong) UIBarButtonItem *importItem;
@property (nonatomic, strong) UIBarButtonItem *selectAllItem;

@end

@implementation FLEXingImportPreviewViewController

- (instancetype)initWithRules:(NSArray<FLEXingRule *> *)rules
                   sourceName:(NSString *)sourceName
                 skippedCount:(NSUInteger)skippedCount {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _rules = [rules copy];
        _sourceName = [sourceName copy];
        _skippedCount = skippedCount;
        _selectedIndexes = [NSMutableIndexSet indexSetWithIndexesInRange:NSMakeRange(0, rules.count)];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"导入预览";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.estimatedRowHeight = 62.0;

    self.existingRules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
    self.conflictIndexes = [self buildConflictIndexes];

    self.importItem = [[UIBarButtonItem alloc] initWithTitle:@"导入"
                                                       style:UIBarButtonItemStyleDone
                                                      target:self
                                                      action:@selector(importTapped)];
    self.navigationItem.rightBarButtonItem = self.importItem;

    self.selectAllItem = [[UIBarButtonItem alloc] initWithTitle:@"取消全选"
                                                          style:UIBarButtonItemStylePlain
                                                         target:self
                                                         action:@selector(toggleSelectAll)];
    self.navigationItem.leftBarButtonItem = self.selectAllItem;

    [self updateActionItems];
    // 与注入侧 FLEX 面板保持同一套字体/颜色（全选 / 导入）。
    FLEXingApplyUniformAppearance(self);
}

- (NSArray<NSNumber *> *)buildConflictIndexes {
    NSMutableArray<NSNumber *> *indexes = [NSMutableArray arrayWithCapacity:self.rules.count];
    for (FLEXingRule *rule in self.rules) {
        NSInteger existingIndex = FLEXingIndexOfMatchingRule(rule, self.existingRules);
        [indexes addObject:@(existingIndex)];
    }
    return indexes;
}

- (NSUInteger)conflictCount {
    NSUInteger count = 0;
    for (NSNumber *value in self.conflictIndexes) {
        if (value.integerValue >= 0) count += 1;
    }
    return count;
}

- (NSArray<FLEXingRule *> *)selectedRules {
    NSMutableArray<FLEXingRule *> *selected = [NSMutableArray arrayWithCapacity:self.selectedIndexes.count];
    [self.selectedIndexes enumerateIndexesUsingBlock:^(NSUInteger index, BOOL *stop) {
        if (index < self.rules.count) [selected addObject:self.rules[index]];
    }];
    return selected;
}

- (void)updateActionItems {
    NSUInteger selected = self.selectedIndexes.count;
    self.importItem.title = selected > 0
        ? [NSString stringWithFormat:@"导入（%lu）", (unsigned long)selected]
        : @"导入";
    self.importItem.enabled = selected > 0;
    self.selectAllItem.title = selected == self.rules.count ? @"取消全选" : @"全选";
}

- (void)toggleSelectAll {
    if (self.selectedIndexes.count == self.rules.count) {
        [self.selectedIndexes removeAllIndexes];
    } else {
        self.selectedIndexes = [NSMutableIndexSet indexSetWithIndexesInRange:NSMakeRange(0, self.rules.count)];
    }
    [self.tableView reloadData];
    [self updateActionItems];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.rules.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @"待导入规则";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"来源：%@", self.sourceName]];
    [lines addObject:[NSString stringWithFormat:@"共 %lu 条，已选 %lu 条；%lu 条会覆盖现有规则。",
                      (unsigned long)self.rules.count,
                      (unsigned long)self.selectedIndexes.count,
                      (unsigned long)[self conflictCount]]];
    if (self.skippedCount > 0) {
        [lines addObject:[NSString stringWithFormat:@"另有 %lu 条无效规则已自动跳过。", (unsigned long)self.skippedCount]];
    }
    [lines addObject:@"取消勾选可跳过单条规则；同 UUID 或同目标会覆盖原规则，不会产生重复条目。"];
    return [lines componentsJoinedByString:@"\n"];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:FLEXingImportPreviewCellIdentifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:FLEXingImportPreviewCellIdentifier];
    }
    FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];
    BOOL selected = [self.selectedIndexes containsIndex:(NSUInteger)indexPath.row];
    NSInteger conflictIndex = [self.conflictIndexes[(NSUInteger)indexPath.row] integerValue];
    BOOL conflict = conflictIndex >= 0;

    NSString *fallbackTitle = rule.className.length ? rule.className : rule.selector;
    cell.textLabel.text = rule.name.length ? rule.name : (fallbackTitle.length ? fallbackTitle : @"未命名规则");
    cell.textLabel.numberOfLines = 1;

    NSString *detail = [NSString stringWithFormat:@"%@ · %@ · %@",
                        rule.bundleIdentifier ?: @"—",
                        FLEXingRuleActionDisplayName(rule.action),
                        FLEXingRuleLayerShortName(rule.layer)];
    if (conflict) detail = [detail stringByAppendingString:@" · 将覆盖"];
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.textColor = conflict ? UIColor.systemOrangeColor : UIColor.secondaryLabelColor;

    cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSUInteger index = (NSUInteger)indexPath.row;
    if ([self.selectedIndexes containsIndex:index]) {
        [self.selectedIndexes removeIndex:index];
    } else {
        [self.selectedIndexes addIndex:index];
    }
    [tableView reloadData];
    [self updateActionItems];
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 副标题两行 + 大字号辅助功能下 62pt 不够，交给自适应行高。
    return UITableViewAutomaticDimension;
}

#pragma mark - Import

- (void)importTapped {
    NSArray<FLEXingRule *> *selected = [self selectedRules];
    if (selected.count == 0) return;

    NSMutableArray<FLEXingRule *> *merged =
        [[[FLEXingRuleStore sharedStore] allLocalRules] mutableCopy] ?: [NSMutableArray array];
    NSUInteger added = 0;
    NSUInteger updated = 0;

    for (FLEXingRule *rule in selected) {
        NSInteger existingIndex = FLEXingIndexOfMatchingRule(rule, merged);
        if (existingIndex >= 0) {
            FLEXingRule *existing = merged[(NSUInteger)existingIndex];
            // 同 UUID 或同目标视为更新：保留原 UUID、名称，以及本地的启停 / 置顶状态，
            // 避免导入把用户已经调好的开关和排序覆盖掉。
            rule.ruleUUID = existing.ruleUUID;
            if (rule.name.length == 0) rule.name = existing.name;
            rule.enabled = existing.enabled;
            rule.pinned = existing.pinned;
            merged[(NSUInteger)existingIndex] = rule;
            updated += 1;
        } else {
            [merged addObject:rule];
            added += 1;
        }
    }

    NSError *saveError = nil;
    if (![[FLEXingRuleStore sharedStore] saveLocalRules:merged error:&saveError]) {
        [self showAlert:@"导入失败" message:saveError.localizedDescription ?: @"规则文件写入失败。"];
        return;
    }

    NSString *skippedPart = self.skippedCount > 0
        ? [NSString stringWithFormat:@"，跳过 %lu 条", (unsigned long)self.skippedCount] : @"";
    // 补上「去哪儿看」：规则按 App 分组，测试台只显示当前选中 App 的规则，
    // 不写清楚用户会以为没导入成功。
    NSMutableOrderedSet<NSString *> *bundles = [NSMutableOrderedSet orderedSet];
    for (FLEXingRule *rule in selected) {
        if (rule.bundleIdentifier.length > 0) [bundles addObject:rule.bundleIdentifier];
    }
    NSString *wherePart = bundles.count > 0
        ? [NSString stringWithFormat:@"\n\n所在 App：%@\n测试台左右滑动切到该 App 即可看到（按导入原样保留启用状态）。",
           [bundles.array componentsJoinedByString:@"、"]]
        : @"";
    NSString *message = [NSString stringWithFormat:@"新增 %lu 条，覆盖 %lu 条%@。\n重新打开目标 App 后生效。%@",
                         (unsigned long)added, (unsigned long)updated, skippedPart, wherePart];

    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"导入完成", message, @"好", nil, NO, ^{
        [weakSelf.navigationController popViewControllerAnimated:YES];
    });
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    FLEXingShowNotice(title, message);
}

@end
