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
/// 本轮规则是否值得用户在意的（有问题）。
BOOL FLEXingRuleAuditEntryHasProblem(NSDictionary * _Nullable entry);

/// 是否建议「待复查 / 停用」：跨 App 版本持续无效，或样本足够但无效占多数。
/// 只做建议，不会自动修改规则；页面提供一键停用入口。
BOOL FLEXingRuleAuditEntryShouldRetire(NSDictionary * _Nullable entry);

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
