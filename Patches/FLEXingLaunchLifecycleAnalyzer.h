//
//  FLEXingLaunchLifecycleAnalyzer.h
//  FlexPatch — 启动广告生命周期分析（批次 2）
//
//  职责（FLEXing_AdPriority_Design.md §5.1 L-R2/L-R3 / §7.1）：
//    · 从广告容器视图出发，定位"控制对象"——宿主 VC、沿 nextResponder 链能
//      找到的 VC、以及该 VC 上对象类型 ivar 中角色为 Manager/DataModel 的对象；
//    · 在控制对象的类链上枚举 0 参数方法，命中生命周期词表
//      （timer/countdown/tick/timeout/duration/completion/finish/fire 等）
//      或既有的结束/跳过词表（finish/close/dismiss/skip）的方法作为
//      "结束/跳过 selector" 候选。
//
//  这是纯粹的静态方法签名分析，不是运行时行为观察（设计文档 F-R2/L-R3 提到的
//  "采样倒计时文本变化、按钮 enabled 变化"需要运行时埋点，本模块不做这件事，
//  诚实标注候选"未验证"——按 §5.2 S2 准入条件②，这些候选在真正生成规则前，
//  仍需要人工确认"调用后主页是否按预期出现"）。
//
//  纯运行时读取，不修改任何视图属性，不创建规则。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingMethodAnalyzer.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingLaunchLifecycleAnalyzer : NSObject

/// 从广告容器视图出发，定位最可能的控制对象（宿主 VC 优先，其次是 VC 上
/// 角色为 Manager/DataModel 的对象型 ivar）。找不到返回 nil——不猜测。
+ (nullable id)controlObjectCandidateForView:(nullable UIView *)view;

/// 控制对象的展示用类名；view 或控制对象为 nil 时返回 nil。
+ (nullable NSString *)controlObjectClassNameForView:(nullable UIView *)view;

/// 该控制对象类链上，命中生命周期词表或结束/跳过词表的 0 参数方法候选。
/// 全部标注为"未验证"，仅供人工核对，不直接等同于可执行的 S2 规则。
+ (NSArray<FLEXingMethodCandidate *> *)finishCandidatesForControlObject:(nullable id)controlObject
                                                                maxCount:(NSUInteger)maxCount;

@end

NS_ASSUME_NONNULL_END
