//
//  FLEXingAdClassifier.h
//  FlexPatch — 识别置信度计算与场景/类型判定
//
//  批次 0｜决策层骨架：只读既有识别信号（SDK 集成度、控制点角色、元素评分），
//  计算 FLEXingAdCandidate.detectionConfidence；不创建规则、不修改任何视图属性，
//  不新增 Hook。对应设计文档 §4.2 识别证据分级 / §4.4 D1~D3。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingAdCandidate.h"

@class FLEXingElementScore;
@class FLEXingSDKPresence;

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAdClassifier : NSObject

/// 纯计算：根据 candidate 已收集的证据，写入 detectionConfidence 与 conflictNote。
/// 不读取新证据、不修改 adType/scenario；可重复调用（幂等）。
/// 冲突钳制规则（§4.2）：同时存在 Strong 与 Negative 证据时，置信度钳制为
/// 不超过 59 并写入 conflictNote，强制转入探索模式（D9），而不是直接按高分执行。
+ (void)classifyCandidate:(FLEXingAdCandidate *)candidate;

/// 便捷构造：复用已存在的识别能力（FLEXingAdControlHeuristics 角色判定、
/// FLEXingElementScorer 五维评分、FLEXingAdSDKPresets 集成度）为给定视图组装
/// 证据并完成分级计算。selfScore / sdkPresences 建议复用已构建的
/// FLEXingSmartReport，避免重复计算；均可为 nil，为 nil 时跳过对应证据来源，
/// 不代表"证据不存在"（与设计文档"取不到≠不存在"的原则一致）。
+ (FLEXingAdCandidate *)candidateFromView:(nullable UIView *)view
                                  bundleID:(NSString *)bundleID
                                 selfScore:(nullable FLEXingElementScore *)selfScore
                              sdkPresences:(nullable NSArray<FLEXingSDKPresence *> *)sdkPresences;

@end

NS_ASSUME_NONNULL_END
