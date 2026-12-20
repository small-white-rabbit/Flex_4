//
//  FLEXingMethodAnalyzer.h
//  FlexPatch — METHODS 智能分析
//
//  从选中视图的类继承链（以及少量祖先视图的类）里枚举实例方法，
//  按"与广告 / 隐藏 / 占位空间的相关度"打分，并给出建议动作：
//    · 数值 getter（如 -adHeight）→ 覆盖返回值为 0
//    · BOOL getter 按方法名语义给出 YES/NO：隐藏/禁用/跳过类 → YES，展示/启用类 → NO
//    · void 的 hide/dismiss/remove 类方法 → 跳过调用
//
//  纯运行时枚举，不修改任何状态，不创建规则。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingMethodCandidate : NSObject
@property (nonatomic, copy) NSString *className;      // 生成规则时使用的类名
@property (nonatomic, copy) NSString *selector;
@property (nonatomic, copy) NSString *typeEncoding;
@property (nonatomic, copy) NSString *ownerClassName; // 声明该方法的类（展示用）
@property (nonatomic) NSInteger superclassDepth;      // 0 = 选中视图自身类
@property (nonatomic) CGFloat score;                  // 0~100
@property (nonatomic, copy) NSString *reasonText;
@property (nonatomic, copy) NSString *returnTypeName; // 例如 "CGFloat"
/// 建议动作：ReturnValue（数值置 0 / BOOL 置 YES 或 NO）、Skip（不执行）或 SetArgument（强制参数）
@property (nonatomic) FLEXingRuleAction suggestedAction;
@property (nonatomic) FLEXingRuleValueType suggestedValueType;
/// 建议字面量：数值 ReturnValue 为 "0"；BOOL 为 "YES"/"NO"；SetArgument 为 "YES"/"NO" 或 "1"/"0"
@property (nonatomic, copy, nullable) NSString *suggestedValue;
/// SetArgument 用：1 = 第一个参数（0 保留给返回值）
@property (nonatomic) NSInteger suggestedArgumentIndex;
@property (nonatomic, assign) BOOL returnsUnsupportedStruct;

/// 全局类扫描用：方法是否为类方法（+）。
@property (nonatomic) BOOL isClassMethod;
/// 全局类扫描用：所属镜像路径。
@property (nonatomic, copy, nullable) NSString *imagePath;
/// 分组标题：主程序 / 内嵌 Framework / 广告 SDK。
@property (nonatomic, copy, nullable) NSString *groupTitle;
/// 命中广告 SDK 时的 SDK 展示名。
@property (nonatomic, copy, nullable) NSString *sdkName;
/// 命中的关键词（类名 / 方法名），用于 UI 说明。
@property (nonatomic, copy, nullable) NSArray<NSString *> *matchedKeywords;
/// 功能用途（多维评分后的语义描述，例如「启动广告结束/跳过控制」）。
@property (nonatomic, copy, nullable) NSString *purposeText;
/// 风险提示（为什么该动作需要人工确认）。
@property (nonatomic, copy, nullable) NSString *riskText;
/// 评分维度明细（展示用）。
@property (nonatomic, copy, nullable) NSString *scoreBreakdown;

/// ── 智能识别中心「方法候选」排序证据（2.3.35）──
/// 这条候选绑定到当前选中元素的哪一层：例如「选中元素自身」「宿主列表的 dataSource」
/// 「cell 的 model 对象」「祖先容器（2 层）」。空表示没有收集到绑定来源。
@property (nonatomic, copy, nullable) NSString *bindingText;
/// 绑定距离：0 = 选中元素自身；越大表示离选中元素越远，排序时证据越弱。
@property (nonatomic) NSInteger bindingDistance;
/// 用途：这条方法能把广告怎么样（阻止创建 / 不展示 / 删条目 / 倒计时归零 / 只隐藏）。
@property (nonatomic, copy, nullable) NSString *effectText;
/// 控制力：能不能控制该元素显示、控制到什么程度（条目 / 展示 / 仅视觉隐藏）。
@property (nonatomic, copy, nullable) NSString *controlText;
/// 综合排序分（元素绑定 + 用途 + 控制力，0~100）。score 会被同步成这个值，供旧排序与角标复用。
@property (nonatomic) CGFloat priorityScore;

/// 规则联动（由识别报告 / 选择器回填）。
@property (nonatomic) BOOL hasRule;
@property (nonatomic) BOOL ruleEnabled;
@property (nonatomic, copy, nullable) NSString *ruleUUID;
@end

@interface FLEXingMethodAnalyzer : NSObject

/// 分析选中视图及其祖先视图的类：枚举实例方法、打分并降序排列。
/// maxSuperclassDepth 控制每个类向上追溯的父类层数（默认 3）。
+ (NSArray<FLEXingMethodCandidate *> *)rankCandidatesForView:(nullable UIView *)view
                                           maxSuperclassDepth:(NSInteger)depth
                                                   maxCount:(NSInteger)maxCount;

/// 全局扫描主 App 二进制内的非视图类（Manager / Config / Service 等），
/// 找出与广告、隐藏、占位空间相关的方法。耗时较长，建议在后台线程调用。
+ (NSArray<FLEXingMethodCandidate *> *)rankCandidatesForGlobalClasses:(NSInteger)maxCount;

/// 进度回调：scanned / total 为已扫描与总类数；partial 为当前已得候选（未排序）。
typedef void (^FLEXingGlobalScanProgress)(NSUInteger scanned,
                                          NSUInteger total,
                                          NSArray<FLEXingMethodCandidate *> *partial);
/// 取消回调：返回 YES 时扫描尽快结束并返回已得结果。
typedef BOOL (^FLEXingGlobalScanShouldCancel)(void);

/// 全局深度扫描：maxCount <= 0 表示不截断。
/// 额外覆盖内嵌 Framework、_TtC Swift 类、类方法、广告 SDK 父类。
+ (NSArray<FLEXingMethodCandidate *> *)rankCandidatesForGlobalClasses:(NSInteger)maxCount
                                                             progress:(nullable FLEXingGlobalScanProgress)progress
                                                            cancelled:(nullable FLEXingGlobalScanShouldCancel)cancelled;

/// 清空进程内全局类扫描缓存。
+ (void)invalidateGlobalClassCache;

/// 仅当案例库内容变化时才清空扫描缓存；内容未变则复用上次结果（页面秒开）。
/// 案例库是影响候选评分的唯一外部输入，指纹一致时重扫没有任何意义。
+ (void)invalidateGlobalClassCacheIfCaseLibraryChanged;

/// 批次 2 新增：该 selector 是否命中生命周期回调词表
/// （timer/countdown/tick/timeout/duration/completion/finish/didfinish/fire 等）。
/// 仅供启动场景的控制对象候选判定使用，不影响 rankCandidatesForView: 的现有打分与排序。
+ (BOOL)selectorLooksLikeLifecycleCallback:(NSString *)selector;

/// 是否命中结束/跳过词表。按 camelCase 词元匹配，避免 Recommend 末尾的 end 被误判。
+ (BOOL)selectorLooksLikeFinishOrSkip:(NSString *)selector;

/// 按方法名语义推断 BOOL 返回建议：
/// 隐藏/禁用/关闭/跳过类（hidden/block/disable/close/dismiss/skip…）建议返回 YES，
/// 展示/启用/有效类（show/display/present/visible/enable/valid…）及广告标记类建议返回 NO。
+ (NSString *)suggestedBooleanLiteralForSelector:(NSString *)selector;

@end

NS_ASSUME_NONNULL_END
