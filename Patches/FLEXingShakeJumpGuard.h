//
//  FLEXingShakeJumpGuard.h
//  FlexPatch — 「摇一摇跳转」拦截（广告传感器 / 摇动触发）
//
//  背景：全屏广告（二楼海报、插屏、启动图）普遍带「摇一摇跳转」互动：
//  手机一晃就自动跳 App Store 或别的 App，比点错还难防。
//  FLEXingPullPosterGuard 拦住海报广告后，那一处的摇一摇随之消失，但启动图、
//  插屏、信息流里的摇一摇仍然是活的（穿山甲 CSJ* / 广点通 GDT* / 虎扑 HCAD*）。
//
//  设计取舍：
//   * 只碰「广告专属」的摇一摇类，按类名白名单匹配，不碰 App 自己的
//     HCMotionDetector / HCShakeView（那可能是摇一摇签到之类的真实功能）；
//   * 不需要方法表：对命中类里「动词开头（start/begin/register/trigger/shake…）且返回
//     void」的方法装空实现，传感器就不会启动，也就不会触发跳转；
//   * setter / getter / init / dealloc / 返回值非 void 的方法一律不碰，
//     避免把 SDK 内部状态机打散（这类方法被换掉后，后续逻辑很容易崩）；
//   * 类加载有先后：启动时先扫一遍，随后 1 秒 × 20 次重试，命中即记日志。
//
//  开关：ShakeJumpGuardEnabled（全局） + Applications[bundleID] 覆盖，
//  默认开启。关闭后需重启目标 App 才能彻底恢复（钩子已进方法表）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingShakeJumpGuard : NSObject

+ (instancetype)sharedGuard;

/// 启动（幂等）。内部判断 FLEXingIsShakeJumpGuardEnabledForBundle，关闭时什么都不做。
/// 主线程调用；内部自己 dispatch 到主队列。
- (void)startForBundle:(NSString *)bundleIdentifier;

/// 还原全部钩子（调试 / 关闭开关后用，注入进程里一般不需要）。
- (void)stop;

/// 诊断信息：是否启用、命中类、被空实现的方法、拦截次数。
- (NSDictionary<NSString *, id> *)diagnostics;

/// 已接管的方法描述（"类名 - 选择器"），供设置页展示。
- (NSArray<NSString *> *)hookedMethodDescriptions;

@end

NS_ASSUME_NONNULL_END
