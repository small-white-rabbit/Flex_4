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
static NSString * const FLEXingAppPathKey = @"path";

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
        ? (self.enabledSwitch.isOn
           ? @"请重启目标应用以加载此配置。"
           : @"FLEX 面板已关闭；该应用的补丁仍按「去广告 / Hook 规则」开关生效。请重启目标应用以应用修改。")
        : @"无法写入偏好设置文件，请检查文件权限。";

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        if (saved) {
            [self.navigationController popViewControllerAnimated:YES];
        }
    }]];

    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionInfo:    return 3;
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

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case FLEXingAppSettingsSectionInfo:
            return @"用于确认目标应用；名称、Bundle ID 与路径由系统安装信息读取。";
        case FLEXingAppSettingsSectionControl:
            return @"启用后目标 App 下次启动会加载 FLEX；「自动打开 FLEX」会直接进入浏览器，否则只安装三指长按手势。";
        case FLEXingAppSettingsSectionRules:
            return @"去广告 / Hook 规则可独立于 FLEX UI 开关。规则保存在共享配置中，目标 App 重启后生效。";
        case FLEXingAppSettingsSectionLaunch:
            return @"FLEX UI 识别控制是否允许选择元素；Hook 引擎和加载时机未单独设置时，跟随「设置」页的全局默认值。";
        case FLEXingAppSettingsSectionNotes:
            return @"备注保存在共享偏好中，下次打开此页面仍可查看。";
        default:
            return nil;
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
    cell.detailTextLabel.numberOfLines = 2;

    if (indexPath.section == FLEXingAppSettingsSectionInfo) {
        if (indexPath.row == 0) {
            cell.textLabel.text = self.applicationInfo[FLEXingAppNameKey] ?: @"未知应用";
            cell.detailTextLabel.text = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
        } else if (indexPath.row == 1) {
            cell.textLabel.text = self.running ? @"运行中" : @"未运行";
            cell.textLabel.textColor = self.running ? UIColor.systemGreenColor : UIColor.labelColor;
            cell.detailTextLabel.text = self.running ? @"已在进程列表中检测到" : @"启用后需重启目标 App";
        } else {
            NSString *path = self.applicationInfo[FLEXingAppPathKey];
            cell.textLabel.text = @"安装路径";
            cell.detailTextLabel.text = path.length ? path : @"—";
        }
        return cell;
    }

    if (indexPath.section == FLEXingAppSettingsSectionControl) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"启用 FLEX";
            cell.detailTextLabel.text = @"仅控制调试面板，不影响补丁";
            cell.accessoryView = self.enabledSwitch;
        } else {
            cell.textLabel.text = @"自动打开 FLEX";
            cell.detailTextLabel.text = @"";
            cell.accessoryView = self.autoShowSwitch;
        }
        return cell;
    }

    if (indexPath.section == FLEXingAppSettingsSectionRules) {
        NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
        if (indexPath.row == 0) {
            cell.textLabel.text = @"去广告 / Hook 规则";
            cell.detailTextLabel.text = @"独立于 FLEX 面板，未设置时默认开启";
            cell.accessoryView = self.patchesSwitch;
        } else if (indexPath.row == 1) {
            NSUInteger count = [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID].count;
            cell.textLabel.text = @"管理规则";
            cell.detailTextLabel.text = count > 0
                ? [NSString stringWithFormat:@"共 %lu 条 · 查看、编辑或启停", (unsigned long)count]
                : @"暂无规则 · 进入后可新建";
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        } else {
            cell.textLabel.text = @"新建规则";
            cell.detailTextLabel.text = @"按用途快速创建元素或方法规则";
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
            cell.detailTextLabel.text = @"";
            cell.accessoryView = self.explorerSwitch;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"Hook 引擎策略";
            cell.detailTextLabel.text = FLEXingHookEngineName(FLEXingGetHookEngine(bundleID));
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        } else {
            cell.textLabel.text = @"FLEX UI 加载时机";
            cell.detailTextLabel.text = FLEXingExplorerLoadTriggerName(FLEXingGetExplorerLoadTrigger(bundleID));
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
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
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";

    if (indexPath.section == FLEXingAppSettingsSectionRules) {
        if (indexPath.row == 1) {
            FLEXingRuleEditorController *editor =
                [[FLEXingRuleEditorController alloc] initForBundle:bundleID];
            [self.navigationController pushViewController:editor animated:YES];
        } else if (indexPath.row == 2) {
            FLEXingQuickRuleViewController *quick =
                [[FLEXingQuickRuleViewController alloc] initWithDefaultBundleID:bundleID];
            [self.navigationController pushViewController:quick animated:YES];
        }
        return;
    }

    if (indexPath.section == FLEXingAppSettingsSectionLaunch) {
        if (indexPath.row == 1) [self pickHookEngine];
        else if (indexPath.row == 2) [self pickLoadTrigger];
    }
}

- (void)pickHookEngine {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    FLEXingHookEngine current = FLEXingGetHookEngine(bundleID);

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"Hook 引擎策略"
                         message:@"选择此应用的去广告规则执行方式"
                  preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSInteger index = 0; index <= 2; index++) {
        FLEXingHookEngine engine = (FLEXingHookEngine)index;
        NSString *name = FLEXingHookEngineName(engine);
        NSString *title = current == engine ? [NSString stringWithFormat:@"✓ %@", name] : name;
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            FLEXingSaveHookEngine(bundleID, engine);
            [self.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)pickLoadTrigger {
    NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
    FLEXingExplorerLoadTrigger current = FLEXingGetExplorerLoadTrigger(bundleID);

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"FLEX UI 加载时机"
                         message:@"方案A：UIWindow 就绪时加载（默认）\n方案B：首次手势触发时懒加载（节省内存）"
                  preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray<NSNumber *> *options = @[@(FLEXingExplorerLoadTriggerWindowReady),
                                     @(FLEXingExplorerLoadTriggerGesture)];
    for (NSNumber *key in options) {
        FLEXingExplorerLoadTrigger trigger = (FLEXingExplorerLoadTrigger)key.integerValue;
        NSString *name = FLEXingExplorerLoadTriggerName(trigger);
        NSString *title = current == trigger ? [NSString stringWithFormat:@"✓ %@", name] : name;
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            FLEXingSaveExplorerLoadTrigger(bundleID, trigger);
            [self.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == FLEXingAppSettingsSectionNotes) {
        return 180.0;
    }
    if (indexPath.section == FLEXingAppSettingsSectionInfo && indexPath.row == 2) {
        return 74.0;
    }
    if (indexPath.section == FLEXingAppSettingsSectionRules && indexPath.row > 0) {
        return 58.0;
    }
    return 52.0;
}

@end
