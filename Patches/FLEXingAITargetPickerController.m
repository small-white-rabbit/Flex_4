//
//  FLEXingAITargetPickerController.m
//  FlexPatch — AI 分析关注目标选择
//

#import "FLEXingAITargetPickerController.h"
#import "../Shared/FLEXingPathSearch.h"
#import <objc/runtime.h>
#import <dlfcn.h>

static const NSUInteger kFLEXingAITargetDefaultClassLimit = 150;
static const NSUInteger kFLEXingAITargetSearchLimit = 300;
static const NSUInteger kFLEXingAITargetMaxViewNodes = 3000;

static BOOL FLEXingAITargetIsSystemImage(NSString *path) {
    return [path hasPrefix:@"/System/"] || [path hasPrefix:@"/usr/lib/"] ||
           [path hasPrefix:@"/Developer/"] || [path hasPrefix:@"/usr/local/"];
}

static BOOL FLEXingAITargetIsOwnView(UIView *view) {
    NSString *name = NSStringFromClass(view.class) ?: @"";
    return [name hasPrefix:@"FLEX"] || [name hasPrefix:@"FlexPatch"];
}

static NSString *FLEXingAITargetAncestorSignature(UIView *view) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    UIView *current = view.superview;
    NSInteger depth = 0;
    while (current && depth < 32) {
        [parts addObject:NSStringFromClass(current.class) ?: @""];
        current = current.superview;
        depth++;
    }
    return [[[parts reverseObjectEnumerator] allObjects] componentsJoinedByString:@">"];
}

@interface FLEXingAITargetPickerController () <UISearchResultsUpdating>

@property (nonatomic, strong) NSMutableSet<NSString *> *selected;
@property (nonatomic, copy) NSArray<NSDictionary *> *uiRows;
@property (nonatomic, copy) NSArray<NSString *> *allClassNames;
@property (nonatomic, copy) NSArray<NSDictionary *> *filteredRows;
@property (nonatomic, copy) NSString *query;
@property (nonatomic) NSUInteger mode; // 0 = 当前页面 UI, 1 = 搜索全部类
@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, strong) UISegmentedControl *modeControl;

@end

@implementation FLEXingAITargetPickerController

- (instancetype)initWithSelectedClassNames:(NSArray<NSString *> *)selectedClassNames {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _selected = [NSMutableSet set];
        for (NSString *name in selectedClassNames) {
            if (name.length > 0) [_selected addObject:name];
        }
        _uiRows = @[];
        _allClassNames = @[];
        _filteredRows = @[];
        _query = @"";
        _mode = 0;
        _preferredMode = 0;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择关注目标";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;

    self.mode = self.preferredMode;
    self.modeControl = [[UISegmentedControl alloc] initWithItems:@[@"当前页面 UI", @"搜索全部类"]];
    self.modeControl.selectedSegmentIndex = (NSInteger)self.preferredMode;
    [self.modeControl addTarget:self action:@selector(modeChanged:) forControlEvents:UIControlEventValueChanged];
    self.navigationItem.titleView = self.modeControl;

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.searchController.hidesNavigationBarDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"空格分层：祖先 类（如 Window Feed Cell）";
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"清空" style:UIBarButtonItemStylePlain target:self action:@selector(clearTapped)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"完成" style:UIBarButtonItemStyleDone target:self action:@selector(doneTapped)];

    [self reloadDataSources];
    [self refreshPrompt];
}

- (void)reloadDataSources {
    self.uiRows = [self collectCurrentPageUIClasses];
    self.allClassNames = [self collectLoadedAppClassNames];
    [self applyFilter];
}

/// 轻量遍历当前前台视图树：只读 class / subviews / superview，不读 ivar，绝不触发旧版那种递归展开。
- (NSArray<NSDictionary *> *)collectCurrentPageUIClasses {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    @try {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes.allObjects) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            if (scene.activationState != UISceneActivationStateForegroundActive) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (![window isKindOfClass:UIWindow.class]) continue;
                if (window.hidden || FLEXingAITargetIsOwnView(window)) continue;
                [windows addObject:window];
            }
        }
        if (windows.count == 0) {
            for (UIWindow *window in UIApplication.sharedApplication.windows) {
                if (!window.hidden && !FLEXingAITargetIsOwnView(window)) [windows addObject:window];
            }
        }
    } @catch (NSException *exception) {
    }

    NSMutableDictionary<NSString *, NSMutableDictionary *> *grouped = [NSMutableDictionary dictionary];
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithArray:windows];
    NSUInteger visited = 0;
    while (stack.count > 0 && visited < kFLEXingAITargetMaxViewNodes) {
        @autoreleasepool {
            UIView *view = [stack lastObject];
            [stack removeLastObject];
            if (![view isKindOfClass:UIView.class]) continue;
            visited++;
            NSString *className = NSStringFromClass(view.class) ?: @"";
            if (className.length > 0) {
                NSMutableDictionary *info = grouped[className];
                if (!info) {
                    NSString *imagePath = [NSString stringWithUTF8String:(class_getImageName(view.class) ?: "")] ?: @"";
                    info = [@{@"className": className,
                              @"count": @0,
                              @"ancestor": FLEXingAITargetAncestorSignature(view),
                              @"isView": @YES,
                              @"imageName": imagePath.lastPathComponent ?: @""} mutableCopy];
                    grouped[className] = info;
                }
                info[@"count"] = @([info[@"count"] unsignedIntegerValue] + 1);
            }
            NSArray<UIView *> *subviews = nil;
            @try { subviews = view.subviews; } @catch (NSException *exception) { subviews = @[]; }
            for (UIView *subview in subviews) {
                if (!FLEXingAITargetIsOwnView(subview)) [stack addObject:subview];
            }
        }
    }
    NSArray<NSDictionary *> *rows = grouped.allValues;
    rows = [rows sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        NSUInteger l = [left[@"count"] unsignedIntegerValue];
        NSUInteger r = [right[@"count"] unsignedIntegerValue];
        if (l != r) return l > r ? NSOrderedAscending : NSOrderedDescending;
        return [left[@"className"] compare:right[@"className"]];
    }];
    return rows;
}

/// 全部已加载的非系统类（主程序 + 内嵌 Framework + 动态库），按类名排序。
- (NSArray<NSString *> *)collectLoadedAppClassNames {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    for (unsigned int index = 0; index < count; index++) {
        @autoreleasepool {
            Class cls = classes[index];
            NSString *name = NSStringFromClass(cls);
            if (name.length == 0) continue;
            const char *imageName = class_getImageName(cls);
            NSString *path = imageName ? ([NSString stringWithUTF8String:imageName] ?: @"") : @"";
            if (path.length == 0 || FLEXingAITargetIsSystemImage(path)) continue;
            [names addObject:name];
        }
    }
    free(classes);
    [names sortUsingSelector:@selector(compare:)];
    return names;
}

#pragma mark - 筛选

- (void)applyFilter {
    NSArray<NSString *> *tokens = [FLEXingPathSearch tokensForQuery:self.query];
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    if (self.mode == 0) {
        for (NSDictionary *row in self.uiRows) {
            if (rows.count >= kFLEXingAITargetSearchLimit) break;
            NSString *className = row[@"className"] ?: @"";
            NSString *ancestor = row[@"ancestor"] ?: @"";
            // 视图树天然层级：祖先链 "A>B>C" 逐级展开，当前类作为最深一级。
            // 于是 "window feed cell" 就是「一级 window、二级 feed、三级 cell」。
            NSMutableArray<NSString *> *levels = [NSMutableArray array];
            [levels addObjectsFromArray:[FLEXingPathSearch levelsFromPath:ancestor]];
            [levels addObject:className];
            NSString *imageName = row[@"imageName"] ?: @"";
            if (imageName.length > 0) [levels addObject:imageName];
            if (tokens.count == 0 || [FLEXingPathSearch matchesTokens:tokens levels:levels]) {
                [rows addObject:row];
            }
        }
    } else {
        NSUInteger limit = tokens.count > 0 ? kFLEXingAITargetSearchLimit : kFLEXingAITargetDefaultClassLimit;
        for (NSString *name in self.allClassNames) {
            if (rows.count >= limit) break;
            if (tokens.count > 0 && ![FLEXingPathSearch matchesTokens:tokens levels:@[name]]) continue;
            [rows addObject:@{@"className": name,
                              @"count": @0,
                              @"ancestor": @"",
                              @"isView": @NO,
                              @"imageName": @""}];
        }
    }
    self.filteredRows = rows;
    [self.tableView reloadData];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    self.query = searchController.searchBar.text ?: @"";
    [self applyFilter];
}

- (void)modeChanged:(UISegmentedControl *)sender {
    self.mode = (NSUInteger)sender.selectedSegmentIndex;
    [self applyFilter];
}

- (void)refreshPrompt {
    self.navigationItem.prompt = [NSString stringWithFormat:@"已选 %lu 个类 · 留空则导出完整页面", (unsigned long)self.selected.count];
}

#pragma mark - Table view

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX(1, (NSInteger)self.filteredRows.count);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (self.mode == 0) return @"当前页面出现的视图类（按出现次数排序，可直接搜广告层类名）";
    return @"已加载的 App / Framework 类（输入类名搜索，默认显示前 150 条）";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"搜索支持空格分层：多个词按视图树祖先链由外到内依次命中（可跳级、不可倒序），例如「Window Feed Cell」；也可直接粘贴 A>B>C 祖先路径。选中的类会在导出 JSON 中优先获得完整方法、属性、ivar 与协议；未选任何类时导出完整当前页面。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"FLEXingAITargetCell"];
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.numberOfLines = 2;
    if (self.filteredRows.count == 0) {
        cell.textLabel.text = @"没有匹配的类";
        cell.detailTextLabel.text = @"换个关键词，或切换到另一种来源。";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSDictionary *row = self.filteredRows[(NSUInteger)indexPath.row];
    NSString *className = row[@"className"] ?: @"";
    cell.textLabel.text = className;
    NSUInteger count = [row[@"count"] unsignedIntegerValue];
    NSString *ancestor = row[@"ancestor"] ?: @"";
    NSString *imageName = row[@"imageName"] ?: @"";
    if (self.mode == 0) {
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        [parts addObject:[NSString stringWithFormat:@"出现 %lu 次", (unsigned long)count]];
        if (imageName.length > 0) [parts addObject:imageName];
        if (ancestor.length > 0) [parts addObject:ancestor];
        cell.detailTextLabel.text = [parts componentsJoinedByString:@" · "];
    } else {
        cell.detailTextLabel.text = imageName.length > 0 ? imageName : @"App / 内嵌 Framework 类";
    }
    cell.accessoryType = [self.selected containsObject:className] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.filteredRows.count == 0) return;
    NSString *className = self.filteredRows[(NSUInteger)indexPath.row][@"className"] ?: @"";
    if (className.length == 0) return;
    if ([self.selected containsObject:className]) [self.selected removeObject:className];
    else [self.selected addObject:className];
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
    [self refreshPrompt];
}

#pragma mark - 操作

- (void)clearTapped {
    [self.selected removeAllObjects];
    [self.tableView reloadData];
    [self refreshPrompt];
}

- (void)doneTapped {
    NSArray<NSString *> *names = [self.selected.allObjects sortedArrayUsingSelector:@selector(compare:)];
    if (self.onConfirm) self.onConfirm(names);
    [self.navigationController popViewControllerAnimated:YES];
}

@end
