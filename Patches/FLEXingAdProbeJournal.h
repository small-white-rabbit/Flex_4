//
//  FLEXingAdProbeJournal.h
//  FlexPatch — 广告反事实探针 · 跨进程台账
//
//  探针要在「多次冷启动」之间记住自己走到哪一步，否则重启一次就回到起点。
//  本模块只做持久化与状态存取，不执行任何干预、不接触视图、不发通知。
//
//  存储：Library/Preferences/com.github.devnoname120.flexing.adprobe.plist
//  （与 FLEXingLaunchAdTerminator 的崩溃台账同目录同口径，原子写盘）
//
//  崩溃闸：每次武装前写 pending=YES / stable=NO，到达观察终点后写 stable=YES。
//  下次启动读到「pending 还开着、stable 还是 NO」就说明上次没活到终点，
//  该步骤直接判 Crashed 并永久进黑名单——这一层不依赖任何第三方崩溃上报。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 本轮走到哪个阶段。全部状态都在盘上，冷启动后原样恢复。
typedef NS_ENUM(NSInteger, FLEXingAdProbeStage) {
    FLEXingAdProbeStageIdle = 0,
    /// 不装任何干预：先确认「这个 App 这次本来真的会出开屏广告」。
    /// 没有这一步，"没有广告"就会被误判成"干预成功"。
    FLEXingAdProbeStageBaseline,
    /// 装第 cursor 条干预，看广告是否消失。
    FLEXingAdProbeStageProbe,
    /// 已成功一次，再装一次确认可复现（跨启动 A/B 的 A）。
    FLEXingAdProbeStageConfirmArm,
    /// 再关掉，确认「没有它广告就回来」（跨启动 A/B 的 B，证明必要性）。
    FLEXingAdProbeStageConfirmOff,
    FLEXingAdProbeStageDone,
    /// 供给枯竭：连续多次连广告意图都没有，暂停而不是判成功。
    FLEXingAdProbeStageSuspended,
};

typedef NS_ENUM(NSInteger, FLEXingAdProbeStepState) {
    FLEXingAdProbeStepStatePending = 0,
    FLEXingAdProbeStepStateFailed,
    FLEXingAdProbeStepStateSucceeded,
    FLEXingAdProbeStepStateCrashed,
    /// 干预不可逆（revert 需要重启），该实例已污染，本步骤结果不可信。
    FLEXingAdProbeStepStateDirty,
};

/// 干预类型（写进 steps 字典的 kind 字段）
typedef NS_ENUM(NSInteger, FLEXingAdProbeKind) {
    /// L2 · 倒计时归零：走 FLEXingLaunchAdTerminatorFinishSplash 的 S2→S1 链
    FLEXingAdProbeKindFinishCountdown = 0,
    /// L2 · 点击广告区内文案像「跳过 / 关闭」的可交互控件
    FLEXingAdProbeKindActivateSkipControl,
    /// L1 · 把某个 bool 属性置 NO（跳过 / 可关闭 / 自动关闭）
    FLEXingAdProbeKindBoolFlip,
    /// L1 · 广告插入点条件跳过（跳过原实现并返回 NO / nil）
    FLEXingAdProbeKindSkipInsertion,
    /// L1 · 广告请求 / 加载方法返回 nil（不拉广告）
    FLEXingAdProbeKindReturnNil,
    /// L1 · 广告请求 / 加载方法完全跳过
    FLEXingAdProbeKindSkipMethod,
};

@interface FLEXingAdProbeJournal : NSObject

+ (instancetype)sharedJournal;

/// 磁盘路径（仅展示 / 诊断）
+ (NSString *)filePath;

/// 从盘上重读；同时结算「上次启动是否没走到终点」。
- (void)reloadFromDisk;
- (BOOL)save;
- (void)resetForBundle:(nullable NSString *)bundleID;

// ─── 阶段 ────────────────────────────────────────────────────────────────────
/// 台账当前记录的 bundleID；空表示台账从未初始化。
@property (nonatomic, copy, readonly) NSString *bundleID;
/// 台账里有没有 bundleID（没有就是第一次跑，不算「别的 App 的账」）。
@property (nonatomic, readonly) BOOL bundleIDMatches;
- (BOOL)bundleIDIs:(nullable NSString *)bundleID;

@property (nonatomic, readonly) FLEXingAdProbeStage stage;
@property (nonatomic, readonly) NSInteger cursor;
/// 本次启动要装第几条干预；-1 = 不装（基线 / 已关掉）。
@property (nonatomic, readonly) NSInteger armIndex;
- (void)setStage:(FLEXingAdProbeStage)stage;
- (void)setCursor:(NSInteger)cursor;
- (void)setArmIndex:(NSInteger)armIndex;
- (void)startNewRound;

// ─── 计划 ────────────────────────────────────────────────────────────────────
@property (nonatomic, readonly) NSArray<NSDictionary<NSString *, id> *> *steps;
- (void)setSteps:(NSArray<NSDictionary<NSString *, id> *> *)steps;
- (nullable NSDictionary<NSString *, id> *)armedStep;

// ─── 基线 ────────────────────────────────────────────────────────────────────
/// 上一次基线轮是否真的看到了开屏广告（"本来有广告"的唯一依据）。
@property (nonatomic, readonly) BOOL baselinePresent;
@property (nonatomic, readonly) BOOL baselineChecked;
- (void)setBaselinePresent:(BOOL)present;

// ─── 结果 ────────────────────────────────────────────────────────────────────
- (void)noteStepResultAtIndex:(NSInteger)index
                        state:(FLEXingAdProbeStepState)state
                         note:(nullable NSString *)note;
- (nullable NSDictionary *)resultAtIndex:(NSInteger)index;
@property (nonatomic, readonly) NSInteger verifiedCount;
@property (nonatomic, readonly) NSInteger giveupCount;
- (void)noteVerified;
- (void)noteGiveup;

// ─── 预算 ────────────────────────────────────────────────────────────────────
/// 单轮 / 每小时 / 每天三重上限，避免把服务端开屏频次刷爆。
- (BOOL)canSpendColdLaunch;
- (void)spendColdLaunch;
@property (nonatomic, readonly) NSInteger launchesToday;
@property (nonatomic, readonly) NSInteger launchesThisHour;
@property (nonatomic, readonly) NSInteger launchesThisRound;

// ─── 供给枯竭 ─────────────────────────────────────────────────────────────────
@property (nonatomic, readonly) NSInteger noSupplyStreak;
- (void)noteNoSupply;
- (void)noteSupply;
@property (nonatomic, readonly) BOOL isSuspended;

// ─── 熔断 ────────────────────────────────────────────────────────────────────
- (BOOL)isStepBlacklisted:(NSDictionary<NSString *, id> *)step;
- (void)blacklistStep:(NSDictionary<NSString *, id> *)step reason:(nullable NSString *)reason;
@property (nonatomic, readonly) NSArray<NSString *> *blacklist;

// ─── 崩溃闸 ───────────────────────────────────────────────────────────────────
/// 武装前写 dispatch；终点写 stable。下次读盘时结算。
- (void)markLaunchPending;
- (void)markLaunchStable;
/// 上次启动是不是「写了 pending 却没到 stable」。
@property (nonatomic, readonly) BOOL lastLaunchHung;

- (NSString *)statusText;
- (NSDictionary<NSString *, id> *)summary;
- (NSString *)reportText;

@end

NS_ASSUME_NONNULL_END
