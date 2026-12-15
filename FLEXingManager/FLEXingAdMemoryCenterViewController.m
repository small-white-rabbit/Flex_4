//
//  FLEXingAdMemoryCenterViewController.m
//  FLEXingManager
//

#import "FLEXingAdMemoryCenterViewController.h"
#import "FLEXingAdFamilyMemoryViewController.h"
#import "../Shared/FLEXingAdMemory.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Patches/FLEXingRuleStore.h"

@interface FLEXingAdMemoryCenterViewController ()
/// 待展示的 bundleID（有记忆 ∪ 有规则 ∪ 已添加应用），按应用名排序。
@property (nonatomic, copy) NSArray<NSString *> *bundles;
/// bundleID -> 记忆条数（ads / not / exports）。
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *summaries;
/// bundleID -> 应用展示名。
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *appNames;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, assign) BOOL loadedAppNames;
@end

@implementation FLEXingAdMemoryCenterViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"广告类族记忆";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    [self reloadData];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadData];
}

- (void)reloadData {
    [self rebuildBundles];
    [self.tableView reloadData];
    [self loadSummariesIfNeeded];
}

/// 先用已有数据立即展示，再后台扫描一次容器汇总，避免进页面时被全容器扫描卡住。
- (void)rebuildBundles {
    NSMutableSet<NSString *> *bundles = [NSMutableSet set];

    for (FLEXingRule *rule in [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[]) {
        if (rule.bundleIdentifier.length > 0) [bundles addObject:rule.bundleIdentifier];
    }

    id rawApplications = FLEXingLoadPreferences()[@"Applications"];
    if ([rawApplications isKindOfClass:NSDictionary.class]) {
        for (NSString *bundleID in (NSDictionary *)rawApplications) {
            if ([bundleID isKindOfClass:NSString.class] && bundleID.length > 0) {
                [bundles addObject:bundleID];
            }
        }
    }

    [bundles addObjectsFromArray:self.summaries.allKeys];

    NSArray<NSString *> *sorted = [bundles.allObjects sortedArrayUsingComparator:^NSComparisonResult(
        NSString *left, NSString *right) {
        NSString *leftName = [self displayNameForBundle:left];
        NSString *rightName = [self displayNameForBundle:right];
        NSComparisonResult result = [leftName localizedStandardCompare:rightName];
        if (result != NSOrderedSame) return result;
        return [left compare:right];
    }];
    self.bundles = sorted;
}

- (void)loadSummariesIfNeeded {
    if (self.loading) return;
    self.loading = YES;

    BOOL needAppNames = !self.loadedAppNames;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *summaries =
            FLEXingAdMemoryAllBundleSummaries() ?: @{};

        NSDictionary<NSString *, NSString *> *names = nil;
        if (needAppNames) {
            NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
            for (FLEXingAppInfo *info in [FLEXingAppEnumerator installedApplications] ?: @[]) {
                if (info.bundleIdentifier.length == 0) continue;
                map[info.bundleIdentifier] = info.displayName ?: info.bundleIdentifier;
            }
            names = [map copy];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.loading = NO;
            strongSelf.summaries = summaries;
            if (names) {
                strongSelf.appNames = names;
                strongSelf.loadedAppNames = YES;
            }
            [strongSelf rebuildBundles];
            [strongSelf.tableView reloadData];
        });
    });
}

- (NSString *)displayNameForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return @"未知应用";
    NSString *name = self.appNames[bundleID];
    if (name.length > 0) return name;
    if ([bundleID isEqualToString:@"com.apple.springboard"]) return @"SpringBoard";
    return bundleID;
}

- (NSString *)summaryTextForBundle:(NSString *)bundleID {
    NSDictionary<NSString *, NSNumber *> *summary = self.summaries[bundleID];
    if (!summary) return @"未学习：命中广告类后自动记忆";
    NSUInteger ads = [summary[@"ads"] unsignedIntegerValue];
    NSUInteger not = [summary[@"not"] unsignedIntegerValue];
    NSUInteger exports = [summary[@"exports"] unsignedIntegerValue];
    if (ads == 0 && not == 0 && exports == 0) return @"未学习：命中广告类后自动记忆";

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [parts addObject:[NSString stringWithFormat:@"已学 %lu 个广告类", (unsigned long)ads]];
    if (not > 0) [parts addObject:[NSString stringWithFormat:@"已排除 %lu 个", (unsigned long)not]];
    if (exports > 0) [parts addObject:[NSString stringWithFormat:@"数据出口 %lu 个", (unsigned long)exports]];
    return [parts componentsJoinedByString:@" · "];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)MAX(self.bundles.count, (NSUInteger)1);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @"按应用管理";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"记忆写在目标 App 自己的容器里：全局清扫确认、数据层命中或手动标记的广告类会自动记住，下次同族换样式子类时按父链直接命中；标为「这不是广告」的类进入白名单，优先级最高、随时可撤销。\n\n修改后的记忆在目标 App 下次冷启动时生效。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"FLEXingAdMemoryCenterCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:identifier];
    }
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.textColor = UIColor.labelColor;

    if (self.bundles.count == 0) {
        cell.textLabel.text = @"还没有任何记忆";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = @"在目标 App 里让广告出现一次后会自动记录";
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }

    NSString *bundleID = self.bundles[(NSUInteger)indexPath.row];
    cell.textLabel.text = [self displayNameForBundle:bundleID];
    cell.detailTextLabel.text = [self summaryTextForBundle:bundleID];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.bundles.count == 0) return;
    if (indexPath.row >= (NSInteger)self.bundles.count) return;

    NSString *bundleID = self.bundles[(NSUInteger)indexPath.row];
    FLEXingAdFamilyMemoryViewController *vc =
        [[FLEXingAdFamilyMemoryViewController alloc] initWithBundleIdentifier:bundleID
                                                                      appName:[self displayNameForBundle:bundleID]];
    [self.navigationController pushViewController:vc animated:YES];
}

@end
