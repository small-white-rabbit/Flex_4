//
//  FLEXingAppConfig.h
//  FlexPatch — 按 App 统一配置（Shared，设置页与 tweak 侧共用）
//
//  扩展现有 FLEXingConfig 的 plist，新增四个字段，向后兼容：
//    PatchesEnabled    — 去广告/Hook规则开关（默认继承 Enabled）
//    ExplorerEnabled   — FLEX UI识别开关（默认继承 Enabled）
//    HookEngine        — Hook引擎策略（0=全部, 1=Flex3式L1, 2=视图层L2/L3）
//    ExplorerLoadTrigger — 加载时机（0=UIWindow就绪, 1=首次手势触发）
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// ─── Hook 引擎策略枚举 ────────────────────────────────────────────────────────

typedef NS_ENUM(NSInteger, FLEXingHookEngine) {
    FLEXingHookEngineAll      = 0,  // 默认：L1+L2+L3 全部生效
    FLEXingHookEngineFlex3    = 1,  // 方式一：仅 L1 方法层（Flex3式，启动即生效）
    FLEXingHookEngineViewOnly = 2,  // 方式二：仅 L2/L3 视图层（视图出现时触发）
};

// ─── FLEX UI 加载时机枚举 ─────────────────────────────────────────────────────

typedef NS_ENUM(NSInteger, FLEXingExplorerLoadTrigger) {
    FLEXingExplorerLoadTriggerWindowReady = 0, // 默认：UIWindowDidBecomeKeyNotification
    FLEXingExplorerLoadTriggerGesture     = 1, // 首次手势触发时才 dlopen
};

// ─── 读取函数 ─────────────────────────────────────────────────────────────────

#ifdef __cplusplus
extern "C" {
#endif

/// 去广告/Hook规则是否启用（独立于 FLEXingIsBundleEnabled，未设置时默认 YES）
BOOL FLEXingIsPatchesEnabled(NSString *bundleIdentifier);

/// FLEX UI识别是否启用（默认：继承 FLEXingIsBundleEnabled）
BOOL FLEXingIsExplorerEnabled(NSString *bundleIdentifier);

/// Hook引擎策略（默认：FLEXingHookEngineAll）
FLEXingHookEngine FLEXingGetHookEngine(NSString *bundleIdentifier);

/// FLEX UI加载时机（默认：FLEXingExplorerLoadTriggerWindowReady）
FLEXingExplorerLoadTrigger FLEXingGetExplorerLoadTrigger(NSString *bundleIdentifier);

/// 全局默认 Hook 引擎策略（App 未单独配置时使用）
FLEXingHookEngine FLEXingGetDefaultHookEngine(void);
FLEXingExplorerLoadTrigger FLEXingGetDefaultExplorerLoadTrigger(void);

/// 启动/插屏广告「备用跳过」总开关（默认 NO）：开启后，冷启动 10 秒内跳过文字一出现
/// 即通过 UIKit 事件钩子拦截，另有每 0.3 秒一次有界兜底扫描（最多 33 次，命中即停）；
/// 全局探索清扫
/// 启动/插屏广告时也先尝试跳过，失败再隐藏遮罩。关闭时直接隐藏（更快更稳）。
/// 这是 AdSkip 式「识别到可跳过才触发跳过」的慢一层备用方案，不会落盘成常驻规则。
BOOL FLEXingGetAdSkipFallbackEnabled(void);
BOOL FLEXingSaveAdSkipFallbackEnabled(BOOL enabled);

/// 单个 App 的覆盖值（未设置返回 nil）。有效值优先级：App 覆盖 > 总开关 > NO。
NSNumber * _Nullable FLEXingGetAdSkipFallbackOverride(NSString *bundleIdentifier);
BOOL FLEXingSaveAdSkipFallbackOverride(NSString *bundleIdentifier, BOOL enabled);
BOOL FLEXingClearAdSkipFallbackOverride(NSString *bundleIdentifier);
BOOL FLEXingIsAdSkipFallbackEnabledForBundle(NSString *bundleIdentifier);

// ─── 自定义域名拦截名单（跨进程共享）────────────────────────────────────────────
// 与规则里的 BlockAdHosts 完全独立：必须用户显式开启并显式添加域名才生效。
// 探测功能只展示域名，绝不调用这里的写入函数。
NSArray<NSString *> *FLEXingCustomBlockedHosts(void);
BOOL FLEXingSaveCustomBlockedHosts(NSArray<NSString *> *hosts);
BOOL FLEXingIsCustomDomainBlockEnabled(void);
BOOL FLEXingSaveCustomDomainBlockEnabled(BOOL enabled);
/// 把用户输入整理成可匹配的 host 关键词；非法输入返回 nil。
/// 只接受形如 example.com / sub.example.com 的纯域名，不接受 URL、路径、通配符。
NSString * _Nullable FLEXingNormalizeBlockedHost(NSString *raw);

// ─── 写入函数 ─────────────────────────────────────────────────────────────────

BOOL FLEXingSavePatchesEnabled(NSString *bundleIdentifier, BOOL enabled);
BOOL FLEXingSaveExplorerEnabled(NSString *bundleIdentifier, BOOL enabled);
BOOL FLEXingSaveHookEngine(NSString *bundleIdentifier, FLEXingHookEngine engine);
BOOL FLEXingSaveExplorerLoadTrigger(NSString *bundleIdentifier, FLEXingExplorerLoadTrigger trigger);
BOOL FLEXingSaveDefaultHookEngine(FLEXingHookEngine engine);
BOOL FLEXingSaveDefaultExplorerLoadTrigger(FLEXingExplorerLoadTrigger trigger);

// ─── 可读描述（供 UI 展示） ───────────────────────────────────────────────────

NSString *FLEXingHookEngineName(FLEXingHookEngine engine);
NSString *FLEXingExplorerLoadTriggerName(FLEXingExplorerLoadTrigger trigger);

/// 下拉按钮用的短名称：完整名称放入菜单，按钮上只显示短名，避免挤掉左侧标题。
NSString *FLEXingHookEngineShortName(FLEXingHookEngine engine);
NSString *FLEXingExplorerLoadTriggerShortName(FLEXingExplorerLoadTrigger trigger);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
