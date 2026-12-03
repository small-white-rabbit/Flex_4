//
//  FLEXingHitReporter.m
//  FlexPatch — 把规则命中统计定期写入当前 App 容器
//
//  管理 App 不能读目标进程内存，命中数只能通过文件跨进程传递：
//  注入侧每 2 秒把 FLEXingUnitEngine 的内存快照写到自己的容器，
//  管理 App 在规则列表里读取并展示。
//

#import "FLEXingHitReporter.h"
#import "FLEXingHitStats.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingViewEngine.h"
#import <UIKit/UIKit.h>

static NSString *gFLEXingHitBundleID;
static NSString *gFLEXingHitFingerprint;
static dispatch_source_t gFLEXingHitTimer;

@implementation FLEXingHitReporter

+ (NSLock *)reporterLock {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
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

    NSMutableString *fingerprint = [NSMutableString string];
    for (NSString *uuid in [snapshot.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *entry = snapshot[uuid];
        [fingerprint appendFormat:@"%@:%@:%@;", uuid, entry[@"count"], entry[@"last"]];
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
    [lock unlock];

    if (bundleID.length > 0) {
        [FLEXingHitStats writeSnapshot:@{} bundleID:bundleID];
    }
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
