//
//  FLEXingAdControlHeuristics.h
//  FlexPatch — 广告控制点识别经验库
//
//  从 Flex3Patches 真实补丁中总结出的规律：
//    · 越靠近「广告 SDK 管理器 / 数据模型 / 页面控制器」的钩子，权限越高；
//    · 关闭 load/request/show 类方法 → 广告对象根本不会创建；
//    · 让数据源返回空数组/0 行 → 广告子元素根本不会实例化；
//    · 隐藏/清扫容器 → 容器下的所有子元素一起失效；
//    · 直接隐藏叶子视图权限最低，容易被复用/重建覆盖。
//  本文件只做「判定 + 建议」，不直接安装任何规则。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FLEXingAdControlRole) {
    FLEXingAdControlRoleUnknown = 0,
    FLEXingAdControlRoleLeafView,        // 普通叶子视图：单元素级
    FLEXingAdControlRoleGenericContainer,// 自定义容器：子树级
    FLEXingAdControlRoleAdView,          // 广告视图/广告 Cell：子树级
    FLEXingAdControlRoleAdContainer,     // 广告容器/布局层：子树级
    FLEXingAdControlRolePage,            // 页面控制器/全屏广告控制器：页面级
    FLEXingAdControlRoleDataModel,       // 广告数据模型/数据源：数据层
    FLEXingAdControlRoleManager,         // 广告 SDK 管理器/加载器：全局
};

/// 一条「控制点」建议。可直接映射成一条 FLEXingRule。
@interface FLEXingAdControlSuggestion : NSObject
@property (nonatomic, copy) NSString *className;
@property (nonatomic, copy) NSString *selector;
@property (nonatomic, copy) NSString *typeEncoding;
@property (nonatomic) BOOL isClassMethod;
@property (nonatomic) FLEXingAdControlRole role;
@property (nonatomic) NSInteger authority;          // 0~100，越大越能控制全局
@property (nonatomic) FLEXingRuleAction action;
@property (nonatomic) FLEXingRuleValueType valueType;
@property (nonatomic, copy, nullable) NSString *value;
@property (nonatomic) NSInteger argumentIndex;      // SetArgument 专用
@property (nonatomic, copy) NSString *explanation;  // 为什么有效、影响范围
@property (nonatomic, copy) NSString *riskText;     // 风险提示
@end

@interface FLEXingAdControlHeuristics : NSObject

// ── 类名 / 角色 ─────────────────────────────────────────────────────────
+ (BOOL)classNameLooksLikeAdRelated:(NSString *)className;
+ (BOOL)classNameLooksLikeAdManager:(NSString *)className;
+ (BOOL)classNameLooksLikeAdData:(NSString *)className;
+ (BOOL)classNameLooksLikePageController:(NSString *)className;
+ (FLEXingAdControlRole)roleForClassName:(NSString *)className;
+ (NSInteger)authorityForRole:(FLEXingAdControlRole)role;
/// 家族键：XHLaunchAd / XHLaunchAdButton / XHLaunchAdCache → xhlaunchad。
/// 用于把「同一个广告实例的不同层」合并成一条候选。
+ (NSString *)classNameFamilyKey:(NSString *)className;
+ (NSString *)roleDisplayName:(FLEXingAdControlRole)role;
+ (NSString *)scopeTextForRole:(FLEXingAdControlRole)role;
+ (NSString *)explanationForRole:(FLEXingAdControlRole)role;

// ── 选择器学习 ─────────────────────────────────────────────────────────
/// 该 selector 是否属于「载入 / 展示 / 数据 / 布局」类广告控制方法。
+ (BOOL)selectorLooksLikeAdControl:(NSString *)selector;
/// 类扫描：从运行时方法列表里挑出可用的控制点建议。
+ (NSArray<FLEXingAdControlSuggestion *> *)suggestionsForClass:(Class)cls
                                                      maxCount:(NSUInteger)maxCount;
/// 全局扫描：遍历 App 自身镜像里的广告相关类，按权威度降序返回建议。
+ (NSArray<FLEXingAdControlSuggestion *> *)scanGlobalControlSuggestionsWithLimit:(NSUInteger)limit;

/// 启动广告链路：只扫描当前 App 自身镜像里的开屏 / 启动广告类，按「家族去重 +
/// 根点语义」排序，输出最可能让开屏「不启动 / 提前结束」的方法控制点。
/// seedClasses 传当前屏上开屏视图的类 / 宿主 VC 类时优先排序；可为 nil。
/// 返回条数 ≤ limit（建议 3）：一个开屏真正起决定作用的开关通常只有 1~3 个，
/// 其余同类子视图 / 缓存 / 下载类全部折叠，不再逐条列出。
+ (NSArray<FLEXingAdControlSuggestion *> *)launchChainSuggestionsWithSeedClasses:(nullable NSArray<NSString *> *)seedClasses
                                                                           limit:(NSUInteger)limit;
+ (NSArray<FLEXingAdControlSuggestion *> *)launchChainSuggestionsWithLimit:(NSUInteger)limit;
/// 从已有候选（全局扫描 / 当前屏结束点）里收敛启动链路，不重复扫类表。
+ (NSArray<FLEXingAdControlSuggestion *> *)launchChainFromSuggestions:(NSArray<FLEXingAdControlSuggestion *> *)suggestions
                                                          seedClasses:(nullable NSArray<NSString *> *)seedClasses
                                                                limit:(NSUInteger)limit;
/// 启动根点语义分（构建设置 > 倒计时 > 展示 > 请求 > 启动流程 > 结束）。
/// 探索页兜底排序用；分数越高越接近「开屏根本不启动」。
+ (NSInteger)launchRootScoreForSelector:(NSString *)selector
                                 action:(FLEXingRuleAction)action;

/// 信息流专用：即使类名不含广告词，只要它是数据源 / 页面 / 模型，
/// 也为其返回数组的 getter 生成「过滤广告条目」建议（行数减少，不留空行）。
+ (NSArray<FLEXingAdControlSuggestion *> *)dataFilterSuggestionsForClass:(Class)cls
                                                                maxCount:(NSUInteger)maxCount;

/// 批次 1 新增：信息流插入点识别。放开 insert / addObject / append / merge 类
/// selector 的识别（之前被 FLEXingSuggestionSelectorUnsafe 的"数据层方法不识别"
/// 盲区挡住），仍严格排除 UIView 的 addSubview: / insertSubview: 等系统结构方法。
/// 产出 action = FLEXingRuleActionSkipAdInsertion 的建议（对应 §6.3 F0）。
+ (NSArray<FLEXingAdControlSuggestion *> *)insertionSuggestionsForClass:(Class)cls
                                                                maxCount:(NSUInteger)maxCount;

/// 生成一条与建议对应的规则（未落盘）。
+ (FLEXingRule *)draftRuleFromSuggestion:(FLEXingAdControlSuggestion *)suggestion
                                bundleID:(NSString *)bundleID;

// ── 方法用途 / 控制力（智能识别「方法候选」排序与展示共用）─────────────────
/// 这条方法能把广告怎么样，返回一句人读说明（阻止创建 / 不展示 / 删条目 / 倒计时 / 只隐藏）。
+ (NSString *)effectTextForSelector:(NSString *)selector action:(FLEXingRuleAction)action;
/// 用途优先级：0 = 阻止创建 / 不占位，数字越大效果越弱（仅视觉隐藏最弱）。
+ (NSInteger)effectRankForSelector:(NSString *)selector action:(FLEXingRuleAction)action;
/// 控制力：0 = 能控制条目 / 行数，1 = 能控制创建 / 展示，2 = 只影响自身副作用。
+ (NSInteger)controlRankForSelector:(NSString *)selector typeEncoding:(NSString *)typeEncoding;
/// 控制力的人读说明（能不能控制该元素显示、控制到什么程度）。
+ (NSString *)controlTextForSelector:(NSString *)selector typeEncoding:(NSString *)typeEncoding;

@end

NS_ASSUME_NONNULL_END