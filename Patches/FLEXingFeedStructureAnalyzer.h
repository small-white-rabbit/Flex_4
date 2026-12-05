//
//  FLEXingFeedStructureAnalyzer.h
//  FlexPatch — 信息流列表架构判定（批次 1）
//
//  职责（FLEXing_AdPriority_Design.md §6.1 / §7.1）：
//    · 判定当前视图所在列表的架构类型（UITableView / UICollectionView /
//      疑似 Section Controller / UIScrollView 自定义子视图 / 未识别）；
//    · 收集该列表 dataSource / delegate 类，交给
//      FLEXingAdControlHeuristics insertionSuggestionsForClass: 产出插入点候选；
//    · 给出 Cell↔Model 关联的最佳努力文字说明（非精确绑定 API，仅供人工核对，
//      明确标注"取不到≠不存在"）。
//
//  纯运行时读取，不修改任何视图属性，不创建规则。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingAdControlHeuristics.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FLEXingFeedContainerType) {
    FLEXingFeedContainerTypeUnknown = 0,
    FLEXingFeedContainerTypeTableView,
    FLEXingFeedContainerTypeCollectionView,
    /// IGListKit 等 Section Controller 架构的弱证据判定，仅类名命中若干关键词，
    /// 不是精确的运行时绑定判断——按设计文档 §6.1，判定失败时所有结构性策略
    /// （F0~F4）一律标 Blocked，只允许 F6 视图层兜底。
    FLEXingFeedContainerTypeSuspectedSectionController,
    FLEXingFeedContainerTypeCustomScrollView,
};

NSString *FLEXingFeedContainerTypeDisplayName(FLEXingFeedContainerType type);

@interface FLEXingFeedStructureAnalyzer : NSObject

/// 从 view 沿 superview 链向上查找最近的列表容器（UITableView /
/// UICollectionView / UIScrollView），判定架构类型。找不到任何列表容器时返回
/// Unknown——不猜测，由调用方决定如何展示与限制。
+ (FLEXingFeedContainerType)containerTypeForView:(nullable UIView *)view;

/// 对应的宿主列表容器视图；未找到返回 nil。
+ (nullable UIView *)containerViewForView:(nullable UIView *)view;

/// 插入点候选：收集宿主列表的 dataSource / delegate / 宿主 VC 类，汇总
/// FLEXingAdControlHeuristics insertionSuggestionsForClass: 的结果，按权威度降序。
+ (NSArray<FLEXingAdControlSuggestion *> *)insertionCandidatesForView:(nullable UIView *)view
                                                               maxCount:(NSUInteger)maxCount;

/// Cell↔Model 关联的最佳努力文字说明（非精确绑定，供人工核对）。
+ (NSString *)cellToModelLinkDescriptionForView:(nullable UIView *)view;

@end

NS_ASSUME_NONNULL_END
