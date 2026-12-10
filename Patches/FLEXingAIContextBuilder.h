//
//  FLEXingAIContextBuilder.h
//  FlexPatch — 完整当前界面树 + 运行时类目录（分阶段安全采集）
//
//  采集全程在主线程按批次切分并让出 runloop，支持实时进度与取消；
//  对 ivar 只做「声明式」读取，绝不解引用任意对象指针，避免野指针 SIGBUS。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingAICaptureIntent.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, FLEXingAICapturePhase) {
    FLEXingAICapturePhasePreparing = 0,
    FLEXingAICapturePhaseViewTree,
    FLEXingAICapturePhaseObjectGraph,
    FLEXingAICapturePhaseClassIndex,
    FLEXingAICapturePhaseClassDetails,
    /// 可选阶段：类引用图（ivar / property / 方法签名）。phase 仅在进程内用于进度显示，不持久化。
    FLEXingAICapturePhaseClassReferences,
    FLEXingAICapturePhaseFinalizing,
};

@interface FLEXingAIContextBundle : NSObject
@property (nonatomic, copy) NSString *captureId;
/// 单文件导出的完整根对象；包含 capture、intent、focus、viewTree、objectGraph、runtime、existingRules、ruleGuide，
/// 以及 schemaVersion 3 新增的 evidenceSummary、evidenceFusion、listStructures、dataFlow、lifecycle、
/// controlChains、ruleEffects（旧字段全部保留，兼容 schemaVersion 2 的读取方）。
@property (nonatomic, strong) NSDictionary *rootObject;
/// rootObject 的 JSON 数据，由 +dataForBundle: 生成。
@property (nonatomic, strong) NSData *analysisData;
@property (nonatomic) NSUInteger nodeCount;
@property (nonatomic) NSUInteger methodCount;
@property (nonatomic) NSUInteger classCount;
@property (nonatomic) NSUInteger loadedClassCount;
@property (nonatomic) NSUInteger objectCount;
@property (nonatomic) NSUInteger estimatedTokens;
/// 是否因预算上限或用户取消而提前结束（采集结果仍可用）。
@property (nonatomic) BOOL truncated;
@property (nonatomic) BOOL cancelled;
@property (nonatomic, copy) NSArray<NSString *> *limitNotes;
@property (nonatomic) NSUInteger elapsedMilliseconds;
@end

typedef void (^FLEXingAICaptureProgressBlock)(FLEXingAICapturePhase phase,
                                              NSUInteger done,
                                              NSUInteger total,
                                              NSString *message);
typedef BOOL (^FLEXingAICaptureCancelBlock)(void);
typedef void (^FLEXingAICaptureCompletionBlock)(FLEXingAIContextBundle *bundle);

@interface FLEXingAIContextBuilder : NSObject

/// 必须在主线程调用。采集按批次切分并让出主线程，进度与取消均可实时生效；
/// 取消时仍会组装已采集部分并返回 bundle（cancelled = YES）。completion 在主线程回调一次。
+ (void)buildBundleWithIntent:(FLEXingAICaptureIntent *)intent
                     progress:(nullable FLEXingAICaptureProgressBlock)progress
                    cancelled:(nullable FLEXingAICaptureCancelBlock)cancelled
                   completion:(FLEXingAICaptureCompletionBlock)completion;

/// 多阶段采集：在广告出现前记录一份轻量「生命周期基线」（视图类计数、VC、列表行数、可见 Cell）。
/// 之后导出的分析包会在 lifecycle.diff 中给出与最近一份快照的差异。必须在主线程调用；返回快照摘要。
+ (NSDictionary *)recordLifecycleBaselineWithLabel:(nullable NSString *)label;

/// 可在后台线程调用：紧凑 JSON 序列化，并回填 analysisData / estimatedTokens。
+ (NSData *)dataForBundle:(FLEXingAIContextBundle *)bundle;

@end

NS_ASSUME_NONNULL_END
