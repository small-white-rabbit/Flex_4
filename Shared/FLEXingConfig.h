//
//  FLEXingConfig.h
//  Shared rootless configuration helpers for FLEXing.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

extern NSString * const FLEXingPreferencesChangedNotification;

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
