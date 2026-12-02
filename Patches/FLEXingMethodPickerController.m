//
//  FLEXingMethodPickerController.m
//  FlexPatch — 从运行时选取方法快速生成规则
//

#import "FLEXingMethodPickerController.h"
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"
#import "FLEXingRuleStore.h"
#import "FLEXingRuleInstaller.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingTypeEncoding.h"
#import <objc/runtime.h>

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
    _searchController.searchBar.placeholder = @"输入类名（如 UIView）";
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
            self->_allClasses      = [names copy];
            self->_filteredClasses = self->_allClasses;
            [self.tableView reloadData];
        });
    });
}

// ─── UISearchResultsUpdating ──────────────────────────────────────────────────

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSString *query = sc.searchBar.text ?: @"";
    if (query.length == 0) {
        _filteredClasses = _allClasses;
    } else {
        // 大小写不敏感子串匹配
        NSPredicate *pred = [NSPredicate predicateWithFormat:
            @"SELF CONTAINS[cd] %@", query];
        _filteredClasses = [_allClasses filteredArrayUsingPredicate:pred];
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
// 全选 / 左侧区域滑动连选
@property (nonatomic, strong) UIPanGestureRecognizer *panGesture;
@property (nonatomic, assign) BOOL panIsSelecting;
@property (nonatomic, strong) NSMutableSet<NSIndexPath *> *visitedDuringPan;
@property (nonatomic, strong) UIBarButtonItem *selectAllButton;
@property (nonatomic, assign) BOOL allSelected;
// 固定在页面底部的多选操作条，避免模态页面的 navigation toolbar 触摸失效
@property (nonatomic, strong) UIToolbar *batchToolbar;
@property (nonatomic, assign) UIEdgeInsets contentInsetBeforeBatch;
@property (nonatomic, assign) UIEdgeInsets indicatorInsetsBeforeBatch;
@property (nonatomic, assign) BOOL batchInsetSaved;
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

    _segControl = [[UISegmentedControl alloc]
        initWithItems:@[@"实例方法 (-)", @"类方法 (+)"]];
    _segControl.selectedSegmentIndex = 0;
    [_segControl addTarget:self action:@selector(_segChanged)
        forControlEvents:UIControlEventValueChanged];
    self.navigationItem.titleView = _segControl;

    // 搜索
    _searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    _searchController.searchResultsUpdater = self;
    _searchController.obscuresBackgroundDuringPresentation = NO;
    _searchController.searchBar.placeholder = @"搜索方法名";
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

    // 全选 / 全不选
    self.selectAllButton = [[UIBarButtonItem alloc]
        initWithTitle:@"全选" style:UIBarButtonItemStylePlain
               target:self action:@selector(_toggleSelectAll)];

    // 操作条由当前 VC 持有并固定到导航层，不依赖 form sheet 的 navigation toolbar。
    self.batchToolbar = [[UIToolbar alloc] init];
    self.batchToolbar.translatesAutoresizingMaskIntoConstraints = NO;
    self.batchToolbar.hidden = YES;
    [self.batchToolbar setItems:@[
        self.selectAllButton,
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],
        self.addButton,
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],
    ] animated:NO];
    UIView *toolbarHost = self.navigationController.view;
    [toolbarHost addSubview:self.batchToolbar];
    [NSLayoutConstraint activateConstraints:@[
        [self.batchToolbar.leadingAnchor constraintEqualToAnchor:toolbarHost.leadingAnchor],
        [self.batchToolbar.trailingAnchor constraintEqualToAnchor:toolbarHost.trailingAnchor],
        [self.batchToolbar.bottomAnchor constraintEqualToAnchor:toolbarHost.safeAreaLayoutGuide.bottomAnchor],
        [self.batchToolbar.heightAnchor constraintEqualToConstant:52.0],
    ]];

    // 仅左侧 70pt 的竖向拖动用于连选；其余区域始终交给列表滚动。
    self.panGesture = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(_handlePan:)];
    self.panGesture.delegate = self;
    self.panGesture.enabled = NO;
    [self.tableView addGestureRecognizer:self.panGesture];
    [self.tableView.panGestureRecognizer requireGestureRecognizerToFail:self.panGesture];

    [self _reloadMethods];
}

- (void)dealloc {
    [_batchToolbar removeFromSuperview];
}

// ─── 批量多选模式 ─────────────────────────────────────────────────────────────

- (void)_enterSelectMode {
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    [self.tableView setEditing:YES animated:YES];
    self.panGesture.enabled = YES;
    self.navigationItem.rightBarButtonItem = self.doneButton;
    self.allSelected = NO;
    self.selectAllButton.title = @"全选";

    if (!self.batchInsetSaved) {
        self.contentInsetBeforeBatch = self.tableView.contentInset;
        self.indicatorInsetsBeforeBatch = self.tableView.scrollIndicatorInsets;
        self.batchInsetSaved = YES;
    }
    UIEdgeInsets contentInset = self.contentInsetBeforeBatch;
    contentInset.bottom += 52.0;
    self.tableView.contentInset = contentInset;
    UIEdgeInsets indicatorInsets = self.indicatorInsetsBeforeBatch;
    indicatorInsets.bottom += 52.0;
    self.tableView.scrollIndicatorInsets = indicatorInsets;
    self.batchToolbar.hidden = NO;
    [self.navigationController.view bringSubviewToFront:self.batchToolbar];
    [self _updateAddButton];
}

- (void)_exitSelectMode {
    [self.tableView setEditing:NO animated:YES];
    self.panGesture.enabled = NO;
    self.allSelected = NO;
    self.selectAllButton.title = @"全选";
    self.batchToolbar.hidden = YES;
    if (self.batchInsetSaved) {
        self.tableView.contentInset = self.contentInsetBeforeBatch;
        self.tableView.scrollIndicatorInsets = self.indicatorInsetsBeforeBatch;
        self.batchInsetSaved = NO;
    }
    self.navigationItem.rightBarButtonItem = self.bridgeAvailable ? self.selectButton : nil;
}

- (void)_toggleSelectAll {
    BOOL selectAll = !self.allSelected;
    self.allSelected = selectAll;
    self.selectAllButton.title = selectAll ? @"全不选" : @"全选";
    NSInteger rows = (NSInteger)_filteredMethods.count;
    for (NSInteger r = 0; r < rows; r++) {
        NSIndexPath *ip = [NSIndexPath indexPathForRow:r inSection:0];
        if (selectAll) {
            [self.tableView selectRowAtIndexPath:ip animated:NO scrollPosition:UITableViewScrollPositionNone];
        } else {
            [self.tableView deselectRowAtIndexPath:ip animated:NO];
        }
    }
    [self _updateAddButton];
}

- (void)_handlePan:(UIPanGestureRecognizer *)pan {
    CGPoint pt = [pan locationInView:self.tableView];
    NSIndexPath *ip = [self.tableView indexPathForRowAtPoint:pt];
    switch (pan.state) {
        case UIGestureRecognizerStateBegan: {
            self.visitedDuringPan = [NSMutableSet set];
            if (!ip) return;
            NSArray *selected = self.tableView.indexPathsForSelectedRows ?: @[];
            self.panIsSelecting = ![selected containsObject:ip];
            if (self.panIsSelecting) {
                [self.tableView selectRowAtIndexPath:ip animated:NO scrollPosition:UITableViewScrollPositionNone];
            } else {
                [self.tableView deselectRowAtIndexPath:ip animated:NO];
            }
            [self.visitedDuringPan addObject:ip];
            [self _updateAddButton];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (ip && ![self.visitedDuringPan containsObject:ip]) {
                [self.visitedDuringPan addObject:ip];
                NSArray *selected = self.tableView.indexPathsForSelectedRows ?: @[];
                if (self.panIsSelecting && ![selected containsObject:ip]) {
                    [self.tableView selectRowAtIndexPath:ip animated:NO scrollPosition:UITableViewScrollPositionNone];
                    [self _updateAddButton];
                } else if (!self.panIsSelecting && [selected containsObject:ip]) {
                    [self.tableView deselectRowAtIndexPath:ip animated:NO];
                    [self _updateAddButton];
                }
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            self.visitedDuringPan = nil;
            break;
        default:
            break;
    }
}

// 空间分离比多个手势互相抢占更稳定：左 70pt 竖滑连选，其余区域只滚动。
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer != self.panGesture) return YES;
    if (!self.tableView.isEditing) return NO;

    CGPoint location = [gestureRecognizer locationInView:self.tableView];
    if (location.x < 0 || location.x > 70.0) return NO;
    if (![self.tableView indexPathForRowAtPoint:location]) return NO;

    CGPoint velocity = [self.panGesture velocityInView:self.tableView];
    return ABS(velocity.y) > ABS(velocity.x);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g1
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)g2 {
    return NO;
}

- (void)_updateAddButton {
    NSUInteger count = self.tableView.indexPathsForSelectedRows.count;
    self.addButton.enabled = count > 0;
    self.addButton.title = count > 0
        ? [NSString stringWithFormat:@"添加所选（%lu）", (unsigned long)count]
        : @"添加所选";
}

- (void)_addSelected {
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows;
    if (selected.count == 0) return;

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
    if (drafts.count == 0) return;

    [self _exitSelectMode];

    // 动态调用 +[FLEXingRuleBridge batchAddRuleDrafts:fromViewController:]，
    // 避免在未链接该类的 Manager 目标里产生未定义符号。
    Class bridgeClass = NSClassFromString(@"FLEXingRuleBridge");
    SEL batchSel = NSSelectorFromString(@"batchAddRuleDrafts:fromViewController:");
    if (bridgeClass && [bridgeClass respondsToSelector:batchSel]) {
        ((void(*)(id, SEL, NSArray *, UIViewController *))
            [bridgeClass methodForSelector:batchSel])(bridgeClass, batchSel, drafts, self);
    }
}

- (void)_segChanged {
    // 切换段时退出多选（实例/类方法的选择互不相干）
    if (self.tableView.isEditing) [self _exitSelectMode];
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
    [self.tableView reloadData];
}

// ─── UISearchResultsUpdating ──────────────────────────────────────────────────

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSString *q = sc.searchBar.text ?: @"";
    if (q.length == 0) {
        _filteredMethods = _allMethods;
    } else {
        NSPredicate *pred = [NSPredicate predicateWithFormat:
            @"selectorName CONTAINS[cd] %@", q];
        _filteredMethods = [_allMethods filteredArrayUsingPredicate:pred];
    }
    [self.tableView reloadData];
    // 过滤会清空勾选，同步按钮计数
    if (self.tableView.isEditing) [self _updateAddButton];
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
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    // 多选模式下只切换勾选，不推入确认页
    if (tv.isEditing) {
        [self _updateAddButton];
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

- (void)tableView:(UITableView *)tv didDeselectRowAtIndexPath:(NSIndexPath *)ip {
    if (tv.isEditing) {
        [self _updateAddButton];
    }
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
    _QCSectionMethod  = 0,   // 只读：类名 / selector / typeEncoding
    _QCSectionAction  = 1,   // action 选择 + abiValidated 开关
    _QCSectionSave    = 2,   // 保存按钮
};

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
        return @"ABI已验证：表示你已在实机确认此方法签名与 typeEncoding 一致，安装时才允许激活规则。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    switch (s) {
        case _QCSectionMethod: return 3; // className, selector, typeEncoding
        case _QCSectionAction: return 2; // action, abiValidated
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

    if (ip.section == _QCSectionAction && ip.row == 0) {
        [self _pickAction];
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

// ─── 保存 ─────────────────────────────────────────────────────────────────────

- (void)_save {
    // 给规则一个默认名称（如未命名则用 className.selector）
    if (_draft.name.length == 0) {
        _draft.name = [NSString stringWithFormat:@"%@.%@",
            _draft.className ?: @"?", _draft.selector ?: @"?"];
    }

    NSError *err = nil;
    [[FLEXingRuleStore sharedStore] saveLocalRule:_draft error:&err];
    if (err) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"保存失败"
            message:err.localizedDescription
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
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
