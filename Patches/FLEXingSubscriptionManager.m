//
//  FLEXingSubscriptionManager.m
//  FlexPatch
//

#import "FLEXingSubscriptionManager.h"
#import "FLEXingRuleStore.h"
#import "FLEXingRuleModel.h"
#import <UIKit/UIKit.h> // UIApplicationDidBecomeActiveNotification
#import "Shared/FLEXingConfig.h" // FLEXING_ROOT_PATH_NS 宏

#ifndef FLEXING_MANAGER_APP
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>
#endif

// ─── FLEXingSubscription ──────────────────────────────────────────────────────

@implementation FLEXingSubscription

+ (instancetype)subscriptionWithName:(NSString *)name url:(NSString *)url {
    FLEXingSubscription *s = [FLEXingSubscription new];
    s.subscriptionUUID = [[NSUUID UUID] UUIDString];
    s.name     = name ?: @"未命名订阅源";
    s.urlString = url ?: @"";
    s.enabled  = YES;
    s.ruleCount = 0;
    return s;
}

+ (nullable instancetype)fromDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:NSDictionary.class]) return nil;
    FLEXingSubscription *s = [FLEXingSubscription new];
    s.subscriptionUUID = dict[@"subscriptionUUID"] ?: [[NSUUID UUID] UUIDString];
    s.name        = dict[@"name"]     ?: @"未命名订阅源";
    s.urlString   = dict[@"url"]      ?: @"";
    s.enabled     = dict[@"enabled"]  ? [dict[@"enabled"] boolValue] : YES;
    s.lastFetchedAt = dict[@"lastFetchedAt"];
    s.ruleCount   = [dict[@"ruleCount"] integerValue];
    s.etag        = dict[@"etag"];
    s.lastError   = dict[@"lastError"];
    return s;
}

- (NSDictionary *)toDictionary {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"subscriptionUUID"] = self.subscriptionUUID ?: @"";
    d[@"name"]    = self.name    ?: @"";
    d[@"url"]     = self.urlString ?: @"";
    d[@"enabled"] = @(self.enabled);
    d[@"ruleCount"] = @(self.ruleCount);
    if (self.lastFetchedAt) d[@"lastFetchedAt"] = self.lastFetchedAt;
    if (self.etag)          d[@"etag"]          = self.etag;
    if (self.lastError)     d[@"lastError"]     = self.lastError;
    return d;
}

- (id)copyWithZone:(nullable NSZone *)zone {
    return [FLEXingSubscription fromDictionary:[self toDictionary]];
}

@end

// ─── FLEXingSubscriptionManager ──────────────────────────────────────────────

@interface FLEXingSubscriptionManager ()
@property (nonatomic, strong) NSMutableArray<FLEXingSubscription *> *subscriptions;
@property (nonatomic, strong) NSLock *lock;
@end

// 默认定期刷新间隔：24小时
static const NSTimeInterval kFLEXingSubscriptionRefreshInterval = 24 * 60 * 60;

@implementation FLEXingSubscriptionManager

+ (instancetype)sharedManager {
    static FLEXingSubscriptionManager *m;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ m = [[FLEXingSubscriptionManager alloc] initPrivate]; });
    return m;
}

- (instancetype)initPrivate {
    self = [super init];
    _lock = [NSLock new];
    _subscriptions = [self _loadSubscriptions];
    // App 进入前台时检查是否需要刷新（避免常驻后台定时器）
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(_appDidBecomeActive:)
               name:UIApplicationDidBecomeActiveNotification
             object:nil];
    return self;
}

- (void)_appDidBecomeActive:(NSNotification *)note {
    [self refreshIfStaleWithInterval:kFLEXingSubscriptionRefreshInterval];
}

/// 检查所有启用的订阅源，若距上次拉取已超过 interval 秒则重新拉取
- (void)refreshIfStaleWithInterval:(NSTimeInterval)interval {
    NSArray<FLEXingSubscription *> *subs = [self allSubscriptions];
    NSDate *now = [NSDate date];
    for (FLEXingSubscription *sub in subs) {
        if (!sub.enabled) continue;
        // lastFetchedAt 格式：ISO8601 字符串；若为空则视为从未拉取
        NSDate *last = nil;
        if (sub.lastFetchedAt.length > 0) {
            NSISO8601DateFormatter *fmt = [NSISO8601DateFormatter new];
            last = [fmt dateFromString:sub.lastFetchedAt];
        }
        BOOL stale = !last || ([now timeIntervalSinceDate:last] > interval);
        if (stale) {
            NSLog(@"[FlexPatch] 订阅源 %@ 已过期，自动刷新", sub.name);
            [self fetchSubscription:sub completion:^(NSInteger count, NSError *error) {
                if (!error) {
                    NSLog(@"[FlexPatch] 自动刷新完成：%@ +%ld 条", sub.name, (long)count);
                } else {
                    NSLog(@"[FlexPatch] 自动刷新失败：%@ %@", sub.name, error.localizedDescription);
                }
            }];
        }
    }
}

+ (NSString *)subscriptionsPath {
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.roothide.flexpatch.subscriptions.json");
}

// ─── 加载 / 保存 ──────────────────────────────────────────────────────────────

- (NSMutableArray<FLEXingSubscription *> *)_loadSubscriptions {
    NSString *path = [FLEXingSubscriptionManager subscriptionsPath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        return [NSMutableArray array];
    }
    NSError *err = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&err];
    if (!data) return [NSMutableArray array];

    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![json isKindOfClass:NSArray.class]) return [NSMutableArray array];

    NSMutableArray *result = [NSMutableArray array];
    for (id item in (NSArray *)json) {
        FLEXingSubscription *s = [FLEXingSubscription fromDictionary:item];
        if (s) [result addObject:s];
    }
    return result;
}

- (void)_saveSubscriptions {
    NSMutableArray *dicts = [NSMutableArray array];
    for (FLEXingSubscription *s in _subscriptions) {
        [dicts addObject:[s toDictionary]];
    }
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dicts options:NSJSONWritingPrettyPrinted error:&err];
    if (!data) {
        NSLog(@"[FlexPatch] 订阅源保存失败：%@", err.localizedDescription);
        return;
    }
    NSString *path = [FLEXingSubscriptionManager subscriptionsPath];
    NSString *tmp  = [path stringByAppendingString:@".tmp"];
    [data writeToFile:tmp atomically:YES];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    [[NSFileManager defaultManager] moveItemAtPath:tmp toPath:path error:nil];
}

// ─── CRUD ─────────────────────────────────────────────────────────────────────

- (NSArray<FLEXingSubscription *> *)allSubscriptions {
    [_lock lock];
    NSArray *copy = [_subscriptions copy];
    [_lock unlock];
    return copy;
}

- (void)addSubscription:(FLEXingSubscription *)sub {
    if (!sub) return;
    // URL 必须是 HTTPS
    if (![sub.urlString hasPrefix:@"https://"]) {
        NSLog(@"[FlexPatch] 订阅源 URL 必须是 HTTPS：%@", sub.urlString);
        return;
    }
    [_lock lock];
    [_subscriptions addObject:sub];
    [self _saveSubscriptions];
    [_lock unlock];
}

- (void)updateSubscription:(FLEXingSubscription *)sub {
    [_lock lock];
    for (NSUInteger i = 0; i < _subscriptions.count; i++) {
        if ([_subscriptions[i].subscriptionUUID isEqualToString:sub.subscriptionUUID]) {
            [_subscriptions replaceObjectAtIndex:i withObject:sub];
            break;
        }
    }
    [self _saveSubscriptions];
    [_lock unlock];
}

- (void)removeSubscriptionWithUUID:(NSString *)uuid {
    [_lock lock];
    [_subscriptions filterUsingPredicate:[NSPredicate predicateWithFormat:@"subscriptionUUID != %@", uuid]];
    [self _saveSubscriptions];
    [_lock unlock];

    // 清理该订阅源在缓存中的规则
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    NSMutableArray<FLEXingRule *> *remaining = [[store allSubscribedRules] mutableCopy];
    [remaining filterUsingPredicate:[NSPredicate predicateWithFormat:@"subscriptionUUID != %@", uuid]];
    [store saveSubscribedRules:remaining error:nil];
}

// ─── 拉取单个订阅源 ───────────────────────────────────────────────────────────

- (void)fetchSubscription:(FLEXingSubscription *)sub
               completion:(void (^)(NSInteger rulesAdded, NSError * _Nullable error))completion {

    NSURL *url = [NSURL URLWithString:sub.urlString];
    if (!url || ![sub.urlString hasPrefix:@"https://"]) {
        NSError *err = [NSError errorWithDomain:@"FlexPatch" code:400
                                       userInfo:@{NSLocalizedDescriptionKey: @"订阅源 URL 无效或非 HTTPS"}];
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, err); });
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:30];
    // ETag 条件请求（304 节省流量）
    if (sub.etag.length > 0) {
        [req setValue:sub.etag forHTTPHeaderField:@"If-None-Match"];
    }
    [req setValue:@"FlexPatch/1.0" forHTTPHeaderField:@"User-Agent"];

    NSURLSession *session = [NSURLSession sharedSession];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req
                                           completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            [self _updateSub:sub error:error.localizedDescription];
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, error); });
            return;
        }

        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;

        // 304 Not Modified：缓存仍有效，无需更新
        if (http.statusCode == 304) {
            NSLog(@"[FlexPatch] 订阅源 %@ 未变化（304）", sub.name);
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, nil); });
            return;
        }

        if (http.statusCode != 200) {
            NSString *msg = [NSString stringWithFormat:@"HTTP %ld", (long)http.statusCode];
            [self _updateSub:sub error:msg];
            NSError *e = [NSError errorWithDomain:@"FlexPatch" code:http.statusCode
                                         userInfo:@{NSLocalizedDescriptionKey: msg}];
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, e); });
            return;
        }

        // 解析 JSON
        NSError *parseErr = nil;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseErr];
        NSArray *rawRules = nil;
        if ([json isKindOfClass:NSArray.class]) {
            rawRules = json;
        } else if ([json isKindOfClass:NSDictionary.class] && [json[@"rules"] isKindOfClass:NSArray.class]) {
            rawRules = json[@"rules"]; // 支持 {"rules": [...]} 包装格式
        }

        if (!rawRules) {
            NSString *msg = @"订阅源 JSON 格式无效（需为规则数组或 {rules:[...]} 对象）";
            [self _updateSub:sub error:msg];
            NSError *e = [NSError errorWithDomain:@"FlexPatch" code:422
                                         userInfo:@{NSLocalizedDescriptionKey: msg}];
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, e); });
            return;
        }

        // 解析规则，标记来源为订阅
        NSMutableArray<FLEXingRule *> *newRules = [NSMutableArray array];
        for (id item in rawRules) {
            FLEXingRule *r = [FLEXingRule fromDictionary:item];
            if (r) {
                r.source = FLEXingRuleSourceSubscribed;
                r.subscriptionUUID = sub.subscriptionUUID;
                [newRules addObject:r];
            }
        }

        // 合并到订阅缓存：先移除该源的旧规则，再加入新规则
        FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
        NSMutableArray<FLEXingRule *> *existing = [[store allSubscribedRules] mutableCopy];
        [existing filterUsingPredicate:[NSPredicate predicateWithFormat:@"subscriptionUUID != %@", sub.subscriptionUUID]];
        [existing addObjectsFromArray:newRules];
        [store saveSubscribedRules:existing error:nil];

        // 更新订阅记录元数据
        FLEXingSubscription *updated = [sub copy];
        updated.ruleCount = newRules.count;
        updated.lastError = nil;
        updated.lastFetchedAt = [self _iso8601Now];
        NSString *etag = [http allHeaderFields][@"ETag"];
        if (etag) updated.etag = etag;
        [self updateSubscription:updated];

        NSLog(@"[FlexPatch] 订阅源 %@ 拉取完成：%lu 条规则", sub.name, (unsigned long)newRules.count);
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(newRules.count, nil); });
    }];
    [task resume];
}

// ─── 拉取所有已启用的订阅源（串行） ──────────────────────────────────────────

- (void)fetchAllEnabledWithCompletion:(void (^)(NSInteger total, NSInteger failed))completion {
    NSArray<FLEXingSubscription *> *enabled = [self allSubscriptions];
    enabled = [enabled filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"enabled == YES"]];

    if (enabled.count == 0) {
        if (completion) completion(0, 0);
        return;
    }

    __block NSInteger totalRules = 0;
    __block NSInteger failCount  = 0;
    __block NSInteger remaining  = enabled.count;

    for (FLEXingSubscription *sub in enabled) {
        [self fetchSubscription:sub completion:^(NSInteger rulesAdded, NSError *error) {
            if (error) failCount++;
            else totalRules += rulesAdded;
            remaining--;
            if (remaining == 0) {
                if (completion) completion(totalRules, failCount);
            }
        }];
    }
}

// ─── 工具方法 ─────────────────────────────────────────────────────────────────

- (NSString *)_iso8601Now {
    NSISO8601DateFormatter *fmt = [NSISO8601DateFormatter new];
    return [fmt stringFromDate:[NSDate date]];
}

- (void)_updateSub:(FLEXingSubscription *)sub error:(NSString *)msg {
    FLEXingSubscription *updated = [sub copy];
    updated.lastError = msg;
    updated.lastFetchedAt = [self _iso8601Now];
    [self updateSubscription:updated];
    NSLog(@"[FlexPatch] 订阅源 %@ 拉取失败：%@", sub.name, msg);
}

@end
