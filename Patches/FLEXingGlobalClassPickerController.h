//
//  FLEXingGlobalClassPickerController.h
//  FlexPatch — 全局类深度扫描结果（分组 / 搜索 / 分页）
//

#import <UIKit/UIKit.h>
#import "FLEXingMethodAnalyzer.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingGlobalClassPickerController : UITableViewController

- (instancetype)initWithBundleID:(NSString *)bundleID;

/// 用户确认后回传所选候选（已添加项由提交逻辑统一跳过 / 重新启用）。
@property (nonatomic, copy, nullable) void (^onConfirm)(NSArray<FLEXingMethodCandidate *> *selected);

@end

NS_ASSUME_NONNULL_END
