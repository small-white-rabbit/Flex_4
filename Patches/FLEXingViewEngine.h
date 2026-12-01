//
//  FLEXingViewEngine.h
//  FlexPatch — L2 视图层 + L3 占位回收层引擎
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FLEXingViewApplyResult) {
    FLEXingViewApplyResultSuccess = 0,
    FLEXingViewApplyResultViewNil,          // 目标视图为 nil
    FLEXingViewApplyResultUnsupportedAction,// 阶段1不支持的动作
    FLEXingViewApplyResultConstraintShared, // 约束被共享，拒绝回收
    FLEXingViewApplyResultUnrecoverable,    // 不可恢复动作，需重启
};

@interface FLEXingViewEngine : NSObject

+ (instancetype)sharedEngine;

/// 对指定视图应用 L2/L3 规则中的动作
- (FLEXingViewApplyResult)applyRule:(FLEXingRule *)rule toView:(UIView *)view;

/// 恢复已应用的可恢复动作（逆序）
- (BOOL)revertRule:(FLEXingRule *)rule forView:(UIView *)view needsReboot:(BOOL *)needsReboot;

/// 注册一个「视图出现时」的 L2/L3 规则，待匹配视图出现时自动触发
- (void)registerDeferredRule:(FLEXingRule *)rule;

/// 取消注册单条规则
- (void)unregisterDeferredRule:(FLEXingRule *)rule;

/// 清除所有已注册的延迟规则（热重载前调用）
- (void)unregisterAllDeferredRules;

@end

NS_ASSUME_NONNULL_END
