//
//  FLEXingRuleStore.h
//  FlexPatch — 规则持久化与内存快照
//
//  存储路线 A：ROOT_PATH_NS，与现有 .plist 同目录
//  本地规则：  com.roothide.flexpatch.rules.json
//  订阅缓存：  com.roothide.flexpatch.subscribed-rules.json
//  合并快照：  仅内存，执行期只读白名单字段（见 FLEXingRuleModel.h §3.2）
//

#import <Foundation/Foundation.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

/// 本地规则或订阅缓存发生变化时 Darwin 通知名
extern NSString * const FLEXingRulesChangedNotification;

/// 独立 App 内：从目标 App 沙盒导入规则、内存已更新后的本地通知名。
/// 注入侧写共享文件时也会发 Darwin 通知，但此时导入条数为 0，不会形成回环。
extern NSString * const FLEXingManagerRulesDidSyncNotification;

/// 注入侧：安装器完成一次热重载后广播，供 FLEX 菜单里的规则列表同步刷新。
extern NSString * const FLEXingRuleStoreDidReloadNotification;

// ─── 合并后的执行快照 ────────────────────────────────────────────────────────

@interface FLEXingRuleSnapshot : NSObject
/// 合并去重后、已过滤 bundleIdentifier + enabled + abiValidated 的规则列表
@property (nonatomic, readonly) NSArray<FLEXingRule *> *rules;
/// 快照生成时间（调试用）
@property (nonatomic, readonly) NSDate *createdAt;
+ (instancetype)snapshotWithRules:(NSArray<FLEXingRule *> *)rules;
@end

// ─── 采纳率历史（D13，双事件） ────────────────────────────────────────────────
// 与只记 deleted 的 action-history 完全分离：注入进程只写「自己进程容器」里的
// outcome-history.json，绝不 read-modify-write 共享 plist；管理 App 读取时扫描全部
// 容器镜像合并统计，因此不会出现两侧互相覆盖。

typedef NS_ENUM(NSInteger, FLEXingRuleOutcomeEvent) {
    FLEXingRuleOutcomeEventConfirmAd = 1,            // 用户确认是广告（清扫采纳）
    FLEXingRuleOutcomeEventConfirmFalsePositive = 2, // 用户显式确认误判
};

@interface FLEXingRuleOutcomeSummary : NSObject
@property (nonatomic, readonly) NSInteger confirmCount;
@property (nonatomic, readonly) NSInteger rejectCount;
/// 0~1；样本数 <2 时固定 0.5（中性），不放大单次误操作。
@property (nonatomic, readonly) CGFloat acceptanceRate;
@property (nonatomic, readonly) BOOL hasEnoughSamples;
@property (nonatomic, copy, readonly) NSString *summaryText;
@end

// ─── FLEXingRuleStore ────────────────────────────────────────────────────────

@interface FLEXingRuleStore : NSObject

+ (instancetype)sharedStore;

// ─── 本地规则 CRUD ────────────────────────────────────────────────────────────

/// 返回当前所有本地规则（内存副本，每次调用均为最新状态）
- (NSArray<FLEXingRule *> *)allLocalRules;

/// 仅返回指定 bundleIdentifier 的本地规则
- (NSArray<FLEXingRule *> *)localRulesForBundle:(NSString *)bundleID;

/// 添加或更新一条本地规则（以 ruleUUID 为键）；写入磁盘并发 Darwin 通知
- (BOOL)saveLocalRule:(FLEXingRule *)rule error:(NSError *__autoreleasing _Nullable *)error;

/// 批量写入，用于订阅合并后一次性刷新缓存
- (BOOL)saveLocalRules:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing _Nullable *)error;

/// 批量合并写入：按 ruleUUID 更新/追加，只做一次整表落盘和一次 Darwin 通知。
/// 批量添加规则时必须用这个，避免逐条写盘（每条都要序列化整表 + 写诊断）卡住主线程。
- (BOOL)saveLocalRulesMerged:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing _Nullable *)error;

/// 删除指定 ruleUUID 的本地规则
- (BOOL)deleteLocalRuleWithUUID:(NSString *)uuid error:(NSError *__autoreleasing _Nullable *)error;
/// 批量删除：一次内存过滤 + 一次落盘，避免逐条写盘导致卡顿。
- (BOOL)deleteLocalRulesWithUUIDs:(NSArray<NSString *> *)uuids error:(NSError *__autoreleasing _Nullable *)error;

// ─── 删除留痕（元素评分器的历史反馈） ─────────────────────────────────────────

/// 删除前调用，追加一条 deleted 记录。落盘失败不阻断删除。
- (void)recordDeletionForRule:(FLEXingRule *)rule;
/// 批量版本：一次落盘写完所有记录，避免批量删除时的重复 IO。
- (void)recordDeletionsForRules:(NSArray<FLEXingRule *> *)rules;
/// 该去重键在指定 bundle 下是否曾被删除过。
- (BOOL)wasEverDeletedForDeduplicationKey:(NSString *)deduplicationKey bundleID:(NSString *)bundleID;

/// 删除留痕文件路径
+ (NSString *)actionHistoryPath;
+ (NSArray<NSString *> *)actionHistoryPathCandidates;

// ─── 采纳率历史（D13，双事件）方法 ────────────────────────────────────────────
/// 追加一条采纳/误判事件。写入失败不阻断任何用户操作。
- (void)recordOutcomeForDeduplicationKey:(NSString *)deduplicationKey
                                bundleID:(NSString *)bundleID
                                   event:(FLEXingRuleOutcomeEvent)event;
/// 批量版本：一次落盘写完所有事件，清扫几十条规则时避免 N 次读改写。
- (void)recordOutcomesForDeduplicationKeys:(NSArray<NSString *> *)deduplicationKeys
                                  bundleID:(NSString *)bundleID
                                     event:(FLEXingRuleOutcomeEvent)event;
/// 按去重键汇总全部容器里的采纳率；无记录时返回样本数 0、比率 0.5 的中性结果。
- (FLEXingRuleOutcomeSummary *)outcomeSummaryForDeduplicationKey:(NSString *)deduplicationKey
                                                        bundleID:(NSString *)bundleID;
+ (NSString *)outcomeHistoryPath;
+ (NSArray<NSString *> *)outcomeHistoryPathCandidates;
+ (NSArray<NSString *> *)applicationContainerOutcomePaths;

// ─── 订阅缓存 ─────────────────────────────────────────────────────────────────

/// 写入订阅拉取结果缓存（整体替换，非增量）
- (BOOL)saveSubscribedRules:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing _Nullable *)error;

/// 读取订阅缓存（所有订阅源合并后的 raw 结果，不含本地规则）
- (NSArray<FLEXingRule *> *)allSubscribedRules;

// ─── 合并快照 ─────────────────────────────────────────────────────────────────

/// 生成指定 bundleIdentifier 的合并执行快照（本地 > 订阅，去重）
/// 执行期只调用此方法，不直接操作磁盘
- (FLEXingRuleSnapshot *)mergedSnapshotForBundle:(NSString *)bundleID;

/// 生成所有 bundle 的合并快照（构造期安装器用）
- (FLEXingRuleSnapshot *)mergedSnapshotForCurrentBundle;

/// 该 App 当前是否存在「启用中」的规则（合并快照口径，含订阅）。
/// 常驻模块（占位自愈 F6、信息流兜底隐藏）用它决定**该不该启动**：
/// 没有任何规则时，列表里不可能有「被我们藏出来的空白」，此时被判成空白的
/// 行只可能是 App 自己的骨架屏 / 懒加载 / 空状态占位。收掉这些行会打乱宿主的
/// 分页阈值与布局记账（中国移动 1.7.29 实测：零规则仍收行 → 继续下滑闪退）。
/// 注意：这个判断必须由「真正执行动作的模块」自己再做一次，不能只依赖调用方，
/// 否则任何一条新的调用路径都会绕开它。
- (BOOL)hasEnabledRulesForBundle:(NSString *)bundleID;

// ─── 展示用合并列表（本地 + 订阅，带来源与冲突标记）──────────────────────────

/// 返回「本地规则（原顺序）+ 订阅规则（按订阅源优先级）」。
/// 会填好每条规则的 displayOriginLabel / displayConflictNote / displayShadowed
/// 三个运行时字段（不持久化）。停用的规则、停用订阅源的规则也会返回，只是标记为
/// 未生效，调用方自行决定置灰方式。
/// 订阅优先级 = FLEXingSubscriptionManager 的数组顺序；本地永远高于全部订阅。
- (NSArray<FLEXingRule *> *)displayRulesForBundle:(NSString *)bundleID;

/// 订阅规则的全局统计（跨所有 App）：
/// total / effective / shadowedByLocal / shadowedByDuplicate / sourceDisabled / ruleDisabled。
- (NSDictionary<NSString *, NSNumber *> *)subscribedRuleStats;

/// 按订阅源拆分统计：subscriptionUUID → { total, effective, shadowed }。
- (NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *)subscribedRuleStatsBySubscription;

// ─── 已建规则索引（方法 / 类列表的「✎ 已建 N 条」标记） ────────────────────

/// 方法索引 key：「类名#selector#0/1」（1 = 类方法）。方法列表、批量去重统一用它。
FOUNDATION_EXPORT NSString *FLEXingRuleMethodIndexKey(NSString * _Nullable className,
                                                      NSString * _Nullable selector,
                                                      BOOL isClassMethod);

/// 该 bundle 下（本地 + 订阅）L1 规则按方法计数：FLEXingRuleMethodIndexKey → 条数。
/// 停用的规则也计入（避免重复建），只读内存，不碰磁盘。
- (NSDictionary<NSString *, NSNumber *> *)methodRuleCountsForBundle:(NSString *)bundleID;

/// 该 bundle 下（本地 + 订阅）全部规则按类名计数：类名 → 条数（含 L2/L3 视图规则）。
- (NSDictionary<NSString *, NSNumber *> *)classRuleCountsForBundle:(NSString *)bundleID;

// ─── 重载 ──────────────────────────────────────────────────────────────────

/// 从磁盘重新加载规则（本地 + 订阅缓存），更新内存状态
/// 收到 Darwin 通知时由 FLEXingRuleInstaller 调用
- (void)reloadFromDisk;

// ─── 路径 ─────────────────────────────────────────────────────────────────────

/// 主路径（jbroot 内）。仅用于展示，不一定可写。
+ (NSString *)localRulesPath;
+ (NSString *)subscribedRulesPath;

/// 实际读写的候选路径：jbroot 路径 + 未重写的真实 /var/mobile 路径。
/// 读取取修改时间最新的那份，写入取第一个可写的目录。
+ (NSArray<NSString *> *)localRulesPathCandidates;
+ (NSArray<NSString *> *)subscribedRulesPathCandidates;

/// 独立 App：注入进程只能把规则写进目标 App 自己的沙盒，这里把这些沙盒规则
/// 导入共享列表（按去重键合并），导入成功后删除沙盒副本。返回导入条数。
+ (NSUInteger)importRulesFromApplicationContainers;

/// 所有目标 App 容器里的规则文件路径（manager 侧扫描命中统计/诊断时复用）。
+ (NSArray<NSString *> *)applicationContainerRulePaths;

/// 解析 Flex3 的 patches.plist（patches → units → overrides）并转换为 L1 规则。
/// 不是 Flex3 格式时返回 nil；skipped 返回无法转换的单元数。
+ (nullable NSArray<FLEXingRule *> *)rulesFromFlex3PlistData:(NSData *)data
                                                    skipped:(NSUInteger *)skippedCount;

/// 同上，但返回诊断信息：
/// containers = 检查的容器路径数，files = 找到的规则文件数，imported = 导入条数，
/// persisted = 是否成功写入共享文件。用于「设置 → 数据与诊断」手动排查。
+ (NSDictionary<NSString *, id> *)importRulesFromApplicationContainersDetailed;

/// 把两侧所有候选路径、存在与否、规则数量一次性 log 出来，用于实机定位
/// 「FLEX 菜单保存的规则到底落到了哪条路径」。
+ (void)diagnosticDump;

/// 诊断文本（与 diagnosticDump 内容一致），供 App 内页面直接展示。
+ (NSString *)diagnosticReport;

/// 独立 App：读取所有目标 App 容器里的 com.roothide.flexpatch.diag.txt。
/// 注入侧没有日志查看工具，会把保存路径/结果写进这个文件带回来。
+ (NSArray<NSDictionary<NSString *, id> *> *)collectContainerDiagnostics;

/// 清理本进程、共享目录以及所有 App 容器里的诊断文件，返回删除数量。
+ (NSUInteger)clearAllDiagnosticFiles;

/// 先清理全部诊断文件，再写入一份最新的路径报告（重建）。
+ (void)rebuildDiagnosticFile;

/// 独立 App：逐个读取容器里的规则文件并尝试解析，用于区分
/// 「读不到文件」与「读到了但解析不出规则」。
+ (NSArray<NSDictionary<NSString *, id> *> *)probeContainerRuleFiles;

/// 独立 App：预先创建 jbroot 内的共享规则文件并放开权限。
/// 目标 App 容器受沙盒保护读不了，只能靠这份共享文件做双向同步。
+ (BOOL)prepareSharedRuleStorage;

/// 独立 App：对每条候选路径做建目录/写文件实测，输出结果文本。
+ (NSString *)writeTestReport;

@end

NS_ASSUME_NONNULL_END
