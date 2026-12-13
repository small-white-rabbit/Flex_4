//
//  FLEXingAdProbeEngine.h
//  FlexPatch — 广告反事实探针 · 状态机（P1/P2/P3）
//
//  一句话：不再让 ads 去「猜」哪个元素是广告的关键点，而是让它「试」——
//  改一个点、看广告结束了没有、没结束就回滚换下一个；失败免费，只有成功才消耗实例。
//
//  三条通道：
//    热通道（同实例、本进程）：倒计时归零 / 点跳过控件 / bool 置 NO。
//      失败可回滚，所以同一个广告实例能连着试好几个候选，不花一次重启。
//    冷通道（跨启动）：插入点跳过 / 请求返回 nil / bool setter 恒 NO。
//      必须在广告出现之前生效，因此每条候选要一次冷启动，限 3 条。
//    确认通道：装一次（复现）→ 关掉一次（必要性）。两次都对才判 verified。
//
//  三条铁律（违反就变成"更不精准"）：
//    · 先有基线轮：没确认"本来有广告"之前，任何"没有广告"都不算成功；
//    · 供给枯竭不等于成功：连续两次没有广告意图 → 挂起 24 小时；
//    · 判断"结束"不看视图 hidden，看主界面是否真的出来了（S3 口径）。
//
//  默认关。只在用户显式点「开始自动验证」后运行；运行期间会重启目标 App。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 由 FLEXingRuleInstaller 在「准入门禁 + 非安全模式」之后调用一次（主线程）。
/// 内部只做：读台账 → 若本轮还在跑就按阶段观测 / 武装 / 续跑；否则立刻返回。
FOUNDATION_EXPORT void FLEXingAdProbeNoteLaunch(NSString *bundleID);

@interface FLEXingAdProbeEngine : NSObject

+ (instancetype)sharedEngine;

/// 冷启动入口的实现体（由 FLEXingAdProbeNoteLaunch 转发）。
/// 内部自己判：台账阶段、bundle 是否一致、准入、崩溃闸、预算。
- (void)noteLaunchForBundle:(NSString *)bundleID;

/// 用户显式开始一轮。会先写台账（阶段＝基线），再由调用方决定是否立刻重启。
/// 返回 NO 表示未授权 / 已在运行 / 已挂起。
- (BOOL)startForBundle:(NSString *)bundleID;

/// 停止并解除已装干预（不改台账里已得出的结论）。
- (void)stop;

/// 清空台账（候选、结果、黑名单、预算计数全部归零）。
- (void)resetJournal;

/// 立刻重启一次（只用于测重启链路 / 推进到下一轮）。
- (BOOL)relaunchNow;

- (BOOL)isRunning;
- (NSString *)statusText;
/// 给 UI 用的快照：status / rows / intent / presence / budget / relauncher。
- (NSDictionary<NSString *, id> *)snapshot;
- (NSString *)reportText;

@end

NS_ASSUME_NONNULL_END
