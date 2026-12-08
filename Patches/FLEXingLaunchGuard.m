//
//  FLEXingLaunchGuard.m
//  FlexPatch
//

#import "FLEXingLaunchGuard.h"
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>

static const NSInteger kUnstableThreshold = 3; // 连续3次未稳定触发停用
// 1.7.31：安全模式带冷却。守卫状态文件改写本进程容器后，「连续未稳定 → 安全模式」
// 对沙盒 App 第一次真正生效；而它判的是「没到稳定点」，分不清真崩溃与用户 2 秒内
// 手动划掉 App。以前状态写在共享目录里沙盒写不进去，等于从未触发；现在若做成
// 永久停用，用户连续三次快速划掉 App 就会把规则锁死且无处恢复。
// 冷却到期后自动按正常启动重试；真崩溃的情形是「最多 3 次崩溃 → 冷却 → 再试」，
// 有界、可自愈，不会把用户永久锁在外面。
static const NSTimeInterval kSafeModeCooldownSeconds = 10 * 60;

@implementation FLEXingLaunchGuard

+ (instancetype)sharedGuard {
    static FLEXingLaunchGuard *g;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ g = [FLEXingLaunchGuard new]; });
    return g;
}

/// 守卫状态文件名。固定下来是为了让 Manager 侧将来能按
/// FLEXingAppContainerPreferencePaths(FLEXingLaunchGuardFileName(bundleID)) 定位并清除。
+ (NSString *)fileNameForBundle:(NSString *)bundleID {
    NSString *safe = [bundleID stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [NSString stringWithFormat:@"com.roothide.flexpatch.guard.%@.plist", safe];
}

/// 1.7.31（审查 F2-4）：状态文件写本进程容器（沙盒内一定可写，与启动 trace / Force Open
/// 日志同一思路）。以前写 jbroot 下的共享 Preferences 并忽略 writeToFile: 的返回值 ——
/// 沙盒 App 写不进去，roothide 下文件不存在时 jbroot() 还原样返回真实路径；
/// 结果 pending 永远读不到、unstableCount 永不递增，安全模式只对 SpringBoard 这类
/// 非沙盒进程有效。写入失败时把 errno 落到系统日志，绝不静默。
- (NSString *)_containerPathForBundle:(NSString *)bundleID {
    NSString *home = NSHomeDirectory();
    if (home.length == 0) return nil;
    return [[[home stringByAppendingPathComponent:@"Library"]
             stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:[FLEXingLaunchGuard fileNameForBundle:bundleID]];
}

/// 旧版本留在共享目录里的状态（只读兜底，兼容升级前已处于安全模式的设备）。
- (NSString *)_legacyPathForBundle:(NSString *)bundleID {
    return ROOT_PATH_NS([@"/var/mobile/Library/Preferences/"
                         stringByAppendingString:[FLEXingLaunchGuard fileNameForBundle:bundleID]]);
}

- (NSMutableDictionary *)_loadForBundle:(NSString *)bundleID {
    NSString *path = [self _containerPathForBundle:bundleID];
    NSDictionary *d = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    if (!d) {
        d = [NSDictionary dictionaryWithContentsOfFile:[self _legacyPathForBundle:bundleID]];
    }
    return d ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

- (BOOL)_save:(NSDictionary *)dict forBundle:(NSString *)bundleID {
    NSString *path = [self _containerPathForBundle:bundleID];
    if (path.length == 0) {
        NSLog(@"[FlexPatch] 启动守卫：容器路径不可用，状态未保存（%@）", bundleID);
        return NO;
    }
    NSString *directory = path.stringByDeletingLastPathComponent;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *error = nil;
    BOOL saved = [dict writeToFile:path atomically:YES];
    if (!saved) {
        // writeToFile: 不带 error；再用 NSFileManager 写一次拿到具体原因。
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:dict format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
        if (data) {
            saved = [data writeToFile:path options:NSDataWritingAtomic error:&error];
        }
        if (!saved) {
            NSLog(@"[FlexPatch] 启动守卫：状态写入失败 %@（%@）", path, error.localizedDescription ?: @"unknown");
        }
    }
    return saved;
}

- (FLEXingLaunchGuardState)checkStateForBundle:(NSString *)bundleID {
    NSMutableDictionary *d = [self _loadForBundle:bundleID];

    // 若上次标记为 safeMode，继续安全模式（冷却到期则自动解除，见 kSafeModeCooldownSeconds）
    if ([d[@"safeMode"] boolValue]) {
        NSTimeInterval enteredAt = [d[@"safeModeEnteredAt"] doubleValue];
        if (enteredAt > 0 &&
            [[NSDate date] timeIntervalSince1970] - enteredAt >= kSafeModeCooldownSeconds) {
            d[@"safeMode"] = @NO;
            d[@"pending"] = @YES;
            d[@"unstableCount"] = @0;
            d[@"safeModeEnteredAt"] = @0;
            [self _save:d forBundle:bundleID];
            NSLog(@"[FlexPatch] 安全模式冷却已到期（%@），按正常启动重试", bundleID);
            return FLEXingLaunchGuardStateNormal;
        }
        return FLEXingLaunchGuardStateSafeMode;
    }

    // 若上次标记为 pending（启动未稳定），增加计数
    if ([d[@"pending"] boolValue]) {
        NSInteger count = [d[@"unstableCount"] integerValue] + 1;
        d[@"unstableCount"] = @(count);
        d[@"pending"] = @YES;

        if (count >= kUnstableThreshold) {
            // 进入安全模式（先只停用最近一条规则）
            d[@"safeMode"] = @YES;
            d[@"pending"] = @NO;
            d[@"safeModeEnteredAt"] = @([[NSDate date] timeIntervalSince1970]);
            [self _save:d forBundle:bundleID];
            NSLog(@"[FlexPatch] ⚠ 连续 %ld 次启动未达到稳定点（这不是确定崩溃判断）。已暂停规则 %.0f 分钟后自动重试。",
                  (long)count, kSafeModeCooldownSeconds / 60.0);
            return FLEXingLaunchGuardStateSafeMode;
        }

        [self _save:d forBundle:bundleID];
        NSLog(@"[FlexPatch] 启动守卫：连续未稳定次数 %ld（阈值 %ld）", (long)count, (long)kUnstableThreshold);
        return FLEXingLaunchGuardStateSuspect;
    }

    // 正常启动，标记为 pending（等待 markStable 调用）
    d[@"pending"] = @YES;
    d[@"unstableCount"] = @0;
    [self _save:d forBundle:bundleID];
    return FLEXingLaunchGuardStateNormal;
}

- (void)markStableForBundle:(NSString *)bundleID {
    NSMutableDictionary *d = [self _loadForBundle:bundleID];
    d[@"pending"] = @NO;
    d[@"unstableCount"] = @0;
    [self _save:d forBundle:bundleID];
}

- (BOOL)shouldSkipAllRulesForBundle:(NSString *)bundleID {
    NSDictionary *d = [self _loadForBundle:bundleID];
    if (![d[@"safeMode"] boolValue]) return NO;
    // 与 checkStateForBundle 同口径：冷却到期即不再跳过（热重载路径也走这里）。
    NSTimeInterval enteredAt = [d[@"safeModeEnteredAt"] doubleValue];
    return !(enteredAt > 0 &&
             [[NSDate date] timeIntervalSince1970] - enteredAt >= kSafeModeCooldownSeconds);
}

- (nullable NSString *)ruleUUIDToDisableForBundle:(NSString *)bundleID {
    NSDictionary *d = [self _loadForBundle:bundleID];
    return d[@"mostRecentRuleUUID"];
}

- (void)recordMostRecentRuleUUID:(NSString *)uuid forBundle:(NSString *)bundleID {
    NSMutableDictionary *d = [self _loadForBundle:bundleID];
    d[@"mostRecentRuleUUID"] = uuid;
    [self _save:d forBundle:bundleID];
}

- (void)exitSafeModeForBundle:(NSString *)bundleID {
    NSMutableDictionary *d = [self _loadForBundle:bundleID];
    d[@"safeMode"] = @NO;
    d[@"pending"] = @NO;
    d[@"unstableCount"] = @0;
    d[@"safeModeEnteredAt"] = @0;
    [self _save:d forBundle:bundleID];
    NSLog(@"[FlexPatch] 已退出安全模式（%@）", bundleID);
}

// 批次 2 新增：纯只读查询，不调用 _save:，不改变任何磁盘状态或崩溃计数。
- (BOOL)isStableForBundle:(NSString *)bundleID {
    NSDictionary *d = [self _loadForBundle:bundleID];
    if ([d[@"safeMode"] boolValue]) return NO;
    return ![d[@"pending"] boolValue];
}

@end
