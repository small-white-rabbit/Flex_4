//
//  FLEXingLaunchAdTerminator.h
//  FlexPatch — 开屏广告「让它结束」（2026-12-09，方案 §3 S0/S1/S2 + §6 强力档）
//
//  为什么要有它：开屏流程里 App 进首页靠的是「结束信号」（SDK delegate 回调 / App 自己的
//  倒计时定时器 / dismiss block / 超时兜底），而不是广告视图是否可见。只隐藏视图时这些信号
//  一个都不会触发，于是表现为「广告没了，倒计时还在走」。本模块按四层逐层降级：
//
//    S0 预防层     广告还没拉 / 还没展示 → 让 SDK / App 走自己的「无广告」分支（0 等待）。
//                  拦截加载时立即回调 delegate 的失败方法，App 不必等自己的超时。
//    S1 结束信号层 已在展示 → 沿拥有者链（VC / delegate / AppDelegate）找结束方法并调用。
//    S2 时间层     冷启动窗口内记录开屏相关的重复定时器，识别到开屏后连续 fire，
//                  让 App 自己的倒计时立刻走完、由 App 自己收尾。
//    S3 交互兜底   由 FLEXingGlobalAdScoutController 的点击链负责（判成功标准已修）。
//
//  强力档：init / alloc / shared* 返回 nil，只对外部情报库里的精确类名生效。
//  自动降级：本模块装钩后 8 秒内若进程异常退出，下次冷启动先停用强力档，再停用 S0，
//  trace 记录 launchterm.downgrade。
//
//  门禁：S0 / 强力档只在 FLEXingIsBundleAdmittedForPatches + 非安全模式 + 开屏处理开关
//  之后由 FLEXingRuleInstaller 调用；S2 只在冷启动 10 秒 watcher 窗口内武装。
//  全部 runtime 操作在主线程、只对按名字精确拿到的具体类进行（MEMORY §8）。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// S0 + 强力档安装（幂等）。由 FLEXingRuleInstaller 在准入门禁之后调用。
void FLEXingLaunchAdTerminatorInstallForBundle(NSString *bundleID);

/// 还原 S0 / 强力档 / 定时器钩子（_teardownAllModules 与安全模式路径调用）。
void FLEXingLaunchAdTerminatorTeardown(void);

/// S2：冷启动窗口内记录 NSTimer 创建（与 FLEXingScoutArm/DisarmLaunchSkipHooks 同步）。
void FLEXingLaunchAdTerminatorArmTimerCapture(void);
void FLEXingLaunchAdTerminatorDisarmTimerCapture(void);

/// 识别到开屏后调用：先 S2（fire 开屏定时器），再 S1（调结束方法）。
/// 返回 YES 表示发起过至少一次结束动作；是否真的进了首页由调用方下一轮复核。
/// outLayer 输出 @"S2" / @"S1" / @"S2+S1"。主线程调用。
BOOL FLEXingLaunchAdTerminatorFinishSplash(UIView * _Nullable anchor, NSString * _Nullable * _Nullable outLayer);

/// ads 自己的隐藏类规则在视图上打的标记：S3 复核时「被规则藏掉」不算广告结束。
void FLEXingLaunchAdTerminatorMarkViewHiddenByRule(UIView *view);
BOOL FLEXingLaunchAdTerminatorViewHiddenByRule(UIView * _Nullable view);

/// 本轮冷启动里规则是否已经对开屏广告做出处置（规则隐藏 / 透明 / 移除命中的是
/// 开屏本体、顶层开屏 VC 或开屏窗口）：备用跳过看到后不再点击、OCR 或按记忆抢跑，
/// 也不把规则的效果记成自己跳成功，只补一次 S1/S2 结束信号就收尾。
BOOL FLEXingLaunchAdTerminatorRuleHasHandledLaunchAd(void);

/// 结束调用登记：规则动作 InvokeAdFinish 与 S1 结束层共用，同一对象只允许调一次
/// 结束方法，避免双 dismiss / 双回调。
BOOL FLEXingLaunchAdTerminatorHasEndedObject(id _Nullable object);
void FLEXingLaunchAdTerminatorNoteEndedObject(id _Nullable object);

/// 类名是否像开屏 / 广告载体（launch 词表 + AD 整词 + SDK 前缀 + 外部情报）。
BOOL FLEXingLaunchAdTerminatorClassLooksLaunch(NSString * _Nullable className);

/// 诊断：装了哪些钩子、拦截 / 回调 / fire 次数、降级状态。
NSDictionary<NSString *, id> *FLEXingLaunchAdTerminatorDiagnostics(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
