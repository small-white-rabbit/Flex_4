//
//  FLEXingRuleModel.h
//  FlexPatch — 规则数据模型
//
//  三层动作词表：
//    L1 方法层（Flex3 式 MSHookMessageEx）
//    L2 视图层（hidden / alpha / removeFromSuperview 等）
//    L3 占位回收层（约束归零 / frame 归零 / 行高代理）
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// ─── 枚举 ──────────────────────────────────────────────────────────────────

typedef NS_ENUM(NSInteger, FLEXingRuleLayer) {
    FLEXingRuleLayerL1 = 1,   // 方法层
    FLEXingRuleLayerL2 = 2,   // 视图层
    FLEXingRuleLayerL3 = 3,   // 占位回收层
};

// L1 动作
typedef NS_ENUM(NSInteger, FLEXingRuleAction) {
    // L1
    FLEXingRuleActionReturnValue = 0,       // 覆盖返回值，不调用原实现
    FLEXingRuleActionSkip,                  // 完全跳过原实现
    FLEXingRuleActionSetArgument,           // 修改指定参数后调用原实现
    FLEXingRuleActionCallOrigThenOverride,  // 调用原实现后覆盖返回值
    // L2
    FLEXingRuleActionHidden,                // hidden = YES + 回收占位（去掉广告留下的空白）
    FLEXingRuleActionAlphaZero,             // alpha = 0 + 禁用交互
    FLEXingRuleActionDisableInteraction,    // 仅禁用交互
    FLEXingRuleActionRemoveFromSuperview,   // 从视图树移除（不可恢复）
    FLEXingRuleActionFinishCountdown,       // 倒计时归零
    FLEXingRuleActionActivateControl,       // 触发唯一原生跳过控件
    // L3
    FLEXingRuleActionReclaimConstraints,    // 约束归零 + layoutIfNeeded
    FLEXingRuleActionReclaimFrame,          // frame 归零 + layoutIfNeeded
    FLEXingRuleActionReclaimRowHeight,      // 列表行高代理返回 0
    // L1（数据层）
    FLEXingRuleActionFilterAdItems,         // 过滤数组里的广告条目（按 isAd 等字段）
    // L1（扩展）
    FLEXingRuleActionAutoCleanAdSubviews,   // 布局后清扫广告子视图（hook layoutSubviews/didMoveToSuperview）
    FLEXingRuleActionPersistentHidden,      // 持久隐藏（类级 layoutSubviews 钩子，抗复用）
    FLEXingRuleActionBlockAdHosts,          // 网络层按域名拦截广告请求 + H5 注入（实验性）
    // 广告优先级决策层新增（批次 1~3 分别接通，批次 0 仅新增枚举值，不改变分发行为）
    FLEXingRuleActionSkipAdInsertion,       // L1·拦截广告插入点条件跳过（F0）
    FLEXingRuleActionInvokeAdFinish,        // L1·调用原实现后触发已验证的结束/跳过 selector（S2）
    FLEXingRuleActionCollapseAdCell,        // L2·已确认广告 cell 的受控高度坍陷（F5）
    FLEXingRuleActionHideWebAd,             // L1·按 CSS 选择器隐藏 WKWebView DOM 广告（虚拟类，插件内手动创建）
};

// L1 值类型（returnValue / setArgument 时使用）
typedef NS_ENUM(NSInteger, FLEXingRuleValueType) {
    FLEXingRuleValueTypeVoid = 0,
    FLEXingRuleValueTypeObject,     // id / nil
    FLEXingRuleValueTypeBoolean,    // BOOL
    FLEXingRuleValueTypeInteger,    // int / NSInteger
    FLEXingRuleValueTypeFloating,   // float / double（阶段1拒绝结构体）
    FLEXingRuleValueTypeString,     // NSString 字面量
    FLEXingRuleValueTypeNull,       // nil / NULL
};

// 规则来源
typedef NS_ENUM(NSInteger, FLEXingRuleSource) {
    FLEXingRuleSourceLocal = 0,     // 本地手动创建，优先级最高
    FLEXingRuleSourceSubscribed,    // 来自订阅源
};

// ─── 广告优先级决策层枚举（FLEXing_AdPriority_Design.md §7.2，骨架新增） ──────
// 批次 0 仅新增类型与字段承载，不改变任何现有执行行为；真正的场景/类型判定、
// 策略执行分发在批次 1~3 陆续接通。

typedef NS_ENUM(NSInteger, FLEXingAdType) {
    FLEXingAdTypeNone = 0,
    FLEXingAdTypeLaunch,
    FLEXingAdTypeFeed,
    FLEXingAdTypeBanner,
    FLEXingAdTypeInterstitial,
    FLEXingAdTypeFloating,
    FLEXingAdTypeEmbedded,
};

typedef NS_ENUM(NSInteger, FLEXingAdScenario) {
    FLEXingAdScenarioUnknown = 0,
    FLEXingAdScenarioLaunchWindow,
    FLEXingAdScenarioFeedScroll,
    FLEXingAdScenarioAfterAction,
};

typedef NS_ENUM(NSInteger, FLEXingAdEvidenceLevel) {
    FLEXingAdEvidenceLevelWeak = 0,
    FLEXingAdEvidenceLevelMedium,
    FLEXingAdEvidenceLevelStrong,
    FLEXingAdEvidenceLevelNegative,
};

typedef NS_ENUM(NSInteger, FLEXingAdExecutionSafety) {
    FLEXingAdExecutionSafetyBlocked = 0,  // 保守默认值：未显式计算前一律视为不可执行
    FLEXingAdExecutionSafetyConditional,
    FLEXingAdExecutionSafetyPass,
};

typedef NS_ENUM(NSInteger, FLEXingAdVerificationResult) {
    FLEXingAdVerificationResultNotRun = 0,
    FLEXingAdVerificationResultPass,
    FLEXingAdVerificationResultPartial,
    FLEXingAdVerificationResultFail,
    FLEXingAdVerificationResultCrashed,
};

/// S0~S4（启动广告）、F0~F6（信息流广告）策略等级，见 §5.2 / §6.3。
typedef NS_ENUM(NSInteger, FLEXingAdStrategyRank) {
    FLEXingAdStrategyRankNone = 0,
    FLEXingAdStrategyRankS0, FLEXingAdStrategyRankS1, FLEXingAdStrategyRankS2,
    FLEXingAdStrategyRankS3, FLEXingAdStrategyRankS4,
    FLEXingAdStrategyRankF0, FLEXingAdStrategyRankF1, FLEXingAdStrategyRankF2,
    FLEXingAdStrategyRankF3, FLEXingAdStrategyRankF4, FLEXingAdStrategyRankF5,
    FLEXingAdStrategyRankF6,
};

NSString *FLEXingAdTypeDisplayName(FLEXingAdType type);
NSString *FLEXingAdScenarioDisplayName(FLEXingAdScenario scenario);
NSString *FLEXingAdExecutionSafetyDisplayName(FLEXingAdExecutionSafety safety);
NSString *FLEXingAdVerificationResultDisplayName(FLEXingAdVerificationResult result);
/// 短名，例如 "S0" "F3"；FLEXingAdStrategyRankNone 返回 "—"。
NSString *FLEXingAdStrategyRankShortName(FLEXingAdStrategyRank rank);

// ─── 用途分类（仅用于 UI 展示与筛选，不参与持久化）─────────────────────────
// 用户先看到“这条规则想做什么”，L1/L2/L3 技术层级退到辅助信息。

@class FLEXingRule;

typedef NS_ENUM(NSInteger, FLEXingRuleCategory) {
    FLEXingRuleCategoryMethod = 0,  // 方法层：跳过 / 改返回值 / 改参数
    FLEXingRuleCategoryElement,     // 视图元素：隐藏 / 透明 / 禁用交互 / 移除
    FLEXingRuleCategoryLayout,      // 布局回收：约束 / frame / 行高归零
    FLEXingRuleCategoryLaunch,      // 启动相关：倒计时 / 跳过控件
};

FLEXingRuleCategory FLEXingRuleCategoryForAction(FLEXingRuleAction action);
/// 在给定规则数组中查找同一 UUID 或同一目标（bundle + 去重键）的位置，未找到返回 -1。
NSInteger FLEXingIndexOfMatchingRule(FLEXingRule *rule, NSArray<FLEXingRule *> *rules);
/// 面向用户展示的动作名称，例如「隐藏元素」「跳过方法」
NSString *FLEXingRuleActionDisplayName(FLEXingRuleAction action);
/// 技术层级短名（L1 / L2 / L3），仅作辅助信息
NSString *FLEXingRuleLayerShortName(FLEXingRuleLayer layer);

/// 从 Objective-C typeEncoding 推断值类型；空编码返回 Void。
FLEXingRuleValueType FLEXingRuleValueTypeForTypeEncoding(NSString * _Nullable encoding);
/// 值类型展示名，例如「BOOL」「整数」「字符串」。
NSString *FLEXingRuleValueTypeDisplayName(FLEXingRuleValueType type);
/// 值类型英文短名（列表前缀用）：void / id / BOOL / int / double / NSString / nil。
NSString *FLEXingRuleValueTypeShortName(FLEXingRuleValueType type);
/// 该类型的默认字面量：BOOL → YES，整数/小数 → 0，对象 → nil，字符串 → 空串。
NSString *FLEXingRuleDefaultValueForValueType(FLEXingRuleValueType type);
/// 可枚举取值（BOOL → YES/NO，Null → nil）；其他类型返回空数组，表示需要文本输入。
NSArray<NSString *> *FLEXingRulePresetValuesForValueType(FLEXingRuleValueType type);


// ─── L3 回收目标记录 ────────────────────────────────────────────────────────

@interface FLEXingReclaimTarget : NSObject <NSSecureCoding>
/// 约束标识（如 NSLayoutConstraint 的 identifier 或 index 偏移）
@property (nonatomic, copy, nullable) NSString *constraintIdentifier;
/// 原始 constant 值（约束归零时归档）
@property (nonatomic) CGFloat originalConstant;
/// 原始 frame（frame 归零时归档）
@property (nonatomic) CGRect originalFrame;
/// 是否已归档（防止重复归档）
@property (nonatomic) BOOL archived;
+ (instancetype)targetWithConstraintIdentifier:(nullable NSString *)identifier originalConstant:(CGFloat)constant;
+ (instancetype)targetWithOriginalFrame:(CGRect)frame;
- (NSDictionary *)toDictionary;
+ (nullable instancetype)fromDictionary:(NSDictionary *)dict;
@end

// ─── 主规则模型 ─────────────────────────────────────────────────────────────

@interface FLEXingRule : NSObject <NSCopying>

// 标识
@property (nonatomic, copy) NSString *ruleUUID;
@property (nonatomic) NSInteger schemaVersion;
@property (nonatomic, copy, nullable) NSString *name;    // 中文显示名
@property (nonatomic, copy, nullable) NSString *note;    // 用户备注

// 范围
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy, nullable) NSString *appVersionCreated;
@property (nonatomic) BOOL needsVersionReview;
@property (nonatomic) BOOL enabled;

// 分层
@property (nonatomic) FLEXingRuleLayer layer;

// L1 定位
@property (nonatomic, copy, nullable) NSString *className;
@property (nonatomic, copy, nullable) NSString *selector;
@property (nonatomic) BOOL isClassMethod;
@property (nonatomic, copy, nullable) NSString *typeEncoding;
@property (nonatomic) BOOL abiValidated;

// L2 视图定位（结构特征，仅生成期与诊断使用）
@property (nonatomic, copy, nullable) NSString *ancestorSignature;
@property (nonatomic, copy, nullable) NSString *windowClass;
@property (nonatomic) NSInteger sameClassIndex;
/// YES：精确规则额外按「父视图中同类兄弟的序号」匹配。
/// 用于父容器里存在多个同名并列元素（如 A/B/C/D 类名一致）时，只命中当前那一个。
@property (nonatomic) BOOL siblingIndexTargeting;
/// YES：只作用于与创建时相同的容器链（选中元素生成的规则）；
/// NO：按 className 作用于全部同类视图（手填类名 / 旧规则）。
@property (nonatomic) BOOL preciseTargeting;

// 动作
@property (nonatomic) FLEXingRuleAction action;
@property (nonatomic) FLEXingRuleValueType valueType;
@property (nonatomic, copy, nullable) NSString *value;   // 字面量
@property (nonatomic) NSInteger argumentIndex;           // setArgument 专用
/// FilterAdItems 专用：用于识别广告条目的 KVC 键（逗号分隔，支持 a.b 路径）。
/// 默认 "isAd,isAdvertisement,isAdv,isAdvertising,adType,adFlag,adInfo"。
/// AutoCleanAdSubviews 复用它作为"额外类名关键词"；BlockAdHosts 复用它作为域名关键词；
/// HideWebAd 复用它作为 WKWebView DOM 广告的精确 CSS 选择器（逗号分隔）。
@property (nonatomic, copy, nullable) NSString *adFilterKeys;
/// 条件拦截（Flex3 做不到的带判断 Hook）：对 self（取不到时回退第 1 个对象参数）
/// 做 KVC 取值，满足条件才执行动作，否则调用原实现。
/// 例：conditionKeyPath = "isAd"，conditionValue 留空 → isAd 为真时才拦截。
@property (nonatomic, copy, nullable) NSString *conditionKeyPath;
/// 条件期望值（字符串比较，支持 yes/no/true/false）；留空表示"仅要求为真"。
@property (nonatomic, copy, nullable) NSString *conditionValue;
@property (nonatomic, strong, nullable) NSArray<FLEXingReclaimTarget *> *reclaimTargets; // L3

// 生效控制
@property (nonatomic, copy) NSString *installPhase;      // "constructor" / "onClassLoad" / "onViewAppear"
@property (nonatomic, copy) NSString *scope;             // "persistent" / "oncePerInstance" / "launchOnly"
@property (nonatomic) BOOL singleHookOwner;
@property (nonatomic) BOOL recoverable;

// 来源
@property (nonatomic) FLEXingRuleSource source;
@property (nonatomic, copy, nullable) NSString *subscriptionUUID; // 若来自订阅源

// ─── 广告优先级决策层扩展字段（§7.2，骨架新增，schemaVersion 保持 1）────
// 全部为可选字段，旧规则反序列化时均有安全缺省值；批次 0 只负责承载与展示，
// 不在 FLEXingUnitEngine / FLEXingViewEngine 中新增任何读取或分发逻辑。
@property (nonatomic) FLEXingAdType adType;                         // 默认 None
@property (nonatomic) FLEXingAdStrategyRank strategyRank;           // 默认 None（0）
@property (nonatomic) NSInteger detectionConfidence;                // 0~100，默认 0
@property (nonatomic) FLEXingAdExecutionSafety executionSafety;     // 默认 Blocked（保守）
/// 成对规则（数量规则 ↔ 行高规则，F1/F3 ↔ F4）；任一卸载需同步卸载另一条。
@property (nonatomic, copy, nullable) NSString *pairedRuleUUID;
/// 验证失败后应当降级到的目标规则 UUID（降级链落地后使用）。
@property (nonatomic, copy, nullable) NSString *fallbackRuleUUID;
@property (nonatomic) FLEXingAdVerificationResult verificationResult; // 默认 NotRun
/// 关联的案例库记录 ID（FLEXingAdCaseStore）。
@property (nonatomic, copy, nullable) NSString *caseID;

// 运行时诊断（不持久化，内存态）
@property (nonatomic, copy, nullable) NSString *installStatus; // "installed" / "classNotFound" / "signatureMismatch" / "unsupportedSignature" / "needsReboot" / "unvalidated"
@property (nonatomic) NSInteger hitCount;
/// 最近命中时间（跨进程统计回填；0 表示本次运行还没命中/未上报）
@property (nonatomic) NSTimeInterval lastHitTime;
/// 置顶：确认有效后固定在列表最前面，防止误删；会随规则持久化。
@property (nonatomic) BOOL pinned;

// ─── 工厂方法 ───────────────────────────────────────────────────────────────

+ (instancetype)newLocalRuleForBundle:(NSString *)bundleID;
+ (nullable instancetype)fromDictionary:(NSDictionary *)dict;
- (NSDictionary *)toDictionary;

// ─── 去重键 ─────────────────────────────────────────────────────────────────

/// 合并去重键：className.selector@layer（L1）或 className@layer（L2/L3）；
/// 精确作用域的 L2 规则额外带祖先链，避免覆盖同类的类级规则。
- (NSString *)deduplicationKey;

// ─── 验证 ───────────────────────────────────────────────────────────────────

/// 返回 nil 表示可安装，否则返回拒绝原因中文描述
- (nullable NSString *)validationError;

@end

// ─── Schema 版本常量 ─────────────────────────────────────────────────────────

extern const NSInteger FLEXingRuleCurrentSchemaVersion;
extern NSString * const FLEXingRuleInstallPhaseConstructor;
extern NSString * const FLEXingRuleInstallPhaseOnClassLoad;
extern NSString * const FLEXingRuleInstallPhaseOnViewAppear;
extern NSString * const FLEXingRuleScopePersistent;
extern NSString * const FLEXingRuleScopeOncePerInstance;
extern NSString * const FLEXingRuleScopeLaunchOnly;

FOUNDATION_EXPORT NSString *FLEXingRuleInstallStatusDisplayText(NSString * _Nullable status, BOOL enabled);

NS_ASSUME_NONNULL_END
