//
//  FLEXingRuleAudit.h
//  FlexPatch — 「规则检查」：命中 ≠ 有效
//
//  为什么需要它：规则列表现在只有「命中 N 次」，但命中只说明钩子/视图匹配上了，
//  不代表用户真的看不到那条广告。真实情况有三种，而且第三种最常见：
//
//    有效     命中后视图确实不可见，且所在行也没留下高度
//    空白     视图藏住了，但行仍然占着高度（列表行高由 delegate / layout 决定，
//             hidden 只影响绘制）—— 用户看到的就是「广告没了、一块空白还在」
//    无效     命中后视图还在屏上（复用时被重新显示 / 动作被别的代码覆盖）
//
//  做法：每次视图层命中后，在 0.6 秒后回看一眼这个视图的实际状态；
//  若判为「空白 / 无效」，再在 3 秒后复查一次（给占位自愈留出收行的时间，
//  自愈收掉了就改判有效，避免把已经修好的报成问题）。
//
//  只读、可回滚：检查过程不改任何视图属性，只是观察 + 聚合计数。
//  落盘：目标 App 容器 Library/Preferences/com.roothide.flexpatch.ruleaudit.json
//  注入进程只写自己容器；管理 App 扫全部容器合并读取（与命中统计同一套发现逻辑）。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

/// 落盘文件名（位于各 App 容器的 Library/Preferences/）
extern NSString * const FLEXingRuleAuditFileName;

/// 单次核查结论
typedef NS_ENUM(NSInteger, FLEXingRuleAuditVerdict) {
    FLEXingRuleAuditVerdictSkip        = 0, // 动作不追求「看不见」，不核查
    FLEXingRuleAuditVerdictOffscreen   = 1, // 视图已释放 / 已滚出屏幕，无法判定（不计入分母）
    FLEXingRuleAuditVerdictEffective   = 2, // 真的消失，且没留空白
    FLEXingRuleAuditVerdictBlank       = 3, // 消失了，但所在行仍占着高度
    FLEXingRuleAuditVerdictIneffective = 4, // 命中后仍然可见 / 尺寸没变
};

/// 结论 key（落盘与 UI 共用，勿改字面量）
extern NSString * const FLEXingRuleAuditVerdictKeyEffective;
extern NSString * const FLEXingRuleAuditVerdictKeyBlank;
extern NSString * const FLEXingRuleAuditVerdictKeyIneffective;
extern NSString * const FLEXingRuleAuditVerdictKeyOffscreen;

/// 结论的中文短名：「有效」「空白」「无效」「未判定」。
NSString *FLEXingRuleAuditVerdictDisplayName(NSString * _Nullable verdictKey);
/// 方法层（L1）效果判定：命中只证明钩子跑过，不等于有效。
///   Effective         = 直接证据：过滤/拦截/清扫到广告数据、成功触发结束方法、或返回值与原实现不同
///   ProbableEffective = 仅屏幕旁证：命中后 0.6~2.4s 扫描当前窗口未见可见的广告语义视图
///   SuspectIneffective= 有反证：返回值与原实现全相同 / 数据层动作命中却零效果 / 命中后屏幕仍见广告类视图
typedef NS_ENUM(NSInteger, FLEXingMethodEffectVerdict) {
    FLEXingMethodEffectVerdictNone = 0,
    FLEXingMethodEffectVerdictEffective = 1,
    FLEXingMethodEffectVerdictProbableEffective = 2,
    FLEXingMethodEffectVerdictSuspectIneffective = 3,
};

/// 条目是否是方法层规则（layer=1 或动作属方法层）。
BOOL FLEXingRuleAuditEntryIsMethodRule(NSDictionary * _Nullable entry);
/// 方法层规则的证据判定；非方法层或无证据返回 None。
FLEXingMethodEffectVerdict FLEXingRuleAuditMethodVerdict(NSDictionary * _Nullable entry);
/// 方法层规则的单行证据摘要：「有效：过滤 12 条广告数据…」「疑似无效：…」；非方法层返回空串。
NSString *FLEXingRuleAuditMethodEvidenceText(NSDictionary * _Nullable entry);

/// 方法层效果事件上报（注入侧 UnitEngine 调用，不要在每个命中里做重活）：
///   @"filtered"       amount>0  FilterAdItems 实际从数组移除的广告条目数
///   @"blocked"        amount>0  SkipAdInsertion 拦截的广告条目插入次数
///   @"cleaned"        amount>0  AutoCleanAdSubviews 隐藏的广告子视图数
///   @"finished"       amount=1  InvokeAdFinish 成功调用结束方法
///   @"finishMissing"  amount=1  InvokeAdFinish 宿主没有结束方法
///   @"noEffect"       amount=1  FilterAdItems 命中但这次没过滤掉任何条目
///   @"probeChanged"   amount=1  纯谓词返回值对照：原实现返回值 ≠ 规则返回值
///   @"probeSame"      amount=1  纯谓词返回值对照：原实现返回值 = 规则返回值
/// meta: @{@"action":@(FLEXingRuleAction), @"layer":@1, @"className":…, @"selector":…, @"name":…}
void FLEXingRuleAuditNoteMethodEvent(NSString *uuid, NSDictionary *meta, NSString *event,
                                     NSInteger amount, double origValue, double ruleValue);

/// 方法层命中后的屏幕旁证观察：0.6s 后在主线程扫描窗口，是否仍有可见的广告语义视图；
/// 仍见则在 2.4s 后再看一次（给结束流程/收起留时间）。调用方负责抽样（每条规则最多几次）。
void FLEXingRuleAuditScheduleMethodScreenProbe(NSString *uuid, NSDictionary *meta);

/// 本轮规则是否值得用户在意的（有问题）。
BOOL FLEXingRuleAuditEntryHasProblem(NSDictionary * _Nullable entry);

/// 运行时注入/装载状态（hits.json 的 status 字段）短标签：
/// 已安装 / 已装载·待触发 / 待安装 / 类未加载 / 方法不存在 / 未装上 / 未上报 …
NSString *FLEXingRuleAuditInstallStatusShortText(NSString * _Nullable status, BOOL enabled);
BOOL FLEXingRuleAuditStatusIsInstalled(NSString * _Nullable status);
BOOL FLEXingRuleAuditStatusIsWaiting(NSString * _Nullable status);
BOOL FLEXingRuleAuditStatusIsFailure(NSString * _Nullable status);

/// 安装结果归类（管理 App「清理未成功规则」按类别批量停用 / 删除）：
///   Installed  已安装（installed / installedForward）
///   Pending    已装载 · 待触发（pending；随本轮装载等待视图/调用触发，不算失败）
///   Waiting    等待中（类未加载 / 等页面出现 / 需重启 / 未校验）
///   Failed     装不上（方法不存在 / Hook 失败 / 签名不符 / 不支持等明确失败）
///   Unknown    无状态 / 未检测（App 从未上报：未运行过，或规则是上次启动后新增的，无法判断）
typedef NS_ENUM(NSInteger, FLEXingRuleInstallOutcome) {
    FLEXingRuleInstallOutcomeInstalled = 0,
    FLEXingRuleInstallOutcomePending,
    FLEXingRuleInstallOutcomeWaiting,
    FLEXingRuleInstallOutcomeFailed,
    FLEXingRuleInstallOutcomeUnknown,
};
FLEXingRuleInstallOutcome FLEXingRuleAuditInstallOutcomeForStatus(NSString * _Nullable status);

/// 同一 L1 方法（className + selector + isClassMethod）在引擎里只会安装第一条
/// （幂等键不含动作/值）。这里返回「多余重复记录」的 ruleUUID 集合：
/// 每组保留已安装的那条（没有则保留列表第一条），其余视为重复待清理。
FOUNDATION_EXPORT NSSet<NSString *> *FLEXingRuleDuplicateExtraUUIDs(NSArray<FLEXingRule *> * _Nullable rules);

/// 是否建议「待复查 / 停用」：跨 App 版本持续无效，或样本足够但无效占多数。
/// 只做建议，不会自动修改规则；页面提供一键停用入口。
BOOL FLEXingRuleAuditEntryShouldRetire(NSDictionary * _Nullable entry);

/// 自动清理候选：规则启用中、不是弃用的旧动作，且检查结果有足够反证
/// （建议停用 / 方法层疑似无效 / 视图层无效占多数）。只做判定，不改规则。
BOOL FLEXingRuleAuditRuleShouldAutoClean(FLEXingRule * _Nullable rule,
                                         NSDictionary * _Nullable entry);

/// 自动清理原因短句（确认框 / 提示里用）；非候选返回空串。
NSString *FLEXingRuleAuditAutoCleanReason(NSDictionary * _Nullable entry);

@interface FLEXingRuleAudit : NSObject

+ (instancetype)sharedAudit;

/// 视图层规则命中后调用（FLEXingViewEngine applyRule 内部已接好）。
/// 只安排一次延迟观察，不修改视图；非主线程调用会自动转主线程登记。
- (void)auditRule:(FLEXingRule *)rule appliedToView:(UIView *)view;

/// 指定 App 的检查快照：ruleUUID → 统计字典。注入进程内会合并本进程内存数据。
+ (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)snapshotForBundle:(NSString *)bundleID;

/// 全部 App 的快照：bundleIdentifier → (ruleUUID → 统计字典)。管理 App 用。
+ (NSDictionary<NSString *, NSDictionary<NSString *, NSDictionary<NSString *, id> *> *> *)allSnapshots;

/// 落盘（原子写）。bundleID 为空时写本进程。
+ (BOOL)writeSnapshotForBundle:(NSString *)bundleID;

/// 一条规则的效果短句：「有效 12 · 空白 3 · 无效 1」；无样本返回「尚未采样」。
+ (NSString *)summaryLineForEntry:(NSDictionary * _Nullable)entry;

/// 诊断包内嵌（几 KB）。
+ (NSDictionary<NSString *, id> *)diagnosticsForBundle:(NSString *)bundleID;

/// 清掉本 App 的检查记录（内存 + 落盘文件）。
+ (void)resetForBundle:(NSString *)bundleID;

/// 清理指定 UUID 的检查记录（内存 + 属于该 bundle 的落盘文件），返回清理条数。
/// 删 / 停用规则后调用，避免全部 App 视图留下「只剩检查记录」的孤儿行。
+ (NSUInteger)removeRecordsForUUIDs:(NSArray<NSString *> *)uuids forBundle:(NSString *)bundleID;

/// 清理不在 validUUIDs 里的残留检查记录（规则早已删除但记录还在）。
+ (NSUInteger)pruneRecordsNotInUUIDs:(NSSet<NSString *> *)validUUIDs forBundle:(NSString *)bundleID;

/// 把一条规则 + 统计条目摊平成可读文本（详情页 / 剪贴板）。
/// hitCount 传跨层命中数（FLEXingHitStats），entry 里的 hits 只覆盖视图层。
+ (NSString *)detailTextForRule:(FLEXingRule * _Nullable)rule
                          entry:(NSDictionary * _Nullable)entry
                       hitCount:(NSInteger)hitCount;

@end

// ─── 页面 ────────────────────────────────────────────────────────────────────

/// 规则检查列表：问题优先排序。
/// · initForCurrentBundle —— 宿主 App 内（FLEX 全局菜单入口），实时可刷新
/// · initWithBundleIdentifier: —— 管理 App 看某个 App（nil 表示全部 App）
@interface FLEXingRuleAuditViewController : UITableViewController

- (instancetype)initForCurrentBundle;
- (instancetype)initWithBundleIdentifier:(nullable NSString *)bundleIdentifier;

@end

NS_ASSUME_NONNULL_END
