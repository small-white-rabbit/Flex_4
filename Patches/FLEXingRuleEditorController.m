//
//  FLEXingRuleEditorController.m
//  FlexPatch
//

#import "FLEXingRuleEditorController.h"
#import <UIKit/UIKit.h>
#import "FLEXingRuleStore.h"
#import "FLEXingRuleInstaller.h"
#if FLEXING_MANAGER_APP
#import "../FLEXingManager/FLEXingQuickRuleViewController.h"
#endif
#import "FLEXingUnitEngine.h"
#import "FLEXingLaunchGuard.h"
#import "FLEXingSubscriptionManager.h"
#import "FLEXingMethodPickerController.h"
#import "Shared/FLEXingAppConfig.h"
#import "FLEXingHitStats.h"
#import <CoreFoundation/CoreFoundation.h>

// 命中时间戳是 CFAbsoluteTime，这里换算成"多久之前"。
static NSString *FLEXingHitAgeText(NSTimeInterval lastHitTime) {
    if (lastHitTime <= 0) return @"未命中";
    NSTimeInterval delta = CFAbsoluteTimeGetCurrent() - lastHitTime;
    if (delta < 0) delta = 0;
    if (delta < 60) return @"刚刚";
    if (delta < 3600) return [NSString stringWithFormat:@"%ld 分钟前", (long)(delta / 60)];
    if (delta < 86400) return [NSString stringWithFormat:@"%ld 小时前", (long)(delta / 3600)];
    return [NSString stringWithFormat:@"%ld 天前", (long)(delta / 86400)];
}

// 这三个动作都复用 adFilterKeys 字段：FilterAdItems 是 KVC 键，
// AutoCleanAdSubviews 是类名关键词，BlockAdHosts 是域名关键词。
static BOOL FLEXingActionUsesAdKeys(FLEXingRuleAction action) {
    return (action == FLEXingRuleActionFilterAdItems ||
            action == FLEXingRuleActionAutoCleanAdSubviews ||
            action == FLEXingRuleActionBlockAdHosts);
}

// 只有方法级动作支持"带判断"拦截（条件不满足时调用原实现）。
static BOOL FLEXingActionSupportsCondition(FLEXingRuleAction action) {
    return (action == FLEXingRuleActionSkip ||
            action == FLEXingRuleActionReturnValue ||
            action == FLEXingRuleActionSetArgument ||
            action == FLEXingRuleActionCallOrigThenOverride);
}

/// 规则行开关：记录 ruleUUID，避免重排/刷新后按 row 定位出错。
@interface FLEXingRuleListSwitch : UISwitch
@property (nonatomic, copy) NSString *ruleUUID;
@end

@implementation FLEXingRuleListSwitch
@end

// ─── 规则列表页（嵌入 Tab） ───────────────────────────────────────────────────

@interface FLEXingRuleListViewController : UITableViewController
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, strong) NSArray<FLEXingRule *> *rules;
- (void)reload;
@end

// ─── 订阅源列表页（嵌入 Tab） ─────────────────────────────────────────────────

@interface FLEXingSubscriptionListViewController : UITableViewController
- (void)reload;
@end

// ─── FLEXingRuleEditorController ─────────────────────────────────────────────

@interface FLEXingRuleEditorController ()
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, strong) UISegmentedControl *segControl;
@property (nonatomic, strong) FLEXingRuleListViewController *ruleListVC;
@property (nonatomic, strong) FLEXingSubscriptionListViewController *subListVC;
@end

@implementation FLEXingRuleEditorController

- (instancetype)initForCurrentBundle {
    return [self initForBundle:(NSBundle.mainBundle.bundleIdentifier ?: @"")];
}

- (instancetype)initForBundle:(NSString *)bundleID {
    self = [super init];
    _bundleID = bundleID;
    self.title = @"FlexPatch 规则";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    // 顶部分段控件：规则列表 / 订阅源
    // 独立 App 已有全局「订阅」页，这里只保留规则列表，避免两处重复。
#if FLEXING_MANAGER_APP
    self.title = @"FlexPatch 规则";
#else
    _segControl = [[UISegmentedControl alloc] initWithItems:@[@"规则列表", @"订阅源"]];
    _segControl.selectedSegmentIndex = 0;
    [_segControl addTarget:self action:@selector(_segChanged) forControlEvents:UIControlEventValueChanged];
    self.navigationItem.titleView = _segControl;
#endif

    // 添加按钮
    UIBarButtonItem *addBtn = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
        target:self action:@selector(_addTapped)];
    self.navigationItem.rightBarButtonItem = addBtn;

    // 子 VC
    _ruleListVC = [[FLEXingRuleListViewController alloc] init];
    _ruleListVC.bundleID = _bundleID;
    _subListVC  = [[FLEXingSubscriptionListViewController alloc] init];

    [self _showVC:_ruleListVC];
}

- (void)_segChanged {
    if (_segControl.selectedSegmentIndex == 0) {
        [self _showVC:_ruleListVC];
    } else {
        [self _showVC:_subListVC];
    }
}

- (void)_showVC:(UIViewController *)vc {
    // 移除当前子 VC
    for (UIViewController *child in self.childViewControllers) {
        [child willMoveToParentViewController:nil];
        [child.view removeFromSuperview];
        [child removeFromParentViewController];
    }
    // 添加新子 VC
    [self addChildViewController:vc];
    vc.view.frame = self.view.bounds;
    vc.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:vc.view];
    [vc didMoveToParentViewController:self];
}

- (void)_addTapped {
    if (_segControl.selectedSegmentIndex == 0) {
        // 弹 ActionSheet：两种添加规则方式
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:@"添加规则"
            message:nil
            preferredStyle:UIAlertControllerStyleActionSheet];

        __weak typeof(self) weak = self;

#if FLEXING_MANAGER_APP
        // 独立 App 不在目标进程内，Explorer 类列表没有意义；
        // 改为打开一屏式快速新建（元素/方法模板）。
        [sheet addAction:[UIAlertAction
            actionWithTitle:@"快速新建（推荐）"
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                FLEXingQuickRuleViewController *quick =
                    [[FLEXingQuickRuleViewController alloc] initWithDefaultBundleID:weak.bundleID];
                quick.onSaved = ^(FLEXingRule *rule) {
                    __strong typeof(weak) strongSelf = weak;
                    [strongSelf.ruleListVC reload];
                };
                [weak.navigationController pushViewController:quick animated:YES];
            }]];
#else
        // 方案A：从 Explorer 选取方法（运行时读取，typeEncoding 自动填入）
        [sheet addAction:[UIAlertAction
            actionWithTitle:@"从 Explorer 选取方法"
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                FLEXingMethodPickerController *picker =
                    [[FLEXingMethodPickerController alloc] initForBundle:weak.bundleID];
                picker.onSaved = ^(FLEXingRule *rule) {
                    __strong typeof(weak) strongSelf = weak;
                    [strongSelf.ruleListVC reload];
                };
                UINavigationController *nav =
                    [[UINavigationController alloc] initWithRootViewController:picker];
                nav.modalPresentationStyle = UIModalPresentationFormSheet;
                [weak presentViewController:nav animated:YES completion:nil];
            }]];
#endif

        // 方案B：手动填写（适用于未运行的 App 或离线填写）
        [sheet addAction:[UIAlertAction
            actionWithTitle:@"手动填写规则"
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                FLEXingRule *draft = [FLEXingRule newLocalRuleForBundle:weak.bundleID];
                FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
                    initWithRule:draft bundleID:weak.bundleID isNew:YES];
                detail.onSaved = ^(FLEXingRule *rule) {
                    __strong typeof(weak) strongSelf = weak;
                    [strongSelf.ruleListVC reload];
                };
                [weak.navigationController pushViewController:detail animated:YES];
            }]];

        [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:sheet animated:YES completion:nil];
    } else {
        // 添加新订阅源
        [self _promptAddSubscription];
    }
}

- (void)_promptAddSubscription {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"添加订阅源"
        message:@"请输入 HTTPS 规则源 URL 和显示名称"
        preferredStyle:UIAlertControllerStyleAlert];

    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://example.com/rules.json";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"订阅源名称（可选）";
    }];

    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *url  = alert.textFields[0].text ?: @"";
        NSString *name = alert.textFields[1].text;
        if (url.length == 0) return;
        if (!name.length) name = url.lastPathComponent;

        FLEXingSubscription *sub = [FLEXingSubscription subscriptionWithName:name url:url];
        [[FLEXingSubscriptionManager sharedManager] addSubscription:sub];
        [self->_subListVC reload];

        // 立即拉取
        [[FLEXingSubscriptionManager sharedManager] fetchSubscription:sub
            completion:^(NSInteger count, NSError *error) {
                [self->_subListVC reload];
                if (error) {
                    UIAlertController *err = [UIAlertController
                        alertControllerWithTitle:@"拉取失败"
                        message:error.localizedDescription
                        preferredStyle:UIAlertControllerStyleAlert];
                    [err addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                    [self presentViewController:err animated:YES completion:nil];
                }
            }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

// ─── FLEXingRuleListViewController ───────────────────────────────────────────

@implementation FLEXingRuleListViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = UIColor.systemBackgroundColor;
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"RuleCell"];
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"ConfigCell"];

    // 下拉刷新：目标 App 里跑完一轮后，手动拉一下就能刷新命中统计。
    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self action:@selector(_refreshAction) forControlEvents:UIControlEventValueChanged];
    self.refreshControl = refresh;

    // 独立 App 或其它进程改了规则后，注入侧的安装器会重载并广播；这里同步刷新列表，
    // 保证 FLEX 菜单与独立 App 看到的是同一份规则、启停状态也一致。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_rulesDidReload)
                                                 name:FLEXingRuleStoreDidReloadNotification
                                               object:nil];
    [self reload];
}

- (void)_refreshAction {
    [self reload];
    [self.refreshControl endRefreshing];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reload];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)_rulesDidReload {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self reload];
    });
}

- (void)reload {
    // 独立 App：先拉取目标 App 沙盒里通过 FLEX 新建的规则，再取本 bundle 的列表；
    // 注入进程内该调用为空操作，不会影响本地面板。
    if ([FLEXingRuleStore importRulesFromApplicationContainers] == 0) {
        [[FLEXingRuleStore sharedStore] reloadFromDisk];
    }
    NSArray<FLEXingRule *> *loaded = [[FLEXingRuleStore sharedStore] localRulesForBundle:self.bundleID];
    // 置顶规则整体移到最前面，其余保持原顺序。
    NSMutableArray<FLEXingRule *> *ordered = [NSMutableArray arrayWithCapacity:loaded.count];
    for (FLEXingRule *rule in loaded) if (rule.pinned) [ordered addObject:rule];
    for (FLEXingRule *rule in loaded) if (!rule.pinned) [ordered addObject:rule];
    self.rules = ordered;
    [self _applyHitStats];
    [self.tableView reloadData];
}

// 跨进程命中统计：注入侧每 2 秒落盘，这里读出来贴到规则上。
- (void)_applyHitStats {
    NSDictionary<NSString *, NSDictionary<NSString *, id> *> *stats =
        [FLEXingHitStats loadStatsForBundle:self.bundleID];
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
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    return 2; // section 0: 应用配置, section 1: 规则列表
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"当前应用配置" : @"规则列表";
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 4; // PatchesEnabled, ExplorerEnabled, HookEngine, ExplorerLoadTrigger
    return self.rules.count > 0 ? self.rules.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    // ── section 0：应用配置 ───────────────────────────────────────────────────
    if (indexPath.section == 0) {
        UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"ConfigCell" forIndexPath:indexPath];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;

        NSString *bid = self.bundleID ?: @"";

        if (indexPath.row == 0) {
            cell.textLabel.text = @"去广告规则（PatchesEnabled）";
            UISwitch *sw = [[UISwitch alloc] init];
            sw.on = FLEXingIsPatchesEnabled(bid);
            sw.tag = 0;
            [sw addTarget:self action:@selector(_configSwitchChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"FLEX UI识别（ExplorerEnabled）";
            UISwitch *sw = [[UISwitch alloc] init];
            sw.on = FLEXingIsExplorerEnabled(bid);
            sw.tag = 1;
            [sw addTarget:self action:@selector(_configSwitchChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else if (indexPath.row == 2) {
            FLEXingHookEngine eng = FLEXingGetHookEngine(bid);
            cell.textLabel.text = @"Hook 引擎策略";
            cell.detailTextLabel.text = FLEXingHookEngineName(eng);
            cell.accessoryView = nil;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            // row == 3: ExplorerLoadTrigger
            FLEXingExplorerLoadTrigger trig = FLEXingGetExplorerLoadTrigger(bid);
            cell.textLabel.text = @"FLEX UI 加载时机";
            cell.detailTextLabel.text = FLEXingExplorerLoadTriggerName(trig);
            cell.accessoryView = nil;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }

    // ── section 1：规则列表（原逻辑）────────────────────────────────────────
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"RuleCell" forIndexPath:indexPath];
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;

    if (self.rules.count == 0) {
        cell.textLabel.text = @"暂无规则";
        cell.detailTextLabel.text = @"点击右上角 + 快速新建";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];
    NSString *layerTag = rule.layer == FLEXingRuleLayerL1 ? @"L1" :
                         rule.layer == FLEXingRuleLayerL2 ? @"L2" : @"L3";

    NSString *baseName = rule.name.length > 0 ? rule.name :
        [NSString stringWithFormat:@"[%@] %@", layerTag, rule.selector ?: rule.className ?: @"未命名"];
    cell.textLabel.text = [NSString stringWithFormat:@"(%@)%@",
                           FLEXingRuleValueTypeShortName(rule.valueType), baseName];

    // 状态显示（统一走文案映射，避免这里显示 installed、别处显示已安装）
    NSString *status = FLEXingRuleInstallStatusDisplayText(rule.installStatus, rule.enabled);
    NSMutableArray<NSString *> *detailParts = [NSMutableArray array];
    // 命中统计放最前面：单行副标题很长时也不会被截断。
    if (rule.enabled && rule.hitCount >= 0) {
        NSString *hitText = rule.hitCount > 0
            ? [NSString stringWithFormat:@"命中 %ld 次 · %@",
               (long)rule.hitCount, FLEXingHitAgeText(rule.lastHitTime)]
            : @"本次未命中";
        [detailParts addObject:hitText];
    }
    [detailParts addObject:layerTag];
    [detailParts addObject:status];
    // 带条件的规则在列表里标出来，避免"没生效"时还要进详情看原因。
    if (rule.conditionKeyPath.length > 0) {
        NSString *condition = rule.conditionValue.length > 0
            ? [NSString stringWithFormat:@"%@=%@", rule.conditionKeyPath, rule.conditionValue]
            : rule.conditionKeyPath;
        [detailParts addObject:[NSString stringWithFormat:@"条件 %@", condition]];
    }
    if (rule.pinned) [detailParts insertObject:@"置顶" atIndex:0];
    cell.detailTextLabel.text = [detailParts componentsJoinedByString:@" · "];

    // 颜色：置顶橙色 + 浅橙底；已安装正常色，禁用灰，错误红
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

    // 行内开关：不进入详情页即可启停，满足「快速修改」。
    FLEXingRuleListSwitch *toggle = [[FLEXingRuleListSwitch alloc] init];
    toggle.ruleUUID = rule.ruleUUID;
    toggle.on = rule.enabled;
    [toggle addTarget:self action:@selector(_ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;

    return cell;
}

- (void)_ruleSwitchChanged:(FLEXingRuleListSwitch *)sender {
    for (FLEXingRule *rule in self.rules) {
        if (![rule.ruleUUID isEqualToString:sender.ruleUUID]) continue;
        rule.enabled = sender.isOn;
        [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:nil];
        break;
    }
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tv deselectRowAtIndexPath:indexPath animated:YES];

    // section 0：HookEngine 选择（row 2）
    if (indexPath.section == 0 && indexPath.row == 2) {
        [self _pickHookEngine];
        return;
    }
    // section 0：ExplorerLoadTrigger 选择（row 3）
    if (indexPath.section == 0 && indexPath.row == 3) {
        [self _pickExplorerLoadTrigger];
        return;
    }
    if (indexPath.section != 1 || self.rules.count == 0) return;

    FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];
    FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
        initWithRule:rule bundleID:self.bundleID isNew:NO];
    __weak typeof(self) weak = self;
    detail.onSaved = ^(FLEXingRule *r) { [weak reload]; };
    [self.navigationController pushViewController:detail animated:YES];
}

- (void)_configSwitchChanged:(UISwitch *)sw {
    NSString *bid = self.bundleID ?: @"";
    if (sw.tag == 0) {
        FLEXingSavePatchesEnabled(bid, sw.on);
#if !FLEXING_MANAGER_APP
        [[FLEXingRuleInstaller sharedInstaller] reloadRules];
#endif
    } else {
        FLEXingSaveExplorerEnabled(bid, sw.on);
    }
}

- (void)_pickHookEngine {
    NSString *bid = self.bundleID ?: @"";
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"Hook 引擎策略" message:@"选择此应用的去广告规则执行方式"
        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSInteger i = 0; i <= 2; i++) {
        FLEXingHookEngine eng = (FLEXingHookEngine)i;
        NSString *name = FLEXingHookEngineName(eng);
        BOOL current = (FLEXingGetHookEngine(bid) == eng);
        NSString *title = current ? [NSString stringWithFormat:@"✓ %@", name] : name;
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                FLEXingSaveHookEngine(bid, eng);
#if !FLEXING_MANAGER_APP
                [[FLEXingRuleInstaller sharedInstaller] reloadRules];
#endif
                [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0]
                             withRowAnimation:UITableViewRowAnimationAutomatic];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self.navigationController presentViewController:sheet animated:YES completion:nil];
}

- (void)_pickExplorerLoadTrigger {
    NSString *bid = self.bundleID ?: @"";
    FLEXingExplorerLoadTrigger current = FLEXingGetExplorerLoadTrigger(bid);
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"FLEX UI 加载时机"
        message:@"方案A：UIWindow就绪时立即加载（默认）\n方案B：首次手势触发时懒加载（节省内存）"
        preferredStyle:UIAlertControllerStyleActionSheet];
    NSDictionary<NSNumber *, NSString *> *options = @{
        @(FLEXingExplorerLoadTriggerWindowReady): @"方案A — UIWindow 就绪时加载",
        @(FLEXingExplorerLoadTriggerGesture):     @"方案B — 首次手势触发时加载",
    };
    for (NSNumber *key in @[@(FLEXingExplorerLoadTriggerWindowReady),
                             @(FLEXingExplorerLoadTriggerGesture)]) {
        FLEXingExplorerLoadTrigger trig = (FLEXingExplorerLoadTrigger)key.integerValue;
        NSString *name = options[key];
        BOOL isCurrent = (current == trig);
        NSString *title = isCurrent ? [NSString stringWithFormat:@"✓ %@", name] : name;
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                FLEXingSaveExplorerLoadTrigger(bid, trig);
                [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0]
                             withRowAnimation:UITableViewRowAnimationAutomatic];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self.navigationController presentViewController:sheet animated:YES completion:nil];
}
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != 1 || self.rules.count == 0 ||
        indexPath.row >= (NSInteger)self.rules.count) return nil;

    FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];

    UIContextualAction *deleteAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^done)(BOOL)) {
        [[FLEXingRuleStore sharedStore] deleteLocalRuleWithUUID:rule.ruleUUID error:nil];
        [self reload];
        done(YES);
    }];

    UIContextualAction *pinAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:(rule.pinned ? @"取消置顶" : @"置顶")
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^done)(BOOL)) {
        rule.pinned = !rule.pinned;
        [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:nil];
        [self reload];
        done(YES);
    }];
    pinAction.backgroundColor = UIColor.systemOrangeColor;

    return [UISwipeActionsConfiguration configurationWithActions:@[deleteAction, pinAction]];
}

- (void)tableView:(UITableView *)tv commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle == UITableViewCellEditingStyleDelete && indexPath.section == 1 && self.rules.count > 0) {
        FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];
        [[FLEXingRuleStore sharedStore] deleteLocalRuleWithUUID:rule.ruleUUID error:nil];
        [self reload];
    }
}

@end

// ─── FLEXingSubscriptionListViewController ───────────────────────────────────

@implementation FLEXingSubscriptionListViewController {
    NSArray<FLEXingSubscription *> *_subs;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = UIColor.systemBackgroundColor;
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"SubCell"];
    [self reload];
}

- (void)reload {
    _subs = [[FLEXingSubscriptionManager sharedManager] allSubscriptions];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    return _subs.count > 0 ? _subs.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"SubCell" forIndexPath:indexPath];
    cell.textLabel.numberOfLines = 2;

    if (_subs.count == 0) {
        cell.textLabel.text = @"暂无订阅源\n点击右上角 + 添加";
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    FLEXingSubscription *sub = _subs[(NSUInteger)indexPath.row];

    // 开关
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = sub.enabled;
    sw.tag = indexPath.row;
    [sw addTarget:self action:@selector(_toggleSub:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw;

    NSString *lastFetch = sub.lastFetchedAt ? [NSString stringWithFormat:@"更新于 %@", sub.lastFetchedAt] : @"未拉取";
    NSString *errorPart = sub.lastError ? [NSString stringWithFormat:@" ⚠ %@", sub.lastError] : @"";
    cell.textLabel.text = [NSString stringWithFormat:@"%@\n%@ · %ld 条规则%@",
        sub.name, lastFetch, (long)sub.ruleCount, errorPart];

    return cell;
}

- (void)_toggleSub:(UISwitch *)sw {
    if ((NSUInteger)sw.tag >= _subs.count) return;
    FLEXingSubscription *sub = [_subs[(NSUInteger)sw.tag] copy];
    sub.enabled = sw.on;
    [[FLEXingSubscriptionManager sharedManager] updateSubscription:sub];
#if !FLEXING_MANAGER_APP
    // 触发热重载（Manager App 只编辑规则，不安装 hook）
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
#endif
}

// 左滑删除 / 刷新
- (NSArray<UITableViewRowAction *> *)tableView:(UITableView *)tv
                          editActionsForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (_subs.count == 0) return @[];

    FLEXingSubscription *sub = _subs[(NSUInteger)indexPath.row];

    UITableViewRowAction *del = [UITableViewRowAction
        rowActionWithStyle:UITableViewRowActionStyleDestructive title:@"删除"
        handler:^(UITableViewRowAction *a, NSIndexPath *ip) {
            [[FLEXingSubscriptionManager sharedManager] removeSubscriptionWithUUID:sub.subscriptionUUID];
            [self reload];
        }];

    UITableViewRowAction *refresh = [UITableViewRowAction
        rowActionWithStyle:UITableViewRowActionStyleNormal title:@"刷新"
        handler:^(UITableViewRowAction *a, NSIndexPath *ip) {
            [[FLEXingSubscriptionManager sharedManager] fetchSubscription:sub
                completion:^(NSInteger count, NSError *error) {
                    [self reload];
                }];
        }];
    refresh.backgroundColor = UIColor.systemBlueColor;
    return @[del, refresh];
}

@end

// ─── FLEXingRuleDetailController ─────────────────────────────────────────────

typedef NS_ENUM(NSInteger, RuleDetailSection) {
    RuleDetailSectionInfo = 0,
    RuleDetailSectionL1,
    RuleDetailSectionAction,
    RuleDetailSectionControl,
};

@interface FLEXingRuleDetailController ()
@property (nonatomic, strong) FLEXingRule *rule;
@property (nonatomic, copy)   NSString *bundleID;
@property (nonatomic) BOOL isNew;
@end

@implementation FLEXingRuleDetailController

- (instancetype)initWithRule:(FLEXingRule *)rule bundleID:(NSString *)bundleID isNew:(BOOL)isNew {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    // copy 走 toDictionary/fromDictionary，会把运行时的命中统计丢掉，这里手动保留。
    NSInteger hitCount = rule.hitCount;
    NSTimeInterval lastHitTime = rule.lastHitTime;
    _rule = [rule copy];
    _rule.hitCount = hitCount;
    _rule.lastHitTime = lastHitTime;
    _bundleID = bundleID;
    _isNew = isNew;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = _isNew ? @"新建规则" : @"编辑规则";
    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;

    UIBarButtonItem *save = [[UIBarButtonItem alloc]
        initWithTitle:@"保存" style:UIBarButtonItemStyleDone
        target:self action:@selector(_save)];
    self.navigationItem.rightBarButtonItem = save;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 从目标 App 切回来时刷新单条规则的命中数据（列表刷新不一定覆盖到这一页）。
    if (_rule.ruleUUID.length > 0) {
        NSDictionary *entry = [FLEXingHitStats loadStatsForBundle:_bundleID][_rule.ruleUUID];
        if ([entry isKindOfClass:[NSDictionary class]]) {
            _rule.hitCount = [entry[@"count"] integerValue];
            _rule.lastHitTime = [entry[@"last"] doubleValue];
        }
    }
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 4; }

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case RuleDetailSectionInfo:    return @"基本信息";
        case RuleDetailSectionL1:      return @"目标方法（高级）";
        case RuleDetailSectionAction:  return @"动作";
        case RuleDetailSectionControl: return @"控制";
        default: return nil;
    }
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case RuleDetailSectionInfo:    return 2; // 名称、备注
        case RuleDetailSectionL1:      return 4; // className, selector, typeEncoding, abiValidated
        case RuleDetailSectionAction: {
            // 过滤广告 / 自动清扫 / 域名拦截：动作 + 关键字。
            if (FLEXingActionUsesAdKeys(_rule.action)) return 2;
            NSInteger rows = (_rule.action == FLEXingRuleActionSetArgument) ? 4 : 3;
            // 方法级动作额外提供两行条件（带判断拦截）。
            if (FLEXingActionSupportsCondition(_rule.action)) rows += 2;
            return rows;
        }
        case RuleDetailSectionControl: return 4; // 启用/禁用、试运行、安装状态、命中统计
        default: return 0;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    switch (indexPath.section) {
        case RuleDetailSectionInfo:
            if (indexPath.row == 0) {
                cell.textLabel.text = @"名称";
                cell.detailTextLabel.text = _rule.name ?: @"（点击设置）";
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else {
                cell.textLabel.text = @"备注";
                cell.detailTextLabel.text = _rule.note ?: @"（点击设置）";
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            }
            break;

        case RuleDetailSectionL1:
            if (indexPath.row == 0) {
                cell.textLabel.text = @"className";
                cell.detailTextLabel.text = _rule.className ?: @"未设置";
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if (indexPath.row == 1) {
                cell.textLabel.text = @"selector";
                cell.detailTextLabel.text = _rule.selector ?: @"未设置";
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if (indexPath.row == 2) {
                cell.textLabel.text = @"typeEncoding";
                cell.detailTextLabel.text = _rule.typeEncoding ?: @"未设置";
            } else {
                cell.textLabel.text = @"ABI 已验证";
                UISwitch *sw = [[UISwitch alloc] init];
                sw.on = _rule.abiValidated;
                [sw addTarget:self action:@selector(_toggleABI:) forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = sw;
            }
            break;

        case RuleDetailSectionAction: {
            BOOL setArgument = (_rule.action == FLEXingRuleActionSetArgument);
            BOOL usesAdKeys = FLEXingActionUsesAdKeys(_rule.action);
            BOOL supportsCondition = FLEXingActionSupportsCondition(_rule.action);
            NSInteger row = indexPath.row;

            if (row == 0) {
                cell.textLabel.text = @"动作";
                cell.detailTextLabel.text = [self _actionName:_rule.action];
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if (usesAdKeys) {
                if (_rule.action == FLEXingRuleActionFilterAdItems) {
                    cell.textLabel.text = @"广告字段（KVC）";
                    cell.detailTextLabel.text = _rule.adFilterKeys.length > 0
                        ? _rule.adFilterKeys : @"默认 isAd, adType, adInfo…";
                } else if (_rule.action == FLEXingRuleActionAutoCleanAdSubviews) {
                    cell.textLabel.text = @"额外类名关键词";
                    cell.detailTextLabel.text = _rule.adFilterKeys.length > 0
                        ? _rule.adFilterKeys : @"默认 GAD/GDT/穿山甲/AdCell…";
                } else {
                    cell.textLabel.text = @"域名关键词";
                    cell.detailTextLabel.text = _rule.adFilterKeys.length > 0
                        ? _rule.adFilterKeys : @"默认内置广告域名";
                }
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else {
                NSInteger valueBase = setArgument ? 2 : 1;
                NSInteger conditionBase = valueBase + 2;
                if (setArgument && row == 1) {
                    cell.textLabel.text = @"参数序号";
                    cell.detailTextLabel.text = _rule.argumentIndex > 0
                        ? [NSString stringWithFormat:@"第 %ld 个参数", (long)_rule.argumentIndex]
                        : @"默认第 1 个";
                    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                } else if (row == valueBase) {
                    cell.textLabel.text = @"值类型";
                    cell.detailTextLabel.text = [self _valueTypeName:_rule.valueType];
                    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                } else if (row == valueBase + 1) {
                    cell.textLabel.text = setArgument ? @"参数值" : @"返回值";
                    cell.detailTextLabel.text = _rule.value.length > 0 ? _rule.value : @"(未设置)";
                    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                } else if (supportsCondition && row == conditionBase) {
                    cell.textLabel.text = @"条件字段（KVC）";
                    cell.detailTextLabel.text = _rule.conditionKeyPath.length > 0
                        ? _rule.conditionKeyPath : @"无条件（留空）";
                    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                } else if (supportsCondition && row == conditionBase + 1) {
                    cell.textLabel.text = @"条件期望值";
                    cell.detailTextLabel.text = _rule.conditionValue.length > 0
                        ? _rule.conditionValue : @"仅要求为真";
                    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                }
            }
            break;
        }

        case RuleDetailSectionControl:
            if (indexPath.row == 0) {
                cell.textLabel.text = @"启用规则";
                UISwitch *sw = [[UISwitch alloc] init];
                sw.on = _rule.enabled;
                [sw addTarget:self action:@selector(_toggleEnabled:) forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = sw;
            } else if (indexPath.row == 1) {
                cell.textLabel.text = @"试运行（立即热加载）";
                cell.textLabel.textColor = UIColor.systemBlueColor;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if (indexPath.row == 2) {
                cell.textLabel.text = @"安装状态";
#if FLEXING_MANAGER_APP
                // 独立 App 拿不到目标进程的运行时状态，避免显示误导性的「未安装」。
                cell.detailTextLabel.text = _rule.installStatus.length > 0
                    ? FLEXingRuleInstallStatusDisplayText(_rule.installStatus, _rule.enabled)
                    : @"目标 App 运行时生效";
#else
                cell.detailTextLabel.text =
                    FLEXingRuleInstallStatusDisplayText(_rule.installStatus, _rule.enabled);
#endif
            } else {
                cell.textLabel.text = @"命中统计";
                if (_isNew) {
                    cell.detailTextLabel.text = @"保存并启动目标 App 后统计";
                } else if (_rule.hitCount < 0) {
                    cell.detailTextLabel.text = @"暂无数据（先启动一次目标 App）";
                } else if (_rule.hitCount > 0) {
                    cell.detailTextLabel.text = [NSString stringWithFormat:@"命中 %ld 次 · %@",
                                                 (long)_rule.hitCount,
                                                 FLEXingHitAgeText(_rule.lastHitTime)];
                } else {
                    cell.detailTextLabel.text = @"本次未命中";
                }
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
            }
            break;
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tv deselectRowAtIndexPath:indexPath animated:YES];

    // 名称/备注编辑
    if (indexPath.section == RuleDetailSectionInfo) {
        BOOL isName = indexPath.row == 0;
        NSString *title = isName ? @"规则名称" : @"备注";
        NSString *current = isName ? _rule.name : _rule.note;
        [self _promptEditText:title current:current handler:^(NSString *text) {
            if (isName) self->_rule.name = text;
            else self->_rule.note = text;
            [self.tableView reloadData];
        }];
        return;
    }

    // className / selector 编辑
    if (indexPath.section == RuleDetailSectionL1 && indexPath.row < 2) {
        BOOL isClass = indexPath.row == 0;
        NSString *title  = isClass ? @"className" : @"selector";
        NSString *current = isClass ? _rule.className : _rule.selector;
        [self _promptEditText:title current:current handler:^(NSString *text) {
            if (isClass) self->_rule.className = text;
            else self->_rule.selector = text;
            [self.tableView reloadData];
        }];
        return;
    }

    if (indexPath.section == RuleDetailSectionAction) {
        BOOL setArgument = (_rule.action == FLEXingRuleActionSetArgument);
        BOOL usesAdKeys = FLEXingActionUsesAdKeys(_rule.action);
        BOOL supportsCondition = FLEXingActionSupportsCondition(_rule.action);
        NSInteger row = indexPath.row;

        // 动作选择
        if (row == 0) {
            [self _pickAction];
            return;
        }

        // 广告识别字段 / 清扫关键词 / 域名关键词
        if (usesAdKeys && row == 1) {
            NSString *title = @"广告字段（KVC，逗号分隔）";
            NSString *placeholder = @"isAd,isAdvertisement,isAdv,isAdvertising,adType,adFlag,adInfo";
            if (_rule.action == FLEXingRuleActionAutoCleanAdSubviews) {
                title = @"额外类名关键词（逗号分隔，留空=内置）";
                placeholder = @"GAD,GDT,BUNative,CSJ,AdCell";
            } else if (_rule.action == FLEXingRuleActionBlockAdHosts) {
                title = @"域名关键词（逗号分隔，留空=内置）";
                placeholder = @"doubleclick.net,gdt.qq.com,csjplatform.com";
            }
            NSString *current = _rule.adFilterKeys.length > 0 ? _rule.adFilterKeys : placeholder;
            [self _promptEditText:title current:current handler:^(NSString *text) {
                self->_rule.adFilterKeys = (text.length > 0 &&
                    ![text isEqualToString:placeholder]) ? text : nil;
                [self.tableView reloadData];
            }];
            return;
        }

        NSInteger valueBase = setArgument ? 2 : 1;
        NSInteger conditionBase = valueBase + 2;

        // 参数序号（仅修改参数时出现）
        if (setArgument && row == 1) {
            NSString *current = _rule.argumentIndex > 0
                ? [NSString stringWithFormat:@"%ld", (long)_rule.argumentIndex] : @"1";
            [self _promptEditText:@"参数序号（1 = 第一个参数）" current:current handler:^(NSString *text) {
                NSInteger index = [text integerValue];
                self->_rule.argumentIndex = index > 0 ? index : 1;
                [self.tableView reloadData];
            }];
            return;
        }

        // 值类型选择
        if (row == valueBase) {
            [self _pickValueType];
            return;
        }

        // 返回值 / 参数值编辑
        if (row == valueBase + 1) {
            NSArray<NSString *> *presets = FLEXingRulePresetValuesForValueType(_rule.valueType);
            if (presets.count > 0) {
                [self _pickPresetValue:presets];
            } else {
                NSString *title = setArgument ? @"参数值（字面量）" : @"返回值（字面量）";
                [self _promptEditText:title current:_rule.value handler:^(NSString *text) {
                    self->_rule.value = text;
                    [self.tableView reloadData];
                }];
            }
            return;
        }

        // 条件拦截：self / 第 1 个对象参数上的 KVC 字段
        if (supportsCondition && row == conditionBase) {
            [self _promptEditText:@"条件字段（KVC，留空=无条件）"
                          current:_rule.conditionKeyPath
                          handler:^(NSString *text) {
                self->_rule.conditionKeyPath = text.length > 0 ? text : nil;
                [self.tableView reloadData];
            }];
            return;
        }
        if (supportsCondition && row == conditionBase + 1) {
            [self _promptEditText:@"条件期望值（留空=仅要求为真；支持 yes/no/true/false）"
                          current:_rule.conditionValue
                          handler:^(NSString *text) {
                self->_rule.conditionValue = text.length > 0 ? text : nil;
                [self.tableView reloadData];
            }];
            return;
        }
        return;
    }

    // 试运行
    if (indexPath.section == RuleDetailSectionControl && indexPath.row == 1) {
        [self _dryRun];
        return;
    }
}

- (void)_toggleABI:(UISwitch *)sw   { _rule.abiValidated = sw.on; }
- (void)_toggleEnabled:(UISwitch *)sw { _rule.enabled = sw.on; }

- (void)_pickAction {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择动作"
                                    message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    // 按用途分组排列：元素 → 布局回收 → 启动 → 方法（高级）。
    NSArray<NSArray *> *options = @[
        @[@(FLEXingRuleActionHidden),              @"隐藏元素（保留占位）"],
        @[@(FLEXingRuleActionAlphaZero),           @"透明并禁用交互"],
        @[@(FLEXingRuleActionDisableInteraction),  @"禁用元素交互"],
        @[@(FLEXingRuleActionRemoveFromSuperview), @"从父视图移除（高风险）"],
        @[@(FLEXingRuleActionReclaimConstraints),  @"约束归零（布局回收）"],
        @[@(FLEXingRuleActionReclaimFrame),        @"frame 归零（布局回收）"],
        @[@(FLEXingRuleActionReclaimRowHeight),    @"行高归零（布局回收）"],
        @[@(FLEXingRuleActionFinishCountdown),     @"结束倒计时（启动）"],
        @[@(FLEXingRuleActionActivateControl),     @"触发跳过控件（启动）"],
        @[@(FLEXingRuleActionSkip),                @"跳过方法（高级）"],
        @[@(FLEXingRuleActionReturnValue),         @"覆盖返回值（高级）"],
        @[@(FLEXingRuleActionSetArgument),         @"修改参数（高级）"],
        @[@(FLEXingRuleActionCallOrigThenOverride),@"调用后覆盖（高级）"],
        @[@(FLEXingRuleActionFilterAdItems),        @"过滤广告条目（信息流，高级）"],
        @[@(FLEXingRuleActionAutoCleanAdSubviews),  @"自动清扫广告子视图（布局后，高级）"],
        @[@(FLEXingRuleActionPersistentHidden),     @"持久隐藏（抗复用，仅独立广告类）"],
        @[@(FLEXingRuleActionBlockAdHosts),         @"拦截广告域名（网络层，实验性）"],
    ];
    for (NSArray *option in options) {
        NSNumber *key = option[0];
        NSString *title = option[1];
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                self->_rule.action = (FLEXingRuleAction)key.integerValue;
                // 修改参数默认改第一个参数，避免用户忘记填写序号。
                if (self->_rule.action == FLEXingRuleActionSetArgument &&
                    self->_rule.argumentIndex <= 0) {
                    self->_rule.argumentIndex = 1;
                }
                // 自动设置 layer：显式枚举，避免新增动作落到错误的层。
                FLEXingRuleAction act = (FLEXingRuleAction)key.integerValue;
                switch (act) {
                    case FLEXingRuleActionReturnValue:
                    case FLEXingRuleActionSkip:
                    case FLEXingRuleActionSetArgument:
                    case FLEXingRuleActionCallOrigThenOverride:
                    case FLEXingRuleActionFilterAdItems:
                    case FLEXingRuleActionAutoCleanAdSubviews:
                    case FLEXingRuleActionBlockAdHosts:
                        self->_rule.layer = FLEXingRuleLayerL1;
                        break;
                    case FLEXingRuleActionHidden:
                    case FLEXingRuleActionAlphaZero:
                    case FLEXingRuleActionDisableInteraction:
                    case FLEXingRuleActionRemoveFromSuperview:
                    case FLEXingRuleActionFinishCountdown:
                    case FLEXingRuleActionActivateControl:
                    case FLEXingRuleActionPersistentHidden:
                        self->_rule.layer = FLEXingRuleLayerL2;
                        break;
                    case FLEXingRuleActionReclaimConstraints:
                    case FLEXingRuleActionReclaimFrame:
                    case FLEXingRuleActionReclaimRowHeight:
                        self->_rule.layer = FLEXingRuleLayerL3;
                        break;
                    default:
                        self->_rule.layer = FLEXingRuleLayerL1;
                        break;
                }
                [self.tableView reloadData];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_pickValueType {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择值类型"
                                    message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    NSDictionary *opts = @{
        @(FLEXingRuleValueTypeVoid):    @"void",
        @(FLEXingRuleValueTypeObject):  @"id/object",
        @(FLEXingRuleValueTypeBoolean): @"BOOL",
        @(FLEXingRuleValueTypeInteger): @"int/NSInteger",
        @(FLEXingRuleValueTypeFloating):@"float/double",
        @(FLEXingRuleValueTypeNull):    @"null/nil",
        @(FLEXingRuleValueTypeString):  @"NSString 字面量",
    };
    for (NSNumber *key in opts) {
        [sheet addAction:[UIAlertAction actionWithTitle:opts[key] style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                FLEXingRuleValueType next = (FLEXingRuleValueType)key.integerValue;
                if (next != self->_rule.valueType) {
                    self->_rule.valueType = next;
                    // 类型切换后旧字面量可能不再合法（例如 BOOL 里留着 "foo"），
                    // 统一重置为该类型的默认值。
                    self->_rule.value = FLEXingRuleDefaultValueForValueType(next);
                }
                [self.tableView reloadData];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

/// BOOL / nil 的可选值。存储值保持 YES/NO/nil，展示时补中文说明。
- (void)_pickPresetValue:(NSArray<NSString *> *)presets {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择返回值"
                                    message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *value in presets) {
        NSString *title = value;
        if ([value isEqualToString:@"YES"])      title = @"真 (YES)";
        else if ([value isEqualToString:@"NO"])  title = @"假 (NO)";
        if ([_rule.value isEqualToString:value]) title = [@"✓ " stringByAppendingString:title];
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                self->_rule.value = value;
                [self.tableView reloadData];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_dryRun {
    // 验证
    NSString *valErr = [_rule validationError];
    if (valErr) {
        [self _showAlert:@"无法试运行" message:valErr];
        return;
    }
#if FLEXING_MANAGER_APP
    // Manager App 内没有 hook 引擎，试运行需在目标 App 的 FLEX 面板进行
    [self _showAlert:@"试运行不可用" message:@"此 App 只负责编辑并保存规则；试运行请在目标 App 的 FLEX 面板中进行。"];
#else
    // 即时安装
    FLEXingUnitInstallResult result = [[FLEXingUnitEngine sharedEngine] installRule:_rule];
    NSString *msg;
    switch (result) {
        case FLEXingUnitInstallResultSuccess:         msg = @"✓ 已安装，规则立即生效"; break;
        case FLEXingUnitInstallResultAlreadyInstalled:msg = @"✓ 已安装（之前已安装过）"; break;
        case FLEXingUnitInstallResultClassNotFound:   msg = @"类尚未加载，已登记重扫"; break;
        case FLEXingUnitInstallResultMethodNotFound:  msg = @"方法未找到，请检查 selector"; break;
        case FLEXingUnitInstallResultSignatureMismatch: msg = @"类型编码不一致（App 可能已更新）"; break;
        case FLEXingUnitInstallResultUnsupportedSignature: msg = _rule.installStatus ?: @"签名不支持"; break;
        case FLEXingUnitInstallResultABIUnvalidated:  msg = @"请先勾选「ABI 已验证」"; break;
        default: msg = [NSString stringWithFormat:@"安装失败（%ld）", (long)result]; break;
    }
    [self _showAlert:@"试运行结果" message:msg];
    [self.tableView reloadData];
#endif
}

- (void)_save {
    NSString *valErr = [_rule validationError];
    if (valErr && _rule.layer == FLEXingRuleLayerL1 && _rule.enabled) {
        // 允许保存带警告的规则（abiValidated=NO），只提示
        UIAlertController *confirm = [UIAlertController
            alertControllerWithTitle:@"保存时有警告" message:valErr
            preferredStyle:UIAlertControllerStyleAlert];
        [confirm addAction:[UIAlertAction actionWithTitle:@"仍然保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self _commitSave];
        }]];
        [confirm addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:confirm animated:YES completion:nil];
        return;
    }
    [self _commitSave];
}

- (void)_commitSave {
    NSError *err = nil;
    [[FLEXingRuleStore sharedStore] saveLocalRule:_rule error:&err];
    if (err) {
        // 错误描述里已经带上每条候选路径各自失败的原因。
        NSString *message = err.localizedDescription ?: @"规则文件写入失败。";
        if ([err.domain isEqualToString:@"com.roothide.flexpatch.rulestore"]) {
            message = [message stringByAppendingString:@"\n\n若两条路径都提示没有权限，说明当前注入进程访问不了越狱共享目录：请改在桌面「FLEXing」App 里新建规则。"];
        }
        [self _showAlert:@"保存失败" message:message];
        return;
    }
#if !FLEXING_MANAGER_APP
    // 触发热重载（Manager App 只编辑规则，不安装 hook）
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
#endif
    if (self.onSaved) self.onSaved(_rule);
    [self.navigationController popViewControllerAnimated:YES];
}

// ─── 工具 ─────────────────────────────────────────────────────────────────────

- (void)_promptEditText:(NSString *)title current:(nullable NSString *)current handler:(void(^)(NSString *))handler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:nil
                                    preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = current ?: @"";
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        handler(alert.textFields.firstObject.text ?: @"");
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)_showAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message
                                    preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSString *)_actionName:(FLEXingRuleAction)action {
    // 用户先看到动作的目的，层级（L1/L2/L3）只作为末尾辅助信息。
    // 视图规则额外标出作用范围：精确规则只影响选中位置的元素。
    if (_rule.layer == FLEXingRuleLayerL1) {
        return [NSString stringWithFormat:@"%@ · %@",
                FLEXingRuleActionDisplayName(action),
                FLEXingRuleLayerShortName(_rule.layer)];
    }
    return [NSString stringWithFormat:@"%@ · %@ · %@",
            FLEXingRuleActionDisplayName(action),
            _rule.preciseTargeting ? @"仅此位置" : @"全部同类",
            FLEXingRuleLayerShortName(_rule.layer)];
}

- (NSString *)_valueTypeName:(FLEXingRuleValueType)vt {
    NSDictionary *m = @{
        @(FLEXingRuleValueTypeVoid):    @"void",
        @(FLEXingRuleValueTypeObject):  @"id/object",
        @(FLEXingRuleValueTypeBoolean): @"BOOL",
        @(FLEXingRuleValueTypeInteger): @"int",
        @(FLEXingRuleValueTypeFloating):@"float/double",
        @(FLEXingRuleValueTypeString):  @"NSString",
        @(FLEXingRuleValueTypeNull):    @"nil",
    };
    return m[@(vt)] ?: @"unknown";
}

@end
