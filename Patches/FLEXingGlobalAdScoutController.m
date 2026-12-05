//
//  FLEXingGlobalAdScoutController.m
//  FlexPatch — 全局广告探索
//

#import "FLEXingGlobalAdScoutController.h"
#import "FLEXingElementPriors.h"
#import "FLEXingAdSDKPresets.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingFeedStructureAnalyzer.h"
#import "FLEXingLaunchLifecycleAnalyzer.h"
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
/// 是否已经存在同类生效规则（规则页联动标识）。
@property (nonatomic) BOOL hasExistingRule;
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
/// 已存在于规则页的条数（联动标识）。
@property (nonatomic) NSInteger addedCount;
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
/// 类扫描得到的潜在广告类（当前界面未出现）：启动广告、未滚到的信息流广告等。
@property (nonatomic, copy) NSArray<FLEXingGlobalAdGroup *> *staticGroups;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic) NSInteger scannedViewCount;
@property (nonatomic) NSInteger scannedClassCount;
@property (nonatomic) BOOL allSelected;
@property (nonatomic) BOOL didShowEmptyAlert;
@property (nonatomic, strong) UIBarButtonItem *cleanItem;
@property (nonatomic, strong) UIBarButtonItem *selectAllItem;
- (void)_refreshAppliedState;
- (BOOL)_hasExistingViewRuleForClass:(NSString *)className rules:(NSArray<FLEXingRule *> *)rules;
- (BOOL)_isStaticSection:(NSInteger)section;
- (void)_addListHostClass:(id)object to:(NSMutableOrderedSet<NSString *> *)set;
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

/// 沿父类链判断是否 UIView 子类；不向类对象发消息，避免触发 +initialize。
static BOOL FLEXingScoutClassIsView(Class cls) {
    Class cursor = cls;
    while (cursor) {
        if (cursor == [UIView class]) return YES;
        cursor = class_getSuperclass(cursor);
    }
    return NO;
}

/// 启动广告优先，其次信息流 / 原生 / 横幅。
static NSInteger FLEXingScoutStaticClassPriority(NSString *className) {
    NSString *lower = className.lowercaseString;
    if ([lower containsString:@"splash"] || [lower containsString:@"launch"] ||
        [lower containsString:@"openscreen"] || [lower containsString:@"boot"] ||
        [lower containsString:@"welcome"]) {
        return 0;
    }
    if ([lower containsString:@"feed"] || [lower containsString:@"native"] ||
        [lower containsString:@"banner"] || [lower containsString:@"cell"] ||
        [lower containsString:@"stream"]) {
        return 1;
    }
    return 2;
}

/// 启动广告容器：只对类名明确指向启动/开屏/欢迎页的视图做生命周期分析。
static BOOL FLEXingScoutClassLooksLaunchRelated(NSString *className) {
    NSString *lower = className.lowercaseString;
    return [lower containsString:@"splash"] || [lower containsString:@"launch"] ||
           [lower containsString:@"openscreen"] || [lower containsString:@"boot"] ||
           [lower containsString:@"welcome"] || [lower containsString:@"startup"];
}

- (void)_addListHostClass:(id)object to:(NSMutableOrderedSet<NSString *> *)set {
    if (!object) return;
    NSString *name = NSStringFromClass([object class]);
    if (name.length == 0) return;
    NSArray<NSString *> *badPrefixes = @[@"UI", @"_UI", @"NS", @"FLEX", @"FHS", @"FlexPatch", @"__"];
    for (NSString *prefix in badPrefixes) {
        if ([name hasPrefix:prefix]) return;
    }
    [set addObject:name];
}

- (void)_scanAllWindows {
    self.bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";

    NSMutableDictionary<NSString *, FLEXingGlobalAdGroup *> *byClass =
        [NSMutableDictionary dictionary];
    NSHashTable<UIView *> *seen = [NSHashTable hashTableWithOptions:
        NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality];
    NSMutableArray<UIView *> *stack = [NSMutableArray array];
    // 信息流根节点：列表的 dataSource / delegate（类名通常不含广告词）。
    NSMutableOrderedSet<NSString *> *listHostClasses = [NSMutableOrderedSet orderedSet];
    // 信息流插入点分析用的列表容器；启动广告生命周期分析的容器。
    NSMutableArray<UIView *> *listContainers = [NSMutableArray array];
    NSMutableArray<UIView *> *launchRoots = [NSMutableArray array];
    NSMutableSet<NSString *> *launchClassNames = [NSMutableSet set];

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

                // 启动广告：记录容器视图，稍后定位控制对象并生成结束/跳过建议。
                if (launchRoots.count < 12 &&
                    FLEXingScoutClassLooksLaunchRelated(className) &&
                    ![launchClassNames containsObject:className]) {
                    [launchClassNames addObject:className];
                    [launchRoots addObject:view];
                }
            }
        }

        // 记录列表/表格的数据源与代理类：信息流广告的“根治点”通常在这里。
        if ([view isKindOfClass:UITableView.class]) {
            UITableView *tableView = (UITableView *)view;
            [self _addListHostClass:tableView.dataSource to:listHostClasses];
            [self _addListHostClass:tableView.delegate to:listHostClasses];
            if (listContainers.count < 8) [listContainers addObject:view];
        } else if ([view isKindOfClass:UICollectionView.class]) {
            UICollectionView *collectionView = (UICollectionView *)view;
            [self _addListHostClass:collectionView.dataSource to:listHostClasses];
            [self _addListHostClass:collectionView.delegate to:listHostClasses];
            if (listContainers.count < 8) [listContainers addObject:view];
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
    NSArray<FLEXingAdControlSuggestion *> *globalSuggestions =
        [FLEXingAdControlHeuristics scanGlobalControlSuggestionsWithLimit:120];
    NSMutableArray<FLEXingAdControlSuggestion *> *suggestions = [globalSuggestions mutableCopy];
    NSMutableSet<NSString *> *suggestionKeys = [NSMutableSet set];
    for (FLEXingAdControlSuggestion *s in globalSuggestions) {
        [suggestionKeys addObject:[NSString stringWithFormat:@"%d|%@|%@",
                                   s.isClassMethod ? 1 : 0, s.className, s.selector]];
    }
    // 信息流：即使 dataSource / delegate 类名不含广告词，也给出“过滤广告条目”建议。
    for (NSString *className in listHostClasses) {
        Class cls = NSClassFromString(className);
        if (!cls) continue;
        NSArray<FLEXingAdControlSuggestion *> *filters =
            [FLEXingAdControlHeuristics dataFilterSuggestionsForClass:cls maxCount:3];
        for (FLEXingAdControlSuggestion *s in filters) {
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                             s.isClassMethod ? 1 : 0, s.className, s.selector];
            if ([suggestionKeys containsObject:key]) continue;
            [suggestionKeys addObject:key];
            [suggestions addObject:s];
        }
    }

    // 信息流插入点：从当前可见列表容器出发，收集 dataSource/delegate/VC 的
    // insert/addObject 类方法，产出 F0「跳过广告插入」建议。
    for (UIView *container in listContainers) {
        NSArray<FLEXingAdControlSuggestion *> *insertions =
            [FLEXingFeedStructureAnalyzer insertionCandidatesForView:container maxCount:4];
        for (FLEXingAdControlSuggestion *s in insertions) {
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                             s.isClassMethod ? 1 : 0, s.className, s.selector];
            if ([suggestionKeys containsObject:key]) continue;
            [suggestionKeys addObject:key];
            [suggestions addObject:s];
        }
    }

    // 启动广告结束/跳过：从启动广告容器定位控制对象，把结束/生命周期方法
    // 直接变成可落规则的建议——不再单独维护「处置优先级」分区。
    for (UIView *launchView in launchRoots) {
        id control = [FLEXingLaunchLifecycleAnalyzer controlObjectCandidateForView:launchView];
        if (!control) continue;
        NSArray<FLEXingMethodCandidate *> *finishes =
            [FLEXingLaunchLifecycleAnalyzer finishCandidatesForControlObject:control maxCount:4];
        for (FLEXingMethodCandidate *candidate in finishes) {
            if (candidate.className.length == 0 || candidate.selector.length == 0) continue;
            NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                             candidate.isClassMethod ? 1 : 0,
                             candidate.className, candidate.selector];
            if ([suggestionKeys containsObject:key]) continue;
            [suggestionKeys addObject:key];

            FLEXingAdControlSuggestion *s = [FLEXingAdControlSuggestion new];
            s.className = candidate.className;
            s.selector = candidate.selector;
            s.typeEncoding = candidate.typeEncoding;
            s.isClassMethod = candidate.isClassMethod;
            s.action = candidate.suggestedAction;
            s.valueType = candidate.suggestedValueType;
            s.value = candidate.suggestedValue;
            s.argumentIndex = candidate.suggestedArgumentIndex;
            FLEXingAdControlRole role =
                [FLEXingAdControlHeuristics roleForClassName:candidate.className];
            s.role = (role == FLEXingAdControlRoleUnknown) ? FLEXingAdControlRolePage : role;
            s.authority = MAX(85, [FLEXingAdControlHeuristics authorityForRole:s.role]);
            s.explanation = [NSString stringWithFormat:
                @"启动广告结束/跳过点：%@ 的 %@%@ 命中结束/生命周期词；跳过调用可让启动广告立即结束。",
                candidate.className, candidate.isClassMethod ? @"+" : @"-", candidate.selector];
            s.riskText = @"结束/跳过入口是静态推断，未做运行时验证；若调用后主页未出现或流程异常请停用，建议一次只启用 1 条。";
            [suggestions addObject:s];
        }
    }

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

    // ── 潜在广告类：从类表里找当前界面还没出现的 UIView 子类 ────────────────
    // 启动广告在打开本页前已经消失，信息流广告也可能还没滚到；只扫视图树会漏掉。
    // 这里生成类级规则，等实例将来出现时由 L2 持久隐藏接管。
    NSMutableSet<NSString *> *liveClassNames = [NSMutableSet set];
    for (FLEXingGlobalAdGroup *group in self.groups) {
        [liveClassNames addObject:group.className];
    }

    NSMutableArray<FLEXingGlobalAdGroup *> *staticGroups = [NSMutableArray array];
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (classes) {
        for (unsigned int i = 0; i < classCount; i++) {
            @autoreleasepool {
                Class cls = classes[i];
                if (!cls) continue;
                NSString *className = NSStringFromClass(cls);
                if (className.length == 0) continue;
                if (FLEXingScoutClassExcluded(className)) continue;
                if ([liveClassNames containsObject:className]) continue;
                if (!FLEXingScoutClassIsView(cls)) continue;

                const char *imageName = class_getImageName(cls);
                if (!imageName) continue;
                NSString *imagePath = @(imageName);
                if ([imagePath hasPrefix:@"/System/Library/"] ||
                    [imagePath hasPrefix:@"/usr/lib/"]) continue;

                NSString *sdkName = [FLEXingAdSDKPresets sdkNameForClassName:className];
                if (![FLEXingElementPriors isSuspiciousClassName:className] &&
                    sdkName.length == 0) {
                    continue;
                }
                FLEXingGlobalAdGroup *group = [FLEXingGlobalAdGroup new];
                group.className = className;
                group.sdkName = sdkName;
                [staticGroups addObject:group];
                if (staticGroups.count >= 80) break;
            }
        }
        free(classes);
    }
    self.staticGroups = [staticGroups sortedArrayUsingComparator:
        ^NSComparisonResult(FLEXingGlobalAdGroup *a, FLEXingGlobalAdGroup *b) {
            NSInteger pa = FLEXingScoutStaticClassPriority(a.className);
            NSInteger pb = FLEXingScoutStaticClassPriority(b.className);
            if (pa != pb) return pa < pb ? NSOrderedAscending : NSOrderedDescending;
            return [a.className compare:b.className];
        }];

    [self _refreshAppliedState];
}

/// 与规则页联动：已有同类/同方法规则的项加「已添加」标识。
- (void)_refreshAppliedState {
    NSArray<FLEXingRule *> *rules =
        [[FLEXingRuleStore sharedStore] localRulesForBundle:self.bundleID ?: @""];

    for (FLEXingGlobalAdGroup *group in self.groups) {
        group.hasExistingRule = [self _hasExistingViewRuleForClass:group.className rules:rules];
    }
    for (FLEXingGlobalAdGroup *group in self.staticGroups) {
        group.hasExistingRule = [self _hasExistingViewRuleForClass:group.className rules:rules];
    }

    for (FLEXingGlobalAdMethodGroup *group in self.methodGroups) {
        NSInteger added = 0;
        for (FLEXingAdControlSuggestion *suggestion in group.suggestions) {
            FLEXingRule *draft = [FLEXingAdControlHeuristics draftRuleFromSuggestion:suggestion
                                                                           bundleID:self.bundleID ?: @""];
            if (!draft) continue;
            for (FLEXingRule *existing in rules) {
                if (existing.layer != FLEXingRuleLayerL1) continue;
                if (![existing.className isEqualToString:draft.className]) continue;
                if (![existing.selector isEqualToString:draft.selector]) continue;
                if (existing.isClassMethod != draft.isClassMethod) continue;
                if (existing.enabled && FLEXingRuleMatchesSuggestion(existing, draft)) {
                    added++;
                    break;
                }
            }
        }
        group.addedCount = added;
    }
}

- (BOOL)_hasExistingViewRuleForClass:(NSString *)className
                              rules:(NSArray<FLEXingRule *> *)rules {
    if (className.length == 0) return NO;
    for (FLEXingRule *rule in rules) {
        if (rule.layer != FLEXingRuleLayerL2) continue;
        if (![rule.className isEqualToString:className]) continue;
        if (!rule.enabled) continue;
        // 只认类级规则；单实例精确规则不算“全局已添加”。
        if (rule.preciseTargeting) continue;
        if (rule.action == FLEXingRuleActionPersistentHidden ||
            rule.action == FLEXingRuleActionHidden) {
            return YES;
        }
    }
    return NO;
}

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"全局广告探索";
    // 方法组需要展示「能干什么 + 风险」，高度随文本自适应。
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 72;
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
        // 潜在广告类（当前界面未出现）属于推测项，默认不勾选，避免误伤普通界面。
        if ([self _isStaticSection:indexPath.section]) select = NO;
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
    if (self.groups.count == 0 && self.methodGroups.count == 0 &&
        self.staticGroups.count == 0 && !self.didShowEmptyAlert) {
        self.didShowEmptyAlert = YES;
        [self _showAlertWithTitle:@"未发现广告特征"
                          message:[NSString stringWithFormat:
                              @"已扫描 %ld 个视图和 %ld 个广告类，均未命中。\n"
                              @"可先让广告出现在屏幕上，再重新打开本页扫描。",
                              (long)self.scannedViewCount, (long)self.scannedClassCount]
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

- (BOOL)_isStaticSection:(NSInteger)section {
    if (self.staticGroups.count == 0) return NO;
    NSInteger expected = self.methodGroups.count > 0 ? 2 : 1;
    return section == expected;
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
    if (self.staticGroups.count > 0) {
        NSInteger section = self.methodGroups.count > 0 ? 2 : 1;
        for (NSInteger row = 0; row < (NSInteger)self.staticGroups.count; row++) {
            [paths addObject:[NSIndexPath indexPathForRow:row inSection:section]];
        }
    }
    return paths;
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1 + (self.methodGroups.count > 0 ? 1 : 0) + (self.staticGroups.count > 0 ? 1 : 0);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if ([self _isMethodSection:section]) return self.methodGroups.count;
    if ([self _isStaticSection:section]) return self.staticGroups.count;
    return self.groups.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if ([self _isMethodSection:section]) {
        return [NSString stringWithFormat:
            @"全局方法 / 数据控制点（含启动·信息流关键点，权限更高）· %lu 类 · 扫描 %ld 个广告类",
            (unsigned long)self.methodGroups.count, (long)self.scannedClassCount];
    }
    if ([self _isStaticSection:section]) {
        return [NSString stringWithFormat:
            @"潜在广告类（当前界面未出现，添加后新实例生效）· %lu 类",
            (unsigned long)self.staticGroups.count];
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
        cell.textLabel.textColor = group.addedCount > 0
            ? [UIColor secondaryLabelColor] : [UIColor labelColor];
        cell.accessoryType = group.addedCount >= (NSInteger)group.suggestions.count
            && group.suggestions.count > 0
            ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        NSMutableArray<NSString *> *selectors = [NSMutableArray array];
        NSMutableArray<NSString *> *explanations = [NSMutableArray array];
        for (FLEXingAdControlSuggestion *suggestion in group.suggestions) {
            [selectors addObject:[NSString stringWithFormat:@"%@%@",
                                  suggestion.isClassMethod ? @"+" : @"-", suggestion.selector]];
        }
        // 最多展示前两条「能干什么」，避免单元格无限增高。
        for (FLEXingAdControlSuggestion *suggestion in group.suggestions) {
            if (explanations.count >= 2) break;
            NSString *why = suggestion.explanation.length > 0 ? suggestion.explanation : @"";
            NSString *method = [NSString stringWithFormat:@"%@%@",
                                suggestion.isClassMethod ? @"+" : @"-", suggestion.selector];
            [explanations addObject:why.length > 0
                ? [NSString stringWithFormat:@"• %@：%@", method, why]
                : [NSString stringWithFormat:@"• %@", method]];
        }
        if (group.suggestions.count > explanations.count) {
            [explanations addObject:[NSString stringWithFormat:@"…另有 %lu 个方法",
                                     (unsigned long)(group.suggestions.count - explanations.count)]];
        }
        NSString *risk = group.suggestions.firstObject.riskText;
        if (risk.length > 0) {
            [explanations addObject:[@"⚠️ " stringByAppendingString:risk]];
        }
        NSString *scope = [FLEXingAdControlHeuristics scopeTextForRole:group.role];
        NSString *added = group.addedCount > 0
            ? [NSString stringWithFormat:@"已添加 %ld/%lu · ",
               (long)group.addedCount, (unsigned long)group.suggestions.count]
            : @"";
        NSString *header = [NSString stringWithFormat:@"%@%@ · 权威 %ld · %@ · %@",
                            added,
                            [FLEXingAdControlHeuristics roleDisplayName:group.role],
                            (long)group.authority, scope,
                            [selectors componentsJoinedByString:@" / "]];
        cell.detailTextLabel.text = [[@[header] arrayByAddingObjectsFromArray:explanations]
                                     componentsJoinedByString:@"\n"];
        cell.detailTextLabel.numberOfLines = 6;
        cell.detailTextLabel.textColor = group.role == FLEXingAdControlRoleManager
            ? [UIColor systemRedColor] : [UIColor secondaryLabelColor];
    } else {
        cell.detailTextLabel.numberOfLines = 2;
        BOOL isStatic = [self _isStaticSection:indexPath.section];
        FLEXingGlobalAdGroup *group = isStatic
            ? self.staticGroups[indexPath.row] : self.groups[indexPath.row];
        cell.textLabel.text = group.className;
        cell.textLabel.textColor = group.hasExistingRule
            ? [UIColor secondaryLabelColor] : [UIColor labelColor];
        cell.accessoryType = group.hasExistingRule
            ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        NSString *source = group.sdkName.length > 0
            ? [NSString stringWithFormat:@"广告 SDK：%@", group.sdkName]
            : @"类名广告特征命中";
        NSString *added = group.hasExistingRule ? @"已添加 · " : @"";
        if (isStatic) {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@当前界面未出现 · %@",
                                         added, source];
        } else {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%lu 个视图 · %@",
                                         added, (unsigned long)group.views.count, source];
        }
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

    // 默认勾选是部分勾选，用户也可能手动增删；「全选 / 取消全选」的标题
    // 必须按实际勾选数量同步，否则会和屏幕上看到的状态不一致。
    NSUInteger selectable = [self _allIndexPaths].count;
    BOOL allSelected = (selectable > 0 && count >= selectable);
    self.allSelected = allSelected;
    self.selectAllItem.title = allSelected ? @"取消全选" : @"全选";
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
            BOOL isStatic = [self _isStaticSection:indexPath.section];
            FLEXingGlobalAdGroup *group = isStatic
                ? self.staticGroups[indexPath.row] : self.groups[indexPath.row];
            [viewGroups addObject:group];
            viewCount += group.views.count;
        }
    }

    __weak typeof(self) weakSelf = self;
    UIAlertController *confirm = [UIAlertController
        alertControllerWithTitle:@"确认全局清扫"
                         message:[NSString stringWithFormat:
                             @"将隐藏 %ld 个当前视图，并为 %lu 个类生成最多 %ld 条持久规则。\n"
                             @"潜在广告类的规则会在实例出现时自动生效；"
                             @"高权限的 SDK 管理器规则可能影响广告以外的逻辑，建议先少量启用验证。",
                             (long)viewCount, (unsigned long)(viewGroups.count + methodGroups.count),
                             (long)(viewGroups.count + methodCount)]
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
    [self _refreshAppliedState];
    [self.tableView reloadData];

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