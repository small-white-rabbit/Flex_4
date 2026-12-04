//
//  FLEXingGlobalAdScoutController.m
//  FlexPatch — 全局广告探索
//

#import "FLEXingGlobalAdScoutController.h"
#import "FLEXingElementPriors.h"
#import "FLEXingAdSDKPresets.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingRuleModel.h"
#import "FLEXingRuleStore.h"
#import "FLEXingRuleInstaller.h"
#import "FLEXingViewEngine.h"
#import <objc/runtime.h>

/// 判断已有规则是否与新建规则同动作同参数（用于避免重复生成）。
static BOOL FLEXingRuleMatchesSuggestion(FLEXingRule *existing, FLEXingRule *rule) {
    if (!existing || !rule) return NO;
    if (existing.action != rule.action) return NO;
    if (existing.valueType != rule.valueType) return NO;
    if (existing.argumentIndex != rule.argumentIndex) return NO;
    NSString *a = existing.value ?: @"";
    NSString *b = rule.value ?: @"";
    return [a isEqualToString:b];
}

@interface FLEXingGlobalAdGroup : NSObject
@property (nonatomic, copy) NSString *className;
@property (nonatomic, copy, nullable) NSString *sdkName;
/// 强引用：清扫需要立即操作这些视图，页面关闭前不让它们被回收。
@property (nonatomic, strong) NSMutableArray<UIView *> *views;
@end

@implementation FLEXingGlobalAdGroup
- (instancetype)init {
    self = [super init];
    if (self) {
        _views = [NSMutableArray array];
    }
    return self;
}
@end

/// 全局方法/数据控制点：按类聚合的建议。
@interface FLEXingGlobalAdMethodGroup : NSObject
@property (nonatomic, copy) NSString *className;
@property (nonatomic) FLEXingAdControlRole role;
@property (nonatomic) NSInteger authority;
@property (nonatomic, strong) NSMutableArray<FLEXingAdControlSuggestion *> *suggestions;
@end

@implementation FLEXingGlobalAdMethodGroup
- (instancetype)init {
    self = [super init];
    if (self) {
        _suggestions = [NSMutableArray array];
    }
    return self;
}
@end

@interface FLEXingGlobalAdScoutController ()
@property (nonatomic, copy) NSArray<FLEXingGlobalAdGroup *> *groups;
/// 全局方法/数据控制点（来自运行时类扫描，权限高于普通视图）。
@property (nonatomic, copy) NSArray<FLEXingGlobalAdMethodGroup *> *methodGroups;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic) NSInteger scannedViewCount;
@property (nonatomic) NSInteger scannedClassCount;
@property (nonatomic) BOOL allSelected;
@property (nonatomic) BOOL didShowEmptyAlert;
@property (nonatomic, strong) UIBarButtonItem *cleanItem;
@property (nonatomic, strong) UIBarButtonItem *selectAllItem;
@end

@implementation FLEXingGlobalAdScoutController

+ (instancetype)scoutController {
    FLEXingGlobalAdScoutController *controller = [[self alloc] initWithStyle:UITableViewStyleInsetGrouped];
    [controller _scanAllWindows];
    return controller;
}

#pragma mark - 全局扫描

/// FLEX 自身与系统公共组件不参与分析，避免把调试工具或单元格当成广告。
static BOOL FLEXingScoutClassExcluded(NSString *className) {
    if (className.length == 0) return YES;
    if ([className hasPrefix:@"FLEX"] || [className hasPrefix:@"FHS"] ||
        [className hasPrefix:@"FlexPatch"]) {
        return YES;
    }
    if ([className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"] ||
        [className hasPrefix:@"WK"] || [className hasPrefix:@"NS"]) {
        return YES;
    }
    return NO;
}

- (void)_scanAllWindows {
    self.bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";

    NSMutableDictionary<NSString *, FLEXingGlobalAdGroup *> *byClass =
        [NSMutableDictionary dictionary];
    NSHashTable<UIView *> *seen = [NSHashTable hashTableWithOptions:
        NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality];
    NSMutableArray<UIView *> *stack = [NSMutableArray array];

    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        if ([NSStringFromClass(window.class) hasPrefix:@"FLEX"]) continue;
        [stack addObject:window];
    }

    NSInteger visited = 0;
    const NSInteger maxVisited = 40000;
    while (stack.count > 0 && visited < maxVisited) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if ([seen containsObject:view]) continue;
        [seen addObject:view];
        visited++;

        NSString *className = NSStringFromClass(view.class);
        if (!FLEXingScoutClassExcluded(className) && !view.hidden &&
            ![FLEXingElementPriors isProtectedView:view]) {
            BOOL suspicious = [FLEXingElementPriors isSuspiciousClassName:className];
            NSString *sdkName = [FLEXingAdSDKPresets sdkNameForClassName:className];
            if (suspicious || sdkName.length > 0) {
                FLEXingGlobalAdGroup *group = byClass[className];
                if (!group) {
                    group = [FLEXingGlobalAdGroup new];
                    group.className = className;
                    group.sdkName = sdkName;
                    byClass[className] = group;
                }
                [group.views addObject:view];
            }
        }

        for (UIView *subview in view.subviews) {
            [stack addObject:subview];
        }
    }

    self.scannedViewCount = visited;
    self.groups = [byClass.allValues sortedArrayUsingComparator:
        ^NSComparisonResult(FLEXingGlobalAdGroup *a, FLEXingGlobalAdGroup *b) {
            if (a.views.count != b.views.count) {
                return a.views.count > b.views.count ? NSOrderedAscending : NSOrderedDescending;
            }
            return [a.className compare:b.className];
        }];

    // ── 全局方法 / 数据控制点：从运行时类表里找出更高权限的广告控制类 ──────
    NSArray<FLEXingAdControlSuggestion *> *suggestions =
        [FLEXingAdControlHeuristics scanGlobalControlSuggestionsWithLimit:60];
    NSMutableDictionary<NSString *, FLEXingGlobalAdMethodGroup *> *groupByClass =
        [NSMutableDictionary dictionary];
    for (FLEXingAdControlSuggestion *suggestion in suggestions) {
        FLEXingGlobalAdMethodGroup *group = groupByClass[suggestion.className];
        if (!group) {
            group = [FLEXingGlobalAdMethodGroup new];
            group.className = suggestion.className;
            group.role = suggestion.role;
            group.authority = suggestion.authority;
            groupByClass[suggestion.className] = group;
        }
        [group.suggestions addObject:suggestion];
    }
    self.scannedClassCount = groupByClass.count;
    self.methodGroups = [groupByClass.allValues sortedArrayUsingComparator:
        ^NSComparisonResult(FLEXingGlobalAdMethodGroup *a, FLEXingGlobalAdMethodGroup *b) {
            if (a.authority != b.authority) {
                return a.authority > b.authority ? NSOrderedAscending : NSOrderedDescending;
            }
            return [a.className compare:b.className];
        }];
}

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"全局广告探索";
    self.tableView.rowHeight = 56;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    [self.tableView setEditing:YES animated:NO];

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                             target:self action:@selector(_closeTapped)];
    self.selectAllItem = [[UIBarButtonItem alloc]
        initWithTitle:@"全选" style:UIBarButtonItemStylePlain
               target:self action:@selector(_toggleSelectAll)];
    self.navigationItem.rightBarButtonItem = self.selectAllItem;

    self.cleanItem = [[UIBarButtonItem alloc]
        initWithTitle:@"清扫选中" style:UIBarButtonItemStyleDone
               target:self action:@selector(_cleanSelected)];
    UIBarButtonItem *space = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    self.toolbarItems = @[space, self.cleanItem, space];
    [self.navigationController setToolbarHidden:NO animated:NO];

    // 默认勾选：视图控制点 + 数据层/页面级控制点。
    // SDK 管理器拦截权限最高、风险也最高，默认不勾选，需用户手动开启。
    for (NSIndexPath *indexPath in [self _allIndexPaths]) {
        BOOL select = YES;
        if ([self _isMethodSection:indexPath.section]) {
            FLEXingGlobalAdMethodGroup *group = self.methodGroups[indexPath.row];
            // 只默认勾选数据层/页面级；容器级与 SDK 管理器交给用户手动确认。
            select = (group.role == FLEXingAdControlRoleDataModel ||
                      group.role == FLEXingAdControlRolePage);
        }
        if (select) {
            [self.tableView selectRowAtIndexPath:indexPath
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
        }
    }
    self.allSelected = NO;
    [self _updateCleanButton];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.groups.count == 0 && self.methodGroups.count == 0 && !self.didShowEmptyAlert) {
        self.didShowEmptyAlert = YES;
        [self _showAlertWithTitle:@"未发现广告视图"
                          message:[NSString stringWithFormat:
                              @"已扫描 %ld 个视图，未命中广告类名或广告 SDK 特征。\n"
                              @"可先让广告出现在屏幕上，再重新打开本页扫描。",
                              (long)self.scannedViewCount]
                           onClose:NO];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setToolbarHidden:NO animated:animated];
}

- (BOOL)_isMethodSection:(NSInteger)section {
    return section == 1 && self.methodGroups.count > 0;
}

- (NSArray<NSIndexPath *> *)_allIndexPaths {
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
    for (NSInteger row = 0; row < (NSInteger)self.groups.count; row++) {
        [paths addObject:[NSIndexPath indexPathForRow:row inSection:0]];
    }
    if (self.methodGroups.count > 0) {
        for (NSInteger row = 0; row < (NSInteger)self.methodGroups.count; row++) {
            [paths addObject:[NSIndexPath indexPathForRow:row inSection:1]];
        }
    }
    return paths;
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.methodGroups.count > 0 ? 2 : 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self _isMethodSection:section] ? self.methodGroups.count : self.groups.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if ([self _isMethodSection:section]) {
        return [NSString stringWithFormat:
            @"全局方法 / 数据控制点（权限更高，默认不勾选）· %lu 类 · 扫描 %ld 个广告类",
            (unsigned long)self.methodGroups.count, (long)self.scannedClassCount];
    }
    NSInteger total = 0;
    for (FLEXingGlobalAdGroup *group in self.groups) total += group.views.count;
    return [NSString stringWithFormat:@"视图控制点 · 扫描 %ld 个视图 · %lu 类 / %ld 个",
            (long)self.scannedViewCount, (unsigned long)self.groups.count, (long)total];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"FLEXingGlobalAdScoutCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:reuse];
        cell.detailTextLabel.numberOfLines = 2;
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
    }
    cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];

    if ([self _isMethodSection:indexPath.section]) {
        FLEXingGlobalAdMethodGroup *group = self.methodGroups[indexPath.row];
        cell.textLabel.text = group.className;
        NSMutableArray<NSString *> *selectors = [NSMutableArray array];
        for (FLEXingAdControlSuggestion *suggestion in group.suggestions) {
            [selectors addObject:[NSString stringWithFormat:@"%@%@",
                                  suggestion.isClassMethod ? @"+" : @"-", suggestion.selector]];
        }
        NSString *scope = [FLEXingAdControlHeuristics scopeTextForRole:group.role];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 权威 %ld · %@\n%@",
                                     [FLEXingAdControlHeuristics roleDisplayName:group.role],
                                     (long)group.authority, scope,
                                     [selectors componentsJoinedByString:@" / "]];
        cell.detailTextLabel.textColor = group.role == FLEXingAdControlRoleManager
            ? [UIColor systemRedColor] : [UIColor secondaryLabelColor];
    } else {
        FLEXingGlobalAdGroup *group = self.groups[indexPath.row];
        cell.textLabel.text = group.className;
        NSString *source = group.sdkName.length > 0
            ? [NSString stringWithFormat:@"广告 SDK：%@", group.sdkName]
            : @"类名广告特征命中";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu 个视图 · %@",
                                     (unsigned long)group.views.count, source];
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [self _updateCleanButton];
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    [self _updateCleanButton];
}

#pragma mark - Actions

- (void)_closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)_toggleSelectAll {
    self.allSelected = !self.allSelected;
    [self.tableView beginUpdates];
    for (NSIndexPath *indexPath in [self _allIndexPaths]) {
        if (self.allSelected) {
            [self.tableView selectRowAtIndexPath:indexPath
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
        } else {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    }
    [self.tableView endUpdates];
    self.selectAllItem.title = self.allSelected ? @"取消全选" : @"全选";
    [self _updateCleanButton];
}

- (void)_updateCleanButton {
    NSUInteger count = self.tableView.indexPathsForSelectedRows.count;
    self.cleanItem.enabled = count > 0;
    self.cleanItem.title = count > 0
        ? [NSString stringWithFormat:@"清扫选中（%lu）", (unsigned long)count]
        : @"清扫选中";
}

- (void)_cleanSelected {
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows;
    if (selected.count == 0) {
        [self _showAlertWithTitle:@"未选择"
                          message:@"请先勾选要清扫的广告类或控制点。"
                          onClose:NO];
        return;
    }

    NSMutableArray<FLEXingGlobalAdGroup *> *viewGroups = [NSMutableArray array];
    NSMutableArray<FLEXingGlobalAdMethodGroup *> *methodGroups = [NSMutableArray array];
    NSInteger viewCount = 0;
    NSInteger methodCount = 0;
    for (NSIndexPath *indexPath in selected) {
        if ([self _isMethodSection:indexPath.section]) {
            FLEXingGlobalAdMethodGroup *group = self.methodGroups[indexPath.row];
            [methodGroups addObject:group];
            methodCount += group.suggestions.count;
        } else {
            FLEXingGlobalAdGroup *group = self.groups[indexPath.row];
            [viewGroups addObject:group];
            viewCount += group.views.count;
        }
    }

    __weak typeof(self) weakSelf = self;
    UIAlertController *confirm = [UIAlertController
        alertControllerWithTitle:@"确认全局清扫"
                         message:[NSString stringWithFormat:
                             @"将隐藏 %ld 个广告视图，并为 %lu 个类生成 %ld 条持久规则。\n"
                             @"高权限的 SDK 管理器规则可能影响广告以外的逻辑，建议先少量启用验证。",
                             (long)viewCount, (unsigned long)(viewGroups.count + methodGroups.count),
                             (long)methodCount]
                  preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"清扫" style:UIAlertActionStyleDestructive
                                              handler:^(UIAlertAction *action) {
        [weakSelf _applyViewGroups:viewGroups methodGroups:methodGroups];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)_applyViewGroups:(NSArray<FLEXingGlobalAdGroup *> *)groups
            methodGroups:(NSArray<FLEXingGlobalAdMethodGroup *> *)methodGroups {
    NSString *bundleID = self.bundleID ?: @"";
    NSArray<FLEXingRule *> *existingRules =
        [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID];

    NSMutableArray<FLEXingRule *> *rulesToSave = [NSMutableArray array];
    NSMutableSet<NSString *> *seenKeys = [NSMutableSet set];
    NSInteger hiddenCount = 0;

    // ── 1) 视图类：立即隐藏 + 类级持久隐藏 ─────────────────────────────────
    for (FLEXingGlobalAdGroup *group in groups) {
        for (UIView *view in group.views) {
            if (!view) continue;
            if (!view.hidden) {
                view.hidden = YES;
                hiddenCount++;
            }
            if (view.alpha != 0.0) view.alpha = 0.0;
            if (view.userInteractionEnabled) view.userInteractionEnabled = NO;
            // 光隐藏仍会被 Auto Layout 预留高度，必须同时回收占位。
            [FLEXingViewEngine collapseSpaceForView:view];
        }

        FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:bundleID];
        rule.layer = FLEXingRuleLayerL2;
        rule.className = group.className;
        rule.selector = @"layoutSubviews";
        rule.action = FLEXingRuleActionPersistentHidden;
        rule.preciseTargeting = NO;
        rule.enabled = YES;
        rule.name = [NSString stringWithFormat:@"全局广告清扫 · %@", group.className];

        NSString *key = [rule deduplicationKey];
        if (key.length == 0 || [seenKeys containsObject:key]) continue;
        [seenKeys addObject:key];

        FLEXingRule *existing = nil;
        for (FLEXingRule *candidate in existingRules) {
            if ([[candidate deduplicationKey] isEqualToString:key]) {
                existing = candidate;
                break;
            }
        }
        if (existing) {
            if (existing.enabled && existing.action == FLEXingRuleActionPersistentHidden) {
                continue;
            }
            rule.ruleUUID = existing.ruleUUID;
        }
        [rulesToSave addObject:rule];
    }

    // ── 2) 方法/数据类：按学习到的选择器生成 L1 规则 ───────────────────────
    for (FLEXingGlobalAdMethodGroup *group in methodGroups) {
        for (FLEXingAdControlSuggestion *suggestion in group.suggestions) {
            FLEXingRule *rule = [FLEXingAdControlHeuristics draftRuleFromSuggestion:suggestion
                                                                           bundleID:bundleID];
            if (!rule) continue;
            rule.enabled = YES;

            NSString *key = [rule deduplicationKey];
            if (key.length == 0 || [seenKeys containsObject:key]) continue;
            [seenKeys addObject:key];

            FLEXingRule *existing = nil;
            for (FLEXingRule *candidate in existingRules) {
                if ([[candidate deduplicationKey] isEqualToString:key]) {
                    existing = candidate;
                    break;
                }
            }
            if (existing) {
                // 已有同目标同动作的启用规则就不再重复生成。
                if (existing.enabled && FLEXingRuleMatchesSuggestion(existing, rule)) {
                    continue;
                }
                rule.ruleUUID = existing.ruleUUID;
            }
            [rulesToSave addObject:rule];
        }
    }

    BOOL saved = YES;
    if (rulesToSave.count > 0) {
        NSError *error = nil;
        saved = [[FLEXingRuleStore sharedStore] saveLocalRulesMerged:rulesToSave error:&error];
    }
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];

    NSString *message = saved
        ? [NSString stringWithFormat:
            @"已清扫 %ld 个视图，生成/更新 %lu 条持久规则。\n"
            @"数据层规则最稳定；SDK 管理器规则若导致异常，可在规则列表里单独停用。",
            (long)hiddenCount, (unsigned long)rulesToSave.count]
        : @"视图已临时隐藏，但规则保存失败，重启后可能恢复。请检查存储权限。";
    [self _showAlertWithTitle:saved ? @"全局清扫完成" : @"保存失败"
                     message:message
                     onClose:YES];
}

#pragma mark - 提示

- (void)_showAlertWithTitle:(NSString *)title
                    message:(NSString *)message
                    onClose:(BOOL)close {
    // 从确认弹窗的 action 回调里立刻再弹一个会与 dismiss 动画冲突，等一轮再展示。
    if (self.presentedViewController && !self.presentedViewController.isBeingDismissed) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf _showAlertWithTitle:title message:message onClose:close];
        });
        return;
    }

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    if (close) {
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [weakSelf dismissViewControllerAnimated:YES completion:nil];
        }]];
    } else {
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    }
    [self presentViewController:alert animated:YES completion:nil];
}

@end