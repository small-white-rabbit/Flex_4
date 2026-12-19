//
//  FLEXingRuleCleanupViewController.m
//  FLEXingManager
//
//  清理未成功规则：
//    · 规则列表里「注入成功 1160 条」只看启用总数；实际很多规则是重复记录
//      （同一 L1 类+selector 被全局探索写了多份相同副本，引擎幂等键只装第一条），
//      其余副本返回 AlreadyInstalled、状态为空，看上去就是「未装载 / 未装上」。
//    · 本页按「重复 / 装不上 / 等待中 / 无状态(未检测) / 已装载待触发」分类计数。
//      默认只勾选「确定没有生效可能」的两类：重复、装不上（有明确失败上报）。
//      「无状态」= 目标 App 没有上报过这条规则：App 从未启动、或规则是上次启动后
//      新增的，此时所有规则都落到这一类，里面大量是有效规则，绝不能默认勾选；
//      「等待中」「已装载 · 待触发」同样可能有效，默认不勾选，需要时手动点选。
//      一键停用或删除；重复组保留已安装的那条。
//  兼容第一：只改用户在本页显式确认过的规则；停用可随时恢复，删除不可撤销。
//

#import "FLEXingRuleCleanupViewController.h"
#import <UIKit/UIKit.h>
#import "../Patches/FLEXingRuleModel.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Patches/FLEXingRuleAudit.h"
#import "../Shared/FLEXingNoticePanel.h"

typedef NS_ENUM(NSInteger, FLEXingRuleCleanupCategory) {
    FLEXingRuleCleanupCategoryDuplicate = 0,  // 同方法重复规则（多余副本）
    FLEXingRuleCleanupCategoryFailed,         // 装不上（明确失败）
    FLEXingRuleCleanupCategoryWaiting,        // 等待中（类未加载 / 待页面 / 需重启 / 未校验）
    FLEXingRuleCleanupCategoryUnknown,        // 无状态 / 未检测（App 未启动或规则是后加的，无法判断）
    FLEXingRuleCleanupCategoryPending,        // 已装载 · 待触发
    FLEXingRuleCleanupCategoryCount
};

static NSUInteger const kCleanupSummarySection = 0;
static NSUInteger const kCleanupCategorySection = 1;
static NSUInteger const kCleanupActionSection = 2;

@implementation FLEXingRuleCleanupViewController {
    NSString *_bundleID;
    NSString *_appName;
    NSArray<NSArray<NSString *> *> *_bucketUUIDs;
    NSUInteger _enabledCount;
    NSUInteger _installedCount;
    NSUInteger _disabledCount;
    BOOL _selected[FLEXingRuleCleanupCategoryCount];
}

- (instancetype)initWithBundleID:(NSString *)bundleID
                         appName:(NSString *)appName
                           rules:(NSArray<FLEXingRule *> *)rules {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (!self) return nil;

    _bundleID = [bundleID copy];
    _appName = [appName copy];

    NSMutableArray<NSMutableArray<NSString *> *> *buckets = [NSMutableArray array];
    for (NSInteger i = 0; i < FLEXingRuleCleanupCategoryCount; i++) {
        [buckets addObject:[NSMutableArray array]];
    }

    // 同方法重复规则优先识别：它们即便上报为 pending，也不会真正安装。
    NSSet<NSString *> *duplicateExtras = FLEXingRuleDuplicateExtraUUIDs(rules);
    for (FLEXingRule *rule in rules ?: @[]) {
        if (rule.ruleUUID.length == 0) continue;
        if (!rule.enabled) {
            _disabledCount++;
            continue;
        }
        _enabledCount++;
        if ([duplicateExtras containsObject:rule.ruleUUID]) {
            [buckets[FLEXingRuleCleanupCategoryDuplicate] addObject:rule.ruleUUID];
            continue;
        }
        FLEXingRuleInstallOutcome outcome = FLEXingRuleAuditInstallOutcomeForStatus(rule.installStatus);
        switch (outcome) {
            case FLEXingRuleInstallOutcomeInstalled:
                _installedCount++;
                break;
            case FLEXingRuleInstallOutcomeFailed:
                [buckets[FLEXingRuleCleanupCategoryFailed] addObject:rule.ruleUUID];
                break;
            case FLEXingRuleInstallOutcomeWaiting:
                [buckets[FLEXingRuleCleanupCategoryWaiting] addObject:rule.ruleUUID];
                break;
            case FLEXingRuleInstallOutcomePending:
                [buckets[FLEXingRuleCleanupCategoryPending] addObject:rule.ruleUUID];
                break;
            case FLEXingRuleInstallOutcomeUnknown:
            default:
                [buckets[FLEXingRuleCleanupCategoryUnknown] addObject:rule.ruleUUID];
                break;
        }
    }
    _bucketUUIDs = [buckets copy];

    // 默认勾选：只勾「确定没有生效可能」的两类——重复 / 装不上（明确失败上报）。
    // 「无状态」在 App 未启动或规则新加时会包含全部规则，可能大量有效，绝不默认勾；
    // 「等待中」「已装载 · 待触发」也可能有效，默认不勾，需要时手动点选。
    _selected[FLEXingRuleCleanupCategoryDuplicate] = YES;
    _selected[FLEXingRuleCleanupCategoryFailed] = YES;
    _selected[FLEXingRuleCleanupCategoryWaiting] = NO;
    _selected[FLEXingRuleCleanupCategoryUnknown] = NO;
    _selected[FLEXingRuleCleanupCategoryPending] = NO;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"清理未成功规则";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56.0;
    self.tableView.allowsMultipleSelection = NO;
}

#pragma mark - 分类文案

- (NSUInteger)countForCategory:(FLEXingRuleCleanupCategory)category {
    if (category < 0 || category >= FLEXingRuleCleanupCategoryCount) return 0;
    return _bucketUUIDs[category].count;
}

- (NSString *)titleForCategory:(FLEXingRuleCleanupCategory)category {
    switch (category) {
        case FLEXingRuleCleanupCategoryDuplicate: return @"重复规则";
        case FLEXingRuleCleanupCategoryFailed:    return @"装不上";
        case FLEXingRuleCleanupCategoryWaiting:   return @"等待中";
        case FLEXingRuleCleanupCategoryUnknown:   return @"无状态 / 未检测";
        case FLEXingRuleCleanupCategoryPending:   return @"已装载 · 待触发";
        default:                                   return @"";
    }
}

- (NSString *)shortTitleForCategory:(FLEXingRuleCleanupCategory)category {
    switch (category) {
        case FLEXingRuleCleanupCategoryDuplicate: return @"重复";
        case FLEXingRuleCleanupCategoryFailed:    return @"装不上";
        case FLEXingRuleCleanupCategoryWaiting:   return @"等待中";
        case FLEXingRuleCleanupCategoryUnknown:   return @"无状态";
        case FLEXingRuleCleanupCategoryPending:   return @"待触发";
        default:                                   return @"";
    }
}

- (NSString *)detailForCategory:(FLEXingRuleCleanupCategory)category {
    switch (category) {
        case FLEXingRuleCleanupCategoryDuplicate:
            return @"同一方法（类 + selector）多条相同规则只安装第一条，其余永不生效；每组保留已安装的那条（没有则保留第一条）。";
        case FLEXingRuleCleanupCategoryFailed:
            return @"方法不存在 / Hook 失败 / 签名不一致 / 签名不支持 / 条件不支持等明确失败。";
        case FLEXingRuleCleanupCategoryWaiting:
            return @"类未加载 / 等页面出现 / 需重启 / 未校验，之后可能生效；默认不勾选。";
        case FLEXingRuleCleanupCategoryUnknown:
            return @"目标 App 没有上报过这条规则：App 未启动过，或规则是上次启动后新增的，无法判断是否装上；其中可能有有效规则，默认不勾选。";
        case FLEXingRuleCleanupCategoryPending:
            return @"已随本轮装载成功，等待视图或调用触发；不是失败，默认不勾选。";
        default:
            return @"";
    }
}

- (NSArray<NSString *> *)selectedUUIDs {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (NSInteger c = 0; c < FLEXingRuleCleanupCategoryCount; c++) {
        if (!_selected[c]) continue;
        [result addObjectsFromArray:_bucketUUIDs[c]];
    }
    return result;
}

- (NSString *)selectedBreakdownText {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSInteger c = 0; c < FLEXingRuleCleanupCategoryCount; c++) {
        if (!_selected[c]) continue;
        NSUInteger count = [self countForCategory:(FLEXingRuleCleanupCategory)c];
        if (count == 0) continue;
        [parts addObject:[NSString stringWithFormat:@"%@ %lu 条",
                          [self shortTitleForCategory:(FLEXingRuleCleanupCategory)c],
                          (unsigned long)count]];
    }
    return [parts componentsJoinedByString:@" · "];
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case kCleanupSummarySection:  return 1;
        case kCleanupCategorySection: return FLEXingRuleCleanupCategoryCount;
        case kCleanupActionSection:   return 2;
        default:                      return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case kCleanupSummarySection:  return @"概览";
        case kCleanupCategorySection: return @"选择要清理的规则（点击勾选，默认只选重复 / 装不上）";
        case kCleanupActionSection:   return @"操作";
        default:                      return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != kCleanupActionSection) return nil;
    return @"停用：保留规则但不再注入，可随时再启用；删除：从本地规则文件移除，不可撤销。两者都在重启目标 App 后生效。\n"
            "默认只勾选「重复规则」「装不上」——确定没有生效可能；"
            "「无状态 / 未检测」在目标 App 未启动或规则是后来新增的时会包含全部规则（可能大量有效），"
            "「等待中」「已装载 · 待触发」也可能有效，这些默认都不勾选，需要时可手动点选。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == kCleanupSummarySection) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"CleanupSummaryCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                          reuseIdentifier:@"CleanupSummaryCell"];
        }
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.accessoryView = nil;
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        cell.textLabel.textColor = UIColor.labelColor;
        cell.textLabel.numberOfLines = 0;
        NSString *prefix = _appName.length ? [NSString stringWithFormat:@"%@：", _appName] : @"";
        cell.textLabel.text = [NSString stringWithFormat:@"%@启用 %lu 条 · 已安装 %lu 条 · 已停用 %lu 条",
                               prefix, (unsigned long)_enabledCount,
                               (unsigned long)_installedCount, (unsigned long)_disabledCount];
        cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.numberOfLines = 0;
        NSUInteger failed = [self countForCategory:FLEXingRuleCleanupCategoryFailed];
        NSUInteger waiting = [self countForCategory:FLEXingRuleCleanupCategoryWaiting];
        NSUInteger unknown = [self countForCategory:FLEXingRuleCleanupCategoryUnknown];
        NSUInteger duplicate = [self countForCategory:FLEXingRuleCleanupCategoryDuplicate];
        NSUInteger pending = [self countForCategory:FLEXingRuleCleanupCategoryPending];
        NSUInteger cleanable = duplicate + failed;
        cell.detailTextLabel.text = [NSString stringWithFormat:
            @"默认勾选 %lu 条（重复 %lu · 装不上 %lu）\n默认不勾：无状态 %lu · 等待中 %lu · 已装载待触发 %lu",
            (unsigned long)cleanable, (unsigned long)duplicate, (unsigned long)failed,
            (unsigned long)unknown, (unsigned long)waiting, (unsigned long)pending];
        return cell;
    }

    if (indexPath.section == kCleanupCategorySection) {
        FLEXingRuleCleanupCategory category = (FLEXingRuleCleanupCategory)indexPath.row;
        NSUInteger count = [self countForCategory:category];
        BOOL selected = _selected[category];

        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"CleanupCategoryCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                          reuseIdentifier:@"CleanupCategoryCell"];
        }
        cell.accessoryView = nil;
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        cell.textLabel.numberOfLines = 0;
        cell.textLabel.textColor = count > 0 ? UIColor.labelColor : UIColor.secondaryLabelColor;
        cell.textLabel.text = [NSString stringWithFormat:@"%@ · %lu 条",
                               [self titleForCategory:category], (unsigned long)count];
        cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.text = [self detailForCategory:category];
        cell.selectionStyle = count > 0 ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
        cell.accessoryType = (count > 0 && selected)
            ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        return cell;
    }

    // 操作区：停用 / 删除
    NSUInteger selectedCount = [self selectedUUIDs].count;
    BOOL actionable = selectedCount > 0;
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"CleanupActionCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:@"CleanupActionCell"];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.selectionStyle = actionable ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    if (indexPath.row == 0) {
        cell.textLabel.text = [NSString stringWithFormat:@"停用所选规则（%lu 条）", (unsigned long)selectedCount];
        cell.textLabel.textColor = actionable ? UIColor.systemBlueColor : UIColor.secondaryLabelColor;
    } else {
        cell.textLabel.text = [NSString stringWithFormat:@"删除所选规则（%lu 条）", (unsigned long)selectedCount];
        cell.textLabel.textColor = actionable ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
    }
    return cell;
}

- (void)reloadActionRows {
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
    for (NSInteger row = 0; row < 2; row++) {
        [paths addObject:[NSIndexPath indexPathForRow:row inSection:kCleanupActionSection]];
    }
    [self.tableView reloadRowsAtIndexPaths:paths withRowAnimation:UITableViewRowAnimationNone];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == kCleanupCategorySection) {
        FLEXingRuleCleanupCategory category = (FLEXingRuleCleanupCategory)indexPath.row;
        if (category < 0 || category >= FLEXingRuleCleanupCategoryCount) return;
        if ([self countForCategory:category] == 0) return;
        _selected[category] = !_selected[category];
        [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        [self reloadActionRows];
        return;
    }

    if (indexPath.section == kCleanupActionSection) {
        if ([self selectedUUIDs].count == 0) return;
        if (indexPath.row == 0) {
            [self confirmDisableSelectedRules];
        } else if (indexPath.row == 1) {
            [self confirmDeleteSelectedRules];
        }
    }
}

#pragma mark - 执行清理

- (void)confirmDisableSelectedRules {
    NSArray<NSString *> *uuids = [self selectedUUIDs];
    if (uuids.count == 0) return;
    NSString *breakdown = [self selectedBreakdownText];
    NSString *message = [NSString stringWithFormat:@"%@\n\n停用后规则仍保留在列表里，可随时再启用；重启目标 App 后不再注入这些规则。", breakdown];
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm([NSString stringWithFormat:@"停用 %lu 条规则？", (unsigned long)uuids.count],
                       message, @"停用", @"取消", NO, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
        NSUInteger changed = [store applyEnabled:NO toRulesWithUUIDs:uuids];
        [store schedulePersistAfter:0.15];
        if (changed > 0) {
            FLEXingShowNotice(@"已停用",
                [NSString stringWithFormat:@"已停用 %lu 条规则，重启目标 App 后生效。", (unsigned long)changed]);
        } else {
            FLEXingShowNotice(@"没有改动", @"这些规则可能已被其它入口修改，返回即可看到最新列表。");
        }
        [strongSelf.navigationController popViewControllerAnimated:YES];
    });
}

- (void)confirmDeleteSelectedRules {
    NSArray<NSString *> *uuids = [self selectedUUIDs];
    if (uuids.count == 0) return;
    NSString *breakdown = [self selectedBreakdownText];
    NSString *message = [NSString stringWithFormat:@"%@\n\n将删除 %lu 条规则，此操作不可撤销（规则文件立即重写）。",
                         breakdown, (unsigned long)uuids.count];
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm([NSString stringWithFormat:@"删除 %lu 条规则？", (unsigned long)uuids.count],
                       message, @"删除", @"取消", YES, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *error = nil;
            BOOL ok = [[FLEXingRuleStore sharedStore] deleteLocalRulesWithUUIDs:uuids error:&error];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!ok || error) {
                    FLEXingShowNotice(@"删除失败", error.localizedDescription ?: @"规则文件写入失败，请稍后重试。");
                    return;
                }
                FLEXingShowNotice(@"已删除",
                    [NSString stringWithFormat:@"已删除 %lu 条规则，重启目标 App 后生效。", (unsigned long)uuids.count]);
                [strongSelf.navigationController popViewControllerAnimated:YES];
            });
        });
    });
}

@end
