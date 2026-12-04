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

/// dimensionScores 的固定 key（供 UI 展示与调参对齐）。
extern NSString * const FLEXingElementScoreDimensionText;
extern NSString * const FLEXingElementScoreDimensionClass;
extern NSString * const FLEXingElementScoreDimensionArea;
extern NSString * const FLEXingElementScoreDimensionInteraction;
extern NSString * const FLEXingElementScoreDimensionHistory;

@interface FLEXingElementScore : NSObject
@property (nonatomic, weak, readonly, nullable) UIView *view;
@property (nonatomic, readonly) CGFloat totalScore;   // 0~100
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSNumber *> *dimensionScores;
@property (nonatomic, copy, readonly) NSArray<NSString *> *reasons;
@property (nonatomic, readonly) BOOL isProtected;
@end

@interface FLEXingElementScorer : NSObject

+ (instancetype)sharedScorer;

/// 对单个视图打分。view 为 nil 时返回总分 0 的空白结果。
- (FLEXingElementScore *)scoreView:(nullable UIView *)view;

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

@end

NS_ASSUME_NONNULL_END
