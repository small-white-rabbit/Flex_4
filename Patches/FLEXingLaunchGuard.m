//
//  FLEXingLaunchGuard.m
//  FlexPatch
//

#import "FLEXingLaunchGuard.h"
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>

static const NSInteger kUnstableThreshold = 3; // 连续3次未稳定触发停用

@implementation FLEXingLaunchGuard

+ (instancetype)sharedGuard {
    static FLEXingLaunchGuard *g;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ g = [FLEXingLaunchGuard new]; });
    return g;
}

- (NSString *)_guardPathForBundle:(NSString *)bundleID {
    NSString *safe = [bundleID stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    NSString *name = [NSString stringWithFormat:@"com.roothide.flexpatch.guard.%@.plist", safe];
    return ROOT_PATH_NS([@"/var/mobile/Library/Preferences/" stringByAppendingString:name]);
}

- (NSMutableDictionary *)_loadForBundle:(NSString *)bundleID {
    NSString *path = [self _guardPathForBundle:bundleID];
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
    return d ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

- (void)_save:(NSDictionary *)dict forBundle:(NSString *)bundleID {
    NSString *path = [self _guardPathForBundle:bundleID];
    [dict writeToFile:path atomically:YES];
}

- (FLEXingLaunchGuardState)checkStateForBundle:(NSString *)bundleID {
    NSMutableDictionary *d = [self _loadForBundle:bundleID];

    // 若上次标记为 safeMode，继续安全模式
    if ([d[@"safeMode"] boolValue]) return FLEXingLaunchGuardStateSafeMode;

    // 若上次标记为 pending（启动未稳定），增加计数
    if ([d[@"pending"] boolValue]) {
        NSInteger count = [d[@"unstableCount"] integerValue] + 1;
        d[@"unstableCount"] = @(count);
        d[@"pending"] = @YES;

        if (count >= kUnstableThreshold) {
            // 进入安全模式（先只停用最近一条规则）
            d[@"safeMode"] = @YES;
            d[@"pending"] = @NO;
            [self _save:d forBundle:bundleID];
            NSLog(@"[FlexPatch] ⚠ 连续 %ld 次启动未达到稳定点（这不是确定崩溃判断）。已暂停规则，可在设置中恢复。", (long)count);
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
    return [d[@"safeMode"] boolValue];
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
