//
//  FLEXingPatchListViewController.m
//  FLEXingManager
//

#import "FLEXingPatchListViewController.h"
#import "FLEXingAppsViewController.h"
#import "FLEXingSubscriptionsViewController.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Patches/FLEXingRuleEditorController.h"
#import "../Patches/FLEXingHitStats.h"

static NSString * const FLEXingBundleIDKey = @"bundleID";
static NSString * const FLEXingAppNameKey = @"appName";
static NSString * const FLEXingRulesKey = @"rules";
static NSString * const FLEXingCollapsedSectionsKey = @"FLEXingCollapsedRuleSections";

/// 开关记录 ruleUUID，避免按 row 定位在排序/刷新后错位。
@interface FLEXingRuleSwitch : UISwitch
@property (nonatomic, copy) NSString *ruleUUID;
@end

@implementation FLEXingRuleSwitch
@end

/// 分组头：右侧箭头是收纳该应用规则的「抽屉」，点击整行即可展开/收起。
@interface FLEXingRuleSectionHeaderView : UITableViewHeaderFooterView
@property (nonatomic, strong) UILabel *flexTitleLabel;
@property (nonatomic, strong) UILabel *flexDetailLabel;
@property (nonatomic, strong) UIImageView *flexChevronView;
@property (nonatomic, strong) UIButton *flexMenuButton;
@property (nonatomic, copy) NSString *bundleID;
- (void)configureWithTitle:(NSString *)title
                    detail:(NSString *)detail
                 collapsed:(BOOL)collapsed
              showsChevron:(BOOL)showsChevron;
@end

@implementation FLEXingRuleSectionHeaderView

- (instancetype)initWithReuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithReuseIdentifier:reuseIdentifier];
    if (self) {
        self.contentView.backgroundColor = UIColor.systemGroupedBackgroundColor;

        _flexTitleLabel = [[UILabel alloc] init];
        _flexTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _flexTitleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _flexTitleLabel.textColor = UIColor.secondaryLabelColor;
        _flexTitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        _flexDetailLabel = [[UILabel alloc] init];
        _flexDetailLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _flexDetailLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
        _flexDetailLabel.textColor = UIColor.tertiaryLabelColor;
        _flexDetailLabel.textAlignment = NSTextAlignmentRight;
        [_flexDetailLabel setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                         forAxis:UILayoutConstraintAxisHorizontal];

        _flexChevronView = [[UIImageView alloc] init];
        _flexChevronView.translatesAutoresizingMaskIntoConstraints = NO;
        _flexChevronView.tintColor = UIColor.tertiaryLabelColor;
        _flexChevronView.contentMode = UIViewContentModeCenter;

        _flexMenuButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _flexMenuButton.translatesAutoresizingMaskIntoConstraints = NO;
        _flexMenuButton.showsMenuAsPrimaryAction = YES;
        _flexMenuButton.tintColor = UIColor.tertiaryLabelColor;
        [_flexMenuButton setImage:[UIImage systemImageNamed:@"ellipsis"] forState:UIControlStateNormal];
        _flexMenuButton.accessibilityLabel = @"应用操作";

        [self.contentView addSubview:_flexTitleLabel];
        [self.contentView addSubview:_flexDetailLabel];
        [self.contentView addSubview:_flexChevronView];
        [self.contentView addSubview:_flexMenuButton];

        [NSLayoutConstraint activateConstraints:@[
            [_flexTitleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],
            [_flexTitleLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],

            [_flexDetailLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_flexTitleLabel.trailingAnchor constant:8],
            [_flexDetailLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],

            [_flexChevronView.leadingAnchor constraintEqualToAnchor:_flexDetailLabel.trailingAnchor constant:6],
            [_flexChevronView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_flexChevronView.widthAnchor constraintEqualToConstant:16],
            [_flexChevronView.heightAnchor constraintEqualToConstant:16],

            [_flexMenuButton.leadingAnchor constraintEqualToAnchor:_flexChevronView.trailingAnchor constant:2],
            [_flexMenuButton.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-8],
            [_flexMenuButton.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_flexMenuButton.widthAnchor constraintEqualToConstant:32],
            [_flexMenuButton.heightAnchor constraintEqualToConstant:44],
        ]];
    }
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.bundleID = nil;
    self.flexMenuButton.menu = nil;
}

- (void)configureWithTitle:(NSString *)title
                    detail:(NSString *)detail
                 collapsed:(BOOL)collapsed
              showsChevron:(BOOL)showsChevron {
    self.flexTitleLabel.text = title;
    self.flexDetailLabel.text = detail;
    self.flexChevronView.hidden = !showsChevron;
    self.flexMenuButton.hidden = !showsChevron;
    self.flexChevronView.image = [UIImage systemImageNamed:(collapsed ? @"chevron.right" : @"chevron.down")];
    // 收起后整行变淡，方便快速扫视哪些应用已收纳
    self.flexTitleLabel.textColor = collapsed ? UIColor.tertiaryLabelColor : UIColor.secondaryLabelColor;
}
@end

// 筛选顺序即界面分段顺序（「全部」由 selectedSegmentIndex == 0 表示）。
static NSArray<NSNumber *> *FLEXingCategoryFilterOrder(void) {
    static NSArray<NSNumber *> *order;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        order = @[@(FLEXingRuleCategoryElement),
                  @(FLEXingRuleCategoryLayout),
                  @(FLEXingRuleCategoryMethod),
                  @(FLEXingRuleCategoryLaunch)];
    });
    return order;
}

@interface FLEXingPatchListViewController () <UISearchResultsUpdating, UISearchBarDelegate,
    UITableViewDragDelegate, UITableViewDropDelegate, UIGestureRecognizerDelegate>

@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, copy) NSString *query;
@property (nonatomic, copy) NSArray<FLEXingRule *> *allRules;
@property (nonatomic, copy) NSArray<NSDictionary *> *sections;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *appNames;
@property (nonatomic, strong) UILabel *summaryLabel;
@property (nonatomic, strong) UISegmentedControl *categoryControl;
@property (nonatomic, assign) NSInteger categoryFilterIndex;
@property (nonatomic, assign) NSUInteger reloadGeneration;
// 分组收纳：记录已收起的 bundleID，持久化到 NSUserDefaults
@property (nonatomic, strong) NSMutableSet<NSString *> *collapsedBundleIDs;
// 长按分组头拖动排序
@property (nonatomic, strong) UILongPressGestureRecognizer *sectionReorderGesture;
@property (nonatomic, copy) NSString *draggingSectionBundleID;
@property (nonatomic, assign) NSInteger pendingSectionTargetIndex;
// 长按排序松手后短时间内忽略分组头点击，避免“拖完顺带收起”
@property (nonatomic, assign) NSTimeInterval lastSectionReorderEndTime;
// 多选编辑模式
@property (nonatomic, strong) UIBarButtonItem *selectBarButton;
@property (nonatomic, strong) UIBarButtonItem *doneBarButton;
@property (nonatomic, strong) UIBarButtonItem *enableSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *disableSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *deleteSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *setActionSelectedButton;
/// bundleID → (ruleUUID → 命中快照)，跨进程从各 App 容器读取。
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary<NSString *, NSDictionary<NSString *, id> *> *> *hitStatsByBundle;

- (void)setupHeaderView;
- (void)categoryChanged:(UISegmentedControl *)sender;
- (void)subscriptionsTapped;
- (BOOL)hasActiveFilter;

@end

@implementation FLEXingPatchListViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"规则";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;

    // 分组头抽屉 + 长按拖动排序
    [self.tableView registerClass:FLEXingRuleSectionHeaderView.class
        forHeaderFooterViewReuseIdentifier:@"AppHeader"];
    self.tableView.dragInteractionEnabled = YES;
    self.tableView.dragDelegate = self;
    self.tableView.dropDelegate = self;

    self.collapsedBundleIDs = [NSMutableSet set];
    NSArray *collapsed = [[NSUserDefaults standardUserDefaults] arrayForKey:FLEXingCollapsedSectionsKey];
    for (id item in collapsed) {
        if ([item isKindOfClass:NSString.class] && [item length] > 0) {
            [self.collapsedBundleIDs addObject:item];
        }
    }

    self.sectionReorderGesture = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleSectionReorder:)];
    self.sectionReorderGesture.minimumPressDuration = 0.4;
    // 不吞掉触摸，避免影响行拖动和单击
    self.sectionReorderGesture.cancelsTouchesInView = NO;
    self.sectionReorderGesture.delegate = self;
    [self.tableView addGestureRecognizer:self.sectionReorderGesture];

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"搜索规则、类名或应用";
    self.searchController.searchBar.delegate = self;
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                             target:self
                             action:@selector(addTapped)];
    // 订阅与导入属于规则工作流，放到左上角，避免底部再占用一个 Tab。
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"arrow.down.circle"]
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(subscriptionsTapped)];
    self.navigationItem.leftBarButtonItem.accessibilityLabel = @"订阅与导入";

    // 多选编辑模式：右上角"选择"/"完成"互换，底部工具栏批量删除
    self.selectBarButton = [[UIBarButtonItem alloc]
        initWithTitle:@"选择" style:UIBarButtonItemStylePlain
               target:self action:@selector(enterSelectMode)];
    self.doneBarButton = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(exitSelectMode)];
    self.enableSelectedButton = [[UIBarButtonItem alloc]
        initWithTitle:@"启用" style:UIBarButtonItemStylePlain
               target:self action:@selector(enableSelectedRules)];
    self.disableSelectedButton = [[UIBarButtonItem alloc]
        initWithTitle:@"停用" style:UIBarButtonItemStylePlain
               target:self action:@selector(disableSelectedRules)];
    self.deleteSelectedButton = [[UIBarButtonItem alloc]
        initWithTitle:@"删除" style:UIBarButtonItemStylePlain
               target:self action:@selector(deleteSelectedRules)];
    self.deleteSelectedButton.tintColor = UIColor.systemRedColor;

    self.setActionSelectedButton = [[UIBarButtonItem alloc]
        initWithTitle:@"设置动作" style:UIBarButtonItemStylePlain
               target:self action:@selector(setActionForSelectedRules)];
    self.setActionSelectedButton.enabled = NO;

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                      target:self action:@selector(addTapped)],
        self.selectBarButton,
    ];

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];

    [self setupHeaderView];
    [self reloadRules];
    [self loadAppNames];

    // 注入侧写入规则后由 AppDelegate 转发：前台时自动刷新列表，无需手动下拉。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(rulesDidSync:)
                                                 name:FLEXingManagerRulesDidSyncNotification
                                               object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - 多选编辑模式

- (void)enterSelectMode {
    [self.tableView setEditing:YES animated:YES];

    self.navigationItem.rightBarButtonItems = @[self.doneBarButton];
    self.navigationItem.leftBarButtonItem = nil;

    self.toolbarItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],
        self.enableSelectedButton,
        self.disableSelectedButton,
        self.deleteSelectedButton,
        self.setActionSelectedButton,
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],
    ];
    [self.navigationController setToolbarHidden:NO animated:YES];
    [self updateDeleteButtonTitle];
}

- (void)exitSelectMode {
    [self.tableView setEditing:NO animated:YES];

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                      target:self action:@selector(addTapped)],
        self.selectBarButton,
    ];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"arrow.down.circle"]
                style:UIBarButtonItemStylePlain
               target:self action:@selector(subscriptionsTapped)];
    self.navigationItem.leftBarButtonItem.accessibilityLabel = @"订阅与导入";
    [self.navigationController setToolbarHidden:YES animated:YES];
}

- (void)updateDeleteButtonTitle {
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows ?: @[];
    BOOL hasSelection = selected.count > 0;
    NSString *suffix = hasSelection
        ? [NSString stringWithFormat:@"（%lu）", (unsigned long)selected.count] : @"";

    self.enableSelectedButton.title = [@"启用" stringByAppendingString:suffix];
    self.disableSelectedButton.title = [@"停用" stringByAppendingString:suffix];
    self.deleteSelectedButton.title = [@"删除" stringByAppendingString:suffix];

    self.enableSelectedButton.enabled = hasSelection;
    self.disableSelectedButton.enabled = hasSelection;
    self.deleteSelectedButton.enabled = hasSelection;
    self.setActionSelectedButton.enabled = hasSelection;
}

- (NSArray<FLEXingRule *> *)selectedRules {
    NSMutableArray<FLEXingRule *> *result = [NSMutableArray array];
    for (NSIndexPath *indexPath in self.tableView.indexPathsForSelectedRows ?: @[]) {
        FLEXingRule *rule = [self ruleAtIndexPath:indexPath];
        if (rule) [result addObject:rule];
    }
    return result;
}

- (void)setSelectedRulesEnabled:(BOOL)enabled {
    NSArray<FLEXingRule *> *targets = [self selectedRules];
    if (targets.count == 0) return;

    for (FLEXingRule *rule in targets) rule.enabled = enabled;
    NSError *error = nil;
    [[FLEXingRuleStore sharedStore] saveLocalRulesMerged:targets error:&error];

    [self exitSelectMode];
    [self reloadRules];
    if (error) {
        [self showAlert:@"保存失败" message:error.localizedDescription ?: @"规则文件写入失败。"];
    }
}

- (void)enableSelectedRules  { [self setSelectedRulesEnabled:YES]; }
- (void)disableSelectedRules { [self setSelectedRulesEnabled:NO]; }

- (void)deleteSelectedRules {
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows;
    if (selected.count == 0) return;

    NSMutableArray<FLEXingRule *> *toDelete = [NSMutableArray array];
    for (NSIndexPath *ip in selected) {
        if (ip.section >= (NSInteger)self.sections.count) continue;
        NSArray<FLEXingRule *> *rules = self.sections[(NSUInteger)ip.section][FLEXingRulesKey];
        if (ip.row < (NSInteger)rules.count) {
            [toDelete addObject:rules[(NSUInteger)ip.row]];
        }
    }

    NSString *msg = [NSString stringWithFormat:@"确认删除 %lu 条规则？此操作不可撤销。", (unsigned long)toDelete.count];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"批量删除"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        // 批量删除：一次性内存过滤 + 一次落盘，避免逐条写盘造成卡顿
        NSMutableArray<NSString *> *uuids = [NSMutableArray arrayWithCapacity:toDelete.count];
        for (FLEXingRule *rule in toDelete) {
            if (rule.ruleUUID) [uuids addObject:rule.ruleUUID];
        }
        [[FLEXingRuleStore sharedStore] deleteLocalRulesWithUUIDs:uuids error:nil];
        [strongSelf exitSelectMode];
        [strongSelf reloadRules];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)setActionForSelectedRules {
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows;
    if (selected.count == 0) return;

    // 收集选中规则
    NSMutableArray<FLEXingRule *> *targets = [NSMutableArray array];
    for (NSIndexPath *ip in selected) {
        if (ip.section >= (NSInteger)self.sections.count) continue;
        NSArray<FLEXingRule *> *rules = self.sections[(NSUInteger)ip.section][FLEXingRulesKey];
        if (ip.row < (NSInteger)rules.count) {
            [targets addObject:rules[(NSUInteger)ip.row]];
        }
    }
    if (targets.count == 0) return;

    // 与单条编辑保持一致的选项列表（同 FLEXingRuleDetailController._pickAction）
    // 每项：@[ action_number, display_title, required_layer ]
    // required_layer: 0=L1, 1=L2, 2=L3
    NSArray<NSArray *> *options = @[
        @[@(FLEXingRuleActionHidden),              @"隐藏元素（保留占位）",        @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionAlphaZero),           @"透明并禁用交互",              @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionDisableInteraction),  @"禁用元素交互",               @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionRemoveFromSuperview), @"从父视图移除（高风险）",      @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionFinishCountdown),     @"结束倒计时（启动）",          @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionActivateControl),     @"触发跳过控件（启动）",        @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionReclaimConstraints),  @"约束归零（布局回收）",        @(FLEXingRuleLayerL3)],
        @[@(FLEXingRuleActionReclaimFrame),        @"frame 归零（布局回收）",      @(FLEXingRuleLayerL3)],
        @[@(FLEXingRuleActionReclaimRowHeight),    @"行高归零（布局回收）",        @(FLEXingRuleLayerL3)],
        @[@(FLEXingRuleActionSkip),                @"跳过方法（L1）",             @(FLEXingRuleLayerL1)],
        @[@(FLEXingRuleActionReturnValue),         @"覆盖返回值（L1）",           @(FLEXingRuleLayerL1)],
        @[@(FLEXingRuleActionSetArgument),         @"修改参数（L1）",             @(FLEXingRuleLayerL1)],
        @[@(FLEXingRuleActionCallOrigThenOverride),@"调用后覆盖（L1）",           @(FLEXingRuleLayerL1)],
    ];

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"批量设置动作（%lu 条）", (unsigned long)targets.count]
                         message:@"不兼容当前规则 layer 的动作将自动跳过"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    for (NSArray *option in options) {
        FLEXingRuleAction newAction = (FLEXingRuleAction)[option[0] integerValue];
        NSString *title = option[1];
        FLEXingRuleLayer requiredLayer = (FLEXingRuleLayer)[option[2] integerValue];

        // 预计算本动作能覆盖几条规则，把数字加到标题里供参考
        NSUInteger eligible = 0;
        for (FLEXingRule *rule in targets) {
            if (rule.layer == requiredLayer) eligible++;
        }
        NSString *fullTitle = eligible == targets.count
            ? title
            : [NSString stringWithFormat:@"%@ · 仅 %lu/%lu 条兼容", title, (unsigned long)eligible, (unsigned long)targets.count];

        [sheet addAction:[UIAlertAction actionWithTitle:fullTitle
                                                 style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction *a) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf applyAction:newAction requiredLayer:requiredLayer toRules:targets];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    // iPad popover 锚定到工具栏按钮
    sheet.popoverPresentationController.barButtonItem = self.setActionSelectedButton;
    [self presentViewController:sheet animated:YES completion:nil];
}

/// 对 `rules` 里 layer 匹配的条目批量设置 action，不匹配的跳过并汇报。
- (void)applyAction:(FLEXingRuleAction)newAction
      requiredLayer:(FLEXingRuleLayer)requiredLayer
            toRules:(NSArray<FLEXingRule *> *)rules {
    NSUInteger applied = 0, skipped = 0;
    for (FLEXingRule *rule in rules) {
        if (rule.layer != requiredLayer) {
            skipped++;
            continue;
        }
        rule.action = newAction;
        [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:nil];
        applied++;
    }

    [self exitSelectMode];
    [self reloadRules];

    NSString *actionName = FLEXingRuleActionDisplayName(newAction);
    NSMutableString *msg = [NSMutableString stringWithFormat:
        @"已将 %lu 条规则的动作改为「%@」。", (unsigned long)applied, actionName];
    if (skipped > 0) {
        NSString *expectedLayerName = requiredLayer == FLEXingRuleLayerL1 ? @"L1 方法"
                                    : requiredLayer == FLEXingRuleLayerL2 ? @"L2 元素" : @"L3 布局";
        [msg appendFormat:@"\n\n跳过 %lu 条（规则 layer 不是 %@，动作不兼容）。",
            (unsigned long)skipped, expectedLayerName];
    }

    UIAlertController *result = [UIAlertController
        alertControllerWithTitle:@"批量修改完成"
                         message:msg
                  preferredStyle:UIAlertControllerStyleAlert];
    [result addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:result animated:YES completion:nil];
}

// 与 FLEX 入口一致：两指拖选自动进入多选；多选中也支持沿左侧勾选框单指滑选。
// 单指在其余区域只负责滚动，不再与自定义手势同时识别。
- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    return self.sections.count > 0;
}

- (void)tableView:(UITableView *)tableView
didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if (![self.navigationItem.rightBarButtonItems containsObject:self.doneBarButton]) {
        [self enterSelectMode];
    }
}

- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)tableView {
    [self updateDeleteButtonTitle];
}


/// 顶部固定为“统计 + 用途筛选”。筛选只改数据源，不做分区局部动画，
/// 避免 insetGrouped 在搜索/键盘弹出期间重排导致卡顿。
- (void)setupHeaderView {
    // container 用 autoresizingMask 跟随宽度变化，不写死 width，
    // 避免 viewDidLoad 时 bounds 未最终确定导致宽度偏差。
    // 高度先给一个初始值，viewDidLayoutSubviews 会修正。
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 72)];
    container.autoresizingMask = UIViewAutoresizingFlexibleWidth;

    self.summaryLabel = [[UILabel alloc] init];
    self.summaryLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.summaryLabel.numberOfLines = 2;
    self.summaryLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    self.summaryLabel.textColor = UIColor.secondaryLabelColor;
    [container addSubview:self.summaryLabel];

    self.categoryControl = [[UISegmentedControl alloc] initWithItems:@[@"全部", @"元素", @"布局", @"方法", @"启动"]];
    self.categoryControl.translatesAutoresizingMaskIntoConstraints = NO;
    self.categoryControl.selectedSegmentIndex = 0;
    [self.categoryControl addTarget:self action:@selector(categoryChanged:)
                   forControlEvents:UIControlEventValueChanged];
    [container addSubview:self.categoryControl];

    // Auto Layout：label 顶部 6pt，segmented control 间距 6pt，底部 8pt
    [NSLayoutConstraint activateConstraints:@[
        [self.summaryLabel.topAnchor constraintEqualToAnchor:container.topAnchor constant:6],
        [self.summaryLabel.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:16],
        [self.summaryLabel.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-16],

        [self.categoryControl.topAnchor constraintEqualToAnchor:self.summaryLabel.bottomAnchor constant:6],
        [self.categoryControl.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:16],
        [self.categoryControl.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-16],
        [self.categoryControl.heightAnchor constraintEqualToConstant:32],
        [self.categoryControl.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-8],
    ]];

    self.tableView.tableHeaderView = container;
}

- (void)categoryChanged:(UISegmentedControl *)sender {
    self.categoryFilterIndex = sender.selectedSegmentIndex;
    [self rebuildSections];
}

- (void)subscriptionsTapped {
    [self.navigationController pushViewController:
        [[FLEXingSubscriptionsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped]
                                         animated:YES];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadRules];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // tableHeaderView 不跟随 Auto Layout 自动更新高度，需要手动 reassign。
    // 这样无论字号/动态字体怎么变，header 都不会被裁切。
    UIView *header = self.tableView.tableHeaderView;
    if (!header) return;
    CGFloat targetWidth = self.tableView.bounds.size.width;
    // 用当前宽度算出正确 fitting size
    CGSize fittingSize = [header systemLayoutSizeFittingSize:CGSizeMake(targetWidth, UILayoutFittingCompressedSize.height)
                                     withHorizontalFittingPriority:UILayoutPriorityRequired
                                           verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    if (fabs(header.frame.size.height - fittingSize.height) > 0.5) {
        CGRect frame = header.frame;
        frame.size.height = fittingSize.height;
        header.frame = frame;
        self.tableView.tableHeaderView = header; // 触发 tableView 更新布局
    }
}

- (void)pullToRefresh {
    [self loadAppNames];
    [self reloadRules];
    [self.refreshControl endRefreshing];
}

#pragma mark - Data

- (void)loadAppNames {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<FLEXingAppInfo *> *applications = [FLEXingAppEnumerator installedApplications] ?: @[];
        NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionary];
        for (FLEXingAppInfo *application in applications) {
            if (application.bundleIdentifier.length) {
                names[application.bundleIdentifier] = application.displayName ?: application.bundleIdentifier;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.appNames = names;
            [strongSelf rebuildSections];
        });
    });
}

- (void)reloadRules {
    // 目标 App 的 FLEX 面板只能把规则写进它自己的沙盒，这里拉回共享列表统一管理。
    // 导入内部以磁盘上的最新共享文件为基底：写共享成功则更新磁盘与内存，失败也保留
    // 在内存里，保证这一屏立刻能看到；导入 0 条时再重载，以拾取其它进程的修改。
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    NSUInteger imported = [FLEXingRuleStore importRulesFromApplicationContainers];
    if (imported > 0) {
        NSLog(@"[FlexPatch] 已导入 %lu 条在目标 App 内新建的规则", (unsigned long)imported);
    } else {
        [store reloadFromDisk];
    }

    self.allRules = [store allLocalRules] ?: @[];
    self.hitStatsByBundle = [FLEXingHitStats loadAllStats];
    [self rebuildSections];
}

- (void)rulesDidSync:(NSNotification *)notification {
    [self reloadRules];
}

- (void)rebuildSections {
    NSString *needle = [self.query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;

    NSArray<NSNumber *> *categoryOrder = FLEXingCategoryFilterOrder();
    BOOL filterByCategory = self.categoryFilterIndex > 0 && self.categoryFilterIndex <= (NSInteger)categoryOrder.count;
    FLEXingRuleCategory selectedCategory = FLEXingRuleCategoryElement;
    if (filterByCategory) {
        selectedCategory = (FLEXingRuleCategory)[categoryOrder[(NSUInteger)self.categoryFilterIndex - 1] integerValue];
    }

    NSMutableDictionary<NSString *, NSMutableArray<FLEXingRule *> *> *groups = [NSMutableDictionary dictionary];
    // 分组顺序按规则首次出现的顺序，避免字典无序导致每次刷新 section 位置跳动
    NSMutableArray<NSString *> *bundleOrder = [NSMutableArray array];
    for (FLEXingRule *rule in self.allRules) {
        NSString *bundleID = rule.bundleIdentifier ?: @"";
        if (filterByCategory && FLEXingRuleCategoryForAction(rule.action) != selectedCategory) continue;
        if (needle.length > 0) {
            NSString *haystack = [NSString stringWithFormat:@"%@ %@ %@ %@ %@",
                                  rule.name ?: @"", rule.className ?: @"", rule.selector ?: @"",
                                  bundleID, [self displayNameForBundle:bundleID]].lowercaseString;
            if (![haystack containsString:needle]) continue;
        }

        NSMutableArray *rules = groups[bundleID];
        if (!rules) {
            rules = [NSMutableArray array];
            groups[bundleID] = rules;
            [bundleOrder addObject:bundleID];
        }
        [rules addObject:rule];
    }

    NSMutableArray<NSDictionary *> *sections = [NSMutableArray array];
    // 规则行保持添加顺序：不按启用状态 / 名称重排，开关只改变状态不改变位置；
    // 仅把「置顶」的规则整体提到本组最前面。
    for (NSString *bundleID in bundleOrder) {
        NSArray<FLEXingRule *> *original = groups[bundleID];
        NSMutableArray<FLEXingRule *> *ordered = [NSMutableArray arrayWithCapacity:original.count];
        for (FLEXingRule *rule in original) if (rule.pinned) [ordered addObject:rule];
        for (FLEXingRule *rule in original) if (!rule.pinned) [ordered addObject:rule];

        [sections addObject:@{
            FLEXingBundleIDKey: bundleID,
            FLEXingAppNameKey: [self displayNameForBundle:bundleID],
            FLEXingRulesKey: [ordered copy]
        }];
    }

    self.sections = sections;
    [self.tableView reloadData];
    [self updateSummary];
}

- (NSUInteger)enabledCountInRules:(NSArray<FLEXingRule *> *)rules {
    NSUInteger count = 0;
    for (FLEXingRule *rule in rules) {
        if (rule.enabled) count += 1;
    }
    return count;
}

- (NSString *)displayNameForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return @"未知应用";
    NSString *name = self.appNames[bundleID];
    if (name.length > 0) return name;
    // 常见系统进程没有可枚举的 .app bundle，给一个可读的兜底名。
    if ([bundleID isEqualToString:@"com.apple.springboard"]) return @"SpringBoard";
    return bundleID;
}

- (void)updateSummary {
    NSUInteger enabled = 0;
    NSMutableSet<NSString *> *bundles = [NSMutableSet set];
    for (FLEXingRule *rule in self.allRules) {
        if (rule.enabled) enabled += 1;
        if (rule.bundleIdentifier.length) [bundles addObject:rule.bundleIdentifier];
    }

    self.summaryLabel.text = [NSString stringWithFormat:@"  %lu 条规则 · 已启用 %lu 条\n  覆盖 %lu 个应用 · 在目标 App 下次启动时生效",
                              (unsigned long)self.allRules.count, (unsigned long)enabled, (unsigned long)bundles.count];
}

/// 搜索词或用途筛选任一开启时，空列表提示应指向“筛选”而不是“没有规则”。
- (BOOL)hasActiveFilter {
    return self.query.length > 0 || self.categoryFilterIndex > 0;
}

- (void)updateQuery:(NSString *)query {
    NSString *next = query ?: @"";
    if ([self.query isEqualToString:next]) return;
    self.query = next;
    [self rebuildSections];
}

- (void)scheduleReload {
    NSUInteger generation = ++self.reloadGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf.reloadGeneration) return;
        [strongSelf rebuildSections];
    });
}

- (FLEXingRule *)ruleForUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    for (FLEXingRule *rule in self.allRules) {
        if ([rule.ruleUUID isEqualToString:uuid]) return rule;
    }
    return nil;
}

#pragma mark - Actions

- (void)addTapped {
    // 与首页右上角「+」保持同一入口：先选择/搜索应用，再进入该应用选取元素。
    [self.navigationController pushViewController:[[FLEXingAppsViewController alloc] init] animated:YES];
}

- (void)ruleSwitchChanged:(FLEXingRuleSwitch *)sender {
    FLEXingRule *rule = [self ruleForUUID:sender.ruleUUID];
    if (!rule) return;

    rule.enabled = sender.isOn;
    NSError *error = nil;
    [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&error];
    if (error) {
        NSLog(@"[FlexPatch] 保存规则开关失败：%@", error.localizedDescription);
    }
    [self updateSummary];
    [self scheduleReload];
}

- (void)duplicateRule:(FLEXingRule *)rule {
    if (!rule) return;

    FLEXingRule *copy = [rule copy];
    copy.ruleUUID = [[NSUUID UUID] UUIDString];
    copy.name = [NSString stringWithFormat:@"%@ 副本", rule.name.length ? rule.name : (rule.className ?: @"规则")];

    NSError *error = nil;
    BOOL saved = [[FLEXingRuleStore sharedStore] saveLocalRule:copy error:&error];
    if (!saved) {
        [self showAlert:@"复制失败" message:error.localizedDescription ?: @"规则文件写入失败。"];
        return;
    }
    [self reloadRules];
}

/// 真正的"复制"：把规则序列化成 JSON 写入剪贴板。
/// 之前的「复制规则」只是本地创建副本，剪贴板一直是空的，粘贴自然没反应。
- (void)copyRuleJSONToPasteboard:(FLEXingRule *)rule {
    if (!rule) return;

    NSDictionary *dictionary = [rule toDictionary];
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dictionary
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&error];
    NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (text.length == 0) {
        [self showAlert:@"复制失败" message:error.localizedDescription ?: @"规则 JSON 序列化失败。"];
        return;
    }

    UIPasteboard.generalPasteboard.string = text;
    [self showAlert:@"已复制规则 JSON" message:@"可在「订阅 → 从剪贴板导入」粘贴导入，或粘贴到其它 App。"];
}

- (void)deleteRule:(FLEXingRule *)rule {
    if (!rule) return;
    [[FLEXingRuleStore sharedStore] deleteLocalRuleWithUUID:rule.ruleUUID error:nil];
    [self reloadRules];
}

- (void)setRule:(FLEXingRule *)rule enabled:(BOOL)enabled {
    if (!rule) return;
    rule.enabled = enabled;
    [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:nil];
    [self reloadRules];
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - UISearchResultsUpdating / UISearchBarDelegate

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [self updateQuery:searchController.searchBar.text];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self updateQuery:searchText];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    [self updateQuery:@""];
    [searchBar resignFirstResponder];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

#pragma mark - Table view

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.sections.count > 0 ? (NSInteger)self.sections.count : 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.sections.count == 0) return 1;
    NSDictionary *group = self.sections[(NSUInteger)section];
    // 抽屉收起后该分组不占行，便于快速查看其它应用
    if ([self.collapsedBundleIDs containsObject:group[FLEXingBundleIDKey]]) return 0;
    NSArray *rules = group[FLEXingRulesKey];
    return (NSInteger)rules.count;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return 44.0;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    FLEXingRuleSectionHeaderView *header = [tableView
        dequeueReusableHeaderFooterViewWithIdentifier:@"AppHeader"];
    if (!header) {
        header = [[FLEXingRuleSectionHeaderView alloc] initWithReuseIdentifier:@"AppHeader"];
    }
    for (UIGestureRecognizer *recognizer in header.gestureRecognizers.copy) {
        [header removeGestureRecognizer:recognizer];
    }

    if (self.sections.count == 0) {
        header.bundleID = nil;
        [header configureWithTitle:([self hasActiveFilter] ? @"没有匹配的规则" : @"当前规则")
                            detail:nil
                         collapsed:NO
                      showsChevron:NO];
        return header;
    }

    NSDictionary *group = self.sections[(NSUInteger)section];
    NSArray *rules = group[FLEXingRulesKey];
    NSString *bundleID = group[FLEXingBundleIDKey];
    NSUInteger enabled = [self enabledCountInRules:rules];
    BOOL collapsed = [self.collapsedBundleIDs containsObject:bundleID];

    header.bundleID = bundleID;
    [header configureWithTitle:group[FLEXingAppNameKey]
                        detail:[NSString stringWithFormat:@"%lu/%lu 启用",
                                (unsigned long)enabled, (unsigned long)rules.count]
                     collapsed:collapsed
                  showsChevron:YES];
    [self configureMenuForHeader:header
                        bundleID:bundleID
                       appName:group[FLEXingAppNameKey]
                     ruleCount:rules.count
                       collapsed:collapsed];

    // 整行可点，右侧箭头只作视觉提示；比单独点小箭头更容易命中
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(headerTapped:)];
    tap.delegate = self;
    [header addGestureRecognizer:tap];
    return header;
}

- (void)configureMenuForHeader:(FLEXingRuleSectionHeaderView *)header
                      bundleID:(NSString *)bundleID
                       appName:(NSString *)appName
                     ruleCount:(NSUInteger)ruleCount
                     collapsed:(BOOL)collapsed {
    __weak typeof(self) weakSelf = self;

    UIAction *toggle = [UIAction actionWithTitle:(collapsed ? @"展开该应用" : @"收起该应用")
                                          image:[UIImage systemImageNamed:(collapsed ? @"chevron.down" : @"chevron.up")]
                                     identifier:nil
                                        handler:^(UIAction *action) {
        [weakSelf toggleCollapseForBundleID:bundleID];
    }];

    UIAction *deleteAll = [UIAction
        actionWithTitle:[NSString stringWithFormat:@"删除该应用全部 %lu 条规则", (unsigned long)ruleCount]
                  image:[UIImage systemImageNamed:@"trash"]
             identifier:nil
                handler:^(UIAction *action) {
        [weakSelf confirmDeleteAllRulesForBundleID:bundleID appName:appName];
    }];
    deleteAll.attributes = UIMenuElementAttributesDestructive;

    header.flexMenuButton.menu = [UIMenu menuWithTitle:appName children:@[toggle, deleteAll]];
}

- (void)confirmDeleteAllRulesForBundleID:(NSString *)bundleID appName:(NSString *)appName {
    NSMutableArray<NSString *> *uuids = [NSMutableArray array];
    for (FLEXingRule *rule in self.allRules) {
        if (![rule.bundleIdentifier isEqualToString:bundleID]) continue;
        if (rule.ruleUUID.length > 0) [uuids addObject:rule.ruleUUID];
    }
    if (uuids.count == 0) return;

    NSString *message = [NSString stringWithFormat:@"将删除「%@」下的 %lu 条规则，此操作不可恢复。",
                         appName ?: bundleID, (unsigned long)uuids.count];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"删除该应用全部规则"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [weakSelf deleteAllRulesWithUUIDs:uuids bundleID:bundleID];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)deleteAllRulesWithUUIDs:(NSArray<NSString *> *)uuids bundleID:(NSString *)bundleID {
    NSError *error = nil;
    BOOL ok = [[FLEXingRuleStore sharedStore] deleteLocalRulesWithUUIDs:uuids error:&error];
    if (!ok || error) {
        [self showAlert:@"删除失败" message:error.localizedDescription ?: @"规则文件写入失败，请稍后重试。"];
        return;
    }

    // 该应用已无规则，顺带清掉收纳状态，避免以后同 bundle 新规则被误收起
    if ([self.collapsedBundleIDs containsObject:bundleID]) {
        [self.collapsedBundleIDs removeObject:bundleID];
        [[NSUserDefaults standardUserDefaults] setObject:self.collapsedBundleIDs.allObjects
                                                  forKey:FLEXingCollapsedSectionsKey];
    }

    [self exitSelectMode];
    [self reloadRules];
}

/// 分组头右侧的“…”是 UIControl，不能让整行的点击手势抢走它的触摸
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    UIView *view = touch.view;
    while (view) {
        if ([view isKindOfClass:UIControl.class]) return NO;
        view = view.superview;
    }
    return YES;
}

- (void)headerTapped:(UITapGestureRecognizer *)tap {
    if (tap.state != UIGestureRecognizerStateEnded) return;
    // 长按拖动排序刚结束时，抬手事件也会命中 tap，直接忽略
    if ([NSProcessInfo processInfo].systemUptime - self.lastSectionReorderEndTime < 0.35) return;
    FLEXingRuleSectionHeaderView *header = (FLEXingRuleSectionHeaderView *)tap.view;
    if (![header isKindOfClass:FLEXingRuleSectionHeaderView.class]) return;
    if (header.bundleID.length == 0) return;
    [self toggleCollapseForBundleID:header.bundleID];
}

- (void)toggleCollapseForBundleID:(NSString *)bundleID {
    if ([self.collapsedBundleIDs containsObject:bundleID]) {
        [self.collapsedBundleIDs removeObject:bundleID];
    } else {
        [self.collapsedBundleIDs addObject:bundleID];
    }
    [[NSUserDefaults standardUserDefaults] setObject:self.collapsedBundleIDs.allObjects
                                              forKey:FLEXingCollapsedSectionsKey];

    NSUInteger index = NSNotFound;
    for (NSUInteger i = 0; i < self.sections.count; i++) {
        if ([self.sections[i][FLEXingBundleIDKey] isEqualToString:bundleID]) {
            index = i;
            break;
        }
    }
    if (index != NSNotFound) {
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:index]
                      withRowAnimation:UITableViewRowAnimationAutomatic];
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (self.sections.count == 0 || section == (NSInteger)self.sections.count - 1) {
        if (self.sections.count == 0) {
            return [self hasActiveFilter]
                ? @"换个关键词，或把用途筛选切回「全部」查看所有规则。"
                : @"还没有规则。点右上角 + 选择应用，再在目标 App 内选取元素。";
        }
        return @"点击行编辑，左滑创建副本或删除，长按可复制规则 JSON。重启目标 App 后生效。";
    }
    return nil;
}

- (NSString *)_installStatusTextForRule:(FLEXingRule *)rule {
    // 管理 App 没有目标进程的运行时状态，空状态不展示，避免每条都写「待安装」。
    if (rule.installStatus.length == 0) return nil;
    return FLEXingRuleInstallStatusDisplayText(rule.installStatus, rule.enabled);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.sections.count == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"EmptyCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"EmptyCell"];
        }
        BOOL filtered = [self hasActiveFilter];
        cell.textLabel.text = filtered ? @"没有匹配的规则" : @"新建第一条规则";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = filtered ? @"尝试搜索类名、应用名，或切换「全部」" : @"点击右上角 + 选择应用";
        cell.detailTextLabel.textColor = UIColor.tertiaryLabelColor;
        cell.accessoryType = filtered ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.accessoryView = nil;
        cell.selectionStyle = filtered ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
        return cell;
    }

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"RuleCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"RuleCell"];
    }

    NSDictionary *group = self.sections[(NSUInteger)indexPath.section];
    NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
    FLEXingRule *rule = rules[(NSUInteger)indexPath.row];

    NSString *target = rule.layer == FLEXingRuleLayerL1
        ? [NSString stringWithFormat:@"%@.%@", rule.className ?: @"?", rule.selector ?: @"?"]
        : (rule.className ?: @"?");

    // 标题只保留目标/自定义名称，值类型和动作放到副标题，减少首行噪音。
    NSString *baseName = rule.name.length > 0 ? rule.name : target;
    cell.textLabel.text = baseName;
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.textLabel.numberOfLines = 1;
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    if (rule.pinned && rule.enabled) {
        cell.textLabel.textColor = UIColor.systemOrangeColor;
    } else {
        cell.textLabel.textColor = rule.enabled ? UIColor.labelColor : UIColor.tertiaryLabelColor;
    }
    // 置顶行用浅橙底标识，和普通规则区分，降低误删概率。
    cell.backgroundColor = rule.pinned
        ? [UIColor.systemOrangeColor colorWithAlphaComponent:0.12]
        : UIColor.secondarySystemGroupedBackgroundColor;

    NSString *failure = rule.installStatus ?: @"";
    NSString *statusText = [self _installStatusTextForRule:rule];
    BOOL failed = [failure containsString:@"失败"] || [failure containsString:@"不支持"] || [failure containsString:@"不一致"]
        || [failure isEqualToString:@"signatureMismatch"];

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [parts addObject:[NSString stringWithFormat:@"(%@) %@",
                      FLEXingRuleValueTypeShortName(rule.valueType),
                      FLEXingRuleActionDisplayName(rule.action)]];
    if (rule.name.length > 0) [parts addObject:target];

    // 命中统计 / 条件放在最前面：类名、方法名很长时单行副标题会把末尾截掉。
    NSDictionary *hitEntry = self.hitStatsByBundle[rule.bundleIdentifier][rule.ruleUUID];
    if (rule.enabled && [hitEntry isKindOfClass:[NSDictionary class]]) {
        NSInteger hits = [hitEntry[@"count"] integerValue];
        NSString *hitText = hits > 0
            ? [NSString stringWithFormat:@"命中 %ld 次 · %@",
               (long)hits,
               [FLEXingHitStats ageTextForLastHit:[hitEntry[@"last"] doubleValue]]]
            : @"本次未命中";
        [parts addObject:hitText];
    }
    if (rule.conditionKeyPath.length > 0) {
        NSString *condition = rule.conditionValue.length > 0
            ? [NSString stringWithFormat:@"%@=%@", rule.conditionKeyPath, rule.conditionValue]
            : rule.conditionKeyPath;
        [parts addObject:[NSString stringWithFormat:@"条件 %@", condition]];
    }
    if (rule.pinned) [parts insertObject:@"置顶" atIndex:0];

    [parts addObject:FLEXingRuleLayerShortName(rule.layer)];
    if (statusText.length > 0) [parts addObject:statusText];

    cell.detailTextLabel.text = [parts componentsJoinedByString:@" · "];
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    cell.detailTextLabel.textColor = failed ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;

    FLEXingRuleSwitch *toggle = [[FLEXingRuleSwitch alloc] init];
    toggle.ruleUUID = rule.ruleUUID;
    toggle.on = rule.enabled;
    [toggle addTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    if (tableView.isEditing) {
        // 编辑（多选）模式下隐藏开关，让 checkmark 有地方显示
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
    } else {
        cell.accessoryView = toggle;
        cell.accessoryType = UITableViewCellAccessoryNone;
    }

    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) {
        [self updateDeleteButtonTitle];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.sections.count == 0) {
        if ([self hasActiveFilter]) return;
        [self addTapped];
        return;
    }

    NSDictionary *group = self.sections[(NSUInteger)indexPath.section];
    NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
    if (indexPath.row >= (NSInteger)rules.count) return;

    FLEXingRule *rule = rules[(NSUInteger)indexPath.row];
    FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
        initWithRule:rule bundleID:rule.bundleIdentifier isNew:NO];
    __weak typeof(self) weakSelf = self;
    detail.onSaved = ^(FLEXingRule *savedRule) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf reloadRules];
    };
    [self.navigationController pushViewController:detail animated:YES];
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) {
        [self updateDeleteButtonTitle];
    }
}

#pragma mark - 长按拖动排序

/// 拖动排序只在未筛选、非多选编辑时启用，避免和搜索结果的临时顺序打架。
- (BOOL)canReorder {
    return !self.tableView.isEditing && ![self hasActiveFilter] && self.sections.count > 0;
}

- (FLEXingRule *)ruleAtIndexPath:(NSIndexPath *)indexPath {
    if (self.sections.count == 0) return nil;
    if (indexPath.section < 0 || indexPath.section >= (NSInteger)self.sections.count) return nil;
    NSArray<FLEXingRule *> *rules = self.sections[(NSUInteger)indexPath.section][FLEXingRulesKey];
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)rules.count) return nil;
    return rules[(NSUInteger)indexPath.row];
}

- (NSInteger)sectionIndexForHeaderAtPoint:(CGPoint)point {
    for (NSInteger i = 0; i < (NSInteger)self.sections.count; i++) {
        CGRect rect = [self.tableView rectForHeaderInSection:i];
        if (CGRectContainsPoint(rect, point)) return i;
    }
    return NSNotFound;
}

/// 拖动时不算当前被拖分组，只按其它分组头的中点决定插入槽位。
/// 松手前不改动列表，避免分组在手指下反复换位造成抖动。
- (NSInteger)pendingSlotForDragPoint:(CGPoint)point {
    NSInteger slot = 0;
    for (NSInteger i = 0; i < (NSInteger)self.sections.count; i++) {
        NSString *bundleID = self.sections[(NSUInteger)i][FLEXingBundleIDKey];
        if ([bundleID isEqualToString:self.draggingSectionBundleID]) continue;
        CGRect rect = [self.tableView rectForHeaderInSection:i];
        if (point.y > CGRectGetMidY(rect)) {
            slot += 1;
        } else {
            break;
        }
    }
    return slot;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer != self.sectionReorderGesture) return YES;
    if (![self canReorder] || self.sections.count < 2) return NO;
    CGPoint point = [gestureRecognizer locationInView:self.tableView];
    return [self sectionIndexForHeaderAtPoint:point] != NSNotFound;
}

- (void)handleSectionReorder:(UILongPressGestureRecognizer *)gesture {
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            NSInteger index = [self sectionIndexForHeaderAtPoint:[gesture locationInView:self.tableView]];
            if (index == NSNotFound) return;
            self.draggingSectionBundleID = self.sections[(NSUInteger)index][FLEXingBundleIDKey];
            self.pendingSectionTargetIndex = index;
            // 拖动期间关掉滚动，避免和长按位移抢手势
            self.tableView.panGestureRecognizer.enabled = NO;
            [self.tableView headerViewForSection:index].alpha = 0.45;
            UIImpactFeedbackGenerator *feedback =
                [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [feedback impactOccurred];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (self.draggingSectionBundleID.length == 0) return;
            NSInteger slot = [self pendingSlotForDragPoint:[gesture locationInView:self.tableView]];
            if (slot == self.pendingSectionTargetIndex) return;
            self.pendingSectionTargetIndex = slot;

            UISelectionFeedbackGenerator *feedback = [[UISelectionFeedbackGenerator alloc] init];
            [feedback selectionChanged];
            break;
        }
        case UIGestureRecognizerStateEnded: {
            self.lastSectionReorderEndTime = [NSProcessInfo processInfo].systemUptime;
            self.tableView.panGestureRecognizer.enabled = YES;
            BOOL moved = NO;
            if (self.draggingSectionBundleID.length > 0) {
                NSMutableArray<NSDictionary *> *sections = [self.sections mutableCopy];
                NSInteger current = NSNotFound;
                for (NSInteger i = 0; i < (NSInteger)sections.count; i++) {
                    if ([sections[(NSUInteger)i][FLEXingBundleIDKey]
                            isEqualToString:self.draggingSectionBundleID]) {
                        current = i;
                        break;
                    }
                }
                NSInteger target = self.pendingSectionTargetIndex;
                if (current != NSNotFound && target >= 0 && target < (NSInteger)sections.count
                    && target != current) {
                    NSDictionary *moving = sections[(NSUInteger)current];
                    [sections removeObjectAtIndex:(NSUInteger)current];
                    [sections insertObject:moving atIndex:(NSUInteger)target];
                    self.sections = sections;
                    moved = YES;
                }
            }
            [self.tableView reloadData];
            if (moved) [self persistDisplayedRuleOrder];
            self.draggingSectionBundleID = nil;
            self.pendingSectionTargetIndex = 0;
            break;
        }
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            self.lastSectionReorderEndTime = [NSProcessInfo processInfo].systemUptime;
            self.tableView.panGestureRecognizer.enabled = YES;
            self.draggingSectionBundleID = nil;
            self.pendingSectionTargetIndex = 0;
            [self.tableView reloadData];
            break;
        }
        default:
            break;
    }
}

#pragma mark - UITableViewDragDelegate / UITableViewDropDelegate

- (NSArray<UIDragItem *> *)tableView:(UITableView *)tableView
        itemsForBeginningDragSession:(id<UIDragSession>)session
                         atIndexPath:(NSIndexPath *)indexPath {
    if (![self canReorder]) return @[];
    FLEXingRule *rule = [self ruleAtIndexPath:indexPath];
    if (rule.ruleUUID.length == 0) return @[];

    NSItemProvider *provider = [[NSItemProvider alloc] initWithObject:rule.ruleUUID];
    provider.suggestedName = rule.ruleUUID;
    UIDragItem *item = [[UIDragItem alloc] initWithItemProvider:provider];
    item.localObject = rule;

    UIImpactFeedbackGenerator *feedback =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];
    return @[item];
}

- (UITableViewDropProposal *)tableView:(UITableView *)tableView
                   dropSessionDidUpdate:(id<UIDropSession>)session
               withDestinationIndexPath:(NSIndexPath *)destinationIndexPath {
    UITableViewDropProposal *cancel = [[UITableViewDropProposal alloc]
        initWithDropOperation:UIDropOperationCancel
                       intent:UITableViewDropIntentUnspecified];
    if (![self canReorder]) return cancel;

    FLEXingRule *dragged = session.items.firstObject.localObject;
    if (![dragged isKindOfClass:FLEXingRule.class]) return cancel;

    NSIndexPath *destination = destinationIndexPath ?: [self trailingDropIndexPathForRule:dragged];
    if (destination == nil) return cancel;
    if (destination.section >= (NSInteger)self.sections.count) return cancel;

    NSString *targetBundle = self.sections[(NSUInteger)destination.section][FLEXingBundleIDKey];
    // 跨应用拖动没有语义，只允许在本应用分组内调整先后
    if (![targetBundle isEqualToString:dragged.bundleIdentifier]) return cancel;

    return [[UITableViewDropProposal alloc]
        initWithDropOperation:UIDropOperationMove
                       intent:UITableViewDropIntentInsertAtDestinationIndexPath];
}

/// 拖到列表空白处时没有目标行，落到该应用分组末尾。
- (NSIndexPath *)trailingDropIndexPathForRule:(FLEXingRule *)rule {
    for (NSInteger i = 0; i < (NSInteger)self.sections.count; i++) {
        NSDictionary *group = self.sections[(NSUInteger)i];
        if (![group[FLEXingBundleIDKey] isEqualToString:rule.bundleIdentifier]) continue;
        NSArray *rules = group[FLEXingRulesKey];
        return [NSIndexPath indexPathForRow:(NSInteger)rules.count inSection:i];
    }
    return nil;
}

- (void)tableView:(UITableView *)tableView
        performDropWithCoordinator:(id<UITableViewDropCoordinator>)coordinator {
    if (![self canReorder]) return;
    UIDragItem *dragItem = coordinator.items.firstObject.dragItem;
    FLEXingRule *dragged = dragItem.localObject;
    if (![dragged isKindOfClass:FLEXingRule.class]) return;

    NSIndexPath *destination = coordinator.destinationIndexPath ?: [self trailingDropIndexPathForRule:dragged];
    if (destination == nil) return;

    NSInteger section = destination.section;
    if (section < 0 || section >= (NSInteger)self.sections.count) return;
    NSDictionary *group = self.sections[(NSUInteger)section];
    if (![group[FLEXingBundleIDKey] isEqualToString:dragged.bundleIdentifier]) return;

    NSMutableArray<FLEXingRule *> *rules = [group[FLEXingRulesKey] mutableCopy];
    NSUInteger from = [rules indexOfObjectPassingTest:^BOOL(FLEXingRule *rule, NSUInteger idx, BOOL *stop) {
        return [rule.ruleUUID isEqualToString:dragged.ruleUUID];
    }];
    if (from == NSNotFound) return;

    [rules removeObjectAtIndex:from];
    NSUInteger to = (NSUInteger)destination.row;
    if (from < to) to -= 1;
    if (to > rules.count) to = rules.count;
    [rules insertObject:dragged atIndex:to];

    NSMutableArray<NSDictionary *> *sections = [self.sections mutableCopy];
    sections[(NSUInteger)section] = @{
        FLEXingBundleIDKey: group[FLEXingBundleIDKey],
        FLEXingAppNameKey: group[FLEXingAppNameKey],
        FLEXingRulesKey: rules.copy
    };
    self.sections = sections;
    [self.tableView reloadData];
    [self persistDisplayedRuleOrder];
}

/// 把当前分组与行顺序压平写回规则文件，下次启动保持用户排好的顺序。
- (void)persistDisplayedRuleOrder {
    if (self.sections.count == 0) return;
    NSMutableArray<FLEXingRule *> *ordered = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *group in self.sections) {
        for (FLEXingRule *rule in group[FLEXingRulesKey]) {
            if (rule.ruleUUID.length > 0 && [seen containsObject:rule.ruleUUID]) continue;
            [ordered addObject:rule];
            if (rule.ruleUUID.length > 0) [seen addObject:rule.ruleUUID];
        }
    }
    // 理论上筛选关闭时不会漏，但补上兜底，避免排序写盘时丢规则
    for (FLEXingRule *rule in self.allRules) {
        if (rule.ruleUUID.length > 0 && [seen containsObject:rule.ruleUUID]) continue;
        [ordered addObject:rule];
    }

    self.allRules = ordered.copy;
    NSError *error = nil;
    [[FLEXingRuleStore sharedStore] saveLocalRules:self.allRules error:&error];
    if (error) {
        NSLog(@"[FlexPatch] 保存规则排序失败：%@", error.localizedDescription);
    }
}

// 单行左滑（swipe-to-delete）不应触发多选工具栏，只在 allowsMultipleSelectionDuringEditing 路径下显示
- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    // allowsMultipleSelectionDuringEditing = YES 时系统自动用 checkmark，
    // 这个返回值在多选编辑模式下实际被忽略；但需要返回 Delete 以防止系统
    // 在进入 setEditing: 时因为 None 而不显示任何编辑控件。
    return UITableViewCellEditingStyleDelete;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 编辑（多选）模式下禁用 swipe，避免与 checkmark 混用
    if (tableView.isEditing) return [UISwipeActionsConfiguration configurationWithActions:@[]];
    if (self.sections.count == 0) return nil;
    NSDictionary *group = self.sections[(NSUInteger)indexPath.section];
    NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
    if (indexPath.row >= (NSInteger)rules.count) return nil;
    FLEXingRule *rule = rules[(NSUInteger)indexPath.row];

    UIContextualAction *deleteAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        [self deleteRule:rule];
        completionHandler(YES);
    }];

    UIContextualAction *pinAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:(rule.pinned ? @"取消置顶" : @"置顶")
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        rule.pinned = !rule.pinned;
        [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:nil];
        [self reloadRules];
        completionHandler(YES);
    }];
    pinAction.backgroundColor = UIColor.systemOrangeColor;

    UIContextualAction *copyAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:@"副本"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        [self duplicateRule:rule];
        completionHandler(YES);
    }];
    copyAction.backgroundColor = UIColor.systemBlueColor;

    return [UISwipeActionsConfiguration configurationWithActions:@[deleteAction, pinAction, copyAction]];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
                                        point:(CGPoint)point {
    if (self.sections.count == 0) return nil;
    NSDictionary *group = self.sections[(NSUInteger)indexPath.section];
    NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
    if (indexPath.row >= (NSInteger)rules.count) return nil;
    FLEXingRule *rule = rules[(NSUInteger)indexPath.row];

    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
                                                   previewProvider:nil
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggestedActions) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        UIAction *toggle = [UIAction
            actionWithTitle:(rule.enabled ? @"禁用规则" : @"启用规则")
                      image:[UIImage systemImageNamed:(rule.enabled ? @"pause.circle" : @"play.circle")]
                 identifier:nil
                    handler:^(UIAction *action) {
            [strongSelf setRule:rule enabled:!rule.enabled];
        }];
        UIAction *duplicate = [UIAction
            actionWithTitle:@"创建副本"
                      image:[UIImage systemImageNamed:@"doc.on.doc"]
                 identifier:nil
                    handler:^(UIAction *action) {
            [strongSelf duplicateRule:rule];
        }];
        UIAction *copyJSON = [UIAction
            actionWithTitle:@"复制规则 JSON"
                      image:[UIImage systemImageNamed:@"doc.on.clipboard"]
                 identifier:nil
                    handler:^(UIAction *action) {
            [strongSelf copyRuleJSONToPasteboard:rule];
        }];
        UIAction *remove = [UIAction
            actionWithTitle:@"删除规则"
                      image:[UIImage systemImageNamed:@"trash"]
                 identifier:nil
                    handler:^(UIAction *action) {
            [strongSelf deleteRule:rule];
        }];
        remove.attributes = UIMenuElementAttributesDestructive;

        NSMutableArray<UIMenuElement *> *children = [NSMutableArray arrayWithObjects:toggle, duplicate, copyJSON, remove, nil];
        if (rule.layer == FLEXingRuleLayerL2) {
            NSString *hideTitle = rule.action == FLEXingRuleActionHidden ? @"✓ 改为隐藏" : @"改为隐藏";
            NSString *alphaTitle = rule.action == FLEXingRuleActionAlphaZero ? @"✓ 改为透明" : @"改为透明";
            NSString *interactionTitle = rule.action == FLEXingRuleActionDisableInteraction ? @"✓ 禁用交互" : @"禁用交互";

            UIAction *hide = [UIAction actionWithTitle:hideTitle
                                                 image:[UIImage systemImageNamed:@"eye.slash"]
                                            identifier:nil
                                               handler:^(UIAction *action) {
                [strongSelf setRule:rule action:FLEXingRuleActionHidden];
            }];
            UIAction *alpha = [UIAction actionWithTitle:alphaTitle
                                                  image:[UIImage systemImageNamed:@"circle.lefthalf.filled"]
                                             identifier:nil
                                                handler:^(UIAction *action) {
                [strongSelf setRule:rule action:FLEXingRuleActionAlphaZero];
            }];
            UIAction *interaction = [UIAction actionWithTitle:interactionTitle
                                                        image:[UIImage systemImageNamed:@"hand.raised.slash"]
                                                   identifier:nil
                                                      handler:^(UIAction *action) {
                [strongSelf setRule:rule action:FLEXingRuleActionDisableInteraction];
            }];
            UIMenu *quick = [UIMenu menuWithTitle:@"快速修改元素"
                                         children:@[hide, alpha, interaction]];
            [children insertObject:quick atIndex:1];
        }
        return [UIMenu menuWithTitle:@"" children:children];
    }];
}

- (void)setRule:(FLEXingRule *)rule action:(FLEXingRuleAction)action {
    if (!rule || rule.action == action) return;
    rule.action = action;
    [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:nil];
    [self reloadRules];
}

@end
