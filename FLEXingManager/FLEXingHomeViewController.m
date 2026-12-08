//
//  FLEXingHomeViewController.m
//  FLEXingManager
//

#import "FLEXingHomeViewController.h"
#import "FLEXingAppsViewController.h"
#import "FLEXingAppSettingsViewController.h"
#import "FLEXingAppIconLoader.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Patches/FLEXingRuleStore.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/stat.h>

static NSString * const FLEXingHomeCellIdentifier = @"FLEXingHomeCell";
static NSString * const FLEXingHomeOrderKey = @"HomeApplicationOrder";

// ─── 应用名 / 补丁开关 ─────────────────────────────────────────────────────────

static NSString *FLEXingHomeAppDisplayName(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return @"";

    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (proxyClass) {
        id proxy = [proxyClass performSelector:@selector(applicationProxyForIdentifier:)
                                    withObject:bundleIdentifier];
        SEL nameSelector = NSSelectorFromString(@"localizedName");
        if ([proxy respondsToSelector:nameSelector]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            NSString *name = [proxy performSelector:nameSelector];
#pragma clang diagnostic pop
            if ([name isKindOfClass:NSString.class] && name.length > 0) return name;
        }
    }

    NSBundle *bundle = [NSBundle bundleWithIdentifier:bundleIdentifier];
    NSString *name = bundle.localizedInfoDictionary[@"CFBundleDisplayName"]
        ?: bundle.infoDictionary[@"CFBundleDisplayName"];
    return [name isKindOfClass:NSString.class] && name.length > 0 ? name : bundleIdentifier;
}

/// 首页总开关：同时控制 FLEX UI 与去广告 / Hook 规则，并广播给注入侧。
static BOOL FLEXingHomeSetMasterEnabled(NSString *bundleIdentifier, BOOL enabled) {
    if (bundleIdentifier.length == 0) return NO;

    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences()
        ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *applications = [preferences[@"Applications"] mutableCopy]
        ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *settings = [applications[bundleIdentifier] isKindOfClass:NSDictionary.class]
        ? [applications[bundleIdentifier] mutableCopy]
        : [NSMutableDictionary dictionary];
    settings[@"Enabled"] = @(enabled);
    settings[@"PatchesEnabled"] = @(enabled);
    applications[bundleIdentifier] = settings;
    preferences[@"Applications"] = applications;

    NSString *path = FLEXingPreferencesPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL saved = [preferences writeToFile:path atomically:YES];
    if (saved) {
        chmod(path.fileSystemRepresentation, 0666);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
                                             NULL, NULL, true);
    }
    return saved;
}

/// 只有 FLEX UI 与规则都开启时，首页总开关才显示为开。
static BOOL FLEXingHomeMasterEnabled(NSString *bundleIdentifier) {
    return FLEXingIsBundleEnabled(bundleIdentifier)
        && FLEXingIsBundleAdmittedForPatches(bundleIdentifier);
}

/// 首页顺序只是管理 App 的展示偏好，不广播 Darwin 通知，避免纯排序触发目标 App 热重载。
static BOOL FLEXingHomeSaveOrder(NSArray<NSString *> *orderedBundles) {
    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences()
        ?: [NSMutableDictionary dictionary];
    preferences[FLEXingHomeOrderKey] = orderedBundles ?: @[];

    NSString *path = FLEXingPreferencesPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL saved = [preferences writeToFile:path atomically:YES];
    if (saved) chmod(path.fileSystemRepresentation, 0666);
    return saved;
}

/// 已保存顺序优先；新出现的 App 只追加到末尾，消失项不占用位置。
static NSArray<NSString *> *FLEXingHomeOrderedBundles(NSArray<NSString *> *candidateBundles) {
    id rawSavedOrder = FLEXingLoadPreferences()[FLEXingHomeOrderKey];
    NSArray *savedOrder = [rawSavedOrder isKindOfClass:NSArray.class] ? rawSavedOrder : @[];
    NSMutableArray<NSString *> *orderedBundles = [NSMutableArray array];

    for (id value in savedOrder) {
        if (![value isKindOfClass:NSString.class]) continue;
        NSString *bundleID = (NSString *)value;
        if ([candidateBundles containsObject:bundleID] && ![orderedBundles containsObject:bundleID]) {
            [orderedBundles addObject:bundleID];
        }
    }
    for (NSString *bundleID in candidateBundles) {
        if (![orderedBundles containsObject:bundleID]) [orderedBundles addObject:bundleID];
    }

    // 首次升级或集合确实变化时才落盘；普通 Tab 切换 / 图标加载不改顺序、不写文件。
    if (![savedOrder isEqualToArray:orderedBundles]) FLEXingHomeSaveOrder(orderedBundles);
    return orderedBundles;
}

#pragma mark - 状态卡片

@interface FLEXingHomeStatusView : UIView
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *applicationValueLabel;
@property (nonatomic, strong) UILabel *ruleValueLabel;
@property (nonatomic, strong) UILabel *enabledValueLabel;
@property (nonatomic, strong) UILabel *subscriptionValueLabel;
+ (UILabel *)valueLabel;
+ (UIView *)tileWithValue:(UILabel *)valueLabel caption:(NSString *)caption;
- (void)updateWithApplicationCount:(NSUInteger)applicationCount
                         ruleCount:(NSUInteger)ruleCount
                  enabledRuleCount:(NSUInteger)enabledRuleCount
                   subscriptionCount:(NSUInteger)subscriptionCount;
@end

@implementation FLEXingHomeStatusView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;

        UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
        card.translatesAutoresizingMaskIntoConstraints = NO;
        card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        card.layer.cornerRadius = 14.0;
        [self addSubview:card];

        UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        titleLabel.text = @"运行状态";
        titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        titleLabel.textColor = UIColor.labelColor;
        [card addSubview:titleLabel];

        self.statusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
        self.statusLabel.text = @"● 配置已就绪";
        self.statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        self.statusLabel.textColor = UIColor.systemGreenColor;
        // 放在「运行状态」后面，和标题同一行垂直居中。
        [card addSubview:self.statusLabel];

        self.applicationValueLabel = [FLEXingHomeStatusView valueLabel];
        self.ruleValueLabel = [FLEXingHomeStatusView valueLabel];
        self.enabledValueLabel = [FLEXingHomeStatusView valueLabel];
        self.subscriptionValueLabel = [FLEXingHomeStatusView valueLabel];

        UIStackView *metrics = [[UIStackView alloc] initWithArrangedSubviews:@[
            [FLEXingHomeStatusView tileWithValue:self.applicationValueLabel caption:@"已授权 App"],
            [FLEXingHomeStatusView tileWithValue:self.ruleValueLabel caption:@"规则总数"],
            [FLEXingHomeStatusView tileWithValue:self.enabledValueLabel caption:@"已启用规则"],
            [FLEXingHomeStatusView tileWithValue:self.subscriptionValueLabel caption:@"订阅规则"],
        ]];
        metrics.translatesAutoresizingMaskIntoConstraints = NO;
        metrics.axis = UILayoutConstraintAxisHorizontal;
        metrics.distribution = UIStackViewDistributionFillEqually;
        metrics.alignment = UIStackViewAlignmentTop;
        metrics.spacing = 8.0;
        [card addSubview:metrics];

        [NSLayoutConstraint activateConstraints:@[
            [card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20.0],
            [card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-20.0],
            [card.topAnchor constraintEqualToAnchor:self.topAnchor constant:12.0],
            [card.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-8.0],

            [titleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],

            [self.statusLabel.leadingAnchor constraintEqualToAnchor:titleLabel.trailingAnchor constant:8.0],
            [self.statusLabel.centerYAnchor constraintEqualToAnchor:titleLabel.centerYAnchor],
            [self.statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:card.trailingAnchor constant:-16.0],

            [metrics.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [metrics.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
            [metrics.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:14.0],
            [metrics.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16.0],
        ]];

        [self updateWithApplicationCount:0 ruleCount:0 enabledRuleCount:0 subscriptionCount:0];
    }
    return self;
}

+ (UILabel *)valueLabel {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.font = [UIFont systemFontOfSize:26.0 weight:UIFontWeightSemibold];
    label.textColor = UIColor.labelColor;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.6;
    label.text = @"0";
    return label;
}

+ (UIView *)tileWithValue:(UILabel *)valueLabel caption:(NSString *)caption {
    UILabel *captionLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    captionLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    captionLabel.textColor = UIColor.secondaryLabelColor;
    captionLabel.text = caption;
    captionLabel.numberOfLines = 1;
    captionLabel.adjustsFontSizeToFitWidth = YES;
    captionLabel.minimumScaleFactor = 0.75;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[valueLabel, captionLabel]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentLeading;
    stack.spacing = 2.0;
    return stack;
}

- (void)updateWithApplicationCount:(NSUInteger)applicationCount
                         ruleCount:(NSUInteger)ruleCount
                  enabledRuleCount:(NSUInteger)enabledRuleCount
                 subscriptionCount:(NSUInteger)subscriptionCount {
    self.applicationValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)applicationCount];
    self.ruleValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)ruleCount];
    self.enabledValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)enabledRuleCount];
    self.subscriptionValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)subscriptionCount];
    self.statusLabel.text = applicationCount > 0 ? @"● 配置已就绪" : @"● 尚未启用任何应用";
    self.statusLabel.textColor = applicationCount > 0 ? UIColor.systemGreenColor : UIColor.systemOrangeColor;
}

@end

#pragma mark - 首页

@interface FLEXingHomeViewController () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) FLEXingHomeStatusView *statusView;
/// 已添加应用的 bundleID，按用户自定义顺序。
@property (nonatomic, copy) NSArray<NSString *> *appBundleIdentifiers;
/// bundleID → 该应用下的规则数。
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *ruleCountsByBundle;
/// bundleID → 该应用下「已启用」的规则数（1.7.28：0 规则的勾选项也要显示）。
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *enabledRuleCountsByBundle;
/// 应用图标缓存，避免每次刷新都重新取图。
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *iconCache;
/// bundleID → 已安装应用信息（用于图标路径和名称）。
@property (nonatomic, copy) NSDictionary<NSString *, FLEXingAppInfo *> *appInfoByBundle;
/// 应用信息扫描中标记，避免每次刷新重复派发后台任务。
@property (nonatomic, assign) BOOL loadingApplicationInfo;
@property (nonatomic, strong) UILongPressGestureRecognizer *reorderGesture;
@property (nonatomic, strong) UIView *reorderSnapshot;
@property (nonatomic, strong) NSIndexPath *reorderSourceIndexPath;
@property (nonatomic, assign) BOOL homeOrderChangedDuringReorder;
@end

@implementation FLEXingHomeViewController

- (instancetype)init {
    return [self initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"首页";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.iconCache = [NSMutableDictionary dictionary];
    // 不注册 class：注册后 dequeue 出来的永远是 Default 样式，detailTextLabel 为 nil。

    // 固定高度的状态卡片直接作为表头，不参与行刷新，避免首屏出现重排闪烁。
    self.statusView = [[FLEXingHomeStatusView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 150)];
    self.tableView.tableHeaderView = self.statusView;

    self.reorderGesture = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleReorderGesture:)];
    self.reorderGesture.minimumPressDuration = 0.45;
    self.reorderGesture.delegate = self;
    [self.tableView addGestureRecognizer:self.reorderGesture];

    [self refreshData];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(rulesDidSync:)
                                                 name:FLEXingManagerRulesDidSyncNotification
                                               object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshData];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIView *header = self.tableView.tableHeaderView;
    CGFloat width = self.tableView.bounds.size.width;
    if (header && header.frame.size.width != width) {
        CGRect frame = header.frame;
        frame.size.width = width;
        header.frame = frame;
        self.tableView.tableHeaderView = header;
    }
}

- (void)refreshData {
    // 拖动期间不被规则同步 / 页面回显打断；手势结束时会统一补一次刷新。
    if (self.reorderSourceIndexPath) return;

    // 已安装应用信息用于显示真实名称和图标；后台扫描，避免首屏被枚举阻塞。
    [self loadApplicationInfoIfNeeded];

    // 规则导入已由 AppDelegate 的 Darwin 通知统一处理，这里只重读共享文件，
    // 不再每次都扫描所有 App 容器（Tab 切换会频繁触发本方法）。
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    [store reloadFromDisk];

    NSArray<FLEXingRule *> *localRules = [store allLocalRules] ?: @[];

    // 按首次出现顺序收集「有规则」的应用，同时统计规则数 / 启用数。
    NSMutableArray<NSString *> *ruleBundles = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *enabledCounts = [NSMutableDictionary dictionary];
    NSUInteger enabledRules = 0;

    for (FLEXingRule *rule in localRules) {
        NSString *bundleID = rule.bundleIdentifier ?: @"";
        if (bundleID.length == 0) continue;

        if (!counts[bundleID]) [ruleBundles addObject:bundleID];
        counts[bundleID] = @([counts[bundleID] integerValue] + 1);

        if (rule.enabled) {
            enabledRules += 1;
            enabledCounts[bundleID] = @([enabledCounts[bundleID] integerValue] + 1);
        }
    }

    // 1.7.28 兼容迁移兜底：注入侧改成「必须显式授权」后，历史上「有规则但
    // Applications 里没条目」的 App 会失去授权。AppDelegate 启动时已做一次，
    // 这里再兜一次（首页刷新频繁，函数本身幂等、无新增时不写盘）。
    FLEXingRegisterBundlesForPatches(ruleBundles);

    // 「已添加应用」= 应用加载里勾选的（Enabled=YES，按 Updated 首次添加顺序）
    // ∪ 有规则的。勾选项即使一条规则都没有也要出现在首页 —— 用户是先选 App、
    // 再慢慢加规则；有规则但没勾选的保留显示，避免旧数据从首页凭空消失。
    id rawApplications = FLEXingLoadPreferences()[@"Applications"];
    NSDictionary *applications = [rawApplications isKindOfClass:NSDictionary.class]
        ? rawApplications : nil;
    NSMutableArray<NSString *> *checkedBundles = [NSMutableArray array];
    for (NSString *bundleID in applications) {
        if (![bundleID isKindOfClass:NSString.class] || bundleID.length == 0) continue;
        NSDictionary *settings = applications[bundleID];
        if (![settings isKindOfClass:NSDictionary.class]) continue;
        id enabled = settings[@"Enabled"];
        if ([enabled respondsToSelector:@selector(boolValue)] && [enabled boolValue]) {
            [checkedBundles addObject:bundleID];
        }
    }
    [checkedBundles sortUsingComparator:^NSComparisonResult(NSString *left, NSString *right) {
        NSDictionary *a = applications[left], *b = applications[right];
        id ta = a[@"Updated"], tb = b[@"Updated"];
        double va = [ta respondsToSelector:@selector(doubleValue)] ? [ta doubleValue] : 0;
        double vb = [tb respondsToSelector:@selector(doubleValue)] ? [tb doubleValue] : 0;
        if (va != vb) return va < vb ? NSOrderedAscending : NSOrderedDescending;
        return [left compare:right];
    }];

    NSMutableArray<NSString *> *candidateBundles = [checkedBundles mutableCopy];
    for (NSString *bundleID in ruleBundles) {
        if (![candidateBundles containsObject:bundleID]) [candidateBundles addObject:bundleID];
    }

    // 首页展示「有规则 ∪ 应用加载勾选」。总开关关闭规则后仍保留有规则的 App，
    // 避免用户找不到入口重新打开；开关同时控制 Enabled（FLEX UI）与 PatchesEnabled。
    // 顺序以用户拖动结果为准；首次升级沿用上面的候选顺序，新 App 固定追加末尾。
    NSArray<NSString *> *orderedBundles = FLEXingHomeOrderedBundles(candidateBundles);

    // 状态卡片统计 FLEX UI 与规则均开启的 App；列表同时保留未启用项。
    NSUInteger enabledApplications = 0;
    for (NSString *bundleID in orderedBundles) {
        if (FLEXingHomeMasterEnabled(bundleID)) enabledApplications += 1;
    }

    self.appBundleIdentifiers = orderedBundles;
    self.ruleCountsByBundle = counts;
    self.enabledRuleCountsByBundle = enabledCounts;

    NSArray<FLEXingRule *> *subscribedRules = [store allSubscribedRules] ?: @[];
    [self.statusView updateWithApplicationCount:enabledApplications
                                      ruleCount:localRules.count
                               enabledRuleCount:enabledRules
                              subscriptionCount:subscribedRules.count];
    [self.tableView reloadData];
}

- (void)loadApplicationInfoIfNeeded {
    if (self.appInfoByBundle || self.loadingApplicationInfo) return;

    self.loadingApplicationInfo = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSMutableDictionary<NSString *, FLEXingAppInfo *> *map = [NSMutableDictionary dictionary];
        for (FLEXingAppInfo *info in [FLEXingAppEnumerator installedApplications]) {
            if (info.bundleIdentifier.length > 0) map[info.bundleIdentifier] = info;
        }
        NSDictionary<NSString *, FLEXingAppInfo *> *applications = [map copy];

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.appInfoByBundle = applications;
            strongSelf.loadingApplicationInfo = NO;
            if (!strongSelf.reorderSourceIndexPath) [strongSelf.tableView reloadData];
        });
    });
}

- (void)rulesDidSync:(NSNotification *)notification {
    [self refreshData];
}

#pragma mark - 跳转

- (void)pushViewController:(UIViewController *)viewController {
    [self.navigationController pushViewController:viewController animated:YES];
}

- (void)openApps {
    [self pushViewController:[[FLEXingAppsViewController alloc] init]];
}

/// 统一走 FLEXingAppIconLoader：真图标取不到时用应用名首字占位图。
- (UIImage *)appIconForBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return nil;
    UIImage *cached = self.iconCache[bundleIdentifier];
    if (cached) return cached;

    NSString *bundlePath = self.appInfoByBundle[bundleIdentifier].bundlePath;
    UIImage *icon = [FLEXingAppIconLoader iconForBundleIdentifier:bundleIdentifier
                                                      bundlePath:bundlePath
                                                            side:36.0];
    if (!icon) {
        NSString *name = self.appInfoByBundle[bundleIdentifier].displayName
            ?: FLEXingHomeAppDisplayName(bundleIdentifier);
        icon = [FLEXingAppIconLoader placeholderIconForDisplayName:name side:36.0];
    }
    if (icon) self.iconCache[bundleIdentifier] = icon;
    return icon;
}

#pragma mark - 应用开关

- (void)appSwitchChanged:(UISwitch *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.appBundleIdentifiers.count) return;
    NSString *bundleID = self.appBundleIdentifiers[(NSUInteger)sender.tag];
    FLEXingHomeSetMasterEnabled(bundleID, sender.isOn);
    [self refreshData];
}

#pragma mark - 长按拖动排序

- (void)moveHomeApplicationFromRow:(NSInteger)sourceRow toRow:(NSInteger)destinationRow {
    NSInteger count = (NSInteger)self.appBundleIdentifiers.count;
    if (sourceRow < 0 || sourceRow >= count || destinationRow < 0 || destinationRow >= count
        || sourceRow == destinationRow) return;
    NSMutableArray<NSString *> *orderedBundles = [self.appBundleIdentifiers mutableCopy];
    NSString *bundleID = orderedBundles[(NSUInteger)sourceRow];
    [orderedBundles removeObjectAtIndex:(NSUInteger)sourceRow];
    [orderedBundles insertObject:bundleID atIndex:(NSUInteger)destinationRow];
    self.appBundleIdentifiers = orderedBundles;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer != self.reorderGesture) return YES;
    if (self.appBundleIdentifiers.count < 2) return NO;

    CGPoint point = [gestureRecognizer locationInView:self.tableView];
    NSIndexPath *indexPath = [self.tableView indexPathForRowAtPoint:point];
    if (!indexPath || indexPath.row >= (NSInteger)self.appBundleIdentifiers.count) return NO;

    // 在开关上长按时仍交给开关，不意外进入整行拖动。
    UIView *hitView = [self.tableView hitTest:point withEvent:nil];
    while (hitView && hitView != self.tableView) {
        if ([hitView isKindOfClass:UIControl.class]) return NO;
        hitView = hitView.superview;
    }
    return YES;
}

- (void)handleReorderGesture:(UILongPressGestureRecognizer *)gesture {
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            NSIndexPath *indexPath = [self.tableView
                indexPathForRowAtPoint:[gesture locationInView:self.tableView]];
            if (!indexPath || indexPath.row >= (NSInteger)self.appBundleIdentifiers.count) return;
            UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];
            UIView *snapshot = [cell snapshotViewAfterScreenUpdates:NO];
            if (!snapshot) return;

            self.reorderSourceIndexPath = indexPath;
            self.homeOrderChangedDuringReorder = NO;
            self.reorderSnapshot = snapshot;
            snapshot.frame = [self.tableView rectForRowAtIndexPath:indexPath];
            snapshot.layer.shadowColor = UIColor.blackColor.CGColor;
            snapshot.layer.shadowOpacity = 0.18;
            snapshot.layer.shadowRadius = 10.0;
            snapshot.layer.shadowOffset = CGSizeMake(0, 5);
            [self.tableView addSubview:snapshot];
            cell.hidden = YES;
            self.tableView.panGestureRecognizer.enabled = NO;
            break;
        }
        case UIGestureRecognizerStateChanged: {
            NSIndexPath *source = self.reorderSourceIndexPath;
            if (!source || !self.reorderSnapshot) return;

            CGPoint point = [gesture locationInView:self.tableView];
            CGPoint center = self.reorderSnapshot.center;
            center.y = point.y;
            self.reorderSnapshot.center = center;

            NSIndexPath *target = [self.tableView indexPathForRowAtPoint:point];
            if (!target) {
                // 拖过首行 / 尾行后仍允许落到两端，不要求手指精确停在某个 cell 内。
                CGRect firstRect = [self.tableView rectForRowAtIndexPath:
                    [NSIndexPath indexPathForRow:0 inSection:0]];
                NSInteger row = point.y < CGRectGetMidY(firstRect)
                    ? 0 : (NSInteger)self.appBundleIdentifiers.count - 1;
                target = [NSIndexPath indexPathForRow:row inSection:0];
            }
            if (target.row == source.row) return;

            [self moveHomeApplicationFromRow:source.row toRow:target.row];
            self.homeOrderChangedDuringReorder = YES;
            [self.tableView moveRowAtIndexPath:source toIndexPath:target];
            self.reorderSourceIndexPath = target;
            [self.tableView cellForRowAtIndexPath:target].hidden = YES;
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            BOOL wasReordering = self.reorderSourceIndexPath != nil;
            BOOL shouldSave = self.homeOrderChangedDuringReorder;
            [self.reorderSnapshot removeFromSuperview];
            self.reorderSnapshot = nil;
            self.reorderSourceIndexPath = nil;
            self.homeOrderChangedDuringReorder = NO;
            self.tableView.panGestureRecognizer.enabled = YES;
            for (UITableViewCell *cell in self.tableView.visibleCells) cell.hidden = NO;
            if (shouldSave) FLEXingHomeSaveOrder(self.appBundleIdentifiers);
            if (wasReordering) [self refreshData];
            break;
        }
        default:
            break;
    }
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)self.appBundleIdentifiers.count, 1);
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    return self.appBundleIdentifiers.count > 1
        && indexPath.row < (NSInteger)self.appBundleIdentifiers.count;
}

- (void)tableView:(UITableView *)tableView
    moveRowAtIndexPath:(NSIndexPath *)sourceIndexPath
           toIndexPath:(NSIndexPath *)destinationIndexPath {
    [self moveHomeApplicationFromRow:sourceIndexPath.row toRow:destinationIndexPath.row];
    FLEXingHomeSaveOrder(self.appBundleIdentifiers);
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 固定行高比自动行高更稳定，也给图标和两行文字留出上下空间。
    return 60.0;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return nil;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tableView.bounds.size.width, 40)];
    header.backgroundColor = UIColor.clearColor;

    UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = @"已添加应用";
    titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    titleLabel.textColor = UIColor.secondaryLabelColor;
    [header addSubview:titleLabel];

    // 右上角「+」：没有应用时用醒目的蓝色，已有应用时降低存在感，避免抢视觉。
    BOOL hasApps = self.appBundleIdentifiers.count > 0;
    UIButton *addButton = [UIButton buttonWithType:UIButtonTypeSystem];
    addButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightMedium];
    [addButton setImage:[UIImage systemImageNamed:@"plus" withConfiguration:config]
               forState:UIControlStateNormal];
    addButton.tintColor = hasApps
        ? [UIColor.secondaryLabelColor colorWithAlphaComponent:0.45]
        : UIColor.systemBlueColor;
    addButton.accessibilityLabel = @"添加应用";
    [addButton addTarget:self action:@selector(openApps) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:addButton];

    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:20.0],
        [titleLabel.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],

        [addButton.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-20.0],
        [addButton.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [addButton.widthAnchor constraintEqualToConstant:32.0],
        [addButton.heightAnchor constraintEqualToConstant:32.0],
    ]];
    return header;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return 40.0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:FLEXingHomeCellIdentifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:FLEXingHomeCellIdentifier];
    }
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 1;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.hidden = NO;

    if (self.appBundleIdentifiers.count == 0) {
        cell.imageView.image = [UIImage systemImageNamed:@"app.badge.plus"];
        cell.imageView.tintColor = UIColor.tertiaryLabelColor;
        cell.textLabel.text = @"还没有添加应用";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = @"点右上角 + 在「应用加载」里勾选应用；勾选后即使没有规则也会显示在这里";
        return cell;
    }

    NSString *bundleID = self.appBundleIdentifiers[(NSUInteger)indexPath.row];
    NSInteger ruleCount = [self.ruleCountsByBundle[bundleID] integerValue];

    NSString *applicationName = self.appInfoByBundle[bundleID].displayName
        ?: FLEXingHomeAppDisplayName(bundleID);

    UIImage *appIcon = [self appIconForBundleIdentifier:bundleID];
    cell.imageView.image = appIcon;
    cell.imageView.tintColor = nil;
    // 30pt 图标在默认图标区域内居中，避免撑满行高。
    cell.imageView.contentMode = UIViewContentModeCenter;
    cell.textLabel.text = applicationName;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    // 1.7.28：应用加载里勾选、但还没加规则的 App 也会出现在这里，
    // 别把它显示成干巴巴的「0 条规则」，顺带标出注入侧是否真的已授权。
    NSInteger enabledCount = [self.enabledRuleCountsByBundle[bundleID] integerValue];
    BOOL masterEnabled = FLEXingHomeMasterEnabled(bundleID);
    NSString *state = masterEnabled ? @"已启用" : @"未启用";
    if (ruleCount == 0) {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 尚未添加规则 · %@",
                                     state, bundleID];
    } else {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %ld 条规则（%ld 启用）· %@",
                                     state, (long)ruleCount, (long)enabledCount, bundleID];
    }
    cell.detailTextLabel.numberOfLines = 1;
    cell.detailTextLabel.adjustsFontSizeToFitWidth = YES;
    cell.detailTextLabel.minimumScaleFactor = 0.8;

    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = masterEnabled;
    toggle.tag = indexPath.row;
    [toggle addTarget:self action:@selector(appSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.appBundleIdentifiers.count == 0) {
        [self openApps];
        return;
    }
    if (indexPath.row >= (NSInteger)self.appBundleIdentifiers.count) return;

    NSString *bundleID = self.appBundleIdentifiers[(NSUInteger)indexPath.row];
    NSString *name = self.appInfoByBundle[bundleID].displayName
        ?: FLEXingHomeAppDisplayName(bundleID);
    NSDictionary *applicationInfo = @{
        @"name": name ?: bundleID,
        @"bundleIdentifier": bundleID,
    };
    FLEXingAppSettingsViewController *settings =
        [[FLEXingAppSettingsViewController alloc] initWithApplicationInfo:applicationInfo];
    [self.navigationController pushViewController:settings animated:YES];
}

@end
