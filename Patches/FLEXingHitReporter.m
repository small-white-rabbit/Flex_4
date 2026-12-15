//
//  FLEXingHitReporter.m
//  FlexPatch — 把规则命中统计定期写入当前 App 容器
//
//  管理 App 不能读目标进程内存，命中数只能通过文件跨进程传递：
//  注入侧每 2 秒把 FLEXingUnitEngine 的内存快照写到自己的容器，
//  管理 App 在规则列表里读取并展示。
//
//  2026-12-13：同一份快照里追加每条规则的装载状态（status），没有命中记录的规则
//  以 statusOnly 条目出现，管理 App 据此显示「类未加载 / 方法不存在 / 签名不支持」。
//

#import "FLEXingHitReporter.h"
#import "FLEXingHitStats.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingViewEngine.h"
#import "FLEXingRuleModel.h"
#import <UIKit/UIKit.h>

static NSString *gFLEXingHitBundleID;
static NSString *gFLEXingHitFingerprint;
static dispatch_source_t gFLEXingHitTimer;
/// 装载状态登记：ruleUUID → 规则对象（引擎改的就是这些对象的 installStatus）
static NSMutableDictionary<NSString *, FLEXingRule *> *gFLEXingTrackedRules;
/// onViewAppear 排队、尚未交给引擎的规则 UUID
static NSMutableSet<NSString *> *gFLEXingQueuedRuleUUIDs;

@interface FLEXingHitReporter ()
+ (NSDictionary<NSString *, FLEXingRule *> *)_trackedSnapshot;
@end

@implementation FLEXingHitReporter

+ (NSLock *)reporterLock {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

+ (void)trackInstalledRules:(NSArray<FLEXingRule *> *)installed
                queuedRules:(NSArray<FLEXingRule *> *)queued
                    replace:(BOOL)replace {
    NSLock *lock = [self reporterLock];
    [lock lock];
    if (!gFLEXingTrackedRules) gFLEXingTrackedRules = [NSMutableDictionary dictionary];
    if (!gFLEXingQueuedRuleUUIDs) gFLEXingQueuedRuleUUIDs = [NSMutableSet set];
    if (replace) {
        [gFLEXingTrackedRules removeAllObjects];
        [gFLEXingQueuedRuleUUIDs removeAllObjects];
    }
    for (FLEXingRule *rule in installed) {
        if (rule.ruleUUID.length == 0) continue;
        gFLEXingTrackedRules[rule.ruleUUID] = rule;
        [gFLEXingQueuedRuleUUIDs removeObject:rule.ruleUUID];   // 排队规则补装后转正
    }
    for (FLEXingRule *rule in queued) {
        if (rule.ruleUUID.length == 0) continue;
        gFLEXingTrackedRules[rule.ruleUUID] = rule;
        [gFLEXingQueuedRuleUUIDs addObject:rule.ruleUUID];
    }
    gFLEXingHitFingerprint = nil;   // 状态集合变了，下一次 flush 必须重写
    [lock unlock];
}

/// 当前登记规则的装载状态：ruleUUID → status 字符串（空状态不输出）。
+ (NSDictionary<NSString *, NSString *> *)_statusSnapshot {
    NSLock *lock = [self reporterLock];
    [lock lock];
    NSDictionary<NSString *, FLEXingRule *> *tracked = [gFLEXingTrackedRules copy];
    NSSet<NSString *> *queued = [gFLEXingQueuedRuleUUIDs copy];
    [lock unlock];

    NSMutableDictionary<NSString *, NSString *> *result = [NSMutableDictionary dictionary];
    for (NSString *uuid in tracked) {
        FLEXingRule *rule = tracked[uuid];
        NSString *status = rule.installStatus;
        if (status.length == 0 && [queued containsObject:uuid]) status = @"queued";
        // 已随本轮规则装载、但还没有任何引擎回写状态（常见于尚未匹配到视图的
        // L2/L3 延迟规则）：给出 pending，管理 App 才能把「已装载未触发」和
        // 「根本没上报 / 没注入」区分开。
        if (status.length == 0) status = @"pending";
        if (!rule.enabled) status = @"disabled";
        if (status.length == 0) continue;
        result[uuid] = [status copy];
    }
    return result;
}

/// 登记规则的 action/layer 快照：命中条目带上动作与层级，规则检查页才能把
/// 「方法层规则」和「视图层规则」分开用不同的效果口径展示。
+ (NSDictionary<NSString *, FLEXingRule *> *)_trackedSnapshot {
    NSLock *lock = [self reporterLock];
    [lock lock];
    NSDictionary<NSString *, FLEXingRule *> *tracked = [gFLEXingTrackedRules copy];
    [lock unlock];
    return tracked ?: @{};
}

+ (void)startForBundle:(NSString *)bundleID {
    [self stopTimer];

    NSLock *lock = [self reporterLock];
    [lock lock];
    gFLEXingHitBundleID = [bundleID copy];
    gFLEXingHitFingerprint = nil;
    [lock unlock];

    // 先写一次空快照，清掉上次运行遗留的命中数，避免误判"这条生效了"。
    [self flush];

    if (bundleID.length == 0) return;

    dispatch_queue_t queue = dispatch_queue_create("com.flexpatch.hit-reporter",
                                                   DISPATCH_QUEUE_SERIAL);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                              2 * NSEC_PER_SEC,
                              1 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        [FLEXingHitReporter flush];
    });

    [lock lock];
    gFLEXingHitTimer = timer;
    [lock unlock];
    dispatch_resume(timer);

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center removeObserver:self name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self
               selector:@selector(_appDidEnterBackground)
                   name:UIApplicationDidEnterBackgroundNotification
                 object:nil];
}

+ (void)_appDidEnterBackground {
    [self flush];
}

+ (void)flush {
    NSLock *lock = [self reporterLock];
    [lock lock];
    NSString *bundleID = gFLEXingHitBundleID;
    NSString *lastFingerprint = gFLEXingHitFingerprint;
    [lock unlock];

    if (bundleID.length == 0) return;

    // L1 方法规则 + L2/L3 视图规则都要统计，否则"隐藏类"规则永远显示未命中。
    NSMutableDictionary<NSString *, NSDictionary<NSString *, id> *> *snapshot =
        [[[FLEXingUnitEngine sharedEngine] hitSnapshot] mutableCopy];
    NSDictionary<NSString *, NSDictionary<NSString *, id> *> *viewSnapshot =
        [[FLEXingViewEngine sharedEngine] hitSnapshot];
    for (NSString *uuid in viewSnapshot) {
        NSDictionary *viewEntry = viewSnapshot[uuid];
        NSDictionary *unitEntry = snapshot[uuid];
        if (!unitEntry) {
            snapshot[uuid] = viewEntry;
            continue;
        }
        NSInteger count = [unitEntry[@"count"] integerValue] + [viewEntry[@"count"] integerValue];
        NSTimeInterval last = MAX([unitEntry[@"last"] doubleValue],
                                  [viewEntry[@"last"] doubleValue]);
        snapshot[uuid] = @{@"count": @(count), @"last": @(last)};
    }

    // 装载状态并入同一份快照：有命中记录的追加 status；没有的以 statusOnly 条目出现
    // （管理 App 看到 statusOnly 就不显示「本次未命中」，只显示状态）。
    NSDictionary<NSString *, NSString *> *statuses = [self _statusSnapshot];
    for (NSString *uuid in statuses) {
        NSMutableDictionary *entry = [snapshot[uuid] mutableCopy];
        if (!entry) {
            entry = [NSMutableDictionary dictionaryWithDictionary:@{
                @"count": @0, @"last": @0, @"statusOnly": @YES,
            }];
        }
        entry[@"status"] = statuses[uuid];
        snapshot[uuid] = entry;
    }

    // 动作 / 层级并入命中条目：规则检查页据此区分方法层与视图层效果口径。
    NSDictionary<NSString *, FLEXingRule *> *tracked = [self _trackedSnapshot];
    for (NSString *uuid in tracked) {
        FLEXingRule *rule = tracked[uuid];
        NSMutableDictionary *entry = [snapshot[uuid] mutableCopy];
        if (!entry) continue;
        entry[@"action"] = @(rule.action);
        entry[@"layer"] = @(rule.layer);
        snapshot[uuid] = entry;
    }

    NSMutableString *fingerprint = [NSMutableString string];
    for (NSString *uuid in [snapshot.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *entry = snapshot[uuid];
        [fingerprint appendFormat:@"%@:%@:%@:%@:%@:%@;", uuid, entry[@"count"], entry[@"last"],
                                  entry[@"status"] ?: @"", entry[@"action"] ?: @"", entry[@"layer"] ?: @""];
    }
    if (lastFingerprint && [fingerprint isEqualToString:lastFingerprint]) return;

    if ([FLEXingHitStats writeSnapshot:snapshot bundleID:bundleID]) {
        [lock lock];
        gFLEXingHitFingerprint = [fingerprint copy];
        [lock unlock];
    }
}

+ (void)stopTimer {
    NSLock *lock = [self reporterLock];
    [lock lock];
    dispatch_source_t timer = gFLEXingHitTimer;
    gFLEXingHitTimer = nil;
    [lock unlock];
    if (timer) dispatch_source_cancel(timer);
}

+ (void)stop {
    [self stopTimer];

    NSLock *lock = [self reporterLock];
    [lock lock];
    NSString *bundleID = gFLEXingHitBundleID;
    gFLEXingHitBundleID = nil;
    gFLEXingHitFingerprint = nil;
    [gFLEXingTrackedRules removeAllObjects];
    [gFLEXingQueuedRuleUUIDs removeAllObjects];
    [lock unlock];

    if (bundleID.length > 0) {
        [FLEXingHitStats writeSnapshot:@{} bundleID:bundleID];
    }
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
