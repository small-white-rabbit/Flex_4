//
//  FLEXingGlobalAdScoutController.h
//  FlexPatch — 全局广告探索（扫描 App 内所有窗口的视图树）
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 冷启动「备用跳过」的一次性入口：在严格预算内扫描当前窗口树，命中启动/插屏
/// 广告后调用广告对象的关闭方法或触发其跳过控件。返回 YES 表示本次触发成功。
/// 触发链含合成触摸 / WKWebView JS / Vision OCR / IOKit HID 系统级点击，全部只在
/// 开关 + 10 秒窗口内可达、进程内有次数上限；函数本身不做常驻轮询。
BOOL FLEXingScoutTrySkipVisibleLaunchAd(void);

/// 10 秒基准窗口结束时调用：屏幕上是否仍有已确认的开屏广告（独立开屏窗口或
/// 主窗口整屏开屏容器）。返回 YES 时 watcher 进入 10~20 秒低频延长观察，
/// 否则按原逻辑收尾。只读窗口/视图状态，不做任何注入。
BOOL FLEXingScoutLaunchAdStillObservable(void);

/// 启动期事件钩子：仅在备用跳过开关开启后的有界窗口内武装。
/// 受限的「文字一设置 / 视图一入窗」事件观察链路，补上定时扫描
/// 抓不到的短命跳过控件；10 秒窗口结束后自动解除，不做常驻 hook。
void FLEXingScoutArmLaunchSkipHooks(void);
void FLEXingScoutDisarmLaunchSkipHooks(void);
BOOL FLEXingScoutLaunchSkipDidFire(void);
void FLEXingScoutMarkLaunchSkipFired(void);

/// 位置记忆抢跑：若本 App 已学过跳过按钮坐标，且当前确实出现开屏广告上下文，
/// 就在识别之前按记忆坐标投一次合成触摸。只作加速，不影响 watcher 与识别兜底；
/// 返回 YES 仅代表发起过一次点击，是否成功由 pending 验证机制复核。
/// 由 FLEXingRuleInstaller 的冷启动 watcher 在每轮扫描前调用。
BOOL FLEXingScoutTryLearnedSkipTap(void);

/// watcher 退出 10 秒窗口前调用：最后一次复核 pending，确认广告已消失时把坐标落盘。
/// 广告常在窗口末端才撤掉，不 flush 会让最后一次触发永远等不到验证。
void FLEXingScoutFlushLaunchSkipPending(void);

/// 只复核 pending，不叠加任何点击 / 识别。记忆抢跑命中那一轮由 watcher 调用，
/// 保证抢跑发出的点击能及时验证并把坐标落盘，下一轮仍有记忆可用。
void FLEXingScoutValidateLaunchSkipPendingOnly(void);

/// 真正的全局探索：不再只沿选中元素的本链路分析，而是扫描 App 内所有窗口，
/// 对全部视图做广告特征分析，并按类聚合一键清扫 + 生成持久规则。
@interface FLEXingGlobalAdScoutController : UITableViewController

/// 扫描当前进程全部窗口并返回可直接 present 的控制器。
+ (instancetype)scoutController;

@end

NS_ASSUME_NONNULL_END