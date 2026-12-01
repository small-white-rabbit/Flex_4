//
//  FLEXingRuleInstaller.h
//  FlexPatch — 构造期安装协调器
//
//  通过 __attribute__((constructor)) 在进程启动早期运行，
//  协调 L1/L2/L3 规则的安装、热重载与类延迟加载重扫。
//  不修改 Tweak.xm，不新增补丁脚本。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingRuleInstaller : NSObject

+ (instancetype)sharedInstaller;

/// 执行完整的构造期安装流程（§5.1 时序）
/// 由 __attribute__((constructor)) 调用，不可重入
- (void)installForCurrentBundle;

/// 热重载：收到 Darwin 通知时调用，增量安装/卸载变更的规则
- (void)reloadRules;

/// 完全卸载当前 bundle 的所有规则（安全模式兜底）
- (void)uninstallAll;

@end

NS_ASSUME_NONNULL_END
