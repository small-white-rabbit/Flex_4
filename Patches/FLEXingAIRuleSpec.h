//
//  FLEXingAIRuleSpec.h
//  FlexPatch — 随分析树交付给 AI 的真实规则格式说明
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAIRuleSpec : NSObject

/// 单一规则指南：输出协议、真实字段、数值枚举、有效/无效示例。
+ (NSDictionary *)guideDictionary;

/// 数值枚举与名称的对应关系；规则 JSON 中必须使用数值。
+ (NSDictionary *)enumDictionary;

@end

NS_ASSUME_NONNULL_END
