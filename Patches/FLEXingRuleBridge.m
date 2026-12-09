//
//  FLEXingRuleBridge.m
//  FlexPatch
//

#import "FLEXingRuleBridge.h"
#import <UIKit/UIKit.h>
#import "../Shared/FLEXingUIStyle.h"
#import "FLEXingRuleEditorController.h"
#import "FLEXingRuleInstaller.h"
#import "FLEXingRuleStore.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingViewEngine.h"
#import "FLEXingElementScorer.h"
#import "FLEXingOcclusionAnalyzer.h"
#import "FLEXingMethodAnalyzer.h"
#import "FLEXingAdSDKPresets.h"
#import "FLEXingNetworkAdBlocker.h"
#import "FLEXingSmartReport.h"
#import "FLEXingSmartCenterController.h"
#import "FLEXingGlobalClassPickerController.h"
#import "FLEXingGlobalAdScoutController.h"
#import "FLEXingAICaptureViewController.h"
#import "FLEXingAdDiagnostics.h"
#import "FLEXingRuleAudit.h"
#import <objc/runtime.h>
#import <objc/message.h>

/// present 完成后统一外观：传进来的是 UINavigationController 时，还要处理它的
/// topViewController（导航按钮挂在内容控制器上，不在导航控制器上）。
static void FLEXingApplyUniformAppearanceToPresented(UIViewController *vc) {
    if (!vc) return;
    FLEXingApplyUniformAppearance(vc);
    if ([vc isKindOfClass:[UINavigationController class]]) {
        FLEXingApplyUniformAppearance(((UINavigationController *)vc).topViewController);
    }
}

@class FLEXingChildViewItem;

@interface FLEXingRuleBridge ()
@property (nonatomic) BOOL entryRegistered;
- (void)_presentSafely:(UIViewController *)viewController onHost:(UIViewController *)host;
- (void)_presentQuickAddSheetForView:(UIView *)view host:(UIViewController *)host;
- (void)_presentChildPickerFromView:(UIView *)view host:(UIViewController *)host;
- (void)_collectChildViewsOfView:(UIView *)view
                           depth:(NSInteger)depth
                            into:(NSMutableArray *)items;
- (void)_applyElementScoresToItems:(NSMutableArray<FLEXingChildViewItem *> *)items root:(UIView *)root;
- (FLEXingRule *)_l3ReclaimRuleFromNode:(FLEXingOcclusionNode *)node bundleID:(NSString *)bundleID;
- (void)_commitQuickRulePair:(NSArray<FLEXingRule *> *)rules
                  sourceView:(UIView *)view
                 reclaimView:(UIView *)reclaimView
                        host:(UIViewController *)host;
- (void)_presentBatchActionSheetForViews:(NSArray<UIView *> *)views
                                rootView:(UIView *)root
                                    host:(UIViewController *)host;
- (void)_commitBatchRulesForViews:(NSArray<UIView *> *)views
                           action:(FLEXingRuleAction)action
                         rootView:(UIView *)root
                             host:(UIViewController *)host;
- (void)_presentSmartMethodPickerForView:(UIView *)view
                                    host:(UIViewController *)host;
- (void)_presentMethodCandidates:(NSArray<FLEXingMethodCandidate *> *)candidates
                         forView:(UIView *)view
                            host:(UIViewController *)host
                           title:(NSString *)title;
- (void)_commitMethodCandidates:(NSArray<FLEXingMethodCandidate *> *)candidates
                           host:(UIViewController *)host;
- (FLEXingRule *)draftL1RuleFromClass:(NSString *)className
                             selector:(NSString *)selector
                        isClassMethod:(BOOL)isClassMethod
                         typeEncoding:(NSString *)typeEncoding
                             bundleID:(NSString *)bundleID;
- (NSString *)_positionDescriptionForView:(UIView *)view;
- (NSString *)_autoCleanSelectorForView:(UIView *)view;
- (void)_presentAdSDKPresetsWithHost:(UIViewController *)host;
- (void)_commitAdSDKPresets:(NSArray<NSDictionary<NSString *, id> *> *)presets
                       host:(UIViewController *)host;
- (void)_saveWebAdRuleWithSelector:(NSString *)selector host:(UIViewController *)host;
- (void)_clearWebAdRulesWithHost:(UIViewController *)host;
@end

// ─── 内部子元素选择器 ────────────────────────────────────────────────────────
// 空容器、透明或不可交互的子视图在 FLEX 的选点手势里点不到（或总是选到外层），
// 这里允许先选中 UI 层，再沿视图树向下钻取到具体元素后加规则。

@interface FLEXingChildViewItem : NSObject
@property (nonatomic, weak) UIView *view;
@property (nonatomic) NSInteger depth;
/// 智能评分（0~100），仅用于排序与展示，不影响点击行为。
@property (nonatomic) CGFloat score;
@property (nonatomic, copy, nullable) NSString *scoreReason;
@property (nonatomic) BOOL protectedElement;
@end

@implementation FLEXingChildViewItem
@end

@interface FLEXingChildViewPickerController : UITableViewController
@property (nonatomic, copy) NSArray<FLEXingChildViewItem *> *items;
@property (nonatomic, copy) void (^onPick)(UIView *view);
/// 批量选择：一次回传多个视图，由 Bridge 统一生成"仅此一个"规则。
@property (nonatomic, copy) void (^onBatchPick)(NSArray<UIView *> *views);
/// 从当前分析对象直接切到 METHODS 分析。
@property (nonatomic, copy) void (^onRequestMethods)(void);
@property (nonatomic, strong) UIBarButtonItem *batchToggleItem;
@property (nonatomic, strong) UIBarButtonItem *methodsItem;
@property (nonatomic, strong) UIBarButtonItem *selectAllItem;
@property (nonatomic, strong) UIBarButtonItem *addSelectedItem;
/// 记录上一次"是否已全选"，避免拖选过程中反复改写工具栏按钮标题导致重排。
@property (nonatomic, assign) BOOL lastAllSelected;
@end

@implementation FLEXingChildViewPickerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"智能分析 · 关键元素";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                             target:self action:@selector(_cancel)];

    // 说明排序口径，避免用户以为列表被随机打乱。
    UILabel *header = [[UILabel alloc] init];
    header.text = @"按可疑度从高到低排序：分数越高越可能是广告 / 弹窗 / 无用元素；缩进表示真实层级。标注「同类×N」的条目按类名隐藏会连带其它同类，请用「仅此处」。";
    header.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    header.textColor = UIColor.secondaryLabelColor;
    header.numberOfLines = 0;

    CGFloat width = UIScreen.mainScreen.bounds.size.width - 40;
    CGSize textSize = [header sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)];
    header.frame = CGRectMake(20, 10, width, textSize.height);

    UIView *headerContainer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, UIScreen.mainScreen.bounds.size.width,
                                                                       textSize.height + 20)];
    [headerContainer addSubview:header];
    self.tableView.tableHeaderView = headerContainer;

    // ─── 批量选择 ────────────────────────────────────────────────────────────
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    self.tableView.allowsMultipleSelection = NO;
    self.batchToggleItem = [[UIBarButtonItem alloc] initWithTitle:@"批量"
                                                            style:UIBarButtonItemStylePlain
                                                           target:self
                                                           action:@selector(_toggleBatchMode)];
    self.batchToggleItem.enabled = (self.items.count > 0);
    self.methodsItem = [[UIBarButtonItem alloc] initWithTitle:@"METHODS"
                                                        style:UIBarButtonItemStylePlain
                                                       target:self
                                                       action:@selector(_showMethods)];
    self.navigationItem.rightBarButtonItems = @[self.methodsItem, self.batchToggleItem];

    // 使用导航控制器自带的工具栏：它固定在底部，不会随表格滚动。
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

    // 统一字体/颜色：这些按钮不再继承宿主 App 的 UIAppearance 设置。
    FLEXingApplyUniformAppearance(self);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 未进入批量模式时隐藏导航控制器自带工具栏。
    if (!self.tableView.editing) {
        [self.navigationController setToolbarHidden:YES animated:NO];
    }
    // navigationController 此刻才挂上，重新应用一次导航栏/工具栏的独立 appearance。
    FLEXingApplyUniformAppearance(self);
}

- (void)_cancel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

// 从 UI 分析直接切到 METHODS 分析：先关掉当前页，再由 Bridge 在 host 上弹出，
// 避免两层 modal 叠加导致无法 present。
- (void)_showMethods {
    void (^request)(void) = self.onRequestMethods;
    [self dismissViewControllerAnimated:YES completion:^{
        if (request) request();
    }];
}

// ─── 批量选择 ────────────────────────────────────────────────────────────────

- (void)_toggleBatchMode {
    BOOL entering = !self.tableView.editing;
    [self.tableView setEditing:entering animated:YES];

    // 退出编辑时清空勾选，避免下次进入带着旧选择。
    if (!entering) {
        for (NSIndexPath *indexPath in [self.tableView.indexPathsForSelectedRows copy]) {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    }

    self.batchToggleItem.title = entering ? @"取消" : @"批量";
    [self.navigationController setToolbarHidden:!entering animated:YES];
    self.title = entering ? @"批量选择" : @"智能分析 · 关键元素";
    if (entering) _lastAllSelected = NO;

    // 编辑态下不显示右侧箭头，交给系统勾选标记。
    [self.tableView reloadData];
    [self _updateBatchState];
}

- (NSInteger)_selectableCount {
    NSInteger count = 0;
    for (FLEXingChildViewItem *item in self.items) {
        if (item.view) count++;
    }
    return count;
}

// 拖选期间保持最轻量更新：只刷新「添加所选」按钮，避免导航栏/工具栏重排打断手势。
- (void)_updateBatchState {
    NSUInteger selectedCount = self.tableView.indexPathsForSelectedRows.count;
    self.addSelectedItem.enabled = (selectedCount > 0);
    self.addSelectedItem.title = selectedCount > 0
        ? [NSString stringWithFormat:@"添加所选（%lu）", (unsigned long)selectedCount]
        : @"添加所选";

    // 「全选 / 全不选」只在跨过边界时更新，不要每次选中变化都重写标题。
    BOOL allSelected = (selectedCount > 0 &&
                        selectedCount >= (NSUInteger)[self _selectableCount]);
    if (allSelected != _lastAllSelected) {
        _lastAllSelected = allSelected;
        self.selectAllItem.title = allSelected ? @"全不选" : @"全选";
    }
}

// iOS 13+ 原生两指拖选：与右上角「批量」按钮共用同一套多选状态。
- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    return (self.items.count > 0);
}

- (void)tableView:(UITableView *)tableView
didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    // 系统已把 tableView 置为 editing，这里只同步自定义 UI（标题、工具栏）。
    if (!self.tableView.editing) {
        [self.tableView setEditing:YES animated:NO];
    }
    self.batchToggleItem.title = @"取消";
    self.title = @"批量选择";
    _lastAllSelected = NO;
    // 不用动画：布局动画会打断正在进行的两指拖选手势。
    [self.navigationController setToolbarHidden:NO animated:NO];
    [self _updateBatchState];
}

- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)tableView {
    [self _updateBatchState];
}

- (void)_toggleSelectAll {
    if (!self.tableView.editing) return;

    if (self.tableView.indexPathsForSelectedRows.count >= (NSUInteger)[self _selectableCount]) {
        for (NSIndexPath *indexPath in [self.tableView.indexPathsForSelectedRows copy]) {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    } else {
        for (NSInteger row = 0; row < (NSInteger)self.items.count; row++) {
            if (!self.items[(NSUInteger)row].view) continue;
            [self.tableView selectRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:0]
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
        }
    }
    [self _updateBatchState];
}

- (void)_commitBatchSelection {
    NSArray<NSIndexPath *> *selectedRows = self.tableView.indexPathsForSelectedRows;
    if (selectedRows.count == 0) return;

    NSMutableArray<UIView *> *views = [NSMutableArray array];
    NSArray<NSIndexPath *> *sorted = [selectedRows sortedArrayUsingSelector:@selector(compare:)];
    for (NSIndexPath *indexPath in sorted) {
        if (indexPath.row >= (NSInteger)self.items.count) continue;
        UIView *view = self.items[(NSUInteger)indexPath.row].view;
        if (view) [views addObject:view];
    }
    if (views.count == 0) return;

    void (^onBatch)(NSArray<UIView *> *) = self.onBatchPick;
    [self dismissViewControllerAnimated:YES completion:^{
        if (onBatch) onBatch(views);
    }];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.items.count > 0 ? (NSInteger)self.items.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ChildViewCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"ChildViewCell"];
    }
    cell.indentationWidth = 12.0;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;

    if (self.items.count == 0) {
        cell.indentationLevel = 0;
        cell.textLabel.text = @"该视图没有可分析的下级元素";
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    FLEXingChildViewItem *item = self.items[(NSUInteger)indexPath.row];
    UIView *view = item.view;
    cell.indentationLevel = item.depth > 0 ? item.depth - 1 : 0;
    cell.accessoryType = self.tableView.editing
        ? UITableViewCellAccessoryNone
        : UITableViewCellAccessoryDisclosureIndicator;

    if (!view) {
        cell.textLabel.text = @"（已释放）";
        cell.detailTextLabel.text = @"视图已释放，无法再操作";
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    // 分数徽章：>=70 红 / 40~69 橙 / 其余灰；保护名单固定灰且分数已被钳制。
    NSString *badge = @"⚪";
    if (!item.protectedElement) {
        if (item.score >= 70) {
            badge = @"🔴";
        } else if (item.score >= 40) {
            badge = @"🟠";
        }
    }
    cell.textLabel.text = [NSString stringWithFormat:@"%@ %.0f · %@",
                           badge, item.score, NSStringFromClass(view.class)];

    NSMutableArray<NSString *> *flags = [NSMutableArray array];
    if (view.hidden) [flags addObject:@"hidden"];
    if (view.alpha < 0.01) [flags addObject:@"alpha=0"];
    if (!view.userInteractionEnabled) [flags addObject:@"不可交互"];

    // 同名并列元素是最容易误伤的：直接标注父级内有几个同类。
    NSInteger sameClassCount = 0;
    NSString *viewClass = NSStringFromClass(view.class);
    for (UIView *sibling in view.superview.subviews) {
        if ([NSStringFromClass(sibling.class) isEqualToString:viewClass]) sameClassCount++;
    }
    if (sameClassCount > 1) {
        [flags addObject:[NSString stringWithFormat:@"同类×%ld", (long)sameClassCount]];
    }

    NSString *position = [NSString stringWithFormat:@"第 %ld 层 · %.0f×%.0f · %@",
                          (long)item.depth,
                          CGRectGetWidth(view.bounds), CGRectGetHeight(view.bounds),
                          flags.count > 0 ? [flags componentsJoinedByString:@" / "] : @"可见"];

    NSMutableArray<NSString *> *prefixes = [NSMutableArray array];
    if (item.protectedElement && ![item.scoreReason isEqualToString:@"系统保护"]) {
        [prefixes addObject:@"系统保护"];
    }
    if (item.scoreReason.length > 0) [prefixes addObject:item.scoreReason];
    cell.detailTextLabel.text = prefixes.count > 0
        ? [NSString stringWithFormat:@"%@ · %@", [prefixes componentsJoinedByString:@" · "], position]
        : position;
    return cell;
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    // 已释放的视图没有可操作对象，编辑态下也不能被勾选。
    if (self.tableView.editing) {
        if (indexPath.row >= (NSInteger)self.items.count) return nil;
        if (!self.items[(NSUInteger)indexPath.row].view) return nil;
    }
    return indexPath;
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.editing) [self _updateBatchState];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    // 编辑态：交给系统勾选，只更新底部按钮状态。
    if (tableView.editing) {
        [self _updateBatchState];
        return;
    }

    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row >= (NSInteger)self.items.count) return;

    UIView *view = self.items[(NSUInteger)indexPath.row].view;
    if (!view) return;

    void (^onPick)(UIView *) = self.onPick;
    [self dismissViewControllerAnimated:YES completion:^{
        if (onPick) onPick(view);
    }];
}

@end

// ─── METHODS 智能分析选择器 ──────────────────────────────────────────────────
// 去广告/去占位空间很多时候不是改 UI 属性，而是改方法：-adHeight 返回 0、
// -dismissAd 不执行等。这里把选中视图类继承链上的方法按相关度排序并批量添加。

@interface FLEXingSmartMethodPickerController : UITableViewController
@property (nonatomic, copy) NSArray<FLEXingMethodCandidate *> *candidates;
@property (nonatomic, copy) void (^onConfirm)(NSArray<FLEXingMethodCandidate *> *selected);
/// 分析结果为空或想找更多方法时，打开 FLEX 原生完整方法列表。
@property (nonatomic, copy) void (^onRequestAllMethods)(void);
/// 列表标题（全局类分析用不同标题）
@property (nonatomic, copy, nullable) NSString *customTitle;
@property (nonatomic, strong) UIBarButtonItem *batchToggleItem;
@property (nonatomic, strong) UIBarButtonItem *allMethodsItem;
@property (nonatomic, strong) UIBarButtonItem *selectAllItem;
@property (nonatomic, strong) UIBarButtonItem *addSelectedItem;
/// 记录上一次"是否已全选"，避免拖选过程中反复改写工具栏按钮标题导致重排。
@property (nonatomic, assign) BOOL lastAllSelected;
@end

@implementation FLEXingSmartMethodPickerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.customTitle.length > 0 ? self.customTitle : @"智能分析 · METHODS";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                             target:self action:@selector(_cancel)];

    UILabel *header = [[UILabel alloc] init];
    NSString *base = @"按与广告 / 隐藏 / 占位空间的相关度排序。建议动作：返回值 0 去掉高度/占位；isAd 这类广告标记 getter 会建议返回 NO（条目不再被当成广告）；跳过调用关闭 hide/dismiss 类方法；修改参数用于 setHideRecommend: 这类开关 setter；过滤广告条目用于信息流数据数组（按 isAd/adType 识别）。";
    NSString *prefix = self.customTitle.length > 0
        ? [NSString stringWithFormat:
            @"共 %lu 条候选，与智能识别中心「方法候选」同源同序，前 8 条就是首页展示的那几条。\n\n",
            (unsigned long)self.candidates.count]
        : [NSString stringWithFormat:@"共 %lu 条候选，按相关度降序排列。\n\n",
            (unsigned long)self.candidates.count];
    header.text = [prefix stringByAppendingString:base];
    header.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    header.textColor = UIColor.secondaryLabelColor;
    header.numberOfLines = 0;

    CGFloat width = UIScreen.mainScreen.bounds.size.width - 40;
    CGSize textSize = [header sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)];
    header.frame = CGRectMake(20, 10, width, textSize.height);
    UIView *headerContainer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, UIScreen.mainScreen.bounds.size.width,
                                                                       textSize.height + 20)];
    [headerContainer addSubview:header];
    self.tableView.tableHeaderView = headerContainer;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    self.tableView.allowsMultipleSelection = NO;

    self.batchToggleItem = [[UIBarButtonItem alloc] initWithTitle:@"批量"
                                                            style:UIBarButtonItemStylePlain
                                                           target:self
                                                           action:@selector(_toggleBatchMode)];
    self.batchToggleItem.enabled = (self.candidates.count > 0);
    self.allMethodsItem = [[UIBarButtonItem alloc] initWithTitle:@"全部"
                                                           style:UIBarButtonItemStylePlain
                                                          target:self
                                                          action:@selector(_showAllMethods)];
    if (self.onRequestAllMethods) {
        self.navigationItem.rightBarButtonItems = @[self.allMethodsItem, self.batchToggleItem];
    } else {
        self.navigationItem.rightBarButtonItems = @[self.batchToggleItem];
    }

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
    FLEXingApplyUniformAppearance(self);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!self.tableView.editing) {
        [self.navigationController setToolbarHidden:YES animated:NO];
    }
    FLEXingApplyUniformAppearance(self);
}

- (void)_cancel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)_showAllMethods {
    void (^request)(void) = self.onRequestAllMethods;
    if (request) request();
}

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
    self.title = entering ? @"批量选择"
        : (self.customTitle.length > 0 ? self.customTitle : @"智能分析 · METHODS");
    if (entering) _lastAllSelected = NO;
    [self.tableView reloadData];
    [self _updateBatchState];
}

// 拖选期间保持最轻量更新：只刷新「添加所选」按钮，避免导航栏/工具栏重排打断手势。
- (void)_updateBatchState {
    NSUInteger selectedCount = self.tableView.indexPathsForSelectedRows.count;
    self.addSelectedItem.enabled = (selectedCount > 0);
    self.addSelectedItem.title = selectedCount > 0
        ? [NSString stringWithFormat:@"添加所选（%lu）", (unsigned long)selectedCount]
        : @"添加所选";

    BOOL allSelected = (selectedCount > 0 &&
                        selectedCount >= (NSUInteger)self.candidates.count);
    if (allSelected != _lastAllSelected) {
        _lastAllSelected = allSelected;
        self.selectAllItem.title = allSelected ? @"全不选" : @"全选";
    }
}

// iOS 13+ 原生两指拖选：与右上角「批量」按钮共用同一套多选状态。
- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    return (self.candidates.count > 0);
}

- (void)tableView:(UITableView *)tableView
didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if (!self.tableView.editing) {
        [self.tableView setEditing:YES animated:NO];
    }
    self.batchToggleItem.title = @"取消";
    self.title = @"批量选择";
    _lastAllSelected = NO;
    // 不用动画：布局动画会打断正在进行的两指拖选手势。
    [self.navigationController setToolbarHidden:NO animated:NO];
    [self _updateBatchState];
}

- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)tableView {
    [self _updateBatchState];
}

- (void)_toggleSelectAll {
    if (!self.tableView.editing) return;
    if (self.tableView.indexPathsForSelectedRows.count >= (NSUInteger)self.candidates.count) {
        for (NSIndexPath *indexPath in [self.tableView.indexPathsForSelectedRows copy]) {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    } else {
        for (NSInteger row = 0; row < (NSInteger)self.candidates.count; row++) {
            [self.tableView selectRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:0]
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
        }
    }
    [self _updateBatchState];
}

- (void)_commitBatchSelection {
    NSArray<NSIndexPath *> *selectedRows = self.tableView.indexPathsForSelectedRows;
    if (selectedRows.count == 0) return;

    NSMutableArray<FLEXingMethodCandidate *> *selected = [NSMutableArray array];
    NSArray<NSIndexPath *> *sorted = [selectedRows sortedArrayUsingSelector:@selector(compare:)];
    for (NSIndexPath *indexPath in sorted) {
        if (indexPath.row >= (NSInteger)self.candidates.count) continue;
        [selected addObject:self.candidates[(NSUInteger)indexPath.row]];
    }
    if (selected.count == 0) return;

    void (^onConfirm)(NSArray<FLEXingMethodCandidate *> *) = self.onConfirm;
    [self dismissViewControllerAnimated:YES completion:^{
        if (onConfirm) onConfirm(selected);
    }];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.candidates.count > 0 ? (NSInteger)self.candidates.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"SmartMethodCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"SmartMethodCell"];
    }
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    cell.accessoryType = self.tableView.editing
        ? UITableViewCellAccessoryNone
        : UITableViewCellAccessoryDisclosureIndicator;

    if (self.candidates.count == 0) {
        cell.textLabel.text = @"没有明显相关的方法";
        cell.detailTextLabel.text = self.onRequestAllMethods
            ? @"点此打开 FLEX 完整方法列表手动查找"
            : @"可以换一个页面再分析，或在 FLEX 中手动查找";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    FLEXingMethodCandidate *candidate = self.candidates[(NSUInteger)indexPath.row];
    NSString *badge = @"⚪";
    if (candidate.score >= 70) {
        badge = @"🔴";
    } else if (candidate.score >= 40) {
        badge = @"🟠";
    }
    cell.textLabel.text = [NSString stringWithFormat:@"%@ %.0f · %@%@",
                           badge, candidate.score,
                           candidate.isClassMethod ? @"+" : @"-", candidate.selector];

    NSString *suggestion;
    if (candidate.suggestedAction == FLEXingRuleActionReturnValue) {
        // BOOL 的「返回 0」语义就是 NO：isAd 之类的标记 getter 靠它取消识别。
        suggestion = [candidate.returnTypeName isEqualToString:@"BOOL"]
            ? @"建议：返回值 NO" : @"建议：返回值 0";
    } else if (candidate.suggestedAction == FLEXingRuleActionSetArgument) {
        suggestion = [NSString stringWithFormat:@"建议：强制参数 = %@",
                      [candidate.suggestedValue isEqualToString:@"1"] ? @"YES" : @"NO"];
    } else if (candidate.suggestedAction == FLEXingRuleActionFilterAdItems) {
        suggestion = @"建议：过滤广告条目";
    } else {
        suggestion = @"建议：跳过调用";
    }
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@",
                                 suggestion, candidate.reasonText, candidate.ownerClassName];
    return cell;
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.candidates.count == 0) return nil;
    return indexPath;
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.editing) [self _updateBatchState];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.candidates.count == 0) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        [self _showAllMethods];
        return;
    }
    if (tableView.editing) {
        [self _updateBatchState];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row >= (NSInteger)self.candidates.count) return;

    FLEXingMethodCandidate *candidate = self.candidates[(NSUInteger)indexPath.row];

    // 单个方法允许用户改主意：建议是置 0 还是跳过调用。
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:candidate.selector
                         message:candidate.reasonText
                  preferredStyle:UIAlertControllerStyleActionSheet];

    void (^onConfirm)(NSArray<FLEXingMethodCandidate *> *) = self.onConfirm;
    __weak typeof(self) weakSelf = self;
    BOOL boolReturn = [candidate.returnTypeName isEqualToString:@"BOOL"];

    if (candidate.suggestedAction == FLEXingRuleActionFilterAdItems) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"过滤广告条目（推荐）"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf dismissViewControllerAnimated:YES completion:^{
                if (onConfirm) onConfirm(@[candidate]);
            }];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"清空整个列表（返回 nil，谨慎）"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            FLEXingMethodCandidate *skipCandidate = [strongSelf _copyCandidate:candidate
                                                                       action:FLEXingRuleActionSkip];
            [strongSelf dismissViewControllerAnimated:YES completion:^{
                if (onConfirm) onConfirm(@[skipCandidate]);
            }];
        }]];
    } else if (candidate.suggestedAction == FLEXingRuleActionSetArgument) {
        BOOL forceYes = [candidate.suggestedValue isEqualToString:@"1"];
        NSString *argumentTitle = [NSString stringWithFormat:@"把参数改为 %@（按建议）",
                                   forceYes ? @"YES" : @"NO"];
        [sheet addAction:[UIAlertAction actionWithTitle:argumentTitle
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf dismissViewControllerAnimated:YES completion:^{
                if (onConfirm) onConfirm(@[candidate]);
            }];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"跳过调用（不执行）"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            FLEXingMethodCandidate *skipCandidate = [strongSelf _copyCandidate:candidate
                                                                       action:FLEXingRuleActionSkip];
            [strongSelf dismissViewControllerAnimated:YES completion:^{
                if (onConfirm) onConfirm(@[skipCandidate]);
            }];
        }]];
    } else if (candidate.suggestedAction == FLEXingRuleActionReturnValue) {
        NSString *valueTitle = boolReturn ? @"覆盖返回值为 NO（取消广告/开关标记）"
                                          : @"覆盖返回值为 0（去占位）";
        [sheet addAction:[UIAlertAction actionWithTitle:valueTitle
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf dismissViewControllerAnimated:YES completion:^{
                if (onConfirm) onConfirm(@[candidate]);
            }];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"跳过调用（不执行）"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            FLEXingMethodCandidate *skipCandidate = [strongSelf _copyCandidate:candidate
                                                                       action:FLEXingRuleActionSkip];
            [strongSelf dismissViewControllerAnimated:YES completion:^{
                if (onConfirm) onConfirm(@[skipCandidate]);
            }];
        }]];
    } else {
        [sheet addAction:[UIAlertAction actionWithTitle:@"跳过调用（不执行）"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf dismissViewControllerAnimated:YES completion:^{
                if (onConfirm) onConfirm(@[candidate]);
            }];
        }]];
        if (candidate.suggestedValueType != FLEXingRuleValueTypeVoid && !candidate.returnsUnsupportedStruct) {
            NSString *zeroTitle = boolReturn ? @"覆盖返回值为 NO" : @"覆盖返回值为 0";
            [sheet addAction:[UIAlertAction actionWithTitle:zeroTitle
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(UIAlertAction *action) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                FLEXingMethodCandidate *zeroCandidate =
                    [strongSelf _copyCandidate:candidate action:FLEXingRuleActionReturnValue];
                [strongSelf dismissViewControllerAnimated:YES completion:^{
                    if (onConfirm) onConfirm(@[zeroCandidate]);
                }];
            }]];
        }
    }

    // 任意返回对象的 getter 都可以尝试"过滤广告条目"：信息流的 items / dataList
    // 常挂在 ViewModel 或数据源类上，分析器未必能一眼看出它就是列表数组。
    if (candidate.suggestedAction != FLEXingRuleActionFilterAdItems &&
        [candidate.returnTypeName isEqualToString:@"id"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"过滤广告条目（信息流数据）"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            FLEXingMethodCandidate *filterCandidate =
                [strongSelf _copyCandidate:candidate action:FLEXingRuleActionFilterAdItems];
            [strongSelf dismissViewControllerAnimated:YES completion:^{
                if (onConfirm) onConfirm(@[filterCandidate]);
            }];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = [tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (FLEXingMethodCandidate *)_copyCandidate:(FLEXingMethodCandidate *)candidate
                                    action:(FLEXingRuleAction)action {
    FLEXingMethodCandidate *copy = [FLEXingMethodCandidate new];
    copy.className = candidate.className;
    copy.ownerClassName = candidate.ownerClassName;
    copy.selector = candidate.selector;
    copy.typeEncoding = candidate.typeEncoding;
    copy.superclassDepth = candidate.superclassDepth;
    copy.isClassMethod = candidate.isClassMethod;
    copy.imagePath = candidate.imagePath;
    copy.groupTitle = candidate.groupTitle;
    copy.sdkName = candidate.sdkName;
    copy.matchedKeywords = candidate.matchedKeywords;
    copy.score = candidate.score;
    copy.reasonText = candidate.reasonText;
    copy.returnTypeName = candidate.returnTypeName;
    copy.suggestedAction = action;
    copy.suggestedValueType = candidate.suggestedValueType;
    copy.suggestedValue = candidate.suggestedValue;
    copy.suggestedArgumentIndex = candidate.suggestedArgumentIndex;
    copy.returnsUnsupportedStruct = candidate.returnsUnsupportedStruct;
    return copy;
}

@end

// 批量动作的规则名后缀。
static NSString *FLEXingBatchActionTitle(FLEXingRuleAction action) {
    switch (action) {
        case FLEXingRuleActionHidden:              return @"隐藏";
        case FLEXingRuleActionAlphaZero:           return @"设为透明";
        case FLEXingRuleActionDisableInteraction:  return @"禁用交互";
        case FLEXingRuleActionRemoveFromSuperview: return @"移除";
        default:                                   return @"处理";
    }
}

@implementation FLEXingRuleBridge

+ (instancetype)sharedBridge {
    static FLEXingRuleBridge *b;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ b = [FLEXingRuleBridge new]; });
    return b;
}

// ─── FLEX 全局菜单注册 ────────────────────────────────────────────────────────

- (void)registerFLEXEntryIfNeeded:(id)flexManager {
    if (self.entryRegistered || !flexManager) return;

    // 实机诊断：注入侧启动时把自己解析的所有路径 dump 出来，
    // 与 manager 侧启动 dump 对比，一轮就知道规则写到哪、manager 能读到哪。
    [FLEXingRuleStore diagnosticDump];

    // 优先尝试新 API（带 ViewController block）
    SEL newSel = NSSelectorFromString(@"registerGlobalEntryWithName:viewControllerFutureBlock:");
    SEL oldSel = NSSelectorFromString(@"registerGlobalEntryWithName:action:");

    if ([flexManager respondsToSelector:newSel]) {
        // 新 API：传入返回 UIViewController 的 block
        typedef UIViewController * (^FLEXViewControllerBlock)(void);
        FLEXViewControllerBlock block = ^UIViewController * {
            return [[FLEXingRuleEditorController alloc] initForCurrentBundle];
        };
        ((void(*)(id,SEL,NSString*,FLEXViewControllerBlock))
         [flexManager methodForSelector:newSel])(flexManager, newSel, @"FlexPatch 规则", block);

        self.entryRegistered = YES;
        NSLog(@"[FlexPatch] 已注册 FLEX 全局菜单入口（新 API）");

    } else if ([flexManager respondsToSelector:oldSel]) {
        // 旧 API：action block
        typedef void (^FLEXActionBlock)(__kindof UITableViewController *host);
        FLEXActionBlock action = ^(__kindof UITableViewController *host) {
            FLEXingRuleEditorController *vc = [[FLEXingRuleEditorController alloc] initForCurrentBundle];
            if (host.navigationController) {
                [host.navigationController pushViewController:vc animated:YES];
            } else {
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
                [(UIViewController *)host presentViewController:nav animated:YES completion:nil];
            }
        };
        ((void(*)(id,SEL,NSString*,FLEXActionBlock))
         [flexManager methodForSelector:oldSel])(flexManager, oldSel, @"FlexPatch 规则", action);

        self.entryRegistered = YES;
        NSLog(@"[FlexPatch] 已注册 FLEX 全局菜单入口（旧 API）");

    } else {
        NSLog(@"[FlexPatch] FLEXManager 不支持 global entry 注册，跳过");
    }

    // 独立全局菜单入口：必须与「FlexPatch 规则」并列，不能放进规则编辑器内部。
    // 菜单显示名：FlexPatch — 导出AI分析包。
    if ([flexManager respondsToSelector:newSel]) {
        typedef UIViewController * (^FLEXViewControllerBlock)(void);
        FLEXViewControllerBlock aiBlock = ^UIViewController * {
            return [[FLEXingAICaptureViewController alloc] initForCurrentBundle];
        };
        ((void(*)(id,SEL,NSString*,FLEXViewControllerBlock))
         [flexManager methodForSelector:newSel])(flexManager, newSel, @"FlexPatch — 导出AI分析包", aiBlock);
        NSLog(@"[FlexPatch] 已注册全局菜单「FlexPatch — 导出AI分析包」");
    } else if ([flexManager respondsToSelector:oldSel]) {
        typedef void (^FLEXActionBlock)(__kindof UITableViewController *host);
        FLEXActionBlock aiAction = ^(__kindof UITableViewController *host) {
            FLEXingAICaptureViewController *vc = [[FLEXingAICaptureViewController alloc] initForCurrentBundle];
            if (host.navigationController) {
                [host.navigationController pushViewController:vc animated:YES];
            } else {
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
                [(UIViewController *)host presentViewController:nav animated:YES completion:nil];
            }
        };
        ((void(*)(id,SEL,NSString*,FLEXActionBlock))
         [flexManager methodForSelector:oldSel])(flexManager, oldSel, @"FlexPatch — 导出AI分析包", aiAction);
        NSLog(@"[FlexPatch] 已注册全局菜单「FlexPatch — 导出AI分析包」（旧 API）");
    }

    // 第四个并列入口：识别诊断。只装判定证据（几 KB），
    // 用来回答「为什么这条广告没被判出来」，不再是几十 MB 的完整分析树。
    if ([flexManager respondsToSelector:newSel]) {
        typedef UIViewController * (^FLEXViewControllerBlock)(void);
        FLEXViewControllerBlock diagBlock = ^UIViewController * {
            return [[FLEXingAdDiagnosticsViewController alloc] initForCurrentBundle];
        };
        ((void(*)(id,SEL,NSString*,FLEXViewControllerBlock))
         [flexManager methodForSelector:newSel])(flexManager, newSel, @"FlexPatch — 识别诊断", diagBlock);
        NSLog(@"[FlexPatch] 已注册全局菜单「FlexPatch — 识别诊断」");
    } else if ([flexManager respondsToSelector:oldSel]) {
        typedef void (^FLEXActionBlock)(__kindof UITableViewController *host);
        FLEXActionBlock diagAction = ^(__kindof UITableViewController *host) {
            FLEXingAdDiagnosticsViewController *vc =
                [[FLEXingAdDiagnosticsViewController alloc] initForCurrentBundle];
            if (host.navigationController) {
                [host.navigationController pushViewController:vc animated:YES];
            } else {
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
                [(UIViewController *)host presentViewController:nav animated:YES completion:nil];
            }
        };
        ((void(*)(id,SEL,NSString*,FLEXActionBlock))
         [flexManager methodForSelector:oldSel])(flexManager, oldSel, @"FlexPatch — 识别诊断", diagAction);
    }

    // 第五个并列入口：规则检查（命中 ≠ 有效）。
    // 回答「这条规则到底让广告消失了吗，还是只留了一块空白」——
    // 用户批量加的一堆功能不明规则，靠这一页自己就能看清。
    if ([flexManager respondsToSelector:newSel]) {
        typedef UIViewController * (^FLEXViewControllerBlock)(void);
        FLEXViewControllerBlock auditBlock = ^UIViewController * {
            return [[FLEXingRuleAuditViewController alloc] initForCurrentBundle];
        };
        ((void(*)(id,SEL,NSString*,FLEXViewControllerBlock))
         [flexManager methodForSelector:newSel])(flexManager, newSel, @"FlexPatch — 规则检查", auditBlock);
        NSLog(@"[FlexPatch] 已注册全局菜单「FlexPatch — 规则检查」");
    } else if ([flexManager respondsToSelector:oldSel]) {
        typedef void (^FLEXActionBlock)(__kindof UITableViewController *host);
        FLEXActionBlock auditAction = ^(__kindof UITableViewController *host) {
            FLEXingRuleAuditViewController *vc =
                [[FLEXingRuleAuditViewController alloc] initForCurrentBundle];
            if (host.navigationController) {
                [host.navigationController pushViewController:vc animated:YES];
            } else {
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
                [(UIViewController *)host presentViewController:nav animated:YES completion:nil];
            }
        };
        ((void(*)(id,SEL,NSString*,FLEXActionBlock))
         [flexManager methodForSelector:oldSel])(flexManager, oldSel, @"FlexPatch — 规则检查", auditAction);
    }

    // setSkippedViewPredicate: 让 FLEX 视图选择器跳过 FlexPatch 自身覆盖层
    SEL skipSel = NSSelectorFromString(@"setSkippedViewPredicate:");
    if ([flexManager respondsToSelector:skipSel]) {
        BOOL (^predicate)(UIView *) = ^BOOL(UIView *view) {
            return [NSStringFromClass([view class]) hasPrefix:@"FLEXing"] ||
                   [NSStringFromClass([view class]) hasPrefix:@"FlexPatch"];
        };
        ((void(*)(id,SEL,id))[flexManager methodForSelector:skipSel])(flexManager, skipSel, predicate);
    }

    // ── 第二个 globals 入口："从当前前台视图创建规则" ──────────────────────────
    // FLEX 没有暴露视图选中事件回调，使用公开 API 注册操作入口：
    // 用户在 FLEX 中浏览完视图后，切到 Globals 点击此条目，
    // 自动抓取当前 keyWindow 最顶层的非 FLEX 视图作为目标。
    SEL viewRuleSel = NSSelectorFromString(@"registerGlobalEntryWithName:action:");
    if ([flexManager respondsToSelector:viewRuleSel]) {
        typedef void (^FLEXActionBlock)(__kindof UITableViewController *host);
        __weak typeof(self) weakSelf = self;
        FLEXActionBlock viewAction = ^(__kindof UITableViewController *host) {
            [weakSelf _presentDraftFromTopViewViaHost:host];
        };
        ((void(*)(id,SEL,NSString*,FLEXActionBlock))
         [flexManager methodForSelector:viewRuleSel])(flexManager, viewRuleSel,
             @"FlexPatch — 对当前视图创建规则", viewAction);
        NSLog(@"[FlexPatch] 已注册「对当前视图创建规则」入口");
    }
}

// ─── 入口1 快捷版：选中视图 → 一步添加规则 ───────────────────────────────────

- (void)presentQuickAddForView:(UIView *)view host:(UIViewController *)host {
    if (!view || !host) return;
    // 手势与按钮可能同时触发，避免重复弹窗。
    if (host.presentedViewController) return;

    [self _presentQuickAddSheetForView:view host:host];
}

// 统一入口：一次分析出概览 / 地图 / 方法 / 全局类 / SDK，避免逐个入口试。
- (void)presentSmartCenterForView:(UIView *)view host:(UIViewController *)host {
    if (!view || !host) return;

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    FLEXingSmartCenterController *center =
        [[FLEXingSmartCenterController alloc] initWithView:view bundleID:bundleID];

    __weak typeof(self) weakSelf = self;
    __weak typeof(center) weakCenter = center;

    center.onQuickAdd = ^(UIView *picked) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        __strong typeof(weakCenter) strongCenter = weakCenter;
        if (!strongSelf || !strongCenter || !picked) return;
        [strongSelf presentQuickAddForView:picked host:strongCenter];
    };
    center.onPresentMethodPicker = ^(UIView *picked) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        __strong typeof(weakCenter) strongCenter = weakCenter;
        if (!strongSelf || !strongCenter || !picked) return;
        [strongSelf _presentSmartMethodPickerForView:picked host:strongCenter];
    };
    // 「查看全部方法候选」直接复用智能识别中心已算好的那份完整候选，
    // 保证列表开头就是首页展示的前 8 条，顺序、分数、规则联动完全一致。
    center.onPresentAllMethodCandidates = ^(NSArray<FLEXingMethodCandidate *> *allCandidates) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        __strong typeof(weakCenter) strongCenter = weakCenter;
        if (!strongSelf || !strongCenter) return;
        [strongSelf _presentMethodCandidates:allCandidates
                                    forView:view
                                       host:strongCenter
                                      title:@"智能识别 · 全部方法候选"];
    };
    center.onPresentGlobalClasses = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        __strong typeof(weakCenter) strongCenter = weakCenter;
        if (!strongSelf || !strongCenter) return;

        FLEXingGlobalClassPickerController *picker =
            [[FLEXingGlobalClassPickerController alloc] initWithBundleID:bundleID];
        picker.onConfirm = ^(NSArray<FLEXingMethodCandidate *> *selected) {
            __strong typeof(weakSelf) innerSelf = weakSelf;
            __strong typeof(weakCenter) innerCenter = weakCenter;
            if (!innerSelf || !innerCenter || selected.count == 0) return;
            [innerSelf _commitMethodCandidates:selected host:innerCenter];
        };
        if (strongCenter.navigationController) {
            [strongCenter.navigationController pushViewController:picker animated:YES];
        } else {
            UINavigationController *nav =
                [[UINavigationController alloc] initWithRootViewController:picker];
            nav.modalPresentationStyle = UIModalPresentationFormSheet;
            [strongCenter presentViewController:nav animated:YES completion:nil];
        }
    };
    center.onPresentAllSDKPresets = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        __strong typeof(weakCenter) strongCenter = weakCenter;
        if (!strongSelf || !strongCenter) return;
        [strongSelf _presentAdSDKPresetsWithHost:strongCenter];
    };
    center.onCommitMethodCandidates = ^(NSArray<FLEXingMethodCandidate *> *candidates) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        __strong typeof(weakCenter) strongCenter = weakCenter;
        if (!strongSelf || !strongCenter || candidates.count == 0) return;
        [strongSelf _commitMethodCandidates:candidates host:strongCenter];
    };
    center.onCommitSDKPresets = ^(NSArray<NSDictionary<NSString *, id> *> *presets) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        __strong typeof(weakCenter) strongCenter = weakCenter;
        if (!strongSelf || !strongCenter || presets.count == 0) return;
        [strongSelf _commitAdSDKPresets:presets host:strongCenter];
    };
    center.onRequestRuleList = ^{
        __strong typeof(weakCenter) strongCenter = weakCenter;
        if (!strongCenter) return;
        FLEXingRuleEditorController *editor =
            [[FLEXingRuleEditorController alloc] initForBundle:bundleID];
        if (strongCenter.navigationController) {
            [strongCenter.navigationController pushViewController:editor animated:YES];
        }
    };

    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:center];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    [self _presentSafely:nav onHost:host];
}

- (void)_presentQuickAddSheetForView:(UIView *)view host:(UIViewController *)host {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    FLEXingRule *draft = [self draftL2RuleFromView:view bundleID:bundleID];
    NSString *className = draft.className ?: NSStringFromClass([view class]);

    // 占位链分析：找到离目标最近的、可以自动回收的父层。
    NSArray<FLEXingOcclusionNode *> *chain =
        [[FLEXingOcclusionAnalyzer sharedAnalyzer] analyzeChainForView:view maxDepth:5];
    FLEXingOcclusionNode *reclaimNode = nil;
    FLEXingOcclusionNode *manualNode = nil;
    for (FLEXingOcclusionNode *node in chain) {
        if (node.depth <= 0) continue;
        if (reclaimNode == nil &&
            (node.recommendation == FLEXingOcclusionRecommendationReclaimConstraints ||
             node.recommendation == FLEXingOcclusionRecommendationReclaimFrame)) {
            reclaimNode = node;
        } else if (manualNode == nil &&
                   node.recommendation == FLEXingOcclusionRecommendationManualConfirm) {
            manualNode = node;
        }
    }

    NSMutableArray<NSString *> *messageLines = [NSMutableArray array];
    // 规则联动：选中元素已有规则时，先明确告知，避免重复添加。
    FLEXingRule *existingRule = [FLEXingRuleLookup ruleForView:view bundleID:bundleID];
    if (existingRule) {
        [messageLines addObject:[NSString stringWithFormat:@"已有规则：%@（%@）",
                                 existingRule.name ?: @"规则",
                                 existingRule.enabled ? @"启用中" : @"已停用"]];
    }
    [messageLines addObject:[NSString stringWithFormat:@"位置：%@",
                             [self _positionDescriptionForView:view]]];

    // 先分析选中元素本身：它就是"显性 UI 模块"时，直接给出可疑度结论。
    FLEXingElementScore *selfScore = [[FLEXingElementScorer sharedScorer] scoreView:view];
    NSString *selfReason = selfScore.reasons.firstObject;
    NSMutableString *scoreLine = [NSMutableString stringWithFormat:@"当前元素评分：%.0f（14 维组权重）",
                                  selfScore.totalScore];
    if (selfScore.behaviorEvidenceCollected) {
        [scoreLine appendString:@" · 已含深度扫描行为证据"];
    }
    if (selfScore.isProtected) {
        [scoreLine appendString:@"（系统保护）"];
    } else if (selfReason.length > 0) {
        [scoreLine appendFormat:@" · %@", selfReason];
    }
    [messageLines addObject:scoreLine];

    // 关联性分析：父级里是否存在同类名兄弟。命中时要明确告知"按类隐藏会误伤"。
    FLEXingSiblingRelation *relation =
        [[FLEXingOcclusionAnalyzer sharedAnalyzer] analyzeSiblingsForView:view];
    if (relation.sameClassHideAffectsSiblings) {
        [messageLines addObject:relation.summaryText];
    }

    [messageLines addObject:@"默认只作用于此处的元素；需要整类生效请选「所有同类」。"];
    if (manualNode) {
        [messageLines addObject:[NSString stringWithFormat:@"提示：第 %ld 层容器有可见内容，已跳过自动回收。",
                                 (long)manualNode.depth]];
    }

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:className
                         message:[messageLines componentsJoinedByString:@"\n"]
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    void (^addAction)(NSString *, FLEXingRuleAction, BOOL) =
        ^(NSString *title, FLEXingRuleAction action, BOOL precise) {
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *alertAction) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            draft.action = action;
            draft.preciseTargeting = precise;
            [strongSelf _commitQuickRule:draft sourceView:view host:host];
        }]];
    };

    NSString *preciseHideTitle = relation.sameClassHideAffectsSiblings
        ? @"隐藏这个元素（仅此一个，按序号定位）"
        : @"隐藏这个元素（仅此处）";
    addAction(preciseHideTitle, FLEXingRuleActionHidden, YES);
    addAction(@"隐藏所有同类元素", FLEXingRuleActionHidden, NO);
    addAction(@"设为透明（仅此处）", FLEXingRuleActionAlphaZero, YES);
    addAction(@"禁用交互（仅此处）", FLEXingRuleActionDisableInteraction, YES);

    // 父级内有同类兄弟时，提供"只在父级摘掉这一个"的显式入口。
    // siblingIndexTargeting 已在 draftL2RuleFromView 中按兄弟数量设好。
    if (relation.sameClassHideAffectsSiblings && view.superview) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"从父级移除这个元素（仅此一个，不可恢复）"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *alertAction) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            draft.action = FLEXingRuleActionRemoveFromSuperview;
            draft.preciseTargeting = YES;
            draft.siblingIndexTargeting = YES;
            [strongSelf _commitQuickRule:draft sourceView:view host:host];
        }]];
    }

    // F6 完善后：Hidden 自己就会沿父链压掉「专用广告槽位」的占位，列表行高由 F6
    // 在尺寸层收掉。旧的「Hidden + L3 回收」里的第二条规则因此完全重复，而且它会
    // 改 App 自己的约束 / frame，与 F6 叠加反而容易出问题。默认只提交一条 Hidden；
    // 旧组合降级为高级入口，仅为兼容已有习惯，不再作为推荐路径。
    UIView *reclaimView = reclaimNode.view;
    if (reclaimView) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"隐藏元素（占位由 F6 自动回收，推荐）"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *alertAction) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            draft.action = FLEXingRuleActionHidden;
            draft.preciseTargeting = YES;
            [strongSelf _commitQuickRule:draft sourceView:view host:host];
        }]];
        NSString *legacyTitle = [NSString stringWithFormat:
            @"旧版：隐藏 + 回收第 %ld 层 %@ 占位（不推荐）",
            (long)reclaimNode.depth, NSStringFromClass(reclaimView.class)];
        [sheet addAction:[UIAlertAction actionWithTitle:legacyTitle
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *alertAction) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            FLEXingRule *reclaimRule = [strongSelf _l3ReclaimRuleFromNode:reclaimNode bundleID:bundleID];
            if (!reclaimRule) return;
            draft.action = FLEXingRuleActionHidden;
            draft.preciseTargeting = YES;
            [strongSelf _commitQuickRulePair:@[draft, reclaimRule]
                                  sourceView:view
                                 reclaimView:reclaimView
                                        host:host];
        }]];
    }

    // 统一入口：一次识别概览 / 父链 / 子树关键点 / 方法 / 全局类 / SDK，
    // 只展示真实存在、相关度高、尚未添加的候选。原三个分散入口收进中心。
    [sheet addAction:[UIAlertAction actionWithTitle:@"智能识别中心（概览 / 地图 / 方法 / 全局类 / SDK）…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *alertAction) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf presentSmartCenterForView:view host:host];
    }]];

    // 信息流随机插广告、广告 SDK 容器：布局后自动清扫，不依赖模型字段。
    NSString *autoCleanSelector = [self _autoCleanSelectorForView:view];
    if (autoCleanSelector.length > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"自动清扫广告子视图（布局后，推荐）"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *alertAction) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            FLEXingMethodCandidate *candidate = [FLEXingMethodCandidate new];
            candidate.className = NSStringFromClass(view.class);
            candidate.ownerClassName = candidate.className;
            candidate.selector = autoCleanSelector;
            Method method = class_getInstanceMethod(view.class, NSSelectorFromString(autoCleanSelector));
            const char *encoding = method ? method_getTypeEncoding(method) : NULL;
            candidate.typeEncoding = encoding ? [NSString stringWithUTF8String:encoding] : @"";
            candidate.suggestedAction = FLEXingRuleActionAutoCleanAdSubviews;
            candidate.suggestedValueType = FLEXingRuleValueTypeVoid;
            candidate.returnTypeName = @"void";
            candidate.score = 92;
            candidate.reasonText = [NSString stringWithFormat:
                @"每次 -%@ 后清扫 GAD/GDT/穿山甲/优量汇等广告子视图", autoCleanSelector];
            [strongSelf _commitMethodCandidates:@[candidate] host:host];
        }]];
    }

    // 独立广告 cell / 容器类：普通隐藏会在复用后被重置，这里装类级 layoutSubviews 钩子。
    [sheet addAction:[UIAlertAction actionWithTitle:@"持久隐藏当前元素（抗复用）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *alertAction) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSString *className = NSStringFromClass(view.class);
        if (className.length == 0) return;
        FLEXingRule *draft = [FLEXingRule newLocalRuleForBundle:bundleID];
        draft.layer = FLEXingRuleLayerL2;
        draft.className = className;
        draft.selector = @"layoutSubviews";
        draft.action = FLEXingRuleActionPersistentHidden;
        draft.preciseTargeting = YES;
        draft.name = [NSString stringWithFormat:@"持久隐藏 %@", className];
        [strongSelf _commitQuickRule:draft sourceView:view host:host];
    }]];

    // 广告 SDK 初始化 / 加载入口的「一键拦截」已收进智能识别中心，快捷动作里不再重复。
    // 网络层「广告域名拦截」也从快捷动作里去掉，不再提供一键入口。

    // WKCompositingView 以下的广告是 DOM，不是 UIView，FLEX 视图选择器选不到。
    // 用「刚才点选广告的位置」做 elementFromPoint，把精确 CSS 选择器存成一条可见规则。
    [sheet addAction:[UIAlertAction actionWithTitle:@"探测网页广告 → 存为规则…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *alertAction) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf _probeWebAdsWithHost:host];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"清除网页广告规则"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *alertAction) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf _clearWebAdRulesWithHost:host];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"完整编辑…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *alertAction) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
            initWithRule:draft bundleID:bundleID isNew:YES];
        detail.onSaved = ^(FLEXingRule *rule) {
            [[FLEXingRuleInstaller sharedInstaller] reloadRules];
            [[FLEXingViewEngine sharedEngine] applyDeferredRulesToView:view];
        };
        UINavigationController *navigationController =
            [[UINavigationController alloc] initWithRootViewController:detail];
        [self _presentSafely:navigationController onHost:host];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    // iPad / 横屏下 ActionSheet 必须给出锚点，否则会崩。
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = host.view;
        sheet.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(host.view.bounds), CGRectGetMidY(host.view.bounds), 1, 1);
    }
    [self _presentSafely:sheet onHost:host];
}

// 展示位置（窗口 → … → 选中视图），让用户确认规则会作用在哪一层。
- (NSString *)_positionDescriptionForView:(UIView *)view {
    NSMutableArray<NSString *> *chain = [NSMutableArray array];
    UIView *current = view;
    NSInteger depth = 0;
    while (current && depth < 5) {
        [chain insertObject:NSStringFromClass(current.class) atIndex:0];
        current = current.superview;
        depth++;
    }
    return [chain componentsJoinedByString:@" › "];
}

- (void)_presentChildPickerFromView:(UIView *)view host:(UIViewController *)host {
    NSMutableArray<FLEXingChildViewItem *> *items = [NSMutableArray array];
    [self _collectChildViewsOfView:view depth:1 into:items];
    if (items.count == 0) {
        [self _showAlert:@"该视图没有可分析的下级元素" host:host];
        return;
    }
    // 智能排序：按"像广告/弹窗/无用元素"的程度降序，方便一眼找到关键目标。
    [self _applyElementScoresToItems:items root:view];

    FLEXingChildViewPickerController *picker =
        [[FLEXingChildViewPickerController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    picker.items = items;

    __weak typeof(self) weakSelf = self;
    picker.onPick = ^(UIView *picked) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !picked) return;
        // 选择器刚 dismiss，等下一轮主循环再弹 ActionSheet，避免 presentation 冲突。
        dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf _presentQuickAddSheetForView:picked host:host];
        });
    };

    picker.onBatchPick = ^(NSArray<UIView *> *views) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || views.count == 0) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf _presentBatchActionSheetForViews:views rootView:view host:host];
        });
    };

    picker.onRequestMethods = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf _presentSmartMethodPickerForView:view host:host];
        });
    };

    UINavigationController *navigationController =
        [[UINavigationController alloc] initWithRootViewController:picker];
    navigationController.modalPresentationStyle = UIModalPresentationFormSheet;
    [self _presentSafely:navigationController onHost:host];
}

// 深度优先收集子视图（含 hidden / 透明 / 不可交互的），最多 6 层、300 个，
// 跳过 FlexPatch 自己的覆盖视图。
- (void)_collectChildViewsOfView:(UIView *)view
                           depth:(NSInteger)depth
                            into:(NSMutableArray *)items {
    if (depth > 6 || items.count >= 300) return;
    for (UIView *subview in view.subviews) {
        NSString *cls = NSStringFromClass([subview class]);
        if ([cls hasPrefix:@"FLEX"] || [cls hasPrefix:@"FLEXing"] || [cls hasPrefix:@"FlexPatch"]) {
            continue;
        }
        FLEXingChildViewItem *item = [FLEXingChildViewItem new];
        item.view = subview;
        item.depth = depth;
        [items addObject:item];
        [self _collectChildViewsOfView:subview depth:depth + 1 into:items];
    }
}

// 用评分器的结果给候选项排序：缩进仍取真实层级，顺序只反映推荐优先级。
- (void)_applyElementScoresToItems:(NSMutableArray<FLEXingChildViewItem *> *)items root:(UIView *)root {
    if (items.count == 0 || !root) return;

    NSArray<FLEXingElementScore *> *scores =
        [[FLEXingElementScorer sharedScorer] rankCandidatesUnderView:root maxDepth:6 maxCount:300];
    NSMutableDictionary<NSValue *, FLEXingElementScore *> *scoreByView = [NSMutableDictionary dictionary];
    for (FLEXingElementScore *score in scores) {
        UIView *view = score.view;
        if (!view) continue;
        scoreByView[[NSValue valueWithNonretainedObject:view]] = score;
    }

    for (FLEXingChildViewItem *item in items) {
        UIView *view = item.view;
        if (!view) continue;
        FLEXingElementScore *score = scoreByView[[NSValue valueWithNonretainedObject:view]];
        if (!score) continue;
        item.score = score.totalScore;
        item.scoreReason = score.reasons.firstObject;
        item.protectedElement = score.isProtected;
    }

    [items sortUsingComparator:^NSComparisonResult(FLEXingChildViewItem *a, FLEXingChildViewItem *b) {
        if (a.score == b.score) return NSOrderedSame;
        return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
    }];
}

// 分析器节点 → 第 N 层容器的 L3 回收规则。
// 字段必须按容器层重新计算：沿用原视图的 className / 祖先链会导致规则永不生效。
- (FLEXingRule *)_l3ReclaimRuleFromNode:(FLEXingOcclusionNode *)node bundleID:(NSString *)bundleID {
    UIView *container = node.view;
    if (!container) return nil;

    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:bundleID];
    rule.layer = FLEXingRuleLayerL3;
    rule.action = node.recommendation == FLEXingOcclusionRecommendationReclaimConstraints
        ? FLEXingRuleActionReclaimConstraints
        : FLEXingRuleActionReclaimFrame;
    rule.className = NSStringFromClass(container.class);

    NSMutableArray<NSString *> *ancestors = [NSMutableArray array];
    UIView *current = container.superview;
    NSInteger depth = 0;
    while (current && depth < 4) {
        [ancestors addObject:NSStringFromClass(current.class)];
        current = current.superview;
        depth++;
    }
    rule.ancestorSignature = [ancestors componentsJoinedByString:@">"];

    UIWindow *window = container.window;
    if (window) rule.windowClass = NSStringFromClass(window.class);

    rule.preciseTargeting = YES;
    rule.reclaimTargets = nil;   // 回收清单由引擎运行时现场计算，这里只做诊断展示。
    if (rule.action == FLEXingRuleActionReclaimConstraints) {
        rule.recoverable = node.constraintsRecoverable;
    } else {
        rule.recoverable = YES;
    }
    rule.name = [NSString stringWithFormat:@"回收占位 %@", rule.className];
    return rule;
}

- (void)_commitQuickRule:(FLEXingRule *)rule sourceView:(UIView *)view host:(UIViewController *)host {
    if (!rule) return;
    rule.enabled = YES;

    if (rule.name.length == 0) {
        NSString *actionName = @"隐藏";
        switch (rule.action) {
            case FLEXingRuleActionAlphaZero: actionName = @"透明"; break;
            case FLEXingRuleActionDisableInteraction: actionName = @"禁用交互"; break;
            case FLEXingRuleActionRemoveFromSuperview: actionName = @"移除"; break;
            default: break;
        }
        rule.name = [NSString stringWithFormat:@"%@ %@", actionName, rule.className ?: @""];
    }

    // 精确作用域的规则在名字里标注，列表里能和「全部同类」区分开。
    if (rule.layer == FLEXingRuleLayerL2 && rule.preciseTargeting &&
        ![rule.name containsString:@"仅此处"]) {
        rule.name = [rule.name stringByAppendingString:@"（仅此处）"];
    }

    // 同目标（bundle + 去重键）已存在时复用 UUID，避免重复规则。
    FLEXingRule *existingRule = nil;
    for (FLEXingRule *existing in [[FLEXingRuleStore sharedStore] localRulesForBundle:rule.bundleIdentifier]) {
        if ([[existing deduplicationKey] isEqualToString:[rule deduplicationKey]]) {
            existingRule = existing;
            break;
        }
    }

    if (existingRule) {
        // 动作与参数完全一致且已启用：直接提示，不产生重复条目。
        BOOL sameAction = existingRule.action == rule.action;
        if (sameAction && existingRule.valueType != rule.valueType) sameAction = NO;
        if (sameAction && ![(existingRule.value ?: @"") isEqualToString:(rule.value ?: @"")]) sameAction = NO;
        if (existingRule.enabled && sameAction) {
            [self _showAlert:[NSString stringWithFormat:@"该规则已存在且已启用：%@", rule.name ?: @"规则"]
                        host:host];
            return;
        }
        rule.ruleUUID = existingRule.ruleUUID;
        rule.enabled = YES;
    }

    NSError *error = nil;
    if (![[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&error]) {
        [self _showAlert:(error.localizedDescription ?: @"规则保存失败") host:host];
        return;
    }

    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
    if (view) {
        [[FLEXingViewEngine sharedEngine] applyDeferredRulesToView:view];
    }

    NSString *verb = existingRule ? @"已更新" : @"已添加";
    [self _showAlert:[NSString stringWithFormat:@"%@：%@\n其它同类视图会在重新出现时生效。",
                      verb, rule.name ?: @"规则"]
                host:host];
}

// 一次提交两条规则（目标隐藏 + 容器回收）：只重载一次、只提示一次。
// 不使用 saveLocalRules: 整体替换，避免清空现有规则。
- (void)_commitQuickRulePair:(NSArray<FLEXingRule *> *)rules
                  sourceView:(UIView *)view
                 reclaimView:(UIView *)reclaimView
                        host:(UIViewController *)host {
    if (rules.count == 0) return;

    NSString *bundleID = rules.firstObject.bundleIdentifier
        ?: (NSBundle.mainBundle.bundleIdentifier ?: @"");
    NSArray<FLEXingRule *> *existingRules =
        [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID];

    BOOL updatedReclaimRule = NO;
    NSMutableArray<NSString *> *names = [NSMutableArray array];

    for (FLEXingRule *rule in rules) {
        if (!rule) continue;
        rule.enabled = YES;

        if (rule.name.length == 0) {
            NSString *prefix = rule.layer == FLEXingRuleLayerL3 ? @"回收占位" : @"隐藏";
            rule.name = [NSString stringWithFormat:@"%@ %@", prefix, rule.className ?: @""];
        }
        if (rule.layer == FLEXingRuleLayerL2 && rule.preciseTargeting &&
            ![rule.name containsString:@"仅此处"]) {
            rule.name = [rule.name stringByAppendingString:@"（仅此处）"];
        }

        // 同目标已存在时复用 UUID；L3 的去重键只含类名，命中说明是覆盖旧回收规则。
        for (FLEXingRule *existing in existingRules) {
            if ([[existing deduplicationKey] isEqualToString:[rule deduplicationKey]]) {
                if (rule.layer == FLEXingRuleLayerL3) updatedReclaimRule = YES;
                rule.ruleUUID = existing.ruleUUID;
                break;
            }
        }
        [names addObject:rule.name ?: @""];
    }

    NSError *error = nil;
    for (FLEXingRule *rule in rules) {
        if (!rule) continue;
        if (![[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&error]) {
            [self _showAlert:(error.localizedDescription ?: @"规则保存失败") host:host];
            return;
        }
    }

    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
    if (view) {
        [[FLEXingViewEngine sharedEngine] applyDeferredRulesToView:view];
    }
    if (reclaimView) {
        [[FLEXingViewEngine sharedEngine] applyDeferredRulesToView:reclaimView];
    }

    NSMutableString *message = [NSMutableString stringWithFormat:@"已添加：%@\n其它同类视图会在重新出现时生效。",
                                [names componentsJoinedByString:@" + "]];
    if (updatedReclaimRule) {
        [message appendString:@"\n已更新该容器的回收规则（同一类名容器只保留一条）。"];
    }
    [self _showAlert:message host:host];
}

// ─── 批量添加：智能分析列表多选后，为每个元素各生成一条“仅此一个”规则 ───────

- (void)_presentBatchActionSheetForViews:(NSArray<UIView *> *)views
                                rootView:(UIView *)root
                                    host:(UIViewController *)host {
    if (views.count == 0) return;

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"已选 %lu 个元素", (unsigned long)views.count]
                         message:@"每个元素会生成一条“仅此一个”规则，不会影响同名兄弟。"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    void (^addAction)(NSString *, FLEXingRuleAction, UIAlertActionStyle) =
        ^(NSString *title, FLEXingRuleAction action, UIAlertActionStyle style) {
        [sheet addAction:[UIAlertAction actionWithTitle:title style:style handler:^(UIAlertAction *alertAction) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf _commitBatchRulesForViews:views action:action rootView:root host:host];
        }]];
    };

    addAction(@"隐藏所选元素", FLEXingRuleActionHidden, UIAlertActionStyleDefault);
    addAction(@"设为透明", FLEXingRuleActionAlphaZero, UIAlertActionStyleDefault);
    addAction(@"禁用交互", FLEXingRuleActionDisableInteraction, UIAlertActionStyleDefault);
    // 批量不提供“从父级移除”：移除会改变后续兄弟的序号，多条按序号匹配的规则
    // 会互相错位；需要移除时请单独操作一个元素。

    // iPad 上 ActionSheet 需要锚点，否则会抛异常。
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = host.view;
        sheet.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(host.view.bounds), CGRectGetMidY(host.view.bounds), 1, 1);
    }
    [self _presentSafely:sheet onHost:host];
}

- (void)_commitBatchRulesForViews:(NSArray<UIView *> *)views
                           action:(FLEXingRuleAction)action
                         rootView:(UIView *)root
                             host:(UIViewController *)host {
    if (views.count == 0) return;

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSArray<FLEXingRule *> *existingRules =
        [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID];

    NSMutableSet<NSValue *> *selectedViews = [NSMutableSet set];
    for (UIView *view in views) {
        if (view) [selectedViews addObject:[NSValue valueWithNonretainedObject:view]];
    }

    NSMutableSet<NSString *> *seenKeys = [NSMutableSet set];
    NSMutableArray<FLEXingRule *> *rulesToSave = [NSMutableArray array];
    NSUInteger savedCount = 0;
    NSUInteger skippedCount = 0;

    for (UIView *view in views) {
        if (!view) { skippedCount++; continue; }

        // 祖先也被选中时，子元素规则是冗余的（祖先隐藏/移除后子元素自然消失）。
        BOOL ancestorSelected = NO;
        UIView *ancestor = view.superview;
        while (ancestor) {
            if ([selectedViews containsObject:[NSValue valueWithNonretainedObject:ancestor]]) {
                ancestorSelected = YES;
                break;
            }
            ancestor = ancestor.superview;
        }
        if (ancestorSelected) { skippedCount++; continue; }

        FLEXingRule *rule = [self draftL2RuleFromView:view bundleID:bundleID];
        rule.layer = FLEXingRuleLayerL2;
        rule.action = action;
        rule.enabled = YES;
        rule.preciseTargeting = YES;
        rule.name = [NSString stringWithFormat:@"%@ %@（仅此处）",
                     FLEXingBatchActionTitle(action), rule.className ?: @""];

        // 多选里的同类元素靠 sameClassIndex 区分，去重键已包含序号，不会互相覆盖。
        NSString *key = [rule deduplicationKey];
        if (key.length == 0 || [seenKeys containsObject:key]) {
            skippedCount++;
            continue;
        }
        [seenKeys addObject:key];

        for (FLEXingRule *existing in existingRules) {
            if ([[existing deduplicationKey] isEqualToString:key]) {
                rule.ruleUUID = existing.ruleUUID;
                break;
            }
        }

        [rulesToSave addObject:rule];
    }

    // 整批一次落盘：逐条 saveLocalRule 会为每条规则序列化整表并重写诊断文件，
    // 多选几十个元素时主线程会明显卡住。
    if (rulesToSave.count > 0) {
        if ([[FLEXingRuleStore sharedStore] saveLocalRulesMerged:rulesToSave error:nil]) {
            savedCount = rulesToSave.count;
        } else {
            skippedCount += rulesToSave.count;
        }
    }

    // 一次重载 + 逐个应用，避免每条规则都重载一遍。
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
    for (UIView *view in views) {
        if (view) [[FLEXingViewEngine sharedEngine] applyDeferredRulesToView:view];
    }

    NSMutableString *message = [NSMutableString stringWithFormat:@"成功添加 %lu 条规则。",
                                (unsigned long)savedCount];
    if (skippedCount > 0) {
        [message appendFormat:@"跳过 %lu 条（重复 / 祖先已选 / 视图已释放）。",
         (unsigned long)skippedCount];
    }
    [message appendString:@"\n所选元素按序号精确定位，不会连带同名兄弟。"];
    [self _showAlert:message host:host];
}

// ─── METHODS 智能分析：入口与批量落盘 ────────────────────────────────────────

- (void)_presentSmartMethodPickerForView:(UIView *)view host:(UIViewController *)host {
    NSArray<FLEXingMethodCandidate *> *candidates =
        [FLEXingMethodAnalyzer rankCandidatesForView:view maxSuperclassDepth:3 maxCount:80];
    [self _presentMethodCandidates:candidates forView:view host:host title:nil];
}

/// 方法候选列表的统一呈现：调用方直接给出候选数组。
/// 智能识别中心的「查看全部」会把它自己那份 report.methodCandidates 原样传进来，
/// 不再另跑一次 rankCandidatesForView —— 两次分析参数（深度 5/3、上限 120/80、
/// 是否合并环境关键类）不同，结果自然对不上，旧版看起来就像一组固定条目。
- (void)_presentMethodCandidates:(NSArray<FLEXingMethodCandidate *> *)candidates
                         forView:(UIView *)view
                            host:(UIViewController *)host
                           title:(NSString *)title {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    FLEXingSmartMethodPickerController *picker =
        [[FLEXingSmartMethodPickerController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    picker.candidates = candidates ?: @[];
    picker.customTitle = title;

    __weak typeof(self) weakSelf = self;
    picker.onConfirm = ^(NSArray<FLEXingMethodCandidate *> *selected) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || selected.count == 0) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf _commitMethodCandidates:selected host:host];
        });
    };

    UINavigationController *navigationController =
        [[UINavigationController alloc] initWithRootViewController:picker];

    // 分析结果可能漏掉一些方法（例如方法定义在非视图类上）。提供跳转到 FLEX
    // 原生完整方法列表的兜底入口，避免"找不到就没办法"。
    if (view) {
        __weak typeof(picker) weakPicker = picker;
        __weak typeof(navigationController) weakNavigation = navigationController;
        picker.onRequestAllMethods = ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            __strong typeof(weakPicker) strongPicker = weakPicker;
            __strong typeof(weakNavigation) strongNavigation = weakNavigation;
            if (!strongSelf || !strongPicker) return;

            Class listClass = NSClassFromString(@"FLEXingMethodListController");
            SEL initSelector = NSSelectorFromString(@"initWithClass:bundleID:");
            if (!listClass || ![listClass instancesRespondToSelector:initSelector] || !strongNavigation) {
                [strongSelf _showAlert:@"当前版本无法打开完整方法列表" host:strongPicker];
                return;
            }
            id list = ((id (*)(id, SEL, Class, id))objc_msgSend)([listClass alloc], initSelector,
                                                                view.class, bundleID);
            if ([list isKindOfClass:UIViewController.class]) {
                [strongNavigation pushViewController:list animated:YES];
            }
        };
    }

    navigationController.modalPresentationStyle = UIModalPresentationFormSheet;
    [self _presentSafely:navigationController onHost:host];
}

- (void)_commitMethodCandidates:(NSArray<FLEXingMethodCandidate *> *)candidates
                           host:(UIViewController *)host {
    if (candidates.count == 0) return;

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSArray<FLEXingRule *> *existingRules =
        [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID];

    NSMutableArray<FLEXingRule *> *rulesToSave = [NSMutableArray array];
    NSUInteger savedCount = 0;
    NSUInteger updatedCount = 0;
    NSUInteger zeroCount = 0;
    NSUInteger skipCount = 0;
    NSUInteger argumentCount = 0;
    NSUInteger filterCount = 0;
    NSUInteger cleanCount = 0;
    NSUInteger skippedCount = 0;

    for (FLEXingMethodCandidate *candidate in candidates) {
        if (candidate.selector.length == 0 || candidate.className.length == 0) {
            skippedCount++;
            continue;
        }

        FLEXingRule *rule = [self draftL1RuleFromClass:candidate.className
                                              selector:candidate.selector
                                         isClassMethod:candidate.isClassMethod
                                          typeEncoding:candidate.typeEncoding
                                              bundleID:bundleID];
        if (!rule) { skippedCount++; continue; }

        if (candidate.suggestedAction == FLEXingRuleActionFilterAdItems) {
            rule.action = FLEXingRuleActionFilterAdItems;
            rule.valueType = FLEXingRuleValueTypeVoid;
            rule.value = nil;
            filterCount++;
        } else if (candidate.suggestedAction == FLEXingRuleActionAutoCleanAdSubviews) {
            rule.action = FLEXingRuleActionAutoCleanAdSubviews;
            rule.valueType = FLEXingRuleValueTypeVoid;
            rule.value = nil;
            cleanCount++;
        } else if (candidate.suggestedAction == FLEXingRuleActionSetArgument) {
            rule.action = FLEXingRuleActionSetArgument;
            rule.argumentIndex = candidate.suggestedArgumentIndex > 0
                ? candidate.suggestedArgumentIndex : 1;
            rule.valueType = FLEXingRuleValueTypeBoolean;
            rule.value = candidate.suggestedValue.length > 0 ? candidate.suggestedValue : @"1";
            argumentCount++;
        } else if (candidate.suggestedAction == FLEXingRuleActionReturnValue) {
            rule.action = FLEXingRuleActionReturnValue;
            rule.valueType = candidate.suggestedValueType;
            rule.value = candidate.suggestedValue.length > 0 ? candidate.suggestedValue : @"0";
            zeroCount++;
        } else {
            rule.action = FLEXingRuleActionSkip;
            rule.valueType = FLEXingRuleValueTypeVoid;
            rule.value = nil;
            skipCount++;
        }
        NSString *actionPrefix = @"跳过";
        if (rule.action == FLEXingRuleActionReturnValue) actionPrefix = @"置0";
        else if (rule.action == FLEXingRuleActionSetArgument) actionPrefix = @"改参";
        else if (rule.action == FLEXingRuleActionFilterAdItems) actionPrefix = @"过滤";
        else if (rule.action == FLEXingRuleActionAutoCleanAdSubviews) actionPrefix = @"清扫";
        rule.name = [NSString stringWithFormat:@"%@ %@（智能分析）",
                     actionPrefix, candidate.selector];

        NSString *key = [rule deduplicationKey];
        FLEXingRule *existingRule = nil;
        for (FLEXingRule *existing in existingRules) {
            if (key.length > 0 && [[existing deduplicationKey] isEqualToString:key]) {
                existingRule = existing;
                break;
            }
        }

        BOOL reactivated = NO;
        if (existingRule) {
            // 已启用：不覆盖用户参数，直接跳过；已停用：复用 UUID 重新启用。
            if (existingRule.enabled) {
                skippedCount++;
                continue;
            }
            rule.ruleUUID = existingRule.ruleUUID;
            rule.enabled = YES;
            reactivated = YES;
        }

        [rulesToSave addObject:rule];
        if (reactivated) updatedCount++;
    }

    // 整批一次落盘，避免逐条序列化整表 + 写诊断文件导致主线程卡顿。
    if (rulesToSave.count > 0) {
        if ([[FLEXingRuleStore sharedStore] saveLocalRulesMerged:rulesToSave error:nil]) {
            savedCount = rulesToSave.count;
        } else {
            skippedCount += rulesToSave.count;
            updatedCount = 0;
            zeroCount = 0;
            skipCount = 0;
            argumentCount = 0;
            filterCount = 0;
            cleanCount = 0;
        }
    }

    // L1 规则一次重载即生效，无需逐个视图应用。
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];

    NSMutableString *message = [NSMutableString stringWithFormat:@"已添加 %lu 条方法规则。",
                                (unsigned long)savedCount];
    if (updatedCount > 0) {
        [message appendFormat:@"\n• 重新启用 %lu 条已停用的旧规则", (unsigned long)updatedCount];
    }
    if (zeroCount > 0) {
        [message appendFormat:@"\n• 返回值置 0：%lu 条（去高度 / 占位）", (unsigned long)zeroCount];
    }
    if (argumentCount > 0) {
        [message appendFormat:@"\n• 修改参数：%lu 条（如 setHideRecommend: 传 YES）", (unsigned long)argumentCount];
    }
    if (filterCount > 0) {
        [message appendFormat:@"\n• 过滤广告条目：%lu 条（按 isAd/adType 等字段）", (unsigned long)filterCount];
    }
    if (cleanCount > 0) {
        [message appendFormat:@"\n• 自动清扫广告子视图：%lu 条（布局后生效）", (unsigned long)cleanCount];
    }
    if (skipCount > 0) {
        [message appendFormat:@"\n• 跳过调用：%lu 条", (unsigned long)skipCount];
    }
    if (skippedCount > 0) {
        [message appendFormat:@"\n跳过 %lu 条（重复 / 不支持）", (unsigned long)skippedCount];
    }
    [message appendString:@"\n已热重载；可在规则列表里继续调整参数。"];
    [self _showAlert:message host:host];
}

// ─── 广告 SDK 预设 / 网络层拦截 / 自动清扫入口 ───────────────────────────────

- (NSString *)_autoCleanSelectorForView:(UIView *)view {
    Class cls = view.class;
    if (!cls) return nil;

    // 系统类绝不能做“布局后全子树清扫”：一旦把 layoutSubviews 钩到 UIView /
    // UIImageView / UITableViewCell 这类公共基类上，App 里每次布局都会触发整棵
    // 子树的扫描与隐藏，主线程会被无限拖住，表现为点完弹窗后彻底卡死。
    NSString *className = NSStringFromClass(cls);
    if ([className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"] ||
        [className hasPrefix:@"WK"] || [className hasPrefix:@"NS"]) {
        return nil;
    }
    const char *imageName = class_getImageName(cls);
    if (imageName && strstr(imageName, "/System/Library/")) {
        return nil;
    }

    SEL candidates[] = { NSSelectorFromString(@"layoutSubviews"),
                         NSSelectorFromString(@"didMoveToSuperview") };
    for (NSUInteger i = 0; i < sizeof(candidates) / sizeof(SEL); i++) {
        SEL sel = candidates[i];
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        BOOL found = NO;
        for (unsigned int j = 0; j < count; j++) {
            if (method_getName(methods[j]) == sel) { found = YES; break; }
        }
        free(methods);
        if (found) return NSStringFromSelector(sel);
    }
    return nil;
}

- (void)_presentAdSDKPresetsWithHost:(UIViewController *)host {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSArray<FLEXingSDKPresence *> *presences = [FLEXingAdSDKPresets detectPresencesForBundle:bundleID];

    // 默认只显示「真实集成且尚未添加」的 SDK。
    NSMutableArray<FLEXingSDKPresence *> *integrated = [NSMutableArray array];
    for (FLEXingSDKPresence *presence in presences) {
        if (presence.isIntegrated) [integrated addObject:presence];
    }

    BOOL hasAnyPreset = NO;
    for (FLEXingSDKPresence *presence in presences) {
        if (presence.presets.count > 0) { hasAnyPreset = YES; break; }
    }
    if (!hasAnyPreset) {
        [self _showAlert:@"当前 App 未检测到可拦截的广告 SDK 方法（或签名暂不支持）。" host:host];
        return;
    }

    NSMutableString *message = [NSMutableString string];
    if (integrated.count == 0) {
        [message appendString:@"未检测到已集成的广告 SDK。\n可在「查看全部预设」里按 SDK 确认检测情况。"];
    } else {
        [message appendString:@"检测到以下 SDK（只显示尚未添加的预设）：\n"];
        for (FLEXingSDKPresence *presence in integrated) {
            [message appendFormat:@"• %@（%@）· 可添加 %lu 条 · 已添加 %ld 条\n",
                presence.displayName, [presence confidenceText],
                (unsigned long)presence.pendingPresets.count, (long)presence.addedCount];
        }
        [message appendString:@"\n将统一生成「跳过方法」规则，可在规则列表里逐条启停。"];
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"广告 SDK 一键拦截"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    __weak typeof(host) weakHost = host;
    BOOL hasPending = NO;
    for (FLEXingSDKPresence *presence in integrated) {
        if (presence.pendingPresets.count > 0) { hasPending = YES; break; }
    }
    if (hasPending) {
        NSMutableArray<NSDictionary<NSString *, id> *> *allPending = [NSMutableArray array];
        for (FLEXingSDKPresence *presence in integrated) {
            [allPending addObjectsFromArray:presence.pendingPresets];
        }
        [alert addAction:[UIAlertAction actionWithTitle:@"添加全部未添加项"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            __strong typeof(weakHost) strongHost = weakHost;
            if (!strongSelf || !strongHost) return;
            [strongSelf _commitAdSDKPresets:allPending host:strongHost];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"查看全部预设…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        __strong typeof(weakHost) strongHost = weakHost;
        if (!strongSelf || !strongHost) return;
        [strongSelf _presentAllSDKPresetsDetailWithPresences:presences host:strongHost];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self _presentSafely:alert onHost:host];
}

// 「查看全部预设」：每个 SDK 单独列出全部预设，已添加的标状态；点 SDK 可重新启用停用项。
- (void)_presentAllSDKPresetsDetailWithPresences:(NSArray<FLEXingSDKPresence *> *)presences
                                            host:(UIViewController *)host {
    NSMutableString *message = [NSMutableString stringWithString:@"全部 SDK 检测结果：\n"];
    for (FLEXingSDKPresence *presence in presences) {
        [message appendFormat:@"\n【%@】%@ · 类命中 %ld 个\n",
            presence.displayName, [presence confidenceText], (long)presence.classCount];
        if (presence.presets.count == 0) {
            [message appendString:@"  （无可安装预设）\n"];
            continue;
        }
        for (NSDictionary<NSString *, id> *preset in presence.presets) {
            NSString *state = [self _presetRuleState:preset bundleID:NSBundle.mainBundle.bundleIdentifier ?: @""];
            [message appendFormat:@"  · %@ %@ [%@]\n",
                [preset[@"isClassMethod"] boolValue] ? @"+" : @"-",
                preset[@"selector"], state];
        }
    }
    [message appendString:@"\n提示：已停用的规则可通过「添加全部未添加项」重新启用。"];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"全部广告 SDK 预设"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"重新启用已停用规则"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf _reactivateDisabledSDKRulesWithPresences:presences host:host];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self _presentSafely:alert onHost:host];
}

- (NSString *)_presetRuleState:(NSDictionary<NSString *, id> *)preset bundleID:(NSString *)bundleID {
    FLEXingRule *probe = [FLEXingRule newLocalRuleForBundle:bundleID];
    probe.layer = FLEXingRuleLayerL1;
    probe.className = preset[@"className"];
    probe.selector = preset[@"selector"];
    probe.isClassMethod = [preset[@"isClassMethod"] boolValue];
    NSString *key = [probe deduplicationKey];
    if (key.length == 0) return @"无效";

    for (FLEXingRule *rule in [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID]) {
        if ([[rule deduplicationKey] isEqualToString:key]) {
            return rule.enabled ? @"已添加·启用中" : @"已添加·已停用";
        }
    }
    return @"未添加";
}

- (void)_reactivateDisabledSDKRulesWithPresences:(NSArray<FLEXingSDKPresence *> *)presences
                                            host:(UIViewController *)host {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSMutableArray<FLEXingRule *> *rulesToSave = [NSMutableArray array];
    for (FLEXingSDKPresence *presence in presences) {
        for (NSDictionary<NSString *, id> *preset in presence.presets) {
            FLEXingRule *probe = [FLEXingRule newLocalRuleForBundle:bundleID];
            probe.layer = FLEXingRuleLayerL1;
            probe.className = preset[@"className"];
            probe.selector = preset[@"selector"];
            probe.isClassMethod = [preset[@"isClassMethod"] boolValue];
            NSString *key = [probe deduplicationKey];
            if (key.length == 0) continue;
            for (FLEXingRule *rule in [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID]) {
                if ([[rule deduplicationKey] isEqualToString:key] && !rule.enabled) {
                    rule.enabled = YES;
                    [rulesToSave addObject:rule];
                    break;
                }
            }
        }
    }
    NSUInteger reactivated = 0;
    if (rulesToSave.count > 0 &&
        [[FLEXingRuleStore sharedStore] saveLocalRulesMerged:rulesToSave error:nil]) {
        reactivated = rulesToSave.count;
    }
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
    [self _showAlert:reactivated > 0
        ? [NSString stringWithFormat:@"已重新启用 %lu 条广告 SDK 规则。", (unsigned long)reactivated]
        : @"没有已停用的广告 SDK 规则。"
                  host:host];
}

- (void)_commitAdSDKPresets:(NSArray<NSDictionary<NSString *, id> *> *)presets
                       host:(UIViewController *)host {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSArray<FLEXingRule *> *existingRules =
        [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID];

    NSMutableArray<FLEXingRule *> *rulesToSave = [NSMutableArray array];
    NSUInteger savedCount = 0;
    NSUInteger reactivatedCount = 0;
    NSUInteger skippedCount = 0;
    for (NSDictionary *preset in presets) {
        NSString *className = preset[@"className"];
        NSString *selector = preset[@"selector"];
        if (className.length == 0 || selector.length == 0) continue;

        FLEXingRule *rule = [self draftL1RuleFromClass:className
                                              selector:selector
                                         isClassMethod:[preset[@"isClassMethod"] boolValue]
                                          typeEncoding:preset[@"typeEncoding"] ?: @""
                                              bundleID:bundleID];
        if (!rule) continue;
        rule.action = FLEXingRuleActionSkip;
        rule.valueType = FLEXingRuleValueTypeVoid;
        rule.value = nil;
        // 2026-12-09：预设可声明「返回 YES」（如 disableLaunchingAD: / isNeedSkipStartAd），
        // 其余保持 Skip（BOOL 方法 Skip = 返回 NO，对象方法 = nil，void = 不执行）。
        if ([preset[@"returnBool"] isKindOfClass:NSNumber.class]) {
            rule.action = FLEXingRuleActionReturnValue;
            rule.valueType = FLEXingRuleValueTypeBoolean;
            rule.value = [preset[@"returnBool"] boolValue] ? @"1" : @"0";
        }
        rule.name = [NSString stringWithFormat:@"拦截 %@ %@", preset[@"sdk"], selector];

        FLEXingRule *existingRule = nil;
        for (FLEXingRule *existing in existingRules) {
            if ([[existing deduplicationKey] isEqualToString:[rule deduplicationKey]]) {
                existingRule = existing;
                break;
            }
        }
        if (existingRule) {
            if (existingRule.enabled) { skippedCount++; continue; }
            rule.ruleUUID = existingRule.ruleUUID;
            rule.enabled = YES;
            reactivatedCount++;
        }
        [rulesToSave addObject:rule];
    }

    if (rulesToSave.count > 0) {
        if ([[FLEXingRuleStore sharedStore] saveLocalRulesMerged:rulesToSave error:nil]) {
            savedCount = rulesToSave.count;
        } else {
            skippedCount += rulesToSave.count;
            reactivatedCount = 0;
        }
    }

    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
    NSMutableString *message = [NSMutableString stringWithFormat:
        @"已添加 %lu 条广告 SDK 拦截规则。", (unsigned long)savedCount];
    if (reactivatedCount > 0) {
        [message appendFormat:@"\n重新启用 %lu 条已停用规则。", (unsigned long)reactivatedCount];
    }
    if (skippedCount > 0) {
        [message appendFormat:@"\n跳过 %lu 条已存在的规则。", (unsigned long)skippedCount];
    }
    [self _showAlert:message host:host];
}

/// WKWebView 内 DOM 广告定位：FLEX 选不到 WKCompositingView 以下，
/// 改用刚才点选广告的屏幕坐标做 elementFromPoint，拿到精确 CSS 选择器，
/// 然后由 _saveWebAdRuleWithSelector: 存成一条可见的 HideWebAd 规则。
/// 探测不收集/写入域名，也不创建或启用域名拦截规则。
- (void)_probeWebAdsWithHost:(UIViewController *)host {
    CGPoint point = self.lastSelectionScreenPoint;
    if (point.x < 0 || point.y < 0) {
        [self _showAlert:@"请先在广告所在位置点一下（FLEX 视图选择器会选中 WKCompositingView），再点「＋ 添加到规则 → 探测网页广告 → 存为规则」。\n探针需要这个坐标才能在网页里命中真实广告元素。" host:host];
        return;
    }

    __weak typeof(self) weakSelf = self;
    [FLEXingNetworkAdBlocker probeAdAtScreenPoint:point
        completion:^(NSArray<NSDictionary *> *candidates, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (candidates.count == 0) {
            [strongSelf _showAlert:[NSString stringWithFormat:
                @"探测失败：%@\n\n请确认：① 在广告真正显示时点选了广告位置；② 页面由 WKWebView 渲染（原生广告请改用视图选择器）。",
                error.localizedDescription ?: @"该坐标没有命中可用网页元素"] host:host];
            return;
        }

        // 命中元素 + 最多 3 层祖先，由用户挑隐藏哪一层：一次只存一条选择器，避免误伤正文。
        NSArray<NSDictionary *> *options = [candidates subarrayWithRange:
            NSMakeRange(0, MIN((NSUInteger)4, candidates.count))];
        NSMutableString *detail = [NSMutableString string];
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"网页广告探测 → 存为规则"
            message:@"选择要隐藏的层级，选中后自动写入一条可见规则"
            preferredStyle:UIAlertControllerStyleActionSheet];
        for (NSUInteger i = 0; i < options.count; i++) {
            NSDictionary *c = options[i];
            NSString *sel = c[@"selector"];
            if (![sel isKindOfClass:NSString.class] || sel.length == 0) continue;
            NSDictionary *rect = [c[@"rect"] isKindOfClass:NSDictionary.class] ? c[@"rect"] : @{};
            NSString *title = [NSString stringWithFormat:@"%lu. <%@> %@×%@  %@",
                (unsigned long)(i + 1), c[@"tag"] ?: @"?", rect[@"w"] ?: @"?", rect[@"h"] ?: @"?",
                sel.length > 34 ? [[sel substringToIndex:34] stringByAppendingString:@"…"] : sel];
            [detail appendFormat:@"%lu. %@\n", (unsigned long)(i + 1), sel];
            [sheet addAction:[UIAlertAction actionWithTitle:title
                style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf) return;
                [innerSelf _saveWebAdRuleWithSelector:sel host:host];
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消（不写规则）"
            style:UIAlertActionStyleCancel handler:nil]];
        sheet.message = [NSString stringWithFormat:@"选择要隐藏的层级（存为规则）：\n%@", detail];
        [strongSelf _presentSafely:sheet onHost:host];
    }];
}

/// 探测结果落成一条真正可见、可导出、可禁用的规则（action=HideWebAd）。
/// 选择器写进 adFilterKeys，规则库是唯一权威源：重启后仍生效，
/// 也能随规则 JSON 一起导出/分享。绝不创建或启用域名拦截规则。
- (void)_saveWebAdRuleWithSelector:(NSString *)selector host:(UIViewController *)host {
    if (selector.length == 0) return;
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    FLEXingRule *existing = nil;
    for (FLEXingRule *r in [store localRulesForBundle:bundleID]) {
        if (r.action == FLEXingRuleActionHideWebAd) { existing = r; break; }
    }
    FLEXingRule *rule = existing ? [existing copy] : [FLEXingRule newLocalRuleForBundle:bundleID];
    if (!existing) {
        rule.layer = FLEXingRuleLayerL1;
        rule.className = @"FLEXingWebAdHider";   // 虚拟类标识，不参与任何 hook
        rule.selector = @"hideWebAd";
        rule.typeEncoding = @"v@:";
        rule.action = FLEXingRuleActionHideWebAd;
        rule.valueType = FLEXingRuleValueTypeVoid;
        rule.name = @"网页广告隐藏（WKWebView DOM）";
    }
    // 多次探测累积选择器；同一条不重复写。
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *p in [rule.adFilterKeys componentsSeparatedByString:@","]) {
        NSString *t = [p stringByTrimmingCharactersInSet:
                       NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (t.length > 0 && ![parts containsObject:t] && parts.count < 30) [parts addObject:t];
    }
    if (![parts containsObject:selector]) [parts addObject:selector];
    rule.adFilterKeys = [parts componentsJoinedByString:@", "];
    rule.enabled = YES;
    rule.note = @"由「探测网页广告 → 存为规则」写入：adFilterKeys 为精确 CSS 选择器，只隐藏 DOM 元素，不拦截任何域名。";
    [store saveLocalRule:rule error:nil];
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];

    [self _showAlert:[NSString stringWithFormat:
        @"已存为规则「网页广告隐藏（WKWebView DOM）」\n\n选择器：%@\n累计 %lu 条。\n\n查看/修改：FLEX 工具栏 → 测试台 → 选中当前 App → 规则列表（可禁用、改选择器、删除）；或在「导入导出」页随规则 JSON 一起导出。\n\n只开启 H5 CSS 隐藏，域名拦截不会被自动开启。误伤正文点「清除网页广告规则」。",
        selector, (unsigned long)parts.count] host:host];
}

/// 清空并停用网页广告规则（保留条目方便重新启用），域名拦截不受影响。
- (void)_clearWebAdRulesWithHost:(UIViewController *)host {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    NSUInteger count = 0;
    for (FLEXingRule *r in [store localRulesForBundle:bundleID]) {
        if (r.action != FLEXingRuleActionHideWebAd) continue;
        FLEXingRule *rule = [r copy];
        rule.adFilterKeys = nil;
        rule.enabled = NO;
        [store saveLocalRule:rule error:nil];
        count++;
    }
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
    [self _showAlert:[NSString stringWithFormat:
        @"已清空并停用 %lu 条网页广告规则，CSS 注入已关闭。\n规则条目仍在规则列表里，可手动删除或重新启用。\n域名拦截不受影响。\n当前页面可能需要刷新才会恢复被隐藏的元素。",
        (unsigned long)count] host:host];
}

// ─── 辅助：从最顶层非FLEX视图生成L2草稿并弹出编辑器 ─────────────────────────

- (void)_presentDraftFromTopViewViaHost:(__kindof UITableViewController *)host {
    // 找 keyWindow 最顶层的非 FLEX / 非 FlexPatch 视图
    UIWindow *keyWindow = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow) { keyWindow = w; break; }
    }
    if (!keyWindow) {
        [self _showAlert:@"无法获取 keyWindow" host:host]; return;
    }

    UIView *target = [self _topNonFLEXViewInView:keyWindow];
    if (!target) {
        [self _showAlert:@"未找到合适的目标视图" host:host]; return;
    }

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    FLEXingRule *draft = [self draftL2RuleFromView:target bundleID:bundleID];

    // 弹出规则详情编辑器（isNew=YES，让用户确认后保存）
    FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
        initWithRule:draft bundleID:bundleID isNew:YES];
    detail.onSaved = ^(FLEXingRule *rule) {
        [[FLEXingRuleInstaller sharedInstaller] reloadRules];
    };
    if (host.navigationController) {
        [host.navigationController pushViewController:detail animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:detail];
        [(UIViewController *)host presentViewController:nav animated:YES completion:nil];
    }
}

- (UIView *)_topNonFLEXViewInView:(UIView *)view {
    // 深度优先，返回最深的非 FLEX 叶子视图
    for (UIView *sub in view.subviews.reverseObjectEnumerator) {
        NSString *cls = NSStringFromClass([sub class]);
        if ([cls hasPrefix:@"FLEX"] || [cls hasPrefix:@"FLEXing"] || [cls hasPrefix:@"FlexPatch"]) {
            continue;
        }
        UIView *deeper = [self _topNonFLEXViewInView:sub];
        if (deeper) return deeper;
    }
    NSString *selfCls = NSStringFromClass([view class]);
    if ([selfCls hasPrefix:@"FLEX"] || [selfCls hasPrefix:@"FLEXing"] || [selfCls hasPrefix:@"FlexPatch"]) {
        return nil;
    }
    return view;
}

// 从 action sheet / alert 的回调里直接 present 会撞上转场中间态：控制器还在
// 收起动画里，新页面要么弹不出来，要么布局异常、按钮点不动。统一走这里：
// 宿主已有模态时延迟到收起完成，再在“最上层且未被 dismiss 的控制器”上呈现。
- (void)_presentSafely:(UIViewController *)viewController onHost:(UIViewController *)host {
    if (!viewController || !host) return;
    // 所有自定义页面都从这里（或 push）进 FLEX 的导航层。顺手把共享的导航栏 /
    // 工具栏统一成独立 appearance，FLEX 原生页面上的按钮也不会再被宿主 App 的
    // 全局字体 / 透明前景色影响。
    FLEXingStyleNavigationBar(host.navigationController.navigationBar);
    FLEXingStyleToolbarView(host.navigationController.toolbar);
    if (!host.presentedViewController) {
        [host presentViewController:viewController animated:YES completion:^{
            FLEXingApplyUniformAppearanceToPresented(viewController);
        }];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *presenter = host;
        while (presenter.presentedViewController &&
               !presenter.presentedViewController.isBeingDismissed) {
            presenter = presenter.presentedViewController;
        }
        [presenter presentViewController:viewController animated:YES completion:^{
            FLEXingApplyUniformAppearanceToPresented(viewController);
        }];
    });
}

- (void)_showAlert:(NSString *)msg host:(UIViewController *)host {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"FlexPatch" message:msg
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self _presentSafely:alert onHost:host];
}

// ─── 入口1：视图选择器 → L2 规则草稿 ─────────────────────────────────────────

- (FLEXingRule *)draftL2RuleFromView:(UIView *)view bundleID:(NSString *)bundleID {
    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:bundleID];
    rule.layer    = FLEXingRuleLayerL2;
    rule.action   = FLEXingRuleActionHidden;  // 默认动作
    rule.className = NSStringFromClass([view class]);

    // 自动填充祖先签名
    NSMutableArray *ancestors = [NSMutableArray array];
    UIView *current = view.superview;
    NSInteger depth = 0;
    while (current && depth < 4) {
        [ancestors addObject:NSStringFromClass([current class])];
        current = current.superview;
        depth++;
    }
    rule.ancestorSignature = [ancestors componentsJoinedByString:@">"];

    // 窗口类
    UIWindow *window = view.window;
    if (window) rule.windowClass = NSStringFromClass([window class]);

    // 同级同类索引：A/B/C/D 类名完全一致时，仅靠类名 + 祖先链无法区分，
    // 必须按"在同类兄弟中的顺序"匹配，否则隐藏 C 会把其它几个一起隐藏。
    NSInteger sameClassIndex = 0;
    NSInteger sameClassCount = 0;
    if (view.superview) {
        NSString *viewClass = NSStringFromClass([view class]);
        BOOL reachedView = NO;
        for (UIView *sibling in view.superview.subviews) {
            if (![NSStringFromClass([sibling class]) isEqualToString:viewClass]) continue;
            if (sibling == view) {
                sameClassIndex = sameClassCount;
                reachedView = YES;
            }
            sameClassCount++;
        }
        if (!reachedView) sameClassIndex = 0;
    }
    rule.sameClassIndex = sameClassIndex;
    rule.siblingIndexTargeting = (sameClassCount > 1);

    // 选中元素生成的规则默认只作用于这个位置：className 单独匹配会命中外层
    // 同类视图，把整层 UI 一起隐藏掉。
    rule.preciseTargeting = YES;

    // name 默认用类名
    rule.name = [NSString stringWithFormat:@"隐藏 %@", rule.className];
    rule.recoverable = YES;
    return rule;
}

// ─── 入口2：Heap Objects 实例 → 方法列表 ─────────────────────────────────────

- (NSArray<NSDictionary *> *)methodListForObject:(id)object {
    if (!object) return @[];
    return [self methodListForClassName:NSStringFromClass([object class])];
}

// ─── 入口3：类名 → 方法列表 ──────────────────────────────────────────────────

- (NSArray<NSDictionary *> *)methodListForClassName:(NSString *)className {
    Class cls = objc_getClass(className.UTF8String);
    if (!cls) return @[];

    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];

    // 实例方法
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    for (unsigned int i = 0; i < count; i++) {
        SEL sel = method_getName(methods[i]);
        const char *enc = method_getTypeEncoding(methods[i]);
        NSString *selStr = NSStringFromSelector(sel);
        NSString *encStr = enc ? [NSString stringWithUTF8String:enc] : @"";
        [result addObject:@{
            @"selector":     selStr,
            @"typeEncoding": encStr,
            @"isClassMethod": @NO,
            @"className":    className,
            @"display":      [NSString stringWithFormat:@"- %@", selStr],
            @"subtitle":     [NSString stringWithFormat:@"%@ • %@", className,
                              [FLEXingUnitEngine readableDescriptionForTypeEncoding:encStr]],
        }];
    }
    free(methods);

    // 类方法（元类）
    Class meta = object_getClass(cls);
    Method *classMethods = class_copyMethodList(meta, &count);
    for (unsigned int i = 0; i < count; i++) {
        SEL sel = method_getName(classMethods[i]);
        const char *enc = method_getTypeEncoding(classMethods[i]);
        NSString *selStr = NSStringFromSelector(sel);
        NSString *encStr = enc ? [NSString stringWithUTF8String:enc] : @"";
        [result addObject:@{
            @"selector":     selStr,
            @"typeEncoding": encStr,
            @"isClassMethod": @YES,
            @"className":    className,
            @"display":      [NSString stringWithFormat:@"+ %@", selStr],
            @"subtitle":     [NSString stringWithFormat:@"%@ • %@", className,
                              [FLEXingUnitEngine readableDescriptionForTypeEncoding:encStr]],
        }];
    }
    free(classMethods);

    // 按 selector 名排序
    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"selector"] localizedCaseInsensitiveCompare:b[@"selector"]];
    }];
    return result;
}

// ─── 入口4：方法列表行 → L1 规则草稿（最短路径） ──────────────────────────────

- (FLEXingRule *)draftL1RuleFromClass:(NSString *)className
                             selector:(NSString *)selector
                        isClassMethod:(BOOL)isClassMethod
                         typeEncoding:(NSString *)typeEncoding
                             bundleID:(NSString *)bundleID {
    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:bundleID];
    rule.layer         = FLEXingRuleLayerL1;
    rule.className     = className;
    rule.selector      = selector;
    rule.isClassMethod = isClassMethod;
    rule.typeEncoding  = typeEncoding;
    rule.action        = FLEXingRuleActionSkip;    // 默认 skip，用户可改
    // 值类型跟随方法真实签名，而不是一律 void：用户改成「覆盖返回值」时
    // 直接得到 BOOL/整数等正确的输入形式与默认值。
    rule.valueType     = FLEXingRuleValueTypeForTypeEncoding(typeEncoding);
    rule.value         = FLEXingRuleDefaultValueForValueType(rule.valueType);
    rule.name          = [NSString stringWithFormat:@"%@ %@", isClassMethod ? @"+" : @"-", selector];

    // 阶段1：自动检查签名是否支持
    NSString *unsupported = [FLEXingUnitEngine unsupportedReasonForTypeEncoding:typeEncoding];
    if (unsupported) {
        rule.installStatus = [NSString stringWithFormat:@"⚠ %@", unsupported];
    }
    // abiValidated 默认 YES：typeEncoding 来自运行时 method_getTypeEncoding，签名可靠。
    // 与 Manager 快速新建页一致，避免新建规则因未验证而不生效。
    rule.abiValidated = YES;
    return rule;
}

// ─── FlexPatch 批量添加：从 FLEX 元素详情页选中的条目生成规则草稿列表 ─────────

+ (void)batchAddRuleDrafts:(NSArray<NSDictionary *> *)drafts
        fromViewController:(UIViewController *)host {
    if (drafts.count == 0 || !host) return;

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    FLEXingRuleBridge *bridge = [FLEXingRuleBridge sharedBridge];

    NSMutableArray<FLEXingRule *> *rules = [NSMutableArray array];
    for (NSDictionary *draft in drafts) {
        NSUInteger kind = [draft[@"kind"] unsignedIntegerValue];
        NSString *className = draft[@"className"] ?: @"";
        NSString *name = draft[@"name"] ?: @"";
        if (className.length == 0 || name.length == 0) continue;

        FLEXingRule *rule = nil;
        // FLEXMetadataKindMethods = 4, FLEXMetadataKindClassMethods = 5
        if (kind == 4 || kind == 5) {
            // L1 方法 Hook：name 是方法描述，尝试从中解析出实际 selector
            // FLEXMethod.description 格式通常是 "-methodName:" 或 "+methodName:"
            NSString *sel = name;
            BOOL isClass = kind == 5;
            if ([sel hasPrefix:@"-"] || [sel hasPrefix:@"+"]) {
                isClass = [sel hasPrefix:@"+"];
                sel = [sel substringFromIndex:1];
                // 去除开头空格
                while ([sel hasPrefix:@" "]) sel = [sel substringFromIndex:1];
            }
            rule = [bridge draftL1RuleFromClass:className
                                       selector:sel
                                  isClassMethod:isClass
                                   typeEncoding:draft[@"typeEncoding"] ?: @""
                                       bundleID:bundleID];
        } else {
            // L2 属性/Ivar/Shortcuts：生成元素规则，默认 hidden
            rule = [FLEXingRule newLocalRuleForBundle:bundleID];
            rule.layer     = FLEXingRuleLayerL2;
            rule.className = className;
            rule.selector  = name;
            rule.action    = FLEXingRuleActionHidden;
            rule.name      = [NSString stringWithFormat:@"隐藏 %@.%@", className, name];
        }
        if (rule) [rules addObject:rule];
    }

    if (rules.count == 0) {
        // 不再静默返回：让用户知道是“一条都没生成”，而不是按钮没反应。
        dispatch_async(dispatch_get_main_queue(), ^{
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"批量添加"
                                 message:@"未生成任何规则：所选条目的类名或方法名为空。"
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [host presentViewController:alert animated:YES completion:nil];
        });
        return;
    }

    // 推入 FLEXingImportPreviewViewController（仅独立 App 编译了该类），否则直接保存并提示
    Class previewClass = NSClassFromString(@"FLEXingImportPreviewViewController");
    SEL initSel = NSSelectorFromString(@"initWithRules:sourceName:skippedCount:");
    if (previewClass && [previewClass instancesRespondToSelector:initSel]) {
        id preview = ((id(*)(id,SEL,NSArray *,NSString *,NSUInteger))
            [[previewClass alloc] methodForSelector:initSel])(
                [previewClass alloc], initSel, rules, @"FLEX 元素批量选取", 0);
        [host.navigationController pushViewController:preview animated:YES];
        return;
    }

    // 注入侧兜底：整批规则一次合并落盘，并放到后台执行。
    // 之前逐条 saveLocalRule 会在主线程反复序列化整表 + 写诊断文件，条数一多就
    // 表现为「点了添加所选没反应」或长时间卡死。
    NSArray<FLEXingRule *> *rulesToSave = [rules copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *saveError = nil;
        BOOL savedOK = [[FLEXingRuleStore sharedStore] saveLocalRulesMerged:rulesToSave
                                                                      error:&saveError];
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *presenter = host.presentedViewController ?: host;
            if (!presenter.view.window) return;
            NSString *message = savedOK
                ? [NSString stringWithFormat:@"成功添加 %lu 条规则，重启目标 App 后生效。",
                   (unsigned long)rulesToSave.count]
                : (saveError.localizedDescription ?: @"规则保存失败");
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"已添加到规则"
                                 message:message
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [presenter presentViewController:alert animated:YES completion:nil];
        });
    });
}

// ─── 全局广告探索入口（FLEX 底部工具栏「ads」）────────────────────────────────

+ (void)presentGlobalAdScoutFromHost:(UIViewController *)host {
    if (!host) return;
    Class scoutClass = NSClassFromString(@"FLEXingGlobalAdScoutController");
    if (!scoutClass) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"全局广告探索"
                             message:@"当前版本未包含全局探索模块，请更新 FLEXing 后重试。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [host presentViewController:alert animated:YES completion:nil];
        return;
    }

    // 直接引用同 dylib 内已声明的类方法；NSClassFromString 仅用于给出友好提示。
    UIViewController *scout = [FLEXingGlobalAdScoutController scoutController];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:scout];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    [host presentViewController:nav animated:YES completion:nil];
}

@end
