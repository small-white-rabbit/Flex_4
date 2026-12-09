//
//  FLEXingUnitEngine.h
//  FlexPatch — L1 方法层 Hook 引擎（Flex3 式）
//
//  后端：MSHookMessageEx（强链接 libsubstrate，ElleKit 在 roothide 下提供）
//        + imp_implementationWithBlock + 运行时类型编码解析
//
//  阶段 1 支持的签名族：
//    返回类型：void, id/object, BOOL, int/NSInteger
//    参数数量：0–2 个（类型为 id / BOOL / int）
//    阶段 1 明确拒绝：结构体、浮点、变参、block 参数/返回值
//

#import <Foundation/Foundation.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

// ─── 安装结果 ─────────────────────────────────────────────────────────────────

typedef NS_ENUM(NSInteger, FLEXingUnitInstallResult) {
    FLEXingUnitInstallResultSuccess = 0,
    FLEXingUnitInstallResultClassNotFound,       // 类未加载，已登记重扫
    FLEXingUnitInstallResultMethodNotFound,      // selector 不存在
    FLEXingUnitInstallResultSignatureMismatch,   // typeEncoding 与当前方法不一致
    FLEXingUnitInstallResultUnsupportedSignature,// 阶段1不支持的签名（结构体/浮点等）
    FLEXingUnitInstallResultAlreadyInstalled,    // 幂等，已安装
    FLEXingUnitInstallResultHookFailed,          // MSHookMessageEx 返回错误
    FLEXingUnitInstallResultABIUnvalidated,      // abiValidated=NO，拒绝安装
    FLEXingUnitInstallResultDisabled,            // rule.enabled=NO
};

// ─── FLEXingUnitEngine ───────────────────────────────────────────────────────

@interface FLEXingUnitEngine : NSObject

+ (instancetype)sharedEngine;

/// 安装单条 L1 规则；线程安全
- (FLEXingUnitInstallResult)installRule:(FLEXingRule *)rule;

/// 卸载单条 L1 规则（恢复原 IMP）；若无原 IMP 返回 NO，需重启
- (BOOL)uninstallRule:(FLEXingRule *)rule needsReboot:(BOOL *)needsReboot;

/// 批量安装，返回每条规则的安装结果（ruleUUID → NSNumber<FLEXingUnitInstallResult>）
- (NSDictionary<NSString *, NSNumber *> *)installRules:(NSArray<FLEXingRule *> *)rules;

/// 批量卸载
- (void)uninstallAllRules;

/// 触发类延迟加载重扫（FLEXingRuleInstaller 在 dyld image 通知时调用）
- (void)rescanPendingRules;

/// 是否已安装（幂等键：className + selector + isClassMethod）
- (BOOL)isInstalledForClassName:(NSString *)className selector:(NSString *)selector isClassMethod:(BOOL)isClassMethod;

/// 返回指定规则的命中计数（运行时内存态）
- (NSInteger)hitCountForRuleUUID:(NSString *)uuid;
/// 最近一次命中时间（CFAbsoluteTime），0 表示尚未命中
- (NSTimeInterval)lastHitTimeForRuleUUID:(NSString *)uuid;

/// 全部已安装规则的命中快照：ruleUUID → @{@"count": NSNumber, @"last": NSNumber}
- (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)hitSnapshot;

/// 将 typeEncoding 解析为可读描述（供 UI 展示）
+ (NSString *)readableDescriptionForTypeEncoding:(NSString *)encoding;

/// 判断 typeEncoding 是否在阶段1支持范围内，不支持时返回拒绝原因
+ (nullable NSString *)unsupportedReasonForTypeEncoding:(NSString *)encoding;

@end

/// 2026-12-09（方案 §5）FilterAdItems 学习型默认键：学习表文件名（本进程容器 Library/Preferences）。
extern NSString * const FLEXingAdFilterKeyLearningFileName;
/// 学习表快照：{ 条目类: { active: [...], poisoned: [...], shadow: [...] } }（诊断页用）。
NSDictionary<NSString *, id> *FLEXingAdFilterKeyLearningSnapshot(void);

NS_ASSUME_NONNULL_END
