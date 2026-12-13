//
//  FLEXingAdProbeController.h
//  FlexPatch — 广告反事实探针 · 页面
//
//  只做三件事：说清楚现在在验证什么、还剩几次冷启动、每条候选的结论。
//  所有真正的动作都在 FLEXingAdProbeEngine 里；本页面不直接改视图、不装钩子。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAdProbeController : UITableViewController

+ (instancetype)probeController;

@end

NS_ASSUME_NONNULL_END
