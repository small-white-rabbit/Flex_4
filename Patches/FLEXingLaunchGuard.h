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

@end

NS_ASSUME_NONNULL_END
