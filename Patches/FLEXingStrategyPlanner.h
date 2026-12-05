//
//  FLEXingStrategyPlanner.h
//  FlexPatch — 策略优先级链排序与准入评估（骨架）
//
//  批次 0｜决策层骨架：只产出"建议性"的 FLEXingAdStrategyPlan 列表，供 UI 展示与
//  用户逐条确认；本类不生成 FLEXingRule、不调用任何 Hook/视图 API、不做任何自动
//  执行。真正把某一条策略落地为规则，是批次 1~3 分别接通信息流数据层（F0~F4）、
//  启动广告控制层（S0~S2）、布局兜底与验证闭环（§6.3 F5、§10）的工作。
//  对应设计文档 §4.3 执行安全度准入表 / §4.4 决策流程 / §5.2 / §6.3 优先级链。
//

#import <Foundation/Foundation.h>
#import "FLEXingAdCandidate.h"

NS_ASSUME_NONNULL_BEGIN

/// 一条有序的策略建议（S0~S4 启动广告 / F0~F6 信息流广告）。
@interface FLEXingAdStrategyPlan : NSObject

@property (nonatomic) FLEXingAdStrategyRank rank;
@property (nonatomic, copy) NSString *title;              // 例如 "F1 · 过滤数据源数组广告条目"
@property (nonatomic) FLEXingAdExecutionSafety safety;     // 本条在"未结合具体准入上下文"时的默认档位
@property (nonatomic, copy) NSString *prerequisiteText;    // 准入条件清单（人类可读）
@property (nonatomic, copy) NSString *expectedEffectText;
@property (nonatomic, copy) NSString *residualEffectText;  // 可能遗留的问题
@property (nonatomic, copy) NSString *riskText;
/// 本条失败后应当降级到的下一条 rank；FLEXingAdStrategyRankNone 表示已到链尾（视图层兜底）。
@property (nonatomic) FLEXingAdStrategyRank fallbackRank;

+ (instancetype)planWithRank:(FLEXingAdStrategyRank)rank
                        title:(NSString *)title
                       safety:(FLEXingAdExecutionSafety)safety
             prerequisiteText:(NSString *)prerequisiteText
           expectedEffectText:(NSString *)expectedEffectText
           residualEffectText:(NSString *)residualEffectText
                     riskText:(NSString *)riskText
                 fallbackRank:(FLEXingAdStrategyRank)fallbackRank;

@end

/// 准入评估的输入信号（§4.3 Q1~Q8）。骨架阶段由调用方按已知信息填写。
/// 约定：每个属性 YES 表示"该项准入条件已满足"；信息不足（原设计里的
/// "取不到"）与"明确不满足"一律填 NO —— 取不到不等于不存在，但在骨架阶段
/// 一律按更保守的分支处理，避免过早放行执行。
@interface FLEXingAdAdmissionContext : NSObject
@property (nonatomic) BOOL targetBelongsToCurrentAppImage;    // Q1
@property (nonatomic) BOOL methodSignatureInWhitelist;         // Q2
@property (nonatomic) BOOL canLocateDataSourceAndSection;      // Q3（仅结构性修改需要）
@property (nonatomic) BOOL countMatchesDataSourceLength;       // Q4
@property (nonatomic) BOOL hasRecoverablePath;                 // Q5
@property (nonatomic) BOOL noConflictWithEnabledRule;          // Q6
@property (nonatomic) BOOL withinLaunchWindowScopeAllowed;     // Q7
@property (nonatomic) BOOL userConfirmed;                      // Q8（最终门禁）
@end

@interface FLEXingStrategyPlanner : NSObject

/// 对单个上下文计算整体执行安全度（§4.3 汇总规则）：
///   Q1/Q2/Q4 任一不满足 → Blocked；
///   无 Blocked 但 Q3/Q5/Q6/Q7 存在不满足 → Conditional；
///   全部满足但 Q8（用户确认）未满足 → 仍为 Conditional（不允许绕过确认）；
///   全部满足且 Q8 满足 → Pass。
+ (FLEXingAdExecutionSafety)executionSafetyForContext:(FLEXingAdAdmissionContext *)context;

/// 启动广告场景的屏蔽优先级链（S0~S4，固定顺序，§5.2）。
+ (NSArray<FLEXingAdStrategyPlan *> *)launchStrategyChain;

/// 信息流广告场景的屏蔽优先级链（F0~F6，固定顺序，§6.3）。
+ (NSArray<FLEXingAdStrategyPlan *> *)feedStrategyChain;

/// 按候选的 scenario 选择对应的链；Unknown 场景返回空数组（不猜测）。
+ (NSArray<FLEXingAdStrategyPlan *> *)strategyChainForCandidate:(FLEXingAdCandidate *)candidate;

@end

NS_ASSUME_NONNULL_END
