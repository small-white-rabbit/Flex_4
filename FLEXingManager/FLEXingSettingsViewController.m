//
//  FLEXingSettingsViewController.m
//  FLEXingManager
//

#import "FLEXingSettingsViewController.h"
#import "FLEXingDesignSystem.h"
#import "FLEXingUsageViewController.h"
#import "FLEXingInjectionDiagnosticsViewController.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"
#import <UIKit/UIKit.h>
#import "../Patches/FLEXingRuleStore.h"
#import "../Patches/FLEXingRuleAudit.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/stat.h>

/// 编译日期：__DATE__ 形如 "Dec 18 2026"（个位日期会带两个空格，如 "Dec  8 2026"），
/// 统一转成 YYYY.MM.DD。用编译期宏而不是写死常量，每次重新编译会自动带上当天日期。
static NSString *FLEXingBuildDateString(void) {
    NSArray<NSString *> *months = @[@"Jan", @"Feb", @"Mar", @"Apr", @"May", @"Jun",
                                    @"Jul", @"Aug", @"Sep", @"Oct", @"Nov", @"Dec"];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *part in [@(__DATE__) componentsSeparatedByString:@" "]) {
        if (part.length) [parts addObject:part];
    }
    NSUInteger monthIndex = parts.count > 0 ? [months indexOfObject:parts[0]] : NSNotFound;
    NSInteger month = monthIndex == NSNotFound ? 0 : (NSInteger)monthIndex + 1;
    NSString *day = parts.count > 1 ? parts[1] : @"";
    NSString *year = parts.count > 2 ? parts[2] : @"";
    if (month > 0) {
        return [NSString stringWithFormat:@"%@.%02ld.%02ld", year, (long)month, (long)day.integerValue];
    }
    return year.length ? year : @"未知";
}

#pragma mark - 设置页

@interface FLEXingSettingsViewController ()
@property (nonatomic, strong) UISwitch *systemAppsSwitch;
@end

@implementation FLEXingSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"设置";
    self.view.backgroundColor = FLEXingDSColorBackground();
    // 「关于 → 版本」副标题是两行（版本 + 编译信息），让行高跟着内容走。
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 44;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadData];
}

- (void)reloadData {
    // 容器规则导入已由 AppDelegate 的 Darwin 通知统一处理，这里只回读共享文件。
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    [self.tableView reloadData];
}

#pragma mark - Helpers

- (void)showAlert:(NSString *)title message:(NSString *)message {
    FLEXingShowNotice(title, message);
}

/// 下拉选择：选项收进 cell 右侧的菜单按钮，避免再跳一层页面。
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
    FLEXingHookEngine current = FLEXingGetDefaultHookEngine();
    NSMutableArray<UIAction *> *actions = [NSMutableArray array];
    for (NSInteger index = 0; index <= 2; index++) {
        FLEXingHookEngine engine = (FLEXingHookEngine)index;
        UIAction *action = [UIAction actionWithTitle:FLEXingHookEngineName(engine)
                                               image:nil
                                          identifier:nil
                                             handler:^(UIAction *selected) {
            FLEXingSaveDefaultHookEngine(engine);
            [self.tableView reloadData];
        }];
        if (current == engine) action.state = UIMenuElementStateOn;
        [actions addObject:action];
    }
    return actions;
}

- (NSArray<UIAction *> *)loadTriggerActions {
    FLEXingExplorerLoadTrigger current = FLEXingGetDefaultExplorerLoadTrigger();
    NSArray<NSNumber *> *options = @[@(FLEXingExplorerLoadTriggerWindowReady),
                                     @(FLEXingExplorerLoadTriggerGesture)];
    NSMutableArray<UIAction *> *actions = [NSMutableArray array];
    for (NSNumber *key in options) {
        FLEXingExplorerLoadTrigger trigger = (FLEXingExplorerLoadTrigger)key.integerValue;
        UIAction *action = [UIAction actionWithTitle:FLEXingExplorerLoadTriggerName(trigger)
                                               image:nil
                                          identifier:nil
                                             handler:^(UIAction *selected) {
            FLEXingSaveDefaultExplorerLoadTrigger(trigger);
            [self.tableView reloadData];
        }];
        if (current == trigger) action.state = UIMenuElementStateOn;
        [actions addObject:action];
    }
    return actions;
}

- (void)copyPath:(NSString *)path {
    if (path.length == 0) return;
    UIPasteboard.generalPasteboard.string = path;
    [self showAlert:@"路径已复制" message:path];
}

- (void)systemAppsSwitchChanged:(UISwitch *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.isOn forKey:@"FLEXingPrefsShowSystemApps"];
}

- (void)persistPreferences:(NSMutableDictionary *)preferences {
    NSString *path = FLEXingPreferencesPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    if ([preferences writeToFile:path atomically:YES]) {
        chmod(path.fileSystemRepresentation, 0666);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
                                             NULL, NULL, true);
    }
}

- (void)promptToAddApplication {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加应用"
                                                                   message:@"输入需要加载 FLEX 的应用 Bundle ID。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"com.example.app";
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.keyboardType = UIKeyboardTypeURL;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *bundleID = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (bundleID.length == 0) return;

        NSMutableDictionary *preferences = FLEXingLoadMutablePreferences()
            ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *applications = [preferences[@"Applications"] mutableCopy]
            ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *settings = [applications[bundleID] isKindOfClass:NSDictionary.class]
            ? [applications[bundleID] mutableCopy]
            : [NSMutableDictionary dictionary];
        settings[@"Enabled"] = @YES;
        settings[@"AutoShow"] = @YES;
        settings[@"PatchesEnabled"] = @YES;
        applications[bundleID] = settings;
        preferences[@"Applications"] = applications;
        [self persistPreferences:preferences];

        [self showAlert:@"已添加"
                 message:[NSString stringWithFormat:@"%@ 已加入应用列表。请从后台退出目标 App 再打开，FLEX 面板才会加载。", bundleID]];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmDisableAllApplications {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"关闭所有应用的 FLEX"
                         message:@"FLEX 面板将停止在所有应用中加载；各应用的补丁开关保持不变，已添加的规则仍按原开关生效。"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    [alert addAction:[UIAlertAction actionWithTitle:@"全部关闭" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSMutableDictionary *preferences = FLEXingLoadMutablePreferences()
            ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *applications = [preferences[@"Applications"] mutableCopy]
            ?: [NSMutableDictionary dictionary];
        for (NSString *bundleID in applications.allKeys) {
            id existing = applications[bundleID];
            NSMutableDictionary *settings = [existing isKindOfClass:NSDictionary.class]
                ? [existing mutableCopy] : [NSMutableDictionary dictionary];
            settings[@"Enabled"] = @NO;
            applications[bundleID] = settings;
        }
        preferences[@"Applications"] = applications;
        [self persistPreferences:preferences];
        [self showAlert:@"已全部关闭" message:@"所有应用的 FLEX 面板已关闭，补丁开关未改动。"];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    alert.popoverPresentationController.sourceView = self.view;
    alert.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"默认规则";
        case 1: return @"应用列表";
        case 2: return @"数据与诊断";
        case 3: return @"关于";
        default: return nil;
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 2;   // Hook 引擎策略 / FLEX UI 加载时机
        case 1: return 3;   // 显示系统应用 / 添加应用 / 全部关闭
        case 2: return 4;   // 本地规则文件 / 偏好设置文件 / 规则检查 / 注入诊断
        case 3: return 2;   // 版本 / 使用说明
        default: return 0;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"SettingsCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"SettingsCell"];
    }

    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.text = nil;
    cell.detailTextLabel.numberOfLines = 1;
    cell.detailTextLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    cell.textLabel.numberOfLines = 1;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Hook 引擎策略";
            cell.accessoryView = [self dropdownButtonWithTitle:FLEXingHookEngineShortName(FLEXingGetDefaultHookEngine())
                                                       actions:[self hookEngineActions]];
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"FLEX UI 加载时机";
            cell.accessoryView = [self dropdownButtonWithTitle:FLEXingExplorerLoadTriggerShortName(FLEXingGetDefaultExplorerLoadTrigger())
                                                       actions:[self loadTriggerActions]];
        }
        return cell;
    }

    if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"显示系统应用";
            if (!self.systemAppsSwitch) {
                self.systemAppsSwitch = [[UISwitch alloc] init];
                [self.systemAppsSwitch addTarget:self
                                          action:@selector(systemAppsSwitchChanged:)
                                forControlEvents:UIControlEventValueChanged];
            }
            self.systemAppsSwitch.on = [NSUserDefaults.standardUserDefaults
                boolForKey:@"FLEXingPrefsShowSystemApps"];
            cell.accessoryView = self.systemAppsSwitch;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"添加应用";
            cell.detailTextLabel.text = @"输入 Bundle ID 手动添加";
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        } else {
            cell.textLabel.text = @"全部关闭";
            cell.detailTextLabel.text = @"关闭所有应用的 FLEX 面板，补丁开关保持不变";
            cell.textLabel.textColor = UIColor.systemRedColor;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        }
        return cell;
    }

    if (indexPath.section == 2) {
        switch (indexPath.row) {
            case 0:
                cell.textLabel.text = @"本地规则文件";
                cell.detailTextLabel.text = [FLEXingRuleStore localRulesPath];
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 1:
                cell.textLabel.text = @"偏好设置文件";
                cell.detailTextLabel.text = FLEXingPreferencesPath();
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 2:
                cell.textLabel.text = @"规则检查";
                cell.detailTextLabel.text = @"注入状态 + 命中效果 · 支持自动清理无效规则与残留记录";
                cell.textLabel.textColor = UIColor.systemBlueColor;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 3:
                cell.textLabel.text = @"注入诊断";
                cell.detailTextLabel.text = @"每次冷启动的注入结果：时间 / App / 是否成功 / 规则条数";
                cell.textLabel.textColor = UIColor.systemBlueColor;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            default:
                break;
        }
        return cell;
    }

    if (indexPath.row == 0) {
        NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"未知";
        cell.textLabel.text = @"版本";
        cell.detailTextLabel.text = [NSString stringWithFormat:
            @"FLEXing Manager %@ · FlexPatch\nbuild by Rabbit(%@)", version, FLEXingBuildDateString()];
        cell.detailTextLabel.numberOfLines = 2;
    } else {
        cell.textLabel.text = @"使用说明";
        cell.detailTextLabel.text = @"完整功能说明、操作步骤与常见问题";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0) return;

    if (indexPath.section == 1) {
        if (indexPath.row == 1) [self promptToAddApplication];
        else if (indexPath.row == 2) [self confirmDisableAllApplications];
        return;
    }

    if (indexPath.section == 2) {
        if (indexPath.row == 0) [self copyPath:[FLEXingRuleStore localRulesPath]];
        else if (indexPath.row == 1) [self copyPath:FLEXingPreferencesPath()];
        else if (indexPath.row == 2) {
            [self.navigationController pushViewController:
                [[FLEXingRuleAuditViewController alloc] initWithBundleIdentifier:nil]
                                             animated:YES];
        }
        else if (indexPath.row == 3) {
            [self.navigationController pushViewController:
                [[FLEXingInjectionDiagnosticsViewController alloc] init]
                                             animated:YES];
        }
        return;
    }

    if (indexPath.section == 3) {
        if (indexPath.row == 1) {
            [self.navigationController pushViewController:[[FLEXingUsageViewController alloc] init]
                                                 animated:YES];
        }
    }
}

@end
