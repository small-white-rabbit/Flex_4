//
//  FLEXingMethodAnalyzer.h
//  FlexPatch — METHODS 智能分析
//
//  从选中视图的类继承链（以及少量祖先视图的类）里枚举实例方法，
//  按"与广告 / 隐藏 / 占位空间的相关度"打分，并给出建议动作：
//    · 数值/布尔 getter（如 -adHeight / -shouldShowAd）→ 覆盖返回值为 0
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
/// 建议动作：ReturnValue（数值/布尔置 0）、Skip（不执行）或 SetArgument（强制参数）
@property (nonatomic) FLEXingRuleAction suggestedAction;
@property (nonatomic) FLEXingRuleValueType suggestedValueType;
/// 建议字面量：ReturnValue 为 "0"；SetArgument 为 "1"/"0"
@property (nonatomic, copy, nullable) NSString *suggestedValue;
/// SetArgument 用：1 = 第一个参数（0 保留给返回值）
@property (nonatomic) NSInteger suggestedArgumentIndex;
@property (nonatomic, assign) BOOL returnsUnsupportedStruct;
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

@end

NS_ASSUME_NONNULL_END
