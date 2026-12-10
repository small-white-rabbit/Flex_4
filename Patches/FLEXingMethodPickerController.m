//
//  FLEXingMethodPickerController.m
//  FlexPatch — 从运行时选取方法快速生成规则
//

#import "FLEXingMethodPickerController.h"
#import "../Shared/FLEXingPathSearch.h"
#import "../Shared/FLEXingUIStyle.h"
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"
#import "FLEXingRuleStore.h"
#import "FLEXingRuleInstaller.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingTypeEncoding.h"
#import <objc/runtime.h>
#import <string.h>

// ─── 前向声明（方法列表页在本文件后段定义）────────────────────────────────────
@interface FLEXingMethodListController : UITableViewController
- (instancetype)initWithClass:(Class)cls bundleID:(NSString *)bundleID;
@property (nonatomic, copy, nullable) void (^onSaved)(FLEXingRule *rule);
@end

// ─── FLEXingMethodPickerController（类搜索页）────────────────────────────────

@interface FLEXingMethodPickerController () <UISearchResultsUpdating, UISearchBarDelegate>
@property (nonatomic, copy)   NSString *bundleID;
@property (nonatomic, strong) NSArray<NSString *> *allClasses;      // 全量，启动时一次性加载
@property (nonatomic, strong) NSArray<NSString *> *filteredClasses; // 搜索结果
@property (nonatomic, strong) UISearchController *searchController;
@end

@implementation FLEXingMethodPickerController

- (instancetype)initForBundle:(NSString *)bundleID {
    self = [super initWithStyle:UITableViewStylePlain];
    _bundleID = bundleID ?: @"";
    return self;
}

// ─── viewDidLoad ──────────────────────────────────────────────────────────────

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"选择类";
    self.tableView.backgroundColor = UIColor.systemBackgroundColor;
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"ClassCell"];

    // 取消按钮
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
        target:self action:@selector(_cancel)];

    // 搜索控制器
    _searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    _searchController.searchResultsUpdater = self;
    _searchController.obscuresBackgroundDuringPresentation = NO;
    // 搜索激活时保持导航栏可见，否则搜索框上移会盖住左侧「取消」按钮。
    _searchController.hidesNavigationBarDuringPresentation = NO;
    _searchController.searchBar.placeholder = @"类名搜索（空格分隔多级关键词）";
    _searchController.searchBar.delegate = self;
    self.navigationItem.searchController = _searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    // 异步加载类列表（objc_copyClassList 在大型 App 里有几千个类，放后台）
    [self _loadClassesAsync];
}

- (void)_cancel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

// ─── 类列表加载（后台线程枚举，主线程刷新）────────────────────────────────────

- (void)_loadClassesAsync {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        unsigned int count = 0;
        Class *classList = objc_copyClassList(&count);

        NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:count];
        for (unsigned int i = 0; i < count; i++) {
            const char *name = class_getName(classList[i]);
            if (name) {
                [names addObject:[NSString stringWithUTF8String:name]];
            }
        }
        free(classList);

        // 排序：按类名字母升序
        [names sortUsingSelector:@selector(compare:)];

        dispatch_async(dispatch_get_main_queue(), ^{
            self->_allClasses = [names copy];
            // 类列表是异步枚举的，期间用户可能已经输入了关键词；沿用当前关键词重新过滤，
            // 避免加载完成时把搜索结果覆盖成全量。
            [self updateSearchResultsForSearchController:self->_searchController];
        });
    });
}

// ─── UISearchResultsUpdating ──────────────────────────────────────────────────

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSArray<NSString *> *tokens = [FLEXingPathSearch tokensForQuery:sc.searchBar.text];
    if (tokens.count == 0) {
        _filteredClasses = _allClasses;
    } else {
        // 类名没有天然层级：单行退化，多个词按在类名里出现的顺序命中。
        NSMutableArray<NSString *> *filtered = [NSMutableArray array];
        for (NSString *className in _allClasses) {
            if ([FLEXingPathSearch matchesTokens:tokens levels:@[className]]) {
                [filtered addObject:className];
            }
        }
        _filteredClasses = filtered;
    }
    [self.tableView reloadData];
}

// ─── UITableViewDataSource / Delegate ────────────────────────────────────────

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    if (_filteredClasses.count == 0 && _allClasses.count == 0) {
        return 1; // 加载中占位行
    }
    return (NSInteger)_filteredClasses.count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"ClassCell" forIndexPath:ip];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;

    if (_filteredClasses.count == 0 && _allClasses.count == 0) {
        cell.textLabel.text = @"正在加载类列表…";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    NSString *name = _filteredClasses[(NSUInteger)ip.row];
    cell.textLabel.text = name;
    cell.textLabel.textColor = UIColor.labelColor;
    // 子标题显示所在镜像（可选，不影响功能）
    cell.detailTextLabel.text = nil;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (_filteredClasses.count == 0) return;

    NSString *className = _filteredClasses[(NSUInteger)ip.row];
    Class cls = objc_getClass(className.UTF8String);
    if (!cls) return;

    FLEXingMethodListController *methodVC =
        [[FLEXingMethodListController alloc] initWithClass:cls bundleID:_bundleID];
    __weak typeof(self) weak = self;
    methodVC.onSaved = ^(FLEXingRule *rule) {
        if (weak.onSaved) weak.onSaved(rule);
        [weak dismissViewControllerAnimated:YES completion:nil];
    };
    [self.navigationController pushViewController:methodVC animated:YES];
}

@end

// ─── 方法条目模型（内部） ─────────────────────────────────────────────────────

@interface _FLEXingMethodEntry : NSObject
@property (nonatomic, copy)   NSString *selectorName;
@property (nonatomic, copy)   NSString *typeEncoding;
@property (nonatomic)         BOOL      isClassMethod;
@property (nonatomic, weak)   Class     ownerClass;   // 仅用于展示，不持有
@end

@implementation _FLEXingMethodEntry
@end

// ─── 前向声明（快速确认页在本文件更后段定义）─────────────────────────────────
@interface FLEXingRuleQuickConfirmController : UITableViewController
- (instancetype)initWithEntry:(_FLEXingMethodEntry *)entry bundleID:(NSString *)bundleID;
@property (nonatomic, copy, nullable) void (^onSaved)(FLEXingRule *rule);
@end

// ─── FLEXingMethodListController（方法列表页）────────────────────────────────

@interface FLEXingMethodListController () <UISearchResultsUpdating, UIGestureRecognizerDelegate>
@property (nonatomic, assign) Class       targetClass;
@property (nonatomic, copy)   NSString   *bundleID;
@property (nonatomic, strong) NSArray<_FLEXingMethodEntry *> *allMethods;
@property (nonatomic, strong) NSArray<_FLEXingMethodEntry *> *filteredMethods;
@property (nonatomic, strong) UISearchController *searchController;
// 分段：0 = 实例方法，1 = 类方法
@property (nonatomic, strong) UISegmentedControl *segControl;
// 批量添加（多选模式）
@property (nonatomic, strong) UIBarButtonItem *selectButton;
@property (nonatomic, strong) UIBarButtonItem *doneButton;
@property (nonatomic, strong) UIBarButtonItem *addButton;
@property (nonatomic, assign) BOOL bridgeAvailable;
// 全选 / 两指拖选
/// 选择模式下的「全选 / 全不选」，放在导航栏左侧。
@property (nonatomic, strong) UIBarButtonItem *selectAllNavButton;
@property (nonatomic, assign) BOOL allSelected;
// 自定义多选：不依赖系统 editing 选择，单点/两指拖动都由自己的手势驱动。
@property (nonatomic, assign) BOOL selecting;
@property (nonatomic, strong) NSMutableSet<NSIndexPath *> *selectedIndexPaths;
@property (nonatomic, strong) UITapGestureRecognizer *selectionTapRecognizer;
@property (nonatomic, strong) UIPanGestureRecognizer *selectionPanRecognizer;
@property (nonatomic, assign) NSInteger lastDragRow;
@property (nonatomic, assign) BOOL dragSelectState;
- (void)_showBatchAlert:(NSString *)message;
@end

@implementation FLEXingMethodListController

- (instancetype)initWithClass:(Class)cls bundleID:(NSString *)bundleID {
    self = [super initWithStyle:UITableViewStylePlain];
    _targetClass = cls;
    _bundleID    = bundleID ?: @"";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = [NSString stringWithFormat:@"%s", class_getName(_targetClass)];
    self.tableView.backgroundColor = UIColor.systemBackgroundColor;
    // 不用 registerClass，直接在 cellForRow 里创建 Subtitle 样式的 cell

    self.selectionTapRecognizer = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(_handleSelectionTap:)];
    self.selectionTapRecognizer.cancelsTouchesInView = NO;
    self.selectionTapRecognizer.delegate = self;
    self.selectionTapRecognizer.enabled = NO;
    // 挂在导航控制器视图上而不是 tableView：即使列表底部有浮层 / 空白带遮挡，
    // 单点也能落到手势上；坐标仍换算到 tableView，非行区域会返回 nil 自然忽略。
    UIView *tapHost = self.navigationController.view ?: self.tableView;
    [tapHost addGestureRecognizer:self.selectionTapRecognizer];

    // 两指拖动多选：自己按行区间补齐，避免快速拖动漏选。
    self.selectionPanRecognizer = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(_handleSelectionPan:)];
    self.selectionPanRecognizer.minimumNumberOfTouches = 2;
    self.selectionPanRecognizer.maximumNumberOfTouches = 2;
    self.selectionPanRecognizer.cancelsTouchesInView = NO;
    self.selectionPanRecognizer.delegate = self;
    self.selectionPanRecognizer.enabled = NO;
    [self.tableView addGestureRecognizer:self.selectionPanRecognizer];

    // 导航栏空间有限：固定宽度 + 短标题，避免 modal / 窄屏下标题视图被挤压导致整页变形。
    _segControl = [[UISegmentedControl alloc]
        initWithItems:@[@"实例 (-)", @"类 (+)"]];
    _segControl.selectedSegmentIndex = 0;
    [_segControl addTarget:self action:@selector(_segChanged)
        forControlEvents:UIControlEventValueChanged];
    _segControl.apportionsSegmentWidthsByContent = NO;
    // titleView 由导航栏按 frame 布局；这里直接给固定宽度，避免与导航栏自动布局冲突。
    _segControl.frame = CGRectMake(0, 0, 176, 32);
    self.navigationItem.titleView = _segControl;

    // 搜索
    _searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    _searchController.searchResultsUpdater = self;
    _searchController.obscuresBackgroundDuringPresentation = NO;
    // 搜索激活时保持导航栏可见，否则分段控件和右侧「选择」按钮会一起被盖掉。
    _searchController.hidesNavigationBarDuringPresentation = NO;
    _searchController.searchBar.placeholder = @"空格分层：类名 方法名";
    self.navigationItem.searchController = _searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = YES;
    self.definesPresentationContext = YES;

    // 批量添加：FLEXingRuleBridge 只在注入侧编译，用运行时查找避免 Manager 链接失败
    Class bridgeClass = NSClassFromString(@"FLEXingRuleBridge");
    self.bridgeAvailable = (bridgeClass != Nil);
    if (self.bridgeAvailable) {
        self.selectButton = [[UIBarButtonItem alloc]
            initWithTitle:@"选择" style:UIBarButtonItemStylePlain
                   target:self action:@selector(_enterSelectMode)];
        self.navigationItem.rightBarButtonItem = self.selectButton;
    }
    self.doneButton = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(_exitSelectMode)];
    self.addButton = [[UIBarButtonItem alloc]
        initWithTitle:@"添加所选" style:UIBarButtonItemStyleDone
                target:self action:@selector(_addSelected)];
    self.addButton.enabled = NO;

    // 全选 / 全不选（导航栏左侧，选择模式显示）
    self.selectAllNavButton = [[UIBarButtonItem alloc]
        initWithTitle:@"全选" style:UIBarButtonItemStylePlain
               target:self action:@selector(_toggleSelectAll)];

    // 「选择 / 全选 / 添加所选 / 完成」统一字体与颜色，不跟随宿主 App 的 appearance。
    // 选择模式下才会挂上 navigationItem，这里先把四个按钮逐个写死属性。
    FLEXingStyleBarButtonItem(self.selectButton, nil);
    FLEXingStyleBarButtonItem(self.doneButton, nil);
    FLEXingStyleBarButtonItem(self.addButton, nil);
    FLEXingStyleBarButtonItem(self.selectAllNavButton, nil);
    FLEXingApplyUniformAppearance(self);
    [self _reloadMethods];
}

// 手势挂在 navigationController.view 上，离开页面时必须关掉，避免返回后
// 残留的手势继续响应（target 失效）或误触其他页面。
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.selectionTapRecognizer.enabled = self.selecting;
    self.selectionPanRecognizer.enabled = self.selecting;
    FLEXingApplyUniformAppearance(self);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.selectionTapRecognizer.enabled = NO;
    self.selectionPanRecognizer.enabled = NO;
}

// ─── 批量多选模式 ─────────────────────────────────────────────────────────────

- (void)_enterSelectMode {
    // 完全自管选择：不进入系统 editing，避免模态/浮层里系统选择手势吞掉单点。
    self.selecting = YES;
    [self.selectedIndexPaths removeAllObjects];
    self.selectionTapRecognizer.enabled = YES;
    self.selectionPanRecognizer.enabled = YES;
    self.allSelected = NO;
    self.selectAllNavButton.title = @"全选";

    // 选择模式全部走导航栏：左侧全选，右侧完成 + 添加所选。
    // 不再使用底部自定义操作条，彻底避开 form sheet / 浮层裁剪导致点不到的问题。
    self.navigationItem.titleView = nil;
    self.title = @"选择方法";
    self.navigationItem.leftBarButtonItem = self.selectAllNavButton;
    self.navigationItem.rightBarButtonItems = @[self.doneButton, self.addButton];

    // 已创建的 cell 不会自动重算 accessoryType；这里重载一次让勾选态生效。
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.tableView reloadData];
    });
    [self _updateAddButton];
}

- (void)_exitSelectMode {
    self.selecting = NO;
    [self.selectedIndexPaths removeAllObjects];
    self.selectionTapRecognizer.enabled = NO;
    self.selectionPanRecognizer.enabled = NO;
    self.allSelected = NO;
    self.selectAllNavButton.title = @"全选";

    self.navigationItem.leftBarButtonItem = nil;
    self.navigationItem.rightBarButtonItems = nil;
    self.navigationItem.rightBarButtonItem = self.bridgeAvailable ? self.selectButton : nil;
    self.navigationItem.titleView = self.segControl;
    self.title = NSStringFromClass(self.targetClass);
    [self.tableView reloadData];
}

- (NSMutableSet<NSIndexPath *> *)selectedIndexPaths {
    if (!_selectedIndexPaths) _selectedIndexPaths = [NSMutableSet set];
    return _selectedIndexPaths;
}

- (BOOL)_isRowSelectable:(NSIndexPath *)indexPath {
    return self.selecting && _filteredMethods.count > 0 &&
        indexPath.row >= 0 && indexPath.row < (NSInteger)_filteredMethods.count;
}

- (void)_setSelected:(BOOL)selected forIndexPath:(NSIndexPath *)indexPath {
    if (![self _isRowSelectable:indexPath]) return;
    if (selected) [self.selectedIndexPaths addObject:indexPath];
    else [self.selectedIndexPaths removeObject:indexPath];

    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];
    if (cell) {
        cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark
                                      : UITableViewCellAccessoryNone;
        _FLEXingMethodEntry *entry = _filteredMethods[(NSUInteger)indexPath.row];
        BOOL unsupported = [FLEXingTypeEncoding
            unsupportedReasonForTypeEncoding:entry.typeEncoding] != nil;
        cell.textLabel.textColor = (selected || unsupported)
            ? UIColor.secondaryLabelColor : UIColor.labelColor;
    }
}

- (void)_handleSelectionTap:(UITapGestureRecognizer *)gesture {
    if (!self.selecting) return;
    CGPoint point = [gesture locationInView:self.tableView];
    NSIndexPath *indexPath = [self.tableView indexPathForRowAtPoint:point];
    if (![self _isRowSelectable:indexPath]) return;

    BOOL selected = ![self.selectedIndexPaths containsObject:indexPath];
    [self _setSelected:selected forIndexPath:indexPath];
    [self _updateAddButton];
}

- (void)_handleSelectionPan:(UIPanGestureRecognizer *)gesture {
    if (!self.selecting) return;
    CGPoint point = [gesture locationInView:self.tableView];
    NSIndexPath *indexPath = [self.tableView indexPathForRowAtPoint:point];
    if (![self _isRowSelectable:indexPath]) return;

    if (gesture.state == UIGestureRecognizerStateBegan) {
        // 初始行的反向状态决定整段拖动是“选”还是“取消选”。
        self.dragSelectState = ![self.selectedIndexPaths containsObject:indexPath];
        self.lastDragRow = indexPath.row;
        [self _setSelected:self.dragSelectState forIndexPath:indexPath];
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        NSInteger from = MIN(self.lastDragRow, indexPath.row);
        NSInteger to = MAX(self.lastDragRow, indexPath.row);
        for (NSInteger row = from; row <= to; row++) {
            [self _setSelected:self.dragSelectState
                  forIndexPath:[NSIndexPath indexPathForRow:row inSection:0]];
        }
        self.lastDragRow = indexPath.row;
    }
    [self _updateAddButton];
}

// 单点手势挂在导航控制器视图上，能覆盖列表底部的浮层/空白带；但它同时也会
// 收到导航栏「全选 / 全不选」「添加所选」「完成」等按钮的触摸，并把这些触摸
// 按表格坐标换算成某一行，导致刚点完全选又少勾一个、或点了全不选仍残留勾选。
// 这里直接拒绝落在控件/导航栏/工具栏上的触摸，按钮的点击交还给 UIBarButtonItem。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer != self.selectionTapRecognizer) return YES;
    UIView *view = touch.view;
    while (view) {
        if ([view isKindOfClass:UIControl.class]) return NO;
        if ([view isKindOfClass:UINavigationBar.class]) return NO;
        if ([view isKindOfClass:UIToolbar.class]) return NO;
        view = view.superview;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (void)_toggleSelectAll {
    if (_filteredMethods.count == 0) {
        [self _showBatchAlert:@"当前没有可添加的方法。"];
        return;
    }
    // 直接按“已选数量是否覆盖全部行”决定，而不是依赖上一次的 allSelected 标记：
    // 手势/搜索可能让标记与实际选择短暂不同步，按实际数量判断才能保证
    // 点「全选」一定是全选、点「全不选」一定清空。
    BOOL selectAll = self.selectedIndexPaths.count < (NSUInteger)_filteredMethods.count;
    self.allSelected = selectAll;
    self.selectAllNavButton.title = selectAll ? @"全不选" : @"全选";

    [self.selectedIndexPaths removeAllObjects];
    if (selectAll) {
        NSInteger rows = (NSInteger)_filteredMethods.count;
        for (NSInteger row = 0; row < rows; row++) {
            [self.selectedIndexPaths addObject:
                [NSIndexPath indexPathForRow:row inSection:0]];
        }
    }
    [self.tableView reloadData];
    [self _updateAddButton];
}

// iOS 13+ 原生两指拖选：开始时进入现有多选模式，单指始终只负责滚动或点选。
- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    return self.bridgeAvailable && _filteredMethods.count > 0;
}

- (void)tableView:(UITableView *)tableView
didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if (!self.selecting) {
        [self _enterSelectMode];
    }
}

- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)tableView {
    [self _updateAddButton];
}

- (void)_updateAddButton {
    NSUInteger count = self.selectedIndexPaths.count;
    // 手动点选可能让「全选」状态失真，这里统一同步按钮文案。
    BOOL allSelected = _filteredMethods.count > 0 &&
        count == _filteredMethods.count;
    self.allSelected = allSelected;
    self.selectAllNavButton.title = allSelected ? @"全不选" : @"全选";
    self.addButton.enabled = count > 0;
    self.addButton.title = count > 0
        ? [NSString stringWithFormat:@"添加所选（%lu）", (unsigned long)count]
        : @"添加所选";
}

- (void)_addSelected {
    NSArray<NSIndexPath *> *selected = [[self.selectedIndexPaths allObjects]
        sortedArrayUsingComparator:^NSComparisonResult(NSIndexPath *a, NSIndexPath *b) {
            return [a compare:b];
        }];
    if (selected.count == 0) {
        [self _showBatchAlert:@"请先勾选要添加的方法。"];
        return;
    }

    NSString *className = [NSString stringWithFormat:@"%s", class_getName(_targetClass)];
    NSMutableArray<NSDictionary *> *drafts = [NSMutableArray arrayWithCapacity:selected.count];
    for (NSIndexPath *ip in selected) {
        if (ip.row < 0 || ip.row >= (NSInteger)_filteredMethods.count) continue;
        _FLEXingMethodEntry *e = _filteredMethods[(NSUInteger)ip.row];
        // kind: 4 = 实例方法(FLEXMetadataKindMethods)，5 = 类方法(FLEXMetadataKindClassMethods)
        [drafts addObject:@{
            @"kind":         @(e.isClassMethod ? 5 : 4),
            @"className":    className ?: @"",
            @"name":         e.selectorName ?: @"",
            @"typeEncoding": e.typeEncoding ?: @"",
        }];
    }
    if (drafts.count == 0) {
        [self _showBatchAlert:@"所选方法无法生成规则草稿。"];
        return;
    }

    // 动态调用 +[FLEXingRuleBridge batchAddRuleDrafts:fromViewController:]，
    // 避免在未链接该类的 Manager 目标里产生未定义符号。
    Class bridgeClass = NSClassFromString(@"FLEXingRuleBridge");
    SEL batchSel = NSSelectorFromString(@"batchAddRuleDrafts:fromViewController:");
    BOOL bridgeAvailable = (bridgeClass != Nil) && [bridgeClass respondsToSelector:batchSel];

    [self _exitSelectMode];

    if (!bridgeAvailable) {
        // 以前这里直接跳过，用户只会看到「点了没反应」。
        [self _showBatchAlert:@"当前运行环境不支持批量添加规则，请在目标 App 的 FLEX 面板中操作。"];
        return;
    }

    // 等退出选择态的界面更新完成后的下一轮主循环再调用桥接，避免过渡中
    // present 被系统丢弃，表现为点击「添加所选」没有任何反应。
    dispatch_async(dispatch_get_main_queue(), ^{
        ((void(*)(id, SEL, NSArray *, UIViewController *))
            [bridgeClass methodForSelector:batchSel])(bridgeClass, batchSel, drafts, self);
    });
}

- (void)_showBatchAlert:(NSString *)message {
    if (self.presentedViewController) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"批量添加"
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)_segChanged {
    // 切换段时退出多选（实例/类方法的选择互不相干）
    if (self.selecting) [self _exitSelectMode];
    // 切换段时清空搜索并重载
    _searchController.searchBar.text = @"";
    [self _reloadMethods];
}

// ─── 枚举方法 ─────────────────────────────────────────────────────────────────

- (void)_reloadMethods {
    BOOL wantClassMethods = (_segControl.selectedSegmentIndex == 1);
    // 类方法查元类
    Class lookupClass = wantClassMethods ? object_getClass(_targetClass) : _targetClass;

    unsigned int count = 0;
    Method *methods = class_copyMethodList(lookupClass, &count);

    NSMutableArray<_FLEXingMethodEntry *> *entries =
        [NSMutableArray arrayWithCapacity:count];

    for (unsigned int i = 0; i < count; i++) {
        Method m = methods[i];
        SEL sel  = method_getName(m);
        const char *enc = method_getTypeEncoding(m);

        _FLEXingMethodEntry *e = [_FLEXingMethodEntry new];
        e.selectorName  = NSStringFromSelector(sel);
        e.typeEncoding  = enc ? [NSString stringWithUTF8String:enc] : @"";
        e.isClassMethod = wantClassMethods;
        e.ownerClass    = _targetClass;
        [entries addObject:e];
    }
    free(methods);

    // 按方法名排序
    [entries sortUsingComparator:^NSComparisonResult(_FLEXingMethodEntry *a, _FLEXingMethodEntry *b) {
        return [a.selectorName compare:b.selectorName];
    }];

    _allMethods      = [entries copy];
    _filteredMethods = _allMethods;
    // 数据换了，旧 indexPath 全部失效，必须清空选择。
    [self.selectedIndexPaths removeAllObjects];
    self.allSelected = NO;
    self.selectAllNavButton.title = @"全选";
    [self.tableView reloadData];
    if (self.selecting) [self _updateAddButton];
}

// ─── UISearchResultsUpdating ──────────────────────────────────────────────────

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSArray<NSString *> *tokens = [FLEXingPathSearch tokensForQuery:sc.searchBar.text];
    if (tokens.count == 0) {
        _filteredMethods = _allMethods;
    } else {
        // 一级类名 → 二级方法名：例如 "ad load" 命中 AdManager 里的 loadXxx。
        NSString *owner = NSStringFromClass(_targetClass) ?: @"";
        NSMutableArray<_FLEXingMethodEntry *> *filtered = [NSMutableArray array];
        for (_FLEXingMethodEntry *entry in _allMethods) {
            if ([FLEXingPathSearch matchesTokens:tokens
                                         levels:@[owner, entry.selectorName ?: @""]]) {
                [filtered addObject:entry];
            }
        }
        _filteredMethods = filtered;
    }
    // 过滤后行号变化，旧 indexPath 不再指向原方法，必须清空。
    [self.selectedIndexPaths removeAllObjects];
    self.allSelected = NO;
    self.selectAllNavButton.title = @"全选";
    [self.tableView reloadData];
    if (self.selecting) [self _updateAddButton];
}

// ─── UITableViewDataSource / Delegate ────────────────────────────────────────

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return (NSInteger)_filteredMethods.count ?: 1;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    // 用 Subtitle 样式才能显示 detailTextLabel
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"MethodCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"MethodCell"];
    }
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.numberOfLines = 1;

    if (_filteredMethods.count == 0) {
        cell.textLabel.text = @"无方法";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    _FLEXingMethodEntry *e = _filteredMethods[(NSUInteger)ip.row];
    cell.textLabel.text = e.selectorName;
    cell.textLabel.textColor = UIColor.labelColor;

    // typeEncoding：显示在 detailTextLabel，加可读描述
    NSString *readable = [FLEXingTypeEncoding readableDescriptionForTypeEncoding:e.typeEncoding];
    // 检查阶段1支持情况
    NSString *unsupported = [FLEXingTypeEncoding unsupportedReasonForTypeEncoding:e.typeEncoding];
    if (unsupported) {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"⚠ %@  %@", readable, e.typeEncoding];
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
    } else {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@  %@", readable, e.typeEncoding];
    }
    // 选择态由 selectedIndexPaths 驱动；非选择态才显示右侧箭头。
    BOOL rowSelected = [self.selectedIndexPaths containsObject:ip];
    if (self.selecting) {
        cell.accessoryType = rowSelected ? UITableViewCellAccessoryCheckmark
                                         : UITableViewCellAccessoryNone;
        if (rowSelected && !unsupported) {
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
        }
    } else {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    // 选择模式下由自定义手势负责勾选；这里只清掉系统高亮，避免误入确认页。
    if (self.selecting) {
        [tv deselectRowAtIndexPath:ip animated:NO];
        return;
    }
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (_filteredMethods.count == 0) return;

    _FLEXingMethodEntry *e = _filteredMethods[(NSUInteger)ip.row];

    // 阶段1不支持的签名：提示但允许进入（用户可仍然保存规则，installRule 会给出详细错误）
    NSString *unsupported = [FLEXingTypeEncoding unsupportedReasonForTypeEncoding:e.typeEncoding];
    if (unsupported) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"阶段1不支持此签名"
            message:[NSString stringWithFormat:@"%@\n\n仍然可以创建规则，但安装时会提示不支持。", unsupported]
            preferredStyle:UIAlertControllerStyleAlert];
        __weak typeof(self) weak = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"仍然继续" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) { [weak _pushConfirmWithEntry:e]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    [self _pushConfirmWithEntry:e];
}

- (void)_pushConfirmWithEntry:(_FLEXingMethodEntry *)e {
    FLEXingRuleQuickConfirmController *confirm =
        [[FLEXingRuleQuickConfirmController alloc] initWithEntry:e bundleID:_bundleID];
    confirm.onSaved = self.onSaved;
    [self.navigationController pushViewController:confirm animated:YES];
}

@end

// ─── FLEXingRuleQuickConfirmController（快速确认页）──────────────────────────

typedef NS_ENUM(NSInteger, _QCSection) {
    _QCSectionMethod  = 0,   // 只读：类名 / selector / typeEncoding / Hook 模板
    _QCSectionAction  = 1,   // action + 值类型 + 字面量 + abiValidated
    _QCSectionSave    = 2,   // 保存按钮
};

/// 按方法实际返回类型给出允许的值类型；不列出与 ABI 不符的选项。
static NSArray<NSNumber *> *FLEXingQCAllowedValueTypes(NSString *encoding) {
    char ret = encoding.UTF8String[0];
    if (ret == '#') {
        return @[@(FLEXingRuleValueTypeClass), @(FLEXingRuleValueTypeNull)];
    }
    if (FLEXingRuleTypeEncodingIsCGRect(encoding)) {
        return @[@(FLEXingRuleValueTypeCGRect)];
    }
    if (ret == '@') {
        return @[@(FLEXingRuleValueTypeObject), @(FLEXingRuleValueTypeString), @(FLEXingRuleValueTypeNull)];
    }
    if (ret == 'B' || ret == 'c' || ret == 'C') {
        return @[@(FLEXingRuleValueTypeBoolean), @(FLEXingRuleValueTypeInteger)];
    }
    if (ret == 'f' || ret == 'd') {
        return @[@(FLEXingRuleValueTypeFloating)];
    }
    if (ret == 'i' || ret == 'I' || ret == 's' || ret == 'S' ||
        ret == 'l' || ret == 'L' || ret == 'q' || ret == 'Q') {
        return @[@(FLEXingRuleValueTypeInteger), @(FLEXingRuleValueTypeBoolean)];
    }
    return @[@(FLEXingRuleValueTypeVoid)];
}

/// 把 Objective-C typeEncoding 切成类型 token（跳过数字偏移，结构体/带引号类名整段保留）。
static NSArray<NSString *> *FLEXingQCTypeTokens(NSString *encoding) {
    const char *s = encoding.UTF8String;
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    for (const char *p = s; *p != '\0'; ) {
        if (*p >= '0' && *p <= '9') { p++; continue; }
        char c = *p;
        NSUInteger len = 1;
        if (c == '{' || c == '(') {
            char open = c, close = (c == '{') ? '}' : ')';
            int depth = 0;
            const char *cursor = p;
            while (*cursor != '\0') {
                if (*cursor == open) depth++;
                if (*cursor == close) depth--;
                cursor++;
                if (depth == 0) break;
            }
            if (depth == 0) len = (NSUInteger)(cursor - p);
        } else if (c == '@' && p[1] == '"') {
            const char *end = strchr(p + 2, '"');
            if (end) len = (NSUInteger)(end - p + 2);
        }
        char buffer[256];
        NSUInteger copyLen = MIN(len, sizeof(buffer) - 1);
        memcpy(buffer, p, copyLen);
        buffer[copyLen] = '\0';
        [tokens addObject:[NSString stringWithUTF8String:buffer]];
        p += len;
    }
    return tokens;
}

/// 类型编码 → Logos 声明类型。未识别的类型退回 id，并 deliberately 不生成 %orig 返回值。
static NSString *FLEXingQCHookType(NSString *token) {
    char c = token.UTF8String[0];
    switch (c) {
        case 'v': return @"void";
        case '#': return @"Class";
        case 'B': case 'c': case 'C': return @"BOOL";
        case 'i': case 'I': case 's': case 'S': return @"int";
        case 'l': case 'L': return @"long";
        case 'q': case 'Q': return @"long long";
        case 'f': return @"float";
        case 'd': return @"double";
        case ':': return @"SEL";
        case '{': return FLEXingRuleTypeEncodingIsCGRect(token) ? @"CGRect" : @"id";
        default:  return @"id";
    }
}

@interface FLEXingRuleQuickConfirmController ()
@property (nonatomic, strong) _FLEXingMethodEntry *entry;
@property (nonatomic, copy)   NSString             *bundleID;
@property (nonatomic, strong) FLEXingRule          *draft;
@end

@implementation FLEXingRuleQuickConfirmController

- (instancetype)initWithEntry:(_FLEXingMethodEntry *)entry bundleID:(NSString *)bundleID {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    _entry    = entry;
    _bundleID = bundleID ?: @"";

    // 预填草稿
    _draft = [FLEXingRule newLocalRuleForBundle:_bundleID];
    _draft.className    = [NSString stringWithFormat:@"%s", class_getName(entry.ownerClass)];
    _draft.selector     = entry.selectorName;
    _draft.typeEncoding = entry.typeEncoding;
    _draft.isClassMethod = entry.isClassMethod;
    _draft.action       = FLEXingRuleActionSkip;
    _draft.valueType    = FLEXingRuleValueTypeForTypeEncoding(entry.typeEncoding);
    _draft.value        = FLEXingRuleDefaultValueForValueType(_draft.valueType);
    _draft.abiValidated = YES;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"快速确认";
    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
}

// ─── Sections / Rows ─────────────────────────────────────────────────────────

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 3; }

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    switch (s) {
        case _QCSectionMethod: return @"已选方法（只读）";
        case _QCSectionAction: return @"规则设置";
        case _QCSectionSave:   return nil;
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (s == _QCSectionAction) {
        return @"ABI已验证：表示你已在实机确认此方法签名与 typeEncoding 一致，安装时才允许激活规则。Class/CGRect 只在 ABI 已验证且返回类型精确匹配时才会安装。";
    }
    return nil;
}

- (BOOL)_showsValueRows {
    return _draft.action == FLEXingRuleActionReturnValue;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    switch (s) {
        case _QCSectionMethod: return 4; // className, selector, typeEncoding, Hook 模板
        case _QCSectionAction: return [self _showsValueRows] ? 4 : 2; // action, [valueType, value,] abiValidated
        case _QCSectionSave:   return 1; // 保存
        default: return 0;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    switch (ip.section) {
        case _QCSectionMethod: {
            if (ip.row == 0) {
                cell.textLabel.text = @"类名";
                cell.detailTextLabel.text = _draft.className;
            } else if (ip.row == 1) {
                cell.textLabel.text = _draft.isClassMethod ? @"方法（+）" : @"方法（-）";
                cell.detailTextLabel.text = _draft.selector;
            } else if (ip.row == 3) {
                cell.textLabel.text = @"复制 Hook 模板";
                cell.detailTextLabel.text = @"Logos /  %orig 按返回类型生成";
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                cell.textLabel.textColor = UIColor.labelColor;
                cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
                break;
            } else {
                cell.textLabel.text = @"typeEncoding";
                cell.detailTextLabel.text = _draft.typeEncoding;
                // 显示可读描述
                NSString *readable = [FLEXingTypeEncoding readableDescriptionForTypeEncoding:_draft.typeEncoding];
                cell.textLabel.text = [NSString stringWithFormat:@"编码 %@", readable];
            }
            cell.textLabel.textColor    = UIColor.labelColor;
            cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
            break;
        }

        case _QCSectionAction: {
            if (ip.row == 0) {
                // action 选择
                cell.textLabel.text = @"动作";
                cell.detailTextLabel.text = [self _actionShortName:_draft.action];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if ([self _showsValueRows] && ip.row == 1) {
                cell.textLabel.text = @"返回值类型";
                cell.detailTextLabel.text = FLEXingRuleValueTypeShortName(_draft.valueType);
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if ([self _showsValueRows] && ip.row == 2) {
                cell.textLabel.text = @"返回值";
                cell.detailTextLabel.text = _draft.value.length > 0 ? _draft.value : @"(未设置)";
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else {
                // abiValidated 开关
                cell.textLabel.text = @"ABI 已验证";
                UISwitch *sw = [[UISwitch alloc] init];
                sw.on = _draft.abiValidated;
                [sw addTarget:self action:@selector(_toggleABI:)
                    forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = sw;
            }
            break;
        }

        case _QCSectionSave: {
            cell.textLabel.text = @"保存规则";
            cell.textLabel.textAlignment = NSTextAlignmentCenter;
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            break;
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];

    if (ip.section == _QCSectionMethod && ip.row == 3) {
        [self _copyHookTemplate];
        return;
    }
    if (ip.section == _QCSectionAction && ip.row == 0) {
        [self _pickAction];
        return;
    }
    if (ip.section == _QCSectionAction && [self _showsValueRows] && ip.row == 1) {
        [self _pickValueType];
        return;
    }
    if (ip.section == _QCSectionAction && [self _showsValueRows] && ip.row == 2) {
        [self _editValue];
        return;
    }
    if (ip.section == _QCSectionSave) {
        [self _save];
        return;
    }
}

// ─── action 选择 ──────────────────────────────────────────────────────────────

- (void)_pickAction {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"选择动作" message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];

    // L1 常用动作（根据 typeEncoding 返回值类型过滤出合理选项）
    NSArray<NSNumber *> *actions = @[
        @(FLEXingRuleActionSkip),
        @(FLEXingRuleActionReturnValue),
        @(FLEXingRuleActionSetArgument),
        @(FLEXingRuleActionCallOrigThenOverride),
    ];

    for (NSNumber *key in actions) {
        FLEXingRuleAction act = (FLEXingRuleAction)key.integerValue;
        NSString *name = [self _actionShortName:act];
        BOOL current = (_draft.action == act);
        NSString *title = current ? [NSString stringWithFormat:@"✓ %@", name] : name;
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                self->_draft.action = act;
                // 自动设置 layer（L1 方法选取，始终 L1）
                self->_draft.layer = FLEXingRuleLayerL1;
                // 如果 returnValue 且 void 返回，自动切 valueType
                if (act == FLEXingRuleActionReturnValue &&
                    self->_draft.typeEncoding.length > 0 &&
                    self->_draft.typeEncoding.UTF8String[0] == 'v') {
                    // void 方法做 returnValue 没意义，自动改 skip
                    self->_draft.action = FLEXingRuleActionSkip;
                }
                [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:_QCSectionAction]
                             withRowAnimation:UITableViewRowAnimationNone];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_toggleABI:(UISwitch *)sw {
    _draft.abiValidated = sw.on;
}

/// 只列出与 methods 返回类型兼容的 valueType，避免手滑选到 ABI 不符的类型。
- (void)_pickValueType {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"返回值类型"
        message:@"按方法的实际返回类型筛选；Class/CGRect 需 ABI 已验证才会安装"
        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSNumber *item in FLEXingQCAllowedValueTypes(_draft.typeEncoding)) {
        FLEXingRuleValueType type = (FLEXingRuleValueType)item.integerValue;
        NSString *title = type == _draft.valueType
            ? [NSString stringWithFormat:@"✓ %@", FLEXingRuleValueTypeShortName(type)]
            : FLEXingRuleValueTypeShortName(type);
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                if (type != self->_draft.valueType) {
                    self->_draft.valueType = type;
                    self->_draft.value = FLEXingRuleDefaultValueForValueType(type);
                }
                [self.tableView reloadData];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_editValue {
    NSString *hint = _draft.valueType == FLEXingRuleValueTypeCGRect
        ? @"{x,y,w,h} 或 {{x, y}, {w, h}}" : @"";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"返回值"
        message:hint preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = self->_draft.value ?: @"";
        field.placeholder = FLEXingRuleValueTypeShortName(self->_draft.valueType);
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextCorrectionBehaviorNo;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            self->_draft.value = alert.textFields.firstObject.text ?: @"";
            [self.tableView reloadData];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

/// 生成类型正确的 Logos 模板：%orig 的赋值类型必须跟返回类型一致。
/// ReveFlex 式 `id result = %orig` 对 BOOL/CGRect 是 ABI 错误，这里按编码分派。
- (void)_copyHookTemplate {
    NSArray<NSString *> *tokens = FLEXingQCTypeTokens(_draft.typeEncoding ?: @"");
    NSString *returnType = tokens.count > 0 ? FLEXingQCHookType(tokens[0]) : @"id";
    NSArray<NSString *> *selectorParts = [_draft.selector componentsSeparatedByString:@":"];
    NSMutableString *signature = [NSMutableString stringWithFormat:@"%@ (%@)",
        _draft.isClassMethod ? @"+" : @"-", returnType];

    if (tokens.count > 3) {
        NSUInteger argIndex = 0;
        for (NSUInteger i = 3; i < tokens.count; i++) {
            NSString *name = argIndex < selectorParts.count - 1 ? selectorParts[argIndex] : @"";
            [signature appendFormat:@"%@:(%@)arg%lu ", name, FLEXingQCHookType(tokens[i]), (unsigned long)argIndex];
            argIndex++;
        }
    } else {
        // 无用户参数：selector 本身不带冒号，整体作为方法名。
        [signature appendString:_draft.selector ?: @""];
    }

    BOOL isVoid = [returnType isEqualToString:@"void"];
    NSMutableString *code = [NSMutableString string];
    [code appendFormat:@"%%hook %@\n", _draft.className ?: @"目标类"];
    [code appendFormat:@"%@ {\n", [signature stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]];
    if (isVoid) {
        [code appendString:@"    %orig;  // 保留原实现；跳过时删除本行\n"];
    } else {
        [code appendFormat:@"    %@ result = %%orig;  // 按返回类型接收，不要统一写成 id\n", returnType];
        [code appendString:@"    return result;  // 覆盖返回值时改为 return 字面量\n"];
    }
    [code appendString:@"}\n%end\n"];

    [UIPasteboard generalPasteboard].string = code;
    UIAlertController *preview = [UIAlertController alertControllerWithTitle:@"Hook 模板已复制"
        message:code preferredStyle:UIAlertControllerStyleAlert];
    [preview addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:preview animated:YES completion:nil];
}

// ─── 保存 ─────────────────────────────────────────────────────────────────────

- (void)_showSaveError:(NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"保存失败" message:message
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)_save {
    // 新增 ABI 敏感类型：字面量非法或未验证时直接拦下，不产生「保存成功但装不上」的规则。
    if (_draft.valueType == FLEXingRuleValueTypeCGRect &&
        !FLEXingRuleTypeEncodingIsCGRect(_draft.typeEncoding)) {
        [self _showSaveError:@"CGRect 规则要求方法的返回类型精确为 CGRect"];
        return;
    }
    if (_draft.valueType == FLEXingRuleValueTypeClass &&
        _draft.typeEncoding.UTF8String[0] != '#') {
        [self _showSaveError:@"Class 规则要求方法的返回类型为 #"];
        return;
    }
    if ((_draft.valueType == FLEXingRuleValueTypeCGRect ||
         _draft.valueType == FLEXingRuleValueTypeClass) && !_draft.abiValidated) {
        [self _showSaveError:@"Class/CGRect 规则必须先确认 ABI 已验证"];
        return;
    }

    // 给规则一个默认名称（如未命名则用 className.selector）
    if (_draft.name.length == 0) {
        _draft.name = [NSString stringWithFormat:@"%@.%@",
            _draft.className ?: @"?", _draft.selector ?: @"?"];
    }

    NSError *err = nil;
    [[FLEXingRuleStore sharedStore] saveLocalRule:_draft error:&err];
    if (err) {
        [self _showSaveError:err.localizedDescription ?: @"未知错误"];
        return;
    }

#if !FLEXING_MANAGER_APP
    // 触发热重载（Manager App 只编辑规则，不安装 hook）
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
#endif

    if (self.onSaved) self.onSaved(_draft);
    // onSaved 里会 dismiss 整个 nav，不需要再 pop
}

// ─── 工具 ─────────────────────────────────────────────────────────────────────

- (NSString *)_actionShortName:(FLEXingRuleAction)action {
    switch (action) {
        case FLEXingRuleActionSkip:               return @"skip — 跳过原实现";
        case FLEXingRuleActionReturnValue:        return @"returnValue — 覆盖返回值";
        case FLEXingRuleActionSetArgument:        return @"setArgument — 修改参数";
        case FLEXingRuleActionCallOrigThenOverride: return @"callOrigThenOverride";
        default:                                  return @"skip";
    }
}

@end
