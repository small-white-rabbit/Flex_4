//
//  FLEXingElementPriors.h
//  FlexPatch — 元素智能分析的静态先验表
//
//  集中维护：系统关键容器保护名单、广告/弹窗类命名模式、分级关键词库。
//  只做"判断/打分"，不持有任何运行时状态，可安全地在主线程反复调用。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingElementPriors : NSObject

/// 是否位于系统关键容器内（自身或祖先命中保护名单）。
/// 命中只降权（评分器会把总分钳制到 15 分以内），不硬性禁止操作。
+ (BOOL)isProtectedView:(UIView *)view;

/// 类名是否符合广告/弹窗类 SDK 的命名习惯。
/// 先按 CamelCase 分词，再匹配「广告整词 / ad 前缀+业务词 / 以 ad 结尾」，
/// 只对 Load、Add、Address、Thread 等明确英文单词做排除，避免 ad 子串误伤。
+ (BOOL)isSuspiciousClassName:(NSString *)className;

/// 把类名按 CamelCase / 下划线 / 数字边界分词并转小写。
/// 例：GDTUnifiedBannerView → ["gdt", "unified", "banner", "view"]。
/// 供其他启发式模块复用，保证广告命名判定口径一致。
+ (NSArray<NSString *> *)classTokensForName:(NSString *)className;

/// 全局探索与智能识别共用的广告语义词表，避免两套评分使用不同词库。
+ (NSArray<NSString *> *)adMarkerTexts;
+ (NSArray<NSString *> *)negativeBoundaryTexts;
+ (NSArray<NSString *> *)ctaTexts;
+ (NSArray<NSString *> *)skipTexts;
+ (NSArray<NSString *> *)strictSkipTexts;
+ (NSArray<NSString *> *)closeSymbols;
+ (NSArray<NSString *> *)businessClassTokens;
+ (NSSet<NSString *> *)closeMethodNames;

/// 系统类判定：类名以 UI / _UI 开头。用于"自定义类 + 单子视图"的保守判定。
+ (BOOL)isSystemClassName:(NSString *)className;

/// 文本关键词分级得分：强 1.0 / 中 0.7 / 弱 0.4 / 未命中 0。
/// hitReason 返回命中的关键词与等级，例如「命中强关键词「跳过」」。
+ (CGFloat)keywordScoreForText:(nullable NSString *)text
                     hitReason:(NSString * _Nullable * _Nullable)hitReason;

/// 汇总一个视图自身及至多 depth 层子视图的文本命中情况，取最高分。
+ (CGFloat)keywordScoreForViewSubtree:(UIView *)view
                                depth:(NSInteger)depth
                            hitReason:(NSString * _Nullable * _Nullable)hitReason;

@end

NS_ASSUME_NONNULL_END
