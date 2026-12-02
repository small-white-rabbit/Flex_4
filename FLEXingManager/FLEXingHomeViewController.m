//
//  FLEXingHomeViewController.m
//  FLEXingManager
//

#import "FLEXingHomeViewController.h"
#import "FLEXingAppsViewController.h"
#import "FLEXingPatchListViewController.h"
#import "FLEXingQuickRuleViewController.h"
#import "FLEXingSubscriptionsViewController.h"
#import "../Shared/FLEXingConfig.h"
#import "../Patches/FLEXingRuleStore.h"

typedef NS_ENUM(NSInteger, FLEXingHomeSection) {
    FLEXingHomeSectionActions = 0,
    FLEXingHomeSectionHelp,
};

typedef NS_ENUM(NSInteger, FLEXingHomeAction) {
    FLEXingHomeActionApps = 0,
    FLEXingHomeActionNewRule,
    FLEXingHomeActionRules,
    FLEXingHomeActionSubscriptions,
};

static NSString * const FLEXingHomeCellIdentifier = @"FLEXingHomeCell";

/// 统计已启用应用数。与设置页保持同一份偏好解析，避免两处口径不一致。
static NSUInteger FLEXingEnabledApplicationCount(void) {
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

#pragma mark - 状态卡片

@interface FLEXingHomeStatusView : UIView
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *applicationValueLabel;
@property (nonatomic, strong) UILabel *ruleValueLabel;
@property (nonatomic, strong) UILabel *enabledValueLabel;
@property (nonatomic, strong) UILabel *subscriptionValueLabel;
+ (UILabel *)valueLabel;
+ (UIView *)tileWithValue:(UILabel *)valueLabel caption:(NSString *)caption;
- (void)updateWithApplicationCount:(NSUInteger)applicationCount
                         ruleCount:(NSUInteger)ruleCount
                  enabledRuleCount:(NSUInteger)enabledRuleCount
                   subscriptionCount:(NSUInteger)subscriptionCount;
@end

@implementation FLEXingHomeStatusView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;

        UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
        card.translatesAutoresizingMaskIntoConstraints = NO;
        card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        card.layer.cornerRadius = 14.0;
        [self addSubview:card];

        UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        titleLabel.text = @"运行状态";
        titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        titleLabel.textColor = UIColor.labelColor;
        [card addSubview:titleLabel];

        self.statusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
        self.statusLabel.text = @"● 配置已就绪";
        self.statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        self.statusLabel.textColor = UIColor.systemGreenColor;
        [card addSubview:self.statusLabel];

        self.applicationValueLabel = [FLEXingHomeStatusView valueLabel];
        self.ruleValueLabel = [FLEXingHomeStatusView valueLabel];
        self.enabledValueLabel = [FLEXingHomeStatusView valueLabel];
        self.subscriptionValueLabel = [FLEXingHomeStatusView valueLabel];

        UIStackView *metrics = [[UIStackView alloc] initWithArrangedSubviews:@[
            [FLEXingHomeStatusView tileWithValue:self.applicationValueLabel caption:@"已启用 App"],
            [FLEXingHomeStatusView tileWithValue:self.ruleValueLabel caption:@"规则总数"],
            [FLEXingHomeStatusView tileWithValue:self.enabledValueLabel caption:@"已启用规则"],
            [FLEXingHomeStatusView tileWithValue:self.subscriptionValueLabel caption:@"订阅规则"],
        ]];
        metrics.translatesAutoresizingMaskIntoConstraints = NO;
        metrics.axis = UILayoutConstraintAxisHorizontal;
        metrics.distribution = UIStackViewDistributionFillEqually;
        metrics.alignment = UIStackViewAlignmentTop;
        metrics.spacing = 8.0;
        [card addSubview:metrics];

        [NSLayoutConstraint activateConstraints:@[
            [card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20.0],
            [card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-20.0],
            [card.topAnchor constraintEqualToAnchor:self.topAnchor constant:12.0],
            [card.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-8.0],

            [titleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],

            [self.statusLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
            [self.statusLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2.0],

            [metrics.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [metrics.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
            [metrics.topAnchor constraintEqualToAnchor:self.statusLabel.bottomAnchor constant:12.0],
            [metrics.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16.0],
        ]];

        [self updateWithApplicationCount:0 ruleCount:0 enabledRuleCount:0 subscriptionCount:0];
    }
    return self;
}

+ (UILabel *)valueLabel {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.font = [UIFont systemFontOfSize:26.0 weight:UIFontWeightSemibold];
    label.textColor = UIColor.labelColor;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.6;
    label.text = @"0";
    return label;
}

+ (UIView *)tileWithValue:(UILabel *)valueLabel caption:(NSString *)caption {
    UILabel *captionLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    captionLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    captionLabel.textColor = UIColor.secondaryLabelColor;
    captionLabel.text = caption;
    captionLabel.numberOfLines = 1;
    captionLabel.adjustsFontSizeToFitWidth = YES;
    captionLabel.minimumScaleFactor = 0.75;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[valueLabel, captionLabel]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentLeading;
    stack.spacing = 2.0;
    return stack;
}

- (void)updateWithApplicationCount:(NSUInteger)applicationCount
                         ruleCount:(NSUInteger)ruleCount
                  enabledRuleCount:(NSUInteger)enabledRuleCount
                 subscriptionCount:(NSUInteger)subscriptionCount {
    self.applicationValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)applicationCount];
    self.ruleValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)ruleCount];
    self.enabledValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)enabledRuleCount];
    self.subscriptionValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)subscriptionCount];
    self.statusLabel.text = applicationCount > 0 ? @"● 配置已就绪" : @"● 尚未启用任何应用";
    self.statusLabel.textColor = applicationCount > 0 ? UIColor.systemGreenColor : UIColor.systemOrangeColor;
}

@end

#pragma mark - 首页

@interface FLEXingHomeViewController ()
@property (nonatomic, strong) FLEXingHomeStatusView *statusView;
@end

@implementation FLEXingHomeViewController

- (instancetype)init {
    return [self initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"首页";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:FLEXingHomeCellIdentifier];

    // 固定高度的状态卡片直接作为表头，不参与行刷新，避免首屏出现重排闪烁。
    self.statusView = [[FLEXingHomeStatusView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 156)];
    self.tableView.tableHeaderView = self.statusView;

    [self refreshData];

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
    [self refreshData];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIView *header = self.tableView.tableHeaderView;
    CGFloat width = self.tableView.bounds.size.width;
    if (header && header.frame.size.width != width) {
        CGRect frame = header.frame;
        frame.size.width = width;
        header.frame = frame;
        self.tableView.tableHeaderView = header;
    }
}

- (void)refreshData {
    // 与规则页保持同一套同步路径：先把目标 App 沙盒里的规则拉回共享列表，
    // 导入 0 条时才重载磁盘，避免覆盖刚刚导入的内存结果。
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    NSUInteger imported = [FLEXingRuleStore importRulesFromApplicationContainers];
    if (imported == 0) {
        [store reloadFromDisk];
    }

    NSArray<FLEXingRule *> *localRules = [store allLocalRules] ?: @[];
    NSUInteger enabledRules = 0;
    for (FLEXingRule *rule in localRules) {
        if (rule.enabled) enabledRules += 1;
    }
    NSArray<FLEXingRule *> *subscribedRules = [store allSubscribedRules] ?: @[];

    [self.statusView updateWithApplicationCount:FLEXingEnabledApplicationCount()
                                      ruleCount:localRules.count
                               enabledRuleCount:enabledRules
                              subscriptionCount:subscribedRules.count];
    [self.tableView reloadData];
}

- (void)rulesDidSync:(NSNotification *)notification {
    [self refreshData];
}

#pragma mark - 跳转

- (void)pushViewController:(UIViewController *)viewController {
    [self.navigationController pushViewController:viewController animated:YES];
}

- (void)openApps {
    [self pushViewController:[[FLEXingAppsViewController alloc] init]];
}

- (void)openNewRule {
    FLEXingQuickRuleViewController *quick =
        [[FLEXingQuickRuleViewController alloc] initWithDefaultBundleID:nil];
    __weak typeof(self) weakSelf = self;
    quick.onSaved = ^(FLEXingRule *rule) {
        [weakSelf refreshData];
    };
    [self pushViewController:quick];
}

- (void)openRulesTab {
    UITabBarController *tabBarController = self.tabBarController;
    if (tabBarController && tabBarController.viewControllers.count > 1) {
        // 若上次停留在“订阅与导入”等二级页，先回到规则列表，避免入口看起来没反应。
        UIViewController *rulesRoot = tabBarController.viewControllers[1];
        if ([rulesRoot isKindOfClass:UINavigationController.class]) {
            [(UINavigationController *)rulesRoot popToRootViewControllerAnimated:NO];
        }
        tabBarController.selectedIndex = 1;
        return;
    }
    // 理论上首页一定在 Tab 内；兜底避免点击无反应。
    [self pushViewController:[[FLEXingPatchListViewController alloc] initWithStyle:UITableViewStyleInsetGrouped]];
}

- (void)openSubscriptions {
    [self pushViewController:[[FLEXingSubscriptionsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped]];
}

- (void)showUsage {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"使用说明"
                         message:@"1. 在「选择目标应用」里勾选需要加载 FLEX 的应用。\n"
                                 @"2. 从后台彻底退出目标应用并重新打开，FLEX 工具栏会自动显示。\n"
                                 @"3. 在「规则」页按用途筛选、启停或编辑规则；新建规则可在首页完成。\n"
                                 @"4. 补丁只受每个 App 的「去广告 / Hook 规则」开关控制，与「启用 FLEX」无关：取消勾选 FLEX 后补丁仍然生效。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == FLEXingHomeSectionActions ? 4 : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == FLEXingHomeSectionActions ? @"快捷操作" : @"使用提示";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == FLEXingHomeSectionActions) {
        return @"启用应用后需从后台彻底退出并重新打开；规则默认在目标 App 下次启动时加载。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:FLEXingHomeCellIdentifier forIndexPath:indexPath];
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.imageView.tintColor = UIColor.systemBlueColor;

    if (indexPath.section == FLEXingHomeSectionHelp) {
        cell.imageView.image = [UIImage systemImageNamed:@"info.circle"];
        cell.textLabel.text = @"查看使用说明";
        cell.detailTextLabel.text = @"启用、重启与规则生效顺序";
        return cell;
    }

    switch ((FLEXingHomeAction)indexPath.row) {
        case FLEXingHomeActionApps:
            cell.imageView.image = [UIImage systemImageNamed:@"app.badge.checkmark"];
            cell.textLabel.text = @"选择目标应用";
            cell.detailTextLabel.text = @"选择应用；FLEX 面板与补丁可分别开关";
            break;
        case FLEXingHomeActionNewRule:
            cell.imageView.image = [UIImage systemImageNamed:@"plus.circle"];
            cell.textLabel.text = @"新建规则";
            cell.detailTextLabel.text = @"按用途创建元素规则或方法规则";
            break;
        case FLEXingHomeActionRules:
            cell.imageView.image = [UIImage systemImageNamed:@"list.bullet.rectangle"];
            cell.textLabel.text = @"规则管理";
            cell.detailTextLabel.text = @"按用途筛选，启停、编辑或删除规则";
            break;
        case FLEXingHomeActionSubscriptions:
            cell.imageView.image = [UIImage systemImageNamed:@"arrow.down.circle"];
            cell.textLabel.text = @"订阅与导入";
            cell.detailTextLabel.text = @"HTTPS 订阅源、剪贴板与文件导入";
            break;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == FLEXingHomeSectionHelp) {
        [self showUsage];
        return;
    }

    switch ((FLEXingHomeAction)indexPath.row) {
        case FLEXingHomeActionApps:          [self openApps]; break;
        case FLEXingHomeActionNewRule:       [self openNewRule]; break;
        case FLEXingHomeActionRules:         [self openRulesTab]; break;
        case FLEXingHomeActionSubscriptions: [self openSubscriptions]; break;
    }
}

@end
