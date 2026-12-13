//
//  FLEXingAppRelauncher.h
//  FlexPatch — 冷启动重启（反事实探针的「补货」通道）
//
//  探针每验证成功一次就消耗一个广告实例，要换新实例只能重启。
//  三条路径按可用性降级：LSApplicationWorkspace → SpringBoardServices → 让用户手动点图标。
//
//  硬约束（每条都踩过坑或者能踩坑）：
//    · 只在目标 App 自身进程内、bundleID 与当前进程一致时才动手；
//    · 退出用 _exit(0)，不用 exit / abort：exit 会跑 atexit 与静态析构，
//      广告 SDK 的析构路径不可控（1.9.12 冷启动 SIGABRT 是同类问题的教训）；
//    · 绝不用 respring：那是动 SpringBoard 与其他 App，超出「去广告」的边界；
//    · 调用方必须先写盘（原子写），本模块不负责持久化。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAppRelauncher : NSObject

/// 当前进程是否具备重启自己的条件（bundleID 一致、非模拟器、不在重启途中）。
+ (BOOL)canRelaunchBundle:(NSString *)bundleID;

/// 发起一次重启：afterDelay 秒后退出进程，系统/SpringBoard 负责把 App 拉起来。
/// 返回 NO 表示三条路径全不可用（调用方应改为提示用户手动重开）。
+ (BOOL)relaunchBundle:(NSString *)bundleID afterDelay:(NSTimeInterval)delay;

/// 诊断：各路径可用性、最近一次重启的时间与方式。
+ (NSDictionary<NSString *, id> *)diagnostics;

@end

NS_ASSUME_NONNULL_END
