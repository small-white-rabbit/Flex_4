//
//  FLEXingLazyLoadController.h
//  FlexPatch — FLEX UI 识别层延迟加载控制器
//
//  职责：
//    1. 读取 ExplorerEnabled + ExplorerLoadTrigger 决定是否/何时 dlopen libFLEX
//    2. 方案A：监听 UIWindowDidBecomeKeyNotification，首次触发时加载
//    3. 方案B：注册轻量手势，首次触发时加载
//    4. 加载完成后通知 FLEXingRuleBridge 注册 FLEX 面板入口
//    5. Tweak.xm 零改动：通过 extern 变量与 Tweak.xm 共享 manager/show/initialized
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingLazyLoadController : NSObject

+ (instancetype)sharedController;

/// 在 FLEXingRuleInstaller 完成 L1 安装后调用，启动延迟加载监听
/// bundleID：当前进程的 Bundle ID
- (void)startForBundle:(NSString *)bundleID;

/// 返回 FLEX UI 是否已加载（manager 非 nil）
- (BOOL)isExplorerLoaded;

/// 强制立即加载（调试用，不受时机限制）
- (void)forceLoadNow;

@end

NS_ASSUME_NONNULL_END
