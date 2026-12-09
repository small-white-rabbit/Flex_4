//
//  FLEXingElementScorer.h
//  FlexPatch — 候选元素评分器
//
//  对候选视图做五维打分（文本 / 类型 / 面积遮挡 / 交互 / 历史），
//  返回降序排列的建议列表。纯运行时分析，不修改视图，不创建规则。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class FLEXingNavigationObservationSession;

/// dimensionScores 的固定 key（供 UI 展示与调参对齐）。
/// 前 5 个为历史遗留五维 key，保留原算法与取值，UI 仍可直接读取；
/// FLEXingAdEvidenceModel.h 另登记 8 个新 key，共同构成 13 个加权维度。
extern NSString * const FLEXingElementScoreDimensionText;
extern NSString * const FLEXingElementScoreDimensionClass;
extern NSString * const FLEXingElementScoreDimensionArea;
extern NSString * const FLEXingElementScoreDimensionInteraction;
extern NSString * const FLEXingElementScoreDimensionHistory;

@interface FLEXingElementScore : NSObject
@property (nonatomic, weak, readonly, nullable) UIView *view;
/// 14 维组权重合成后的总分（§4.1），0~100；下游阈值见
/// FLEXingAdEvidenceModel.h 的 FLEXingAdScoreThreshold*。
@property (nonatomic, readonly) CGFloat totalScore;
/// 旧五维 key，算法与取值保持不变，供既有 UI 兼容读取。
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSNumber *> *dimensionScores;
/// 13 个加权维度的新模型取值（0~1，中性 0.5），未采集的行为维度缺省。
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSNumber *> *multiDimensionScores;
/// 组权重再分配 / 乘数修正 / 硬闸门的说明文案。
@property (nonatomic, copy, readonly) NSArray<NSString *> *multiDimensionReasons;
/// 本次评分是否采集到 D7/D8/D9 任一行为证据。
@property (nonatomic, readonly) BOOL behaviorEvidenceCollected;
@property (nonatomic, copy, readonly) NSArray<NSString *> *reasons;
@property (nonatomic, readonly) BOOL isProtected;
/// UIControl 的只读 target/action 证据摘要；不会触发任何 action。
@property (nonatomic, copy, readonly) NSString *interactionSummary;
@end

@interface FLEXingElementScorer : NSObject

+ (instancetype)sharedScorer;

/// 对单个视图打分。view 为 nil 时返回总分 0 的空白结果。
- (FLEXingElementScore *)scoreView:(nullable UIView *)view;
/// 带深度扫描观察窗的评分：接通 D7 页面切换反应 / D8 生命周期时序 /
/// D9 跨页面复现。session 为 nil 或未覆盖 ≥2 个宿主页面时，行为维度记「未采集」，
/// 由 §4.3 把 0.30 组权重按比例重分配，绝不把「没切页面」当成负面证据。
- (FLEXingElementScore *)scoreView:(nullable UIView *)view
                  behaviorSession:(nullable FLEXingNavigationObservationSession *)session;

/// 对 root 的子树（不含 root 自身）批量打分并按分数降序排列。
/// 收集规则与 FLEXingRuleBridge 的深度优先遍历一致：最多 maxDepth 层、
/// 最多 maxCount 个候选，跳过 FLEX / FLEXing / FlexPatch 自身的视图。
- (NSArray<FLEXingElementScore *> *)rankCandidatesUnderView:(nullable UIView *)root
                                                    maxDepth:(NSInteger)maxDepth
                                                    maxCount:(NSInteger)maxCount;

/// 与 draftL2RuleFromView 完全一致的去重键（含祖先签名与同类序号），
/// 供元素地图 / 规则联动判断「已添加」。
- (NSString *)deduplicationKeyForView:(nullable UIView *)view bundleID:(NSString *)bundleID;

/// 批量评分，复用同一份规则快照；返回顺序与入参一致，不做排序。
- (NSArray<FLEXingElementScore *> *)scoreViews:(NSArray<UIView *> *)views;
/// 批量评分（带行为观察窗），返回顺序与入参一致。
- (NSArray<FLEXingElementScore *> *)scoreViews:(NSArray<UIView *> *)views
                              behaviorSession:(nullable FLEXingNavigationObservationSession *)session;
/// 子树批量排名（带行为观察窗）。
- (NSArray<FLEXingElementScore *> *)rankCandidatesUnderView:(nullable UIView *)root
                                                   maxDepth:(NSInteger)maxDepth
                                                   maxCount:(NSInteger)maxCount
                                           behaviorSession:(nullable FLEXingNavigationObservationSession *)session;

@end

NS_ASSUME_NONNULL_END
