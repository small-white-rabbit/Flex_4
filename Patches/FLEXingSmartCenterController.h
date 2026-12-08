//
//  FLEXingSmartCenterController.h
//  FlexPatch — 统一「智能识别中心」
//
//  一个入口汇总：概览 / 元素地图 / 方法候选 / 全局类 / SDK 预设。
//  涉及 UIKit / 宿主 KVC 的报告构建在主线程完成，避免与宿主布局竞态。
//

#import <UIKit/UIKit.h>
#import "FLEXingMethodAnalyzer.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingSmartCenterController : UITableViewController

- (instancetype)initWithView:(UIView *)view bundleID:(NSString *)bundleID;

/// 元素地图 / 概览中的快捷操作。
@property (nonatomic, copy, nullable) void (^onQuickAdd)(UIView *view);
/// 打开完整的 METHODS 智能分析选择器。
@property (nonatomic, copy, nullable) void (^onPresentMethodPicker)(UIView *view);
/// 「查看全部方法候选」：直接传首页那份已排序的完整候选，必须与前 8 条同源同序。
/// 旧实现会另跑一次 rankCandidatesForView（深度/上限/环境类都不同），导致完整列表
/// 里根本找不到首页显示的那几条，看起来像一组固定条目。
@property (nonatomic, copy, nullable) void (^onPresentAllMethodCandidates)(NSArray<FLEXingMethodCandidate *> *candidates);
/// 打开分组 / 搜索 / 分页的全局类选择器。
@property (nonatomic, copy, nullable) void (^onPresentGlobalClasses)(void);
/// 打开现有 SDK 预设页（查看全部预设）。
@property (nonatomic, copy, nullable) void (^onPresentAllSDKPresets)(void);
/// 提交方法候选 / SDK 预设。
@property (nonatomic, copy, nullable) void (^onCommitMethodCandidates)(NSArray<FLEXingMethodCandidate *> *candidates);
@property (nonatomic, copy, nullable) void (^onCommitSDKPresets)(NSArray<NSDictionary<NSString *, id> *> *presets);
/// 查看此 Bundle 的已有规则列表。
@property (nonatomic, copy, nullable) void (^onRequestRuleList)(void);

@end

NS_ASSUME_NONNULL_END
