//
//  FLEXingRuleStore.h
//  FlexPatch — 规则持久化与内存快照
//
//  存储路线 A：ROOT_PATH_NS，与现有 .plist 同目录
//  规则文件：  com.roothide.flexpatch.rules.json
//  合并快照：  仅内存，执行期只读白名单字段（见 FLEXingRuleModel.h §3.2）
//

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

/// 本地规则发生变化时 Darwin 通知名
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
/// 按 UUID 返回 store 内存里的最新规则对象（不存在返回 nil）。
/// 编辑字段（置顶 / 动作 / 复制）或落盘前应先用它取最新对象，不要回写 UI 手里的旧快照。
- (nullable FLEXingRule *)localRuleWithUUID:(NSString *)uuid;

/// 添加或更新一条本地规则（以 ruleUUID 为键）；写入磁盘并发 Darwin 通知
- (BOOL)saveLocalRule:(FLEXingRule *)rule error:(NSError *__autoreleasing _Nullable *)error;

/// 批量写入，用于批量导入后一次性刷新缓存
- (BOOL)saveLocalRules:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing _Nullable *)error;

/// 批量合并写入：按 ruleUUID 更新/追加，只做一次整表落盘和一次 Darwin 通知。
/// 批量添加规则时必须用这个，避免逐条写盘（每条都要序列化整表 + 写诊断）卡住主线程。
- (BOOL)saveLocalRulesMerged:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing _Nullable *)error;

/// 按 UUID 批量设置启用状态：只改内存，立即生效，不写盘（配合 schedulePersistAfter: 使用）。
/// 必须传 UUID 而不是规则对象：调用方手里的对象可能来自旧快照，直接整条回写会把
/// 之后发生的单条修改覆盖掉（表现为「批量启停偶尔有一条反着来」）。返回实际改动条数。
- (NSUInteger)applyEnabled:(BOOL)enabled toRulesWithUUIDs:(NSArray<NSString *> *)uuids;

/// 同一批里同时启用 / 停用：同一把锁、单次扫描、单个变更代次，适合大批量二分测试。
/// 两组 UUID 不应重叠；若调用方传入重叠项，以 enabledIDs 为准。
- (NSUInteger)applyEnabledRuleIDs:(NSArray<NSString *> *)enabledIDs
                  disabledRuleIDs:(NSArray<NSString *> *)disabledIDs;

/// 按 bundleIdentifier 批量设置启用状态（「启用 / 关闭全部规则」入口专用）。
/// 直接在 store 内存里遍历，不依赖调用方手里那份列表的 UUID，页面数据过期也不会漏改。
- (NSUInteger)applyEnabled:(BOOL)enabled toRulesForBundle:(NSString *)bundleID;

/// 合并落盘：delay 秒内的多次调用只写一次，写入「当时内存里的最新快照」，
/// 注入侧同时写容器镜像。启停这类高频操作统一走它，避免在主线程序列化整表。
- (void)schedulePersistAfter:(NSTimeInterval)delay;
/// 带结果的合并落盘：同一次合并窗口里的回调都会在最终写盘后回到主线程执行。
- (void)schedulePersistAfter:(NSTimeInterval)delay
                  completion:(void (^ _Nullable)(BOOL success, NSError * _Nullable error))completion;

/// 本进程最近一次成功写入规则文件的时间。
/// 管理 App 用它忽略「自己写盘 → Darwin 通知 → 又触发一次全量容器导入」的自激回路。
+ (CFAbsoluteTime)lastRuleWriteTime;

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

// ─── 合并快照 ─────────────────────────────────────────────────────────────────

/// 生成指定 bundleIdentifier 的执行快照（去重）
/// 执行期只调用此方法，不直接操作磁盘
- (FLEXingRuleSnapshot *)mergedSnapshotForBundle:(NSString *)bundleID;

/// 生成所有 bundle 的合并快照（构造期安装器用）
- (FLEXingRuleSnapshot *)mergedSnapshotForCurrentBundle;

/// 该 App 当前是否存在「启用中」的规则。
/// 常驻模块（占位自愈 F6、信息流兜底隐藏）用它决定**该不该启动**：
/// 没有任何规则时，列表里不可能有「被我们藏出来的空白」，此时被判成空白的
/// 行只可能是 App 自己的骨架屏 / 懒加载 / 空状态占位。收掉这些行会打乱宿主的
/// 分页阈值与布局记账（中国移动 1.7.29 实测：零规则仍收行 → 继续下滑闪退）。
/// 注意：这个判断必须由「真正执行动作的模块」自己再做一次，不能只依赖调用方，
/// 否则任何一条新的调用路径都会绕开它。
- (BOOL)hasEnabledRulesForBundle:(NSString *)bundleID;

// ─── 展示用列表 ──────────────────────────────────────────────────────────────

/// 返回该 App 的全部本地规则（原顺序），供 UI 列表展示。
- (NSArray<FLEXingRule *> *)displayRulesForBundle:(NSString *)bundleID;

// ─── 已建规则索引（方法 / 类列表的「✎ 已建 N 条」标记） ────────────────────

/// 方法索引 key：「类名#selector#0/1」（1 = 类方法）。方法列表、批量去重统一用它。
FOUNDATION_EXPORT NSString *FLEXingRuleMethodIndexKey(NSString * _Nullable className,
                                                      NSString * _Nullable selector,
                                                      BOOL isClassMethod);

/// 该 bundle 下 L1 规则按方法计数：FLEXingRuleMethodIndexKey → 条数。
/// 停用的规则也计入（避免重复建），只读内存，不碰磁盘。
- (NSDictionary<NSString *, NSNumber *> *)methodRuleCountsForBundle:(NSString *)bundleID;

/// 该 bundle 下全部规则按类名计数：类名 → 条数（含 L2/L3 视图规则）。
- (NSDictionary<NSString *, NSNumber *> *)classRuleCountsForBundle:(NSString *)bundleID;

// ─── 重载 ──────────────────────────────────────────────────────────────────

/// 从磁盘重新加载规则，更新内存状态
/// 收到 Darwin 通知时由 FLEXingRuleInstaller 调用
- (void)reloadFromDisk;

// ─── 路径 ─────────────────────────────────────────────────────────────────────

/// 主路径（jbroot 内）。仅用于展示，不一定可写。
+ (NSString *)localRulesPath;

/// 实际读写的候选路径：jbroot 路径 + 未重写的真实 /var/mobile 路径。
/// 读取取修改时间最新的那份，写入取第一个可写的目录。
+ (NSArray<NSString *> *)localRulesPathCandidates;

/// 独立 App：注入进程只能把规则写进目标 App 自己的沙盒，这里把这些沙盒规则
/// 导入共享列表（按去重键合并），导入成功后删除沙盒副本。返回导入条数。
+ (NSUInteger)importRulesFromApplicationContainers;

/// 后台串行导入容器规则，避免主线程扫描所有 App 容器。
/// 导入为 0 时回读磁盘以拾取其它进程直接写入共享文件的改动；completion 回到主线程。
+ (void)syncRulesInBackgroundWithCompletion:(void (^ _Nullable)(NSUInteger imported))completion;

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
