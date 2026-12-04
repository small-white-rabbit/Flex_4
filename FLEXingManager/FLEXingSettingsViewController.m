//
//  FLEXingSettingsViewController.m
//  FLEXingManager
//

#import "FLEXingSettingsViewController.h"
#import "FLEXingSubscriptionsViewController.h"
#import "FLEXingUsageViewController.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Patches/FLEXingRuleStore.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/stat.h>

static NSString * const FLEXingGitHubRepository = @"small-white-rabbit/Flex_4";

#pragma mark - 路径诊断页
// 没有 Xcode/Console 时的替代方案：
//   · 本页展示 manager 自己的路径解析结果；
//   · 并读取各目标 App 容器里注入侧写下的 diag.txt，还原「FLEX 菜单保存到了哪」。
// 页面提供「复制全文」，方便直接贴出来排查。

@interface FLEXingDiagnosticsViewController : UIViewController
@end

@implementation FLEXingDiagnosticsViewController {
    UITextView *_textView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"路径诊断";
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                      target:self action:@selector(reloadReport)],
        [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"trash"]
                                        style:UIBarButtonItemStylePlain
                                       target:self action:@selector(promptClearDiagnostics)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                                                      target:self action:@selector(shareReport)],
    ];

    _textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    _textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _textView.editable = NO;
    _textView.alwaysBounceVertical = YES;
    _textView.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightRegular];
    _textView.textContainerInset = UIEdgeInsetsMake(12, 12, 24, 12);
    [self.view addSubview:_textView];

    [self reloadReport];
}

- (NSString *)buildReport {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];

    [lines addObject:@"########## 本 App（FLEXingManager） ##########"];
    [lines addObject:[FLEXingRuleStore diagnosticReport]];

    // 写测试：确认 manager 到底能把共享文件写在哪条路径。
    [lines addObject:@""];
    [lines addObject:@"########## 共享路径写测试 ##########"];
    [lines addObject:[FLEXingRuleStore writeTestReport]];

    // 容器里的规则文件逐个读取 + 解析：区分「读不到」和「解析不出」。
    [lines addObject:@""];
    NSArray<NSDictionary<NSString *, id> *> *probes = [FLEXingRuleStore probeContainerRuleFiles];
    [lines addObject:[NSString stringWithFormat:@"########## 容器规则文件自检（%lu 份） ##########",
                      (unsigned long)probes.count]];
    if (probes.count == 0) {
        [lines addObject:@"没有找到任何容器规则文件。"];
    } else {
        for (NSDictionary *probe in probes) {
            [lines addObject:@""];
            [lines addObject:[NSString stringWithFormat:@"--- %@ ---", probe[@"path"]]];
            [lines addObject:[NSString stringWithFormat:@"大小：%@ bytes", probe[@"bytes"] ?: @"?"]];
            if (probe[@"stat"]) {
                [lines addObject:[NSString stringWithFormat:@"属性：%@", probe[@"stat"]]];
            }
            if (probe[@"error"]) {
                [lines addObject:[NSString stringWithFormat:@"错误：%@", probe[@"error"]]];
            }
            if (probe[@"total"]) {
                [lines addObject:[NSString stringWithFormat:@"JSON 条数：%@ · 成功解析：%@",
                                  probe[@"total"], probe[@"parsed"] ?: @"0"]];
            }
            if (probe[@"snippet"]) {
                [lines addObject:@"文件开头："];
                [lines addObject:probe[@"snippet"]];
            }
        }
    }

    // 实际执行一次导入，显示导入结果（会顺带修正内存状态）。
    [lines addObject:@""];
    NSDictionary<NSString *, id> *importReport = [FLEXingRuleStore importRulesFromApplicationContainersDetailed];
    [lines addObject:@"########## 导入执行结果 ##########"];
    [lines addObject:[NSString stringWithFormat:@"检查容器：%@ 个", importReport[@"containers"] ?: @"0"]];
    [lines addObject:[NSString stringWithFormat:@"找到规则文件：%@ 份", importReport[@"files"] ?: @"0"]];
    [lines addObject:[NSString stringWithFormat:@"导入规则：%@ 条", importReport[@"imported"] ?: @"0"]];
    [lines addObject:[NSString stringWithFormat:@"写入共享文件：%@", importReport[@"persisted"] ?: @"未写（无新增）"]];
    NSArray<NSString *> *readFailures = importReport[@"readFailures"];
    if ([readFailures isKindOfClass:NSArray.class] && readFailures.count > 0) {
        [lines addObject:@""];
        [lines addObject:[NSString stringWithFormat:@"读取失败：%@ 份（升级 tweak 后在目标 App 里再保存一次规则即可修复）",
                          @(readFailures.count)]];
        for (NSString *failure in readFailures) {
            [lines addObject:failure];
        }
    }
    [lines addObject:[NSString stringWithFormat:@"导入后内存规则数：%lu 条",
                      (unsigned long)[[FLEXingRuleStore sharedStore] allLocalRules].count]];

    NSArray<NSDictionary<NSString *, id> *> *containerDiagnostics =
        [FLEXingRuleStore collectContainerDiagnostics];

    [lines addObject:@""];
    [lines addObject:[NSString stringWithFormat:@"########## 目标 App 容器诊断（找到 %lu 份） ##########",
                      (unsigned long)containerDiagnostics.count]];

    if (containerDiagnostics.count == 0) {
        [lines addObject:@"未找到 com.roothide.flexpatch.diag.txt。"];
        [lines addObject:@"说明：这份文件由注入侧在保存规则时写入；若上面的自检已找到规则文件，"];
        [lines addObject:@"则目标 App 内的 FLEXing tweak 可能还是旧版本（需重新安装 deb 并重启 App）。"];
    } else {
        for (NSDictionary *item in containerDiagnostics) {
            [lines addObject:@""];
            [lines addObject:[NSString stringWithFormat:@"--- %@ ---", item[@"path"]]];
            [lines addObject:[NSString stringWithFormat:@"修改时间：%@", item[@"modified"]]];
            [lines addObject:item[@"content"] ?: @""];
        }
    }

    return [lines componentsJoinedByString:@"\n"];
}

- (void)reloadReport {
    _textView.text = [self buildReport];
}

- (void)promptClearDiagnostics {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"清理诊断文件"
                         message:@"诊断文件会持续追加。可以只清理，也可以清理后重建一份当前路径报告。"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    [sheet addAction:[UIAlertAction actionWithTitle:@"清理全部诊断文件"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        NSUInteger removed = [FLEXingRuleStore clearAllDiagnosticFiles];
        [self reloadReport];
        [self showClearResult:[NSString stringWithFormat:@"已删除 %lu 份诊断文件。", (unsigned long)removed]];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"清理并重建当前报告"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [FLEXingRuleStore rebuildDiagnosticFile];
        [self reloadReport];
        [self showClearResult:@"已清理旧文件，并生成一份新的路径报告。"];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.count > 1
        ? self.navigationItem.rightBarButtonItems[1]
        : self.navigationItem.rightBarButtonItem;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showClearResult:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"完成"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)shareReport {
    UIActivityViewController *activity =
        [[UIActivityViewController alloc] initWithActivityItems:@[_textView.text ?: @""]
                                         applicationActivities:nil];
    activity.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.firstObject;
    [self presentViewController:activity animated:YES completion:nil];
}

@end

#pragma mark - 设置页

@interface FLEXingSettingsViewController ()
@property (nonatomic, strong) UISwitch *systemAppsSwitch;
/// 「检查更新」右侧状态：检查中 / 已是最新 / 发现新版本 / 失败。
@property (nonatomic, copy, nullable) NSString *updateStatusText;
@property (nonatomic, strong, nullable) UIColor *updateStatusColor;
@property (nonatomic, strong, nullable) UILabel *updateStatusLabel;
@property (nonatomic, strong, nullable) UIActivityIndicatorView *updateSpinner;
@property (nonatomic, assign) BOOL updateCheckInFlight;
@end

@implementation FLEXingSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"设置";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadData];
}

- (void)reloadData {
    // 与规则页同一套同步路径：先导入目标 App 沙盒里的规则，再回读磁盘。
    if ([FLEXingRuleStore importRulesFromApplicationContainers] == 0) {
        [[FLEXingRuleStore sharedStore] reloadFromDisk];
    }
    [self.tableView reloadData];
}

#pragma mark - Helpers

- (void)showAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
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

- (void)importFromApplications {
    NSDictionary *report = [FLEXingRuleStore importRulesFromApplicationContainersDetailed];
    NSUInteger containers = [report[@"containers"] unsignedIntegerValue];
    NSUInteger files = [report[@"files"] unsignedIntegerValue];
    NSUInteger imported = [report[@"imported"] unsignedIntegerValue];

    NSString *message = [NSString stringWithFormat:@"检查 %lu 个应用容器，找到 %lu 份规则文件，导入 %lu 条。",
                         (unsigned long)containers, (unsigned long)files, (unsigned long)imported];
    NSArray<NSString *> *readFailures = report[@"readFailures"];
    if ([readFailures isKindOfClass:NSArray.class] && readFailures.count > 0) {
        message = [message stringByAppendingFormat:@"\n\n%@ 份规则文件读取失败（权限）：\n%@",
                   @(readFailures.count), [readFailures componentsJoinedByString:@"\n"]];
        message = [message stringByAppendingString:@"\n\n请升级目标 App 内的 tweak 并在其中重新保存一次规则，再回到这里导入。"];
    } else if (imported == 0) {
        message = [message stringByAppendingString:@"\n\n若为 0：请先在目标 App 内的 FLEX 菜单里新建一条规则，再回到这里重试。"];
    }
    [self showAlert:@"导入结果" message:message];
    [self.tableView reloadData];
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
        case 0: return 2;
        case 1: return 3;
        case 2: return 6;
        case 3: return 4;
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
        } else {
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
            case 0: {
                NSUInteger localCount = [[FLEXingRuleStore sharedStore] allLocalRules].count;
                NSUInteger subscribedCount = [[FLEXingRuleStore sharedStore] allSubscribedRules].count;
                cell.textLabel.text = @"规则数量";
                cell.detailTextLabel.text = [NSString stringWithFormat:@"本地 %lu 条 · 订阅 %lu 条",
                                             (unsigned long)localCount, (unsigned long)subscribedCount];
                break;
            }
            case 1:
                cell.textLabel.text = @"从目标 App 导入";
                cell.textLabel.textColor = UIColor.systemBlueColor;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 2:
                cell.textLabel.text = @"路径诊断";
                cell.detailTextLabel.text = @"查看规则实际落盘位置";
                cell.textLabel.textColor = UIColor.systemBlueColor;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 3:
                cell.textLabel.text = @"本地规则文件";
                cell.detailTextLabel.text = [FLEXingRuleStore localRulesPath];
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 4:
                cell.textLabel.text = @"偏好设置文件";
                cell.detailTextLabel.text = FLEXingPreferencesPath();
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            default:
                cell.textLabel.text = @"订阅与导入";
                cell.textLabel.textColor = UIColor.systemBlueColor;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
        }
        return cell;
    }

    if (indexPath.row == 0) {
        NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"未知";
        cell.textLabel.text = @"版本";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"FLEXing Manager %@ · FlexPatch", version];
    } else if (indexPath.row == 1) {
        cell.textLabel.text = @"检查更新";
        cell.detailTextLabel.text = @"从 GitHub 获取最新版本与安装包";
        cell.textLabel.textColor = UIColor.systemBlueColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;

        if (self.updateCheckInFlight) {
            if (!self.updateSpinner) {
                self.updateSpinner = [[UIActivityIndicatorView alloc]
                    initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
            }
            [self.updateSpinner startAnimating];
            cell.accessoryView = self.updateSpinner;
        } else if (self.updateStatusText.length > 0) {
            // 右侧显示最近一次检查结果，避免“点了没说明”。
            if (!self.updateStatusLabel) {
                self.updateStatusLabel = [[UILabel alloc] init];
                self.updateStatusLabel.font = [UIFont systemFontOfSize:13.0
                                                                weight:UIFontWeightRegular];
                self.updateStatusLabel.textAlignment = NSTextAlignmentRight;
                self.updateStatusLabel.lineBreakMode = NSLineBreakByTruncatingHead;
            }
            self.updateStatusLabel.text = self.updateStatusText;
            self.updateStatusLabel.textColor =
                self.updateStatusColor ?: UIColor.secondaryLabelColor;
            [self.updateStatusLabel sizeToFit];
            cell.accessoryView = self.updateStatusLabel;
        }
    } else if (indexPath.row == 2) {
        cell.textLabel.text = @"GitHub 仓库";
        cell.detailTextLabel.text = FLEXingGitHubRepository;
        cell.textLabel.textColor = UIColor.systemBlueColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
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

    if (indexPath.section == 1) {
        if (indexPath.row == 1) [self promptToAddApplication];
        else if (indexPath.row == 2) [self confirmDisableAllApplications];
        return;
    }

    if (indexPath.section == 2) {
        if (indexPath.row == 1) [self importFromApplications];
        else if (indexPath.row == 2) {
            [self.navigationController pushViewController:[[FLEXingDiagnosticsViewController alloc] init]
                                                 animated:YES];
        }
        else if (indexPath.row == 3) [self copyPath:[FLEXingRuleStore localRulesPath]];
        else if (indexPath.row == 4) [self copyPath:FLEXingPreferencesPath()];
        else if (indexPath.row == 5) {
            [self.navigationController pushViewController:
                [[FLEXingSubscriptionsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped]
                                             animated:YES];
        }
        return;
    }

    if (indexPath.section == 3) {
        if (indexPath.row == 1) [self checkForUpdates];
        else if (indexPath.row == 2) [self openGitHubRepository];
        else if (indexPath.row == 3) {
            [self.navigationController pushViewController:[[FLEXingUsageViewController alloc] init]
                                                 animated:YES];
        }
    }
}

#pragma mark - GitHub / 更新

- (NSString *)currentVersion {
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0";
}

/// 去掉前缀 v，便于比较 tag 与 CFBundleShortVersionString。
- (NSString *)normalizedVersion:(NSString *)version {
    NSString *trimmed = [version stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([trimmed hasPrefix:@"v"] || [trimmed hasPrefix:@"V"]) {
        return [trimmed substringFromIndex:1];
    }
    return trimmed ?: @"";
}

- (void)openURLString:(NSString *)urlString {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
}

- (void)openGitHubRepository {
    [self openURLString:[NSString stringWithFormat:@"https://github.com/%@", FLEXingGitHubRepository]];
}

- (void)openGitHubReleases {
    [self openURLString:[NSString stringWithFormat:@"https://github.com/%@/releases/latest", FLEXingGitHubRepository]];
}

/// 从 tag 中提取版本号：roothide-v1.1.60-r123 → 1.1.60；rootless-123 → nil。
- (NSString *)versionFromTag:(NSString *)tag {
    if (tag.length == 0) return nil;
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:@"v(\\d+(?:\\.\\d+)+)"
                             options:NSRegularExpressionCaseInsensitive
                               error:nil];
    NSTextCheckingResult *match = [regex firstMatchInString:tag
                                                    options:0
                                                      range:NSMakeRange(0, tag.length)];
    if (!match || match.numberOfRanges < 2) return nil;
    return [tag substringWithRange:[match rangeAtIndex:1]];
}

- (void)reloadUpdateRow {
    NSIndexPath *indexPath = [NSIndexPath indexPathForRow:1 inSection:3];
    if (indexPath.section < [self.tableView numberOfSections] &&
        indexPath.row < [self.tableView numberOfRowsInSection:indexPath.section]) {
        [self.tableView reloadRowsAtIndexPaths:@[indexPath]
                              withRowAnimation:UITableViewRowAnimationNone];
    }
}

- (void)checkForUpdates {
    if (self.updateCheckInFlight) return;
    self.updateCheckInFlight = YES;
    self.updateStatusText = @"检查中…";
    self.updateStatusColor = UIColor.secondaryLabelColor;
    [self reloadUpdateRow];

    // 仓库同时发布 rootless / roothide 两种包，tag 不是纯版本号，
    // 因此拉取 Release 列表，取第一个能解析出版本号且带 .deb 的版本。
    NSString *api = [NSString stringWithFormat:@"https://api.github.com/repos/%@/releases?per_page=10", FLEXingGitHubRepository];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:api]];
    request.timeoutInterval = 20.0;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    [request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"FLEXingManager" forHTTPHeaderField:@"User-Agent"];

    // 不要用 sharedSession：某些越狱/网络环境下系统会短暂返回
    // “A data connection is not currently allowed.”（-1020）。
    // 显式允许蜂窝/昂贵网络，并开启 waitsForConnectivity，等系统恢复再发请求。
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration defaultSessionConfiguration];
    configuration.timeoutIntervalForRequest = 20.0;
    configuration.timeoutIntervalForResource = 30.0;
    configuration.allowsCellularAccess = YES;
    configuration.allowsExpensiveNetworkAccess = YES;
    configuration.allowsConstrainedNetworkAccess = YES;
    configuration.waitsForConnectivity = YES;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];

    // 状态直接显示在「检查更新」行右侧，不改导航栏高度。
    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            [session finishTasksAndInvalidate];
            id json = nil;
            if (data.length > 0) {
                json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf.updateCheckInFlight = NO;
                [strongSelf.updateSpinner stopAnimating];

                if (error || ![json isKindOfClass:NSArray.class]) {
                    NSString *reason = nil;
                    if (error) {
                        if (error.code == NSURLErrorDataNotAllowed) {
                            reason = @"系统不允许本 App 使用蜂窝数据（错误 -1020）。\n越狱平台应用通常不会出现在「蜂窝网络」列表中，请改用 Wi-Fi 后重试；或点下方按钮用 Safari 打开 Releases 页面下载。";
                        } else if (error.code == NSURLErrorNotConnectedToInternet) {
                            reason = @"当前设备没有网络连接，请联网后重试。";
                        } else if (error.code == NSURLErrorTimedOut) {
                            reason = @"请求超时，请检查网络或代理设置后重试。";
                        } else if (error.code == NSURLErrorCancelled) {
                            reason = @"检查超时（12 秒内没有收到 GitHub 响应）。请确认网络可用后重试。";
                        } else {
                            reason = error.localizedDescription;
                        }
                    }
                    if (reason.length == 0 && [json isKindOfClass:NSDictionary.class] &&
                        [json[@"message"] isKindOfClass:NSString.class]) {
                        reason = json[@"message"];
                    }
                    [strongSelf showUpdateFailure:reason.length > 0 ? reason : @"GitHub 返回数据格式异常"];
                    return;
                }

                NSDictionary *candidate = nil;
                NSString *candidateVersion = nil;
                for (NSDictionary *release in (NSArray *)json) {
                    if (![release isKindOfClass:NSDictionary.class]) continue;
                    NSString *tag = [release[@"tag_name"] isKindOfClass:NSString.class] ? release[@"tag_name"] : @"";
                    NSString *version = [strongSelf versionFromTag:tag];
                    if (version.length > 0) {
                        candidate = release;
                        candidateVersion = version;
                        break;
                    }
                }

                if (!candidate) {
                    [strongSelf showUpdateFailure:@"没有找到带版本号的 Release"];
                    return;
                }
                [strongSelf presentLatestRelease:candidate version:candidateVersion];
            });
        }];
    [task resume];

    // waitsForConnectivity 在系统持续拒绝联网时可能一直不回调；12 秒后主动取消，
    // 确保行内状态和弹窗一定会给出结果。
    __weak typeof(session) weakSession = session;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.updateCheckInFlight) return;
        [weakSession invalidateAndCancel];
    });
}

- (void)showUpdateFailure:(NSString *)reason {
    self.updateStatusText = @"检查失败，点此重试";
    self.updateStatusColor = UIColor.systemOrangeColor;
    [self reloadUpdateRow];

    NSString *message = [NSString stringWithFormat:@"%@\n\n也可以直接打开 Releases 页面手动下载。",
                         reason.length > 0 ? reason : @"无法从 GitHub 获取版本信息。"];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"检查更新失败"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"打开 Releases 页面" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) { [self openGitHubReleases]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)presentLatestRelease:(NSDictionary *)release version:(NSString *)latest {
    NSString *current = [self normalizedVersion:[self currentVersion]];
    NSString *pageURL = [release[@"html_url"] isKindOfClass:NSString.class] ? release[@"html_url"] : nil;

    if (latest.length == 0) {
        [self showUpdateFailure:@"Release 中没有版本号"];
        return;
    }

    BOOL newer = [latest compare:current options:NSNumericSearch] == NSOrderedDescending;
    if (!newer) {
        self.updateStatusText = [NSString stringWithFormat:@"已是最新版 %@", latest];
        self.updateStatusColor = UIColor.systemGreenColor;
        [self reloadUpdateRow];

        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"已是最新版本"
                             message:[NSString stringWithFormat:@"当前 %@，GitHub 最新 %@。", current, latest]
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"打开 Releases" style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) { [self openGitHubReleases]; }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    // 优先找 GitHub Release 里上传的 .deb 安装包。
    NSString *assetURL = nil;
    NSArray *assets = [release[@"assets"] isKindOfClass:NSArray.class] ? release[@"assets"] : @[];
    for (NSDictionary *asset in assets) {
        if (![asset isKindOfClass:NSDictionary.class]) continue;
        id assetName = asset[@"name"];
        NSString *name = [assetName isKindOfClass:NSString.class]
            ? [(NSString *)assetName lowercaseString] : @"";
        NSString *url = asset[@"browser_download_url"];
        if ([name hasSuffix:@".deb"] && [url isKindOfClass:NSString.class]) {
            assetURL = url;
            break;
        }
    }

    NSString *notes = [release[@"body"] isKindOfClass:NSString.class] ? release[@"body"] : @"";
    if (notes.length > 1200) notes = [[notes substringToIndex:1200] stringByAppendingString:@"…"];
    NSString *message = [NSString stringWithFormat:@"当前 %@ → 最新 %@\n\n%@", current, latest,
                         notes.length > 0 ? notes : @"（该版本没有填写更新说明）"];

    self.updateStatusText = [NSString stringWithFormat:@"发现新版本 %@", latest];
    self.updateStatusColor = UIColor.systemBlueColor;
    [self reloadUpdateRow];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"发现新版本"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    if (assetURL.length > 0) {
        [alert addAction:[UIAlertAction actionWithTitle:@"下载安装包（.deb）" style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) { [self openURLString:assetURL]; }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"打开 Release 页面" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self openURLString:pageURL.length > 0 ? pageURL
                                               : [NSString stringWithFormat:@"https://github.com/%@/releases/latest", FLEXingGitHubRepository]];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
