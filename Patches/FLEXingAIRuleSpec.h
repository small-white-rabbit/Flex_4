//
//  FLEXingAIRuleSpec.h
//  FlexPatch — 随证据包交付给 AI 的单一规范来源
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAIRuleSpec : NSObject

+ (NSData *)ruleSpecMarkdown;
+ (NSData *)enumsJSON;
+ (NSData *)examplesJSON;
+ (NSData *)promptMarkdown;

@end

NS_ASSUME_NONNULL_END
