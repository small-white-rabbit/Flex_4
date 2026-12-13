//
//  FLEXingAppSettingsViewController.m
//  FLEXingManager
//

#import "FLEXingAppSettingsViewController.h"
#import <UIKit/UIKit.h>
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "FLEXingAdFamilyMemoryViewController.h"
#import "../Shared/FLEXingAdMemory.h"
#import "../Patches/FLEXingRuleEditorController.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Patches/FLEXingHitStats.h"

static NSString * const FLEXingAppNameKey = @"name";
static NSString * const FLEXingAppBundleIDKey = @"bundleIdentifier";

// 分区顺序：基本控制 → Hook/加载 → 规则 → 备注。
// Hook 引擎与加载时机决定规则如何生效，所以放在规则列表上方。
typedef NS_ENUM(NSInteger, FLEXingAppSettingsSection) {
    FLEXingAppSettingsSectionControl = 0,
    FLEXingAppSettingsSectionLaunch,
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
/// self.rules 中本地规则的数量（前 localRuleCount 行是本地，后面是订阅）。
@property (nonatomic, assign) NSUInteger localRuleCount;
@property (nonatomic, strong) UISwitch *adSkipFallbackSwitch;
@property (nonatomic, strong) UISwitch *placeholderHealSwitch;
/// L1 消息转发兜底（按 App，默认关闭）
@property (nonatomic, strong) UISwitch *forwardFallbackSwitch;
/// 学习坐标摘要在进入页面时算一次：读取会扫全部 App 数据容器，不能放在 cellForRow 里
/// 让每次滚动都重扫。清除后主动重算。
@property (nonatomic, copy) NSString *adSkipLearnedSummary;
// 批量选择
@property (nonatomic, strong) UIBarButtonItem *selectBarButton;
@property (nonatomic, strong) UIBarButtonItem *doneBarButton;
@property (nonatomic, strong) UIBarButtonItem *enableSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *disableSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *deleteSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *setActionSelectedButton;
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
    // 每次进入页面重读：目标 App 刚成功跳过后回到独立 App 应立刻显示「已学习」。
    // 首次进入时 cellForRow 会直接读这个属性，不必 reload；之后返回本页才刷新那一行，
    // 避免 tableView 尚未 reloadData 时 reloadRows 抛异常。
    BOOL hadSummary = self.adSkipLearnedSummary.length > 0;
    self.adSkipLearnedSummary = FLEXingAdSkipLearnedPointSummary(bundleIdentifier);
    if (hadSummary && self.isViewLoaded) {
        [self.tableView reloadRowsAtIndexPaths:
            @[[NSIndexPath indexPathForRow:3 inSection:FLEXingAppSettingsSectionLaunch]]
                              withRowAnimation:UITableViewRowAnimationNone];
    }

    // 从规则详情返回，或在目标 App 里新建规则后进入本页：先导入再刷新。
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    if ([FLEXingRuleStore importRulesFromApplicationContainers] == 0) {
        [store reloadFromDisk];
    }
    [self reloadRules];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.tableView.isEditing) [self exitSelectMode];
    [self saveCurrentSettings];
}

- (void)rulesDidSync:(NSNotification *)notification {
    [self reloadRules];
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

- (void)adSkipFallbackSwitchChanged:(UISwitch *)sender {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleID.length == 0) return;
    FLEXingSaveAdSkipFallbackOverride(bundleID, sender.isOn);
}

- (void)placeholderHealSwitchChanged:(UISwitch *)sender {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleID.length == 0) return;
    FLEXingSavePlaceholderHealOverride(bundleID, sender.isOn);
}

- (void)forwardFallbackSwitchChanged:(UISwitch *)sender {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleID.length == 0) return;
    if (!sender.isOn) {
        FLEXingSaveForwardFallbackEnabled(bundleID, NO);
        return;
    }
    // 打开前确认一次：这是改 Hook 引擎调用链的实验功能
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"开启消息转发兜底？"
        message:@"普通 Hook 装不上的方法（超过 2 个参数、指针 / 结构体参数、指针 / 结构体返回，以及普通 Hook 拼不出的改参数 / 条件组合）会改走消息转发，"
                @"支持「跳过」「改返回值」「调用后覆盖」「改参数」，可带条件拦截。\n\n"
                @"· 只接管这个 App 自己的类，系统类不接管\n"
                @"· 比普通 Hook 慢，调用过于频繁或连续出错会自动停用\n"
                @"· 建议先在目标 App 的 FLEX 菜单里跑「FlexPatch — 转发引擎自检」，全部通过再开\n\n"
                @"开启后重启目标 App 生效。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        [sender setOn:NO animated:YES];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"开启" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        FLEXingSaveForwardFallbackEnabled(bundleID, YES);
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmClearLearnedPoint {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleID.length == 0) return;
    NSString *message = [NSString stringWithFormat:
        @"%@\n\n%@\n\n清除后本 App 的旧坐标立即失效，下次冷启动重新走识别并自动记录新位置。识别成功会自动校准，通常无需手动清除。",
        FLEXingAdSkipLearnedPointSummary(bundleID),
        FLEXingAdSkipLearnedPointDiagnostics(bundleID)];
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"清除本 App 跳过位置", message, @"清除", @"取消", YES, ^{
        BOOL ok = FLEXingClearAdSkipLearnedPoint(bundleID);
        weakSelf.adSkipLearnedSummary = FLEXingAdSkipLearnedPointSummary(bundleID);
        [weakSelf.tableView reloadRowsAtIndexPaths:
            @[[NSIndexPath indexPathForRow:3 inSection:FLEXingAppSettingsSectionLaunch]]
                                  withRowAnimation:UITableViewRowAnimationNone];
        [weakSelf showAlertWithTitle:ok ? @"已清除" : @"清除失败"
                             message:ok ? @"请从后台彻底退出本 App，重新冷启动后会自动重新识别并记录。"
                                        : @"写入共享配置失败，请检查偏好设置目录权限后重试。"];
    });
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
    FLEXingHookEngine current = FLEXingGetHookEngine(bundleID);
    NSMutableArray<UIAction *> *actions = [NSMutableArray array];
    for (NSInteger index = 0; index <= 2; index++) {
        FLEXingHookEngine engine = (FLEXingHookEngine)index;
        UIAction *action = [UIAction actionWithTitle:FLEXingHookEngineName(engine)
                                               image:nil
                                          identifier:nil
                                             handler:^(UIAction *selected) {
            FLEXingSaveHookEngine(bundleID, engine);
            [self.tableView reloadData];
        }];
        if (current == engine) action.state = UIMenuElementStateOn;
        [actions addObject:action];
    }
    return actions;
}

- (NSArray<UIAction *> *)loadTriggerActions {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    FLEXingExplorerLoadTrigger current = FLEXingGetExplorerLoadTrigger(bundleID);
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
    // 展示口径 = 本地 + 订阅（含停用/被覆盖项），每条带来源与冲突标记。
    NSArray<FLEXingRule *> *displayed = [[FLEXingRuleStore sharedStore] displayRulesForBundle:bundleID];

    NSMutableArray<FLEXingRule *> *localRules = [NSMutableArray array];
    NSMutableArray<FLEXingRule *> *subscribedRules = [NSMutableArray array];
    for (FLEXingRule *rule in displayed) {
        if (rule.source == FLEXingRuleSourceSubscribed) [subscribedRules addObject:rule];
        else [localRules addObject:rule];
    }
    self.localRuleCount = localRules.count;

    // 与管理页保持一致：置顶的本地规则整体移到最前面，其余保持原顺序；
    // 订阅规则固定排在本地之后，保持订阅源优先级顺序。
    NSMutableArray<FLEXingRule *> *ordered = [NSMutableArray arrayWithCapacity:displayed.count];
    for (FLEXingRule *rule in localRules) if (rule.pinned) [ordered addObject:rule];
    for (FLEXingRule *rule in localRules) if (!rule.pinned) [ordered addObject:rule];
    [ordered addObjectsFromArray:subscribedRules];
    self.rules = ordered;

    NSDictionary<NSString *, NSDictionary<NSString *, id> *> *stats =
        [FLEXingHitStats loadStatsForBundle:bundleID];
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

    [self.tableView reloadData];
    if (self.tableView.isEditing) {
        if (self.localRuleCount == 0) {
            [self exitSelectMode];
        } else {
            [self updateBatchButtonsState];
        }
    }
}

- (FLEXingRule *)ruleForUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    for (FLEXingRule *rule in self.rules) {
        if ([rule.ruleUUID isEqualToString:uuid]) return rule;
    }
    return nil;
}

/// 订阅规则是只读缓存：启停 / 编辑前先复制成本地规则接管，原订阅规则变为被覆盖。
- (FLEXingRule *)promoteSubscribedRuleToLocal:(FLEXingRule *)rule {
    if (!rule || rule.source != FLEXingRuleSourceSubscribed) return rule;

    FLEXingRule *copy = [rule copy];
    copy.ruleUUID = [[NSUUID UUID] UUIDString];
    copy.source = FLEXingRuleSourceLocal;
    copy.subscriptionUUID = nil;
    copy.pinned = NO;
    copy.displayOriginLabel = nil;
    copy.displayConflictNote = nil;
    copy.displayShadowed = NO;
    return copy;
}

- (void)ruleSwitchChanged:(FLEXingAppRuleSwitch *)sender {
    FLEXingRule *rule = [self ruleForUUID:sender.ruleUUID];
    if (!rule) return;
    FLEXingRule *target = [self promoteSubscribedRuleToLocal:rule];
    target.enabled = sender.isOn;
    [[FLEXingRuleStore sharedStore] saveLocalRule:target error:nil];
    // 启停会改变「本地覆盖订阅」的关系，重载一次让来源/冲突标记保持准确。
    [self reloadRules];
}

#pragma mark - 批量选择

- (void)enterSelectMode {
    [self enterSelectModeShowingToolbar:YES animated:YES];
}

/// showToolbar=NO 用于两指拖动自动进入：手势进行中不要改变表格 frame，
/// 否则行会跟着位移，表现为划过的行漏选或状态错乱。
- (void)enterSelectModeShowingToolbar:(BOOL)showToolbar animated:(BOOL)animated {
    if (self.localRuleCount == 0) {
        [self showAlertWithTitle:@"暂无可批量操作的规则"
                         message:@"订阅规则需要先「转为本地」才能批量操作。"];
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
    // 只允许从「本地规则」行开始两指拖选；订阅规则不能批量删除/改动作。
    return indexPath.section == FLEXingAppSettingsSectionRules &&
           indexPath.row < (NSInteger)self.localRuleCount;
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

    // 恢复可见规则行的开关；屏幕外的行会在复用/下次刷新时自动带上。
    NSMutableArray<NSIndexPath *> *rulePaths = [NSMutableArray array];
    for (UITableViewCell *cell in self.tableView.visibleCells) {
        NSIndexPath *visibleIndexPath = [self.tableView indexPathForCell:cell];
        if (visibleIndexPath.section == FLEXingAppSettingsSectionRules &&
            visibleIndexPath.row < (NSInteger)self.rules.count) {
            [rulePaths addObject:visibleIndexPath];
        }
    }
    if (rulePaths.count > 0) {
        [self.tableView reloadRowsAtIndexPaths:rulePaths
                              withRowAnimation:UITableViewRowAnimationNone];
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
        if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.localRuleCount) continue;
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

    for (FLEXingRule *rule in targets) rule.enabled = enabled;
    NSError *error = nil;
    [[FLEXingRuleStore sharedStore] saveLocalRulesMerged:targets error:&error];

    [self exitSelectMode];
    [self reloadRules];
    if (error) {
        [self showAlertWithTitle:@"保存失败" message:error.localizedDescription ?: @"规则文件写入失败。"];
    }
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
    for (FLEXingRule *rule in rules) {
        if (rule.layer != requiredLayer) { skipped++; continue; }
        rule.action = newAction;
        [changed addObject:rule];
    }

    NSError *error = nil;
    if (changed.count > 0) {
        [[FLEXingRuleStore sharedStore] saveLocalRulesMerged:changed error:&error];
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
    return 4;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionControl: return 1;
        case FLEXingAppSettingsSectionLaunch: {
            // 0 引擎 / 1 加载时机 / 2 备用跳过 / 3 清除跳过位置 / 4 列表占位自愈
            // 5 广告类族记忆（自学习结果 + 撤销入口）/ 6 消息转发兜底
            return 7;
        }
        case FLEXingAppSettingsSectionRules:   return MAX(self.rules.count, (NSUInteger)1);
        case FLEXingAppSettingsSectionNotes:   return 1;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionControl: return @"基本控制";
        case FLEXingAppSettingsSectionLaunch:  return @"Hook 与加载";
        case FLEXingAppSettingsSectionRules: {
            if (self.rules.count == 0) return @"规则";
            NSUInteger subscribed = self.rules.count - self.localRuleCount;
            return [NSString stringWithFormat:@"规则（本地 %lu · 订阅 %lu）",
                    (unsigned long)self.localRuleCount, (unsigned long)subscribed];
        }
        case FLEXingAppSettingsSectionNotes:   return @"备注";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == FLEXingAppSettingsSectionControl) {
        return @"关闭：不加载 FLEX 面板；开启：面板随 App 加载，三指长按屏幕约 0.5 秒呼出；自动打开：进入 App 即自动显示面板。\n\n无论 FLEX 状态如何，已启用的去广告规则都会继续生效。";
    }
    if (section == FLEXingAppSettingsSectionLaunch) {
        return @"备用跳过默认跟随「设置 → 启动广告备用跳过」总开关；在此按 App 单独覆盖。开启后，冷启动 10 秒内跳过文字一出现就即时拦截，另有每 0.3 秒一次的兜底扫描；确认跳过后会记住按钮坐标，下次启动在广告刚出现时按记忆抢跑点击一次，识别通道仍全程兜底，成功后自动校准。下方「清除本 App 跳过位置」用于按钮位置彻底变动时重置。不落盘为常驻规则。";
    }
    if (section == FLEXingAppSettingsSectionRules) {
        return @"点击规则进入详情；左滑本地规则可删除或置顶（置顶规则排在列表最前）。浅蓝底为订阅规则：开关或编辑会先复制成本地规则并接管，原订阅行标注「未生效」；冲突时本地优先，订阅之间按订阅源列表顺序取第一条，其余灰显。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    BOOL isNotes = indexPath.section == FLEXingAppSettingsSectionNotes;
    NSString *identifier = isNotes ? @"TextViewCell"
        : (indexPath.section == FLEXingAppSettingsSectionRules ? @"RuleCell" : @"SettingsCell");
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        UITableViewCellStyle style = isNotes || indexPath.section == FLEXingAppSettingsSectionRules
            ? UITableViewCellStyleSubtitle : UITableViewCellStyleValue1;
        cell = [[UITableViewCell alloc] initWithStyle:style reuseIdentifier:identifier];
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
        NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Hook 引擎策略";
            cell.accessoryView = [self dropdownButtonWithTitle:FLEXingHookEngineShortName(FLEXingGetHookEngine(bundleID))
                                                       actions:[self hookEngineActions]];
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"FLEX UI 加载时机";
            cell.accessoryView = [self dropdownButtonWithTitle:FLEXingExplorerLoadTriggerShortName(FLEXingGetExplorerLoadTrigger(bundleID))
                                                       actions:[self loadTriggerActions]];
        } else if (indexPath.row == 2) {
            NSNumber *override = FLEXingGetAdSkipFallbackOverride(bundleID);
            cell.textLabel.text = @"启动广告备用跳过";
            cell.detailTextLabel.text = override
                ? [NSString stringWithFormat:@"本 App 覆盖：%@（点开关切换；跟随全局可在探索页里选）",
                   override.boolValue ? @"开启" : @"关闭"]
                : [NSString stringWithFormat:@"跟随全局默认：%@",
                   FLEXingGetAdSkipFallbackEnabled() ? @"开启" : @"关闭"];
            cell.detailTextLabel.numberOfLines = 2;
            if (!self.adSkipFallbackSwitch) {
                self.adSkipFallbackSwitch = [[UISwitch alloc] init];
                [self.adSkipFallbackSwitch addTarget:self
                                              action:@selector(adSkipFallbackSwitchChanged:)
                                    forControlEvents:UIControlEventValueChanged];
            }
            self.adSkipFallbackSwitch.on = FLEXingIsAdSkipFallbackEnabledForBundle(bundleID);
            cell.accessoryView = self.adSkipFallbackSwitch;
        } else if (indexPath.row == 3) {
            cell.textLabel.text = @"清除本 App 跳过位置";
            cell.detailTextLabel.text = self.adSkipLearnedSummary
                ?: FLEXingAdSkipLearnedPointSummary(bundleID);
            cell.detailTextLabel.numberOfLines = 2;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 4) {
            NSNumber *healOverride = FLEXingGetPlaceholderHealOverride(bundleID);
            cell.textLabel.text = @"列表占位自愈";
            cell.detailTextLabel.text = healOverride
                ? [NSString stringWithFormat:@"本 App 覆盖：%@（广告藏起来后的空白行自动在尺寸层收掉）",
                   healOverride.boolValue ? @"开启" : @"关闭"]
                : [NSString stringWithFormat:@"跟随全局默认：%@（自动收掉「整行什么都看不到却仍占高度」的空白）",
                   FLEXingGetPlaceholderHealEnabled() ? @"开启" : @"关闭"];
            cell.detailTextLabel.numberOfLines = 2;
            if (!self.placeholderHealSwitch) {
                self.placeholderHealSwitch = [[UISwitch alloc] init];
                [self.placeholderHealSwitch addTarget:self
                                               action:@selector(placeholderHealSwitchChanged:)
                                     forControlEvents:UIControlEventValueChanged];
            }
            self.placeholderHealSwitch.on = FLEXingIsPlaceholderHealEnabledForBundle(bundleID);
            cell.accessoryView = self.placeholderHealSwitch;
        } else if (indexPath.row == 5) {
            cell.textLabel.text = @"广告类族记忆";
            cell.detailTextLabel.text = FLEXingAdMemorySummary(bundleID);
            cell.detailTextLabel.numberOfLines = 2;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 6) {
            BOOL forwardOn = FLEXingIsForwardFallbackEnabledForBundle(bundleID);
            cell.textLabel.text = @"消息转发兜底（实验）";
            cell.detailTextLabel.text = forwardOn
                ? @"已开启：普通 Hook 装不上的规则改走消息转发（跳过 / 改返回值 / 调用后覆盖 / 改参数，可带条件，较慢）。重启目标 App 生效"
                : @"默认关闭。开启后，超过 2 个参数 / 指针 / 结构体签名的方法也能装规则";
            cell.detailTextLabel.numberOfLines = 2;
            if (!self.forwardFallbackSwitch) {
                self.forwardFallbackSwitch = [[UISwitch alloc] init];
                [self.forwardFallbackSwitch addTarget:self
                                               action:@selector(forwardFallbackSwitchChanged:)
                                     forControlEvents:UIControlEventValueChanged];
            }
            self.forwardFallbackSwitch.on = forwardOn;
            cell.accessoryView = self.forwardFallbackSwitch;
        }
        return cell;
    }

    if (indexPath.section == FLEXingAppSettingsSectionRules) {
        if (self.rules.count == 0) {
            cell.textLabel.text = @"暂无规则";
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
            cell.detailTextLabel.text = @"在目标 App 内选取元素后会自动同步到这里";
            cell.detailTextLabel.numberOfLines = 2;
            return cell;
        }

        FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];
        BOOL isSubscribed = rule.source == FLEXingRuleSourceSubscribed;
        NSString *layerTag = rule.layer == FLEXingRuleLayerL1 ? @"L1" :
                             rule.layer == FLEXingRuleLayerL2 ? @"L2" : @"L3";
        NSString *baseName = rule.name.length > 0 ? rule.name :
            [NSString stringWithFormat:@"[%@] %@", layerTag, rule.selector ?: rule.className ?: @"未命名"];
        if (isSubscribed && rule.displayShadowed) {
            baseName = [NSString stringWithFormat:@"%@（未生效）", baseName];
        }
        cell.textLabel.text = [NSString stringWithFormat:@"(%@)%@",
                               FLEXingRuleValueTypeShortName(rule.valueType), baseName];

        NSString *status = FLEXingRuleInstallStatusDisplayText(rule.installStatus, rule.enabled);
        NSMutableArray<NSString *> *detailParts = [NSMutableArray array];
        // 来源与冲突说明放最前：一眼看出这条规则属于谁、是否真生效。
        if (isSubscribed) {
            [detailParts addObject:rule.displayOriginLabel ?: @"订阅规则"];
            if (rule.displayConflictNote.length > 0) [detailParts addObject:rule.displayConflictNote];
        } else if (rule.displayConflictNote.length > 0) {
            [detailParts addObject:rule.displayConflictNote];
        }
        // 命中统计紧随来源说明：单行副标题很长时也不会被截断。
        if (rule.enabled && rule.hitCount >= 0) {
            NSString *hitText = rule.hitCount > 0
                ? [NSString stringWithFormat:@"命中 %ld 次 · %@",
                   (long)rule.hitCount, [FLEXingHitStats ageTextForLastHit:rule.lastHitTime]]
                : @"本次未命中";
            [detailParts addObject:hitText];
        }
        [detailParts addObject:layerTag];
        [detailParts addObject:status];
        // P3a：1 条显示摘要（「isAd 为真」），多条显示「N 个条件（全部满足）：…」
        NSString *conditionsText = rule.conditionsSummaryText;
        if (conditionsText.length > 0) {
            [detailParts addObject:[NSString stringWithFormat:@"条件 %@", conditionsText]];
        }
        if (rule.pinned && !isSubscribed) [detailParts insertObject:@"置顶" atIndex:0];
        cell.detailTextLabel.text = [detailParts componentsJoinedByString:@" · "];
        cell.detailTextLabel.numberOfLines = 2;

        // 颜色：未生效=灰；本地置顶=橙色；订阅有效=蓝色；其余按装载状态着色。
        if (rule.displayShadowed) {
            cell.textLabel.textColor = UIColor.tertiaryLabelColor;
        } else if (rule.pinned && rule.enabled && !isSubscribed) {
            cell.textLabel.textColor = UIColor.systemOrangeColor;
        } else if (isSubscribed) {
            cell.textLabel.textColor = rule.enabled ? UIColor.systemBlueColor : UIColor.tertiaryLabelColor;
        } else if ([rule.installStatus hasPrefix:@"installed"]) {   // installed / installedForward
            cell.textLabel.textColor = UIColor.labelColor;
        } else if (!rule.enabled) {
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
        } else if ([status containsString:@"不支持"] || [status containsString:@"失败"] ||
                   [status containsString:@"不一致"] || [status containsString:@"不存在"] ||
                   [status containsString:@"自动停用"]) {
            cell.textLabel.textColor = UIColor.systemRedColor;
        } else if ([rule.installStatus isEqualToString:@"classNotFound"] ||
                   [rule.installStatus isEqualToString:@"queued"]) {
            // 借鉴 appfix 三态：绿 已装上 / 橙 等待（类未加载、等页面出现）/ 红 装不上
            cell.textLabel.textColor = UIColor.systemOrangeColor;
        }
        // 底色标识来源：置顶=浅橙；订阅有效=浅蓝；订阅未生效=浅灰。
        if (isSubscribed) {
            cell.backgroundColor = rule.displayShadowed
                ? [UIColor.systemGrayColor colorWithAlphaComponent:0.12]
                : [UIColor.systemBlueColor colorWithAlphaComponent:0.08];
        } else {
            cell.backgroundColor = rule.pinned
                ? [UIColor.systemOrangeColor colorWithAlphaComponent:0.12]
                : UIColor.secondarySystemGroupedBackgroundColor;
        }

        if (tableView.isEditing) {
            // 多选模式下隐藏开关，让系统勾选框正常显示。
            cell.accessoryView = nil;
            return cell;
        }
        FLEXingAppRuleSwitch *toggle = [[FLEXingAppRuleSwitch alloc] init];
        toggle.ruleUUID = rule.ruleUUID;
        toggle.on = rule.enabled;
        // 被本地规则覆盖时开关不可用：关掉订阅副本会连带放开本地覆盖，反而让它生效。
        toggle.enabled = !(isSubscribed && [rule.displayConflictNote containsString:@"本地规则优先"]);
        [toggle addTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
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

/// 规则行都允许左滑（本地=删除/置顶，订阅=转为本地）。
/// 多选编辑通过 editingStyle=None + willSelectRow 拦掉订阅行。
- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == FLEXingAppSettingsSectionRules &&
           indexPath.row < (NSInteger)self.rules.count;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView
           editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != FLEXingAppSettingsSectionRules ||
        indexPath.row >= (NSInteger)self.localRuleCount) {
        return UITableViewCellEditingStyleNone;
    }
    return UITableViewCellEditingStyleDelete;
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (!tableView.isEditing) return indexPath;
    // 多选编辑时订阅行不可勾选（批量启用/停用/删除只作用于本地规则）。
    if (indexPath.section == FLEXingAppSettingsSectionRules &&
        indexPath.row >= (NSInteger)self.localRuleCount) {
        return nil;
    }
    return indexPath;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == FLEXingAppSettingsSectionRules &&
           indexPath.row < (NSInteger)self.localRuleCount;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) {
        [self updateBatchButtonsState];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == FLEXingAppSettingsSectionLaunch && indexPath.row == 3) {
        [self confirmClearLearnedPoint];
        return;
    }
    if (indexPath.section == FLEXingAppSettingsSectionLaunch && indexPath.row == 5) {
        NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
        NSString *appName = self.applicationInfo[FLEXingAppNameKey] ?: bundleID;
        FLEXingAdFamilyMemoryViewController *vc =
            [[FLEXingAdFamilyMemoryViewController alloc] initWithBundleIdentifier:bundleID
                                                                          appName:appName];
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }
    if (indexPath.section != FLEXingAppSettingsSectionRules || self.rules.count == 0) return;

    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];
    // 已被本地规则覆盖的订阅行不允许再接管，否则会多出一条同目标本地规则。
    if (rule.source == FLEXingRuleSourceSubscribed &&
        [rule.displayConflictNote containsString:@"本地规则优先"]) {
        [self showAlertWithTitle:@"已被本地规则覆盖"
                         message:@"这条订阅规则当前不生效。请直接编辑上方同目标的本地规则，或先停用那条本地规则。"];
        return;
    }
    // 订阅规则点击后先接管成本地草稿，详情页保存才真正落盘。
    FLEXingRule *editingRule = [self promoteSubscribedRuleToLocal:rule];
    FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
        initWithRule:editingRule bundleID:bundleID isNew:NO];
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

    // 订阅规则只读：左滑只提供「转为本地」，删除/置顶对缓存无意义。
    // 已被本地规则覆盖时不再提供接管，避免重复生成一条同目标本地规则。
    if (rule.source == FLEXingRuleSourceSubscribed) {
        if ([rule.displayConflictNote containsString:@"本地规则优先"]) return nil;
        UIContextualAction *takeOver = [UIContextualAction
            contextualActionWithStyle:UIContextualActionStyleNormal
                                title:@"转为本地"
                              handler:^(UIContextualAction *action, UIView *sourceView, void (^done)(BOOL)) {
            FLEXingRule *local = [self promoteSubscribedRuleToLocal:rule];
            NSError *error = nil;
            if (![[FLEXingRuleStore sharedStore] saveLocalRule:local error:&error]) {
                [self showAlertWithTitle:@"转为本地失败"
                                 message:error.localizedDescription ?: @"规则文件写入失败。"];
                done(NO);
                return;
            }
            [self reloadRules];
            done(YES);
        }];
        takeOver.backgroundColor = UIColor.systemOrangeColor;
        return [UISwipeActionsConfiguration configurationWithActions:@[takeOver]];
    }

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
        rule.pinned = !rule.pinned;
        [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:nil];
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
        indexPath.row >= (NSInteger)self.localRuleCount) {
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
    return UITableViewAutomaticDimension;
}

@end
