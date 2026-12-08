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

// 1.7.33（CI 链接修复）：FLEXingSetPatchRulesActive 定义在 Tweak.xm（C++ 链接），
// 被 FLEXingRuleInstaller.m（C 链接）以 weak 引用。声明必须 extern "C"，否则两边
// 名字修饰不一致，C 侧找不到 C++ 侧的定义 → Undefined symbol。
#ifdef __cplusplus
extern "C" {
#endif

/// 注入入口（Tweak.xm）实现的「本进程是否在跑规则」开关：
/// 置 YES 时打开 UIView didMoveToSuperview 的 L2/L3 匹配并补扫一次视图树；
/// 置 NO 时热路径直接返回。
/// 声明为 weak —— 管理 App 目标不编译 Tweak.xm，只有注入侧才有实现。
/// 调用前请判空：`if (FLEXingSetPatchRulesActive) FLEXingSetPatchRulesActive(YES);`
extern void FLEXingSetPatchRulesActive(BOOL active) __attribute__((weak));

#ifdef __cplusplus
}
#endif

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
