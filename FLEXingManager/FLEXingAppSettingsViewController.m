//
//  FLEXingAppSettingsViewController.m
//  FLEXingManager
//

#import "FLEXingAppSettingsViewController.h"
#import <UIKit/UIKit.h>
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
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
@property (nonatomic, assign) BOOL flexEnabled;
@property (nonatomic, assign) BOOL autoShow;
@property (nonatomic, strong) UITextView *adjustmentsTextView;
@property (nonatomic, copy) NSArray<FLEXingRule *> *rules;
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

    // 所有修改即时保存，导航栏留出「+」用于直接打开目标 App。
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                             target:self
                             action:@selector(openTargetApp)];

    NSString *bundleIdentifier = self.applicationInfo[FLEXingAppBundleIDKey];
    self.flexEnabled = FLEXingIsBundleEnabled(bundleIdentifier);
    self.autoShow = FLEXingShouldAutoShowBundle(bundleIdentifier);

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
    // 从规则详情返回，或在目标 App 里新建规则后进入本页：先导入再刷新。
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    if ([FLEXingRuleStore importRulesFromApplicationContainers] == 0) {
        [store reloadFromDisk];
    }
    [self reloadRules];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self saveCurrentSettings];
}

- (void)rulesDidSync:(NSNotification *)notification {
    [self reloadRules];
}

#pragma mark - 自动保存

- (BOOL)saveCurrentSettings {
    NSString *bundleIdentifier = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleIdentifier.length == 0) return NO;

    return FLEXingSaveSettingsForBundle(bundleIdentifier,
                                        self.flexEnabled,
                                        self.autoShow,
                                        self.adjustmentsTextView.text ?: @"");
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

    // 点「+」的默认意图就是进入目标 App 用 FLEX，顺手把两个开关打开并保存。
    self.flexEnabled = YES;
    self.autoShow = YES;
    [self saveCurrentSettings];
    [self.tableView reloadData];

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
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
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

- (NSArray<UIAction *> *)flexStateActions {
    UIAction *enabled = [UIAction actionWithTitle:@"已启用"
                                            image:nil
                                       identifier:nil
                                          handler:^(UIAction *selected) {
        self.flexEnabled = YES;
        [self saveCurrentSettings];
        [self.tableView reloadData];
    }];
    UIAction *disabled = [UIAction actionWithTitle:@"已关闭"
                                             image:nil
                                        identifier:nil
                                           handler:^(UIAction *selected) {
        self.flexEnabled = NO;
        [self saveCurrentSettings];
        [self.tableView reloadData];
    }];
    if (self.flexEnabled) {
        enabled.state = UIMenuElementStateOn;
    } else {
        disabled.state = UIMenuElementStateOn;
    }
    return @[enabled, disabled];
}

- (NSArray<UIAction *> *)autoShowActions {
    UIAction *on = [UIAction actionWithTitle:@"开启"
                                       image:nil
                                  identifier:nil
                                     handler:^(UIAction *selected) {
        self.autoShow = YES;
        [self saveCurrentSettings];
        [self.tableView reloadData];
    }];
    UIAction *off = [UIAction actionWithTitle:@"关闭"
                                        image:nil
                                   identifier:nil
                                      handler:^(UIAction *selected) {
        self.autoShow = NO;
        [self saveCurrentSettings];
        [self.tableView reloadData];
    }];
    if (self.autoShow) {
        on.state = UIMenuElementStateOn;
    } else {
        off.state = UIMenuElementStateOn;
    }
    return @[on, off];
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
    NSArray<FLEXingRule *> *loaded = [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID];

    // 与管理页保持一致：置顶规则整体移到最前面，其余保持原顺序。
    NSMutableArray<FLEXingRule *> *ordered = [NSMutableArray arrayWithCapacity:loaded.count];
    for (FLEXingRule *rule in loaded) if (rule.pinned) [ordered addObject:rule];
    for (FLEXingRule *rule in loaded) if (!rule.pinned) [ordered addObject:rule];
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
        rule.hitCount = [entry[@"count"] integerValue];
        rule.lastHitTime = [entry[@"last"] doubleValue];
    }

    [self.tableView reloadData];
}

- (FLEXingRule *)ruleForUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    for (FLEXingRule *rule in self.rules) {
        if ([rule.ruleUUID isEqualToString:uuid]) return rule;
    }
    return nil;
}

- (void)ruleSwitchChanged:(FLEXingAppRuleSwitch *)sender {
    FLEXingRule *rule = [self ruleForUUID:sender.ruleUUID];
    if (!rule) return;
    rule.enabled = sender.isOn;
    [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:nil];
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 4;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionControl: return 2;
        case FLEXingAppSettingsSectionLaunch:  return 2;
        case FLEXingAppSettingsSectionRules:   return MAX(self.rules.count, (NSUInteger)1);
        case FLEXingAppSettingsSectionNotes:   return 1;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionControl: return @"基本控制";
        case FLEXingAppSettingsSectionLaunch:  return @"Hook 与加载";
        case FLEXingAppSettingsSectionRules:   return @"规则";
        case FLEXingAppSettingsSectionNotes:   return @"备注";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == FLEXingAppSettingsSectionControl) {
        return @"启用后，目标应用启动时会加载 FLEX 面板：三指长按屏幕约 0.5 秒呼出，可查看视图层级、选取元素；关闭后不加载面板，已启用的去广告规则仍然生效。\n「自动打开 FLEX」开启时进入应用即自动显示面板，关闭则只能三指长按手动呼出。";
    }
    if (section == FLEXingAppSettingsSectionRules) {
        return @"点击规则进入详情；左滑可删除或置顶（置顶规则排在列表最前）。";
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

    cell.selectionStyle = UITableViewCellSelectionStyleNone;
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
        if (indexPath.row == 0) {
            cell.textLabel.text = @"FLEX 状态";
            cell.accessoryView = [self dropdownButtonWithTitle:(self.flexEnabled ? @"已启用" : @"已关闭")
                                                       actions:[self flexStateActions]];
        } else {
            cell.textLabel.text = @"自动打开 FLEX";
            cell.accessoryView = [self dropdownButtonWithTitle:(self.autoShow ? @"开启" : @"关闭")
                                                       actions:[self autoShowActions]];
        }
        return cell;
    }

    if (indexPath.section == FLEXingAppSettingsSectionLaunch) {
        NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Hook 引擎策略";
            cell.accessoryView = [self dropdownButtonWithTitle:FLEXingHookEngineShortName(FLEXingGetHookEngine(bundleID))
                                                       actions:[self hookEngineActions]];
        } else {
            cell.textLabel.text = @"FLEX UI 加载时机";
            cell.accessoryView = [self dropdownButtonWithTitle:FLEXingExplorerLoadTriggerShortName(FLEXingGetExplorerLoadTrigger(bundleID))
                                                       actions:[self loadTriggerActions]];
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
        NSString *layerTag = rule.layer == FLEXingRuleLayerL1 ? @"L1" :
                             rule.layer == FLEXingRuleLayerL2 ? @"L2" : @"L3";
        NSString *baseName = rule.name.length > 0 ? rule.name :
            [NSString stringWithFormat:@"[%@] %@", layerTag, rule.selector ?: rule.className ?: @"未命名"];
        cell.textLabel.text = [NSString stringWithFormat:@"(%@)%@",
                               FLEXingRuleValueTypeShortName(rule.valueType), baseName];

        NSString *status = FLEXingRuleInstallStatusDisplayText(rule.installStatus, rule.enabled);
        NSMutableArray<NSString *> *detailParts = [NSMutableArray array];
        // 命中统计放最前面：单行副标题很长时也不会被截断。
        if (rule.enabled && rule.hitCount >= 0) {
            NSString *hitText = rule.hitCount > 0
                ? [NSString stringWithFormat:@"命中 %ld 次 · %@",
                   (long)rule.hitCount, [FLEXingHitStats ageTextForLastHit:rule.lastHitTime]]
                : @"本次未命中";
            [detailParts addObject:hitText];
        }
        [detailParts addObject:layerTag];
        [detailParts addObject:status];
        if (rule.conditionKeyPath.length > 0) {
            NSString *condition = rule.conditionValue.length > 0
                ? [NSString stringWithFormat:@"%@=%@", rule.conditionKeyPath, rule.conditionValue]
                : rule.conditionKeyPath;
            [detailParts addObject:[NSString stringWithFormat:@"条件 %@", condition]];
        }
        if (rule.pinned) [detailParts insertObject:@"置顶" atIndex:0];
        cell.detailTextLabel.text = [detailParts componentsJoinedByString:@" · "];
        cell.detailTextLabel.numberOfLines = 2;

        // 颜色：置顶橙色 + 浅橙底；已安装正常色，禁用灰，错误红。
        if (rule.pinned && rule.enabled) {
            cell.textLabel.textColor = UIColor.systemOrangeColor;
        } else if ([rule.installStatus isEqualToString:@"installed"]) {
            cell.textLabel.textColor = UIColor.labelColor;
        } else if (!rule.enabled) {
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
        } else if ([status containsString:@"不支持"] || [status containsString:@"失败"] || [status containsString:@"不一致"]) {
            cell.textLabel.textColor = UIColor.systemRedColor;
        }
        cell.backgroundColor = rule.pinned
            ? [UIColor.systemOrangeColor colorWithAlphaComponent:0.12]
            : UIColor.secondarySystemGroupedBackgroundColor;

        FLEXingAppRuleSwitch *toggle = [[FLEXingAppRuleSwitch alloc] init];
        toggle.ruleUUID = rule.ruleUUID;
        toggle.on = rule.enabled;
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

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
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

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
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
        indexPath.section != FLEXingAppSettingsSectionRules || self.rules.count == 0) {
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
