//
//  FLEXingSmartCenterController.h
//  FlexPatch — 统一「智能识别中心」
//
//  一个入口汇总：概览 / 元素地图 / 方法候选 / 全局类 / SDK 预设。
//  所有分析在后台完成，UI 更新回主线程。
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
