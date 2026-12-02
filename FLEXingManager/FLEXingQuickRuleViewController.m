//
//  FLEXingQuickRuleViewController.m
//  FLEXingManager
//

#import "FLEXingQuickRuleViewController.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Patches/FLEXingRuleEditorController.h"

typedef NS_ENUM(NSInteger, FLEXingQuickRuleType) {
    // 先填元素、再选类型：未选择时不给默认值，避免误保存成“隐藏视图”。
    FLEXingQuickRuleTypeNone = -1,
    FLEXingQuickRuleTypeHiddenView = 0,
    FLEXingQuickRuleTypeAlphaView,
    FLEXingQuickRuleTypeDisableInteraction,
    FLEXingQuickRuleTypeSkipMethod,
    FLEXingQuickRuleTypeCustom,
};

// 顺序即操作顺序：目标应用 → 目标元素 → 规则用途 → 保存。
typedef NS_ENUM(NSInteger, FLEXingQuickSection) {
    FLEXingQuickSectionApp = 0,
    FLEXingQuickSectionTarget,
    FLEXingQuickSectionType,
    FLEXingQuickSectionAppConfig,
    FLEXingQuickSectionSave,
};

static const NSInteger FLEXingQuickFieldTagClass = 100;
static const NSInteger FLEXingQuickFieldTagSelector = 101;
static const NSInteger FLEXingQuickFieldTagTypeEncoding = 102;

#pragma mark - App picker

@interface FLEXingRuleAppPickerViewController : UITableViewController <UISearchResultsUpdating>
@property (nonatomic, copy) void (^onPick)(NSString *bundleIdentifier, NSString *displayName);
@property (nonatomic, copy) NSArray<FLEXingAppInfo *> *allApplications;
@property (nonatomic, copy) NSArray<FLEXingAppInfo *> *visibleApplications;
@property (nonatomic, copy) NSString *query;
@end

@implementation FLEXingRuleAppPickerViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择应用";
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;

    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = @"搜索应用或 Bundle ID";
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<FLEXingAppInfo *> *applications = [FLEXingAppEnumerator installedApplications] ?: @[];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.allApplications = applications;
            strongSelf.visibleApplications = applications;
            [strongSelf.tableView reloadData];
        });
    });
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *needle = [searchController.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    self.query = needle;
    if (needle.length == 0) {
        self.visibleApplications = self.allApplications;
    } else {
        NSMutableArray *filtered = [NSMutableArray array];
        for (FLEXingAppInfo *application in self.allApplications) {
            NSString *haystack = [NSString stringWithFormat:@"%@ %@",
                                  application.displayName ?: @"", application.bundleIdentifier ?: @""].lowercaseString;
            if ([haystack containsString:needle]) [filtered addObject:application];
        }
        self.visibleApplications = filtered;
    }
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"已安装应用" : @"其他";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return self.visibleApplications.count ?: 1;
    return 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"AppCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"AppCell"];
    }
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;

    if (indexPath.section == 1) {
        cell.textLabel.text = @"手动输入 Bundle ID";
        cell.textLabel.textColor = UIColor.systemBlueColor;
        cell.detailTextLabel.text = @"用于未安装或未扫描到的应用";
        return cell;
    }

    if (self.visibleApplications.count == 0) {
        cell.textLabel.text = self.allApplications.count == 0 ? @"正在扫描应用…" : @"没有匹配的应用";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    FLEXingAppInfo *application = self.visibleApplications[(NSUInteger)indexPath.row];
    cell.textLabel.text = application.displayName;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.text = application.bundleIdentifier;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0 && self.visibleApplications.count > 0) {
        FLEXingAppInfo *application = self.visibleApplications[(NSUInteger)indexPath.row];
        [self pickBundleID:application.bundleIdentifier name:application.displayName];
        return;
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"输入 Bundle ID"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"com.example.app";
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.keyboardType = UIKeyboardTypeURL;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *bundleIdentifier = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (bundleIdentifier.length == 0) return;
        [self pickBundleID:bundleIdentifier name:bundleIdentifier];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)pickBundleID:(NSString *)bundleIdentifier name:(NSString *)name {
    if (self.onPick) self.onPick(bundleIdentifier, name);
    [self.navigationController popViewControllerAnimated:YES];
}

@end

#pragma mark - Quick rule

@interface FLEXingQuickRuleViewController ()

@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy) NSString *appDisplayName;
@property (nonatomic, assign) FLEXingQuickRuleType ruleType;

@property (nonatomic, strong) UITextField *classNameField;
@property (nonatomic, strong) UITextField *selectorField;
@property (nonatomic, strong) UITextField *typeEncodingField;
@property (nonatomic, strong) UISwitch *abiSwitch;

@end

@implementation FLEXingQuickRuleViewController

- (instancetype)initWithDefaultBundleID:(NSString *)bundleID {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _bundleIdentifier = [bundleID copy] ?: @"";
        _appDisplayName = [_bundleIdentifier copy] ?: @"";
        _ruleType = FLEXingQuickRuleTypeNone;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"快速新建规则";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;

    self.classNameField = [self makeTextFieldWithTag:FLEXingQuickFieldTagClass
                                         placeholder:@"例如 UIView / UILabel"];
    self.selectorField = [self makeTextFieldWithTag:FLEXingQuickFieldTagSelector
                                        placeholder:@"例如 viewDidLoad"];
    self.typeEncodingField = [self makeTextFieldWithTag:FLEXingQuickFieldTagTypeEncoding
                                           placeholder:@"v16@0:8"];

    self.abiSwitch = [[UISwitch alloc] init];
    self.abiSwitch.on = YES;
}

- (UITextField *)makeTextFieldWithTag:(NSInteger)tag placeholder:(NSString *)placeholder {
    UITextField *field = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 190, 32)];
    field.tag = tag;
    field.placeholder = placeholder;
    field.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    field.textAlignment = NSTextAlignmentRight;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.keyboardType = UIKeyboardTypeASCIICapable;
    field.returnKeyType = UIReturnKeyDone;
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    [field addTarget:self action:@selector(fieldChanged:) forControlEvents:UIControlEventEditingChanged];
    return field;
}

- (void)fieldChanged:(UITextField *)sender {
    // 文本直接保存在控件里，保存时统一读取。
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 5; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case FLEXingQuickSectionApp: return @"① 目标应用";
        case FLEXingQuickSectionTarget: return @"② 目标元素";
        case FLEXingQuickSectionType:
            return self.ruleType == FLEXingQuickRuleTypeNone ? @"③ 规则用途（必选）" : @"③ 规则用途";
        case FLEXingQuickSectionAppConfig: return @"④ 应用配置";
        case FLEXingQuickSectionSave: return nil;
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == FLEXingQuickSectionApp) {
        return @"不知道元素类名？点「在目标 App 中选取元素」，目标 App 会自动打开 FLEX，选中元素后点右上角「＋ 添加到规则」，回到本 App 规则会自动导入。";
    }
    if (section == FLEXingQuickSectionTarget) {
        if (self.ruleType == FLEXingQuickRuleTypeSkipMethod) {
            return @"方法规则需要填写 selector 与 typeEncoding。typeEncoding 可在目标 App 的 FLEX 面板 → FlexPatch 规则 → 从 Explorer 选取方法时自动填入；默认 v16@0:8 表示无返回值、无参数的方法。";
        }
        return @"只需要填写类名，例如 UILabel、UIButton 或广告 SDK 的自定义视图类。selector / typeEncoding 仅在选择「跳过方法」时使用，可以先留空。";
    }
    if (section == FLEXingQuickSectionType) {
        if (self.ruleType == FLEXingQuickRuleTypeNone) {
            return @"元素填好后再选择要对它做什么：隐藏、透明、禁用交互，或跳过某个方法。";
        }
        return @"用途决定这条规则对上面的目标元素执行什么动作。";
    }
    if (section == FLEXingQuickSectionAppConfig) {
        return @"这些是目标应用内部的执行配置，和规则一起保存。改动后需要重启目标应用生效。";
    }
    if (section == FLEXingQuickSectionSave) {
        return @"保存后需从后台彻底退出目标应用并重新打开才会生效。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        // 应用 + 「在目标 App 中选取元素」
        case FLEXingQuickSectionApp: return 2;
        // 固定 4 行，行数不随类型变化，避免选择类型时动态改行数。
        case FLEXingQuickSectionTarget: return 4;
        case FLEXingQuickSectionType: return 5;
        // Hook 引擎策略 + FLEX UI 加载时机
        case FLEXingQuickSectionAppConfig: return 2;
        case FLEXingQuickSectionSave: return 1;
        default: return 0;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == FLEXingQuickSectionApp) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        if (indexPath.row == 1) {
            cell.textLabel.text = @"在目标 App 中选取元素";
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.detailTextLabel.text = @"自动打开 FLEX，选中元素后点「＋ 添加到规则」";
            cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        cell.textLabel.text = self.appDisplayName.length ? self.appDisplayName : @"选择应用";
        cell.detailTextLabel.text = self.bundleIdentifier.length ? self.bundleIdentifier : @"必须指定规则生效的应用";
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    if (indexPath.section == FLEXingQuickSectionAppConfig) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
        BOOL hasBundle = self.bundleIdentifier.length > 0;
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Hook 引擎策略";
            cell.detailTextLabel.text = hasBundle ? FLEXingHookEngineName(FLEXingGetHookEngine(self.bundleIdentifier)) : @"先选应用";
        } else {
            cell.textLabel.text = @"FLEX UI 加载时机";
            cell.detailTextLabel.text = hasBundle ? FLEXingExplorerLoadTriggerName(FLEXingGetExplorerLoadTrigger(self.bundleIdentifier)) : @"先选应用";
        }
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    if (indexPath.section == FLEXingQuickSectionType) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        NSArray<NSString *> *titles = @[
            @"隐藏视图元素",
            @"透明视图元素",
            @"禁用元素交互",
            @"跳过方法（高级）",
            @"自定义完整编辑",
        ];
        NSArray<NSString *> *subtitles = @[
            @"className → hidden = YES，保留占位",
            @"className → alpha = 0 且禁用交互",
            @"className → userInteractionEnabled = NO",
            @"className + selector + typeEncoding → skip",
            @"打开完整规则编辑器，逐步配置",
        ];
        cell.textLabel.text = titles[(NSUInteger)indexPath.row];
        cell.detailTextLabel.text = subtitles[(NSUInteger)indexPath.row];
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.numberOfLines = 2;
        cell.accessoryType = (self.ruleType == (FLEXingQuickRuleType)indexPath.row)
            ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        cell.textLabel.textColor = UIColor.labelColor;
        return cell;
    }

    if (indexPath.section == FLEXingQuickSectionSave) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = self.ruleType == FLEXingQuickRuleTypeCustom ? @"继续完整编辑" : @"保存规则";
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
        cell.textLabel.textColor = UIColor.systemBlueColor;
        return cell;
    }

    // Target：固定 4 行，保证行数不随规则用途变化。
    if (indexPath.row == 0) {
        self.classNameField.placeholder = @"例如 UIView";
        return [self textFieldCellWithTitle:@"类名" field:self.classNameField];
    }
    if (indexPath.row == 1) {
        self.selectorField.placeholder = @"例如 viewDidLoad";
        return [self textFieldCellWithTitle:@"selector" field:self.selectorField];
    }
    if (indexPath.row == 2) {
        self.typeEncodingField.placeholder = @"v16@0:8";
        return [self textFieldCellWithTitle:@"typeEncoding" field:self.typeEncodingField];
    }
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = @"ABI 已验证";
    cell.detailTextLabel.text = @"仅方法规则使用；关闭后不会安装，只保存草稿";
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.accessoryView = self.abiSwitch;
    return cell;
}

- (UITableViewCell *)textFieldCellWithTitle:(NSString *)title field:(UITextField *)field {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.accessoryView = field;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == FLEXingQuickSectionApp) {
        if (indexPath.row == 1) {
            [self startElementPick];
            return;
        }
        FLEXingRuleAppPickerViewController *picker = [[FLEXingRuleAppPickerViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        __weak typeof(self) weakSelf = self;
        picker.onPick = ^(NSString *bundleIdentifier, NSString *displayName) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.bundleIdentifier = bundleIdentifier;
            strongSelf.appDisplayName = displayName;
            [strongSelf.tableView reloadData];
        };
        [self.navigationController pushViewController:picker animated:YES];
        return;
    }

    if (indexPath.section == FLEXingQuickSectionAppConfig) {
        if (self.bundleIdentifier.length == 0) {
            [self showAlert:@"请先选择目标应用" message:@"应用配置是按 App 保存的，请先在上面选择要应用规则的应用。"];
            return;
        }
        if (indexPath.row == 0) {
            [self pickHookEngine];
        } else {
            [self pickLoadTrigger];
        }
        return;
    }

    if (indexPath.section == FLEXingQuickSectionType) {
        // 选择类型只改状态并整体刷新：不调用 reloadSections 做局部动画更新，
        // 避免 insetGrouped 在键盘弹出/单元格复用期间做动画导致卡死或闪退。
        [self.view endEditing:YES];
        self.ruleType = (FLEXingQuickRuleType)indexPath.row;
        [self.tableView reloadData];
        return;
    }

    if (indexPath.section == FLEXingQuickSectionSave) {
        [self saveTapped];
    }
}

#pragma mark - 应用配置 / 在目标 App 中选取元素

- (void)pickHookEngine {
    NSString *bundleID = self.bundleIdentifier;
    FLEXingHookEngine current = FLEXingGetHookEngine(bundleID);

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"Hook 引擎策略"
                         message:@"决定规则的执行方式"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    for (NSInteger index = 0; index <= 2; index++) {
        FLEXingHookEngine engine = (FLEXingHookEngine)index;
        NSString *name = FLEXingHookEngineName(engine);
        NSString *title = current == engine ? [NSString stringWithFormat:@"✓ %@", name] : name;
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            FLEXingSaveHookEngine(bundleID, engine);
            [self.tableView reloadData];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)pickLoadTrigger {
    NSString *bundleID = self.bundleIdentifier;
    FLEXingExplorerLoadTrigger current = FLEXingGetExplorerLoadTrigger(bundleID);

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"FLEX UI 加载时机"
                         message:@"决定目标应用里 FLEX 面板何时加载"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    for (NSInteger index = 0; index <= 1; index++) {
        FLEXingExplorerLoadTrigger trigger = (FLEXingExplorerLoadTrigger)index;
        NSString *name = FLEXingExplorerLoadTriggerName(trigger);
        NSString *title = current == trigger ? [NSString stringWithFormat:@"✓ %@", name] : name;
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            FLEXingSaveExplorerLoadTrigger(bundleID, trigger);
            [self.tableView reloadData];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

// 独立 App 看不到目标 App 的视图层级，只能把“去选取”的意图写进共享偏好，
// 由目标 App 启动时的 tweak 读取并自动打开 FLEX 选取器。
- (void)startElementPick {
    if (self.bundleIdentifier.length == 0) {
        [self showAlert:@"请先选择目标应用" message:@"选取元素必须在目标应用内进行，请先选择要应用规则的应用。"];
        return;
    }

    // 选取依赖目标 App 内加载 FLEX UI，这里顺手启用（不自动弹出）。
    NSString *adjustments = FLEXingSettingsForBundle(self.bundleIdentifier)[@"Adjustments"] ?: @"";
    FLEXingSaveSettingsForBundle(self.bundleIdentifier, YES, NO, adjustments);

    if (!FLEXingRequestElementPick(self.bundleIdentifier)) {
        [self showAlert:@"无法写入选取请求" message:@"共享偏好目录不可写，请确认本 App 的越狱权限（entitlements）是否生效。"];
        return;
    }

    NSString *name = self.appDisplayName.length ? self.appDisplayName : self.bundleIdentifier;
    if ([self openApplicationWithBundleID:self.bundleIdentifier]) {
        [self showAlert:@"已发送选取请求"
                message:[NSString stringWithFormat:@"正在打开「%@」。在目标应用里选中元素，点右上角「＋ 添加到规则」；回到本 App 后规则会自动出现在列表里。", name]];
    } else {
        [self showAlert:@"已准备就绪"
                message:[NSString stringWithFormat:@"请在 5 分钟内手动打开「%@」，FLEX 会自动进入选取模式；选完点「＋ 添加到规则」，回到本 App 规则会自动导入。", name]];
    }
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

#pragma mark - Save

- (void)saveTapped {
    if (self.bundleIdentifier.length == 0) {
        [self showAlert:@"请选择目标应用" message:@"规则必须绑定一个应用，保存后才会在该应用启动时加载。"];
        return;
    }

    NSString *className = [self.classNameField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (className.length == 0) {
        [self showAlert:@"请填写类名" message:@"元素规则填写 UIView 等类名；方法规则填写声明该方法的类名。"];
        return;
    }

    if (self.ruleType == FLEXingQuickRuleTypeNone) {
        [self showAlert:@"请选择规则用途" message:@"向下滚动到「③ 规则用途」，选择这条规则要对目标元素做什么。"];
        return;
    }

    if (self.ruleType == FLEXingQuickRuleTypeCustom) {
        FLEXingRule *draft = [self draftCustomRuleWithClassName:className];
        FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
            initWithRule:draft bundleID:self.bundleIdentifier isNew:YES];
        __weak typeof(self) weakSelf = self;
        detail.onSaved = ^(FLEXingRule *rule) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (strongSelf.onSaved) strongSelf.onSaved(rule);
            [strongSelf removeSelfFromNavigationStack];
        };
        [self.navigationController pushViewController:detail animated:YES];
        return;
    }

    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:self.bundleIdentifier];
    rule.enabled = YES;

    switch (self.ruleType) {
        case FLEXingQuickRuleTypeHiddenView:
            rule.layer = FLEXingRuleLayerL2;
            rule.action = FLEXingRuleActionHidden;
            rule.installPhase = FLEXingRuleInstallPhaseOnViewAppear;
            rule.className = className;
            rule.name = [NSString stringWithFormat:@"隐藏 %@", className];
            break;

        case FLEXingQuickRuleTypeAlphaView:
            rule.layer = FLEXingRuleLayerL2;
            rule.action = FLEXingRuleActionAlphaZero;
            rule.installPhase = FLEXingRuleInstallPhaseOnViewAppear;
            rule.className = className;
            rule.name = [NSString stringWithFormat:@"透明 %@", className];
            break;

        case FLEXingQuickRuleTypeDisableInteraction:
            rule.layer = FLEXingRuleLayerL2;
            rule.action = FLEXingRuleActionDisableInteraction;
            rule.installPhase = FLEXingRuleInstallPhaseOnViewAppear;
            rule.className = className;
            rule.name = [NSString stringWithFormat:@"禁用交互 %@", className];
            break;

        case FLEXingQuickRuleTypeSkipMethod: {
            NSString *selector = [self.selectorField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (selector.length == 0) {
                [self showAlert:@"请填写 selector" message:@"方法规则需要 selector，例如 viewDidLoad。"];
                return;
            }
            NSString *typeEncoding = [self.typeEncodingField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (typeEncoding.length == 0) typeEncoding = @"v16@0:8";

            rule.layer = FLEXingRuleLayerL1;
            rule.action = FLEXingRuleActionSkip;
            rule.className = className;
            rule.selector = selector;
            rule.typeEncoding = typeEncoding;
            rule.abiValidated = self.abiSwitch.isOn;
            rule.name = [NSString stringWithFormat:@"跳过 %@.%@", className, selector];
            break;
        }

        default:
            break;
    }

    // 同目标（bundle + 去重键）已存在时复用原 UUID，避免主页出现重复规则。
    for (FLEXingRule *existing in [[FLEXingRuleStore sharedStore] localRulesForBundle:self.bundleIdentifier]) {
        if ([[existing deduplicationKey] isEqualToString:[rule deduplicationKey]]) {
            rule.ruleUUID = existing.ruleUUID;
            break;
        }
    }

    NSError *error = nil;
    BOOL saved = [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&error];
    if (!saved) {
        // 错误描述里已经带上每条候选路径各自失败的原因。
        NSString *message = error.localizedDescription ?: @"规则文件写入失败，请检查越狱目录权限。";
        if ([error.domain isEqualToString:@"com.roothide.flexpatch.rulestore"]) {
            message = [message stringByAppendingString:@"\n\n若两条路径都提示没有权限，说明当前进程访问不了越狱共享目录：请改在桌面「FLEXing」App 里新建规则，或把这段文字发给开发者。"];
        }
        [self showAlert:@"保存失败" message:message];
        return;
    }

    if (self.onSaved) self.onSaved(rule);

    NSString *message = FLEXingIsBundleEnabled(self.bundleIdentifier)
        ? @"需要从后台彻底退出目标应用并重新打开，规则才会加载。"
        : @"规则已保存。补丁只受「去广告 / Hook 规则」开关控制，「启用 FLEX」只影响调试面板；"
          @"从后台彻底退出目标应用再打开即可生效。如需打开 FLEX 面板，请到「首页 → 选择目标应用」勾选该应用。";
    __weak typeof(self) weakSelf = self;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"规则已保存"
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf.navigationController popViewControllerAnimated:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (FLEXingRule *)draftCustomRuleWithClassName:(NSString *)className {
    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:self.bundleIdentifier];
    rule.className = className;
    rule.name = [NSString stringWithFormat:@"%@ 规则", className];
    rule.layer = FLEXingRuleLayerL2;
    rule.action = FLEXingRuleActionHidden;
    rule.installPhase = FLEXingRuleInstallPhaseOnViewAppear;
    return rule;
}

- (void)removeSelfFromNavigationStack {
    UINavigationController *navigationController = self.navigationController;
    if (!navigationController) return;

    NSMutableArray<UIViewController *> *stack = [navigationController.viewControllers mutableCopy];
    [stack removeObject:self];
    [navigationController setViewControllers:stack animated:NO];
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
