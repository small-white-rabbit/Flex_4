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

@end

NS_ASSUME_NONNULL_END