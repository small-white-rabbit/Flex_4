//
//  FLEXingAdMemory.h
//  FlexPatch — 每个 App 自己的「广告类族记忆」
//
//  为什么需要它：类名词表只能覆盖「名字里带广告语义」的类。真实 App 里同一个广告位
//  会换样式子类（大图 / 竖图 / 视频 / 图集），甚至有整族类名都不带 ad token 的
//  自营广告链路。只靠词表 → 每次换素材都要人去分析一次。
//
//  记忆的做法：把「已经证实是广告的类」写在**目标 App 自己的容器**里，下次启动时
//  这类它的整族（沿父链）都直接算广告，不再依赖名字；反过来，用户点过「这不是广告」
//  的类进白名单，优先级最高，**永不再判**。写入只在第一次命中时发生（不重复落盘）。
//
//  存储位置：`Library/Preferences/com.github.devnoname120.flexing.admemory.plist`
//  · 注入进程只写自己容器（写共享 Preferences 会被拒）；
//  · 管理 App 要写某 App 的白名单时，按 bundleID 定位那个 App 的容器直接写进去，
//    目标 App 下次冷启动就能读到（不需要跨进程通知）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * const FLEXingAdMemoryFileName;

/// 是否「已知是广告」：精确命中，或沿父类链命中已记录的族根（≤12 层）。
/// 白名单（用户判定「这不是广告」）优先：命中白名单一律返回 NO。
BOOL FLEXingAdMemoryIsKnownAdClass(NSString *bundleIdentifier, NSString *className);

/// 是否被用户判定为「这不是广告」（白名单）。
BOOL FLEXingAdMemoryIsRejectedClass(NSString *bundleIdentifier, NSString *className);

/// 记一次「确认是广告」。同一个类只落盘一次（命中次数会累加）。
/// source 仅用于诊断展示：name / rule / hidden / sdk / text。
BOOL FLEXingAdMemoryConfirmClass(NSString *bundleIdentifier,
                                 NSString *className,
                                 NSString *source);

/// 用户判定「这不是广告」：进白名单，之后不再参与任何广告判定。
BOOL FLEXingAdMemoryRejectClass(NSString *bundleIdentifier, NSString *className);
/// 撤销白名单（用户改主意）。
BOOL FLEXingAdMemoryUnrejectClass(NSString *bundleIdentifier, NSString *className);

/// 记一次「这个数据出口真的剔除过广告条目」，用于诊断与后续聚焦。
BOOL FLEXingAdMemoryNoteExportSelector(NSString *bundleIdentifier, NSString *selector);
NSArray<NSString *> *FLEXingAdMemoryExportSelectors(NSString *bundleIdentifier);

/// 已确认的广告类（className -> @{ @"n": 次数, @"src": 来源, @"ts": 时间 }）。
NSDictionary<NSString *, NSDictionary *> *FLEXingAdMemoryConfirmedClasses(NSString *bundleIdentifier);
/// 已排除的类（className -> 判定时刻的时间戳）。
NSDictionary<NSString *, NSNumber *> *FLEXingAdMemoryRejectedClasses(NSString *bundleIdentifier);

/// 清除本 App 的全部记忆（确认 + 白名单 + 出口），下次重新学。
BOOL FLEXingAdMemoryClearForBundle(NSString *bundleIdentifier);

/// 设置页一行文案：「已学 N 个类 / 已排除 M 个」。
NSString *FLEXingAdMemorySummary(NSString *bundleIdentifier);

/// 诊断：命中哪个文件、是否可写、条数；用于「学不到」时快速定位。
NSString *FLEXingAdMemoryDiagnostics(NSString *bundleIdentifier);

NS_ASSUME_NONNULL_END
