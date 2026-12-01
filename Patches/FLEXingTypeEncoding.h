//
//  FLEXingTypeEncoding.h
//  FlexPatch — 类型编码解析工具（无 hook 依赖，tweak 与 Manager App 共用）
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingTypeEncoding : NSObject

/// 返回阶段1不支持该签名的原因；支持时返回 nil
+ (nullable NSString *)unsupportedReasonForTypeEncoding:(NSString *)encoding;

/// 返回返回类型的可读描述，如 "(void)方法"
+ (NSString *)readableDescriptionForTypeEncoding:(NSString *)encoding;

@end

NS_ASSUME_NONNULL_END
