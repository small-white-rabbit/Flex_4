//
//  FLEXingAdProbeController.m
//  FlexPatch — 广告反事实探针 · 页面
//

#import "FLEXingAdProbeController.h"
#import "FLEXingAdProbeEngine.h"
#import "FLEXingAdProbeJournal.h"
#import "FLEXingAdProbeOracle.h"
#import "FLEXingAppRelauncher.h"
#import "Shared/FLEXingAppConfig.h"

typedef NS_ENUM(NSInteger, FLEXingAdProbeSection) {
    FLEXingAdProbeSectionStatus = 0,
    FLEXingAdProbeSectionActions,
    FLEXingAdProbeSectionSteps,
    FLEXingAdProbeSectionCount,
};

@implementation FLEXingAdProbeController {
    NSDictionary<NSString *, id> *_snapshot;
    NSArray<NSDictionary<NSString *, id> *> *_actions;
}

+ (instancetype)probeController {
    FLEXingAdProbeController *controller =
        [[FLEXingAdProbeController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    return controller;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"自动验证";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 60;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                             target:self action:@selector(_refresh)];
    [self _reload];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self _reload];
}

- (void)_reload {
    _snapshot = [[FLEXingAdProbeEngine sharedEngine] snapshot];
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    BOOL admitted = FLEXingIsBundleAdmittedForPatches(bundleID);
    BOOL running = [_snapshot[@"running"] boolValue];
    BOOL canRelaunch = [FLEXingAppRelauncher canRelaunchBundle:bundleID];

    NSMutableArray *actions = [NSMutableArray array];
    [actions addObject:@{
        @"title": running ? @"已在运行 · 点这里停止" : @"开始自动验证",
        @"detail": running
            ? @"停止会立刻解除本轮装上的干预，已得出的结论保留在台账里。"
            : (admitted
               ? @"会先重启一次做基线轮（确认这个 App 本来会出开屏），再逐条试干预。"
               : @"这个 App 尚未授权规则，先去「应用加载」里打开。"),
        @"enabled": @(admitted && (running || canRelaunch)),
        @"action": running ? @"stop" : @"start",
    }];
    [actions addObject:@{
        @"title": @"立刻重启（测链路 / 推进一轮）",
        @"detail": canRelaunch ? @"确认重启链路可用，同时把本轮推进到下一次观测。"
                               : @"当前环境重启链路不可用（可用诊断看原因）。",
        @"enabled": @(canRelaunch && running),
        @"action": @"relaunch",
    }];
    [actions addObject:@{
        @"title": @"清空台账",
        @"detail": @"候选、结论、黑名单、预算计数全部归零。已生成的规则不受影响。",
        @"enabled": @YES,
        @"action": @"reset",
    }];
    [actions addObject:@{
        @"title": @"复制诊断报告",
        @"detail": @"含意图/在场判定、预算、重启链路与每条候选的结论。",
        @"enabled": @YES,
        @"action": @"copy",
    }];
    _actions = actions;
    [self.tableView reloadData];
}

#pragma mark - 数据源

- (NSArray<NSDictionary<NSString *, id> *> *)rowsForSection:(NSInteger)section {
    if (section == FLEXingAdProbeSectionSteps) {
        NSArray *rows = _snapshot[@"rows"];
        return [rows isKindOfClass:NSArray.class] ? rows : @[];
    }
    return nil;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return FLEXingAdProbeSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == FLEXingAdProbeSectionStatus) return 6;
    if (section == FLEXingAdProbeSectionActions) return (NSInteger)_actions.count;
    NSArray *rows = [self rowsForSection:section];
    return rows.count > 0 ? (NSInteger)rows.count : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == FLEXingAdProbeSectionStatus) return @"当前状态";
    if (section == FLEXingAdProbeSectionActions) return @"操作";
    return @"候选与结论";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == FLEXingAdProbeSectionStatus) {
        return @"判定是三态：有意图+广告没出现＝生效；有意图+广告出现＝无效；"
               @"根本没有意图＝无供给，不算成功。";
    }
    if (section == FLEXingAdProbeSectionSteps) {
        return @"热探测（倒计时归零 / 点跳过 / bool 置 NO）失败不消耗重启；"
               @"冷通道每条候选要一次冷启动，单轮最多 3 次。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
        cell.detailTextLabel.numberOfLines = 0;
        cell.textLabel.numberOfLines = 0;
    }
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;

    if (indexPath.section == FLEXingAdProbeSectionStatus) {
        NSArray<NSString *> *titles = @[@"阶段", @"意图", @"在场", @"基线", @"预算", @"重启链路"];
        NSDictionary *relauncher = _snapshot[@"relauncher"];
        NSString *baseline = [_snapshot[@"baselineChecked"] boolValue]
            ? ([_snapshot[@"baselinePresent"] boolValue] ? @"已确认：本来会出广告" : @"已确认：这次没有广告")
            : @"未确认（必须先跑一轮基线）";
        NSArray<NSString *> *values = @[
            _snapshot[@"status"] ?: @"-",
            _snapshot[@"intent"] ?: @"-",
            _snapshot[@"presence"] ?: @"-",
            baseline,
            [NSString stringWithFormat:@"单轮 %@/3 · 本小时 %@/6 · 今日 %@/20",
                _snapshot[@"launchesThisRound"] ?: @"0",
                _snapshot[@"launchesThisHour"] ?: @"0",
                _snapshot[@"launchesThisDay"] ?: _snapshot[@"launchesToday"] ?: @"0"],
            [NSString stringWithFormat:@"%@ · 上次 %@ %@",
                [relauncher[@"available"] boolValue] ? @"可用" : @"不可用",
                relauncher[@"lastPath"] ?: @"-",
                [relauncher[@"lastError"] length] > 0 ? relauncher[@"lastError"] : @""],
        ];
        cell.textLabel.text = titles[indexPath.row];
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        cell.detailTextLabel.text = values[indexPath.row];
        return cell;
    }

    if (indexPath.section == FLEXingAdProbeSectionActions) {
        NSDictionary *action = _actions[indexPath.row];
        cell.textLabel.text = action[@"title"];
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        cell.detailTextLabel.text = action[@"detail"];
        BOOL enabled = [action[@"enabled"] boolValue];
        cell.textLabel.textColor = enabled ? UIColor.labelColor : UIColor.tertiaryLabelColor;
        cell.selectionStyle = enabled ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
        return cell;
    }

    NSArray *rows = [self rowsForSection:indexPath.section];
    if (rows.count == 0) {
        cell.textLabel.text = @"还没有候选（先跑一轮基线，热探测会自己找）";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = nil;
        return cell;
    }
    NSDictionary *row = rows[indexPath.row];
    BOOL armed = [row[@"armed"] boolValue];
    cell.textLabel.text = [NSString stringWithFormat:@"[%@]%@ %@",
        row[@"state"] ?: @"?", armed ? @"←本次 " : @" ", row[@"title"] ?: @""];
    NSString *note = row[@"note"];
    NSString *detail = row[@"detail"];
    cell.detailTextLabel.text = note.length > 0 ? note : detail;
    if ([row[@"state"] isEqualToString:@"成功"]) cell.textLabel.textColor = UIColor.systemGreenColor;
    else if ([row[@"state"] isEqualToString:@"失败"]) cell.textLabel.textColor = UIColor.systemOrangeColor;
    else if ([row[@"state"] isEqualToString:@"崩溃"]) cell.textLabel.textColor = UIColor.systemRedColor;
    return cell;
}

#pragma mark - 交互

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != FLEXingAdProbeSectionActions) return;
    NSDictionary *action = _actions[indexPath.row];
    if (![action[@"enabled"] boolValue]) return;
    NSString *kind = action[@"action"];

    if ([kind isEqualToString:@"start"]) {
        [self _confirmStart];
    } else if ([kind isEqualToString:@"stop"]) {
        [[FLEXingAdProbeEngine sharedEngine] stop];
        [self _reload];
    } else if ([kind isEqualToString:@"relaunch"]) {
        if (![[FLEXingAdProbeEngine sharedEngine] relaunchNow]) {
            [self _alert:@"重启链路不可用" message:@"可以在诊断报告里看具体卡在哪一步。"];
        }
    } else if ([kind isEqualToString:@"reset"]) {
        [[FLEXingAdProbeEngine sharedEngine] resetJournal];
        [self _reload];
    } else if ([kind isEqualToString:@"copy"]) {
        NSString *report = [[FLEXingAdProbeEngine sharedEngine] reportText];
        UIPasteboard.generalPasteboard.string = report;
        [self _alert:@"已复制" message:@"诊断报告已放到剪贴板。"];
    }
}

- (void)_confirmStart {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    BOOL canRelaunch = [FLEXingAppRelauncher canRelaunchBundle:bundleID];
    NSString *message = canRelaunch
        ? @"会先重启一次做基线轮：确认这个 App 本来会不会出开屏广告。"
          @"之后每次重启都只装一条干预，单轮最多 3 次。"
        : @"当前环境不能自动重启，只能做同实例热探测（倒计时 / 跳过控件 / bool）。";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"开始自动验证"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak FLEXingAdProbeController *weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"开始" style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        FLEXingAdProbeController *strongSelf = weakSelf;
        if (![[FLEXingAdProbeEngine sharedEngine] startForBundle:bundleID]) {
            [strongSelf _alert:@"没能开始" message:@"可能未授权、已在运行，或已因供给枯竭挂起（可在台账里清空）。"];
            return;
        }
        if (canRelaunch) [[FLEXingAdProbeEngine sharedEngine] relaunchNow];
        [strongSelf _reload];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)_alert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)_refresh {
    [self _reload];
}

@end
