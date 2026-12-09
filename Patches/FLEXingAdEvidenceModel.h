//
//  FLEXingAdEvidenceModel.h
//  FlexPatch — 全局广告探索 · 多维证据模型（批次 4b，2026-12-07）
//
//  承载 FLEXing_GlobalAdScout_ScoringUpgrade_Design.md §6 登记的全部新增标识符：
//    · 7+1 个新 dimension key（13 个加权维度，D14 为硬闸门不参与求和）
//    · FLEXingAdClassFingerprints     统一类名/SDK 词表（带来源标注）
//    · FLEXingAdTemplateComposition   内部元素配方表
//    · FLEXingAdStandardSizeTable     标准广告位尺寸表
//    · FLEXingNavigationObservationSession  D7/D8/D9 深度扫描观察窗
//    · FLEXingAdOutcomeHistoryRecord / Summary    D13 双事件历史
//    · FLEXingAdDimensionEvidence     §4.1 组权重合成器
//
//  总分升级（用户 2026-12-07 确认）：FLEXingElementScore.totalScore 直接改按
//  §4.1 的 14 维组权重公式计算，不再保留旧 5 维求和；4 处下游阈值随新分档
//  （0~29 证据不足 / 30~59 疑似 / 60~79 较高概率 / 80~100 高置信）同步重新校准，
//  分档语义等价、功能照常。dimensionScores 保留原有 5 个 key 且算法不变（UI 向后
//  兼容读取），另补 8 个新 key；所有维度值统一为 0~1，中性 0.5。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// ─── 分档阈值（§4.2）──────────────────────────────────────────────────────
// totalScore 改用 14 维组权重后，下游原本散落的 40 / 60 魔数统一按新分档重新校准：
// 30 = 「疑似，继续观察」起点（弱证据可补充）、60 = 「较高概率」起点（关键点）、
// 80 = 「高置信度」起点。四处下游一律引用这些常量，避免阈值再次漂移。
extern CGFloat const FLEXingAdScoreThresholdSuspect;     // 30
extern CGFloat const FLEXingAdScoreThresholdKeyPoint;    // 60
extern CGFloat const FLEXingAdScoreThresholdRecommend;   // 80

// ─── 新增 dimension key ─────────────────────────────────────────────────────
// 旧 5 个 key 仍在 FLEXingElementScorer.h：text(D10) / class(D1) / area(D3)
// / interaction(D12) / history(D13)。以下 8 个补齐 13 个加权维度：
// D11 的 SDK 指纹原方案并入 D1，此处单独成 key 以便 14 维明细可逐项核对。
extern NSString * const FLEXingElementScoreDimensionComposition;           // D2
extern NSString * const FLEXingElementScoreDimensionWindowLevel;           // D4
extern NSString * const FLEXingElementScoreDimensionSubtreeShape;          // D5
extern NSString * const FLEXingElementScoreDimensionSiblingRecurrence;     // D6
extern NSString * const FLEXingElementScoreDimensionNavigationPersistence; // D7
extern NSString * const FLEXingElementScoreDimensionLifecycleTiming;       // D8
extern NSString * const FLEXingElementScoreDimensionCrossPageRecurrence;   // D9
extern NSString * const FLEXingElementScoreDimensionSDKFingerprint;        // D11

// ─── 保护闸门等级（D14，不参与加权求和，只钳制总分） ─────────────────────────
typedef NS_ENUM(NSInteger, FLEXingAdProtectionLevel) {
    FLEXingAdProtectionLevelNone = 0,
    FLEXingAdProtectionLevelBusinessPositive = 1,  // 业务正向词 → 钳制 ≤40
    FLEXingAdProtectionLevelProtected = 2,         // 保护名单精确类 → 钳制 ≤15
};

// ─── 历史事件类型（D13） ────────────────────────────────────────────────────
typedef NS_ENUM(NSInteger, FLEXingAdOutcomeEventType) {
    FLEXingAdOutcomeEventConfirmAd = 1,            // 用户确认是广告（清扫采纳）
    FLEXingAdOutcomeEventConfirmFalsePositive = 2, // 用户显式确认误判
};

#pragma mark - FLEXingAdClassFingerprints

/// 词表来源位掩码。默认查询按调用方指定的来源子集过滤，保证既有判断结果零漂移；
/// 14 维新模型可用 `FLEXingAdClassFingerprintSourceAll` 做跨来源合并查询。
typedef NS_OPTIONS(NSUInteger, FLEXingAdClassFingerprintSource) {
    FLEXingAdClassFingerprintSourcePriors = 1 << 0,  // FLEXingElementPriors 的 ad 前后缀
    FLEXingAdClassFingerprintSourceSDK    = 1 << 1,  // FLEXingAdSDKPresets 的 17 组预设
    FLEXingAdClassFingerprintSourceScout  = 1 << 2,  // 探索侧的类名弱证据子串
    FLEXingAdClassFingerprintSourceAll    = 0x7,
};

@interface FLEXingAdClassFingerprints : NSObject
/// 该类名是否命中指定来源的词表。name 为空恒为 NO。
+ (BOOL)className:(nullable NSString *)name
   matchesSources:(FLEXingAdClassFingerprintSource)sources;
/// 命中时返回来源名称（Priors / SDK / Scout），未命中返回 nil。
+ (nullable NSString *)sourceNameForClassName:(nullable NSString *)name;
/// SDK 预设的类名/方法级证据名称；透传 FLEXingAdSDKPresets，不重复维护名单。
+ (nullable NSString *)sdkNameForClassName:(nullable NSString *)name;
/// 返回指定来源的原始 token 列表（小写子串）。探索侧的 FLEXingScoutAdClassTokens
/// 已改为调用本方法，实现「唯一真源」，避免两份名单各自维护导致 P7 漏判。
+ (NSArray<NSString *> *)tokensForSource:(FLEXingAdClassFingerprintSource)source;
/// 统一词表登记项数量（诊断用）。
+ (NSUInteger)registeredTokenCount;
@end

#pragma mark - FLEXingAdTemplateComposition

/// D2 的广告模板「配方」。纯描述对象，不做运行时判定。
@interface FLEXingAdTemplateComposition : NSObject
@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly) NSArray<NSString *> *subviewTypeNames;
@property (nonatomic, readonly) BOOL requiresTopRightClose;
@property (nonatomic, readonly) BOOL requiresBadgeText;
@property (nonatomic, readonly) BOOL requiresCountdown;
@property (nonatomic, readonly) BOOL requiresSingleWebView;
@property (nonatomic, readonly) BOOL requiresBareImageSlot;
/// 证据等级：1 = 强配方，2 = 中配方（§3.2）。
@property (nonatomic, readonly) NSInteger evidenceLevel;
+ (NSArray<FLEXingAdTemplateComposition *> *)builtinTemplates;
@end

#pragma mark - FLEXingAdStandardSizeTable

@interface FLEXingAdStandardSizeTable : NSObject
/// 320×50 / 300×250 / 320×480 / 全屏（按屏幕点数换算），允许 ±tolerance pt。
+ (BOOL)isStandardAdSlotForSize:(CGSize)size
                      tolerance:(CGFloat)tolerance
                    screenSize:(CGSize)screenSize;
/// 导航栏 44/88、TabBar 49/83、状态栏等系统高度 → 与标准位互斥的降权依据。
+ (BOOL)isSystemUIHeight:(CGFloat)height;
+ (NSArray<NSValue *> *)standardSizesForScreenSize:(CGSize)screenSize;
@end

#pragma mark - FLEXingAdOutcomeHistoryRecord / Summary

@interface FLEXingAdOutcomeHistoryRecord : NSObject
@property (nonatomic, copy) NSString *deduplicationKey;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic) FLEXingAdOutcomeEventType eventType;
@property (nonatomic) NSTimeInterval timestamp;
+ (nullable instancetype)recordFromDictionary:(nullable NSDictionary *)dictionary;
- (NSDictionary *)dictionaryValue;
@end

@interface FLEXingAdOutcomeSummary : NSObject
@property (nonatomic) NSInteger confirmCount;
@property (nonatomic) NSInteger rejectCount;
/// 0~1；样本数 <2 时固定 0.5（中性），不放大单次误操作。
@property (nonatomic) CGFloat acceptanceRate;
@property (nonatomic) BOOL hasEnoughSamples;
@property (nonatomic, copy, readonly) NSString *summaryText;
@end

#pragma mark - FLEXingNavigationObservationSession

/// D7/D8/D9 共用的深度扫描观察窗。
/// 由用户在探索页手动触发，默认 45 秒、0.5 秒一次低频采样，最多 120 轮；
/// 超时 / 页面关闭 / 用户停止后立即解除，不挂 NSTimer、不 swizzle、不留常驻监听。
/// 全部工作在主线程串行执行，单轮有「视图数 / 深度 / 文本节点」三重硬预算。
@interface FLEXingNavigationObservationSession : NSObject
@property (nonatomic, readonly) NSTimeInterval startedAt;
@property (nonatomic, readonly) NSTimeInterval duration;
@property (nonatomic, readonly) BOOL active;
@property (nonatomic, readonly) BOOL completed;
@property (nonatomic, readonly) NSInteger sampleCount;
@property (nonatomic, readonly) NSInteger observedFingerprintCount;

- (instancetype)initWithDuration:(NSTimeInterval)duration;

/// 启动采样链。tick 在主线程每轮触发一次，可用于刷新页头进度；
/// completion 在超时或 stop 后恰好触发一次。重复 start 无效。
- (void)startWithSampleInterval:(NSTimeInterval)interval
                           tick:(nullable void (^)(FLEXingNavigationObservationSession *session))tick
                     completion:(nullable void (^)(FLEXingNavigationObservationSession *session))completion;
/// 立即停止；已停止时为空操作。
- (void)stop;

/// 单轮采样：枚举所有非 FLEX 窗口的视图树，登记指纹、宿主 VC、倒计时数字与生灭事件。
/// 返回本轮扫描到的视图数（供页头展示）。
- (NSInteger)observeWindows:(nullable NSArray<UIWindow *> *)windows maxViews:(NSInteger)maxViews;

/// 该指纹出现过的不同宿主 VC 类数量（原始计数，诊断用）。
- (NSInteger)hostPageCountForFingerprint:(nullable NSString *)fingerprint;
/// 至少两个宿主 VC 类互不为继承关系时才返回 YES（D9 严格口径）。
- (BOOL)hasIndependentHostPagesForFingerprint:(nullable NSString *)fingerprint;
/// 该指纹的宿主 VC 类名集合（用于「类名不同且无继承关系」复核）。
- (NSSet<NSString *> *)hostPageClassesForFingerprint:(nullable NSString *)fingerprint;
/// 观察窗内出现过「消失后重新出现」的广告位重载模式（D7）。
- (BOOL)didDisappearAndReappearForFingerprint:(nullable NSString *)fingerprint;
/// 观察窗内倒计时数字递减（D8）。
- (BOOL)didCountdownDecreaseForFingerprint:(nullable NSString *)fingerprint;
/// 观察窗内出现过无交互的自动消失（D8 弱证据）。
- (BOOL)didAutoDisappearForFingerprint:(nullable NSString *)fingerprint;
/// 观察窗覆盖到的不同宿主 VC 类总数（<2 时 D7/D9 记「未采集」）。
- (NSInteger)observedHostPageCount;
- (NSArray<NSString *> *)observedFingerprints;
- (NSString *)summaryText;
@end

/// 由视图生成 D7/D9 使用的稳定指纹：类名 + 相对位置档位 + 尺寸档位。
/// 独立导出，便于探索侧与评分器用同一口径查询观察窗结果。
NSString *FLEXingAdFingerprintForView(UIView *view, UIWindow *window);

#pragma mark - FLEXingAdDimensionEvidence（§4.1 组权重合成器）

/// 13 个加权维度的取值容器。未采集的维度传 nil（不参与求和、不计 0 分）。
@interface FLEXingAdDimensionEvidence : NSObject
/// key → NSNumber(0~1)。允许缺省；缺省维度视为「未采集」。
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *values;
/// D1/D11 同源重叠时互斥取高，避免同一证据被重复加权。
@property (nonatomic) BOOL classSDKOverlap;
/// D2 命中的是「单 WebView」配方且 D10/D11 均无广告语义/SDK 证据 → 该条降权 50%。
@property (nonatomic) BOOL webViewWithoutSemantic;
/// D6「页面内独一份」+ D9「跨页面复现」同时命中 → D9 组内权重上浮 10 个百分点。
@property (nonatomic) BOOL soloSiblingAndCrossPage;
/// D11 命中 SDK 方法级证据（强证据）时，D14 的业务正向钳制可豁免。
/// D14 业务正向钳制豁免：只要当前类/祖先类命中 SDK 类指纹即可，不等同于方法已被调用。
@property (nonatomic) BOOL sdkClassOrIntegrationEvidence;
/// D14 硬闸门等级。
@property (nonatomic) FLEXingAdProtectionLevel protectionLevel;

/// §4.1 组权重 + §4.3 权重再分配 + §4.4 乘数修正后的 0~100 总分。
- (CGFloat)synthesizedScore;
/// 参与本次合成的有效权重（诊断/UI 展示用）。
- (NSDictionary<NSString *, NSNumber *> *)effectiveGroupWeights;
/// 合成过程中的可读说明（未采集提示、权重再分配、硬闸门等）。
- (NSArray<NSString *> *)synthesisReasons;
/// 全部 13 个加权维度 key（顺序固定，供 UI 逐项展示）。
+ (NSArray<NSString *> *)allDimensionKeys;
/// 维度 key → 中文名。
+ (NSString *)displayNameForDimension:(NSString *)key;
@end

NS_ASSUME_NONNULL_END
