//
//  FLEXingForwardEngine.h
//  FlexPatch — L1 消息转发兜底引擎（P0，2026-12-13）
//
//  设计文档：docs/FLEXing_ForwardFallback_Design.md
//
//  阶段1 typed IMP 装不上的签名（>2 个参数、指针 / 结构体参数、指针 / 结构体返回），
//  把方法 IMP 换成 _objc_msgForward，再接管该类的 forwardInvocation:，用 NSInvocation
//  统一处理任意参数。
//    P0：跳过（不调用原实现，返回值整块置零）
//    P1：改返回值、原方法后改返回值；规则值写回出错连续 5 次自动停用
//    P2：改参数（任意参数号）；条件拦截（条件不满足时原样调用原实现）
//
//  约束：
//    · 只在注入侧编译（Manager App 不编译本文件）。
//    · 方法 IMP 替换全部经 FLEXingHookRegistry 仲裁。
//    · 安装期所有类查询都用 class_copyMethodList 逐级查，不调用 class_getMethodImplementation
//      / respondsToSelector:，不触发目标类 +initialize（MEMORY §8）。
//    · 记录卸载后不删除、只标停用（还在转发途中的调用仍能走回原实现，见设计 R6）。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

@class UIViewController;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FLEXingForwardAction) {
    /// 不调用原实现；返回值按 methodReturnLength 整块置零（void 方法什么都不做）。
    FLEXingForwardActionSkip = 0,
    /// 不调用原实现；返回规则值（void 方法等同跳过）。
    FLEXingForwardActionReturnValue = 1,
    /// 先调用原实现（参数原样透传），再用规则值覆盖返回值。原实现抛出的异常照常向上抛。
    FLEXingForwardActionCallOrigThenOverride = 2,
    /// 把第 argumentIndex 个参数（从 1 起）改成规则值后调用原实现，返回原实现的返回值。
    /// 结构体参数不能改；指针 / C 字符串 / SEL / Block 参数只能改成 nil / 0。
    FLEXingForwardActionSetArgument = 3,
};

#ifdef __cplusplus
extern "C" {
#endif

/// 安全闸门（设计 §5.1）：nil = 可以接管；否则返回不接管的原因（中文，直接显示给用户）。
/// lookupClass：实例方法传类，类方法传元类。requireAppImage=NO 只给自检用。
NSString * _Nullable FLEXingForwardGateReason(Class lookupClass, SEL sel, BOOL isClassMethod,
                                              BOOL requireAppImage);

/// 安装一条转发兜底钩子。method 必须是 lookupClass 自己方法表里的 Method。
/// valueType / value：规则值（FLEXingRuleValueType 数值 + 字面量），Skip 时忽略。
/// 取值口径与 typed 引擎一致：对象只认非空字符串（其余 nil）、Class 只认 Class 类型、
/// BOOL 认 Boolean / Integer、数值走 doubleValue / longLongValue；指针 / 结构体只能置零。
/// 改参数时对象参数沿用 typed 引擎口径：非空、非 nil / (FLNULL) 的字面量都按字符串传入。
/// argumentIndex：SetArgument 的参数号（从 1 起，≤0 按 1），其它动作忽略。
/// conditionHandler：条件拦截；nil = 总是执行动作。返回 NO 时原样调用原实现、不计命中。
///   self：被 hook 的对象（类方法时是类对象）。
///   firstObjectArgument：第 1 个参数（仅当它是对象时，否则 nil）——保留 P2 / typed 引擎
///     「self 取不到再试第 1 个对象参数」的旧口径。
///   argumentAt(index)：第 index 个参数（从 1 起）装箱后的值，越界返回 nil。对象原样；
///     BOOL / 整数 / 小数 → NSNumber；SEL → 字符串；指针 / C 字符串 → NSValue / NSString；
///     结构体返回 nil。**懒取**：只有条件真正读到的参数才会从 NSInvocation 取。
///   在调用线程上同步执行；抛异常按「不满足」处理。
/// 成功返回 nil，并通过 outPreviousIMP 带回安装前的 IMP；失败返回原因。
/// hitHandler：每次命中调用（任意线程，别做重活）；
/// autoDisableHandler：频率 / 出错熔断自动停用后在后台串行队列调用一次。
NSString * _Nullable FLEXingForwardEngineInstall(Class lookupClass, SEL sel, BOOL isClassMethod,
                                                 Method method, FLEXingForwardAction action,
                                                 NSInteger valueType, NSString * _Nullable value,
                                                 NSInteger argumentIndex,
                                                 BOOL (^ _Nullable conditionHandler)(id self,
                                                                                     id _Nullable firstObjectArgument,
                                                                                     id _Nullable (^ _Nullable argumentAt)(NSUInteger index)),
                                                 NSString *owner, BOOL requireAppImage,
                                                 void (^ _Nullable hitHandler)(void),
                                                 void (^ _Nullable autoDisableHandler)(NSString *reason),
                                                 IMP _Nullable * _Nullable outPreviousIMP);

/// 卸载：记录标停用 + 经 HookRegistry 还原方法 IMP。返回 HookRegistry 是否真的改写了链顶。
BOOL FLEXingForwardEngineUninstall(Class lookupClass, SEL sel, BOOL isClassMethod, NSString *owner);

/// 诊断：记录总数 / 生效 / 停用 / 已接管 forwardInvocation: 的类数，以及逐条明细。
NSDictionary<NSString *, id> *FLEXingForwardEngineDiagnostics(void);

/// 自检（设计 §7）：只用运行时临时造的测试类，不碰 App 自己的任何类。返回逐项 ✅/❌ 文本。
NSString *FLEXingForwardEngineRunSelfTest(void);

/// FLEX 全局菜单「FlexPatch — 转发引擎自检」用的页面（点「运行」才跑自检）。
UIViewController *FLEXingForwardSelfTestViewController(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
