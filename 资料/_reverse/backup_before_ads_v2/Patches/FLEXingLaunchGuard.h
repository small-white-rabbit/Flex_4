//
//  FLEXingLaunchGuard.h
//  FlexPatch — 崩溃兜底 / 启动守卫
//
//  只有连续启动未达到稳定点时才介入，不进入正常生效路径（P4 原则）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FLEXingLaunchGuardState) {
    FLEXingLaunchGuardStateNormal = 0,     // 正常
    FLEXingLaunchGuardStateSuspect,        // 连续启动未稳定，可能不稳定
    FLEXingLaunchGuardStateSafeMode,       // 已进入安全模式，全部规则暂停
};

@interface FLEXingLaunchGuard : NSObject

+ (instancetype)sharedGuard;

/// 在 constructor 最早期调用（读取上次状态）
- (FLEXingLaunchGuardState)checkStateForBundle:(NSString *)bundleID;

/// App 达到「稳定点」后调用（如 applicationDidBecomeActive 或 viewDidLoad 时机）
- (void)markStableForBundle:(NSString *)bundleID;

/// 是否应跳过所有规则安装（安全模式）
- (BOOL)shouldSkipAllRulesForBundle:(NSString *)bundleID;

/// 返回需要停用的最近一条规则的 UUID（连续不稳定时），nil 表示无需停用
- (nullable NSString *)ruleUUIDToDisableForBundle:(NSString *)bundleID;

/// 记录本次最近启用的规则 UUID（给崩溃停用使用）
- (void)recordMostRecentRuleUUID:(NSString *)uuid forBundle:(NSString *)bundleID;

/// 退出安全模式（用户手动恢复）
- (void)exitSafeModeForBundle:(NSString *)bundleID;

/// 批次 2 新增：只读查询"本次启动是否已到达稳定点"，不产生任何副作用
/// （不像 checkStateForBundle 会修改崩溃计数状态）。安全模式下视为"未稳定"
/// （scope=launchOnly 规则不应该因为安全模式而被误判为"已过期可清理"）。
/// 供 FLEXingRuleInstaller 判断 scope=launchOnly 规则是否应继续生效。
- (BOOL)isStableForBundle:(NSString *)bundleID;

@end

NS_ASSUME_NONNULL_END
