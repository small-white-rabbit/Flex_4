//
//  FLEXingGlobalAdScoutController.h
//  FlexPatch — 全局广告探索（扫描 App 内所有窗口的视图树）
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 真正的全局探索：不再只沿选中元素的本链路分析，而是扫描 App 内所有窗口，
/// 对全部视图做广告特征分析，并按类聚合一键清扫 + 生成持久规则。
@interface FLEXingGlobalAdScoutController : UITableViewController

/// 扫描当前进程全部窗口并返回可直接 present 的控制器。
+ (instancetype)scoutController;

@end

NS_ASSUME_NONNULL_END