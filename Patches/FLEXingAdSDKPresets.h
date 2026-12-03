//
//  FLEXingAdSDKPresets.h
//  FlexPatch — 常见广告 SDK 的一键拦截预设
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAdSDKPresets : NSObject

/// 返回当前安装包内真实存在（类 + 方法都在）的预设。
/// 每项：sdk / className / selector / note / isClassMethod / typeEncoding。
+ (NSArray<NSDictionary<NSString *, id> *> *)availablePresets;

/// 全部预设（不检查是否存在，仅供展示）。
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)allPresets;

@end

NS_ASSUME_NONNULL_END
