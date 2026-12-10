//
//  FLEXingSmartReport.h
//  FlexPatch — 智能识别中心的数据模型与规则联动查询
//
//  统一入口需要一份「识别报告」：
//    · 当前元素评分与兄弟关系
//    · 父链 → 当前 → 子树关键点的元素地图
//    · 方法候选
//    · 广告 SDK 真实集成情况
//    · 当前 App 已有规则的快照（用于「已添加」标识）
//
//  纯运行时读取，不修改任何视图或规则。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"

@class FLEXingElementScore;
@class FLEXingSiblingRelation;
@class FLEXingMethodCandidate;
@class FLEXingAdControlSuggestion;
@class FLEXingAdControlChainCandidate;
@class FLEXingNavigationObservationSession;

NS_ASSUME_NONNULL_BEGIN

// ─── 广告 SDK 集成度 ─────────────────────────────────────────────────────────

typedef NS_ENUM(NSInteger, FLEXingSDKConfidence) {
    FLEXingSDKConfidenceNone = 0,   // 未检测到
    FLEXingSDKConfidenceWeak,       // 仅命中 1 个类
    FLEXingSDKConfidenceMedium,     // 命中 ≥2 个类，但无框架镜像
    FLEXingSDKConfidenceStrong,     // 框架镜像 + ≥2 个类
};

/// 一个广告 SDK 在当前进程内的真实存在情况。
@interface FLEXingSDKPresence : NSObject

@property (nonatomic, copy) NSString *sdkKey;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic) FLEXingSDKConfidence confidence;
/// 运行时命中的类名（最多 40 个，避免 UI 过大）。
@property (nonatomic, copy) NSArray<NSString *> *matchedClasses;
@property (nonatomic) NSInteger classCount;
/// 命中的镜像路径（内嵌 Framework / 主程序）。
@property (nonatomic, copy) NSArray<NSString *> *frameworkPaths;
@property (nonatomic) BOOL isIntegrated;

- (NSString *)confidenceText;

@end

// ─── 元素地图节点 ────────────────────────────────────────────────────────────

typedef NS_ENUM(NSInteger, FLEXingElementMapRelation) {
    FLEXingElementMapRelationAncestor = 0,
    FLEXingElementMapRelationSelf,
    FLEXingElementMapRelationDescendant,
};

@interface FLEXingElementMapNode : NSObject

@property (nonatomic, weak, nullable) UIView *view;
@property (nonatomic) FLEXingElementMapRelation relation;
/// 相对当前元素：父链为负、当前为 0、子树为正。
@property (nonatomic) NSInteger depth;
@property (nonatomic) CGFloat score;
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *dimensionScores;
/// 新 13 维评分明细（0~1）；与旧五维兼容字段分开保存。
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *multiDimensionScores;
@property (nonatomic, copy) NSArray<NSString *> *multiDimensionReasons;
@property (nonatomic, copy) NSString *interactionSummary;
@property (nonatomic, copy) NSString *roleText;
@property (nonatomic, copy) NSString *recommendationText;
@property (nonatomic, copy) NSArray<NSString *> *reasons;
@property (nonatomic) BOOL protectedElement;

/// 规则联动
@property (nonatomic) BOOL hasRule;
@property (nonatomic, copy, nullable) NSString *ruleUUID;
@property (nonatomic, copy, nullable) NSString *ruleActionText;
@property (nonatomic) BOOL ruleEnabled;

@property (nonatomic) BOOL isKeyPoint;
@property (nonatomic, copy, nullable) NSString *sdkName;
@property (nonatomic, copy) NSArray<FLEXingElementMapNode *> *children;

- (NSString *)classNameText;

@end

// ─── 识别报告 ────────────────────────────────────────────────────────────────

@interface FLEXingSmartReport : NSObject

@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, weak, nullable) UIView *targetView;
@property (nonatomic, strong, nullable) FLEXingElementScore *selfScore;
@property (nonatomic, strong, nullable) FLEXingSiblingRelation *siblingRelation;
/// root → target（含当前元素）。
@property (nonatomic, copy) NSArray<FLEXingElementMapNode *> *ancestorNodes;
@property (nonatomic, strong, nullable) FLEXingElementMapNode *targetNode;
/// 当前元素的直接子树树根（已按分数排序）。
@property (nonatomic, copy) NSArray<FLEXingElementMapNode *> *descendantRoots;
@property (nonatomic, copy) NSArray<FLEXingMethodCandidate *> *methodCandidates;
@property (nonatomic, copy) NSArray<FLEXingSDKPresence *> *sdkPresences;
/// 去重键 → 规则快照。
@property (nonatomic, copy) NSDictionary<NSString *, FLEXingRule *> *rulesByKey;
@property (nonatomic, copy) NSArray<NSString *> *warnings;
@property (nonatomic, strong) NSDate *createdAt;

// ─── 批次 1 新增：信息流列表架构判定（§6.1 / §6.3 F0）───────────────────
// 纯展示字段，不参与持久化，不触发任何规则生成。
@property (nonatomic, copy) NSString *containerTypeText;
@property (nonatomic, copy) NSArray<FLEXingAdControlSuggestion *> *insertionCandidates;
@property (nonatomic, copy) NSString *cellToModelLinkText;

// ─── 批次 2 新增：启动广告控制对象 + 结束/跳过 selector 候选（§5.1 L-R2/L-R3）───
// 同样纯展示字段，不参与持久化，不触发任何规则生成。
@property (nonatomic, copy, nullable) NSString *launchControlObjectClassName;
@property (nonatomic, copy) NSArray<FLEXingMethodCandidate *> *launchFinishCandidates;
/// UIControl → target → action 的只读控制链候选；只用于定位，不执行 action。
@property (nonatomic, copy) NSArray<FLEXingAdControlChainCandidate *> *controlChainCandidates;

// ─── 2026-12 审查：列表 / 数据证据与五问结论（纯展示，不参与持久化，不生成规则）───
/// 当前元素所在列表：listClass / kind / dataSourceClass / delegateClass / hostViewController /
/// cellClass / section / row / rowsInSection / totalRows / observation（列表运行时观察摘要，可能为空）。
/// 当前元素不在任何 UITableView / UICollectionView 里时为 nil。
@property (nonatomic, copy, nullable) NSDictionary<NSString *, id> *listContext;
/// 宿主 Cell 的 strong / copy 属性此刻持有的数据模型（FLEXingDataFlowModelBindingsForCell）。
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *modelBindings;
/// 数据出口里与绑定模型相关的观察记录（指针命中 / 同类对象进入出口的事件）。
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *dataOutletMatches;
/// 五问结论：每项 @{ id, question, verdict, level(0~3), detail }。
/// isAdObject / isAdDataModel / isInsertionPoint / isDisplayLocation / actionRisk；
/// level 对前四问表示「是」的把握，对 actionRisk 表示风险高低。
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *evidenceVerdicts;
/// 广告行相邻、必须保留的正常行（仅当前可见的相邻 Cell）。
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *protectedNeighbors;
/// 动作风险提醒（例如「列表 Cell 不要用 Hidden / PersistentHidden」）。
@property (nonatomic, copy) NSArray<NSString *> *actionRiskNotes;

/// 关键点数量（父链 + 当前 + 子树中 isKeyPoint 的节点）。
- (NSUInteger)keyPointCount;

@end

/// 报告构建器：必须在主线程调用（内部读取 UIKit 视图树与宿主对象），不做 UI 展示。
@interface FLEXingSmartReportBuilder : NSObject

+ (FLEXingSmartReport *)buildReportForView:(UIView *)view bundleID:(NSString *)bundleID;
+ (FLEXingSmartReport *)buildReportForView:(UIView *)view
                                  bundleID:(NSString *)bundleID
                           behaviorSession:(nullable FLEXingNavigationObservationSession *)session;

@end

// ─── 规则联动查询 ────────────────────────────────────────────────────────────

/// 统一读取一次本地规则，按 deduplicationKey 建索引，供各识别分区复用。
@interface FLEXingRuleLookup : NSObject

+ (NSDictionary<NSString *, FLEXingRule *> *)rulesByDeduplicationKeyForBundle:(NSString *)bundleID;

+ (nullable FLEXingRule *)ruleForClass:(NSString *)className
                              selector:(NSString *)selector
                         isClassMethod:(BOOL)isClassMethod
                              bundleID:(NSString *)bundleID;

+ (nullable FLEXingRule *)ruleForView:(UIView *)view bundleID:(NSString *)bundleID;

/// 与该视图相关的规则：精确 L2 去重键 + 同类的 L3 回收规则。
+ (NSArray<FLEXingRule *> *)rulesMatchingView:(UIView *)view bundleID:(NSString *)bundleID;

@end

NS_ASSUME_NONNULL_END
