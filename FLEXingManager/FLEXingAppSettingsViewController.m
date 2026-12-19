//
//  FLEXingAppSettingsViewController.m
//  FLEXingManager
//

#import "FLEXingAppSettingsViewController.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingRuleDisplayCell.h"
#import "../Patches/FLEXingRuleEditorController.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Patches/FLEXingHitStats.h"
#import "../Patches/FLEXingRuleAudit.h"
#import "FLEXingRuleCleanupViewController.h"

static NSString * const FLEXingAppNameKey = @"name";
static NSString * const FLEXingAppBundleIDKey = @"bundleIdentifier";

/// 目标 App 当前版本（LSApplicationProxy 私有接口）。取不到返回 nil：
/// 这种情况整页不标「版本待复核」，避免把「读不到版本」误判成「App 已升级」。
static NSString *FLEXingTargetAppShortVersion(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    SEL proxySelector = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (!proxyClass || ![proxyClass respondsToSelector:proxySelector]) return nil;
    id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyClass, proxySelector, bundleIdentifier);
    if (!proxy) return nil;
    SEL versionSelector = NSSelectorFromString(@"shortVersionString");
    if (![proxy respondsToSelector:versionSelector]) return nil;
    id version = ((id (*)(id, SEL))objc_msgSend)(proxy, versionSelector);
    if ([version isKindOfClass:NSString.class] && [version length] > 0) return version;
    // 兜底：部分系统版本 shortVersionString 为空，直接读目标 App 的 Info.plist。
    SEL urlSelector = NSSelectorFromString(@"bundleURL");
    if (![proxy respondsToSelector:urlSelector]) return nil;
    NSURL *bundleURL = ((id (*)(id, SEL))objc_msgSend)(proxy, urlSelector);
    if (![bundleURL isKindOfClass:NSURL.class]) return nil;
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:
                          [bundleURL URLByAppendingPathComponent:@"Info.plist"]];
    NSString *fallback = info[@"CFBundleShortVersionString"];
    return [fallback isKindOfClass:NSString.class] && fallback.length > 0 ? fallback : nil;
}

// 分区顺序：基本控制 → Hook/加载 → 规则清理 → 规则 → 备注。
// Hook 引擎与加载时机决定规则如何生效，所以放在规则列表上方。
typedef NS_ENUM(NSInteger, FLEXingAppSettingsSection) {
    FLEXingAppSettingsSectionControl = 0,
    FLEXingAppSettingsSectionLaunch,
    FLEXingAppSettingsSectionRuleCleanup,
    FLEXingAppSettingsSectionRules,
    FLEXingAppSettingsSectionNotes,
};

/// 规则行开关：记录 ruleUUID，避免排序/刷新后按 row 定位出错。
@interface FLEXingAppRuleSwitch : UISwitch
@property (nonatomic, copy) NSString *ruleUUID;
@end

@implementation FLEXingAppRuleSwitch
@end

@interface FLEXingAppSettingsViewController () <UITextViewDelegate>
@property (nonatomic, copy) NSDictionary *applicationInfo;
/// 三段式状态：0=关闭，1=开启，2=开启并自动打开（对应 Enabled / AutoShow 两个持久化字段）。
@property (nonatomic, strong) UISegmentedControl *stateControl;
@property (nonatomic, strong) UITextView *adjustmentsTextView;
@property (nonatomic, copy) NSArray<FLEXingRule *> *rules;
@property (nonatomic, strong) UISwitch *adSkipFallbackSwitch;
@property (nonatomic, strong) UISwitch *placeholderHealSwitch;
/// 规则行的固定高度：避免动态行高在长列表滚动时反复做自适应布局。
@property (nonatomic, assign) CGFloat ruleRowHeight;
/// 本次进入页面时读取的命中统计；为空表示尚未加载。
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary<NSString *, id> *> *hitStatsByBundle;
@property (nonatomic, assign) BOOL loadingHitStats;
/// 目标 App 当前版本；每次刷新规则列表时重新读取（取不到为 nil）。
@property (nonatomic, copy) NSString *targetAppVersion;
/// 需要人工复核的规则 UUID：创建版本与当前 App 版本不一致，或规则自带待复核标记。
/// 只影响列表展示，绝不改规则启停 / 安装状态。
@property (nonatomic, copy) NSSet<NSString *> *versionReviewRuleIDs;
/// 启动区配置缓存：cellForRow 里逐个读共享 plist 会在快速滚动时产生大量磁盘 IO。
@property (nonatomic, assign) FLEXingHookEngine cachedHookEngine;
@property (nonatomic, assign) FLEXingExplorerLoadTrigger cachedLoadTrigger;
@property (nonatomic, copy) NSNumber *cachedAdSkipOverride;
@property (nonatomic, assign) BOOL cachedAdSkipEffectiveOn;
@property (nonatomic, copy) NSNumber *cachedHealOverride;
@property (nonatomic, assign) BOOL cachedHealEffectiveOn;
// 批量选择
@property (nonatomic, strong) UIBarButtonItem *selectBarButton;
@property (nonatomic, strong) UIBarButtonItem *doneBarButton;
@property (nonatomic, strong) UIBarButtonItem *enableSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *disableSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *deleteSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *setActionSelectedButton;
// 最近一次批量启用 / 停用的规则 UUID：列表用浅绿 / 浅红底色区分，
// 单条开关拨动后清除该条标记，回到常规的启用 / 停用底色。
@property (nonatomic, strong) NSMutableSet<NSString *> *recentBatchEnabledRuleIDs;
@property (nonatomic, strong) NSMutableSet<NSString *> *recentBatchDisabledRuleIDs;

- (void)_refreshFromStoreKeepingPresentation;
- (void)configureRuleCell:(FLEXingRuleDisplayCell *)ruleCell
                     rule:(FLEXingRule *)rule
            versionReview:(BOOL)versionReview
                  editing:(BOOL)editing;
@end

@implementation FLEXingAppSettingsViewController

- (instancetype)initWithApplicationInfo:(NSDictionary *)applicationInfo {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _applicationInfo = [applicationInfo copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = self.applicationInfo[FLEXingAppNameKey] ?: @"应用";

    // 所有修改即时保存，导航栏「+」用于直接打开目标 App，「选择」进入批量模式。
    self.selectBarButton = [[UIBarButtonItem alloc]
        initWithTitle:@"选择" style:UIBarButtonItemStylePlain
               target:self action:@selector(enterSelectMode)];
    self.doneBarButton = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(exitSelectMode)];
    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                      target:self
                                                      action:@selector(openTargetApp)],
        self.selectBarButton,
    ];

    // 规则列表支持多选；非规则行通过 canEditRow 排除。
    // allowsSelectionDuringEditing 与测试台保持一致，确保两指拖动多选手势可用。
    self.tableView.allowsSelectionDuringEditing = YES;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    // 规则很少时列表内容可能不满一屏；保持可滚动，两指拖动多选更稳定。
    self.tableView.alwaysBounceVertical = YES;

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
        initWithTitle:@"设置" style:UIBarButtonItemStylePlain
               target:self action:@selector(setActionForSelectedRules)];

    NSString *bundleIdentifier = self.applicationInfo[FLEXingAppBundleIDKey];

    // 三段式：关闭 / 开启 / 开启并自动打开。
    self.stateControl = [[UISegmentedControl alloc] initWithItems:@[@"关闭", @"开启", @"自动打开"]];
    self.stateControl.selectedSegmentIndex = [self stateIndexForBundle:bundleIdentifier];
    [self.stateControl addTarget:self action:@selector(stateControlChanged:)
                forControlEvents:UIControlEventValueChanged];
    [self updateStateControlAppearance];

    self.adjustmentsTextView = [[UITextView alloc] initWithFrame:CGRectZero];
    self.adjustmentsTextView.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.adjustmentsTextView.text = FLEXingAdjustmentsForBundle(bundleIdentifier);
    self.adjustmentsTextView.backgroundColor = UIColor.clearColor;
    self.adjustmentsTextView.scrollEnabled = YES;
    self.adjustmentsTextView.delegate = self;

    self.tableView.estimatedRowHeight = 56.0;

    self.recentBatchEnabledRuleIDs = [NSMutableSet set];
    self.recentBatchDisabledRuleIDs = [NSMutableSet set];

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
    // 测试台的 FLEX 快速开关与这里共用同一份配置；每次出现都重读，
    // 避免已经入栈的详情页仍显示旧状态。
    NSString *bundleIdentifier = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    self.stateControl.selectedSegmentIndex = [self stateIndexForBundle:bundleIdentifier];
    [self updateStateControlAppearance];
    [self refreshLaunchSettingsCache];

    // 容器规则导入已由 AppDelegate 的 Darwin 通知统一处理，这里只回读共享文件。
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    // 先用上一次的命中统计渲染（避免切回来时命中行先消失再出现），再后台刷新统计。
    // 结构没变时只重配可见行，不整表 reloadData：整页重建会让切回本页时
    // 规则行底色闪一下（cell 重建的中间态），这也是「底色闪现」的来源。
    [self _refreshFromStoreKeepingPresentation];
    self.hitStatsByBundle = nil;
    [self loadHitStatsIfNeeded];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.tableView.isEditing) [self exitSelectMode];
    [self saveCurrentSettings];
}

- (void)rulesDidSync:(NSNotification *)notification {
    // 本页保存规则也会经共享文件 → Darwin 通知回环到这里。结构没变时只重配可见行，
    // 不整表 reloadData，避免拨开关后整页重建（跑马灯、滚动位置重来）表现为抖动。
    [self _refreshFromStoreKeepingPresentation];
}

/// 规则集合结构没变时的温和刷新：只重配可见规则行。
/// 规则增删 / 置顶导致顺序变化时才走 reloadRules 整表刷新。
- (void)_refreshFromStoreKeepingPresentation {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    NSArray<FLEXingRule *> *localRules = [[FLEXingRuleStore sharedStore] displayRulesForBundle:bundleID];
    NSMutableArray<FLEXingRule *> *ordered = [NSMutableArray arrayWithCapacity:localRules.count];
    for (FLEXingRule *rule in localRules) if (rule.pinned) [ordered addObject:rule];
    for (FLEXingRule *rule in localRules) if (!rule.pinned) [ordered addObject:rule];

    BOOL sameStructure = (ordered.count == self.rules.count);
    if (sameStructure) {
        for (NSUInteger i = 0; i < ordered.count; i++) {
            if ([ordered[i].ruleUUID isEqualToString:self.rules[i].ruleUUID]) continue;
            sameStructure = NO;
            break;
        }
    }

    self.rules = ordered;
    [self applyHitStatsIfAvailable];

    if (!sameStructure) {
        [self reloadRules];
        return;
    }
    for (UITableViewCell *cell in self.tableView.visibleCells) {
        NSIndexPath *ip = [self.tableView indexPathForCell:cell];
        if (ip.section != FLEXingAppSettingsSectionRules) continue;
        if (ip.row >= (NSInteger)self.rules.count) continue;
        if (![cell isKindOfClass:FLEXingRuleDisplayCell.class]) continue;
        FLEXingRule *rule = self.rules[(NSUInteger)ip.row];
        [self configureRuleCell:(FLEXingRuleDisplayCell *)cell
                           rule:rule
                  versionReview:[self.versionReviewRuleIDs containsObject:rule.ruleUUID]
                        editing:self.tableView.isEditing];
    }
    [self refreshRuleCleanupRowIfNeeded];
}

#pragma mark - 自动保存

- (NSInteger)stateIndexForBundle:(NSString *)bundleIdentifier {
    if (!FLEXingIsBundleEnabled(bundleIdentifier)) return 0;
    return FLEXingShouldAutoShowBundle(bundleIdentifier) ? 2 : 1;
}

- (BOOL)saveCurrentSettings {
    NSString *bundleIdentifier = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleIdentifier.length == 0) return NO;

    NSInteger state = self.stateControl.selectedSegmentIndex;
    BOOL enabled = state >= 1;
    BOOL autoShow = state >= 2;
    return FLEXingSaveSettingsForBundle(bundleIdentifier,
                                        enabled,
                                        autoShow,
                                        self.adjustmentsTextView.text ?: @"");
}

/// 三段式状态对应的强调色：关闭=中性白，开启=绿色，自动打开=蓝色。
- (UIColor *)stateAccentColor {
    switch (self.stateControl.selectedSegmentIndex) {
        case 1:  return UIColor.systemGreenColor;
        case 2:  return UIColor.systemBlueColor;
        default: return UIColor.secondaryLabelColor;
    }
}

- (void)updateStateControlAppearance {
    NSInteger index = self.stateControl.selectedSegmentIndex;
    UIColor *accent = [self stateAccentColor];

    // 选中段背景：关闭用白色（浅色分组背景下仍可见），开启绿、自动打开蓝。
    self.stateControl.selectedSegmentTintColor =
        index == 0 ? UIColor.systemBackgroundColor : accent;
    // 选中段文字：彩色背景上用白色，白色背景上用次级灰色，避免刺眼。
    [self.stateControl setTitleTextAttributes:@{
        NSForegroundColorAttributeName: index == 0 ? UIColor.secondaryLabelColor : UIColor.whiteColor,
    } forState:UIControlStateSelected];

    // 同步左侧标题颜色，弱化/强调状态但不改变字号。
    UITableViewCell *cell = [self.tableView
        cellForRowAtIndexPath:[NSIndexPath indexPathForRow:0
                                                inSection:FLEXingAppSettingsSectionControl]];
    cell.textLabel.textColor = index == 0 ? UIColor.labelColor : accent;
}

- (void)stateControlChanged:(UISegmentedControl *)sender {
    [self updateStateControlAppearance];
    [self saveCurrentSettings];
}

/// 启动区所有配置只在页面出现 / 修改时读一次，cellForRow 不再访问磁盘。
- (void)refreshLaunchSettingsCache {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleID.length == 0) return;

    self.cachedHookEngine = FLEXingGetHookEngine(bundleID);
    self.cachedLoadTrigger = FLEXingGetExplorerLoadTrigger(bundleID);

    self.cachedAdSkipOverride = FLEXingGetAdSkipFallbackOverride(bundleID);
    self.cachedAdSkipEffectiveOn = FLEXingIsAdSkipFallbackEnabledForBundle(bundleID);

    self.cachedHealOverride = FLEXingGetPlaceholderHealOverride(bundleID);
    self.cachedHealEffectiveOn = FLEXingIsPlaceholderHealEnabledForBundle(bundleID);
}

- (void)adSkipFallbackSwitchChanged:(UISwitch *)sender {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleID.length == 0) return;
    BOOL enabled = sender.isOn;
    // 主线程只更新内存缓存与这一行的副标题；不读盘、不 reload、不弹窗。
    self.cachedAdSkipOverride = @(enabled);
    self.cachedAdSkipEffectiveOn = enabled;
    [self updateLaunchDetailForRow:2
                              text:[NSString stringWithFormat:@"本 App：%@ · 自动学习",
                                    enabled ? @"开启" : @"关闭"]];
    // 关闭时 FLEXingSaveAdSkipFallbackOverride 会顺带清除本 App 已学习的位置。
    [self persistLaunchSwitchChange:^{
        FLEXingSaveAdSkipFallbackOverride(bundleID, enabled);
    }];
    if (!enabled) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf showAlertWithTitle:@"已关闭备用跳过"
                                 message:@"已同时清除本 App 已学习的位置，下次打开时从识别开始重新学习。"];
        });
    }
}

- (void)placeholderHealSwitchChanged:(UISwitch *)sender {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleID.length == 0) return;
    BOOL enabled = sender.isOn;
    self.cachedHealOverride = @(enabled);
    self.cachedHealEffectiveOn = enabled;
    [self updateLaunchDetailForRow:3
                              text:[NSString stringWithFormat:@"本 App：%@",
                                    enabled ? @"开启" : @"关闭"]];
    [self persistLaunchSwitchChange:^{
        FLEXingSavePlaceholderHealOverride(bundleID, enabled);
    }];
}

/// 启动区开关统一走后台串行队列落盘，且**写完不回主线程做任何事**。
/// 两个同步点都可能非常慢：① `_saveBundleKey` 是「读全量 → 改一个键 → 写全量」，
/// ② 关闭备用跳过还要扫全部 App 容器删学习记录（LSApplicationWorkspace + 逐个文件
/// 读写）。之前把它们放在开关的触摸回调里、写完立刻 reload 该行，主线程会直接卡住；
/// 现在副标题已用内存里的新状态就地更新，表格无需重建，后台写盘也不会再碰 UI。
- (void)persistLaunchSwitchChange:(dispatch_block_t)change {
    if (!change) return;
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.github.devnoname120.flexing.appsettings.prefs",
                                      DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(queue, change);
}

/// 只改这一行现有的副标题，不 reloadRows（重建 cell 会在开关触摸跟踪期间重入 UIKit）。
- (void)updateLaunchDetailForRow:(NSInteger)row text:(NSString *)text {
    NSIndexPath *indexPath = [NSIndexPath indexPathForRow:row
                                                inSection:FLEXingAppSettingsSectionLaunch];
    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];
    if (!cell) return;
    cell.detailTextLabel.text = text;
}

- (void)textViewDidEndEditing:(UITextView *)textView {
    [self saveCurrentSettings];
}

#pragma mark - 直接打开目标 App

- (void)openTargetApp {
    NSString *bundleIdentifier = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleIdentifier.length == 0) {
        [self showAlertWithTitle:@"无法打开" message:@"该应用缺少 Bundle ID，无法启动。"];
        return;
    }

    // 点「+」的默认意图就是进入目标 App 用 FLEX，顺手切到「开启并自动打开」。
    self.stateControl.selectedSegmentIndex = 2;
    [self saveCurrentSettings];

    if ([self openApplicationWithBundleID:bundleIdentifier]) {
        return;
    }

    [self showAlertWithTitle:@"无法打开应用"
                     message:@"系统拒绝了启动请求，请手动打开目标应用。"];
}

- (BOOL)openApplicationWithBundleID:(NSString *)bundleID {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!workspaceClass) return NO;

    id workspace = [workspaceClass performSelector:@selector(defaultWorkspace)];
    SEL openSelector = NSSelectorFromString(@"openApplicationWithBundleID:");
    if (!workspace || ![workspace respondsToSelector:openSelector]) return NO;

    BOOL (*openFunction)(id, SEL, id) = (BOOL (*)(id, SEL, id))[workspace methodForSelector:openSelector];
    return openFunction(workspace, openSelector, bundleID);
}

- (void)showAlertWithTitle:(NSString *)title message:(NSString *)message {
    FLEXingShowNotice(title, message);
}

#pragma mark - 下拉选择

/// 下拉选择：选项收进 cell 右侧的菜单按钮，与设置页保持一致。
- (UIButton *)dropdownButtonWithTitle:(NSString *)title actions:(NSArray<UIAction *> *)actions {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:[NSString stringWithFormat:@"%@ ▾", title] forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    if (@available(iOS 14.0, *)) {
        button.showsMenuAsPrimaryAction = YES;
        button.menu = [UIMenu menuWithChildren:actions];
    }
    [button sizeToFit];
    return button;
}

- (NSArray<UIAction *> *)hookEngineActions {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    FLEXingHookEngine current = self.cachedHookEngine;
    NSMutableArray<UIAction *> *actions = [NSMutableArray array];
    for (NSInteger index = 0; index <= 2; index++) {
        FLEXingHookEngine engine = (FLEXingHookEngine)index;
        UIAction *action = [UIAction actionWithTitle:FLEXingHookEngineName(engine)
                                               image:nil
                                          identifier:nil
                                             handler:^(UIAction *selected) {
            FLEXingSaveHookEngine(bundleID, engine);
            [self refreshLaunchSettingsCache];
            [self.tableView reloadData];
        }];
        if (current == engine) action.state = UIMenuElementStateOn;
        [actions addObject:action];
    }
    return actions;
}

- (NSArray<UIAction *> *)loadTriggerActions {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    FLEXingExplorerLoadTrigger current = self.cachedLoadTrigger;
    NSArray<NSNumber *> *options = @[@(FLEXingExplorerLoadTriggerWindowReady),
                                     @(FLEXingExplorerLoadTriggerGesture)];
    NSMutableArray<UIAction *> *actions = [NSMutableArray array];
    for (NSNumber *key in options) {
        FLEXingExplorerLoadTrigger trigger = (FLEXingExplorerLoadTrigger)key.integerValue;
        UIAction *action = [UIAction actionWithTitle:FLEXingExplorerLoadTriggerName(trigger)
                                               image:nil
                                          identifier:nil
                                             handler:^(UIAction *selected) {
            FLEXingSaveExplorerLoadTrigger(bundleID, trigger);
            [self refreshLaunchSettingsCache];
            [self.tableView reloadData];
        }];
        if (current == trigger) action.state = UIMenuElementStateOn;
        [actions addObject:action];
    }
    return actions;
}

#pragma mark - 规则列表

- (void)reloadRules {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    // 本页只展示本地规则（含已停用项）。
    NSArray<FLEXingRule *> *localRules = [[FLEXingRuleStore sharedStore] displayRulesForBundle:bundleID];

    // 与管理页保持一致：置顶的规则整体移到最前面，其余保持原顺序。
    NSMutableArray<FLEXingRule *> *ordered = [NSMutableArray arrayWithCapacity:localRules.count];
    for (FLEXingRule *rule in localRules) if (rule.pinned) [ordered addObject:rule];
    for (FLEXingRule *rule in localRules) if (!rule.pinned) [ordered addObject:rule];
    self.rules = ordered;

    // 版本健康度：规则创建时的 App 版本与当前版本不一致时只标「待复核」。
    // 铁律：不自动停用、不改安装状态；读不到当前版本时不标（避免误判）。
    self.targetAppVersion = FLEXingTargetAppShortVersion(bundleID);
    NSMutableSet<NSString *> *reviewIDs = [NSMutableSet set];
    if (self.targetAppVersion.length > 0) {
        for (FLEXingRule *rule in localRules) {
            if (rule.ruleUUID.length == 0) continue;
            BOOL versionMismatch = rule.appVersionCreated.length > 0 &&
                ![rule.appVersionCreated isEqualToString:self.targetAppVersion];
            if (versionMismatch || rule.needsVersionReview) [reviewIDs addObject:rule.ruleUUID];
        }
    }
    self.versionReviewRuleIDs = reviewIDs;

    if (self.ruleRowHeight <= 0) {
        // 三行固定高度：名称 / 目标（单行滚动）/ 动作与命中。
        self.ruleRowHeight = [FLEXingRuleDisplayCell rowHeight];
    }

    [self applyHitStatsIfAvailable];
    // 从规则详情返回时保持滚动位置，避免长列表跳回顶部。
    CGPoint offset = self.tableView.contentOffset;
    [self.tableView reloadData];
    [self.tableView layoutIfNeeded];
    UIEdgeInsets inset = self.tableView.adjustedContentInset;
    CGFloat minY = -inset.top;
    CGFloat maxY = MAX(minY, self.tableView.contentSize.height - self.tableView.bounds.size.height + inset.bottom);
    offset.y = MIN(MAX(offset.y, minY), maxY);
    [self.tableView setContentOffset:offset animated:NO];
    if (self.tableView.isEditing) {
        if (self.rules.count == 0) {
            [self exitSelectMode];
        } else {
            [self updateBatchButtonsState];
        }
    }
    [self loadHitStatsIfNeeded];
}

/// 把已读到的命中统计回填到规则上；没有统计时保持「本次未命中」的隐藏口径。
- (void)applyHitStatsIfAvailable {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    NSDictionary<NSString *, NSDictionary<NSString *, id> *> *stats = self.hitStatsByBundle[bundleID];
    for (FLEXingRule *rule in self.rules) {
        NSDictionary *entry = stats[rule.ruleUUID];
        if (!entry) {
            rule.hitCount = -1; // -1 = 本次没有统计数据，列表不展示
            rule.lastHitTime = 0;
            continue;
        }
        // 注入侧回写的装载状态（已安装 / 类未加载 / 方法不存在 / 签名不支持…）
        NSString *status = entry[@"status"];
        if ([status isKindOfClass:[NSString class]] && status.length > 0) rule.installStatus = status;
        if ([entry[@"statusOnly"] boolValue]) {
            rule.hitCount = -1;   // 只有状态、没有命中记录（没装上）：不显示「本次未命中」
            rule.lastHitTime = 0;
        } else {
            rule.hitCount = [entry[@"count"] integerValue];
            rule.lastHitTime = [entry[@"last"] doubleValue];
        }
    }
}

/// 「清理未成功规则」入口的候选数：重复规则 + 装不上 + 等待中 + 未上报。
/// 与清理页的默认勾选口径一致（已装载·待触发不算失败，不计入）。
- (NSUInteger)ruleCleanupCandidateCount {
    if (self.rules.count == 0 || self.hitStatsByBundle == nil) return 0;
    NSSet<NSString *> *duplicateExtras = FLEXingRuleDuplicateExtraUUIDs(self.rules);
    NSUInteger count = 0;
    for (FLEXingRule *rule in self.rules) {
        if (!rule.enabled) continue;
        if ([duplicateExtras containsObject:rule.ruleUUID]) { count++; continue; }
        FLEXingRuleInstallOutcome outcome = FLEXingRuleAuditInstallOutcomeForStatus(rule.installStatus);
        if (outcome == FLEXingRuleInstallOutcomeFailed ||
            outcome == FLEXingRuleInstallOutcomeWaiting ||
            outcome == FLEXingRuleInstallOutcomeUnknown) {
            count++;
        }
    }
    return count;
}

- (NSString *)ruleCleanupRowDetailText {
    if (self.rules.count == 0) return @"暂无规则";
    if (self.hitStatsByBundle == nil) return @"正在读取安装状态…";
    NSUInteger count = [self ruleCleanupCandidateCount];
    return count > 0 ? [NSString stringWithFormat:@"可清理 %lu 条", (unsigned long)count]
                     : @"暂无未成功规则";
}

- (void)configureRuleCleanupCell:(UITableViewCell *)cell {
    BOOL ready = (self.rules.count > 0 && self.hitStatsByBundle != nil);
    NSUInteger count = ready ? [self ruleCleanupCandidateCount] : 0;
    cell.textLabel.text = @"清理未成功规则";
    cell.textLabel.textColor = ready ? UIColor.systemBlueColor : UIColor.secondaryLabelColor;
    cell.detailTextLabel.text = [self ruleCleanupRowDetailText];
    cell.detailTextLabel.textColor = count > 0 ? UIColor.systemOrangeColor : UIColor.secondaryLabelColor;
    cell.accessoryType = ready ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    cell.selectionStyle = ready ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
}

- (void)refreshRuleCleanupRowIfNeeded {
    NSIndexPath *indexPath = [NSIndexPath indexPathForRow:0
                                              inSection:FLEXingAppSettingsSectionRuleCleanup];
    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];
    if (!cell) return;
    [self configureRuleCleanupCell:cell];
}

/// 命中统计跨进程读取要扫全部 App 容器，放后台；读完后只刷新可见规则行。
- (void)loadHitStatsIfNeeded {
    if (self.hitStatsByBundle || self.loadingHitStats) return;
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleID.length == 0) return;

    self.loadingHitStats = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary<NSString *, NSDictionary<NSString *, id> *> *stats =
            [FLEXingHitStats loadStatsForBundle:bundleID] ?: @{};
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.loadingHitStats = NO;
            NSString *current = strongSelf.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
            if (![current isEqualToString:bundleID]) return;
            strongSelf.hitStatsByBundle = stats;
            [strongSelf applyHitStatsIfAvailable];

            // 就地重配可见规则行，不 reloadRows：重建 cell 会让背景色/跑马灯
            // 出现一次可见的闪烁。
            for (UITableViewCell *cell in strongSelf.tableView.visibleCells) {
                NSIndexPath *indexPath = [strongSelf.tableView indexPathForCell:cell];
                if (indexPath.section != FLEXingAppSettingsSectionRules) continue;
                if (indexPath.row >= (NSInteger)strongSelf.rules.count) continue;
                if (![cell isKindOfClass:FLEXingRuleDisplayCell.class]) continue;
                FLEXingRule *rule = strongSelf.rules[(NSUInteger)indexPath.row];
                [strongSelf configureRuleCell:(FLEXingRuleDisplayCell *)cell
                                         rule:rule
                                versionReview:[strongSelf.versionReviewRuleIDs containsObject:rule.ruleUUID]
                                      editing:strongSelf.tableView.isEditing];
            }
            [strongSelf refreshRuleCleanupRowIfNeeded];
        });
    });
}

- (FLEXingRule *)ruleForUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    for (FLEXingRule *rule in self.rules) {
        if ([rule.ruleUUID isEqualToString:uuid]) return rule;
    }
    return nil;
}

- (NSIndexPath *)indexPathForRuleUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    NSUInteger row = [self.rules indexOfObjectPassingTest:
        ^BOOL(FLEXingRule *rule, NSUInteger idx, BOOL *stop) {
            return [rule.ruleUUID isEqualToString:uuid];
        }];
    if (row == NSNotFound) return nil;
    return [NSIndexPath indexPathForRow:(NSInteger)row
                              inSection:FLEXingAppSettingsSectionRules];
}

/// 开关直接改本地规则的启用状态并落盘。
- (void)ruleSwitchChanged:(FLEXingAppRuleSwitch *)sender {
    NSString *uuid = sender.ruleUUID;
    if (uuid.length == 0) return;
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    // 按 UUID 改 store 里的最新对象并合并落盘，不回写列表里的旧快照。
    [store applyEnabled:sender.isOn toRulesWithUUIDs:@[uuid]];
    [store schedulePersistAfter:0];

    // 单条拨动：清掉这条的批量标记，底色回到常规的启用 / 停用色。
    [self.recentBatchEnabledRuleIDs removeObject:uuid];
    [self.recentBatchDisabledRuleIDs removeObject:uuid];

    // 本地列表引用同步到 store 的最新对象，避免后续配置 / 批量操作改到旧对象。
    FLEXingRule *rule = [store localRuleWithUUID:uuid];
    if (!rule) {
        // 规则已不在 store（被其它入口删除 / 重载替换）：重读一遍，别让开关停在错误状态。
        [self _refreshFromStoreKeepingPresentation];
        return;
    }
    NSMutableArray<FLEXingRule *> *updated = [self.rules mutableCopy];
    for (NSUInteger i = 0; i < updated.count; i++) {
        if ([updated[i].ruleUUID isEqualToString:uuid]) {
            updated[i] = rule;
            self.rules = updated;
            break;
        }
    }

    // 只就地重配这一行，不整表 reloadData，避免整页抖动。
    NSIndexPath *indexPath = [self indexPathForRuleUUID:uuid];
    if (!indexPath) return;
    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];
    if (![cell isKindOfClass:FLEXingRuleDisplayCell.class]) return;
    [self configureRuleCell:(FLEXingRuleDisplayCell *)cell
                       rule:rule
              versionReview:[self.versionReviewRuleIDs containsObject:uuid]
                    editing:self.tableView.isEditing];
}

#pragma mark - 批量选择

- (void)enterSelectMode {
    [self enterSelectModeShowingToolbar:YES animated:YES];
}

/// showToolbar=NO 用于两指拖动自动进入：手势进行中不要改变表格 frame，
/// 否则行会跟着位移，表现为划过的行漏选或状态错乱。
- (void)enterSelectModeShowingToolbar:(BOOL)showToolbar animated:(BOOL)animated {
    if (self.rules.count == 0) {
        [self showAlertWithTitle:@"暂无可批量操作的规则"
                         message:@"请先在目标 App 内选取元素，规则会自动同步到这里。"];
        return;
    }
    // 规则行本身已是可选中样式，直接进入编辑模式即可；
    // 不要在这里 reloadData，否则会打断两指拖动多选的手势。
    [self.tableView setEditing:YES animated:animated];

    // setEditing 不会重新走 cellForRow，已显示的规则行仍挂着 UISwitch，
    // 会拦截点击/滑动手势。这里只隐藏并禁用开关，不移除视图，避免重新布局
    // 打乱正在进行的拖动多选。
    for (UITableViewCell *cell in self.tableView.visibleCells) {
        NSIndexPath *visibleIndexPath = [self.tableView indexPathForCell:cell];
        if (visibleIndexPath.section == FLEXingAppSettingsSectionRules) {
            cell.accessoryView.hidden = YES;
            cell.accessoryView.userInteractionEnabled = NO;
        }
    }
    self.navigationItem.rightBarButtonItems = @[self.doneBarButton];
    self.navigationItem.leftBarButtonItem = nil;

    if (showToolbar) [self showBatchToolbarAnimated:animated];
    [self updateBatchButtonsState];
}

- (void)showBatchToolbarAnimated:(BOOL)animated {
    if (self.toolbarItems.count == 0) {
        UIBarButtonItem *flex1 = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
        UIBarButtonItem *flex2 = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
        self.toolbarItems = @[flex1, self.enableSelectedButton, self.disableSelectedButton,
                              self.deleteSelectedButton, self.setActionSelectedButton, flex2];
    }
    [self.navigationController setToolbarHidden:NO animated:animated];
}

#pragma mark - 两指拖动多选（与测试台一致）

- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    // 只允许从规则行开始两指拖选。
    return indexPath.section == FLEXingAppSettingsSectionRules &&
           indexPath.row < (NSInteger)self.rules.count;
}

- (void)tableView:(UITableView *)tableView
didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if (!self.tableView.isEditing) {
        // 手势过程中不显示工具栏、不做动画，避免表格 frame 变化导致漏选。
        [self enterSelectModeShowingToolbar:NO animated:NO];
    }
}

- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)tableView {
    // 手势结束后再显示底部操作栏。
    if (self.tableView.isEditing) [self showBatchToolbarAnimated:YES];
    [self updateBatchButtonsState];
}

- (void)exitSelectMode {
    [self.tableView setEditing:NO animated:YES];

    // 恢复可见规则行的开关与配色：就地重配，不 reloadRows（避免整行重建闪一下）。
    for (UITableViewCell *cell in self.tableView.visibleCells) {
        NSIndexPath *visibleIndexPath = [self.tableView indexPathForCell:cell];
        if (visibleIndexPath.section != FLEXingAppSettingsSectionRules) continue;
        if (visibleIndexPath.row >= (NSInteger)self.rules.count) continue;
        if (![cell isKindOfClass:FLEXingRuleDisplayCell.class]) continue;
        FLEXingRule *rule = self.rules[(NSUInteger)visibleIndexPath.row];
        [self configureRuleCell:(FLEXingRuleDisplayCell *)cell
                           rule:rule
                  versionReview:[self.versionReviewRuleIDs containsObject:rule.ruleUUID]
                        editing:NO];
    }

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                      target:self action:@selector(openTargetApp)],
        self.selectBarButton,
    ];
    [self.navigationController setToolbarHidden:YES animated:YES];
}

- (NSArray<FLEXingRule *> *)selectedRules {
    NSMutableArray<FLEXingRule *> *result = [NSMutableArray array];
    for (NSIndexPath *indexPath in self.tableView.indexPathsForSelectedRows ?: @[]) {
        if (indexPath.section != FLEXingAppSettingsSectionRules) continue;
        if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.rules.count) continue;
        [result addObject:self.rules[(NSUInteger)indexPath.row]];
    }
    return result;
}

- (void)updateBatchButtonsState {
    NSUInteger count = [self selectedRules].count;
    BOOL enabled = count > 0;
    self.enableSelectedButton.enabled = enabled;
    self.disableSelectedButton.enabled = enabled;
    self.deleteSelectedButton.enabled = enabled;
    self.setActionSelectedButton.enabled = enabled;

    // 按钮标题保持固定，不显示选中数量，避免工具栏文字过长/跳动。
    self.enableSelectedButton.title = @"启用";
    self.disableSelectedButton.title = @"停用";
    self.deleteSelectedButton.title = @"删除";
    self.setActionSelectedButton.title = @"设置";
}

- (void)setSelectedRulesEnabled:(BOOL)enabled {
    NSArray<FLEXingRule *> *targets = [self selectedRules];
    if (targets.count == 0) return;

    NSMutableArray<NSString *> *uuids = [NSMutableArray arrayWithCapacity:targets.count];
    for (FLEXingRule *rule in targets) {
        if (rule.ruleUUID.length > 0) [uuids addObject:rule.ruleUUID];
    }
    if (uuids.count == 0) return;

    // 批量启停：只按 UUID 改内存里的最新对象 + 合并落盘，不回写列表里的旧快照。
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    [store applyEnabled:enabled toRulesWithUUIDs:uuids];
    [store schedulePersistAfter:0.15];

    // 批量底色：浅绿=刚启用，浅红=刚停用；单条拨动会清掉对应标记。
    NSMutableSet<NSString *> *marks = enabled ? self.recentBatchEnabledRuleIDs
                                              : self.recentBatchDisabledRuleIDs;
    NSMutableSet<NSString *> *opposite = enabled ? self.recentBatchDisabledRuleIDs
                                                 : self.recentBatchEnabledRuleIDs;
    for (NSString *uuid in uuids) {
        [opposite removeObject:uuid];
        [marks addObject:uuid];
    }

    // 本地列表引用同步到 store 的最新对象（整页口径与 store 完全一致）。
    // 直接按 UUID 覆写 references，避免 store 重载后界面对象与内存对象不是同一份。
    [self _refreshFromStoreKeepingPresentation];

    // 退出批量态时只重配可见规则行，不做整表 reloadData，避免整页抖动。
    [self exitSelectMode];
}

- (void)enableSelectedRules  { [self setSelectedRulesEnabled:YES]; }
- (void)disableSelectedRules { [self setSelectedRulesEnabled:NO]; }

- (void)deleteSelectedRules {
    NSArray<FLEXingRule *> *targets = [self selectedRules];
    if (targets.count == 0) return;

    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"批量删除",
                       [NSString stringWithFormat:@"确认删除 %lu 条规则？此操作不可撤销。",
                        (unsigned long)targets.count],
                       @"删除", @"取消", YES, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        NSMutableArray<NSString *> *uuids = [NSMutableArray arrayWithCapacity:targets.count];
        for (FLEXingRule *rule in targets) {
            if (rule.ruleUUID.length > 0) [uuids addObject:rule.ruleUUID];
        }
        [[FLEXingRuleStore sharedStore] deleteLocalRulesWithUUIDs:uuids error:nil];
        [strongSelf exitSelectMode];
        [strongSelf reloadRules];
    });
}

/// 与测试台一致的批量动作列表。requiredLayer 表示该动作兼容的规则层级。
- (void)setActionForSelectedRules {
    NSArray<FLEXingRule *> *targets = [self selectedRules];
    if (targets.count == 0) return;

    NSArray<NSArray *> *options = @[
        @[@(FLEXingRuleActionHidden),              @"隐藏元素（自动回收空白）",     @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionAlphaZero),           @"透明并禁用交互",              @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionDisableInteraction),  @"禁用元素交互",               @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionRemoveFromSuperview), @"从父视图移除（高风险）",      @(FLEXingRuleLayerL2)],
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

        NSUInteger eligible = 0;
        for (FLEXingRule *rule in targets) if (rule.layer == requiredLayer) eligible++;
        NSString *fullTitle = eligible == targets.count
            ? title
            : [NSString stringWithFormat:@"%@ · 仅 %lu/%lu 条兼容", title,
               (unsigned long)eligible, (unsigned long)targets.count];

        [sheet addAction:[UIAlertAction actionWithTitle:fullTitle
                                                 style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction *a) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf applyBatchAction:newAction requiredLayer:requiredLayer toRules:targets];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.barButtonItem = self.setActionSelectedButton;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)applyBatchAction:(FLEXingRuleAction)newAction
           requiredLayer:(FLEXingRuleLayer)requiredLayer
                 toRules:(NSArray<FLEXingRule *> *)rules {
    NSMutableArray<FLEXingRule *> *changed = [NSMutableArray array];
    NSUInteger skipped = 0;
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    for (FLEXingRule *rule in rules) {
        // 改 store 里的最新对象，避免把期间的启停等修改回写回旧值。
        FLEXingRule *current = [store localRuleWithUUID:rule.ruleUUID];
        if (!current) continue;
        if (current.layer != requiredLayer) { skipped++; continue; }
        current.action = newAction;
        [changed addObject:current];
    }

    NSError *error = nil;
    if (changed.count > 0) {
        [store saveLocalRulesMerged:changed error:&error];
    }
    [self exitSelectMode];
    [self reloadRules];

    NSMutableString *message = [NSMutableString stringWithFormat:
        @"已将 %lu 条规则的动作改为「%@」。", (unsigned long)changed.count,
        FLEXingRuleActionDisplayName(newAction)];
    if (skipped > 0) {
        [message appendFormat:@"\n\n跳过 %lu 条：动作与规则层级不兼容。", (unsigned long)skipped];
    }
    if (error) [message appendFormat:@"\n\n保存失败：%@", error.localizedDescription];
    [self showAlertWithTitle:@"批量修改完成" message:message];
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionControl: return 1;
        case FLEXingAppSettingsSectionLaunch: {
            // 0 引擎 / 1 加载时机 / 2 备用跳过（开启即自动学习）/ 3 列表占位自愈
            return 4;
        }
        case FLEXingAppSettingsSectionRuleCleanup: return 1;
        case FLEXingAppSettingsSectionRules:   return MAX(self.rules.count, (NSUInteger)1);
        case FLEXingAppSettingsSectionNotes:   return 1;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionControl: return @"基本控制";
        case FLEXingAppSettingsSectionLaunch:  return @"Hook 与加载";
        case FLEXingAppSettingsSectionRuleCleanup: return @"规则清理";
        case FLEXingAppSettingsSectionRules: {
            if (self.rules.count == 0) return @"规则";
            if (self.versionReviewRuleIDs.count > 0) {
                return [NSString stringWithFormat:@"规则（本地 %lu 条 · 版本待复核 %lu 条）",
                        (unsigned long)self.rules.count,
                        (unsigned long)self.versionReviewRuleIDs.count];
            }
            return [NSString stringWithFormat:@"规则（本地 %lu 条）",
                    (unsigned long)self.rules.count];
        }
        case FLEXingAppSettingsSectionNotes:   return @"备注";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == FLEXingAppSettingsSectionLaunch) return nil;
    if (section == FLEXingAppSettingsSectionRules) {
        NSString *base = @"点击规则进入详情；左滑可删除或置顶（置顶规则排在列表最前）。开关直接启用或停用规则，所有规则都可以编辑、删除和置顶。"
                          "\n浅绿底 = 最近批量启用，浅红底 = 最近批量停用；单条拨开关后即恢复常规底色。";
        if (self.versionReviewRuleIDs.count > 0) {
            base = [base stringByAppendingString:@"\n「版本待复核」= 规则创建时的 App 版本与当前不同，仅提示复核，不会自动停用。"];
        }
        return base;
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    BOOL isNotes = indexPath.section == FLEXingAppSettingsSectionNotes;
    NSString *identifier = isNotes ? @"TextViewCell"
        : (indexPath.section == FLEXingAppSettingsSectionRules ? @"RuleCell" : @"SettingsCell");
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        if (indexPath.section == FLEXingAppSettingsSectionRules) {
            // 规则行：第一行名称 / 第二行目标（单行滚动）/ 第三行动作与命中。
            cell = [[FLEXingRuleDisplayCell alloc] initWithStyle:UITableViewCellStyleDefault
                                                 reuseIdentifier:identifier];
        } else {
            UITableViewCellStyle style = isNotes ? UITableViewCellStyleSubtitle : UITableViewCellStyleValue1;
            cell = [[UITableViewCell alloc] initWithStyle:style reuseIdentifier:identifier];
        }
    }

    // 规则行始终使用系统默认选中样式（与测试台一致）：普通点击有短暂高亮，
    // 编辑模式下显示勾选和多选高亮；其余行保持不可选中。
    BOOL selectableRuleRow = indexPath.section == FLEXingAppSettingsSectionRules &&
        self.rules.count > 0;
    cell.selectionStyle = selectableRuleRow
        ? UITableViewCellSelectionStyleDefault
        : UITableViewCellSelectionStyleNone;
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.textLabel.numberOfLines = 1;
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    cell.detailTextLabel.text = nil;
    cell.detailTextLabel.numberOfLines = 1;

    if (indexPath.section == FLEXingAppSettingsSectionControl) {
        cell.textLabel.text = @"FLEX 状态";
        cell.textLabel.textColor = self.stateControl.selectedSegmentIndex == 0
            ? UIColor.labelColor : [self stateAccentColor];
        cell.accessoryView = self.stateControl;
        return cell;
    }

    if (indexPath.section == FLEXingAppSettingsSectionLaunch) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Hook 引擎策略";
            cell.accessoryView = [self dropdownButtonWithTitle:FLEXingHookEngineShortName(self.cachedHookEngine)
                                                       actions:[self hookEngineActions]];
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"FLEX UI 加载时机";
            cell.accessoryView = [self dropdownButtonWithTitle:FLEXingExplorerLoadTriggerShortName(self.cachedLoadTrigger)
                                                       actions:[self loadTriggerActions]];
        } else if (indexPath.row == 2) {
            cell.textLabel.text = @"启动广告备用跳过";
            cell.detailTextLabel.text = self.cachedAdSkipOverride
                ? [NSString stringWithFormat:@"本 App：%@ · 自动学习",
                   self.cachedAdSkipOverride.boolValue ? @"开启" : @"关闭"]
                : [NSString stringWithFormat:@"默认：%@ · 自动学习",
                   self.cachedAdSkipEffectiveOn ? @"开启" : @"关闭"];
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            if (!self.adSkipFallbackSwitch) {
                self.adSkipFallbackSwitch = [[UISwitch alloc] init];
                [self.adSkipFallbackSwitch addTarget:self
                                              action:@selector(adSkipFallbackSwitchChanged:)
                                    forControlEvents:UIControlEventValueChanged];
            }
            self.adSkipFallbackSwitch.on = self.cachedAdSkipEffectiveOn;
            cell.accessoryView = self.adSkipFallbackSwitch;
        } else if (indexPath.row == 3) {
            cell.textLabel.text = @"列表占位自愈";
            cell.detailTextLabel.text = self.cachedHealOverride
                ? [NSString stringWithFormat:@"本 App：%@",
                   self.cachedHealOverride.boolValue ? @"开启" : @"关闭"]
                : [NSString stringWithFormat:@"默认：%@",
                   self.cachedHealEffectiveOn ? @"开启" : @"关闭"];
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            if (!self.placeholderHealSwitch) {
                self.placeholderHealSwitch = [[UISwitch alloc] init];
                [self.placeholderHealSwitch addTarget:self
                                               action:@selector(placeholderHealSwitchChanged:)
                                     forControlEvents:UIControlEventValueChanged];
            }
            self.placeholderHealSwitch.on = self.cachedHealEffectiveOn;
            cell.accessoryView = self.placeholderHealSwitch;
        }
        return cell;
    }

    if (indexPath.section == FLEXingAppSettingsSectionRuleCleanup) {
        [self configureRuleCleanupCell:cell];
        return cell;
    }

    if (indexPath.section == FLEXingAppSettingsSectionRules) {
        FLEXingRuleDisplayCell *ruleCell = (FLEXingRuleDisplayCell *)cell;
        if (self.rules.count == 0) {
            ruleCell.nameLabel.text = @"暂无规则";
            ruleCell.nameLabel.textColor = UIColor.secondaryLabelColor;
            [ruleCell setTargetText:nil];
            ruleCell.actionLabel.text = @"在目标 App 内选取元素后会自动同步到这里";
            return cell;
        }
        FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];
        [self configureRuleCell:ruleCell
                           rule:rule
                  versionReview:[self.versionReviewRuleIDs containsObject:rule.ruleUUID]
                        editing:tableView.isEditing];
        return cell;
    }

    for (UIView *subview in cell.contentView.subviews) {
        [subview removeFromSuperview];
    }

    self.adjustmentsTextView.frame = CGRectInset(cell.contentView.bounds, 12.0, 8.0);
    self.adjustmentsTextView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [cell.contentView addSubview:self.adjustmentsTextView];
    return cell;
}

/// 统一配置一行规则（cellForRow 与拨开关后的就地刷新共用）。
/// 拨开关时只重配这一行、不做整表 reloadData：后者会重建所有 cell，
/// 第二行跑马灯动画和滚动位置一起重来，表现为整页抖动。
- (void)configureRuleCell:(FLEXingRuleDisplayCell *)ruleCell
                     rule:(FLEXingRule *)rule
            versionReview:(BOOL)versionReview
                  editing:(BOOL)editing {
    NSString *layerTag = rule.layer == FLEXingRuleLayerL1 ? @"L1" :
                         rule.layer == FLEXingRuleLayerL2 ? @"L2" : @"L3";
    NSString *className = rule.className ?: @"?";
    // 有具体 selector 时显示「类名.selector」；没有则退回类名。
    NSString *target = (rule.layer == FLEXingRuleLayerL1 && rule.selector.length > 0)
        ? [NSString stringWithFormat:@"%@.%@", className, rule.selector]
        : className;
    NSString *baseName = rule.name.length > 0 ? rule.name :
        [NSString stringWithFormat:@"[%@] %@", layerTag, target];
    // 第一行名称；第二行值类型 + 具体 selector（超长自动滚动）；第三行动作与命中。
    ruleCell.nameLabel.text = baseName;

    NSString *status = FLEXingRuleInstallStatusDisplayText(rule.installStatus, rule.enabled);
    FLEXingRuleValueType displayType = rule.valueType == FLEXingRuleValueTypeVoid && rule.typeEncoding.length > 0
        ? FLEXingRuleValueTypeForTypeEncoding(rule.typeEncoding) : rule.valueType;
    NSString *secondLine = [NSString stringWithFormat:@"%@ · %@",
                            FLEXingRuleValueTypeShortName(displayType), target];
    NSMutableArray<NSString *> *thirdParts = [NSMutableArray array];
    // 版本待复核放最前：规则腐烂时最重要的信息不能被长尾裁掉。
    if (versionReview) [thirdParts addObject:@"版本待复核"];
    if (rule.pinned) [thirdParts addObject:@"置顶"];
    [thirdParts addObject:FLEXingRuleActionDisplayName(rule.action)];
    if (rule.enabled && rule.hitCount >= 0) {
        NSString *hitText = rule.hitCount > 0
            ? [NSString stringWithFormat:@"命中 %ld 次 · %@",
               (long)rule.hitCount, [FLEXingHitStats ageTextForLastHit:rule.lastHitTime]]
            : @"本次未命中";
        [thirdParts addObject:hitText];
    }
    // P3a：1 条显示摘要（「isAd 为真」），多条显示「N 个条件（全部满足）：…」
    NSString *conditionsText = rule.conditionsSummaryText;
    if (conditionsText.length > 0) {
        [thirdParts addObject:[NSString stringWithFormat:@"条件 %@", conditionsText]];
    }
    [thirdParts addObject:layerTag];
    if (status.length > 0) [thirdParts addObject:status];
    [ruleCell setTargetText:secondLine];
    ruleCell.actionLabel.text = [thirdParts componentsJoinedByString:@" · "];
    ruleCell.actionLabel.textColor = versionReview
        ? UIColor.systemOrangeColor : UIColor.secondaryLabelColor;

    // 颜色：置顶=橙色；其余按装载状态着色。
    ruleCell.nameLabel.textColor = UIColor.labelColor;
    if (rule.pinned && rule.enabled) {
        ruleCell.nameLabel.textColor = UIColor.systemOrangeColor;
    } else if ([rule.installStatus hasPrefix:@"installed"]) {   // installed / installedForward
        ruleCell.nameLabel.textColor = UIColor.labelColor;
    } else if (!rule.enabled) {
        ruleCell.nameLabel.textColor = UIColor.secondaryLabelColor;
    } else if ([status containsString:@"不支持"] || [status containsString:@"失败"] ||
               [status containsString:@"不一致"] || [status containsString:@"不存在"] ||
               [status containsString:@"自动停用"]) {
        ruleCell.nameLabel.textColor = UIColor.systemRedColor;
    } else if ([rule.installStatus isEqualToString:@"classNotFound"] ||
               [rule.installStatus isEqualToString:@"queued"]) {
        // 借鉴 appfix 三态：绿 已装上 / 橙 等待（类未加载、等页面出现）/ 红 装不上
        ruleCell.nameLabel.textColor = UIColor.systemOrangeColor;
    }

    // 底色标识：最近批量启用=浅绿；最近批量停用=浅红；置顶=浅橙；其余用默认分组底色。
    // 单条开关拨动会清掉该条批量标记，所以只有批量操作过的行才会出现这两层浅色。
    if ([self.recentBatchEnabledRuleIDs containsObject:rule.ruleUUID]) {
        ruleCell.backgroundColor = [UIColor.systemGreenColor colorWithAlphaComponent:0.15];
    } else if ([self.recentBatchDisabledRuleIDs containsObject:rule.ruleUUID]) {
        ruleCell.backgroundColor = [UIColor.systemRedColor colorWithAlphaComponent:0.12];
    } else if (rule.pinned) {
        ruleCell.backgroundColor = [UIColor.systemOrangeColor colorWithAlphaComponent:0.12];
    } else {
        ruleCell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    }

    if (editing) {
        // 多选模式下隐藏开关，让系统勾选框正常显示。
        ruleCell.accessoryView = nil;
        return;
    }
    FLEXingAppRuleSwitch *toggle =
        [ruleCell.accessoryView isKindOfClass:FLEXingAppRuleSwitch.class]
            ? (FLEXingAppRuleSwitch *)ruleCell.accessoryView
            : [[FLEXingAppRuleSwitch alloc] init];
    [toggle removeTarget:self action:@selector(ruleSwitchChanged:)
        forControlEvents:UIControlEventValueChanged];
    toggle.ruleUUID = rule.ruleUUID;
    toggle.on = rule.enabled;
    // 批量态曾把开关隐藏/禁用，退出后要恢复可交互。
    toggle.hidden = NO;
    toggle.userInteractionEnabled = YES;
    [toggle addTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    ruleCell.accessoryView = toggle;
}

/// 规则行都允许左滑（删除 / 置顶）。
/// 多选编辑通过 editingStyle=None + willSelectRow 排除非规则行。
- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == FLEXingAppSettingsSectionRules &&
           indexPath.row < (NSInteger)self.rules.count;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView
           editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != FLEXingAppSettingsSectionRules ||
        indexPath.row >= (NSInteger)self.rules.count) {
        return UITableViewCellEditingStyleNone;
    }
    return UITableViewCellEditingStyleDelete;
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (!tableView.isEditing) return indexPath;
    // 多选编辑时非规则行不可勾选（批量启用/停用/删除只作用于规则）。
    if (indexPath.section == FLEXingAppSettingsSectionRules &&
        indexPath.row >= (NSInteger)self.rules.count) {
        return nil;
    }
    return indexPath;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == FLEXingAppSettingsSectionRules &&
           indexPath.row < (NSInteger)self.rules.count;
}

- (void)openRuleCleanupPage {
    if (self.rules.count == 0) {
        [self showAlertWithTitle:@"暂无可清理的规则"
                         message:@"当前 App 还没有本地规则。"];
        return;
    }
    if (self.hitStatsByBundle == nil) {
        [self loadHitStatsIfNeeded];
        [self showAlertWithTitle:@"正在读取安装状态"
                         message:@"需要先读取目标 App 上报的装载状态，请稍候再点一次。"];
        return;
    }
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    NSString *appName = self.applicationInfo[FLEXingAppNameKey] ?: self.title;
    FLEXingRuleCleanupViewController *cleanup =
        [[FLEXingRuleCleanupViewController alloc] initWithBundleID:bundleID
                                                           appName:appName
                                                             rules:self.rules];
    [self.navigationController pushViewController:cleanup animated:YES];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) {
        [self updateBatchButtonsState];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == FLEXingAppSettingsSectionRuleCleanup) {
        [self openRuleCleanupPage];
        return;
    }
    if (indexPath.section == FLEXingAppSettingsSectionLaunch && indexPath.row == 2) {
        [self showAlertWithTitle:@"启动广告备用跳过"
                         message:@"本 App 开关，没有全局总开关。\n\n开启后，冷启动 10 秒内跳过文字一出现就即时拦截，另有每 0.3 秒一次的兜底扫描；同时默认自动学习跳过按钮位置：\n· 位置几乎不变：记忆与识别交替（连续 3 次记忆后走 1 次识别核对）；\n· 位置隔几次变一次：按历史找 2~4 的周期并预测下一个位置；\n· 找不到规律：只用识别，不按记忆盲点。\n\n关闭开关会自动清除本 App 已学习的位置。不落盘为常驻规则。"];
        return;
    }
    if (indexPath.section == FLEXingAppSettingsSectionLaunch && indexPath.row == 3) {
        [self showAlertWithTitle:@"列表占位自愈"
                         message:@"本 App 开关，没有全局总开关，未设置时默认开启。开启后，广告被隐藏后剩下的空白行会自动按「整行确实什么都看不到」识别并在尺寸层收掉（表格自适应行高 / 列表 self-sizing / IGListKit 都适用），内容一出现即自动还原。\n\n关闭后只隐藏广告本身，不再回收它占用的空白。"];
        return;
    }
    if (indexPath.section != FLEXingAppSettingsSectionRules || self.rules.count == 0) return;

    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];
    FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
        initWithRule:rule bundleID:bundleID isNew:NO];
    __weak typeof(self) weakSelf = self;
    detail.onSaved = ^(FLEXingRule *savedRule) {
        [weakSelf reloadRules];
    };
    [self.navigationController pushViewController:detail animated:YES];
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) [self updateBatchButtonsState];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) return [UISwipeActionsConfiguration configurationWithActions:@[]];
    if (indexPath.section != FLEXingAppSettingsSectionRules || self.rules.count == 0 ||
        indexPath.row >= (NSInteger)self.rules.count) {
        return nil;
    }

    FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];

    UIContextualAction *deleteAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^done)(BOOL)) {
        [[FLEXingRuleStore sharedStore] deleteLocalRuleWithUUID:rule.ruleUUID error:nil];
        [self reloadRules];
        done(YES);
    }];

    UIContextualAction *pinAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:(rule.pinned ? @"取消置顶" : @"置顶")
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^done)(BOOL)) {
        FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
        FLEXingRule *current = [store localRuleWithUUID:rule.ruleUUID] ?: rule;
        current.pinned = !current.pinned;
        [store saveLocalRule:current error:nil];
        [self reloadRules];
        done(YES);
    }];
    pinAction.backgroundColor = UIColor.systemOrangeColor;

    return [UISwipeActionsConfiguration configurationWithActions:@[deleteAction, pinAction]];
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete ||
        indexPath.section != FLEXingAppSettingsSectionRules ||
        indexPath.row >= (NSInteger)self.rules.count) {
        return;
    }
    FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];
    [[FLEXingRuleStore sharedStore] deleteLocalRuleWithUUID:rule.ruleUUID error:nil];
    [self reloadRules];
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == FLEXingAppSettingsSectionNotes) {
        return 180.0;
    }
    if (indexPath.section == FLEXingAppSettingsSectionRules) {
        // 固定行高：避免长规则列表在滚动时反复做自适应布局（卡顿的主要来源）。
        return self.ruleRowHeight > 0 ? self.ruleRowHeight : 72.0;
    }
    return 44.0;
}

@end
