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
#import "FLEXingQuickRuleViewController.h"

static NSString * const FLEXingAppNameKey = @"name";
static NSString * const FLEXingAppBundleIDKey = @"bundleIdentifier";

// 按任务分区：先确认应用，再做基本控制，然后管理规则，最后才是启动/识别与备注。
typedef NS_ENUM(NSInteger, FLEXingAppSettingsSection) {
    FLEXingAppSettingsSectionInfo = 0,
    FLEXingAppSettingsSectionControl,
    FLEXingAppSettingsSectionRules,
    FLEXingAppSettingsSectionLaunch,
    FLEXingAppSettingsSectionNotes,
};

@interface FLEXingAppSettingsViewController ()
@property (nonatomic, copy) NSDictionary *applicationInfo;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, strong) UISwitch *enabledSwitch;
@property (nonatomic, strong) UISwitch *autoShowSwitch;
@property (nonatomic, strong) UISwitch *patchesSwitch;
@property (nonatomic, strong) UISwitch *explorerSwitch;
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
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"保存" style:UIBarButtonItemStyleDone target:self action:@selector(saveSettings)];

    NSString *bundleIdentifier = self.applicationInfo[FLEXingAppBundleIDKey];

    self.enabledSwitch = [[UISwitch alloc] init];
    self.enabledSwitch.on = FLEXingIsBundleEnabled(bundleIdentifier);

    self.autoShowSwitch = [[UISwitch alloc] init];
    self.autoShowSwitch.on = FLEXingShouldAutoShowBundle(bundleIdentifier);

    self.patchesSwitch = [[UISwitch alloc] init];
    self.patchesSwitch.on = FLEXingIsPatchesEnabled(bundleIdentifier);
    [self.patchesSwitch addTarget:self action:@selector(patchesSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    self.explorerSwitch = [[UISwitch alloc] init];
    self.explorerSwitch.on = FLEXingIsExplorerEnabled(bundleIdentifier);
    [self.explorerSwitch addTarget:self action:@selector(explorerSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    self.adjustmentsTextView = [[UITextView alloc] initWithFrame:CGRectZero];
    self.adjustmentsTextView.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.adjustmentsTextView.text = FLEXingAdjustmentsForBundle(bundleIdentifier);
    self.adjustmentsTextView.backgroundColor = UIColor.clearColor;
    self.adjustmentsTextView.scrollEnabled = YES;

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

- (void)rulesDidSync:(NSNotification *)notification {
    [self.tableView reloadData];
}

- (void)saveSettings {
    NSString *bundleIdentifier = self.applicationInfo[FLEXingAppBundleIDKey];
    BOOL saved = FLEXingSaveSettingsForBundle(bundleIdentifier, self.enabledSwitch.isOn, self.autoShowSwitch.isOn, self.adjustmentsTextView.text ?: @"");

    NSString *title = saved ? @"已保存" : @"无法保存";
    NSString *message = saved
        ? @"重启目标应用后生效。"
        : @"无法写入偏好设置文件，请检查文件权限。";

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        if (saved) {
            [self.navigationController popViewControllerAnimated:YES];
        }
    }]];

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

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionInfo:    return 2;
        case FLEXingAppSettingsSectionControl: return 2;
        case FLEXingAppSettingsSectionRules:   return 3;
        case FLEXingAppSettingsSectionLaunch:  return 3;
        case FLEXingAppSettingsSectionNotes:   return 1;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionInfo:    return @"应用信息";
        case FLEXingAppSettingsSectionControl: return @"基本控制";
        case FLEXingAppSettingsSectionRules:   return @"规则";
        case FLEXingAppSettingsSectionLaunch:  return @"启动与识别";
        case FLEXingAppSettingsSectionNotes:   return @"备注";
        default: return nil;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    BOOL isNotes = indexPath.section == FLEXingAppSettingsSectionNotes;
    NSString *identifier = isNotes ? @"TextViewCell" : @"SettingsCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        UITableViewCellStyle style = indexPath.section == FLEXingAppSettingsSectionInfo
            ? UITableViewCellStyleSubtitle : UITableViewCellStyleValue1;
        cell = [[UITableViewCell alloc] initWithStyle:style reuseIdentifier:identifier];
    }

    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.text = nil;
    cell.detailTextLabel.numberOfLines = 1;

    if (indexPath.section == FLEXingAppSettingsSectionInfo) {
        if (indexPath.row == 0) {
            cell.textLabel.text = self.applicationInfo[FLEXingAppNameKey] ?: @"未知应用";
            cell.detailTextLabel.text = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
        } else {
            cell.textLabel.text = self.running ? @"运行中" : @"未运行";
            cell.textLabel.textColor = self.running ? UIColor.systemGreenColor : UIColor.labelColor;
        }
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

    if (indexPath.section == FLEXingAppSettingsSectionRules) {
        NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
        if (indexPath.row == 0) {
            cell.textLabel.text = @"去广告 / Hook 规则";
            cell.accessoryView = self.patchesSwitch;
        } else if (indexPath.row == 1) {
            NSUInteger count = [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID].count;
            cell.textLabel.text = @"管理规则";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu 条", (unsigned long)count];
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        } else {
            cell.textLabel.text = @"新建规则";
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        }
        return cell;
    }

    if (indexPath.section == FLEXingAppSettingsSectionLaunch) {
        NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
        if (indexPath.row == 0) {
            cell.textLabel.text = @"FLEX UI 识别";
            cell.accessoryView = self.explorerSwitch;
        } else if (indexPath.row == 1) {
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

    for (UIView *subview in cell.contentView.subviews) {
        [subview removeFromSuperview];
    }

    self.adjustmentsTextView.frame = CGRectInset(cell.contentView.bounds, 12.0, 8.0);
    self.adjustmentsTextView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [cell.contentView addSubview:self.adjustmentsTextView];
    return cell;
}

- (void)patchesSwitchChanged:(UISwitch *)sender {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    FLEXingSavePatchesEnabled(bundleID, sender.isOn);
}

- (void)explorerSwitchChanged:(UISwitch *)sender {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    FLEXingSaveExplorerEnabled(bundleID, sender.isOn);
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != FLEXingAppSettingsSectionRules) return;

    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    if (indexPath.row == 1) {
        FLEXingRuleEditorController *editor =
            [[FLEXingRuleEditorController alloc] initForBundle:bundleID];
        [self.navigationController pushViewController:editor animated:YES];
    } else if (indexPath.row == 2) {
        FLEXingQuickRuleViewController *quick =
            [[FLEXingQuickRuleViewController alloc] initWithDefaultBundleID:bundleID];
        [self.navigationController pushViewController:quick animated:YES];
    }
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == FLEXingAppSettingsSectionNotes ? 180.0 : 52.0;
}

@end
