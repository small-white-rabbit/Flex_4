//
//  FLEXingOcclusionAnalyzer.h
//  FlexPatch — 父链占位分析器
//
//  选中元素后，沿 superview 链逐层判断"这一层的空间是由谁撑开的"，
//  给出除隐藏目标本身外，还需要在哪一层回收约束 / frame 的建议。
//  纯运行时分析，不修改任何视图状态。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 分析建议，独立于 FLEXingRuleAction（后者没有「无需处理」值）。
typedef NS_ENUM(NSInteger, FLEXingOcclusionRecommendation) {
    FLEXingOcclusionRecommendationNone = 0,           // 无需处理
    FLEXingOcclusionRecommendationHidden,             // 建议隐藏本层（目标视图）
    FLEXingOcclusionRecommendationReclaimConstraints, // 建议回收本层宽高约束
    FLEXingOcclusionRecommendationReclaimFrame,       // 建议回收本层 frame
    FLEXingOcclusionRecommendationManualConfirm,      // 本层有可见内容，需用户确认
};

typedef NS_ENUM(NSInteger, FLEXingOcclusionRole) {
    FLEXingOcclusionRoleTarget = 0,
    FLEXingOcclusionRolePureWrapper,
    FLEXingOcclusionRoleStackArrangedChild,
    FLEXingOcclusionRoleVisibleContentCarrier,
    FLEXingOcclusionRoleSharedContainerStop,
    FLEXingOcclusionRoleConstraintShared,
    FLEXingOcclusionRoleUnknown,
};

@interface FLEXingOcclusionNode : NSObject
@property (nonatomic, weak, readonly, nullable) UIView *view;
@property (nonatomic, readonly) NSInteger depth;   // 0 = 目标视图自身
@property (nonatomic, readonly) FLEXingOcclusionRole role;
@property (nonatomic, readonly) FLEXingOcclusionRecommendation recommendation;
/// 仅收录 identifier 非空的约束（引擎无法按 index 定位匿名约束）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *constraintIdentifiersToReclaim;
/// 该层待回收的约束是否全部可归档恢复（存在匿名约束时为 NO）。
@property (nonatomic, readonly) BOOL constraintsRecoverable;
@property (nonatomic, copy, readonly) NSString *reasonText;
@end

@interface FLEXingSiblingRelation : NSObject
@property (nonatomic, weak, readonly, nullable) UIView *parentView;
@property (nonatomic, readonly) NSInteger siblingCount;            // 父容器全部子视图数
@property (nonatomic, readonly) NSInteger sameClassSiblingCount;   // 与目标同类的数量（含目标自己）
@property (nonatomic, readonly) NSInteger indexAmongSameClass;     // 目标在同类兄弟中的序号（从 0 开始）
/// 父级里还有同类兄弟：按 className 隐藏会把它们一起隐藏。
@property (nonatomic, readonly) BOOL sameClassHideAffectsSiblings;
@property (nonatomic, readonly) BOOL parentIsStackView;
@property (nonatomic, copy, readonly) NSString *summaryText;
@end

@interface FLEXingOcclusionAnalyzer : NSObject

+ (instancetype)sharedAnalyzer;

/// 从 view 本身开始向上遍历父链，直到 SharedContainerStop / VisibleContentCarrier
/// 或到达 maxDepth。返回数组按 depth 升序，index 0 一定是目标视图。
/// view 为 nil 时返回空数组。
- (NSArray<FLEXingOcclusionNode *> *)analyzeChainForView:(nullable UIView *)view
                                                 maxDepth:(NSInteger)maxDepth;

/// 分析目标视图与同级兄弟的关联性：是否与其它兄弟同类名、能否按序号精确命中。
- (FLEXingSiblingRelation *)analyzeSiblingsForView:(nullable UIView *)view;

@end

NS_ASSUME_NONNULL_END
