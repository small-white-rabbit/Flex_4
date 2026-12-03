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

static NSString * const FLEXingAppNameKey = @"name";
static NSString * const FLEXingAppBundleIDKey = @"bundleIdentifier";

// 分区顺序：应用信息 → 基本控制 → Hook/加载 → 规则 → 备注。
// Hook 引擎与加载时机决定规则如何生效，所以放在规则列表上方。
typedef NS_ENUM(NSInteger, FLEXingAppSettingsSection) {
    FLEXingAppSettingsSectionInfo = 0,
    FLEXingAppSettingsSectionControl,
    FLEXingAppSettingsSectionLaunch,
    FLEXingAppSettingsSectionRules,
    FLEXingAppSettingsSectionNotes,
};

@interface FLEXingAppSettingsViewController () <UITextViewDelegate>
@property (nonatomic, copy) NSDictionary *applicationInfo;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, strong) UISwitch *enabledSwitch;
@property (nonatomic, strong) UISwitch *autoShowSwitch;
@property (nonatomic, strong) UITextView *adjustmentsTextView;
@end

@implementation FLEXingAppSettingsViewController

- (instancetype)initWithApplicationInfo:(NSDictionary *)applicationInfo running:(BOOL)running {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _applicationInfo = [applicationInfo copy];
        _running = running;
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

    self.enabledSwitch = [[UISwitch alloc] init];
    self.enabledSwitch.on = FLEXingIsBundleEnabled(bundleIdentifier);
    [self.enabledSwitch addTarget:self action:@selector(settingsSwitchChanged:)
                 forControlEvents:UIControlEventValueChanged];

    self.autoShowSwitch = [[UISwitch alloc] init];
    self.autoShowSwitch.on = FLEXingShouldAutoShowBundle(bundleIdentifier);
    [self.autoShowSwitch addTarget:self action:@selector(settingsSwitchChanged:)
                  forControlEvents:UIControlEventValueChanged];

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
    // 从规则编辑器返回，或在目标 App 里新建规则后进入本页：先导入再刷新计数。
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    if ([FLEXingRuleStore importRulesFromApplicationContainers] == 0) {
        [store reloadFromDisk];
    }
    [self.tableView reloadData];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self saveCurrentSettings];
}

- (void)rulesDidSync:(NSNotification *)notification {
    [self.tableView reloadData];
}

#pragma mark - 自动保存

- (BOOL)saveCurrentSettings {
    NSString *bundleIdentifier = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (bundleIdentifier.length == 0) return NO;

    return FLEXingSaveSettingsForBundle(bundleIdentifier,
                                        self.enabledSwitch.isOn,
                                        self.autoShowSwitch.isOn,
                                        self.adjustmentsTextView.text ?: @"");
}

- (void)settingsSwitchChanged:(UISwitch *)sender {
    [self saveCurrentSettings];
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
    self.enabledSwitch.on = YES;
    self.autoShowSwitch.on = YES;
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

#pragma mark - 规则展示

- (NSArray<FLEXingRule *> *)rulesForCurrentBundle {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    return [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID];
}

- (NSString *)titleForRule:(FLEXingRule *)rule {
    if (rule.name.length > 0) return rule.name;
    if (rule.layer == FLEXingRuleLayerL1) {
        return [NSString stringWithFormat:@"%@.%@", rule.className ?: @"?", rule.selector ?: @"?"];
    }
    return rule.className ?: @"?";
}

- (NSString *)subtitleForRule:(FLEXingRule *)rule {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (!rule.enabled) [parts addObject:@"已关闭"];
    [parts addObject:[NSString stringWithFormat:@"(%@) %@",
                      FLEXingRuleValueTypeShortName(rule.valueType),
                      FLEXingRuleActionDisplayName(rule.action)]];
    [parts addObject:FLEXingRuleLayerShortName(rule.layer)];
    if (rule.conditionKeyPath.length > 0) {
        NSString *condition = rule.conditionValue.length > 0
            ? [NSString stringWithFormat:@"%@=%@", rule.conditionKeyPath, rule.conditionValue]
            : rule.conditionKeyPath;
        [parts addObject:[NSString stringWithFormat:@"条件 %@", condition]];
    }
    if (rule.installStatus.length > 0) {
        [parts addObject:FLEXingRuleInstallStatusDisplayText(rule.installStatus, rule.enabled)];
    }
    return [parts componentsJoinedByString:@" · "];
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionInfo:    return 1;
        case FLEXingAppSettingsSectionControl: return 2;
        case FLEXingAppSettingsSectionLaunch:  return 2;
        case FLEXingAppSettingsSectionRules: {
            // 规则逐条展示；无规则时保留一行占位，最后一行是「管理全部规则」。
            NSUInteger count = [self rulesForCurrentBundle].count;
            return MAX(count, (NSUInteger)1) + 1;
        }
        case FLEXingAppSettingsSectionNotes:   return 1;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionInfo:    return @"应用信息";
        case FLEXingAppSettingsSectionControl: return @"基本控制";
        case FLEXingAppSettingsSectionLaunch:  return @"Hook 与加载";
        case FLEXingAppSettingsSectionRules:   return @"规则";
        case FLEXingAppSettingsSectionNotes:   return @"备注";
        default: return nil;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    BOOL isNotes = indexPath.section == FLEXingAppSettingsSectionNotes;
    NSString *identifier = isNotes ? @"TextViewCell"
        : (indexPath.section == FLEXingAppSettingsSectionRules ? @"RuleCell" : @"SettingsCell");
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        UITableViewCellStyle style = UITableViewCellStyleValue1;
        if (indexPath.section == FLEXingAppSettingsSectionInfo || isNotes ||
            indexPath.section == FLEXingAppSettingsSectionRules) {
            style = UITableViewCellStyleSubtitle;
        }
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

    if (indexPath.section == FLEXingAppSettingsSectionInfo) {
        cell.textLabel.text = self.applicationInfo[FLEXingAppNameKey] ?: @"未知应用";
        cell.detailTextLabel.text = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
        return cell;
    }

    if (indexPath.section == FLEXingAppSettingsSectionControl) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"启用 FLEX";
            cell.accessoryView = self.enabledSwitch;
        } else {
            cell.textLabel.text = @"自动打开 FLEX";
            cell.accessoryView = self.autoShowSwitch;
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
        NSArray<FLEXingRule *> *rules = [self rulesForCurrentBundle];

        if (rules.count == 0 && indexPath.row == 0) {
            cell.textLabel.text = @"暂无规则";
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
            cell.detailTextLabel.text = @"在目标 App 内选取元素后会自动出现在这里";
            cell.detailTextLabel.numberOfLines = 2;
            return cell;
        }

        if ((NSUInteger)indexPath.row < rules.count) {
            FLEXingRule *rule = rules[(NSUInteger)indexPath.row];
            cell.textLabel.text = [self titleForRule:rule];
            cell.textLabel.textColor = rule.enabled ? UIColor.labelColor : UIColor.tertiaryLabelColor;
            cell.detailTextLabel.text = [self subtitleForRule:rule];
            cell.detailTextLabel.numberOfLines = 2;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            return cell;
        }

        cell.textLabel.text = @"管理全部规则";
        cell.textLabel.textColor = UIColor.systemBlueColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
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
    if (indexPath.section != FLEXingAppSettingsSectionRules) return;

    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    NSArray<FLEXingRule *> *rules = [self rulesForCurrentBundle];

    if ((NSUInteger)indexPath.row < rules.count) {
        FLEXingRule *rule = rules[(NSUInteger)indexPath.row];
        FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
            initWithRule:rule bundleID:bundleID isNew:NO];
        __weak typeof(self) weakSelf = self;
        detail.onSaved = ^(FLEXingRule *savedRule) {
            [weakSelf.tableView reloadData];
        };
        [self.navigationController pushViewController:detail animated:YES];
        return;
    }

    // 无规则时的占位行不响应点击。
    if (rules.count == 0 && indexPath.row == 0) return;

    FLEXingRuleEditorController *editor =
        [[FLEXingRuleEditorController alloc] initForBundle:bundleID];
    [self.navigationController pushViewController:editor animated:YES];
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == FLEXingAppSettingsSectionNotes) {
        return 180.0;
    }
    return UITableViewAutomaticDimension;
}

@end
