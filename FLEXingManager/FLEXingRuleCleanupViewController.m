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
//    · 入口在「测试台」应用分组头的「…」菜单：后台检测到重复 / 装不上时才出现。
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

typedef NS_ENUM(NSInteger, FLEXingCleanupCheckState) {
    FLEXingCleanupCheckNone = 0,   // 不显示勾选圈（已无可清理项 / 摘要 / 操作行）
    FLEXingCleanupCheckOff,
    FLEXingCleanupCheckOn,
};

static NSUInteger const kCleanupSummarySection = 0;
static NSUInteger const kCleanupCategorySection = 1;
static NSUInteger const kCleanupActionSection = 2;

#pragma mark - 统一行样式（图标 + 标题 + 说明 + 勾选）

@interface FLEXingRuleCleanupCell : UITableViewCell
@property (nonatomic, strong) UIView *iconContainer;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UIImageView *checkView;
@end

@implementation FLEXingRuleCleanupCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    self.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    self.contentView.backgroundColor = UIColor.clearColor;

    _iconContainer = [[UIView alloc] init];
    _iconContainer.translatesAutoresizingMaskIntoConstraints = NO;
    _iconContainer.layer.cornerRadius = 7.0;
    _iconContainer.layer.cornerCurve = kCACornerCurveContinuous;

    _iconView = [[UIImageView alloc] init];
    _iconView.translatesAutoresizingMaskIntoConstraints = NO;
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    [_iconContainer addSubview:_iconView];

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _titleLabel.numberOfLines = 1;
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _titleLabel.font = [UIFontMetrics.defaultMetrics
        scaledFontForFont:[UIFont systemFontOfSize:15 weight:UIFontWeightRegular]];

    _detailLabel = [[UILabel alloc] init];
    _detailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _detailLabel.numberOfLines = 0;
    _detailLabel.font = [UIFontMetrics.defaultMetrics
        scaledFontForFont:[UIFont systemFontOfSize:12 weight:UIFontWeightRegular]];
    _detailLabel.textColor = UIColor.secondaryLabelColor;

    _checkView = [[UIImageView alloc] init];
    _checkView.translatesAutoresizingMaskIntoConstraints = NO;
    _checkView.contentMode = UIViewContentModeScaleAspectFit;
    [_checkView setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                forAxis:UILayoutConstraintAxisHorizontal];

    [self.contentView addSubview:_iconContainer];
    [self.contentView addSubview:_titleLabel];
    [self.contentView addSubview:_detailLabel];
    [self.contentView addSubview:_checkView];

    [NSLayoutConstraint activateConstraints:@[
        [_iconContainer.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
        [_iconContainer.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10],
        [_iconContainer.widthAnchor constraintEqualToConstant:28],
        [_iconContainer.heightAnchor constraintEqualToConstant:28],

        [_iconView.centerXAnchor constraintEqualToAnchor:_iconContainer.centerXAnchor],
        [_iconView.centerYAnchor constraintEqualToAnchor:_iconContainer.centerYAnchor],
        [_iconView.widthAnchor constraintEqualToConstant:16],
        [_iconView.heightAnchor constraintEqualToConstant:16],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:_iconContainer.trailingAnchor constant:10],
        [_titleLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_checkView.leadingAnchor constant:-8],

        [_detailLabel.leadingAnchor constraintEqualToAnchor:_titleLabel.leadingAnchor],
        [_detailLabel.trailingAnchor constraintEqualToAnchor:_titleLabel.trailingAnchor],
        [_detailLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:2],
        [_detailLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10],

        [_checkView.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
        [_checkView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_checkView.widthAnchor constraintEqualToConstant:22],
        [_checkView.heightAnchor constraintEqualToConstant:22],
    ]];

    // 标题单行被压缩时优先保标题，截断说明（说明本身可多行，不参与压缩）。
    [_titleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh + 1
                                                 forAxis:UILayoutConstraintAxisHorizontal];
    return self;
}

- (void)configureWithSymbol:(NSString *)symbol
                       tint:(UIColor *)tint
                      title:(NSString *)title
                 titleColor:(UIColor *)titleColor
              titleSemibold:(BOOL)semibold
                 titleLines:(NSInteger)titleLines
                     detail:(NSString *)detail
                detailColor:(UIColor *)detailColor
                 checkState:(FLEXingCleanupCheckState)checkState {
    self.iconContainer.hidden = (symbol.length == 0);
    if (symbol.length > 0) {
        UIImageSymbolConfiguration *config =
            [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightMedium];
        self.iconView.image = [UIImage systemImageNamed:symbol withConfiguration:config];
        self.iconView.tintColor = tint;
        self.iconContainer.backgroundColor = [tint colorWithAlphaComponent:0.12];
    }

    self.titleLabel.text = title;
    self.titleLabel.textColor = titleColor;
    self.titleLabel.numberOfLines = MAX(1, titleLines);
    self.titleLabel.lineBreakMode = titleLines > 1 ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
    self.titleLabel.font = [UIFontMetrics.defaultMetrics scaledFontForFont:
        [UIFont systemFontOfSize:15 weight:semibold ? UIFontWeightSemibold : UIFontWeightRegular]];

    self.detailLabel.text = detail;
    self.detailLabel.textColor = detailColor;
    self.detailLabel.hidden = (detail.length == 0);

    if (checkState == FLEXingCleanupCheckNone) {
        self.checkView.hidden = YES;
    } else {
        self.checkView.hidden = NO;
        UIImageSymbolConfiguration *config =
            [UIImageSymbolConfiguration configurationWithPointSize:21 weight:UIImageSymbolWeightMedium];
        BOOL on = (checkState == FLEXingCleanupCheckOn);
        self.checkView.image = [UIImage systemImageNamed:(on ? @"checkmark.circle.fill" : @"circle")
                                        withConfiguration:config];
        self.checkView.tintColor = on ? UIColor.systemBlueColor : UIColor.tertiaryLabelColor;
    }
}

@end

#pragma mark - 清理页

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
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 52, 0, 0);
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

- (NSString *)symbolForCategory:(FLEXingRuleCleanupCategory)category {
    switch (category) {
        case FLEXingRuleCleanupCategoryDuplicate: return @"doc.on.doc";
        case FLEXingRuleCleanupCategoryFailed:    return @"xmark.octagon";
        case FLEXingRuleCleanupCategoryWaiting:   return @"clock";
        case FLEXingRuleCleanupCategoryUnknown:   return @"questionmark.circle";
        case FLEXingRuleCleanupCategoryPending:   return @"hourglass";
        default:                                   return @"circle";
    }
}

- (UIColor *)tintForCategory:(FLEXingRuleCleanupCategory)category {
    switch (category) {
        case FLEXingRuleCleanupCategoryDuplicate: return UIColor.systemOrangeColor;
        case FLEXingRuleCleanupCategoryFailed:    return UIColor.systemRedColor;
        case FLEXingRuleCleanupCategoryWaiting:   return UIColor.systemIndigoColor;
        case FLEXingRuleCleanupCategoryUnknown:   return UIColor.systemGrayColor;
        case FLEXingRuleCleanupCategoryPending:   return UIColor.systemGreenColor;
        default:                                   return UIColor.systemGrayColor;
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
        case kCleanupSummarySection:  return nil;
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

- (FLEXingRuleCleanupCell *)dequeueCleanupCellForTableView:(UITableView *)tableView {
    FLEXingRuleCleanupCell *cell = [tableView dequeueReusableCellWithIdentifier:@"CleanupCell"];
    if (!cell) {
        cell = [[FLEXingRuleCleanupCell alloc] initWithStyle:UITableViewCellStyleDefault
                                             reuseIdentifier:@"CleanupCell"];
    }
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    FLEXingRuleCleanupCell *cell = [self dequeueCleanupCellForTableView:tableView];

    if (indexPath.section == kCleanupSummarySection) {
        NSString *prefix = _appName.length ? [NSString stringWithFormat:@"%@：", _appName] : @"";
        NSUInteger failed = [self countForCategory:FLEXingRuleCleanupCategoryFailed];
        NSUInteger waiting = [self countForCategory:FLEXingRuleCleanupCategoryWaiting];
        NSUInteger unknown = [self countForCategory:FLEXingRuleCleanupCategoryUnknown];
        NSUInteger duplicate = [self countForCategory:FLEXingRuleCleanupCategoryDuplicate];
        NSUInteger pending = [self countForCategory:FLEXingRuleCleanupCategoryPending];
        NSUInteger cleanable = duplicate + failed;
        NSString *detail = [NSString stringWithFormat:
            @"默认勾选 %lu 条（重复 %lu · 装不上 %lu）\n默认不勾：无状态 %lu · 等待中 %lu · 已装载待触发 %lu",
            (unsigned long)cleanable, (unsigned long)duplicate, (unsigned long)failed,
            (unsigned long)unknown, (unsigned long)waiting, (unsigned long)pending];
        [cell configureWithSymbol:@"checklist"
                             tint:UIColor.systemBlueColor
                            title:[NSString stringWithFormat:@"%@启用 %lu 条 · 已安装 %lu 条 · 已停用 %lu 条",
                                   prefix, (unsigned long)_enabledCount,
                                   (unsigned long)_installedCount, (unsigned long)_disabledCount]
                       titleColor:UIColor.labelColor
                    titleSemibold:YES
                       titleLines:0
                           detail:detail
                      detailColor:UIColor.secondaryLabelColor
                       checkState:FLEXingCleanupCheckNone];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    if (indexPath.section == kCleanupCategorySection) {
        FLEXingRuleCleanupCategory category = (FLEXingRuleCleanupCategory)indexPath.row;
        NSUInteger count = [self countForCategory:category];
        BOOL selectable = count > 0;
        FLEXingCleanupCheckState checkState = !selectable
            ? FLEXingCleanupCheckNone
            : (_selected[category] ? FLEXingCleanupCheckOn : FLEXingCleanupCheckOff);
        [cell configureWithSymbol:[self symbolForCategory:category]
                             tint:[self tintForCategory:category]
                            title:[NSString stringWithFormat:@"%@ · %lu 条",
                                   [self titleForCategory:category], (unsigned long)count]
                       titleColor:selectable ? UIColor.labelColor : UIColor.tertiaryLabelColor
                    titleSemibold:selectable
                       titleLines:1
                           detail:[self detailForCategory:category]
                      detailColor:selectable ? UIColor.secondaryLabelColor : UIColor.tertiaryLabelColor
                       checkState:checkState];
        cell.selectionStyle = selectable ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    // 操作区：停用 / 删除
    NSUInteger selectedCount = [self selectedUUIDs].count;
    BOOL actionable = selectedCount > 0;
    BOOL isDisable = (indexPath.row == 0);
    UIColor *tint = !actionable ? UIColor.systemGrayColor
                                : (isDisable ? UIColor.systemBlueColor : UIColor.systemRedColor);
    [cell configureWithSymbol:isDisable ? @"pause.circle.fill" : @"trash.fill"
                         tint:tint
                        title:[NSString stringWithFormat:@"%@（%lu 条）",
                               isDisable ? @"停用所选规则" : @"删除所选规则", (unsigned long)selectedCount]
                   titleColor:actionable ? tint : UIColor.tertiaryLabelColor
                titleSemibold:YES
                   titleLines:1
                       detail:!actionable
                              ? @"先在上方勾选要清理的规则"
                              : (isDisable ? @"保留规则、随时可再启用；重启目标 App 后不再注入"
                                           : @"从本地规则文件移除，不可撤销")
                  detailColor:UIColor.secondaryLabelColor
                   checkState:FLEXingCleanupCheckNone];
    cell.selectionStyle = actionable ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    cell.accessoryType = UITableViewCellAccessoryNone;
    return cell;
}

- (void)reloadCategoryAndActionRows {
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
    for (NSInteger row = 0; row < FLEXingRuleCleanupCategoryCount; row++) {
        [paths addObject:[NSIndexPath indexPathForRow:row inSection:kCleanupCategorySection]];
    }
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
        [self reloadCategoryAndActionRows];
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
