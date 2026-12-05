//
//  FLEXingAIRuleValidator.h
//  FlexPatch — AI 声明式规则导入校验
//

#import <Foundation/Foundation.h>
#import "FLEXingAIContextBuilder.h"

@class FLEXingRule;

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAIRuleValidationResult : NSObject
@property (nonatomic, copy) NSArray<FLEXingRule *> *rules;
@property (nonatomic, copy) NSArray<FLEXingRule *> *confirmationRules;
@property (nonatomic, copy) NSArray<NSDictionary *> *rejected;
@property (nonatomic, copy) NSArray<NSString *> *warnings;
@end

@interface FLEXingAIRuleValidator : NSObject

/// evidence 应为 FLEXingAIContextBundle。结构错误返回 NO；单条错误写入 result.rejected。
+ (BOOL)validateData:(NSData *)data
            evidence:(FLEXingAIContextBundle *)evidence
             result:(FLEXingAIRuleValidationResult **)result
              error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
