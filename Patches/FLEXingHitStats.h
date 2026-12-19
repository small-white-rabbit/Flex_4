//
//  FLEXingHitStats.h
//  FlexPatch — 规则命中统计的跨进程落盘
//
//  注入侧进程把 FLEXingUnitEngine 的命中快照写到自己的容器：
//    <Library>/Preferences/com.roothide.flexpatch.hits.json
//  管理 App 无沙盒，扫描各 App 容器的同名文件并按 bundleIdentifier 过滤，
//  从而在规则列表里显示"本次运行命中 N 次 / 最近命中时间"。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingHitStats : NSObject

/// 当前进程容器里的命中文件路径。
+ (nullable NSString *)processLocalPath;

/// 注入侧：写入当前进程的命中快照（ruleUUID → @{count,last}）。
+ (BOOL)writeSnapshot:(NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)snapshot
             bundleID:(NSString *)bundleID;

/// 读取指定 bundle 的命中快照（注入侧读自己，管理 App 扫描各容器后合并）。
+ (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)loadStatsForBundle:(NSString *)bundleID;

/// 管理 App 侧：一次扫描全部容器，返回 bundleID → (ruleUUID → @{count,last})。
+ (NSDictionary<NSString *, NSDictionary<NSString *, NSDictionary<NSString *, id> *> *> *)loadAllStats;

/// 清掉指定 UUID 的命中记录（属于该 bundle 的落盘文件），返回清理条数。
+ (NSUInteger)removeStatsForUUIDs:(NSArray<NSString *> *)uuids forBundle:(NSString *)bundleID;

/// 清理不在 validUUIDs 里的残留命中记录。
+ (NSUInteger)pruneStatsNotInUUIDs:(NSSet<NSString *> *)validUUIDs forBundle:(NSString *)bundleID;

/// 把 CFAbsoluteTime 命中时间换算成「刚刚 / N 分钟前」。
+ (NSString *)ageTextForLastHit:(NSTimeInterval)lastHitTime;

@end

NS_ASSUME_NONNULL_END
