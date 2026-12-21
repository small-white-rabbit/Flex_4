//
//  FLEXingPatchListViewController.m
//  FLEXingManager
//

#import "FLEXingPatchListViewController.h"
#import "FLEXingDesignSystem.h"
#import "FLEXingAppsViewController.h"
#import "FLEXingAppWheelView.h"
#import "FLEXingAppIconLoader.h"
#import "FLEXingRuleExporter.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingPathSearch.h"
#import "../Shared/FLEXingUIStyle.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingShareCenter.h"
#import "../Shared/FLEXingRuleDisplayCell.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Patches/FLEXingRuleEditorController.h"
#import "../Patches/FLEXingHitStats.h"
#import "../Patches/FLEXingRuleAudit.h"

static NSString * const FLEXingBundleIDKey = @"bundleID";
static NSString * const FLEXingAppNameKey = @"appName";
static NSString * const FLEXingRulesKey = @"rules";
static NSString * const FLEXingCollapsedSectionsKey = @"FLEXingCollapsedRuleSections";

/// 规则是否为 BOOL 值类型：优先用已存的 valueType，旧规则退回按 typeEncoding 推断。
static BOOL FLEXingRuleIsBooleanValueRule(FLEXingRule *rule) {
    FLEXingRuleValueType type = rule.valueType;
    if (type == FLEXingRuleValueTypeVoid && rule.typeEncoding.length > 0) {
        type = FLEXingRuleValueTypeForTypeEncoding(rule.typeEncoding);
    }
    return type == FLEXingRuleValueTypeBoolean;
}

/// 规则内容指纹：判断「某个 App 的规则有没有变动过」。
/// 只挑会影响用户判断的字段（是否存在、启停、动作、目标、名称、置顶、精确匹配），
/// 刻意排除 hitCount / lastHitTime / installStatus 这些运行时诊断字段——它们每轮
/// 都在变，纳入指纹会让自愈式切换被命中统计刷屏。
/// 结果按行排序，避免规则顺序变化被误判为内容变动。
static NSString *FLEXingRuleChangeFingerprint(NSArray<FLEXingRule *> *rules) {
    NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithCapacity:rules.count];
    for (FLEXingRule *rule in rules) {
        [lines addObject:[NSString stringWithFormat:@"%@|%d|%d|%d|%@|%@|%d|%d|%@|%@|%d|%d",
                          rule.ruleUUID ?: @"",
                          (int)rule.enabled,
                          (int)rule.action,
                          (int)rule.layer,
                          rule.className ?: @"",
                          rule.selector ?: @"",
                          (int)rule.isClassMethod,
                          (int)rule.pinned,
                          rule.name ?: @"",
                          rule.note ?: @"",
                          (int)rule.preciseTargeting,
                          (int)rule.sameClassIndex]];
    }
    [lines sortUsingSelector:@selector(compare:)];
    return [lines componentsJoinedByString:@"\n"];
}

/// 开关记录 ruleUUID，避免按 row 定位在排序/刷新后错位。
@interface FLEXingRuleSwitch : UISwitch
@property (nonatomic, copy) NSString *ruleUUID;
@end

@implementation FLEXingRuleSwitch
@end

/// 分组头：右侧箭头是收纳该应用规则的「抽屉」，点击整行即可展开/收起。
@interface FLEXingRuleSectionHeaderView : UITableViewHeaderFooterView
@property (nonatomic, strong) UILabel *flexTitleLabel;
@property (nonatomic, strong) UILabel *flexPrefixLabel;
@property (nonatomic, strong) UILabel *flexDetailLabel;
@property (nonatomic, strong) UISegmentedControl *flexStateControl;
@property (nonatomic, strong) UIImageView *flexChevronView;
@property (nonatomic, strong) UIButton *flexMenuButton;
@property (nonatomic, strong) NSLayoutConstraint *titleToDetailConstraint;
@property (nonatomic, strong) NSLayoutConstraint *controlToDetailConstraint;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, assign) NSInteger flexStateIndex;
@property (nonatomic, assign) BOOL flexCollapsed;
/// 三段式 FLEX 状态变化回调：返回是否保存成功，失败时控件回退到原状态。
@property (nonatomic, copy) BOOL (^onFlexStateChange)(NSString *bundleID, NSInteger state);
- (void)configureWithTitle:(NSString *)title
                    detail:(NSString *)detail
                 collapsed:(BOOL)collapsed
              showsChevron:(BOOL)showsChevron
            flexStateIndex:(NSInteger)flexStateIndex;
@end

@implementation FLEXingRuleSectionHeaderView

- (instancetype)initWithReuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithReuseIdentifier:reuseIdentifier];
    if (self) {
        self.contentView.backgroundColor = FLEXingDSColorBackground();

        _flexTitleLabel = [[UILabel alloc] init];
        _flexTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _flexTitleLabel.font = FLEXingDSFontSectionTitle();
        _flexTitleLabel.textColor = UIColor.secondaryLabelColor;
        _flexTitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        _flexPrefixLabel = [[UILabel alloc] init];
        _flexPrefixLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _flexPrefixLabel.hidden = YES;
        _flexPrefixLabel.text = @"Flex";
        _flexPrefixLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        _flexPrefixLabel.textColor = UIColor.secondaryLabelColor;

        _flexStateControl = [[UISegmentedControl alloc] initWithItems:@[@"关闭", @"开启", @"自动打开"]];
        _flexStateControl.translatesAutoresizingMaskIntoConstraints = NO;
        _flexStateControl.hidden = YES;
        _flexStateControl.accessibilityLabel = @"FLEX 状态";
        _flexStateControl.apportionsSegmentWidthsByContent = YES;
        UIFont *segmentFont = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
        [_flexStateControl setTitleTextAttributes:@{NSFontAttributeName: segmentFont}
                                         forState:UIControlStateNormal];
        [_flexStateControl addTarget:self
                              action:@selector(flexStateControlChanged:)
                    forControlEvents:UIControlEventValueChanged];

        _flexDetailLabel = [[UILabel alloc] init];
        _flexDetailLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _flexDetailLabel.font = FLEXingDSFontFootnote();
        _flexDetailLabel.textColor = UIColor.tertiaryLabelColor;
        _flexDetailLabel.textAlignment = NSTextAlignmentRight;
        // 小屏下允许详情略收缩，避免和左侧三段控件互相顶开。
        [_flexDetailLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh
                                                         forAxis:UILayoutConstraintAxisHorizontal];

        _flexChevronView = [[UIImageView alloc] init];
        _flexChevronView.translatesAutoresizingMaskIntoConstraints = NO;
        _flexChevronView.tintColor = UIColor.tertiaryLabelColor;
        _flexChevronView.contentMode = UIViewContentModeCenter;

        _flexMenuButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _flexMenuButton.translatesAutoresizingMaskIntoConstraints = NO;
        _flexMenuButton.tintColor = UIColor.tertiaryLabelColor;
        _flexMenuButton.showsMenuAsPrimaryAction = YES;
        UIImageSymbolConfiguration *menuIconConfig =
            [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
        [_flexMenuButton setImage:[UIImage systemImageNamed:@"ellipsis" withConfiguration:menuIconConfig]
                         forState:UIControlStateNormal];
        _flexMenuButton.accessibilityLabel = @"应用操作";

        [self.contentView addSubview:_flexTitleLabel];
        [self.contentView addSubview:_flexPrefixLabel];
        [self.contentView addSubview:_flexStateControl];
        [self.contentView addSubview:_flexDetailLabel];
        [self.contentView addSubview:_flexChevronView];
        [self.contentView addSubview:_flexMenuButton];

        _titleToDetailConstraint =
            [_flexDetailLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_flexTitleLabel.trailingAnchor constant:8];
        _controlToDetailConstraint =
            [_flexDetailLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_flexStateControl.trailingAnchor constant:6];

        [NSLayoutConstraint activateConstraints:@[
            [_flexTitleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],
            [_flexTitleLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],

            [_flexPrefixLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],
            [_flexPrefixLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],

            [_flexStateControl.leadingAnchor constraintEqualToAnchor:_flexPrefixLabel.trailingAnchor constant:4],
            [_flexStateControl.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_flexStateControl.widthAnchor constraintEqualToConstant:138],
            [_flexStateControl.heightAnchor constraintEqualToConstant:24],

            _titleToDetailConstraint,
            [_flexDetailLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],

            [_flexChevronView.leadingAnchor constraintEqualToAnchor:_flexDetailLabel.trailingAnchor constant:6],
            [_flexChevronView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_flexChevronView.widthAnchor constraintEqualToConstant:16],
            [_flexChevronView.heightAnchor constraintEqualToConstant:16],

            [_flexMenuButton.leadingAnchor constraintEqualToAnchor:_flexChevronView.trailingAnchor constant:2],
            [_flexMenuButton.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-8],
            [_flexMenuButton.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_flexMenuButton.widthAnchor constraintEqualToConstant:32],
            [_flexMenuButton.heightAnchor constraintEqualToConstant:44],
        ]];
    }
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.bundleID = nil;
    self.onFlexStateChange = nil;
    self.flexMenuButton.menu = nil;
}

- (void)configureWithTitle:(NSString *)title
                    detail:(NSString *)detail
                 collapsed:(BOOL)collapsed
              showsChevron:(BOOL)showsChevron
            flexStateIndex:(NSInteger)flexStateIndex {
    self.flexTitleLabel.text = title;
    self.flexDetailLabel.text = detail;
    self.flexChevronView.hidden = !showsChevron;
    self.flexMenuButton.hidden = !showsChevron;
    self.flexChevronView.image = [UIImage systemImageNamed:(collapsed ? @"chevron.right" : @"chevron.down")];
    // 收起后整行变淡，方便快速扫视哪些应用已收纳
    self.flexTitleLabel.textColor = collapsed ? UIColor.tertiaryLabelColor : UIColor.secondaryLabelColor;

    // 有应用分组时用三段式 FLEX 状态替换左侧应用名；空态/跨 App 提示仍显示标题文字。
    BOOL showsFlexState = showsChevron && flexStateIndex >= 0;
    self.flexTitleLabel.hidden = showsFlexState;
    self.flexPrefixLabel.hidden = !showsFlexState;
    self.flexStateControl.hidden = !showsFlexState;
    self.titleToDetailConstraint.active = !showsFlexState;
    self.controlToDetailConstraint.active = showsFlexState;
    if (showsFlexState) {
        self.flexStateIndex = MIN(flexStateIndex, 2);
        self.flexCollapsed = collapsed;
        self.flexStateControl.selectedSegmentIndex = self.flexStateIndex;
        [self applyFlexStateAppearance:self.flexStateIndex collapsed:collapsed];
    }
}

/// 与 App 详情页三段式开关一致的配色：关闭=中性白，开启=绿，自动打开=蓝。
- (void)applyFlexStateAppearance:(NSInteger)index collapsed:(BOOL)collapsed {
    UIColor *accent = index == 2 ? UIColor.systemBlueColor
                    : (index == 1 ? UIColor.systemGreenColor : UIColor.secondaryLabelColor);
    self.flexStateControl.selectedSegmentTintColor =
        index == 0 ? UIColor.systemBackgroundColor : accent;
    [self.flexStateControl setTitleTextAttributes:@{
        NSForegroundColorAttributeName: index == 0 ? UIColor.secondaryLabelColor : UIColor.whiteColor,
        NSFontAttributeName: [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium],
    } forState:UIControlStateSelected];
    [self.flexStateControl setTitleTextAttributes:@{
        NSForegroundColorAttributeName: collapsed ? UIColor.tertiaryLabelColor : UIColor.secondaryLabelColor,
        NSFontAttributeName: [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium],
    } forState:UIControlStateNormal];
    self.flexStateControl.alpha = collapsed ? 0.65 : 1.0;
}

- (void)flexStateControlChanged:(UISegmentedControl *)sender {
    NSInteger previous = self.flexStateIndex;
    NSInteger state = sender.selectedSegmentIndex;
    BOOL ok = YES;
    if (self.onFlexStateChange && self.bundleID.length > 0) {
        ok = self.onFlexStateChange(self.bundleID, state);
    }
    self.flexStateIndex = ok ? state : previous;
    self.flexStateControl.selectedSegmentIndex = self.flexStateIndex;
    [self applyFlexStateAppearance:self.flexStateIndex collapsed:self.flexCollapsed];
}
@end

@interface FLEXingPatchListViewController () <UISearchResultsUpdating, UISearchBarDelegate,
    UITableViewDragDelegate, UITableViewDropDelegate, UIGestureRecognizerDelegate>

@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, copy) NSString *query;
@property (nonatomic, copy) NSArray<FLEXingRule *> *allRules;
@property (nonatomic, copy) NSArray<NSDictionary *> *sections;
/// 搜索在当前 App 无命中时，其它 App 的命中情况（bundleID / 应用名 / 条数）。
/// 存在的意义：本页搜索严格限定当前选中 App，导入 AI 规则后若停在别的 App，
/// 用户会以为「规则没导入成功」。这里把其它 App 的命中亮出来并可一键切换。
@property (nonatomic, copy) NSArray<NSDictionary *> *crossAppHits;
/// 搜索关键词命中的应用（来自滚轮里有规则的 App），以独立分组显示在规则列表上方，点选可切换。
@property (nonatomic, copy) NSArray<NSDictionary *> *appSearchHits;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *appNames;
/// bundleID → 已安装应用信息（图标路径、真实名称）。
@property (nonatomic, copy) NSDictionary<NSString *, FLEXingAppInfo *> *appInfoByBundle;
/// 图标缓存，避免每次重建滚轮都重新读取。
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *iconCache;
/// 占位图缓存，避免每次刷新都在主线程重绘首字图标。
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *placeholderIconCache;
/// 正在后台加载的 bundleID，防止重复发起图标 IO。
@property (nonatomic, strong) NSMutableSet<NSString *> *loadingIconBundleIDs;
/// 顶部 App 滚轮、滚轮数据、当前选中的 App。
@property (nonatomic, strong) FLEXingAppWheelView *appWheel;
@property (nonatomic, copy) NSArray<FLEXingAppWheelItem *> *wheelItems;
@property (nonatomic, copy) NSString *selectedBundleID;
/// 本次运行期间出现过规则的 App：规则被全部删空后仍保留在滚轮里，
/// 等管理 App 下次冷启动时自然消失（用户要求不要立刻从测试台消失）。
@property (nonatomic, strong) NSMutableSet<NSString *> *sessionRetainedBundleIDs;
@property (nonatomic, strong) UILabel *summaryLabel;
/// bundleID → 规则内容指纹（见 FLEXingRuleChangeFingerprint）。
/// 每次 reloadRules 重算并与上一轮比对：哪个 App 的指纹变了，就把滚轮切过去。
/// 这样「默认打开哪个 App」不再取决于管理 App 启动时机或“最后一条规则”的数组顺序，
/// 而是取决于「谁刚刚变过」——无论变动来自测试台、App 详情页、导入，还是目标 App 内新建。
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *ruleFingerprints;
/// 第一轮只建立基线，不触发切换，避免刚进页面就被判断成“有变动”。
@property (nonatomic, assign) BOOL hasRuleFingerprintBaseline;
/// 最近一次自动切换的目标与时间，仅在概况行做几秒提示，说明“为什么自己跳过去了”。
@property (nonatomic, copy) NSString *lastAutoSwitchBundleID;
@property (nonatomic, assign) NSTimeInterval lastAutoSwitchTime;
/// 合并通知触发的重算：一次导入 / 批量启停会连发多条 Darwin 通知，
/// 每条都全量扫描一遍 App 容器很浪费，这里压成一次。
@property (nonatomic, assign) BOOL reloadPending;
/// 规则显示倒序：YES 时非置顶规则按添加倒序排列（最新加的排最前）。
/// 入口在分组头「…」菜单的「倒序」项（带勾选态），选择自动记忆，下次沿用。
@property (nonatomic, assign) BOOL sortDescending;
// 分组收纳：记录已收起的 bundleID，持久化到 NSUserDefaults
@property (nonatomic, strong) NSMutableSet<NSString *> *collapsedBundleIDs;
/// 上次重建列表时的上下文，用于判断返回列表时是否真的需要 reloadData。
@property (nonatomic, copy) NSString *lastBuiltSelectedBundleID;
@property (nonatomic, copy) NSString *lastBuiltQuery;
/// 上次重建时的规则内容指纹。必须用指纹而不是对象比较：store 返回的是同一批对象，
/// 原地改置顶等字段后两个数组内容恒等，会被误判为「没变化」而跳过重排。
@property (nonatomic, copy) NSString *lastBuiltRulesFingerprint;
// 长按分组头拖动排序
@property (nonatomic, strong) UILongPressGestureRecognizer *sectionReorderGesture;
@property (nonatomic, copy) NSString *draggingSectionBundleID;
@property (nonatomic, assign) NSInteger pendingSectionTargetIndex;
// 长按排序松手后短时间内忽略分组头点击，避免“拖完顺带收起”
@property (nonatomic, assign) NSTimeInterval lastSectionReorderEndTime;
// 多选编辑模式
@property (nonatomic, strong) UIBarButtonItem *selectBarButton;
@property (nonatomic, strong) UIBarButtonItem *doneBarButton;
@property (nonatomic, strong) UIBarButtonItem *enableSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *disableSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *deleteSelectedButton;
@property (nonatomic, strong) UIBarButtonItem *setActionSelectedButton;
// 最近一次批量启用 / 停用的规则 UUID：列表用浅绿 / 浅红底色区分，
// 单条开关拨动后清除该条标记，回到常规底色。
@property (nonatomic, strong) NSMutableSet<NSString *> *recentBatchEnabledRuleIDs;
@property (nonatomic, strong) NSMutableSet<NSString *> *recentBatchDisabledRuleIDs;
// 半自动二分定位：只保存本次会话，置顶规则与测试期间新增规则不参与。
@property (nonatomic, copy) NSString *ruleBisectBundleID;
@property (nonatomic, copy) NSArray<NSString *> *ruleBisectAllIDs;
@property (nonatomic, copy) NSArray<NSString *> *ruleBisectCandidateIDs;
@property (nonatomic, copy) NSArray<NSString *> *ruleBisectActiveIDs;
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *ruleBisectOriginalEnabled;
@property (nonatomic, assign) NSUInteger ruleBisectRound;
/// bundleID → (ruleUUID → 命中快照)，跨进程从各 App 容器读取。
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary<NSString *, NSDictionary<NSString *, id> *> *> *hitStatsByBundle;
/// 命中统计 / 容器导入都跨进程扫文件，统一放后台，避免进页面或切前台卡顿。
@property (nonatomic, assign) BOOL loadingHitStats;
@property (nonatomic, assign) NSTimeInterval lastHitStatsLoadTime;
@property (nonatomic, assign) BOOL importingContainerRules;
@property (nonatomic, assign) NSTimeInterval lastContainerImportTime;

- (void)setupHeaderView;
- (void)toggleSortDescending;
- (NSInteger)flexStateIndexForBundleID:(NSString *)bundleID;
- (BOOL)saveFlexState:(NSInteger)state forBundleID:(NSString *)bundleID;
- (void)rebuildWheel;
- (void)wheelDidSelectIndex:(NSInteger)index;
- (void)reloadRulesFromStorePreservingScroll:(BOOL)preserveScroll;
- (void)applyInstallStatusesFromStats;
- (void)scheduleContainerImportIfNeeded;
- (void)scheduleHitStatsLoadIfNeeded;
- (void)reloadVisibleRuleRows;
- (void)_refreshVisibleRuleSectionHeaders;
/// 把 sections / allRules 里的规则对象换成 store 里的最新对象。
/// store 在容器导入 / 回前台时会整体重载；旧引用不会跟着变，启停只改旧对象时
/// 界面就表现为「点了没反应，切个页才看到另一套状态」。
- (void)_syncRuleReferencesWithStore;
/// 就地刷新可见行 + 分组头 + 概况（不整表 reloadData）。
- (void)_refreshRulePresentation;
/// 批量启停的唯一入口：立即改内存、标批量底色、同步引用并刷新界面，最后合并落盘。
- (void)_applyBulkEnabled:(BOOL)enabled toRuleUUIDs:(NSArray<NSString *> *)uuids;
/// 批量启停的界面收尾（底色 / 引用同步 / 就地刷新 / 校验兜底 / 合并落盘）。
- (void)_finishBulkEnabled:(BOOL)enabled uuids:(NSArray<NSString *> *)uuids;
/// 半自动定位一轮同时包含启用与停用，合并成一次刷新、一次底色更新、一次落盘。
- (void)_applyBulkEnabledRuleIDs:(NSArray<NSString *> *)enabledIDs
                  disabledRuleIDs:(NSArray<NSString *> *)disabledIDs;
- (void)_finishBulkEnabledRuleIDs:(NSArray<NSString *> *)enabledIDs
                   disabledRuleIDs:(NSArray<NSString *> *)disabledIDs;
/// 列表里属于 uuids 的规则是否都已处于目标状态（用于校验兜底）。
- (BOOL)_allTargetRowsMatchEnabled:(BOOL)enabled uuids:(NSArray<NSString *> *)uuids;
- (void)beginRuleBisectionForBundleID:(NSString *)bundleID;
- (void)startFreshRuleBisectionForBundleID:(NSString *)bundleID;
- (void)resumeSavedRuleBisectionForBundleID:(NSString *)bundleID;
- (void)showNextRuleBisectionRound;
- (void)presentRuleBisectionStartPrompt;
- (void)presentRuleBisectionRoundPrompt;
- (void)ruleBisectionAnswerEffectRemains:(BOOL)effectRemains;
- (void)finishRuleBisection;
- (void)cancelRuleBisection;
- (void)switchRuleBisectionToManual;
- (void)presentRuleBisectionAlertAfterPersist:(UIAlertController *)alert;
- (void)clearRuleBisectionState;
- (void)_resetRuleBisectionMemory;
- (BOOL)ruleBisectionCandidatesAreValid;
- (NSString *)_ruleBisectionMenuTitleForBundleID:(NSString *)bundleID;
- (NSString *)_ruleBisectSessionKeyForBundleID:(NSString *)bundleID;
- (NSDictionary *)_savedRuleBisectionForBundleID:(NSString *)bundleID;
- (NSDictionary *)_ruleBisectionStateDictionaryWithPhase:(NSString *)phase;
- (void)_persistRuleBisectionStateWithPhase:(NSString *)phase;
- (void)_removeSavedRuleBisectionForBundleID:(NSString *)bundleID;
- (NSUInteger)_enabledNonPinnedRuleCountForBundleID:(NSString *)bundleID;
- (void)presentResumePromptForBundleID:(NSString *)bundleID saved:(NSDictionary *)saved;
- (void)_configureRuleCell:(FLEXingRuleDisplayCell *)cell
                     rule:(FLEXingRule *)rule
                  editing:(BOOL)editing;
- (void)restoreScrollOffset:(CGPoint)offset;
/// 切到指定 App 但保留当前关键词：用于「搜索命中在其它 App」时的跳转。
- (void)switchToBundleKeepingQuery:(NSString *)bundleID;
- (void)switchToBundleFromAppSearch:(NSString *)bundleID;
- (NSArray<NSDictionary *> *)_appSearchHitsForQuery:(NSString *)query;
- (BOOL)_hasAppSearchSection;
- (NSInteger)_ruleSectionIndexForTableSection:(NSInteger)tableSection;
- (NSDictionary *)_ruleGroupForTableSection:(NSInteger)tableSection;
- (UIImage *)wheelIconForBundle:(NSString *)bundleID displayName:(NSString *)name;
- (BOOL)hasActiveFilter;

@end

// 规则显示倒序偏好（测试台分组头「…」菜单）
static NSString * const kFLEXingPatchListSortDescendingKey = @"FLEXingPatchListSortDescending";
// 半自动定位进度记忆：按 bundleID 存入 Manager 自己的 NSUserDefaults，跨重启/转手动后仍可继续。
static NSString * const kFLEXingRuleBisectSessionKeyPrefix = @"FLEXingRuleBisectSession_";
static NSString * const kFLEXingBisectPhaseRunning = @"running";
static NSString * const kFLEXingBisectPhaseManual = @"manual";

@implementation FLEXingPatchListViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"测试台";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.iconCache = [NSMutableDictionary dictionary];
    self.placeholderIconCache = [NSMutableDictionary dictionary];
    self.loadingIconBundleIDs = [NSMutableSet set];
    self.sessionRetainedBundleIDs = [NSMutableSet set];
    self.recentBatchEnabledRuleIDs = [NSMutableSet set];
    self.recentBatchDisabledRuleIDs = [NSMutableSet set];
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;

    // 分组头抽屉 + 长按拖动排序
    [self.tableView registerClass:FLEXingRuleSectionHeaderView.class
        forHeaderFooterViewReuseIdentifier:@"AppHeader"];
    self.tableView.dragInteractionEnabled = YES;
    self.tableView.dragDelegate = self;
    self.tableView.dropDelegate = self;

    // 测试台一次只显示一个 App 的规则，默认全部展开；
    // 不沿用旧版「多 App 抽屉」持久化的收纳状态。
    self.collapsedBundleIDs = [NSMutableSet set];

    self.sectionReorderGesture = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleSectionReorder:)];
    self.sectionReorderGesture.minimumPressDuration = 0.4;
    // 不吞掉触摸，避免影响行拖动和单击
    self.sectionReorderGesture.cancelsTouchesInView = NO;
    self.sectionReorderGesture.delegate = self;
    [self.tableView addGestureRecognizer:self.sectionReorderGesture];

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    // 搜索激活时保持导航栏可见，避免搜索框上移盖住左右两侧的导航按钮。
    self.searchController.hidesNavigationBarDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"空格分层搜索：祖先 类 方法";
    self.searchController.searchBar.delegate = self;
    self.navigationItem.searchController = self.searchController;
    // 搜索框常驻导航栏顶部，不随列表滚动隐藏；顶部滚轮只负责切换 App。
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                             target:self
                             action:@selector(addTapped)];
    // 多选编辑模式：右上角"选择"/"完成"互换，底部工具栏批量删除
    self.selectBarButton = [[UIBarButtonItem alloc]
        initWithTitle:@"选择" style:UIBarButtonItemStylePlain
               target:self action:@selector(enterSelectMode)];
    self.doneBarButton = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(exitSelectMode)];
    self.enableSelectedButton = [[UIBarButtonItem alloc]
        initWithTitle:@"启用" style:UIBarButtonItemStylePlain
               target:self action:@selector(enableSelectedRules)];
    self.disableSelectedButton = [[UIBarButtonItem alloc]
        initWithTitle:@"停用" style:UIBarButtonItemStylePlain
               target:self action:@selector(disableSelectedRules)];
    self.deleteSelectedButton = [[UIBarButtonItem alloc]
        initWithTitle:@"删除" style:UIBarButtonItemStylePlain
               target:self action:@selector(deleteSelectedRules)];
    self.deleteSelectedButton.tintColor = UIColor.systemRedColor;

    self.setActionSelectedButton = [[UIBarButtonItem alloc]
        initWithTitle:@"设置动作" style:UIBarButtonItemStylePlain
               target:self action:@selector(setActionForSelectedRules)];
    self.setActionSelectedButton.enabled = NO;

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                      target:self action:@selector(addTapped)],
        self.selectBarButton,
    ];

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];

    // 显示倒序自动记忆：上次选了倒序，下次进入测试台仍是倒序。
    self.sortDescending = [NSUserDefaults.standardUserDefaults
        boolForKey:kFLEXingPatchListSortDescendingKey];

    [self setupHeaderView];
    [self reloadRules];
    [self loadAppNames];

    // 注入侧写入规则后由 AppDelegate 转发：前台时自动刷新列表，无需手动下拉。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(rulesDidSync:)
                                                 name:FLEXingManagerRulesDidSyncNotification
                                               object:nil];

    // 从别的 App 切回管理 App 时补一次：目标 App 内的规则变动不一定在后台投递
    // Darwin 通知（系统可能挂起本进程），回前台是最后一个可靠的重算时机。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationDidBecomeActive:)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    [self requestReload];
}

/// 通知驱动的重算入口：多次通知在 0.15 秒内合并成一次，避免批量启停规则时
/// 反复全量导入容器规则（每次都要枚举已安装 App 并读取各自沙盒）。
- (void)requestReload {
    if (self.reloadPending) return;
    self.reloadPending = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.reloadPending = NO;
        [strongSelf reloadRules];
    });
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - 多选编辑模式

- (void)enterSelectMode {
    BOOL hasRule = NO;
    for (FLEXingRule *rule in self.allRules) {
        if (self.selectedBundleID.length > 0 &&
            [rule.bundleIdentifier isEqualToString:self.selectedBundleID]) {
            hasRule = YES;
            break;
        }
    }
    if (!hasRule) {
        [self showAlert:@"暂无规则" message:@"当前应用还没有规则，请先添加规则。"];
        return;
    }
    [self.tableView setEditing:YES animated:YES];

    self.navigationItem.rightBarButtonItems = @[self.doneBarButton];
    self.navigationItem.leftBarButtonItem = nil;

    self.toolbarItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],
        self.enableSelectedButton,
        self.disableSelectedButton,
        self.deleteSelectedButton,
        self.setActionSelectedButton,
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],
    ];
    [self.navigationController setToolbarHidden:NO animated:YES];
    [self updateDeleteButtonTitle];
}

- (void)exitSelectMode {
    [self.tableView setEditing:NO animated:YES];
    // 就地恢复可见规则行的开关与配色（编辑态下新建的行没有开关），不整表重建。
    [self reloadVisibleRuleRows];

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                      target:self action:@selector(addTapped)],
        self.selectBarButton,
    ];
    self.navigationItem.leftBarButtonItem = nil;
    [self.navigationController setToolbarHidden:YES animated:YES];
}

- (void)updateDeleteButtonTitle {
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows ?: @[];
    BOOL hasSelection = selected.count > 0;

    // 标题固定，不追加选中数量，避免工具栏文字抖动。
    self.enableSelectedButton.title = @"启用";
    self.disableSelectedButton.title = @"停用";
    self.deleteSelectedButton.title = @"删除";

    self.enableSelectedButton.enabled = hasSelection;
    self.disableSelectedButton.enabled = hasSelection;
    self.deleteSelectedButton.enabled = hasSelection;
    self.setActionSelectedButton.enabled = hasSelection;
}

- (NSArray<FLEXingRule *> *)selectedRules {
    NSMutableArray<FLEXingRule *> *result = [NSMutableArray array];
    for (NSIndexPath *indexPath in self.tableView.indexPathsForSelectedRows ?: @[]) {
        FLEXingRule *rule = [self ruleAtIndexPath:indexPath];
        if (rule) [result addObject:rule];
    }
    return result;
}

- (void)setSelectedRulesEnabled:(BOOL)enabled {
    NSArray<FLEXingRule *> *targets = [self selectedRules];
    if (targets.count == 0) return;

    NSMutableArray<NSString *> *uuids = [NSMutableArray arrayWithCapacity:targets.count];
    for (FLEXingRule *rule in targets) {
        if (rule.ruleUUID.length > 0) [uuids addObject:rule.ruleUUID];
    }
    if (uuids.count == 0) return;

    // 与分组头「启用 / 关闭全部规则」走同一条路径：按 UUID 改内存 + 合并落盘。
    [self _applyBulkEnabled:enabled toRuleUUIDs:uuids];
    [self exitSelectMode];
}

- (void)enableSelectedRules  { [self setSelectedRulesEnabled:YES]; }
- (void)disableSelectedRules { [self setSelectedRulesEnabled:NO]; }

- (void)deleteSelectedRules {
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows;
    if (selected.count == 0) return;

    NSMutableArray<FLEXingRule *> *toDelete = [NSMutableArray array];
    for (NSIndexPath *ip in selected) {
        NSDictionary *group = [self _ruleGroupForTableSection:ip.section];
        if (!group) continue;
        NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
        if (ip.row >= 0 && ip.row < (NSInteger)rules.count) {
            FLEXingRule *rule = rules[(NSUInteger)ip.row];
            if (rule) [toDelete addObject:rule];
        }
    }

    NSString *msg = [NSString stringWithFormat:@"确认删除 %lu 条规则？此操作不可撤销。", (unsigned long)toDelete.count];
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"批量删除", msg, @"删除", @"取消", YES, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        // 批量删除：一次性内存过滤 + 一次落盘，避免逐条写盘造成卡顿
        NSMutableArray<NSString *> *uuids = [NSMutableArray arrayWithCapacity:toDelete.count];
        for (FLEXingRule *rule in toDelete) {
            if (rule.ruleUUID) [uuids addObject:rule.ruleUUID];
        }
        [[FLEXingRuleStore sharedStore] deleteLocalRulesWithUUIDs:uuids error:nil];
        [strongSelf exitSelectMode];
        [strongSelf reloadRules];
    });
}

- (void)setActionForSelectedRules {
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows;
    if (selected.count == 0) return;

    // 收集选中规则
    NSMutableArray<FLEXingRule *> *targets = [NSMutableArray array];
    for (NSIndexPath *ip in selected) {
        NSDictionary *group = [self _ruleGroupForTableSection:ip.section];
        if (!group) continue;
        NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
        if (ip.row >= 0 && ip.row < (NSInteger)rules.count) {
            FLEXingRule *rule = rules[(NSUInteger)ip.row];
            if (rule) [targets addObject:rule];
        }
    }
    if (targets.count == 0) return;

    // 与单条编辑保持一致的选项列表（同 FLEXingRuleDetailController._pickAction）
    // 每项：@[ action_number, display_title, required_layer ]
    // required_layer: 0=L1, 1=L2, 2=L3
    NSMutableArray<NSArray *> *options = [NSMutableArray arrayWithArray:@[
        @[@(FLEXingRuleActionHidden),              @"隐藏元素（保留占位）",        @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionAlphaZero),           @"透明并禁用交互",              @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionDisableInteraction),  @"禁用元素交互",               @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionRemoveFromSuperview), @"从父视图移除（高风险）",      @(FLEXingRuleLayerL2)],
        @[@(FLEXingRuleActionSkip),                @"跳过方法（L1）",             @(FLEXingRuleLayerL1)],
        @[@(FLEXingRuleActionReturnValue),         @"覆盖返回值（L1）",           @(FLEXingRuleLayerL1)],
        @[@(FLEXingRuleActionSetArgument),         @"修改参数（L1）",             @(FLEXingRuleLayerL1)],
        @[@(FLEXingRuleActionCallOrigThenOverride),@"调用后覆盖（L1）",           @(FLEXingRuleLayerL1)],
    ]];

    // 选中的规则里有 BOOL 值类型时，提供批量改成 NO / YES 的快捷动作。
    NSUInteger boolEligible = 0;
    for (FLEXingRule *rule in targets) {
        if (rule.layer == FLEXingRuleLayerL1 && FLEXingRuleIsBooleanValueRule(rule)) {
            boolEligible++;
        }
    }
    if (boolEligible > 0) {
        NSUInteger insertIndex = options.count;
        for (NSUInteger i = 0; i < options.count; i++) {
            if ([options[i][0] integerValue] == FLEXingRuleActionReturnValue) {
                insertIndex = i + 1;
                break;
            }
        }
        NSArray<NSArray *> *boolOptions = @[
            @[@(FLEXingRuleActionReturnValue), @"覆盖返回值为 NO（BOOL）",  @(FLEXingRuleLayerL1), @"NO"],
            @[@(FLEXingRuleActionReturnValue), @"覆盖返回值为 YES（BOOL）", @(FLEXingRuleLayerL1), @"YES"],
        ];
        [options insertObjects:boolOptions
                     atIndexes:[NSIndexSet indexSetWithIndexesInRange:
                                NSMakeRange(insertIndex, boolOptions.count)]];
    }

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"批量设置动作（%lu 条）", (unsigned long)targets.count]
                         message:@"不兼容当前规则 layer / 值类型的动作将自动跳过"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    for (NSArray *option in options) {
        FLEXingRuleAction newAction = (FLEXingRuleAction)[option[0] integerValue];
        NSString *title = option[1];
        FLEXingRuleLayer requiredLayer = (FLEXingRuleLayer)[option[2] integerValue];
        NSString *boolLiteral = option.count > 3 ? option[3] : nil;

        // 预计算本动作能覆盖几条规则，把数字加到标题里供参考
        NSUInteger eligible = 0;
        for (FLEXingRule *rule in targets) {
            if (rule.layer != requiredLayer) continue;
            if (boolLiteral.length > 0 && !FLEXingRuleIsBooleanValueRule(rule)) continue;
            eligible++;
        }
        NSString *fullTitle = eligible == targets.count
            ? title
            : [NSString stringWithFormat:@"%@ · 仅 %lu/%lu 条兼容", title, (unsigned long)eligible, (unsigned long)targets.count];

        [sheet addAction:[UIAlertAction actionWithTitle:fullTitle
                                                 style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction *a) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (boolLiteral.length > 0) {
                [strongSelf applyBoolReturnValue:boolLiteral
                                   requiredLayer:requiredLayer
                                         toRules:targets];
            } else {
                [strongSelf applyAction:newAction requiredLayer:requiredLayer toRules:targets];
            }
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    // iPad popover 锚定到工具栏按钮
    sheet.popoverPresentationController.barButtonItem = self.setActionSelectedButton;
    [self presentViewController:sheet animated:YES completion:nil];
}

/// 对 `rules` 里 layer 匹配的条目批量设置 action，不匹配的跳过并汇报。
- (void)applyAction:(FLEXingRuleAction)newAction
      requiredLayer:(FLEXingRuleLayer)requiredLayer
            toRules:(NSArray<FLEXingRule *> *)rules {
    NSUInteger applied = 0, skipped = 0;
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    for (FLEXingRule *rule in rules) {
        // 选中列表里的对象可能是 store 重载前的旧快照：先取 store 里的最新对象再改，
        // 否则整条回写会把期间发生的启停 / 其它修改覆盖回旧值。
        FLEXingRule *current = [store localRuleWithUUID:rule.ruleUUID];
        if (!current) continue;
        if (current.layer != requiredLayer) {
            skipped++;
            continue;
        }
        current.action = newAction;
        [store saveLocalRule:current error:nil];
        applied++;
    }

    [self exitSelectMode];
    [self reloadRules];

    NSString *actionName = FLEXingRuleActionDisplayName(newAction);
    NSMutableString *msg = [NSMutableString stringWithFormat:
        @"已将 %lu 条规则的动作改为「%@」。", (unsigned long)applied, actionName];
    if (skipped > 0) {
        NSString *expectedLayerName = requiredLayer == FLEXingRuleLayerL1 ? @"L1 方法"
                                    : requiredLayer == FLEXingRuleLayerL2 ? @"L2 元素" : @"L3 布局";
        [msg appendFormat:@"\n\n跳过 %lu 条（规则 layer 不是 %@，动作不兼容）。",
            (unsigned long)skipped, expectedLayerName];
    }

    UIAlertController *result = [UIAlertController
        alertControllerWithTitle:@"批量修改完成"
                         message:msg
                  preferredStyle:UIAlertControllerStyleAlert];
    [result addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:result animated:YES completion:nil];
}

/// 批量把 BOOL 规则改成「覆盖返回值 = NO / YES」。
- (void)applyBoolReturnValue:(NSString *)literal
               requiredLayer:(FLEXingRuleLayer)requiredLayer
                     toRules:(NSArray<FLEXingRule *> *)rules {
    NSUInteger applied = 0, skipped = 0;
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    NSMutableArray<FLEXingRule *> *changed = [NSMutableArray array];
    for (FLEXingRule *rule in rules) {
        FLEXingRule *current = [store localRuleWithUUID:rule.ruleUUID];
        if (!current) continue;
        if (current.layer != requiredLayer || !FLEXingRuleIsBooleanValueRule(current)) {
            skipped++;
            continue;
        }
        current.action = FLEXingRuleActionReturnValue;
        current.valueType = FLEXingRuleValueTypeBoolean;
        current.value = literal;
        [changed addObject:current];
        applied++;
    }

    NSError *error = nil;
    if (changed.count > 0) {
        [store saveLocalRulesMerged:changed error:&error];
    }
    [self exitSelectMode];
    [self reloadRules];

    NSMutableString *msg = [NSMutableString stringWithFormat:
        @"已将 %lu 条 BOOL 规则设为「覆盖返回值 = %@」。", (unsigned long)applied, literal];
    if (skipped > 0) {
        [msg appendFormat:@"\n\n跳过 %lu 条（非 L1 方法规则或不是 BOOL 值类型）。", (unsigned long)skipped];
    }
    if (error) {
        [msg appendFormat:@"\n\n保存失败：%@", error.localizedDescription];
    }

    UIAlertController *result = [UIAlertController
        alertControllerWithTitle:@"批量修改完成"
                         message:msg
                  preferredStyle:UIAlertControllerStyleAlert];
    [result addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:result animated:YES completion:nil];
}

// 与 FLEX 入口一致：两指拖选自动进入多选；多选中也支持沿左侧勾选框单指滑选。
// 单指在其余区域只负责滚动，不再与自定义手势同时识别。
- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    // 列表里全是本地规则，任意行都可以从这里起手多选。
    FLEXingRule *rule = [self ruleAtIndexPath:indexPath];
    return self.sections.count > 0 && rule != nil;
}

- (void)tableView:(UITableView *)tableView
didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if (![self.navigationItem.rightBarButtonItems containsObject:self.doneBarButton]) {
        [self enterSelectMode];
    }
}

- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)tableView {
    [self updateDeleteButtonTitle];
}


/// 顶部固定为「概况 + App 图标滚轮」；FLEX 三段式状态放在下方应用分组头里。
/// 滚轮只列出有规则的 App，下方列表跟随当前选中的 App。
- (void)setupHeaderView {
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 220)];
    container.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    container.backgroundColor = UIColor.clearColor;

    self.summaryLabel = [[UILabel alloc] init];
    self.summaryLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.summaryLabel.numberOfLines = 2;
    self.summaryLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    self.summaryLabel.textColor = UIColor.secondaryLabelColor;
    [container addSubview:self.summaryLabel];

    self.appWheel = [[FLEXingAppWheelView alloc] init];
    self.appWheel.translatesAutoresizingMaskIntoConstraints = NO;
    __weak typeof(self) weakSelf = self;
    self.appWheel.onSelect = ^(NSInteger index) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf wheelDidSelectIndex:index];
    };
    // 再点一次当前已选中的图标 = 直接启动目标 App；滑选本身不触发。
    self.appWheel.onActivate = ^(NSInteger index) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf activateSelectedApp];
    };
    [container addSubview:self.appWheel];

    [NSLayoutConstraint activateConstraints:@[
        [self.summaryLabel.topAnchor constraintEqualToAnchor:container.topAnchor constant:6],
        [self.summaryLabel.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:16],
        [self.summaryLabel.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-16],

        [self.appWheel.topAnchor constraintEqualToAnchor:self.summaryLabel.bottomAnchor constant:8],
        [self.appWheel.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [self.appWheel.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [self.appWheel.heightAnchor constraintEqualToConstant:100],
        [self.appWheel.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-8],
    ]];

    self.tableView.tableHeaderView = container;
}

/// 分组头「…」菜单的「倒序」项：切换后立即重排规则行并自动记忆。
- (void)toggleSortDescending {
    self.sortDescending = !self.sortDescending;
    [[NSUserDefaults standardUserDefaults] setBool:self.sortDescending
                                            forKey:kFLEXingPatchListSortDescendingKey];
    [self rebuildSections];
    // rebuildSections 会重载分组头，菜单下次打开自然带上新的勾选态。
}

/// 当前 App 的三段式 FLEX 状态：0=关闭，1=开启，2=开启并自动打开。
- (NSInteger)flexStateIndexForBundleID:(NSString *)bundleID {
    if (bundleID.length == 0 || !FLEXingIsBundleEnabled(bundleID)) return 0;
    return FLEXingShouldAutoShowBundle(bundleID) ? 2 : 1;
}

/// 与首页 App 详情页共用同一份 FLEXingEnabled / AutoShow 配置：保存后详情页下次出现会重读。
- (BOOL)saveFlexState:(NSInteger)state forBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) return NO;
    BOOL enabled = state >= 1;
    BOOL autoShow = state >= 2;
    NSString *adjustments = FLEXingAdjustmentsForBundle(bundleID);
    BOOL saved = FLEXingSaveSettingsForBundle(bundleID, enabled, autoShow, adjustments);
    if (!saved) {
        [self showAlert:@"保存失败" message:@"无法写入 FLEX 配置，请稍后重试。"];
        return NO;
    }
    [self _refreshVisibleRuleSectionHeaders];
    return YES;
}

/// 点击当前已选中图标：直接打开目标 App，不改动它的 FLEX / 规则开关状态。
- (void)activateSelectedApp {
    NSString *bundleID = self.selectedBundleID;
    if (bundleID.length == 0) {
        [self showAlertWithTitle:@"无法打开" message:@"当前没有选中任何 App。"];
        return;
    }
    if ([self openApplicationWithBundleID:bundleID]) return;

    [self showAlertWithTitle:@"无法打开应用"
                     message:@"系统拒绝了启动请求，请手动打开目标应用。"];
}

/// 与 App 详情页一致：越狱环境用 LSApplicationWorkspace 启动指定 Bundle ID。
- (BOOL)openApplicationWithBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) return NO;
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!workspaceClass) return NO;
    id workspace = [workspaceClass performSelector:@selector(defaultWorkspace)];
    SEL openSelector = NSSelectorFromString(@"openApplicationWithBundleID:");
    if (!workspace || ![workspace respondsToSelector:openSelector]) return NO;
    BOOL (*openFunction)(id, SEL, id) = (BOOL (*)(id, SEL, id))[workspace methodForSelector:openSelector];
    return openFunction(workspace, openSelector, bundleID);
}

- (void)showAlertWithTitle:(NSString *)title message:(NSString *)message {
    FLEXingShowNotice(title, message);
}

/// 用户滑动 / 点选滚轮：只切换下方列表的数据源，其它 App 的规则一律不显示。
- (void)wheelDidSelectIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.wheelItems.count) return;
    NSString *bundleID = self.wheelItems[(NSUInteger)index].bundleIdentifier;
    if ([bundleID isEqualToString:self.selectedBundleID]) return;

    self.selectedBundleID = bundleID;
    // 换了 App 后旧关键词通常匹配不到，清空搜索避免误以为规则丢失；
    // 同时退出搜索激活态，避免键盘残留（搜索框本身常驻导航栏，不会消失）。
    self.query = @"";
    self.searchController.searchBar.text = @"";
    if (self.searchController.active) self.searchController.active = NO;
    // 选中 App 的规则默认直接展示，不套用旧版抽屉收纳状态。
    if ([self.collapsedBundleIDs containsObject:bundleID]) {
        [self.collapsedBundleIDs removeObject:bundleID];
        [[NSUserDefaults standardUserDefaults] setObject:self.collapsedBundleIDs.allObjects
                                                  forKey:FLEXingCollapsedSectionsKey];
    }
    [self rebuildSections];
}

/// 切到指定 App 但**不清空关键词**：用于「当前 App 无命中、其它 App 有命中」时
/// 的空态跳转。用户刚敲的词是他唯一的目标线索，清掉等于让他重敲一遍。
- (void)switchToBundleKeepingQuery:(NSString *)bundleID {
    if (bundleID.length == 0) return;
    NSInteger index = NSNotFound;
    for (NSUInteger i = 0; i < self.wheelItems.count; i++) {
        if ([self.wheelItems[i].bundleIdentifier isEqualToString:bundleID]) {
            index = (NSInteger)i;
            break;
        }
    }
    if (index == NSNotFound) return;

    self.selectedBundleID = bundleID;
    // 选中 App 的规则默认展开，避免切过去仍被旧抽屉状态收着。
    if ([self.collapsedBundleIDs containsObject:bundleID]) {
        [self.collapsedBundleIDs removeObject:bundleID];
        [[NSUserDefaults standardUserDefaults] setObject:self.collapsedBundleIDs.allObjects
                                                 forKey:FLEXingCollapsedSectionsKey];
    }
    [self.appWheel selectItemAtIndex:index animated:YES];
    [self rebuildSections];
}

/// 搜索栏点选命中的应用：切到该 App 的规则页并清空关键词，回到该 App 的完整规则列表。
- (void)switchToBundleFromAppSearch:(NSString *)bundleID {
    if (bundleID.length == 0) return;
    NSInteger index = NSNotFound;
    for (NSUInteger i = 0; i < self.wheelItems.count; i++) {
        if ([self.wheelItems[i].bundleIdentifier isEqualToString:bundleID]) {
            index = (NSInteger)i;
            break;
        }
    }
    if (index == NSNotFound) return;

    BOOL sameBundle = [self.selectedBundleID isEqualToString:bundleID];
    self.selectedBundleID = bundleID;
    if ([self.collapsedBundleIDs containsObject:bundleID]) {
        [self.collapsedBundleIDs removeObject:bundleID];
        [[NSUserDefaults standardUserDefaults] setObject:self.collapsedBundleIDs.allObjects
                                                  forKey:FLEXingCollapsedSectionsKey];
    }
    self.query = @"";
    self.searchController.searchBar.text = @"";
    if (self.searchController.active) self.searchController.active = NO;
    if (!sameBundle) [self.appWheel selectItemAtIndex:index animated:YES];
    [self rebuildSections];

    // 清空搜索后应用命中分组消失，回到顶部直接展示该 App 的规则列表。
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        CGFloat top = -strongSelf.tableView.adjustedContentInset.top;
        [strongSelf.tableView setContentOffset:CGPointMake(0, top) animated:YES];
    });
}

- (NSArray<NSDictionary *> *)_appSearchHitsForQuery:(NSString *)query {
    NSString *trimmed = [query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return @[];
    NSArray<NSString *> *parts = [trimmed componentsSeparatedByCharactersInSet:
                                  [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableArray<NSString *> *needles = [NSMutableArray array];
    for (NSString *part in parts) {
        if (part.length > 0) [needles addObject:part];
    }
    if (needles.count == 0) return @[];

    NSMutableArray<NSDictionary *> *hits = [NSMutableArray array];
    for (FLEXingAppWheelItem *item in self.wheelItems) {
        NSString *bundleID = item.bundleIdentifier ?: @"";
        if (bundleID.length == 0) continue;
        NSString *name = item.displayName.length > 0 ? item.displayName : [self displayNameForBundle:bundleID];
        NSString *haystack = [NSString stringWithFormat:@"%@ %@", name, bundleID];
        BOOL matches = YES;
        for (NSString *needle in needles) {
            if ([haystack rangeOfString:needle
                                options:(NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch)].location == NSNotFound) {
                matches = NO;
                break;
            }
        }
        if (!matches) continue;
        NSUInteger ruleCount = [[FLEXingRuleStore sharedStore] displayRulesForBundle:bundleID].count;
        [hits addObject:@{
            FLEXingBundleIDKey: bundleID,
            FLEXingAppNameKey: name,
            @"ruleCount": @(ruleCount),
        }];
    }
    return [hits copy];
}

- (BOOL)_hasAppSearchSection {
    return self.appSearchHits.count > 0;
}

- (NSInteger)_ruleSectionIndexForTableSection:(NSInteger)tableSection {
    if (![self _hasAppSearchSection]) return tableSection;
    return tableSection == 0 ? NSNotFound : tableSection - 1;
}

- (NSDictionary *)_ruleGroupForTableSection:(NSInteger)tableSection {
    NSInteger ruleSection = [self _ruleSectionIndexForTableSection:tableSection];
    if (ruleSection == NSNotFound || ruleSection < 0 || ruleSection >= (NSInteger)self.sections.count) return nil;
    return self.sections[(NSUInteger)ruleSection];
}

/// 滚轮只包含「有规则的 App」，顺序按规则首次出现的顺序；
/// 默认选中最后一条规则所属的 App（即最近添加规则的 App）。
- (void)rebuildWheel {
    // 保持上一轮滚轮顺序：规则被删空的 App 仍然留在原位，新 App 追加到末尾。
    NSMutableSet<NSString *> *ruleBundles = [NSMutableSet set];
    NSMutableArray<NSString *> *ruleOrder = [NSMutableArray array];
    for (FLEXingRule *rule in self.allRules) {
        NSString *bundleID = rule.bundleIdentifier ?: @"";
        if (bundleID.length > 0 && ![ruleBundles containsObject:bundleID]) {
            [ruleBundles addObject:bundleID];
            [ruleOrder addObject:bundleID];
        }
    }

    NSMutableSet<NSString *> *candidates = [NSMutableSet setWithSet:ruleBundles];
    [candidates addObjectsFromArray:self.sessionRetainedBundleIDs.allObjects];

    NSMutableArray<NSString *> *ordered = [NSMutableArray array];
    for (FLEXingAppWheelItem *item in self.wheelItems) {
        NSString *bundleID = item.bundleIdentifier ?: @"";
        if (bundleID.length == 0) continue;
        if (![candidates containsObject:bundleID]) continue;
        if ([ordered containsObject:bundleID]) continue;
        [ordered addObject:bundleID];
    }
    for (NSString *bundleID in ruleOrder) {
        if (![ordered containsObject:bundleID]) [ordered addObject:bundleID];
    }
    for (NSString *bundleID in self.sessionRetainedBundleIDs) {
        if (bundleID.length > 0 && ![ordered containsObject:bundleID]) [ordered addObject:bundleID];
    }

    NSMutableArray<FLEXingAppWheelItem *> *items = [NSMutableArray arrayWithCapacity:ordered.count];
    for (NSString *bundleID in ordered) {
        NSString *name = [self displayNameForBundle:bundleID];
        FLEXingAppWheelItem *item = [[FLEXingAppWheelItem alloc] init];
        item.bundleIdentifier = bundleID;
        item.displayName = name;
        item.icon = [self wheelIconForBundle:bundleID displayName:name];
        [items addObject:item];
    }
    self.wheelItems = items;

    // 用户已选的 App 仍在列表里就保持不动；否则回落到最近添加规则的 App。
    BOOL hasSelection = self.selectedBundleID != nil
        && [ordered containsObject:self.selectedBundleID];
    if (!hasSelection) {
        NSString *previous = self.selectedBundleID;
        NSString *lastAdded = self.allRules.lastObject.bundleIdentifier ?: @"";
        self.selectedBundleID = [ordered containsObject:lastAdded] ? lastAdded : ordered.firstObject;
        // 选中 App 因规则增删而被替换时，清掉旧关键词，避免串到新 App 的搜索结果。
        if (previous.length > 0 && ![previous isEqualToString:self.selectedBundleID]) {
            self.query = @"";
            self.searchController.searchBar.text = @"";
        }
    }
    NSInteger index = [ordered indexOfObject:self.selectedBundleID ?: @""];
    if (index == NSNotFound) index = 0;

    // 当前选中 App 的规则始终默认展开，不沿用旧版抽屉的收纳状态。
    if (self.selectedBundleID && [self.collapsedBundleIDs containsObject:self.selectedBundleID]) {
        [self.collapsedBundleIDs removeObject:self.selectedBundleID];
        [[NSUserDefaults standardUserDefaults] setObject:self.collapsedBundleIDs.allObjects
                                                  forKey:FLEXingCollapsedSectionsKey];
    }

    [self.appWheel setItems:items];
    [self.appWheel selectItemAtIndex:index animated:NO];
}

/// 滚轮用的圆角图标：先立即返回占位图，真实图标后台加载，完成后只刷新可见 cell。
/// 避免首屏 / Tab 切换时同步读 .app 图标卡主线程。
- (UIImage *)wheelIconForBundle:(NSString *)bundleID displayName:(NSString *)name {
    UIImage *cached = self.iconCache[bundleID];
    if (cached) return cached;

    UIImage *placeholder = self.placeholderIconCache[bundleID];
    if (!placeholder) {
        placeholder = [FLEXingAppIconLoader placeholderIconForDisplayName:name side:54.0];
        if (bundleID.length > 0) self.placeholderIconCache[bundleID] = placeholder;
    }
    if (bundleID.length == 0 || [self.loadingIconBundleIDs containsObject:bundleID]) {
        return placeholder;
    }

    [self.loadingIconBundleIDs addObject:bundleID];
    NSString *bundlePath = self.appInfoByBundle[bundleID].bundlePath;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        UIImage *icon = [FLEXingAppIconLoader iconForBundleIdentifier:bundleID
                                                        bundlePath:bundlePath
                                                              side:54.0];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf.loadingIconBundleIDs removeObject:bundleID];
            if (!icon) return;
            strongSelf.iconCache[bundleID] = icon;
            for (FLEXingAppWheelItem *item in strongSelf.wheelItems) {
                if ([item.bundleIdentifier isEqualToString:bundleID]) item.icon = icon;
            }
            // 局部刷新可见 cell，不 reloadData、不重置 offset。
            [strongSelf.appWheel refreshVisibleCells];
        });
    });
    return placeholder;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 从规则详情返回：尽量只刷新可见行；确实要重建时也保持滚动位置。
    [self reloadRulesFromStorePreservingScroll:YES];
    [self scheduleContainerImportIfNeeded];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // tableHeaderView 不跟随 Auto Layout 自动更新高度，需要手动 reassign。
    // 这样无论字号/动态字体怎么变，header 都不会被裁切。
    UIView *header = self.tableView.tableHeaderView;
    if (!header) return;
    CGFloat targetWidth = self.tableView.bounds.size.width;
    // 用当前宽度算出正确 fitting size
    CGSize fittingSize = [header systemLayoutSizeFittingSize:CGSizeMake(targetWidth, UILayoutFittingCompressedSize.height)
                                     withHorizontalFittingPriority:UILayoutPriorityRequired
                                           verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    if (fabs(header.frame.size.height - fittingSize.height) > 0.5) {
        // 重设 tableHeaderView 会让 contentOffset 跳动，先记下再恢复。
        CGPoint offset = self.tableView.contentOffset;
        CGRect frame = header.frame;
        frame.size.height = fittingSize.height;
        header.frame = frame;
        self.tableView.tableHeaderView = header; // 触发 tableView 更新布局
        self.tableView.contentOffset = offset;
    }
}

- (void)pullToRefresh {
    [self loadAppNames];
    [self reloadRules];
    [self.refreshControl endRefreshing];
}

#pragma mark - Data

- (void)loadAppNames {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<FLEXingAppInfo *> *applications = [FLEXingAppEnumerator installedApplications] ?: @[];
        NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, FLEXingAppInfo *> *infos = [NSMutableDictionary dictionary];
        for (FLEXingAppInfo *application in applications) {
            if (application.bundleIdentifier.length) {
                names[application.bundleIdentifier] = application.displayName ?: application.bundleIdentifier;
                infos[application.bundleIdentifier] = application;
            }
        }
        NSDictionary<NSString *, NSString *> *nameMap = [names copy];
        NSDictionary<NSString *, FLEXingAppInfo *> *infoMap = [infos copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.appNames = nameMap;
            strongSelf.appInfoByBundle = infoMap;
            // 应用信息到位后重取图标与名称，再刷新滚轮和列表。
            [strongSelf rebuildWheel];
            [strongSelf rebuildSections];
        });
    });
}

- (void)reloadRules {
    // 先用内存数据立即刷新，容器导入与命中统计全部转到后台，避免进页面卡顿。
    [self reloadRulesFromStorePreservingScroll:NO];
    [self scheduleContainerImportIfNeeded];
}

- (void)reloadRulesFromStorePreservingScroll:(BOOL)preserveScroll {
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    NSArray<FLEXingRule *> *newRules = [store allLocalRules] ?: @[];

    // 从详情返回时，如果规则内容、选中 App、搜索词都没变，就不要 reloadData：
    // reloadData + tableHeaderView 重新拟合是返回跳动的根源。
    BOOL contextSame = self.sections != nil &&
        (self.lastBuiltSelectedBundleID == self.selectedBundleID ||
         [self.lastBuiltSelectedBundleID isEqualToString:self.selectedBundleID]) &&
        (self.lastBuiltQuery == self.query ||
         [self.lastBuiltQuery isEqualToString:self.query]);
    BOOL canSkipReload = contextSame && [self rulesContentUnchanged:newRules];

    self.allRules = newRules;
    // 本次运行见过规则的 App 全部记住：规则删空后滚轮仍保留入口，
    // 直到管理 App 下次冷启动才按「只显示有规则的 App」重新收敛。
    if (!self.sessionRetainedBundleIDs) self.sessionRetainedBundleIDs = [NSMutableSet set];
    for (FLEXingRule *rule in self.allRules) {
        if (rule.bundleIdentifier.length > 0) {
            [self.sessionRetainedBundleIDs addObject:rule.bundleIdentifier];
        }
    }
    [self applyInstallStatusesFromStats];

    if (canSkipReload) {
        // 只刷新可见行的命中 / 状态文本与分组头 FLEX 状态，滚动位置完全不动。
        [self reloadVisibleRuleRows];
        [self _refreshVisibleRuleSectionHeaders];
    } else {
        CGPoint savedOffset = self.tableView.contentOffset;
        // 必须在 rebuildWheel 之前判定：自动切换要改 selectedBundleID，
        // 滚轮随后按它定位索引，否则会先按旧选中项渲染再跳，出现一次闪动。
        [self detectRuleChangesAndAutoSelect];
        [self rebuildWheel];
        [self rebuildSections];
        if (preserveScroll) [self restoreScrollOffset:savedOffset];
    }
    [self scheduleHitStatsLoadIfNeeded];
}

- (BOOL)rulesContentUnchanged:(NSArray<FLEXingRule *> *)newRules {
    if (newRules.count != self.allRules.count) return NO;
    NSString *fingerprint = FLEXingRuleChangeFingerprint(newRules);
    return (self.lastBuiltRulesFingerprint == fingerprint ||
            [self.lastBuiltRulesFingerprint isEqualToString:fingerprint]);
}

/// reloadData 之后把滚动位置钳制回原来的 offset，避免列表跳回顶部或错位。
- (void)restoreScrollOffset:(CGPoint)offset {
    [self.tableView layoutIfNeeded];
    UIEdgeInsets inset = self.tableView.adjustedContentInset;
    CGFloat minY = -inset.top;
    CGFloat maxY = MAX(minY, self.tableView.contentSize.height - self.tableView.bounds.size.height + inset.bottom);
    offset.y = MIN(MAX(offset.y, minY), maxY);
    [self.tableView setContentOffset:offset animated:NO];
}

- (void)reloadVisibleRuleRows {
    // 只就地重配可见规则行，不 reloadRows：重建 cell 会让第二行跑马灯动画
    // 从头再来，并可能闪一下底色。
    for (UITableViewCell *cell in self.tableView.visibleCells) {
        NSIndexPath *ip = [self.tableView indexPathForCell:cell];
        if (![cell isKindOfClass:FLEXingRuleDisplayCell.class]) continue;
        NSDictionary *group = [self _ruleGroupForTableSection:ip.section];
        if (!group) continue;
        NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
        if (ip.row < 0 || ip.row >= (NSInteger)rules.count) continue;
        [self _configureRuleCell:(FLEXingRuleDisplayCell *)cell
                            rule:rules[(NSUInteger)ip.row]
                         editing:self.tableView.isEditing];
    }
}

/// 把列表里的规则对象换成 store 里的最新对象（按 UUID 对齐，保持原来的顺序与筛选）。
- (void)_syncRuleReferencesWithStore {
    NSArray<FLEXingRule *> *storeRules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
    if (storeRules.count == 0) return;

    NSMutableDictionary<NSString *, FLEXingRule *> *byUUID =
        [NSMutableDictionary dictionaryWithCapacity:storeRules.count];
    for (FLEXingRule *rule in storeRules) {
        if (rule.ruleUUID.length > 0) byUUID[rule.ruleUUID] = rule;
    }
    self.allRules = storeRules;
    if (self.sections.count == 0) return;

    NSMutableArray<NSDictionary *> *updatedSections =
        [NSMutableArray arrayWithCapacity:self.sections.count];
    for (NSDictionary *group in self.sections) {
        NSMutableArray<FLEXingRule *> *rules = [NSMutableArray array];
        for (FLEXingRule *oldRule in group[FLEXingRulesKey]) {
            FLEXingRule *currentRule = byUUID[oldRule.ruleUUID];
            [rules addObject:currentRule ?: oldRule];
        }
        NSMutableDictionary *copy = [group mutableCopy];
        copy[FLEXingRulesKey] = [rules copy];
        [updatedSections addObject:copy];
    }
    self.sections = updatedSections;
}

/// 就地刷新可见行 + 分组头 + 概况：不重建 cell / 不 reloadSections，避免整页抖动。
- (void)_refreshRulePresentation {
    [self reloadVisibleRuleRows];
    [self _refreshVisibleRuleSectionHeaders];
    [self updateSummary];
}

/// 就地刷新分组头的「N 条 · 生效 M」：只改标签，不 reloadSections（避免整表重建）。
- (void)_refreshVisibleRuleSectionHeaders {
    NSInteger sectionOffset = [self _hasAppSearchSection] ? 1 : 0;
    for (NSUInteger s = 0; s < self.sections.count; s++) {
        FLEXingRuleSectionHeaderView *header = (FLEXingRuleSectionHeaderView *)
            [self.tableView headerViewForSection:(NSInteger)s + sectionOffset];
        if (![header isKindOfClass:FLEXingRuleSectionHeaderView.class]) continue;
        NSDictionary *group = self.sections[s];
        NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
        NSString *bundleID = group[FLEXingBundleIDKey];
        if (bundleID.length == 0) continue;
        BOOL collapsed = [self.collapsedBundleIDs containsObject:bundleID];
        header.bundleID = bundleID;
        __weak typeof(self) weakSelf = self;
        header.onFlexStateChange = ^BOOL(NSString *targetBundleID, NSInteger state) {
            return [weakSelf saveFlexState:state forBundleID:targetBundleID];
        };
        [header configureWithTitle:group[FLEXingAppNameKey]
                            detail:[NSString stringWithFormat:@"%lu 条 · 生效 %lu",
                                    (unsigned long)rules.count,
                                    (unsigned long)[self enabledCountInRules:rules]]
                         collapsed:collapsed
                      showsChevron:YES
                    flexStateIndex:[self flexStateIndexForBundleID:bundleID]];
        [self configureMenuForHeader:header
                            bundleID:bundleID
                             appName:group[FLEXingAppNameKey]
                               rules:rules
                           collapsed:collapsed];
    }
}

/// 注入侧回写的装载状态（hits.json 里的 status）回填到内存规则上。
/// 只读当前缓存的统计，不做任何 IO。
- (void)applyInstallStatusesFromStats {
    if (self.hitStatsByBundle.count == 0) return;
    for (FLEXingRule *rule in self.allRules) {
        NSDictionary *hitEntry = self.hitStatsByBundle[rule.bundleIdentifier][rule.ruleUUID];
        NSString *status = [hitEntry isKindOfClass:[NSDictionary class]] ? hitEntry[@"status"] : nil;
        if ([status isKindOfClass:[NSString class]] && status.length > 0) {
            rule.installStatus = status;
        }
    }
}

/// 目标 App 的 FLEX 面板只能把规则写进它自己的沙盒，这里在后台拉回共享列表。
- (void)scheduleContainerImportIfNeeded {
    if (self.importingContainerRules) return;
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (self.lastContainerImportTime > 0 && now - self.lastContainerImportTime < 3.0) return;
    self.importingContainerRules = YES;

    __weak typeof(self) weakSelf = self;
    [FLEXingRuleStore syncRulesInBackgroundWithCompletion:^(NSUInteger imported) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.importingContainerRules = NO;
        strongSelf.lastContainerImportTime = CFAbsoluteTimeGetCurrent();
        if (imported > 0) {
            NSLog(@"[FlexPatch] 已导入 %lu 条在目标 App 内新建的规则", (unsigned long)imported);
        }
        [strongSelf reloadRulesFromStorePreservingScroll:YES];
    }];
}

/// 命中统计要扫全部 App 容器，后台读取；2 秒内重复触发直接复用上次结果。
- (void)scheduleHitStatsLoadIfNeeded {
    if (self.loadingHitStats) return;
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (self.lastHitStatsLoadTime > 0 && now - self.lastHitStatsLoadTime < 2.0) return;
    self.loadingHitStats = YES;

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *stats = [FLEXingHitStats loadAllStats] ?: @{};
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.loadingHitStats = NO;
            strongSelf.lastHitStatsLoadTime = CFAbsoluteTimeGetCurrent();
            strongSelf.hitStatsByBundle = stats;
            [strongSelf applyInstallStatusesFromStats];
            [strongSelf reloadVisibleRuleRows];
            // 统计到位后重算分组头菜单：检测到重复 / 装不上时补出「清理未成功规则」。
            [strongSelf _refreshVisibleRuleSectionHeaders];
        });
    });
}

/// 实时探知「哪个 App 的规则变动过」并自动把滚轮切到该 App。
///
/// 变动来源不限于本页操作：目标 App 内新建/删除、App 详情页改规则、导入规则包，
/// 都会经 FLEXingRuleStore 落盘 → Darwin 通知 → 本页 reloadRules（或 viewWillAppear /
/// 回到前台时补一次），所以按内容指纹比对即可覆盖全部入口，不依赖数组顺序，
/// 也不依赖管理 App 是否重启。
- (void)detectRuleChangesAndAutoSelect {
    NSMutableDictionary<NSString *, NSMutableArray<FLEXingRule *> *> *grouped = [NSMutableDictionary dictionary];
    for (FLEXingRule *rule in self.allRules) {
        NSString *bundleID = rule.bundleIdentifier ?: @"";
        if (bundleID.length == 0) continue;
        NSMutableArray<FLEXingRule *> *bucket = grouped[bundleID];
        if (!bucket) {
            bucket = [NSMutableArray array];
            grouped[bundleID] = bucket;
        }
        [bucket addObject:rule];
    }

    NSMutableDictionary<NSString *, NSString *> *next =
        [NSMutableDictionary dictionaryWithCapacity:grouped.count];
    for (NSString *bundleID in grouped) {
        next[bundleID] = FLEXingRuleChangeFingerprint(grouped[bundleID]);
    }

    NSDictionary<NSString *, NSString *> *previous = self.ruleFingerprints;
    BOOL firstSnapshot = !self.hasRuleFingerprintBaseline || previous.count == 0;
    self.ruleFingerprints = next;
    self.hasRuleFingerprintBaseline = YES;
    if (firstSnapshot) return;

    // 只关心「现在仍有规则」的 App：规则被删空的 App 已不在滚轮里，切过去没内容可看。
    NSMutableArray<NSString *> *changed = [NSMutableArray array];
    for (NSString *bundleID in next) {
        NSString *old = previous[bundleID];
        if (old.length == 0 || ![old isEqualToString:next[bundleID]]) {
            [changed addObject:bundleID];
        }
    }
    if (changed.count == 0) return;

    // 正在搜索时不抢焦点：用户此刻盯着的是关键词结果，切 App 会让他重敲一遍。
    if ([self hasActiveFilter] || self.searchController.active) return;
    // 多选编辑中不切：切换会清掉已选行，用户会以为选择被吞了。
    if (self.tableView.isEditing) return;

    NSString *current = self.selectedBundleID ?: @"";
    // 变动发生在当前 App 上（本页启停 / 编辑 / 删除），本来就在看它，不用切。
    if (current.length > 0 && [changed containsObject:current]) return;

    // 多个 App 同时变动（典型：一次导入覆盖多个 App）：取规则列表里最靠后的，
    // 与「最近变动的 App」语义一致（列表按写入顺序追加）。
    NSString *target = nil;
    for (FLEXingRule *rule in self.allRules) {
        NSString *bundleID = rule.bundleIdentifier ?: @"";
        if ([changed containsObject:bundleID]) target = bundleID;
    }
    if (target.length == 0 || [target isEqualToString:current]) return;

    self.selectedBundleID = target;
    self.lastAutoSwitchBundleID = target;
    self.lastAutoSwitchTime = CFAbsoluteTimeGetCurrent();

    // 提示只活几秒：到点重算一次概况，把它换回常规说明，不必等下一次刷新。
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (![strongSelf.lastAutoSwitchBundleID isEqualToString:strongSelf.selectedBundleID ?: @""]) return;
        [strongSelf updateSummary];
    });
}

- (void)rulesDidSync:(NSNotification *)notification {
    // AppDelegate 已在后台完成容器导入，这里只重读内存即可，避免重复扫容器。
    [self reloadRulesFromStorePreservingScroll:YES];
}

- (void)rebuildSections {
    // 空格（或 ">"）分隔的词按顺序命中不同层级，例如 "feed table" = 上层含 feed、其后层含 table。
    NSArray<NSString *> *tokens = [FLEXingPathSearch tokensForQuery:self.query];
    NSString *selectedBundle = self.selectedBundleID;
    // 顶部搜索栏同时支持按 App 名 / bundleID 找应用，命中项显示在规则列表上方供点选切换。
    self.appSearchHits = [self _appSearchHitsForQuery:self.query];

    NSMutableArray<FLEXingRule *> *matching = [NSMutableArray array];
    if (selectedBundle) {
        // 展示口径 = 当前 App 的全部规则（含停用项）。
        NSArray<FLEXingRule *> *displayRules =
            [[FLEXingRuleStore sharedStore] displayRulesForBundle:selectedBundle];
        for (FLEXingRule *rule in displayRules) {
            // 搜索范围严格限定为「当前选中 App 已添加的规则」：用统一层级匹配：
            // window → 祖先链各级 → 类 → 方法 → 名称 / 备注 / 动作。
            // 多个词只前进不后退（可跳级、不可倒序），更不会跨到其它 App 的规则里。
            if (tokens.count > 0 &&
                ![FLEXingPathSearch matchesTokens:tokens
                                          levels:[FLEXingPathSearch levelsForRule:rule appName:nil]]) {
                continue;
            }
            [matching addObject:rule];
        }
    }

    // 规则默认按添加顺序（1→9）显示；仅把「置顶」的规则整体提到最前面。
    // 切到 9→1 时非置顶部分按添加倒序排列，最新加的规则排最前，方便马上调整。
    NSMutableArray<FLEXingRule *> *ordered = [NSMutableArray arrayWithCapacity:matching.count];
    for (FLEXingRule *rule in matching) if (rule.pinned) [ordered addObject:rule];
    if (self.sortDescending) {
        for (NSUInteger i = matching.count; i > 0; i--) {
            FLEXingRule *rule = matching[(NSUInteger)(i - 1)];
            if (!rule.pinned) [ordered addObject:rule];
        }
    } else {
        for (FLEXingRule *rule in matching) if (!rule.pinned) [ordered addObject:rule];
    }

    NSMutableArray<NSDictionary *> *sections = [NSMutableArray array];
    if (selectedBundle && ordered.count > 0) {
        [sections addObject:@{
            FLEXingBundleIDKey: selectedBundle,
            FLEXingAppNameKey: [self displayNameForBundle:selectedBundle],
            FLEXingRulesKey: [ordered copy]
        }];
    }

    // 当前 App 一条都没命中时，顺手统计其它 App 的命中，供空态行提示 + 一键切换。
    // 本页搜索严格限定当前选中 App（见上方 bundleID 过滤），没有这段提示时，
    // 用户会以为规则没导入成功——导入 AI 规则后最常见的困惑点。
    NSMutableArray<NSDictionary *> *otherHits = [NSMutableArray array];
    if (tokens.count > 0 && matching.count == 0) {
        NSString *currentBundle = selectedBundle ?: @"";
        NSMutableArray<FLEXingRule *> *searchable = [NSMutableArray arrayWithArray:self.allRules];
        for (FLEXingRule *rule in searchable) {
            NSString *bundleID = rule.bundleIdentifier ?: @"";
            if (bundleID.length == 0 || [bundleID isEqualToString:currentBundle]) continue;
            if (![FLEXingPathSearch matchesTokens:tokens
                                           levels:[FLEXingPathSearch levelsForRule:rule appName:nil]]) {
                continue;
            }
            NSUInteger hitIndex = NSNotFound;
            for (NSUInteger i = 0; i < otherHits.count; i++) {
                if ([otherHits[i][FLEXingBundleIDKey] isEqualToString:bundleID]) {
                    hitIndex = i;
                    break;
                }
            }
            if (hitIndex == NSNotFound) {
                [otherHits addObject:[@{
                    FLEXingBundleIDKey: bundleID,
                    FLEXingAppNameKey: [self displayNameForBundle:bundleID],
                    @"count": @1
                } mutableCopy]];
            } else {
                NSMutableDictionary *entry = [otherHits[hitIndex] mutableCopy];
                entry[@"count"] = @([entry[@"count"] unsignedIntegerValue] + 1);
                otherHits[hitIndex] = entry;
            }
        }
    }
    self.crossAppHits = otherHits;

    self.sections = sections;
    [self.tableView reloadData];
    self.lastBuiltRulesFingerprint =
        FLEXingRuleChangeFingerprint([[FLEXingRuleStore sharedStore] allLocalRules] ?: @[]);
    self.lastBuiltSelectedBundleID = self.selectedBundleID;
    self.lastBuiltQuery = self.query;
    [self updateSummary];
}

- (NSUInteger)enabledCountInRules:(NSArray<FLEXingRule *> *)rules {
    NSUInteger count = 0;
    for (FLEXingRule *rule in rules) {
        if (rule.enabled) count += 1;
    }
    return count;
}

- (NSString *)displayNameForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return @"未知应用";
    NSString *name = self.appNames[bundleID];
    if (name.length > 0) return name;
    // 常见系统进程没有可枚举的 .app bundle，给一个可读的兜底名。
    if ([bundleID isEqualToString:@"com.apple.springboard"]) return @"SpringBoard";
    return bundleID;
}

/// 概况只统计当前选中 App，不再汇总其它 App 的数据。
- (void)updateSummary {
    NSString *bundleID = self.selectedBundleID;
    if (!bundleID) {
        self.summaryLabel.text = @"  暂无带规则的应用\n  点右上角 + 选择应用，再到目标 App 里选取元素";
        return;
    }

    NSArray<FLEXingRule *> *displayRules = [[FLEXingRuleStore sharedStore] displayRulesForBundle:bundleID];
    NSUInteger ruleCount = 0, effective = 0;
    for (FLEXingRule *rule in displayRules) {
        ruleCount += 1;
        if (rule.enabled) effective += 1;
    }
    NSArray *visibleRules = self.sections.firstObject[FLEXingRulesKey] ?: @[];
    NSString *secondLine = @"  左右滑动切换 App · 在目标 App 下次启动时生效";
    if ([self hasActiveFilter]) {
        if (self.appSearchHits.count > 0) {
            secondLine = [NSString stringWithFormat:
                          @"  匹配到 %lu 个应用，点上方切换 · 当前 App 规则命中 %lu 条",
                          (unsigned long)self.appSearchHits.count,
                          (unsigned long)visibleRules.count];
        } else {
            // 明确告诉用户：搜索只在本 App 已添加的规则里进行，并显示命中条数。
            secondLine = [NSString stringWithFormat:
                          @"  仅当前 App 的规则 · 空格按层级递进 · 命中 %lu 条",
                          (unsigned long)visibleRules.count];
        }
        if (self.appSearchHits.count == 0 && visibleRules.count == 0 && self.crossAppHits.count > 0) {
            // 无命中但其它 App 有：直接给出条数与去处，避免误判「规则丢了」。
            NSUInteger otherTotal = 0;
            for (NSDictionary *hit in self.crossAppHits) {
                otherTotal += [hit[@"count"] unsignedIntegerValue];
            }
            secondLine = [NSString stringWithFormat:
                          @"  当前 App 0 命中 · 其它 %lu 个 App 共 %lu 条，点下方行切换",
                          (unsigned long)self.crossAppHits.count, (unsigned long)otherTotal];
        }
    }
    // 自动切换后的几秒内说明原因，避免用户以为滚轮在自己乱跳。
    if (![self hasActiveFilter] &&
        self.lastAutoSwitchBundleID.length > 0 &&
        [self.lastAutoSwitchBundleID isEqualToString:bundleID] &&
        (CFAbsoluteTimeGetCurrent() - self.lastAutoSwitchTime) < 6.0) {
        secondLine = @"  已自动切到本 App · 它的规则刚刚变动过";
    }
    self.summaryLabel.text = [NSString stringWithFormat:
                              @"  %@ · 规则 %lu · 生效 %lu\n%@",
                              [self displayNameForBundle:bundleID],
                              (unsigned long)ruleCount,
                              (unsigned long)effective, secondLine];
}

/// 搜索词开启时，空列表提示应指向「筛选」而不是「没有规则」。
- (BOOL)hasActiveFilter {
    return ![FLEXingPathSearch isEmptyQuery:self.query];
}

- (void)updateQuery:(NSString *)query {
    NSString *next = query ?: @"";
    if ([self.query isEqualToString:next]) return;
    self.query = next;
    [self rebuildSections];
}

- (FLEXingRule *)ruleForUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    for (FLEXingRule *rule in self.allRules) {
        if ([rule.ruleUUID isEqualToString:uuid]) return rule;
    }
    return nil;
}

/// 当前屏幕上这一行对应的规则。开关回调只拿得到 UUID。
- (FLEXingRule *)displayedRuleForUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    for (NSDictionary *group in self.sections) {
        for (FLEXingRule *rule in group[FLEXingRulesKey]) {
            if ([rule.ruleUUID isEqualToString:uuid]) return rule;
        }
    }
    return [self ruleForUUID:uuid];
}

/// 规则 UUID 反查它在当前 sections 里的行号（就地刷新用）。
- (NSIndexPath *)indexPathForRuleUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    for (NSUInteger s = 0; s < self.sections.count; s++) {
        NSArray<FLEXingRule *> *rules = self.sections[s][FLEXingRulesKey];
        for (NSUInteger r = 0; r < rules.count; r++) {
            if ([rules[r].ruleUUID isEqualToString:uuid]) {
                return [NSIndexPath indexPathForRow:(NSInteger)r inSection:(NSInteger)s];
            }
        }
    }
    return nil;
}

#pragma mark - Actions

- (void)addTapped {
    // 与首页右上角「+」保持同一入口：先选择/搜索应用，再进入该应用选取元素。
    [self.navigationController pushViewController:[[FLEXingAppsViewController alloc] init] animated:YES];
}

- (void)ruleSwitchChanged:(FLEXingRuleSwitch *)sender {
    NSString *uuid = sender.ruleUUID;
    if (uuid.length == 0) return;

    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    [store applyEnabled:sender.isOn toRulesWithUUIDs:@[uuid]];
    // 单条拨动立即落盘（异步序列化，不阻塞滚动与开关动画）。
    [store schedulePersistAfter:0];

    // 单条拨动：清掉这条的批量标记，底色回到常规状态色。
    [self.recentBatchEnabledRuleIDs removeObject:uuid];
    [self.recentBatchDisabledRuleIDs removeObject:uuid];

    // store 里已经没有这条（被其它入口删除 / 重载替换）：重读一遍，别让开关停在错误状态。
    if (![store localRuleWithUUID:uuid]) {
        [self reloadRulesFromStorePreservingScroll:YES];
        return;
    }

    // 引用同步到 store 的最新对象后就地重配可见行 + 分组头 + 概况，
    // 不做整表 rebuildSections（跑马灯 / 滚轮 header 不重来）。
    [self _syncRuleReferencesWithStore];
    [self _refreshRulePresentation];
}

- (void)duplicateRule:(FLEXingRule *)rule {
    if (!rule) return;
    // 复制 store 里的最新版本，避免把旧快照里的过期字段一起复制出去。
    FLEXingRule *source = [[FLEXingRuleStore sharedStore] localRuleWithUUID:rule.ruleUUID] ?: rule;
    FLEXingRule *copy = [source copy];
    copy.ruleUUID = [[NSUUID UUID] UUIDString];
    copy.pinned = NO;
    copy.name = [NSString stringWithFormat:@"%@ 副本", rule.name.length ? rule.name : (rule.className ?: @"规则")];

    NSError *error = nil;
    BOOL saved = [[FLEXingRuleStore sharedStore] saveLocalRule:copy error:&error];
    if (!saved) {
        [self showAlert:@"复制失败" message:error.localizedDescription ?: @"规则文件写入失败。"];
        return;
    }
    [self reloadRules];
}

/// 真正的"复制"：把规则序列化成 JSON 写入剪贴板。
/// 之前的「复制规则」只是本地创建副本，剪贴板一直是空的，粘贴自然没反应。
- (void)copyRuleJSONToPasteboard:(FLEXingRule *)rule {
    if (!rule) return;

    NSDictionary *dictionary = [rule toDictionary];
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dictionary
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&error];
    NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (text.length == 0) {
        [self showAlert:@"复制失败" message:error.localizedDescription ?: @"规则 JSON 序列化失败。"];
        return;
    }

    UIPasteboard.generalPasteboard.string = text;
    [self showAlert:@"已复制规则 JSON" message:@"可在「导入导出 → 从剪贴板导入」粘贴导入，或粘贴到其它 App。"];
}

- (void)deleteRule:(FLEXingRule *)rule {
    if (!rule) return;
    [[FLEXingRuleStore sharedStore] deleteLocalRuleWithUUID:rule.ruleUUID error:nil];
    [self reloadRules];
}

- (void)setRule:(FLEXingRule *)rule enabled:(BOOL)enabled {
    if (rule.ruleUUID.length == 0) return;
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    [store applyEnabled:enabled toRulesWithUUIDs:@[rule.ruleUUID]];
    [store schedulePersistAfter:0];
    [self.recentBatchEnabledRuleIDs removeObject:rule.ruleUUID];
    [self.recentBatchDisabledRuleIDs removeObject:rule.ruleUUID];
    [self reloadRules];
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    FLEXingShowNotice(title, message);
}

#pragma mark - UISearchResultsUpdating / UISearchBarDelegate

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [self updateQuery:searchController.searchBar.text];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self updateQuery:searchText];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    [self updateQuery:@""];
    [searchBar resignFirstResponder];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

#pragma mark - Table view

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    NSInteger base = self.sections.count > 0 ? (NSInteger)self.sections.count : 1;
    return base + ([self _hasAppSearchSection] ? 1 : 0);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if ([self _hasAppSearchSection] && section == 0) {
        return (NSInteger)self.appSearchHits.count;
    }
    if (self.sections.count == 0) {
        // 搜索无命中但有其它 App 命中时，一格一个 App，直接可点切换。
        return MAX(1, (NSInteger)self.crossAppHits.count);
    }
    NSDictionary *group = [self _ruleGroupForTableSection:section];
    if (!group) return 0;
    // 抽屉收起后该分组不占行，便于快速查看其它应用
    if ([self.collapsedBundleIDs containsObject:group[FLEXingBundleIDKey]]) return 0;
    NSArray *rules = group[FLEXingRulesKey];
    return (NSInteger)rules.count;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return 44.0;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    FLEXingRuleSectionHeaderView *header = [tableView
        dequeueReusableHeaderFooterViewWithIdentifier:@"AppHeader"];
    if (!header) {
        header = [[FLEXingRuleSectionHeaderView alloc] initWithReuseIdentifier:@"AppHeader"];
    }
    for (UIGestureRecognizer *recognizer in header.gestureRecognizers.copy) {
        [header removeGestureRecognizer:recognizer];
    }

    if ([self _hasAppSearchSection] && section == 0) {
        header.bundleID = nil;
        [header configureWithTitle:@"匹配的应用"
                            detail:[NSString stringWithFormat:@"%lu 个 · 点选切换",
                                    (unsigned long)self.appSearchHits.count]
                         collapsed:NO
                      showsChevron:NO
                    flexStateIndex:-1];
        return header;
    }

    if (self.sections.count == 0) {
        header.bundleID = nil;
        NSString *title = [self hasActiveFilter] ? @"当前 App 内没有匹配的规则" : @"当前规则";
        NSString *detail = nil;
        // 规则被全部删空但 App 仍按本次会话保留：分组头继续显示该 App 名称，
        // 避免用户以为 App 凭空消失。
        if (![self hasActiveFilter] && self.selectedBundleID.length > 0) {
            title = [self displayNameForBundle:self.selectedBundleID];
            detail = @"0 条规则";
        }
        if ([self hasActiveFilter] && self.crossAppHits.count > 0) {
            title = @"当前 App 内没有匹配的规则";
            detail = [NSString stringWithFormat:@"其它 %lu 个 App 有命中 · 点行切换",
                      (unsigned long)self.crossAppHits.count];
        }
        [header configureWithTitle:title
                            detail:detail
                         collapsed:NO
                      showsChevron:NO
                    flexStateIndex:-1];
        return header;
    }

    NSDictionary *group = [self _ruleGroupForTableSection:section];
    if (!group) {
        header.bundleID = nil;
        return header;
    }
    NSArray *rules = group[FLEXingRulesKey];
    NSString *bundleID = group[FLEXingBundleIDKey];
    NSUInteger enabled = 0;
    for (FLEXingRule *rule in rules) {
        if (rule.enabled) enabled += 1;
    }
    BOOL collapsed = [self.collapsedBundleIDs containsObject:bundleID];

    header.bundleID = bundleID;
    __weak typeof(self) weakSelf = self;
    header.onFlexStateChange = ^BOOL(NSString *targetBundleID, NSInteger state) {
        return [weakSelf saveFlexState:state forBundleID:targetBundleID];
    };
    [header configureWithTitle:group[FLEXingAppNameKey]
                        detail:[NSString stringWithFormat:@"%lu 条 · 生效 %lu",
                                (unsigned long)rules.count,
                                (unsigned long)enabled]
                     collapsed:collapsed
                  showsChevron:YES
                flexStateIndex:[self flexStateIndexForBundleID:bundleID]];
    [self configureMenuForHeader:header
                        bundleID:bundleID
                       appName:group[FLEXingAppNameKey]
                         rules:rules
                     collapsed:collapsed];

    // 整行可点，右侧箭头只作视觉提示；比单独点小箭头更容易命中
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(headerTapped:)];
    tap.delegate = self;
    [header addGestureRecognizer:tap];
    return header;
}

- (void)configureMenuForHeader:(FLEXingRuleSectionHeaderView *)header
                      bundleID:(NSString *)bundleID
                       appName:(NSString *)appName
                         rules:(NSArray<FLEXingRule *> *)rules
                     collapsed:(BOOL)collapsed {
    __weak typeof(self) weakSelf = self;

    // 恢复系统原生 UIMenu：字体 / 行高 / 图标大小由系统统一渲染，与其它系统菜单观感一致。
    UIAction *toggle = [UIAction actionWithTitle:(collapsed ? @"展开该应用" : @"收起该应用")
                                          image:[UIImage systemImageNamed:(collapsed ? @"chevron.down" : @"chevron.up")]
                                     identifier:nil
                                        handler:^(UIAction *action) {
        [weakSelf toggleCollapseForBundleID:bundleID];
    }];

    // 倒序：非置顶规则按添加倒序显示（最新加的排最前），勾选态即当前开关。
    UIAction *reverseOrder = [UIAction
        actionWithTitle:@"倒序"
                  image:[UIImage systemImageNamed:@"arrow.up.arrow.down"]
             identifier:nil
                handler:^(UIAction *action) {
        [weakSelf toggleSortDescending];
    }];
    reverseOrder.state = self.sortDescending
        ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *enableAll = [UIAction
        actionWithTitle:@"启用全部规则"
                  image:[UIImage systemImageNamed:@"checkmark.circle"]
             identifier:nil
                handler:^(UIAction *action) {
        [weakSelf setAllRulesEnabled:YES forBundleID:bundleID];
    }];

    UIAction *disableAll = [UIAction
        actionWithTitle:@"关闭全部规则"
                  image:[UIImage systemImageNamed:@"xmark.circle"]
             identifier:nil
                handler:^(UIAction *action) {
        [weakSelf setAllRulesEnabled:NO forBundleID:bundleID];
    }];

    UIAction *bisectRules = [UIAction
        actionWithTitle:[self _ruleBisectionMenuTitleForBundleID:bundleID]
                  image:[UIImage systemImageNamed:@"scope"]
             identifier:nil
                handler:^(UIAction *action) {
        [weakSelf beginRuleBisectionForBundleID:bundleID];
    }];

    UIAction *exportRules = [UIAction
        actionWithTitle:@"导出该应用规则"
                  image:[UIImage systemImageNamed:@"square.and.arrow.up"]
             identifier:nil
                handler:^(UIAction *action) {
        [weakSelf exportRulesForBundleID:bundleID appName:appName];
    }];

    UIAction *deleteAll = [UIAction
        actionWithTitle:@"删除该应用未置顶规则"
                  image:[UIImage systemImageNamed:@"trash"]
             identifier:nil
                handler:^(UIAction *action) {
        [weakSelf confirmDeleteAllRulesForBundleID:bundleID appName:appName];
    }];
    deleteAll.attributes = UIMenuElementAttributesDestructive;

    // 「停用无效规则」仅在后台检测到重复 / 装不上时出现，点它直接把这两类规则停用。
    NSMutableArray<UIMenuElement *> *children = [NSMutableArray arrayWithObjects:
        toggle, reverseOrder, enableAll, disableAll, bisectRules, nil];
    NSUInteger invalidDuplicate = 0, invalidFailed = 0;
    NSArray<NSString *> *invalidUUIDs =
        [self invalidRuleUUIDsForRules:rules
                              bundleID:bundleID
                        duplicateCount:&invalidDuplicate
                           failedCount:&invalidFailed];
    if (invalidUUIDs.count > 0) {
        UIAction *disableInvalid = [UIAction
            actionWithTitle:[NSString stringWithFormat:@"停用无效规则（%lu）", (unsigned long)invalidUUIDs.count]
                      image:[UIImage systemImageNamed:@"xmark.seal"]
                 identifier:nil
                    handler:^(UIAction *action) {
            [weakSelf confirmDisableInvalidRulesForBundleID:bundleID appName:appName];
        }];
        [children addObject:disableInvalid];
    }
    [children addObject:exportRules];
    [children addObject:deleteAll];
    header.flexMenuButton.menu = [UIMenu menuWithTitle:appName children:children];
}

/// 无效规则 = 重复规则（同方法多余副本，永不生效）+ 装不上（明确失败上报：Hook 失败 /
/// 方法不存在 / 签名不符等）。只读已缓存的内存状态（命中统计由后台扫描加载），不碰磁盘。
/// duplicateCount / failedCount 可为 NULL；返回待停用的 ruleUUID 列表。
- (NSArray<NSString *> *)invalidRuleUUIDsForRules:(NSArray<FLEXingRule *> *)rules
                                         bundleID:(NSString *)bundleID
                                   duplicateCount:(NSUInteger *)duplicateCount
                                      failedCount:(NSUInteger *)failedCount {
    if (duplicateCount) *duplicateCount = 0;
    if (failedCount) *failedCount = 0;
    if (rules.count == 0 || bundleID.length == 0) return @[];

    NSDictionary<NSString *, NSDictionary<NSString *, id> *> *stats = self.hitStatsByBundle[bundleID];
    NSSet<NSString *> *duplicateExtras = FLEXingRuleDuplicateExtraUUIDs(rules);
    NSMutableArray<NSString *> *uuids = [NSMutableArray array];
    NSUInteger dup = 0, fail = 0;
    for (FLEXingRule *rule in rules) {
        if (!rule.enabled || rule.ruleUUID.length == 0) continue;
        if ([duplicateExtras containsObject:rule.ruleUUID]) {
            [uuids addObject:rule.ruleUUID];
            dup++;
            continue;
        }
        NSDictionary *entry = stats[rule.ruleUUID];
        NSString *status = [entry isKindOfClass:NSDictionary.class] ? entry[@"status"] : nil;
        if (FLEXingRuleAuditInstallOutcomeForStatus(status) == FLEXingRuleInstallOutcomeFailed) {
            [uuids addObject:rule.ruleUUID];
            fail++;
        }
    }
    if (duplicateCount) *duplicateCount = dup;
    if (failedCount) *failedCount = fail;
    return [uuids copy];
}

/// 点「停用无效规则」：二次确认后直接批量停用重复 + 装不上两类规则（可随时再启用）。
- (void)confirmDisableInvalidRulesForBundleID:(NSString *)bundleID appName:(NSString *)appName {
    if (bundleID.length == 0) return;
    NSArray<FLEXingRule *> *storeRules =
        [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID] ?: @[];
    NSUInteger duplicateCount = 0, failedCount = 0;
    NSArray<NSString *> *uuids = [self invalidRuleUUIDsForRules:storeRules
                                                       bundleID:bundleID
                                                 duplicateCount:&duplicateCount
                                                    failedCount:&failedCount];
    if (uuids.count == 0) {
        [self showAlert:@"没有可停用的无效规则"
                 message:@"规则状态已变化，当前没有重复或装不上的规则。"];
        return;
    }
    NSString *displayName = appName.length ? appName : bundleID;
    NSString *message = [NSString stringWithFormat:
        @"%@：重复规则 %lu 条 · 装不上 %lu 条。\n\n停用后规则仍保留在列表里，可随时再启用；重启目标 App 后不再注入这些规则。",
        displayName, (unsigned long)duplicateCount, (unsigned long)failedCount];
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm([NSString stringWithFormat:@"停用 %lu 条无效规则？", (unsigned long)uuids.count],
                       message, @"停用", @"取消", NO, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf _applyBulkEnabled:NO toRuleUUIDs:uuids];
        FLEXingShowNotice(@"已停用无效规则",
            [NSString stringWithFormat:@"已停用 %lu 条（重复 %lu · 装不上 %lu），重启目标 App 后生效。",
             (unsigned long)uuids.count, (unsigned long)duplicateCount, (unsigned long)failedCount]);
    });
}

- (void)beginRuleBisectionForBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) return;
    if (self.ruleBisectBundleID.length > 0) {
        [self showAlert:@"定位正在进行" message:@"请先完成当前轮，或选择「取消并恢复」。"];
        return;
    }
    NSDictionary *saved = [self _savedRuleBisectionForBundleID:bundleID];
    if (saved != nil) {
        [self presentResumePromptForBundleID:bundleID saved:saved];
        return;
    }
    [self startFreshRuleBisectionForBundleID:bundleID];
}

- (void)startFreshRuleBisectionForBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) return;
    NSMutableArray<NSString *> *uuids = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *originalEnabled = [NSMutableDictionary dictionary];
    for (FLEXingRule *rule in [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID]) {
        if (rule.pinned || rule.ruleUUID.length == 0) continue;
        [uuids addObject:rule.ruleUUID];
        originalEnabled[rule.ruleUUID] = @(rule.enabled);
    }
    if (uuids.count < 2) {
        [self showAlert:@"无法开始定位" message:@"当前 App 至少需要 2 条非置顶规则。"];
        return;
    }

    self.ruleBisectBundleID = bundleID;
    self.ruleBisectAllIDs = [uuids copy];
    self.ruleBisectCandidateIDs = [uuids copy];
    self.ruleBisectActiveIDs = [uuids copy];
    self.ruleBisectOriginalEnabled = [originalEnabled copy];
    self.ruleBisectRound = 0;
    [self _applyBulkEnabledRuleIDs:uuids disabledRuleIDs:@[]];
    [self _persistRuleBisectionStateWithPhase:kFLEXingBisectPhaseRunning];
    [self presentRuleBisectionStartPrompt];
}

- (void)presentRuleBisectionStartPrompt {
    NSString *message = [NSString stringWithFormat:
        @"已启用全部 %lu 条非置顶规则，置顶规则保持原状。\n\n请切到目标 App，等页面响应稳定后确认目标效果确实存在，再回来开始。",
        (unsigned long)self.ruleBisectAllIDs.count];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"半自动定位"
                                                                    message:message
                                                             preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"效果存在，开始"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf showNextRuleBisectionRound];
        });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"转手动测试"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf switchRuleBisectionToManual];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消并恢复"
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) {
        [weakSelf cancelRuleBisection];
    }]];
    [self presentRuleBisectionAlertAfterPersist:alert];
}

#pragma mark - 半自动定位进度记忆

- (NSString *)_ruleBisectSessionKeyForBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) return nil;
    return [kFLEXingRuleBisectSessionKeyPrefix stringByAppendingString:bundleID];
}

- (NSDictionary *)_savedRuleBisectionForBundleID:(NSString *)bundleID {
    NSString *key = [self _ruleBisectSessionKeyForBundleID:bundleID];
    if (key.length == 0) return nil;
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

- (NSDictionary *)_ruleBisectionStateDictionaryWithPhase:(NSString *)phase {
    return @{
        @"phase": phase ?: kFLEXingBisectPhaseRunning,
        @"all": self.ruleBisectAllIDs ?: @[],
        @"candidates": self.ruleBisectCandidateIDs ?: @[],
        @"active": self.ruleBisectActiveIDs ?: @[],
        @"original": self.ruleBisectOriginalEnabled ?: @{},
        @"round": @(self.ruleBisectRound),
        @"updatedAt": @([[NSDate date] timeIntervalSince1970]),
    };
}

- (void)_persistRuleBisectionStateWithPhase:(NSString *)phase {
    if (self.ruleBisectBundleID.length == 0) return;
    NSString *key = [self _ruleBisectSessionKeyForBundleID:self.ruleBisectBundleID];
    if (key.length == 0) return;
    NSDictionary *state = [self _ruleBisectionStateDictionaryWithPhase:phase];
    [[NSUserDefaults standardUserDefaults] setObject:state forKey:key];
}

- (void)_removeSavedRuleBisectionForBundleID:(NSString *)bundleID {
    NSString *key = [self _ruleBisectSessionKeyForBundleID:bundleID];
    if (key.length > 0) [[NSUserDefaults standardUserDefaults] removeObjectForKey:key];
}

- (NSUInteger)_enabledNonPinnedRuleCountForBundleID:(NSString *)bundleID {
    NSUInteger count = 0;
    for (FLEXingRule *rule in [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID]) {
        if (!rule.pinned && rule.ruleUUID.length > 0 && rule.enabled) count++;
    }
    return count;
}

- (NSString *)_ruleBisectionMenuTitleForBundleID:(NSString *)bundleID {
    if (self.ruleBisectBundleID.length > 0 && [self.ruleBisectBundleID isEqualToString:bundleID]) {
        return [NSString stringWithFormat:@"半自动定位（进行中 · 剩余 %lu 条）",
                (unsigned long)self.ruleBisectCandidateIDs.count];
    }
    NSDictionary *saved = [self _savedRuleBisectionForBundleID:bundleID];
    if (saved == nil) return @"半自动定位";
    if ([saved[@"phase"] isEqualToString:kFLEXingBisectPhaseManual]) {
        NSUInteger enabled = [self _enabledNonPinnedRuleCountForBundleID:bundleID];
        return [NSString stringWithFormat:@"继续半自动定位（剩余 %lu 条）", (unsigned long)enabled];
    }
    NSArray *candidates = [saved[@"candidates"] isKindOfClass:NSArray.class] ? saved[@"candidates"] : @[];
    return [NSString stringWithFormat:@"继续半自动定位（剩余 %lu 条）", (unsigned long)candidates.count];
}

- (void)presentResumePromptForBundleID:(NSString *)bundleID saved:(NSDictionary *)saved {
    NSString *phase = [saved[@"phase"] isKindOfClass:NSString.class] ? saved[@"phase"] : kFLEXingBisectPhaseRunning;
    NSUInteger round = [saved[@"round"] integerValue];
    NSArray *savedCandidates = [saved[@"candidates"] isKindOfClass:NSArray.class] ? saved[@"candidates"] : @[];
    NSString *detail = nil;
    if ([phase isEqualToString:kFLEXingBisectPhaseManual]) {
        NSUInteger enabled = [self _enabledNonPinnedRuleCountForBundleID:bundleID];
        detail = [NSString stringWithFormat:
            @"上次已转手动测试，当前有 %lu 条非置顶规则处于开启状态。\n\n继续后只针对这些仍开启的规则重新开始二分；期间手动关闭或开启的几条不会清除记忆。",
            (unsigned long)enabled];
    } else if (round == 0) {
        detail = @"上次停在开始前的「启用全部」确认阶段，尚未开始二分。\n\n继续会保持全部非置顶规则开启并重新进入确认。";
    } else {
        detail = [NSString stringWithFormat:
            @"上次进行到第 %lu 轮，剩余候选 %lu 条。\n\n继续会还原上次那一轮的启用/停用分组，直接接着往下二分。",
            (unsigned long)round, (unsigned long)savedCandidates.count];
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"继续上次半自动定位？"
                                                                    message:detail
                                                             preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"继续定位"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf resumeSavedRuleBisectionForBundleID:bundleID];
        });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"重新开始"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf _removeSavedRuleBisectionForBundleID:bundleID];
            [weakSelf startFreshRuleBisectionForBundleID:bundleID];
        });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)resumeSavedRuleBisectionForBundleID:(NSString *)bundleID {
    NSDictionary *saved = [self _savedRuleBisectionForBundleID:bundleID];
    if (saved == nil) {
        [self startFreshRuleBisectionForBundleID:bundleID];
        return;
    }

    NSArray<FLEXingRule *> *storeRules = [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID] ?: @[];
    NSMutableDictionary<NSString *, FLEXingRule *> *ruleByUUID = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *allCurrent = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *currentEnabled = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *enabledIDs = [NSMutableArray array];
    for (FLEXingRule *rule in storeRules) {
        if (rule.pinned || rule.ruleUUID.length == 0) continue;
        ruleByUUID[rule.ruleUUID] = rule;
        [allCurrent addObject:rule.ruleUUID];
        currentEnabled[rule.ruleUUID] = @(rule.enabled);
        if (rule.enabled) [enabledIDs addObject:rule.ruleUUID];
    }

    NSString *phase = [saved[@"phase"] isKindOfClass:NSString.class] ? saved[@"phase"] : kFLEXingBisectPhaseRunning;
    if ([phase isEqualToString:kFLEXingBisectPhaseManual]) {
        // 手动测试阶段：只处理当前仍开启的非置顶规则，手动开关过的以现状为准。
        if (enabledIDs.count < 2) {
            NSString *message = [NSString stringWithFormat:
                @"上次已转手动测试，当前开启的非置顶规则只有 %lu 条（至少需要 2 条）。\n\n可重新开始一次完整定位，或取消后先手动调整规则开关。",
                (unsigned long)enabledIDs.count];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法继续上次定位"
                                                                            message:message
                                                                     preferredStyle:UIAlertControllerStyleAlert];
            __weak typeof(self) weakSelf = self;
            [alert addAction:[UIAlertAction actionWithTitle:@"重新开始"
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(UIAlertAction *action) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [weakSelf _removeSavedRuleBisectionForBundleID:bundleID];
                    [weakSelf startFreshRuleBisectionForBundleID:bundleID];
                });
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            return;
        }
        self.ruleBisectBundleID = bundleID;
        self.ruleBisectAllIDs = [allCurrent copy];
        self.ruleBisectCandidateIDs = [enabledIDs copy];
        self.ruleBisectActiveIDs = @[];
        self.ruleBisectOriginalEnabled = [currentEnabled copy];
        self.ruleBisectRound = [saved[@"round"] integerValue];
        [self showNextRuleBisectionRound];
        return;
    }

    // 运行中中断：过滤已删除 / 已置顶 / 已移走的规则，还原上次那一轮分组。
    NSArray *savedAll = [saved[@"all"] isKindOfClass:NSArray.class] ? saved[@"all"] : @[];
    NSArray *savedCandidates = [saved[@"candidates"] isKindOfClass:NSArray.class] ? saved[@"candidates"] : @[];
    NSArray *savedActive = [saved[@"active"] isKindOfClass:NSArray.class] ? saved[@"active"] : @[];
    NSDictionary *savedOriginal = [saved[@"original"] isKindOfClass:NSDictionary.class] ? saved[@"original"] : @{};

    NSMutableArray<NSString *> *allIDs = [NSMutableArray array];
    for (id obj in savedAll) {
        if (![obj isKindOfClass:NSString.class]) continue;
        if (ruleByUUID[obj] && ![allIDs containsObject:obj]) [allIDs addObject:obj];
    }
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    for (id obj in savedCandidates) {
        if (![obj isKindOfClass:NSString.class]) continue;
        if (ruleByUUID[obj] && ![candidates containsObject:obj]) {
            [candidates addObject:obj];
            if (![allIDs containsObject:obj]) [allIDs addObject:obj];
        }
    }
    if (candidates.count < 2) {
        [self _removeSavedRuleBisectionForBundleID:bundleID];
        NSString *message = @"上次定位的候选规则大部分已被删除、置顶或移到其它 App，记录已失效。\n\n可以重新开始一次完整定位。";
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法继续上次定位"
                                                                        message:message
                                                                 preferredStyle:UIAlertControllerStyleAlert];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"重新开始"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf startFreshRuleBisectionForBundleID:bundleID];
            });
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    NSMutableDictionary<NSString *, NSNumber *> *original = [NSMutableDictionary dictionary];
    for (NSString *uuid in allIDs) {
        id value = savedOriginal[uuid];
        original[uuid] = [value isKindOfClass:NSNumber.class] ? value : (currentEnabled[uuid] ?: @YES);
    }
    NSUInteger savedRound = [saved[@"round"] integerValue];
    NSMutableArray<NSString *> *active = [NSMutableArray array];
    for (id obj in savedActive) {
        if ([obj isKindOfClass:NSString.class] && [candidates containsObject:obj] &&
            ![active containsObject:obj]) {
            [active addObject:obj];
        }
    }

    self.ruleBisectBundleID = bundleID;
    self.ruleBisectAllIDs = [allIDs copy];
    self.ruleBisectCandidateIDs = [candidates copy];
    self.ruleBisectOriginalEnabled = [original copy];
    self.ruleBisectRound = savedRound;

    if (savedRound == 0 || active.count == 0) {
        // 上次停在初始「启用全部」确认阶段：重新呈现起始提示。
        self.ruleBisectActiveIDs = [candidates copy];
        [self _applyBulkEnabledRuleIDs:self.ruleBisectAllIDs disabledRuleIDs:@[]];
        [self _persistRuleBisectionStateWithPhase:kFLEXingBisectPhaseRunning];
        [self presentRuleBisectionStartPrompt];
        return;
    }

    self.ruleBisectActiveIDs = [active copy];
    NSSet<NSString *> *activeSet = [NSSet setWithArray:active];
    NSMutableArray<NSString *> *disabled = [NSMutableArray array];
    for (NSString *uuid in allIDs) {
        if (![activeSet containsObject:uuid]) [disabled addObject:uuid];
    }
    [self _persistRuleBisectionStateWithPhase:kFLEXingBisectPhaseRunning];
    [self _applyBulkEnabledRuleIDs:active disabledRuleIDs:disabled];
    [self presentRuleBisectionRoundPrompt];
}

- (BOOL)ruleBisectionCandidatesAreValid {
    if (self.ruleBisectBundleID.length == 0 || self.ruleBisectCandidateIDs.count == 0) return NO;
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    for (NSString *uuid in self.ruleBisectCandidateIDs) {
        FLEXingRule *rule = [store localRuleWithUUID:uuid];
        if (!rule || rule.pinned || ![rule.bundleIdentifier isEqualToString:self.ruleBisectBundleID]) {
            return NO;
        }
    }
    return YES;
}

- (void)showNextRuleBisectionRound {
    if (![self ruleBisectionCandidatesAreValid]) {
        [self cancelRuleBisection];
        [self showAlert:@"定位已停止" message:@"候选规则已被删除、置顶或移到其它 App，已恢复仍可还原的启停状态。请重新开始。"];
        return;
    }
    if (self.ruleBisectCandidateIDs.count == 1) {
        [self finishRuleBisection];
        return;
    }

    NSUInteger activeCount = (self.ruleBisectCandidateIDs.count + 1) / 2;
    NSArray<NSString *> *active = [self.ruleBisectCandidateIDs subarrayWithRange:NSMakeRange(0, activeCount)];
    NSSet<NSString *> *activeSet = [NSSet setWithArray:active];
    NSMutableArray<NSString *> *disabled = [NSMutableArray array];
    for (NSString *uuid in self.ruleBisectAllIDs) {
        if (![activeSet containsObject:uuid]) [disabled addObject:uuid];
    }
    self.ruleBisectActiveIDs = active;
    self.ruleBisectRound += 1;
    [self _applyBulkEnabledRuleIDs:active disabledRuleIDs:disabled];
    [self _persistRuleBisectionStateWithPhase:kFLEXingBisectPhaseRunning];
    [self presentRuleBisectionRoundPrompt];
}

- (void)presentRuleBisectionRoundPrompt {
    NSString *title = [NSString stringWithFormat:@"半自动定位 · 第 %lu 轮",
                       (unsigned long)self.ruleBisectRound];
    NSUInteger disabledCount = self.ruleBisectAllIDs.count > self.ruleBisectActiveIDs.count
        ? self.ruleBisectAllIDs.count - self.ruleBisectActiveIDs.count : 0;
    NSString *message = [NSString stringWithFormat:
        @"当前候选 %lu 条：本轮启用 %lu 条，其余 %lu 条停用。\n\n请切到目标 App，等页面响应稳定后再检查：目标效果还在吗？",
        (unsigned long)self.ruleBisectCandidateIDs.count,
        (unsigned long)self.ruleBisectActiveIDs.count,
        (unsigned long)disabledCount];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                    message:message
                                                             preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"效果还在"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf ruleBisectionAnswerEffectRemains:YES];
        });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"效果消失"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf ruleBisectionAnswerEffectRemains:NO];
        });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"转手动测试"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf switchRuleBisectionToManual];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消并恢复"
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) {
        [weakSelf cancelRuleBisection];
    }]];
    [self presentRuleBisectionAlertAfterPersist:alert];
}

- (void)ruleBisectionAnswerEffectRemains:(BOOL)effectRemains {
    if (![self ruleBisectionCandidatesAreValid]) {
        [self cancelRuleBisection];
        [self showAlert:@"定位已停止" message:@"候选规则已被删除、置顶或移到其它 App，已恢复仍可还原的启停状态。请重新开始。"];
        return;
    }

    NSSet<NSString *> *activeSet = [NSSet setWithArray:self.ruleBisectActiveIDs ?: @[]];
    NSMutableArray<NSString *> *inactive = [NSMutableArray array];
    for (NSString *uuid in self.ruleBisectCandidateIDs) {
        if (![activeSet containsObject:uuid]) [inactive addObject:uuid];
    }
    self.ruleBisectCandidateIDs = effectRemains ? self.ruleBisectActiveIDs : [inactive copy];
    if (self.ruleBisectCandidateIDs.count == 1) {
        [self finishRuleBisection];
    } else {
        [self showNextRuleBisectionRound];
    }
}

- (void)finishRuleBisection {
    NSString *keyUUID = self.ruleBisectCandidateIDs.firstObject;
    FLEXingRule *keyRule = [[FLEXingRuleStore sharedStore] localRuleWithUUID:keyUUID];
    if (!keyRule) {
        [self cancelRuleBisection];
        [self showAlert:@"定位已停止" message:@"关键规则已不存在，已恢复其它规则的原始启停状态。"];
        return;
    }

    NSMutableArray<NSString *> *disabled = [NSMutableArray array];
    for (NSString *uuid in self.ruleBisectAllIDs) {
        if (![uuid isEqualToString:keyUUID]) [disabled addObject:uuid];
    }
    [self _applyBulkEnabledRuleIDs:@[keyUUID] disabledRuleIDs:disabled];
    // 定位已完成：移除进度记忆，避免下次再次提示继续。
    [self _removeSavedRuleBisectionForBundleID:self.ruleBisectBundleID];

    NSString *target = keyRule.selector.length > 0
        ? [NSString stringWithFormat:@"%@.%@", keyRule.className ?: @"?", keyRule.selector]
        : (keyRule.className ?: @"未知规则");
    NSString *display = keyRule.name.length > 0
        ? [NSString stringWithFormat:@"%@\n%@", keyRule.name, target]
        : target;
    NSString *message = [NSString stringWithFormat:
        @"%@\n\n仅保留该规则启用，其余非置顶规则已停用并保留。", display];
    UIAlertController *result = [UIAlertController alertControllerWithTitle:@"已找到关键规则"
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [result addAction:[UIAlertAction actionWithTitle:@"好"
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) {
        [weakSelf clearRuleBisectionState];
    }]];
    [self presentRuleBisectionAlertAfterPersist:result];
}

- (void)cancelRuleBisection {
    NSArray<NSString *> *allIDs = self.ruleBisectAllIDs;
    NSDictionary<NSString *, NSNumber *> *originalEnabled = self.ruleBisectOriginalEnabled;
    if (allIDs.count > 0 && originalEnabled != nil) {
        NSMutableArray<NSString *> *enabled = [NSMutableArray array];
        NSMutableArray<NSString *> *disabled = [NSMutableArray array];
        for (NSString *uuid in allIDs) {
            if ([originalEnabled[uuid] boolValue]) {
                [enabled addObject:uuid];
            } else {
                [disabled addObject:uuid];
            }
        }
        [self _applyBulkEnabledRuleIDs:enabled disabledRuleIDs:disabled];
    }
    [self clearRuleBisectionState];
}

- (void)switchRuleBisectionToManual {
    // 当前批次已经落盘；先写入「手动进行中」记忆，再只销毁自动会话，
    // 保留 store 与列表里的启停状态供手动继续，下次可接着剩余开启的规则继续定位。
    if (self.ruleBisectBundleID.length > 0) {
        [self _persistRuleBisectionStateWithPhase:kFLEXingBisectPhaseManual];
    }
    [self _resetRuleBisectionMemory];
}

- (void)presentRuleBisectionAlertAfterPersist:(UIAlertController *)alert {
    __weak typeof(self) weakSelf = self;
    [[FLEXingRuleStore sharedStore] schedulePersistAfter:0.15 completion:^(BOOL success, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (success) {
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }

        NSString *detail = error.localizedDescription ?: @"未知写入错误";
        NSString *message = [NSString stringWithFormat:
            @"本轮状态未能保存，二分尚未推进。请重试，或恢复开始前状态。\n\n%@", detail];
        UIAlertController *failure = [UIAlertController alertControllerWithTitle:@"规则保存失败"
                                                                          message:message
                                                                   preferredStyle:UIAlertControllerStyleAlert];
        [failure addAction:[UIAlertAction actionWithTitle:@"重试保存"
                                                    style:UIAlertActionStyleDefault
                                                  handler:^(UIAlertAction *action) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf presentRuleBisectionAlertAfterPersist:alert];
            });
        }]];
        [failure addAction:[UIAlertAction actionWithTitle:@"取消并恢复"
                                                    style:UIAlertActionStyleCancel
                                                  handler:^(UIAlertAction *action) {
            [weakSelf cancelRuleBisection];
        }]];
        [strongSelf presentViewController:failure animated:YES completion:nil];
    }];
}

- (void)clearRuleBisectionState {
    NSString *bundleID = self.ruleBisectBundleID;
    [self _resetRuleBisectionMemory];
    [self _removeSavedRuleBisectionForBundleID:bundleID];
}

- (void)_resetRuleBisectionMemory {
    self.ruleBisectBundleID = nil;
    self.ruleBisectAllIDs = nil;
    self.ruleBisectCandidateIDs = nil;
    self.ruleBisectActiveIDs = nil;
    self.ruleBisectOriginalEnabled = nil;
    self.ruleBisectRound = 0;
}

/// 分组头「…」→「启用 / 关闭全部规则」。
/// 直接按 bundle 改 store 内存（不依赖页面手里那份列表的 UUID），再统一刷新与合并落盘。
- (void)setAllRulesEnabled:(BOOL)enabled forBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) return;
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    [store applyEnabled:enabled toRulesForBundle:bundleID];

    NSMutableArray<NSString *> *uuids = [NSMutableArray array];
    for (FLEXingRule *rule in [store localRulesForBundle:bundleID]) {
        if (rule.ruleUUID.length > 0) [uuids addObject:rule.ruleUUID];
    }
    if (uuids.count == 0) return;
    [self _finishBulkEnabled:enabled uuids:uuids];
}

/// 多选工具栏批量启停。
- (void)_applyBulkEnabled:(BOOL)enabled toRuleUUIDs:(NSArray<NSString *> *)uuids {
    if (uuids.count == 0) return;
    // 只改内存里的最新对象（UUID 定位），不写盘、不回写旧快照。
    [[FLEXingRuleStore sharedStore] applyEnabled:enabled toRulesWithUUIDs:uuids];
    [self _finishBulkEnabled:enabled uuids:uuids];
}

/// 一轮二分同时改两种状态，只触发一次界面收尾与合并落盘。
- (void)_applyBulkEnabledRuleIDs:(NSArray<NSString *> *)enabledIDs
                  disabledRuleIDs:(NSArray<NSString *> *)disabledIDs {
    if (enabledIDs.count == 0 && disabledIDs.count == 0) return;
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    [store applyEnabledRuleIDs:enabledIDs disabledRuleIDs:disabledIDs];
    [self _finishBulkEnabledRuleIDs:enabledIDs disabledRuleIDs:disabledIDs];
}

/// 批量启停的界面收尾：批量底色 → 引用同步 → 就地刷新 → 校验兜底 → 合并落盘。
- (void)_finishBulkEnabled:(BOOL)enabled uuids:(NSArray<NSString *> *)uuids {
    if (enabled) {
        [self _finishBulkEnabledRuleIDs:uuids disabledRuleIDs:@[]];
    } else {
        [self _finishBulkEnabledRuleIDs:@[] disabledRuleIDs:uuids];
    }
}

- (void)_finishBulkEnabledRuleIDs:(NSArray<NSString *> *)enabledIDs
                   disabledRuleIDs:(NSArray<NSString *> *)disabledIDs {
    if (enabledIDs.count == 0 && disabledIDs.count == 0) return;

    // 只保留最近一次批量操作的底色；上一批恢复默认色（置顶行恢复浅橙）。
    [self.recentBatchEnabledRuleIDs removeAllObjects];
    [self.recentBatchDisabledRuleIDs removeAllObjects];
    [self.recentBatchEnabledRuleIDs addObjectsFromArray:enabledIDs];
    [self.recentBatchDisabledRuleIDs addObjectsFromArray:disabledIDs];

    // 引用同步到 store 的最新对象后就地刷新（跑马灯 / 滚轮 header 不重来）。
    [self _syncRuleReferencesWithStore];
    [self _refreshRulePresentation];

    // 兜底：列表里如果还留着与刚才设置相反的状态（例如对象不在 store 里、或来自重载前的
    // 旧快照），直接整表重建，保证界面与内存一致，不会再出现「点了没反应，切页才变」。
    BOOL enabledMatches = [self _allTargetRowsMatchEnabled:YES uuids:enabledIDs];
    BOOL disabledMatches = [self _allTargetRowsMatchEnabled:NO uuids:disabledIDs];
    if (!enabledMatches || !disabledMatches) [self rebuildSections];

    // 合并落盘：150ms 内连续启停只写一次，写的是「当时内存里的最新快照」。
    [[FLEXingRuleStore sharedStore] schedulePersistAfter:0.15];
}

/// 当前列表里属于 uuids 的可见规则是否都已处于目标状态。
- (BOOL)_allTargetRowsMatchEnabled:(BOOL)enabled uuids:(NSArray<NSString *> *)uuids {
    NSSet<NSString *> *targets = [NSSet setWithArray:uuids];
    for (NSDictionary *group in self.sections) {
        for (FLEXingRule *rule in group[FLEXingRulesKey]) {
            if (rule.ruleUUID.length == 0 || ![targets containsObject:rule.ruleUUID]) continue;
            if (rule.enabled != enabled) return NO;
        }
    }
    return YES;
}

- (void)confirmDeleteAllRulesForBundleID:(NSString *)bundleID appName:(NSString *)appName {
    NSMutableArray<NSString *> *uuids = [NSMutableArray array];
    NSUInteger pinnedCount = 0;
    for (FLEXingRule *rule in self.allRules) {
        if (![rule.bundleIdentifier isEqualToString:bundleID]) continue;
        if (rule.pinned) {
            pinnedCount += 1;
            continue;
        }
        if (rule.ruleUUID.length > 0) [uuids addObject:rule.ruleUUID];
    }
    if (uuids.count == 0) {
        if (pinnedCount > 0) {
            [self showAlert:@"没有可删除的规则" message:@"该应用当前只有置顶规则，已全部保留。"];
        }
        return;
    }

    NSString *message = [NSString stringWithFormat:@"将删除「%@」下的 %lu 条未置顶规则，保留 %lu 条置顶规则。此操作不可恢复。",
                         appName ?: bundleID, (unsigned long)uuids.count, (unsigned long)pinnedCount];
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"删除该应用未置顶规则", message, @"删除", @"取消", YES, ^{
        [weakSelf deleteAllRulesWithUUIDs:uuids bundleID:bundleID];
    });
}

- (void)deleteAllRulesWithUUIDs:(NSArray<NSString *> *)uuids bundleID:(NSString *)bundleID {
    NSError *error = nil;
    BOOL ok = [[FLEXingRuleStore sharedStore] deleteLocalRulesWithUUIDs:uuids error:&error];
    if (!ok || error) {
        [self showAlert:@"删除失败" message:error.localizedDescription ?: @"规则文件写入失败，请稍后重试。"];
        return;
    }

    // 仅在该应用已无规则时清掉收纳状态；置顶规则仍存在时保留用户的收纳选择。
    BOOL hasRemainingRules = [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID].count > 0;
    if (!hasRemainingRules && [self.collapsedBundleIDs containsObject:bundleID]) {
        [self.collapsedBundleIDs removeObject:bundleID];
        [[NSUserDefaults standardUserDefaults] setObject:self.collapsedBundleIDs.allObjects
                                                  forKey:FLEXingCollapsedSectionsKey];
    }

    [self exitSelectMode];
    [self reloadRules];
}

#pragma mark - 导出单个应用的规则

- (NSString *)exportFileSlugForAppName:(NSString *)appName bundleID:(NSString *)bundleID {
    NSString *raw = appName.length > 0 ? appName : (bundleID.length > 0 ? bundleID : @"App");
    NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\r\n\t "];
    NSString *slug = [[raw componentsSeparatedByCharactersInSet:invalid] componentsJoinedByString:@"-"];
    while ([slug containsString:@"--"]) {
        slug = [slug stringByReplacingOccurrencesOfString:@"--" withString:@"-"];
    }
    slug = [slug stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"-."]];
    if (slug.length > 40) slug = [slug substringToIndex:40];
    return slug.length > 0 ? slug : @"App";
}

/// 分组头「…」→「导出该应用规则」：直接生成 JSON 并调起分享面板，快速分享给他人。
- (void)exportRulesForBundleID:(NSString *)bundleID appName:(NSString *)appName {
    NSArray<FLEXingRule *> *rules =
        [[FLEXingRuleStore sharedStore] displayRulesForBundle:bundleID] ?: @[];
    if (rules.count == 0) {
        [self showAlert:@"没有规则" message:@"该应用当前没有可导出的规则。"];
        return;
    }

    NSError *error = nil;
    // 与「导入导出」页共用同一份紧凑导出（省略默认字段 + 不缩进），体积约为原来的一半。
    NSData *data = FLEXingRuleExportJSONData(rules, &error);
    if (!data) {
        [self showAlert:@"导出失败" message:error.localizedDescription ?: @"规则序列化失败。"];
        return;
    }

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyyMMdd-HHmm";
    NSString *stamp = [formatter stringFromDate:[NSDate date]];
    NSString *fileName = [NSString stringWithFormat:@"FLEXingRules-%@-%@.json",
                          [self exportFileSlugForAppName:appName bundleID:bundleID], stamp];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:fileName];
    if (![data writeToFile:path atomically:YES]) {
        [self showAlert:@"导出失败" message:@"无法写入临时文件。"];
        return;
    }

    NSURL *fileURL = [NSURL fileURLWithPath:path];
    FLEXingPresentShareMenu(self, self.view, @[fileURL], nil, @"导出应用规则", ^{
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    });
}

/// 分组头右侧的“…”是 UIControl，不能让整行的点击手势抢走它的触摸
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    UIView *view = touch.view;
    while (view) {
        if ([view isKindOfClass:UIControl.class]) return NO;
        view = view.superview;
    }
    return YES;
}

- (void)headerTapped:(UITapGestureRecognizer *)tap {
    if (tap.state != UIGestureRecognizerStateEnded) return;
    // 长按拖动排序刚结束时，抬手事件也会命中 tap，直接忽略
    if ([NSProcessInfo processInfo].systemUptime - self.lastSectionReorderEndTime < 0.35) return;
    FLEXingRuleSectionHeaderView *header = (FLEXingRuleSectionHeaderView *)tap.view;
    if (![header isKindOfClass:FLEXingRuleSectionHeaderView.class]) return;
    if (header.bundleID.length == 0) return;
    [self toggleCollapseForBundleID:header.bundleID];
}

- (void)toggleCollapseForBundleID:(NSString *)bundleID {
    if ([self.collapsedBundleIDs containsObject:bundleID]) {
        [self.collapsedBundleIDs removeObject:bundleID];
    } else {
        [self.collapsedBundleIDs addObject:bundleID];
    }
    [[NSUserDefaults standardUserDefaults] setObject:self.collapsedBundleIDs.allObjects
                                              forKey:FLEXingCollapsedSectionsKey];

    NSUInteger index = NSNotFound;
    for (NSUInteger i = 0; i < self.sections.count; i++) {
        if ([self.sections[i][FLEXingBundleIDKey] isEqualToString:bundleID]) {
            index = i;
            break;
        }
    }
    if (index != NSNotFound) {
        NSInteger tableSection = (NSInteger)index + ([self _hasAppSearchSection] ? 1 : 0);
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:(NSUInteger)tableSection]
                      withRowAnimation:UITableViewRowAnimationAutomatic];
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != [self numberOfSectionsInTableView:tableView] - 1) return nil;
    if (self.sections.count == 0) {
        return [self hasActiveFilter]
            ? @"可点选上方匹配的应用切换；规则搜索仅当前 App 内进行，空格分隔多层词（祖先 类 方法）。"
            : @"还没有规则。点右上角 + 选择应用，再在目标 App 内选取元素。";
    }
    return @"浅橙底是置顶规则。左滑规则可删除、置顶或建副本，长按可复制规则 JSON、改动作。重启目标 App 后生效。";
}

- (NSString *)_installStatusTextForRule:(FLEXingRule *)rule {
    // 管理 App 没有目标进程的运行时状态，空状态不展示，避免每条都写「待安装」。
    if (rule.installStatus.length == 0) return nil;
    return FLEXingRuleInstallStatusDisplayText(rule.installStatus, rule.enabled);
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 应用搜索命中行保持紧凑，不额外撑高整页。
    if ([self _hasAppSearchSection] && indexPath.section == 0) return 56.0;
    // 规则行固定三行高度；空态 / 跨 App 命中行继续自适应。
    if (self.sections.count > 0) return [FLEXingRuleDisplayCell rowHeight];
    return UITableViewAutomaticDimension;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([self _hasAppSearchSection] && indexPath.section == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"AppSearchHitCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                          reuseIdentifier:@"AppSearchHitCell"];
        }
        NSDictionary *hit = (indexPath.row >= 0 && indexPath.row < (NSInteger)self.appSearchHits.count)
            ? self.appSearchHits[(NSUInteger)indexPath.row] : nil;
        NSString *bundleID = hit[FLEXingBundleIDKey];
        BOOL isCurrent = bundleID.length > 0 && [bundleID isEqualToString:self.selectedBundleID ?: @""];
        NSUInteger ruleCount = [hit[@"ruleCount"] unsignedIntegerValue];
        cell.textLabel.text = hit[FLEXingAppNameKey] ?: (bundleID ?: @"未知应用");
        cell.textLabel.textColor = FLEXingUIPrimaryTextColor();
        cell.textLabel.font = FLEXingUIBodyFont();
        cell.detailTextLabel.text = isCurrent
            ? [NSString stringWithFormat:@"%lu 条规则 · 当前 App，点此查看", (unsigned long)ruleCount]
            : [NSString stringWithFormat:@"%lu 条规则 · 点此切换", (unsigned long)ruleCount];
        cell.detailTextLabel.textColor = FLEXingUISecondaryTextColor();
        cell.detailTextLabel.font = FLEXingUICaptionFont();
        cell.detailTextLabel.numberOfLines = 1;
        cell.accessoryView = nil;
        cell.accessoryType = isCurrent ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }
    if (self.sections.count == 0) {
        if (self.crossAppHits.count > 0 && indexPath.row < (NSInteger)self.crossAppHits.count) {
            NSDictionary *hit = self.crossAppHits[(NSUInteger)indexPath.row];
            UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"OtherAppHitCell"];
            if (!cell) {
                cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                              reuseIdentifier:@"OtherAppHitCell"];
            }
            cell.textLabel.text = [NSString stringWithFormat:@"%@ · %@ 条命中",
                                   hit[FLEXingAppNameKey] ?: @"未知应用", hit[@"count"] ?: @0];
            cell.textLabel.textColor = FLEXingUIPrimaryTextColor();
            cell.textLabel.font = FLEXingUIBodyFont();
            cell.detailTextLabel.text = @"点此切到该 App 查看（保留当前关键词）";
            cell.detailTextLabel.textColor = FLEXingUISecondaryTextColor();
            cell.detailTextLabel.font = FLEXingUICaptionFont();
            cell.detailTextLabel.numberOfLines = 1;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            return cell;
        }
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"EmptyCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"EmptyCell"];
        }
        BOOL filtered = [self hasActiveFilter];
        cell.textLabel.text = filtered ? @"当前 App 内没有匹配的规则" : @"新建第一条规则";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = filtered ? @"空格分层：祖先 类 方法，顺序由外到内" : @"点击右上角 + 选择应用";
        cell.detailTextLabel.textColor = UIColor.tertiaryLabelColor;
        cell.accessoryType = filtered ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        cell.accessoryView = nil;
        cell.selectionStyle = filtered ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
        return cell;
    }

    FLEXingRuleDisplayCell *cell = [tableView dequeueReusableCellWithIdentifier:@"RuleCell"];
    if (!cell) {
        cell = [[FLEXingRuleDisplayCell alloc] initWithStyle:UITableViewCellStyleDefault
                                             reuseIdentifier:@"RuleCell"];
    }

    NSDictionary *group = [self _ruleGroupForTableSection:indexPath.section];
    NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey] ?: @[];
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)rules.count) return cell;
    FLEXingRule *rule = rules[(NSUInteger)indexPath.row];
    [self _configureRuleCell:cell rule:rule editing:tableView.isEditing];
    return cell;
}

/// 统一配置一行规则（cellForRow 与拨开关 / 命中统计刷新时的就地重配共用）。
/// 就地重配不重建 cell，第二行跑马灯动画不会重来，避免整页抖动。
- (void)_configureRuleCell:(FLEXingRuleDisplayCell *)cell
                     rule:(FLEXingRule *)rule
                   editing:(BOOL)editing {
    NSString *className = rule.className ?: @"?";
    // 有具体 selector 时显示「类名.selector」；没有则退回类名。
    NSString *target = (rule.layer == FLEXingRuleLayerL1 && rule.selector.length > 0)
        ? [NSString stringWithFormat:@"%@.%@", className, rule.selector]
        : className;

    // 第一行名称；第二行值类型 + 具体 selector（超长自动滚动）；第三行动作与命中。
    cell.nameLabel.text = rule.name.length > 0 ? rule.name : target;
    if (rule.pinned && rule.enabled) {
        cell.nameLabel.textColor = UIColor.systemOrangeColor;
    } else {
        cell.nameLabel.textColor = rule.enabled ? UIColor.labelColor : UIColor.tertiaryLabelColor;
    }
    // 底色：最近批量启用=浅绿；最近批量停用=浅红；置顶=浅橙；其余默认分组底色。
    if ([self.recentBatchEnabledRuleIDs containsObject:rule.ruleUUID]) {
        cell.backgroundColor = FLEXingDSColorSuccessTint();
    } else if ([self.recentBatchDisabledRuleIDs containsObject:rule.ruleUUID]) {
        cell.backgroundColor = FLEXingDSColorDangerTint();
    } else if (rule.pinned) {
        cell.backgroundColor = FLEXingDSColorWarningTint();
    } else {
        cell.backgroundColor = FLEXingDSColorSurface();
    }

    NSString *failure = rule.installStatus ?: @"";
    NSString *statusText = [self _installStatusTextForRule:rule];
    BOOL failed = [failure containsString:@"失败"] || [failure containsString:@"不支持"] || [failure containsString:@"不一致"]
        || [failure isEqualToString:@"signatureMismatch"]
        || [failure isEqualToString:@"methodNotFound"] || [failure isEqualToString:@"hookFailed"]
        || [failure hasPrefix:@"已自动停用"];   // 消息转发兜底熔断
    // 借鉴 appfix 三态：等待（类未加载 / 等页面出现）用橙色，和「装不上」的红色区分
    BOOL waiting = rule.enabled &&
        ([failure isEqualToString:@"classNotFound"] || [failure isEqualToString:@"queued"]);

    // 第二行固定为「值类型 · 具体 selector」；void 占位时按真实签名推导（getter 返回对象显示 id）。
    FLEXingRuleValueType displayType = rule.valueType == FLEXingRuleValueTypeVoid && rule.typeEncoding.length > 0
        ? FLEXingRuleValueTypeForTypeEncoding(rule.typeEncoding) : rule.valueType;
    NSString *secondLine = [NSString stringWithFormat:@"%@ · %@",
                            FLEXingRuleValueTypeShortName(displayType), target];

    NSMutableArray<NSString *> *thirdParts = [NSMutableArray array];
    if (rule.pinned) [thirdParts addObject:@"置顶"];
    [thirdParts addObject:FLEXingRuleActionDisplayName(rule.action)];

    // 命中统计 / 条件 / 安装状态放在动作同一行，长内容由第二行承担。
    NSDictionary *hitEntry = self.hitStatsByBundle[rule.bundleIdentifier][rule.ruleUUID];
    if (rule.enabled && [hitEntry isKindOfClass:[NSDictionary class]] &&
        ![hitEntry[@"statusOnly"] boolValue]) {   // statusOnly = 没装上，只有状态没有命中
        NSInteger hits = [hitEntry[@"count"] integerValue];
        NSString *hitText = hits > 0
            ? [NSString stringWithFormat:@"命中 %ld 次 · %@",
               (long)hits,
               [FLEXingHitStats ageTextForLastHit:[hitEntry[@"last"] doubleValue]]]
            : @"本次未命中";
        [thirdParts addObject:hitText];
    }
    // P3a：1 条显示摘要（「isAd 为真」），多条显示「N 个条件（全部满足）：…」
    NSString *conditionsText = rule.conditionsSummaryText;
    if (conditionsText.length > 0) {
        [thirdParts addObject:[NSString stringWithFormat:@"条件 %@", conditionsText]];
    }
    [thirdParts addObject:FLEXingRuleLayerShortName(rule.layer)];
    if (statusText.length > 0) [thirdParts addObject:statusText];

    [cell setTargetText:secondLine dotColor:FLEXingRuleValueTypeDotColor(displayType)];
    cell.actionLabel.text = [thirdParts componentsJoinedByString:@" · "];
    cell.actionLabel.textColor = failed ? UIColor.systemRedColor
        : (waiting ? UIColor.systemOrangeColor : UIColor.secondaryLabelColor);

    cell.accessoryType = UITableViewCellAccessoryNone;
    if (editing) {
        // 编辑（多选）模式下隐藏开关，让 checkmark 有地方显示
        cell.accessoryView = nil;
        return;
    }
    // 复用已有开关，就地重配时不替换控件，避免开关状态动画被打断。
    FLEXingRuleSwitch *toggle =
        [cell.accessoryView isKindOfClass:FLEXingRuleSwitch.class]
            ? (FLEXingRuleSwitch *)cell.accessoryView
            : [[FLEXingRuleSwitch alloc] init];
    [toggle removeTarget:self action:@selector(ruleSwitchChanged:)
        forControlEvents:UIControlEventValueChanged];
    toggle.ruleUUID = rule.ruleUUID;
    toggle.on = rule.enabled;
    // 批量态曾把开关隐藏/禁用，退出后要恢复可交互。
    toggle.hidden = NO;
    toggle.userInteractionEnabled = YES;
    [toggle addTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) {
        [self updateDeleteButtonTitle];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if ([self _hasAppSearchSection] && indexPath.section == 0) {
        if (indexPath.row >= 0 && indexPath.row < (NSInteger)self.appSearchHits.count) {
            NSString *bundleID = self.appSearchHits[(NSUInteger)indexPath.row][FLEXingBundleIDKey];
            [self switchToBundleFromAppSearch:bundleID];
        }
        return;
    }
    if (self.sections.count == 0) {
        if ([self hasActiveFilter]) {
            // 其它 App 命中：点一格就切过去，关键词保留，切完立刻能看到搜索结果。
            if (indexPath.row >= 0 && indexPath.row < (NSInteger)self.crossAppHits.count) {
                NSString *bundleID = self.crossAppHits[(NSUInteger)indexPath.row][FLEXingBundleIDKey];
                [self switchToBundleKeepingQuery:bundleID];
            }
            return;
        }
        [self addTapped];
        return;
    }

    NSDictionary *group = [self _ruleGroupForTableSection:indexPath.section];
    if (!group) return;
    NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)rules.count) return;

    FLEXingRule *rule = rules[(NSUInteger)indexPath.row];
    FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
        initWithRule:rule bundleID:rule.bundleIdentifier isNew:NO];
    __weak typeof(self) weakSelf = self;
    detail.onSaved = ^(FLEXingRule *savedRule) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf reloadRules];
    };
    [self.navigationController pushViewController:detail animated:YES];
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) {
        [self updateDeleteButtonTitle];
    }
}

#pragma mark - 长按拖动排序

/// 拖动排序只在未筛选、非多选编辑时启用，避免和搜索结果的临时顺序打架。
- (BOOL)canReorder {
    return !self.tableView.isEditing && ![self hasActiveFilter] && self.sections.count > 0;
}

- (FLEXingRule *)ruleAtIndexPath:(NSIndexPath *)indexPath {
    if (self.sections.count == 0) return nil;
    NSDictionary *group = [self _ruleGroupForTableSection:indexPath.section];
    if (!group) return nil;
    NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)rules.count) return nil;
    return rules[(NSUInteger)indexPath.row];
}

- (NSInteger)sectionIndexForHeaderAtPoint:(CGPoint)point {
    for (NSInteger i = 0; i < (NSInteger)self.sections.count; i++) {
        CGRect rect = [self.tableView rectForHeaderInSection:i];
        if (CGRectContainsPoint(rect, point)) return i;
    }
    return NSNotFound;
}

/// 拖动时不算当前被拖分组，只按其它分组头的中点决定插入槽位。
/// 松手前不改动列表，避免分组在手指下反复换位造成抖动。
- (NSInteger)pendingSlotForDragPoint:(CGPoint)point {
    NSInteger slot = 0;
    for (NSInteger i = 0; i < (NSInteger)self.sections.count; i++) {
        NSString *bundleID = self.sections[(NSUInteger)i][FLEXingBundleIDKey];
        if ([bundleID isEqualToString:self.draggingSectionBundleID]) continue;
        CGRect rect = [self.tableView rectForHeaderInSection:i];
        if (point.y > CGRectGetMidY(rect)) {
            slot += 1;
        } else {
            break;
        }
    }
    return slot;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer != self.sectionReorderGesture) return YES;
    if (![self canReorder] || self.sections.count < 2) return NO;
    CGPoint point = [gestureRecognizer locationInView:self.tableView];
    return [self sectionIndexForHeaderAtPoint:point] != NSNotFound;
}

- (void)handleSectionReorder:(UILongPressGestureRecognizer *)gesture {
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            NSInteger index = [self sectionIndexForHeaderAtPoint:[gesture locationInView:self.tableView]];
            if (index == NSNotFound) return;
            self.draggingSectionBundleID = self.sections[(NSUInteger)index][FLEXingBundleIDKey];
            self.pendingSectionTargetIndex = index;
            // 拖动期间关掉滚动，避免和长按位移抢手势
            self.tableView.panGestureRecognizer.enabled = NO;
            [self.tableView headerViewForSection:index].alpha = 0.45;
            UIImpactFeedbackGenerator *feedback =
                [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [feedback impactOccurred];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (self.draggingSectionBundleID.length == 0) return;
            NSInteger slot = [self pendingSlotForDragPoint:[gesture locationInView:self.tableView]];
            if (slot == self.pendingSectionTargetIndex) return;
            self.pendingSectionTargetIndex = slot;

            UISelectionFeedbackGenerator *feedback = [[UISelectionFeedbackGenerator alloc] init];
            [feedback selectionChanged];
            break;
        }
        case UIGestureRecognizerStateEnded: {
            self.lastSectionReorderEndTime = [NSProcessInfo processInfo].systemUptime;
            self.tableView.panGestureRecognizer.enabled = YES;
            BOOL moved = NO;
            if (self.draggingSectionBundleID.length > 0) {
                NSMutableArray<NSDictionary *> *sections = [self.sections mutableCopy];
                NSInteger current = NSNotFound;
                for (NSInteger i = 0; i < (NSInteger)sections.count; i++) {
                    if ([sections[(NSUInteger)i][FLEXingBundleIDKey]
                            isEqualToString:self.draggingSectionBundleID]) {
                        current = i;
                        break;
                    }
                }
                NSInteger target = self.pendingSectionTargetIndex;
                if (current != NSNotFound && target >= 0 && target < (NSInteger)sections.count
                    && target != current) {
                    NSDictionary *moving = sections[(NSUInteger)current];
                    [sections removeObjectAtIndex:(NSUInteger)current];
                    [sections insertObject:moving atIndex:(NSUInteger)target];
                    self.sections = sections;
                    moved = YES;
                }
            }
            [self.tableView reloadData];
            if (moved) [self persistDisplayedRuleOrder];
            self.draggingSectionBundleID = nil;
            self.pendingSectionTargetIndex = 0;
            break;
        }
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            self.lastSectionReorderEndTime = [NSProcessInfo processInfo].systemUptime;
            self.tableView.panGestureRecognizer.enabled = YES;
            self.draggingSectionBundleID = nil;
            self.pendingSectionTargetIndex = 0;
            [self.tableView reloadData];
            break;
        }
        default:
            break;
    }
}

#pragma mark - UITableViewDragDelegate / UITableViewDropDelegate

- (NSArray<UIDragItem *> *)tableView:(UITableView *)tableView
        itemsForBeginningDragSession:(id<UIDragSession>)session
                         atIndexPath:(NSIndexPath *)indexPath {
    if (![self canReorder]) return @[];
    FLEXingRule *rule = [self ruleAtIndexPath:indexPath];
    if (rule.ruleUUID.length == 0) return @[];

    NSItemProvider *provider = [[NSItemProvider alloc] initWithObject:rule.ruleUUID];
    provider.suggestedName = rule.ruleUUID;
    UIDragItem *item = [[UIDragItem alloc] initWithItemProvider:provider];
    item.localObject = rule;

    UIImpactFeedbackGenerator *feedback =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];
    return @[item];
}

- (UITableViewDropProposal *)tableView:(UITableView *)tableView
                   dropSessionDidUpdate:(id<UIDropSession>)session
               withDestinationIndexPath:(NSIndexPath *)destinationIndexPath {
    UITableViewDropProposal *cancel = [[UITableViewDropProposal alloc]
        initWithDropOperation:UIDropOperationCancel
                       intent:UITableViewDropIntentUnspecified];
    if (![self canReorder]) return cancel;

    FLEXingRule *dragged = session.items.firstObject.localObject;
    if (![dragged isKindOfClass:FLEXingRule.class]) return cancel;

    NSIndexPath *destination = destinationIndexPath ?: [self trailingDropIndexPathForRule:dragged];
    if (destination == nil) return cancel;
    if (destination.section >= (NSInteger)self.sections.count) return cancel;

    NSString *targetBundle = self.sections[(NSUInteger)destination.section][FLEXingBundleIDKey];
    // 跨应用拖动没有语义，只允许在本应用分组内调整先后
    if (![targetBundle isEqualToString:dragged.bundleIdentifier]) return cancel;

    return [[UITableViewDropProposal alloc]
        initWithDropOperation:UIDropOperationMove
                       intent:UITableViewDropIntentInsertAtDestinationIndexPath];
}

/// 拖到列表空白处时没有目标行，落到该应用分组末尾。
- (NSIndexPath *)trailingDropIndexPathForRule:(FLEXingRule *)rule {
    for (NSInteger i = 0; i < (NSInteger)self.sections.count; i++) {
        NSDictionary *group = self.sections[(NSUInteger)i];
        if (![group[FLEXingBundleIDKey] isEqualToString:rule.bundleIdentifier]) continue;
        NSArray *rules = group[FLEXingRulesKey];
        return [NSIndexPath indexPathForRow:(NSInteger)rules.count inSection:i];
    }
    return nil;
}

- (void)tableView:(UITableView *)tableView
        performDropWithCoordinator:(id<UITableViewDropCoordinator>)coordinator {
    if (![self canReorder]) return;
    UIDragItem *dragItem = coordinator.items.firstObject.dragItem;
    FLEXingRule *dragged = dragItem.localObject;
    if (![dragged isKindOfClass:FLEXingRule.class]) return;

    NSIndexPath *destination = coordinator.destinationIndexPath ?: [self trailingDropIndexPathForRule:dragged];
    if (destination == nil) return;

    NSInteger section = destination.section;
    if (section < 0 || section >= (NSInteger)self.sections.count) return;
    NSDictionary *group = self.sections[(NSUInteger)section];
    if (![group[FLEXingBundleIDKey] isEqualToString:dragged.bundleIdentifier]) return;

    NSMutableArray<FLEXingRule *> *rules = [group[FLEXingRulesKey] mutableCopy];
    NSUInteger from = [rules indexOfObjectPassingTest:^BOOL(FLEXingRule *rule, NSUInteger idx, BOOL *stop) {
        return [rule.ruleUUID isEqualToString:dragged.ruleUUID];
    }];
    if (from == NSNotFound) return;

    [rules removeObjectAtIndex:from];
    NSUInteger to = (NSUInteger)destination.row;
    if (from < to) to -= 1;
    if (to > rules.count) to = rules.count;
    [rules insertObject:dragged atIndex:to];

    NSMutableArray<NSDictionary *> *sections = [self.sections mutableCopy];
    sections[(NSUInteger)section] = @{
        FLEXingBundleIDKey: group[FLEXingBundleIDKey],
        FLEXingAppNameKey: group[FLEXingAppNameKey],
        FLEXingRulesKey: rules.copy
    };
    self.sections = sections;
    [self.tableView reloadData];
    [self persistDisplayedRuleOrder];
}

/// 把当前分组与行顺序压平写回规则文件，下次启动保持用户排好的顺序。
/// 写回的是 store 里的最新对象（按 UUID 对齐）：页面打开期间 store 可能被容器导入
/// 重载过，直接用列表里的旧对象整表覆盖会把启停等字段改回旧值。
- (void)persistDisplayedRuleOrder {
    if (self.sections.count == 0) return;
    NSArray<FLEXingRule *> *storeRules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
    if (storeRules.count == 0) return;

    NSMutableDictionary<NSString *, FLEXingRule *> *byUUID =
        [NSMutableDictionary dictionaryWithCapacity:storeRules.count];
    for (FLEXingRule *rule in storeRules) {
        if (rule.ruleUUID.length > 0) byUUID[rule.ruleUUID] = rule;
    }

    NSMutableArray<FLEXingRule *> *ordered = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *group in self.sections) {
        for (FLEXingRule *rule in group[FLEXingRulesKey]) {
            if (rule.ruleUUID.length == 0 || [seen containsObject:rule.ruleUUID]) continue;
            FLEXingRule *current = byUUID[rule.ruleUUID];
            // 已经被删掉的规则不写回（否则排序会把删除操作撤销）。
            if (!current) continue;
            [ordered addObject:current];
            [seen addObject:rule.ruleUUID];
        }
    }
    // 理论上筛选关闭时不会漏，但补上兜底，避免排序写盘时丢规则
    for (FLEXingRule *rule in storeRules) {
        if (rule.ruleUUID.length > 0 && [seen containsObject:rule.ruleUUID]) continue;
        [ordered addObject:rule];
    }

    self.allRules = ordered.copy;
    NSError *error = nil;
    [[FLEXingRuleStore sharedStore] saveLocalRules:self.allRules error:&error];
    if (error) {
        NSLog(@"[FlexPatch] 保存规则排序失败：%@", error.localizedDescription);
    }
}

// 单行左滑（swipe-to-delete）不应触发多选工具栏，只在 allowsMultipleSelectionDuringEditing 路径下显示
- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    // allowsMultipleSelectionDuringEditing = YES 时系统自动用 checkmark，
    // 这个返回值在多选编辑模式下实际被忽略；但需要返回 Delete 以防止系统
    // 在进入 setEditing: 时因为 None 而不显示任何编辑控件。
    return UITableViewCellEditingStyleDelete;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 编辑（多选）模式下禁用 swipe，避免与 checkmark 混用
    if (tableView.isEditing) return [UISwipeActionsConfiguration configurationWithActions:@[]];
    if (self.sections.count == 0) return nil;
    NSDictionary *group = [self _ruleGroupForTableSection:indexPath.section];
    if (!group) return nil;
    NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)rules.count) return nil;
    FLEXingRule *rule = rules[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;

    UIContextualAction *deleteAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        [self deleteRule:rule];
        completionHandler(YES);
    }];

    UIContextualAction *pinAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:(rule.pinned ? @"取消置顶" : @"置顶")
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
        FLEXingRule *current = [store localRuleWithUUID:rule.ruleUUID] ?: rule;
        current.pinned = !current.pinned;
        [store saveLocalRule:current error:nil];
        completionHandler(YES);
        // 置顶会改变行排序：先让左滑收起，再整表重排，否则 reloadData 在滑动态
        // 会打断收尾，行停在原位置，只有手动刷新才看到置顶。
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf reloadRulesFromStorePreservingScroll:YES];
        });
    }];
    pinAction.backgroundColor = UIColor.systemOrangeColor;

    UIContextualAction *copyAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:@"副本"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        [self duplicateRule:rule];
        completionHandler(YES);
    }];
    copyAction.backgroundColor = UIColor.systemBlueColor;

    return [UISwipeActionsConfiguration configurationWithActions:@[deleteAction, pinAction, copyAction]];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
                                        point:(CGPoint)point {
    if (self.sections.count == 0) return nil;
    NSDictionary *group = [self _ruleGroupForTableSection:indexPath.section];
    if (!group) return nil;
    NSArray<FLEXingRule *> *rules = group[FLEXingRulesKey];
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)rules.count) return nil;
    FLEXingRule *rule = rules[(NSUInteger)indexPath.row];

    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
                                                   previewProvider:nil
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggestedActions) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        UIAction *toggle = [UIAction
            actionWithTitle:(rule.enabled ? @"禁用规则" : @"启用规则")
                      image:[UIImage systemImageNamed:(rule.enabled ? @"pause.circle" : @"play.circle")]
                 identifier:nil
                    handler:^(UIAction *action) {
            [strongSelf setRule:rule enabled:!rule.enabled];
        }];
        UIAction *duplicate = [UIAction
            actionWithTitle:@"创建副本"
                      image:[UIImage systemImageNamed:@"doc.on.doc"]
                 identifier:nil
                    handler:^(UIAction *action) {
            [strongSelf duplicateRule:rule];
        }];
        UIAction *copyJSON = [UIAction
            actionWithTitle:@"复制规则 JSON"
                      image:[UIImage systemImageNamed:@"doc.on.clipboard"]
                 identifier:nil
                    handler:^(UIAction *action) {
            [strongSelf copyRuleJSONToPasteboard:rule];
        }];
        UIAction *remove = [UIAction
            actionWithTitle:@"删除规则"
                      image:[UIImage systemImageNamed:@"trash"]
                 identifier:nil
                    handler:^(UIAction *action) {
            [strongSelf deleteRule:rule];
        }];
        remove.attributes = UIMenuElementAttributesDestructive;

        NSMutableArray<UIMenuElement *> *children = [NSMutableArray arrayWithObjects:toggle, duplicate, copyJSON, remove, nil];
        if (rule.layer == FLEXingRuleLayerL2) {
            NSString *hideTitle = rule.action == FLEXingRuleActionHidden ? @"✓ 改为隐藏" : @"改为隐藏";
            NSString *alphaTitle = rule.action == FLEXingRuleActionAlphaZero ? @"✓ 改为透明" : @"改为透明";
            NSString *interactionTitle = rule.action == FLEXingRuleActionDisableInteraction ? @"✓ 禁用交互" : @"禁用交互";

            UIAction *hide = [UIAction actionWithTitle:hideTitle
                                                 image:[UIImage systemImageNamed:@"eye.slash"]
                                            identifier:nil
                                               handler:^(UIAction *action) {
                [strongSelf setRule:rule action:FLEXingRuleActionHidden];
            }];
            UIAction *alpha = [UIAction actionWithTitle:alphaTitle
                                                  image:[UIImage systemImageNamed:@"circle.lefthalf.filled"]
                                             identifier:nil
                                                handler:^(UIAction *action) {
                [strongSelf setRule:rule action:FLEXingRuleActionAlphaZero];
            }];
            UIAction *interaction = [UIAction actionWithTitle:interactionTitle
                                                        image:[UIImage systemImageNamed:@"hand.raised.slash"]
                                                   identifier:nil
                                                      handler:^(UIAction *action) {
                [strongSelf setRule:rule action:FLEXingRuleActionDisableInteraction];
            }];
            UIMenu *quick = [UIMenu menuWithTitle:@"快速修改元素"
                                         children:@[hide, alpha, interaction]];
            [children insertObject:quick atIndex:1];
        }
        return [UIMenu menuWithTitle:@"" children:children];
    }];
}

- (void)setRule:(FLEXingRule *)rule action:(FLEXingRuleAction)action {
    if (!rule || rule.ruleUUID.length == 0) return;
    // 列表里的对象可能来自 store 重载前的旧快照：改到 store 里的最新对象上再落盘，
    // 避免整条回写把这条的启停等字段改回旧值。
    FLEXingRule *current = [[FLEXingRuleStore sharedStore] localRuleWithUUID:rule.ruleUUID];
    if (!current || current.action == action) return;
    current.action = action;
    [[FLEXingRuleStore sharedStore] saveLocalRule:current error:nil];
    [self reloadRules];
}

@end
