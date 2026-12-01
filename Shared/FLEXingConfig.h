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
#endif

NSString *FLEXingPreferencesPath(void);
NSDictionary *FLEXingLoadPreferences(void);
NSMutableDictionary *FLEXingLoadMutablePreferences(void);
NSDictionary *FLEXingSettingsForBundle(NSString *bundleIdentifier);
BOOL FLEXingHasSettingsForBundle(NSString *bundleIdentifier);
BOOL FLEXingIsBundleEnabled(NSString *bundleIdentifier);
BOOL FLEXingShouldAutoShowBundle(NSString *bundleIdentifier);
BOOL FLEXingNetworkMonitoringEnabled(void);
NSString *FLEXingAdjustmentsForBundle(NSString *bundleIdentifier);
BOOL FLEXingSaveSettingsForBundle(NSString *bundleIdentifier, BOOL enabled, BOOL autoShow, NSString *adjustments);

// ─── FlexPatch 新增（FLEXingAppConfig 的桥接声明，实现在 FLEXingAppConfig.m） ──
// 以下函数声明于此是为了让设置页 bundle（单独编译，不链接 Patches/）可以 include
// FLEXingConfig.h 后访问这些 API。实现在 Shared/FLEXingAppConfig.m。
// （若设置页不需要这四个函数，可从此处移除，改为只在 FLEXingAppConfig.h 声明）
// 见 Shared/FLEXingAppConfig.h 中的完整定义。

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
