//
//  FLEXingAdCandidate.h
//  FlexPatch — 广告候选对象统一建模
//
//  批次 0｜决策层骨架：只做数据承载与证据登记，不创建规则、不执行任何动作、
//  不修改任何视图属性。对应设计文档 FLEXing_AdPriority_Design.md
//  §7.1 模块总表 / FLEXingAdCandidate / FLEXingAdEvidence。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

/// 一条独立证据：谁产出的、属于哪个等级、文字说明、对置信度的贡献分。
@interface FLEXingAdEvidence : NSObject

/// 证据等级（强/中/弱/负面），决定基础分区间，见设计文档 §4.2。
@property (nonatomic) FLEXingAdEvidenceLevel level;
/// 证据来源标签，用于诊断与 UI 展示，例如 "SDK" "Role" "Priors" "Negative"。
@property (nonatomic, copy) NSString *sourceTag;
/// 人类可读的证据说明，直接用于 UI 的 reasons 列表。
@property (nonatomic, copy) NSString *text;
/// 该证据对总置信度的加减分；正数为正面证据，负数为负面证据。
@property (nonatomic) NSInteger weight;

+ (instancetype)evidenceWithLevel:(FLEXingAdEvidenceLevel)level
                         sourceTag:(NSString *)sourceTag
                              text:(NSString *)text
                            weight:(NSInteger)weight;

@end

/// 统一广告候选对象：一次识别/决策流程中传递的唯一载体。
/// 视图引用一律 weak，不得强引用宿主视图（设计文档 §7.1 线程约束）。
@interface FLEXingAdCandidate : NSObject

@property (nonatomic, weak, nullable) UIView *view;
@property (nonatomic, copy) NSString *bundleID;

/// 由 FLEXingAdClassifier 写入；骨架阶段允许长期保持 None / Unknown，
/// 真正的场景与类型判定落在批次 1（FeedStructureAnalyzer）与批次 2
/// （LaunchLifecycleAnalyzer），此处不猜测。
@property (nonatomic) FLEXingAdType adType;
@property (nonatomic) FLEXingAdScenario scenario;

/// 已收集的全部证据，顺序即采集顺序。
@property (nonatomic, copy, readonly) NSArray<FLEXingAdEvidence *> *evidences;

/// 由 FLEXingAdClassifier 计算写入，0~100。
@property (nonatomic) NSInteger detectionConfidence;
/// 分类器识别到证据冲突（强证据与负面证据同时命中）时的说明；无冲突为 nil。
@property (nonatomic, copy, nullable) NSString *conflictNote;

/// 结构分析阶段（批次 1 / 2 的 FeedStructureAnalyzer / LaunchLifecycleAnalyzer）
/// 写入的控制对象 / 插入点描述；骨架阶段只声明字段，不负责填充。
@property (nonatomic, copy, nullable) NSString *controlObjectText;
@property (nonatomic, copy, nullable) NSString *insertionPointText;

/// 自由诊断备注，不参与持久化。
@property (nonatomic, copy, nullable) NSString *note;

+ (instancetype)candidateWithView:(nullable UIView *)view bundleID:(NSString *)bundleID;

- (void)addEvidence:(FLEXingAdEvidence *)evidence;
- (NSArray<FLEXingAdEvidence *> *)evidencesOfLevel:(FLEXingAdEvidenceLevel)level;
/// 是否同时存在强证据与负面证据（§4.2 冲突分支的前置判定）。
- (BOOL)hasConflictingEvidence;

@end

NS_ASSUME_NONNULL_END
