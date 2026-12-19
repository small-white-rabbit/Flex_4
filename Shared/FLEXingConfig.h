//
//  FLEXingConfig.h
//  Shared rootless configuration helpers for FLEXing.
//

#import <Foundation/Foundation.h>

// ─── 路径解析宏 ───────────────────────────────────────────────────────────────
// 非 FLEXingManager 目标：展开为 rootless.h 的 ROOT_PATH_NS（编译期链接 jbroot）。
// FLEXingManager 目标：展开为运行时解析 FLEXingResolveRootPath。
//   原因：roothide 下 libroothide.dylib 的 install_name 是
//   @loader_path/.jbroot/usr/lib/libroothide.dylib，独立 App 的沙盒容器内没有该
//   文件，若在编译期 autolink 硬链它，dyld 启动阶段找不到库会直接 abort（闪退）。
//   改为运行时从 App bundle 位置推算 jbroot 并 dlopen 系统 libroothide，既不崩，
//   又与注入侧调用同一个 jbroot()，保证读写同一份规则/配置（P7 路径一致性）。
#ifdef FLEXING_MANAGER_APP
#define FLEXING_ROOT_PATH_NS(path) FLEXingResolveRootPath(path)
#else
#define FLEXING_ROOT_PATH_NS(path) ROOT_PATH_NS(path)
#endif

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

extern NSString * const FLEXingPreferencesChangedNotification;

#ifdef FLEXING_MANAGER_APP
// 运行时解析 jbroot 路径（仅独立 App 编译集需要，实现在 FLEXingConfig.m）。
NSString *FLEXingResolveRootPath(NSString *path);
// 由 App 安装位置（<jbroot>/Applications/FLEXingManager.app 上溯两级）推算的 jbroot。
// 注意：jbroot() 对“尚不存在”的文件会原样返回真实路径，因此写共享文件时还需要这个
// 不依赖文件是否存在的 jbroot 候选，否则 App 会去写真实 /var/mobile 并被沙盒拒绝。
NSString *FLEXingBundleJBRootPath(void);
// 所有可能的 jbroot 前缀（不含空串）：安装位置推算值 + 运行时发现的
// /var/containers/Bundle/Application/.jbroot-* 与 /var/jb。
// 注入侧只用 jbroot 路径写共享文件，独立 App 必须覆盖这些前缀才能读写同一份数据。
NSArray<NSString *> *FLEXingRootPrefixCandidates(void);
#endif

NSString *FLEXingPreferencesPath(void);
NSDictionary *FLEXingLoadPreferences(void);
/// 共享偏好读-改-写事务锁（可重入）。同一进程内多个线程/队列写偏好时，必须用
/// `@synchronized(FLEXingPreferencesTransactionLock())` 包住整个「读全量 → 改键 →
/// 写全量」，否则并发写入会互相覆盖（如开关后台落盘与离开页面时保存并发）。
NSRecursiveLock *FLEXingPreferencesTransactionLock(void);

// ─── 启动链路追踪（注入诊断）──────────────────────────────────────────────
// tweak 若被注入器静默拒载，宿主进程不崩溃、不报错、不产生任何日志。因此 %ctor
// 每个阶段都往一个 append-only 文本日志追加一行；独立管理 App 直接读它，
// 不依赖 FLEX 面板、不读写共享 plist，也不怕多进程并发覆盖。
NSString *FLEXingLaunchTracePath(void);
void FLEXingTraceLaunch(NSString *event, NSString *detail);
/// 本次进程启动的唯一标识（`pid-随机串`）。写入 `ctor.reached` 与 `launch.result`，
/// 读侧用它把同一次冷启动的 trace 行归组：日志被裁剪丢掉 `ctor.reached` 时，
/// 仍能凭 `launch.result` 里的标识恢复这条启动记录，而不是错挂到上一次启动。
NSString *FLEXingCurrentLaunchID(void);
/// 结构化启动结论（`launch.result` 行）：在旧 `launch.summary` 之外追加一行机器可读结果，
/// 旧 `launch.summary` 原样保留以兼容旧日志/旧解析。
/// status：ok / adskip / unauthorized / safemode / not_enabled / non_ui / manager。
void FLEXingTraceLaunchResult(NSString *status, NSInteger rules, NSInteger l1Ok,
                              NSInteger l1Fail, NSInteger l2l3, NSInteger adskip);
NSString *FLEXingLaunchTraceContents(void);
/// 读侧：逐个候选文件取尾部（单文件最多 64KB、按行边界对齐），返回按文件分开的文本段
/// （含 `--- path ---` 头）。旧 `FLEXingLaunchTraceContents` 把所有容器拼成一份再整体
/// 截断，跨 App 时只留下路径顺序末尾的 App；诊断页改用本接口后各 App 记录都能保留。
NSArray<NSString *> *FLEXingLaunchTraceFileSnippets(void);
BOOL FLEXingClearLaunchTrace(void);
/// 2.3.62：注入诊断 trace 恒开。1.7.32 的「注入诊断 trace」总开关在 2.3.0 重构
/// 设置页时随 UI 一起删除，但注入侧还在读共享偏好里的旧值——曾被关过的设备从此
/// 所有 App 都静默不写 trace（诊断页永远「暂无启动记录」）。现在不再读取/写入
/// 该偏好，函数仅为兼容旧调用点保留，恒返回 YES。
BOOL FLEXingDiagnosticsEnabled(void);
/// 诊断页专用：逐条列出 trace 候选路径的「存在 / 可写 / errno」。
/// 让「一条 trace 都没写成功」与「tweak 根本没注入」两种情况能被区分开。
NSString *FLEXingLaunchTraceWriteTestReport(void);
/// 本进程启动至今的秒数（基于 mach_absolute_time 单调时钟，dylib 加载时取基准）。
/// 注意：绝不能用 NSProcessInfo.systemUptime 代替——那是「设备开机时长」，
/// 设备开机超过 10 秒后恒大于任何启动窗口阈值，会让冷启动窗口判定永远失败。
NSTimeInterval FLEXingProcessElapsedSinceLaunch(void);
NSMutableDictionary *FLEXingLoadMutablePreferences(void);
NSDictionary *FLEXingSettingsForBundle(NSString *bundleIdentifier);
BOOL FLEXingIsBundleEnabled(NSString *bundleIdentifier);
BOOL FLEXingShouldAutoShowBundle(NSString *bundleIdentifier);
BOOL FLEX4BetaGlobalAutoShowEnabled(void);
NSString *FLEXingAdjustmentsForBundle(NSString *bundleIdentifier);
BOOL FLEXingSaveSettingsForBundle(NSString *bundleIdentifier, BOOL enabled, BOOL autoShow, NSString *adjustments);

/// 独立 App 发起的“在目标 App 中选取元素”请求：写入共享偏好，目标 App 启动时
/// 由 tweak 读取并自动打开 FLEX 选取器（有效期 5 分钟）。
BOOL FLEXingRequestElementPick(NSString *bundleIdentifier);
/// tweak 侧读取并消费该请求（是否为本 bundle、是否未过期）。
BOOL FLEXingConsumeElementPickRequestForBundle(NSString *bundleIdentifier);

// ─── FlexPatch 新增（FLEXingAppConfig 的桥接声明，实现在 FLEXingAppConfig.m） ──
// 独立 App / tweak 共用入口；完整定义见 Shared/FLEXingAppConfig.h。
// 设置项已合并进 FLEXingManager.app，不再有单独编译的设置页 bundle。

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
