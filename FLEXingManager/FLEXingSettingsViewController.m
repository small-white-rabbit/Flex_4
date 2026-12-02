//
//  FLEXingSettingsViewController.m
//  FLEXingManager
//

#import "FLEXingSettingsViewController.h"
#import "FLEXingAppsViewController.h"
#import "FLEXingSubscriptionsViewController.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Patches/FLEXingRuleStore.h"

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
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    [self.tableView reloadData];
}

#pragma mark - Data helpers

- (NSUInteger)enabledApplicationCount {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSDictionary *applications = preferences[@"Applications"];
    if (![applications isKindOfClass:NSDictionary.class]) return 0;

    NSUInteger count = 0;
    for (NSString *bundleIdentifier in applications) {
        NSDictionary *settings = applications[bundleIdentifier];
        if (![settings isKindOfClass:NSDictionary.class]) continue;
        NSNumber *enabled = settings[@"Enabled"];
        if ([enabled respondsToSelector:@selector(boolValue)] && enabled.boolValue) count += 1;
    }
    return count;
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Actions

- (void)pickDefaultHookEngine {
    FLEXingHookEngine current = FLEXingGetDefaultHookEngine();
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"默认 Hook 引擎策略"
                         message:@"应用未单独配置时使用"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    for (NSInteger index = 0; index <= 2; index++) {
        FLEXingHookEngine engine = (FLEXingHookEngine)index;
        NSString *name = FLEXingHookEngineName(engine);
        NSString *title = current == engine ? [NSString stringWithFormat:@"✓ %@", name] : name;
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            FLEXingSaveDefaultHookEngine(engine);
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:1]
                         withRowAnimation:UITableViewRowAnimationAutomatic];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)pickDefaultLoadTrigger {
    FLEXingExplorerLoadTrigger current = FLEXingGetDefaultExplorerLoadTrigger();
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"默认 FLEX UI 加载时机"
                         message:@"应用未单独配置时使用"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    NSArray<NSNumber *> *options = @[@(FLEXingExplorerLoadTriggerWindowReady),
                                     @(FLEXingExplorerLoadTriggerGesture)];
    for (NSNumber *key in options) {
        FLEXingExplorerLoadTrigger trigger = (FLEXingExplorerLoadTrigger)key.integerValue;
        NSString *name = FLEXingExplorerLoadTriggerName(trigger);
        NSString *title = current == trigger ? [NSString stringWithFormat:@"✓ %@", name] : name;
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            FLEXingSaveDefaultExplorerLoadTrigger(trigger);
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:1]
                         withRowAnimation:UITableViewRowAnimationAutomatic];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)copyPath:(NSString *)path {
    if (path.length == 0) return;
    UIPasteboard.generalPasteboard.string = path;
    [self showAlert:@"路径已复制" message:path];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"应用加载";
        case 1: return @"默认规则配置";
        case 2: return @"数据与诊断";
        case 3: return @"关于";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"设置项已合并进本 App：在这里管理哪些应用加载 FLEX，不再需要打开系统「设置」。";
    }
    if (section == 1) {
        return @"这里只影响没有单独配置的应用；单个应用的配置可在「应用管理 → 应用详情」中覆盖。";
    }
    if (section == 2) {
        return @"路径由 roothide jbroot 运行时解析，与注入侧读写同一份文件。点击可复制。订阅源、导入与导出也在这里进入。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 1;
        case 1: return 2;
        case 2: return 4;
        case 3: return 2;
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
    cell.detailTextLabel.numberOfLines = 2;
    cell.textLabel.numberOfLines = 1;

    if (indexPath.section == 0) {
        NSUInteger enabled = [self enabledApplicationCount];
        cell.textLabel.text = @"应用管理";
        cell.detailTextLabel.text = enabled > 0
            ? [NSString stringWithFormat:@"已启用 %lu 个应用 · 点开可开关或配置", (unsigned long)enabled]
            : @"尚未启用任何应用 · 先去勾选需要加载 FLEX 的应用";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    if (indexPath.section == 1) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Hook 引擎策略";
            cell.detailTextLabel.text = FLEXingHookEngineName(FLEXingGetDefaultHookEngine());
        } else {
            cell.textLabel.text = @"FLEX UI 加载时机";
            cell.detailTextLabel.text = FLEXingExplorerLoadTriggerName(FLEXingGetDefaultExplorerLoadTrigger());
        }
        return cell;
    }

    if (indexPath.section == 2) {
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (indexPath.row == 0) {
            NSUInteger localCount = [[FLEXingRuleStore sharedStore] allLocalRules].count;
            NSUInteger subscribedCount = [[FLEXingRuleStore sharedStore] allSubscribedRules].count;
            cell.textLabel.text = @"规则数量";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"本地 %lu 条 · 订阅缓存 %lu 条",
                                         (unsigned long)localCount, (unsigned long)subscribedCount];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"本地规则文件";
            cell.detailTextLabel.text = [FLEXingRuleStore localRulesPath];
        } else if (indexPath.row == 2) {
            cell.textLabel.text = @"偏好设置文件";
            cell.detailTextLabel.text = FLEXingPreferencesPath();
        } else {
            cell.textLabel.text = @"订阅与导入";
            cell.detailTextLabel.text = @"管理 HTTPS 订阅源，导入或导出规则";
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }

    if (indexPath.row == 0) {
        NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"1.0.4";
        cell.textLabel.text = @"版本";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"FLEXing Manager %@ · FlexPatch", version];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        cell.textLabel.text = @"使用说明";
        cell.detailTextLabel.text = @"启用应用 → 重启目标应用 → FLEX 自动显示";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0) {
        [self.navigationController pushViewController:[[FLEXingAppsViewController alloc] init] animated:YES];
        return;
    }

    if (indexPath.section == 1) {
        if (indexPath.row == 0) [self pickDefaultHookEngine];
        else [self pickDefaultLoadTrigger];
        return;
    }

    if (indexPath.section == 2) {
        if (indexPath.row == 1) [self copyPath:[FLEXingRuleStore localRulesPath]];
        else if (indexPath.row == 2) [self copyPath:FLEXingPreferencesPath()];
        else if (indexPath.row == 3) {
            [self.navigationController pushViewController:
                [[FLEXingSubscriptionsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped]
                                             animated:YES];
        }
        return;
    }

    if (indexPath.row == 1) {
        [self showAlert:@"使用说明"
                 message:@"1. 在「首页 → 选择目标应用」勾选需要加载 FLEX 的应用。\n"
                         @"2. 从后台彻底退出目标应用并重新打开。\n"
                         @"3. 启动后 FLEX 工具栏会自动显示；若未显示，三指长按屏幕约 0.5 秒呼出。\n"
                         @"4. 「规则」页的规则会在目标应用下次启动时加载，修改后需要重启目标应用。\n"
                         @"5. 订阅源与导入的规则会自动合并，本地规则优先。"];
    }
}

@end
