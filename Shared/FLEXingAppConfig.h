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

/// 1.7.28 注入侧总准入：只有「应用加载」里登记过、且规则开关没被关掉的 App
/// 才允许安装任何 hook。未登记的 App 在 %ctor 里直接返回，完全惰性。
/// 优先级：显式 PatchesEnabled > 应用加载勾选 Enabled > 拒绝。
/// 注意与 FLEXingIsPatchesEnabled 的区别：后者是「开关显示值」，默认 YES；
/// 本函数是「是否授权」，默认 NO。UI 显示用前者，运行时门禁一律用后者。
BOOL FLEXingIsBundleAdmittedForPatches(NSString *bundleIdentifier);

/// 准入来源描述（诊断用，形如 "granted:PatchesEnabled" / "denied:Enabled=NO"）。
/// 只解释「为什么」，不改任何状态；写 trace 时带上它，排查「开关关着还在注入」
/// 就不用再靠猜。
NSString *FLEXingPatchesAdmissionReason(NSString *bundleIdentifier);

/// 管理 App 侧的一次性兼容迁移：把这些 bundle 中「Applications 里没有条目」的
/// 补登记为已授权（Enabled=NO / PatchesEnabled=YES），保证升级到显式准入后
/// 历史上「有规则但没在应用加载里勾选过」的 App 规则不会突然失效。
/// 只补不覆盖，绝不改动已有条目；返回实际新增条数。
NSUInteger FLEXingRegisterBundlesForPatches(NSArray<NSString *> *bundleIdentifiers);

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

// ─── 启动广告跳过「位置记忆」（跨进程：目标 App 容器写入 + 共享重置令牌）─────────
// 识别成功一次后把跳过按钮的归一化屏幕坐标记下来；下次启动在广告刚出现时按记忆坐标
// 抢跑点击一次，识别通道仍全程兜底，成功后自动校准新坐标，位置变动可自愈。
// 注入进程写不了共享 Preferences（见 FLEXingConfig.m），所以记录只落在目标 App 自己的
// 数据容器里；管理 App 有 no-sandbox 权限，读写统一扫描全部容器（与 FLEXingRuleStore
// 容器镜像同一套发现逻辑）。注入进程绝不回写共享 plist，避免覆盖管理 App 的配置。
// 清除动作发生在管理 App，只在共享 plist 记一个「清除时刻时间戳」：记录的 ts 早于它
// 就失效，不依赖注入进程能否读到共享配置，也无需跨容器删文件。

extern NSString * const FLEXingAdSkipPointKeyNX;             // 归一化 x（0~1）
extern NSString * const FLEXingAdSkipPointKeyNY;             // 归一化 y（0~1）
extern NSString * const FLEXingAdSkipPointKeyScreenWidth;   // 学习时屏幕宽（pt）
extern NSString * const FLEXingAdSkipPointKeyScreenHeight;  // 学习时屏幕高（pt）
extern NSString * const FLEXingAdSkipPointKeyOrientation;   // 学习时 statusBarOrientation
extern NSString * const FLEXingAdSkipPointKeyHits;          // 累计确认成功次数
extern NSString * const FLEXingAdSkipPointKeyChannel;      // 最后成功的触发通道
extern NSString * const FLEXingAdSkipPointKeyTime;         // 最后更新时间戳

/// 取出仍有效的记忆记录；被清除 / 学习时间早于清除时刻 / 坐标非法时返回 nil。
/// 管理 App 下会扫全部 App 数据容器，注入进程下只扫本进程容器 + 共享历史记录。
NSDictionary * _Nullable FLEXingAdSkipLearnedPoint(NSString *bundleIdentifier);

/// 保存或校准一次成功点击。record 需含 nx/ny/sw/sh/ori/hits/ch/ts；ts 由本函数兜底补齐。
/// 只写本进程容器（注入进程唯一保证可写的位置），不碰共享 plist。
BOOL FLEXingSaveAdSkipLearnedPoint(NSString *bundleIdentifier, NSDictionary *record);

/// 清除：写入「清除时刻时间戳」（单 App / 全局两级），并清掉共享历史记录。
BOOL FLEXingClearAdSkipLearnedPoint(NSString *bundleIdentifier);
BOOL FLEXingClearAllAdSkipLearnedPoints(void);

/// 供设置页展示：有效记忆数量、单 App 的可读摘要、容器扫描自检（bundleID 传 nil 只看全局）。
NSUInteger FLEXingAdSkipLearnedPointCount(void);
NSString *FLEXingAdSkipLearnedPointSummary(NSString *bundleIdentifier);
NSString *FLEXingAdSkipLearnedPointDiagnostics(NSString * _Nullable bundleIdentifier);

// ─── 自定义域名拦截名单（跨进程共享）────────────────────────────────────────────
// 与规则里的 BlockAdHosts 完全独立：必须用户显式开启并显式添加域名才生效。
// 探测功能只展示域名，绝不调用这里的写入函数。
NSArray<NSString *> *FLEXingCustomBlockedHosts(void);
BOOL FLEXingSaveCustomBlockedHosts(NSArray<NSString *> *hosts);
BOOL FLEXingIsCustomDomainBlockEnabled(void);
/// 把用户输入整理成可匹配的 host 关键词；非法输入返回 nil。
/// 只接受形如 example.com / sub.example.com 的纯域名，不接受 URL、路径、通配符。
NSString * _Nullable FLEXingNormalizeBlockedHost(NSString *raw);

// ─── 列表占位自愈（F6，跨进程共享）────────────────────────────────────────────
// 广告被隐藏后仍然留白的根因：hidden 只是不绘制，行/条目的尺寸由列表布局决定，
// Auto Layout 压 contentView 对 UICollectionView（含 IGListKit）无效。
// 自愈层不依赖规则：运行时扫描可见 cell，只要「cell 或其 contentView 子树完全
// 不可见」且这行仍占着 ≥24pt 高度，就在尺寸层把这一行收掉（self-sizing 两条
// 通用入口），并记住「这类 cell 需要自愈」，下次启动直接接管。
// 每次判定都实时重算，普通行内容一出现就自动还原，所以不会污染正常条目。
// 默认开启：触发前提是「整行确实什么都看不到」，用户没有信息损失。
BOOL FLEXingGetPlaceholderHealEnabled(void);
BOOL FLEXingSavePlaceholderHealEnabled(BOOL enabled);

/// 单个 App 的覆盖值（未设置返回 nil）。有效值优先级：App 覆盖 > 总开关 > NO。
NSNumber * _Nullable FLEXingGetPlaceholderHealOverride(NSString *bundleIdentifier);
BOOL FLEXingSavePlaceholderHealOverride(NSString *bundleIdentifier, BOOL enabled);
BOOL FLEXingIsPlaceholderHealEnabledForBundle(NSString *bundleIdentifier);

// ─── L1 消息转发兜底（2026-12-13，P0）──────────────────────────────────────
// 阶段1签名白名单装不上的方法（>2 个参数、指针 / 结构体参数、指针 / 结构体返回），
// 开启后改走 FLEXingForwardEngine（_objc_msgForward + forwardInvocation:）。
// 只按 App 开关，默认关闭、没有全局总开关：灰度方便，出问题对单个 App 一键回退。
// 只接管 App 自己镜像里的类，系统类 / SpringBoard 系统组件一律不接管。
BOOL FLEXingIsForwardFallbackEnabledForBundle(NSString *bundleIdentifier);
BOOL FLEXingSaveForwardFallbackEnabled(NSString *bundleIdentifier, BOOL enabled);

// ─── 写入函数 ──────────────────────────────────────────────────────────────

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

// ─── 容器文件发现（通用） ────────────────────────────────────────────────────

/// 目标 App 容器里 `Library/Preferences/<fileName>` 的全部候选路径。
/// 管理 App 会扫全部已安装 App 的容器；注入进程只返回本进程容器（不越权扫别的 App）。
/// 供「按 App 落盘」的旁路数据使用（跳过位置、类族记忆…），不用于共享配置。
NSArray<NSString *> *FLEXingAppContainerPreferencePaths(NSString *fileName);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
