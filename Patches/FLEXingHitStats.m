//
//  FLEXingHitStats.m
//  FlexPatch — 规则命中统计的跨进程落盘
//

#import "FLEXingHitStats.h"
#import "FLEXingRuleStore.h"
#import <sys/stat.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString * const kFLEXingHitFileName = @"com.roothide.flexpatch.hits.json";

/// 合并读取时重建条目：保留命中数，同时带上注入侧回写的装载状态（status / statusOnly）。
static NSDictionary<NSString *, id> *FLEXingHitEntryFrom(NSDictionary *entry,
                                                         NSInteger count,
                                                         NSTimeInterval last) {
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithDictionary:@{
        @"count": @(count), @"last": @(last),
    }];
    id status = entry[@"status"];
    if ([status isKindOfClass:[NSString class]] && [status length] > 0) result[@"status"] = status;
    id statusOnly = entry[@"statusOnly"];
    if ([statusOnly respondsToSelector:@selector(boolValue)] && [statusOnly boolValue]) result[@"statusOnly"] = @YES;
    // 动作 / 层级：规则检查页据此识别方法层规则，丢了就没法按效果证据口径展示。
    id action = entry[@"action"];
    if ([action isKindOfClass:[NSNumber class]]) result[@"action"] = action;
    id layer = entry[@"layer"];
    if ([layer isKindOfClass:[NSNumber class]]) result[@"layer"] = layer;
    return result;
}

@implementation FLEXingHitStats

+ (NSString *)processLocalPath {
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                             NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return nil;
    return [[library stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:kFLEXingHitFileName];
}

+ (BOOL)writeSnapshot:(NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)snapshot
             bundleID:(NSString *)bundleID {
    if (bundleID.length == 0) return NO;

    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                             NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return NO;

    NSString *directory = [library stringByAppendingPathComponent:@"Preferences"];
    NSString *path = [directory stringByAppendingPathComponent:kFLEXingHitFileName];

    NSDictionary *payload = @{
        @"bundleIdentifier": bundleID,
        @"updatedAt": @([[NSDate date] timeIntervalSince1970]),
        @"hits": snapshot ?: @{},
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!data) return NO;

    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    BOOL ok = [data writeToFile:path atomically:YES];
    if (ok) chmod(path.fileSystemRepresentation, 0666);
    return ok;
}

+ (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)loadStatsForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return @{};

    NSMutableArray<NSString *> *paths = [NSMutableArray array];

    // 注入侧：直接读当前容器；管理 App：扫描所有 App 容器。
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                             NSUserDomainMask, YES) firstObject];
    if (library.length > 0) {
        NSString *local = [[library stringByAppendingPathComponent:@"Preferences"]
                           stringByAppendingPathComponent:kFLEXingHitFileName];
        if (local.length > 0) [paths addObject:local];
    }

    // 注入进程内：bundle 就是自己，读本地文件即可，避免扫描全部容器。
    BOOL isCurrentProcess = [bundleID isEqualToString:NSBundle.mainBundle.bundleIdentifier];
    if (!isCurrentProcess) {
        for (NSString *rulePath in [FLEXingRuleStore applicationContainerRulePaths]) {
            NSString *directory = [rulePath stringByDeletingLastPathComponent];
            NSString *hitPath = [directory stringByAppendingPathComponent:kFLEXingHitFileName];
            if (hitPath.length > 0 && ![paths containsObject:hitPath]) [paths addObject:hitPath];
        }
    }

    NSMutableDictionary<NSString *, NSDictionary<NSString *, id> *> *merged =
        [NSMutableDictionary dictionary];

    for (NSString *path in paths) {
        if (path.length == 0) continue;
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) continue;

        NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![payload isKindOfClass:[NSDictionary class]]) continue;
        if (![payload[@"bundleIdentifier"] isEqualToString:bundleID]) continue;

        NSDictionary *hits = payload[@"hits"];
        if (![hits isKindOfClass:[NSDictionary class]]) continue;

        for (NSString *uuid in hits) {
            NSDictionary *entry = hits[uuid];
            if (![entry isKindOfClass:[NSDictionary class]]) continue;

            NSInteger count = [entry[@"count"] integerValue];
            NSTimeInterval last = [entry[@"last"] doubleValue];

            NSDictionary *existing = merged[uuid];
            if (!existing ||
                count > [existing[@"count"] integerValue] ||
                (count == [existing[@"count"] integerValue] &&
                 last > [existing[@"last"] doubleValue])) {
                merged[uuid] = FLEXingHitEntryFrom(entry, count, last);
            }
        }
    }
    return merged;
}

+ (NSDictionary<NSString *, NSDictionary<NSString *, NSDictionary<NSString *, id> *> *> *)loadAllStats {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *rulePath in [FLEXingRuleStore applicationContainerRulePaths]) {
        NSString *directory = [rulePath stringByDeletingLastPathComponent];
        NSString *hitPath = [directory stringByAppendingPathComponent:kFLEXingHitFileName];
        if (hitPath.length > 0 && ![paths containsObject:hitPath]) [paths addObject:hitPath];
    }

    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSDictionary<NSString *, id> *> *> *result =
        [NSMutableDictionary dictionary];

    for (NSString *path in paths) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) continue;

        NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![payload isKindOfClass:[NSDictionary class]]) continue;

        NSString *bundleID = payload[@"bundleIdentifier"];
        if (![bundleID isKindOfClass:[NSString class]] || bundleID.length == 0) continue;

        NSDictionary *hits = payload[@"hits"];
        if (![hits isKindOfClass:[NSDictionary class]]) continue;

        NSMutableDictionary *bucket = result[bundleID];
        if (!bucket) {
            bucket = [NSMutableDictionary dictionary];
            result[bundleID] = bucket;
        }

        for (NSString *uuid in hits) {
            NSDictionary *entry = hits[uuid];
            if (![entry isKindOfClass:[NSDictionary class]]) continue;

            NSInteger count = [entry[@"count"] integerValue];
            NSTimeInterval last = [entry[@"last"] doubleValue];
            NSDictionary *existing = bucket[uuid];
            if (!existing ||
                count > [existing[@"count"] integerValue] ||
                (count == [existing[@"count"] integerValue] &&
                 last > [existing[@"last"] doubleValue])) {
                bucket[uuid] = FLEXingHitEntryFrom(entry, count, last);
            }
        }
    }
    return result;
}

+ (NSString *)ageTextForLastHit:(NSTimeInterval)lastHitTime {
    if (lastHitTime <= 0) return @"未命中";
    NSTimeInterval delta = CFAbsoluteTimeGetCurrent() - lastHitTime;
    if (delta < 0) delta = 0;
    if (delta < 60) return @"刚刚";
    if (delta < 3600) return [NSString stringWithFormat:@"%ld 分钟前", (long)(delta / 60)];
    if (delta < 86400) return [NSString stringWithFormat:@"%ld 小时前", (long)(delta / 3600)];
    return [NSString stringWithFormat:@"%ld 天前", (long)(delta / 86400)];
}

@end
