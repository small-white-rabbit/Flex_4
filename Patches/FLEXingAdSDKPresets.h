//
//  FLEXingAdSDKPresets.h
//  FlexPatch — 常见广告 SDK 的一键拦截预设
//

#import <Foundation/Foundation.h>
#import "FLEXingSmartReport.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAdSDKPresets : NSObject

/// 全部预设（不检查是否存在，仅供展示）。
/// 每项：sdk / sdkKey / className / selector / note。
+ (NSArray<NSDictionary<NSString *, id> *> *)allPresets;

/// 检测当前 App 真实的 SDK 集成情况（主程序 + 内嵌 Framework）。
/// 返回所有已知 SDK 分组（含未集成项），按集成度降序；进程内缓存运行时类表。
+ (NSArray<FLEXingSDKPresence *> *)detectPresencesForBundle:(NSString *)bundleID;

/// 兼容旧调用：当前 App 真实存在且尚未添加规则的预设。
+ (NSArray<NSDictionary<NSString *, id> *> *)availablePresets;

/// 根据类名前缀识别所属广告 SDK；未命中返回 nil。
+ (nullable NSString *)sdkNameForClassName:(NSString *)className;

@end

NS_ASSUME_NONNULL_END
