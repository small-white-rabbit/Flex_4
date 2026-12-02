//
//  FLEXingPatchListViewController.m
//  FLEXingManager
//

#import "FLEXingPatchListViewController.h"
#import "FLEXingQuickRuleViewController.h"
#import "FLEXingSubscriptionsViewController.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Patches/FLEXingRuleEditorController.h"

static NSString * const FLEXingBundleIDKey = @"bundleID";
static NSString * const FLEXingAppNameKey = @"appName";
static NSString * const FLEXingRulesKey = @"rules";

/// 开关记录 ruleUUID，避免按 row 定位在排序/刷新后错位。
@interface FLEXingRuleSwitch : UISwitch
@property (nonatomic, copy) NSString *ruleUUID;
@end

@implementation FLEXingRuleSwitch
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

@interface FLEXingPatchListViewController () <UISearchResultsUpdating, UISearchBarDelegate, UIGestureRecognizerDelegate>

@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, copy) NSString *query;
@property (nonatomic, copy) NSArray<FLEXingRule *> *allRules;
@property (nonatomic, copy) NSArray<NSDictionary *> *sections;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *appNames;
@property (nonatomic, strong) UILabel *summaryLabel;
@property (nonatomic, strong) UISegmentedControl *categoryControl;
@property (nonatomic, assign) NSInteger categoryFilterIndex;
@property (nonatomic, assign) NSUInteger reloadGeneration;
// 多选编辑模式
@property (nonatomic, strong) UIBarButtonItem *selectBarButton;
@property (nonatomic, strong) UIBarButtonItem *doneBarButton;
@property (nonatomic, strong) UIBarButtonItem *deleteSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *setActionSelectedButton;
@property (nonatomic, strong) UIPanGestureRecognizer *panSelectGesture;
@property (nonatomic, assign) BOOL panIsSelecting;
@property (nonatomic, strong) NSTimer *panAutoScrollTimer;
@property (nonatomic, assign) CGFloat panAutoScrollSpeed;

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
    self.tableView.estimatedRowHeight = 50;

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

    // 连续滑动多选：手指滑过 cell 时自动切换选中态
    self.panSelectGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePanSelect:)];
    self.panSelectGesture.delegate = self;
    self.panSelectGesture.enabled = NO; // 只在编辑模式下激活
    [self.tableView addGestureRecognizer:self.panSelectGesture];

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
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    [self.tableView setEditing:YES animated:YES];
    self.panSelectGesture.enabled = YES;

    self.navigationItem.rightBarButtonItems = @[self.doneBarButton];
    self.navigationItem.leftBarButtonItem = nil;

    self.toolbarItems = @[
        self.deleteSelectedButton,
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],
        self.setActionSelectedButton,
    ];
    [self.navigationController setToolbarHidden:NO animated:YES];
    [self updateDeleteButtonTitle];
}

- (void)exitSelectMode {
    [self.tableView setEditing:NO animated:YES];
    self.panSelectGesture.enabled = NO;
    [self.panAutoScrollTimer invalidate];
    self.panAutoScrollTimer = nil;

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
    if (selected.count == 0) {
        self.deleteSelectedButton.title = @"删除";
        self.deleteSelectedButton.enabled = NO;
        self.setActionSelectedButton.enabled = NO;
    } else {
        self.deleteSelectedButton.title = [NSString stringWithFormat:@"删除（%lu）", (unsigned long)selected.count];
        self.deleteSelectedButton.enabled = YES;
        self.setActionSelectedButton.enabled = YES;
    }
}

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
        for (FLEXingRule *rule in toDelete) {
            [[FLEXingRuleStore sharedStore] deleteLocalRuleWithUUID:rule.ruleUUID error:nil];
        }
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

/// 连续滑动多选：手指按下时记录首个 cell 的选中状态作为基准方向（选/取消），
/// 滑过其他 cell 时保持相同操作，实现 iOS Mail 式的连划多选。
- (void)handlePanSelect:(UIPanGestureRecognizer *)pan {
    CGPoint location = [pan locationInView:self.tableView];
    NSIndexPath *ip = [self.tableView indexPathForRowAtPoint:location];

    switch (pan.state) {
        case UIGestureRecognizerStateBegan: {
            if (!ip) return;
            NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows ?: @[];
            self.panIsSelecting = ![selected containsObject:ip];
            if (self.panIsSelecting) {
                [self.tableView selectRowAtIndexPath:ip animated:NO scrollPosition:UITableViewScrollPositionNone];
            } else {
                [self.tableView deselectRowAtIndexPath:ip animated:NO];
            }
            [self updateDeleteButtonTitle];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (ip) {
                NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows ?: @[];
                BOOL alreadySelected = [selected containsObject:ip];
                if (self.panIsSelecting && !alreadySelected) {
                    [self.tableView selectRowAtIndexPath:ip animated:NO scrollPosition:UITableViewScrollPositionNone];
                    [self updateDeleteButtonTitle];
                } else if (!self.panIsSelecting && alreadySelected) {
                    [self.tableView deselectRowAtIndexPath:ip animated:NO];
                    [self updateDeleteButtonTitle];
                }
            }
            [self updateAutoScrollForPanLocation:[pan locationInView:self.view]];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            [self.panAutoScrollTimer invalidate];
            self.panAutoScrollTimer = nil;
            break;
        default:
            break;
    }
}

- (void)updateAutoScrollForPanLocation:(CGPoint)pt {
    CGFloat h = self.view.bounds.size.height;
    CGFloat edge = 60.0;
    CGFloat speed = 0;
    if (pt.y < edge) {
        speed = -((edge - pt.y) / edge) * 8.0;
    } else if (pt.y > h - edge) {
        speed = ((pt.y - (h - edge)) / edge) * 8.0;
    }
    self.panAutoScrollSpeed = speed;
    if (fabs(speed) > 0.1) {
        if (!self.panAutoScrollTimer) {
            self.panAutoScrollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0/60.0
                                                                       target:self
                                                                     selector:@selector(autoScrollFire)
                                                                     userInfo:nil
                                                                      repeats:YES];
        }
    } else {
        [self.panAutoScrollTimer invalidate];
        self.panAutoScrollTimer = nil;
    }
}

- (void)autoScrollFire {
    UIScrollView *sv = self.tableView;
    CGFloat maxY = sv.contentSize.height - sv.bounds.size.height + sv.contentInset.bottom;
    CGFloat newY = sv.contentOffset.y + self.panAutoScrollSpeed;
    newY = MAX(-sv.contentInset.top, MIN(newY, maxY));
    sv.contentOffset = CGPointMake(sv.contentOffset.x, newY);
}

// 让自定义 pan-to-select 和 tableView 自身的滚动 pan 并发识别，不互相 cancel。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g1
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)g2 {
    if (g1 == self.panSelectGesture || g2 == self.panSelectGesture) return YES;
    return NO;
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
        }
        [rules addObject:rule];
    }

    NSMutableArray<NSDictionary *> *sections = [NSMutableArray array];
    for (NSString *bundleID in groups) {
        NSMutableArray<FLEXingRule *> *rules = groups[bundleID];
        [rules sortUsingComparator:^NSComparisonResult(FLEXingRule *left, FLEXingRule *right) {
            if (left.enabled != right.enabled) return left.enabled ? NSOrderedAscending : NSOrderedDescending;
            if (left.layer != right.layer) return left.layer < right.layer ? NSOrderedAscending : NSOrderedDescending;
            return [(left.name ?: left.className ?: left.ruleUUID ?: @"")
                    caseInsensitiveCompare:(right.name ?: right.className ?: right.ruleUUID ?: @"")];
        }];
        [sections addObject:@{
            FLEXingBundleIDKey: bundleID,
            FLEXingAppNameKey: [self displayNameForBundle:bundleID],
            FLEXingRulesKey: [rules copy]
        }];
    }

    [sections sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        NSUInteger leftEnabled = [self enabledCountInRules:left[FLEXingRulesKey]];
        NSUInteger rightEnabled = [self enabledCountInRules:right[FLEXingRulesKey]];
        if (leftEnabled != rightEnabled) return leftEnabled > rightEnabled ? NSOrderedAscending : NSOrderedDescending;
        return [left[FLEXingAppNameKey] caseInsensitiveCompare:right[FLEXingAppNameKey]];
    }];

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
    FLEXingQuickRuleViewController *quick =
        [[FLEXingQuickRuleViewController alloc] initWithDefaultBundleID:nil];
    __weak typeof(self) weakSelf = self;
    quick.onSaved = ^(FLEXingRule *rule) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf reloadRules];
    };
    [self.navigationController pushViewController:quick animated:YES];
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
    NSArray *rules = self.sections[(NSUInteger)section][FLEXingRulesKey];
    return (NSInteger)rules.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (self.sections.count == 0) return [self hasActiveFilter] ? @"没有匹配的规则" : @"当前规则";
    NSDictionary *group = self.sections[(NSUInteger)section];
    NSArray *rules = group[FLEXingRulesKey];
    NSUInteger enabled = [self enabledCountInRules:rules];
    return [NSString stringWithFormat:@"%@ · %lu/%lu 启用",
            group[FLEXingAppNameKey], (unsigned long)enabled, (unsigned long)rules.count];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (self.sections.count == 0 || section == (NSInteger)self.sections.count - 1) {
        if (self.sections.count == 0) {
            return [self hasActiveFilter]
                ? @"换个关键词，或把用途筛选切回「全部」查看所有规则。"
                : @"还没有规则。点右上角 + 按用途快速新建元素或方法规则。";
        }
        return @"点击行编辑，左滑复制或删除。重启目标 App 后生效。";
    }
    return nil;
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
        cell.detailTextLabel.text = filtered ? @"尝试搜索类名、应用名，或切换「全部」" : @"点击右上角 + 按用途快速新建";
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

    cell.textLabel.text = rule.name.length > 0 ? rule.name : target;
    cell.textLabel.numberOfLines = 1;
    cell.textLabel.textColor = rule.enabled ? UIColor.labelColor : UIColor.tertiaryLabelColor;

    NSString *failure = rule.installStatus ?: @"";
    BOOL failed = [failure containsString:@"失败"] || [failure containsString:@"不支持"] || [failure containsString:@"不一致"];

    // 单行 detail：用途 + layer，失败时附错误摘要；name 存在时省略 target（避免重复）。
    NSString *detail;
    if (failed) {
        detail = [NSString stringWithFormat:@"%@ · %@ · %@",
                  FLEXingRuleActionDisplayName(rule.action),
                  FLEXingRuleLayerShortName(rule.layer),
                  failure];
    } else if (rule.name.length > 0) {
        // name 已在 textLabel，detail 只展示 target + layer 作为技术摘要
        detail = [NSString stringWithFormat:@"%@ · %@",
                  target,
                  FLEXingRuleLayerShortName(rule.layer)];
    } else {
        // 没有 name：target 已在 textLabel，detail 展示用途 + layer
        detail = [NSString stringWithFormat:@"%@ · %@",
                  FLEXingRuleActionDisplayName(rule.action),
                  FLEXingRuleLayerShortName(rule.layer)];
    }
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.textColor = failed ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 1;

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

    UIContextualAction *copyAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:@"复制"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        [self duplicateRule:rule];
        completionHandler(YES);
    }];
    copyAction.backgroundColor = UIColor.systemBlueColor;

    return [UISwipeActionsConfiguration configurationWithActions:@[deleteAction, copyAction]];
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
            actionWithTitle:@"复制规则"
                      image:[UIImage systemImageNamed:@"doc.on.doc"]
                 identifier:nil
                    handler:^(UIAction *action) {
            [strongSelf duplicateRule:rule];
        }];
        UIAction *remove = [UIAction
            actionWithTitle:@"删除规则"
                      image:[UIImage systemImageNamed:@"trash"]
                 identifier:nil
                    handler:^(UIAction *action) {
            [strongSelf deleteRule:rule];
        }];
        remove.attributes = UIMenuElementAttributesDestructive;

        NSMutableArray<UIMenuElement *> *children = [NSMutableArray arrayWithObjects:toggle, duplicate, remove, nil];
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
