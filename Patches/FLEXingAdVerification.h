//
//  FLEXingAdVerification.h
//  FlexPatch — 执行后验证与降级链（批次 3）
//
//  对应设计文档 §10.1 验证项与结果分级 / §10.2 降级链。
//  本模块只做"观察 + 判定"，不执行任何新的屏蔽动作，也不修改任何视图属性；
//  唯一会产生副作用的地方是：当判定为 Crashed 时，转发给已有的
//  FLEXingLaunchGuard（复用现有崩溃兜底逻辑，不新增独立的崩溃检测）。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"
#import "FLEXingStrategyPlanner.h"

NS_ASSUME_NONNULL_BEGIN

/// 单项验证结果（§10.1 表格的一行）。
@interface FLEXingAdVerificationItem : NSObject
@property (nonatomic, copy) NSString *title;      // 例如 "广告视觉消失"
@property (nonatomic) FLEXingAdVerificationResult result;
@property (nonatomic, copy) NSString *detailText; // 具体依据
@end

/// 一次验证的完整报告。
@interface FLEXingAdVerificationReport : NSObject
@property (nonatomic, copy) NSArray<FLEXingAdVerificationItem *> *items;
/// 按 §10.1 汇总规则计算的整体结果。
@property (nonatomic, readonly) FLEXingAdVerificationResult overallResult;
@property (nonatomic, copy, nullable) NSString *summaryText;
@end

@interface FLEXingAdVerification : NSObject

/// 对已应用到某个具体视图的规则做最佳努力的自动验证。
/// 这是"观察当前状态"，不是"运行一次完整的人工测试流程"——例如"主页是否正常显示"
/// 这类需要用户亲自确认的验证项，这里只能基于 view.window / 宿主稳定性等代理
/// 信号给出参考判定，仍建议用户亲眼确认后再决定是否保留规则。
+ (FLEXingAdVerificationReport *)verifyRule:(FLEXingRule *)rule
                               appliedToView:(nullable UIView *)view
                                    bundleID:(NSString *)bundleID;

/// §10.2 降级链：给定当前策略等级与验证结果，计算下一步应该做什么。
/// - Pass → 保持当前等级，不降级；
/// - Partial → 保留当前规则，同时给出下一等级作为候选（由调用方决定是否追加）；
/// - Fail → 应卸载当前规则并尝试 fallbackRank；
/// - Crashed → 应卸载当前规则，交由 FLEXingLaunchGuard 的既有崩溃兜底处理，
///   本轮不再自动降级（§10.2："转 D8，UI 明确写出"）。
typedef NS_ENUM(NSInteger, FLEXingAdDowngradeAction) {
    FLEXingAdDowngradeActionKeep = 0,
    FLEXingAdDowngradeActionKeepAndSuggestNext,
    FLEXingAdDowngradeActionUninstallAndFallback,
    FLEXingAdDowngradeActionUninstallAndStop,
};

+ (FLEXingAdDowngradeAction)downgradeActionForRank:(FLEXingAdStrategyRank)currentRank
                                             result:(FLEXingAdVerificationResult)result;

@end

NS_ASSUME_NONNULL_END
