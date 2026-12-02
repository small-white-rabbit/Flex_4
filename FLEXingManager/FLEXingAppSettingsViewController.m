//
//  FLEXingAppSettingsViewController.m
//  FLEXingManager
//

#import "FLEXingAppSettingsViewController.h"
#import <UIKit/UIKit.h>
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Patches/FLEXingRuleEditorController.h"
#import "FLEXingQuickRuleViewController.h"

static NSString * const FLEXingAppNameKey = @"name";
static NSString * const FLEXingAppBundleIDKey = @"bundleIdentifier";
static NSString * const FLEXingAppPathKey = @"path";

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

    self.title = self.applicationInfo[FLEXingAppNameKey] ?: @"App";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSave target:self action:@selector(saveSettings)];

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
}

- (void)saveSettings {
    NSString *bundleIdentifier = self.applicationInfo[FLEXingAppBundleIDKey];
    BOOL saved = FLEXingSaveSettingsForBundle(bundleIdentifier, self.enabledSwitch.isOn, self.autoShowSwitch.isOn, self.adjustmentsTextView.text ?: @"");

    NSString *title = saved ? @"Saved" : @"Could Not Save";
    NSString *message = saved ? @"Restart the target app to load this FLEXing profile." : @"The preferences file could not be written.";

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        if (saved) {
            [self.navigationController popViewControllerAnimated:YES];
        }
    }]];

    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5; // Application / FLEX launch / FlexPatch 配置 / Saved adjustments / FlexPatch 规则
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 3;
        case 1: return 2;
        case 2: return 4;
        case 3: return 1;
        case 4: return 2;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"Application";
        case 1: return @"FLEX launch";
        case 2: return @"FlexPatch 配置";
        case 3: return @"Saved adjustments";
        case 4: return @"FlexPatch 规则";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 1) {
        return @"Enabled apps load FLEX on next launch. Auto Show opens the FLEX browser automatically instead of only installing gestures.";
    }
    if (section == 2) {
        return @"去广告规则与 FLEX UI 识别可独立于 FLEX 加载开关。Hook 引擎和加载时机不设置时跟随「设置」页的全局默认值。";
    }
    if (section == 3) {
        return @"Use this field to store notes, selectors, class names, offsets, or adjustment details you want available next time this app starts.";
    }
    if (section == 4) {
        return @"在此管理针对该 App 的去广告 / Hook 规则，规则写入共享配置，目标 App 重启后生效。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *identifier = indexPath.section == 3 ? @"TextViewCell" : @"SettingsCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        UITableViewCellStyle style = indexPath.section == 0 ? UITableViewCellStyleSubtitle : UITableViewCellStyleValue1;
        cell = [[UITableViewCell alloc] initWithStyle:style reuseIdentifier:identifier];
    }

    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.numberOfLines = 2;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = self.applicationInfo[FLEXingAppNameKey] ?: @"Unknown";
            cell.detailTextLabel.text = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
        } else if (indexPath.row == 1) {
            cell.textLabel.text = self.running ? @"Running" : @"Not running";
            cell.detailTextLabel.text = self.running ? @"Detected in process list" : @"Enable then restart app";
        } else {
            NSString *path = self.applicationInfo[FLEXingAppPathKey];
            cell.textLabel.text = @"Path";
            cell.detailTextLabel.text = path.length ? path : @"—";
        }
        return cell;
    }

    if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Enable FLEX";
            cell.detailTextLabel.text = @"";
            cell.accessoryView = self.enabledSwitch;
        } else {
            cell.textLabel.text = @"Auto Show FLEX";
            cell.detailTextLabel.text = @"";
            cell.accessoryView = self.autoShowSwitch;
        }
        return cell;
    }

    if (indexPath.section == 2) {
        NSString *bundleID = self.applicationInfo[FLEXingAppBundleIDKey] ?: @"";
        if (indexPath.row == 0) {
            cell.textLabel.text = @"去广告 / Hook 规则";
            cell.detailTextLabel.text = @"";
            cell.accessoryView = self.patchesSwitch;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"FLEX UI 识别";
            cell.detailTextLabel.text = @"";
            cell.accessoryView = self.explorerSwitch;
        } else if (indexPath.row == 2) {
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

    if (indexPath.section == 4) {
        cell.textLabel.text = indexPath.row == 0 ? @"管理规则 →" : @"新建补丁 →";
        cell.detailTextLabel.text = indexPath.row == 0 ? @"查看 / 编辑该应用的全部规则" : @"快速新建元素或方法规则";
        cell.textLabel.textColor = UIColor.systemBlueColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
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

    if (indexPath.section == 2 && indexPath.row == 2) {
        [self pickHookEngine];
        return;
    }
    if (indexPath.section == 2 && indexPath.row == 3) {
        [self pickLoadTrigger];
        return;
    }

    if (indexPath.section == 4) {
        if (indexPath.row == 0) {
            FLEXingRuleEditorController *editor =
                [[FLEXingRuleEditorController alloc] initForBundle:bundleID];
            [self.navigationController pushViewController:editor animated:YES];
        } else {
            FLEXingQuickRuleViewController *quick =
                [[FLEXingQuickRuleViewController alloc] initWithDefaultBundleID:bundleID];
            [self.navigationController pushViewController:quick animated:YES];
        }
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
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:2]
                         withRowAnimation:UITableViewRowAnimationAutomatic];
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
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:2]
                         withRowAnimation:UITableViewRowAnimationAutomatic];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 3) {
        return 180.0;
    }
    if (indexPath.section == 0 && indexPath.row == 2) {
        return 74.0;
    }
    if (indexPath.section == 4) {
        return 62.0;
    }
    return 52.0;
}

@end
