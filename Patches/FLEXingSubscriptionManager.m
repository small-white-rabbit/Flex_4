//
//  FLEXingSubscriptionManager.m
//  FlexPatch
//

#import "FLEXingSubscriptionManager.h"
#import "FLEXingRuleStore.h"
#import "FLEXingRuleModel.h"
#import <UIKit/UIKit.h> // UIApplicationDidBecomeActiveNotification
#import "Shared/FLEXingConfig.h" // FLEXING_ROOT_PATH_NS 宏
#import "Shared/FLEXingNetBroker.h"

#ifndef FLEXING_MANAGER_APP
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>
#endif

/// 订阅规则合并锁（定义在下方，供删除订阅等更早的方法使用）。
static NSLock *FLEXingSubscriptionRuleMergeLock(void);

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
static NSString * const kFLEXingSubscriptionRefreshIntervalKey = @"FLEXingSubscriptionRefreshInterval";
static const NSTimeInterval kFLEXingSubscriptionDefaultRefreshInterval = 24 * 60 * 60;

@implementation FLEXingSubscriptionManager

+ (instancetype)sharedManager {
    static FLEXingSubscriptionManager *m;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ m = [[FLEXingSubscriptionManager alloc] initPrivate]; });
    return m;
}

+ (NSTimeInterval)autoRefreshInterval {
    id value = FLEXingLoadPreferences()[kFLEXingSubscriptionRefreshIntervalKey];
    if (![value isKindOfClass:NSNumber.class]) {
        return kFLEXingSubscriptionDefaultRefreshInterval;
    }
    return MAX(0.0, [(NSNumber *)value doubleValue]);
}

+ (void)setAutoRefreshInterval:(NSTimeInterval)interval {
    NSMutableDictionary *preferences = [FLEXingLoadPreferences() mutableCopy] ?: [NSMutableDictionary dictionary];
    preferences[kFLEXingSubscriptionRefreshIntervalKey] = @(MAX(0.0, interval));

    NSString *directory = [FLEXingPreferencesPath() stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    [preferences writeToFile:FLEXingPreferencesPath() atomically:YES];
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
    NSTimeInterval interval = [FLEXingSubscriptionManager autoRefreshInterval];
    if (interval <= 0) return; // 0 = 关闭自动刷新
    [self refreshIfStaleWithInterval:interval];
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

    // 清理该订阅源在缓存中的规则（与订阅更新共用同一把锁，避免并发丢规则）
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    NSLock *mergeLock = FLEXingSubscriptionRuleMergeLock();
    [mergeLock lock];
    NSMutableArray<FLEXingRule *> *remaining = [[store allSubscribedRules] mutableCopy];
    [remaining filterUsingPredicate:[NSPredicate predicateWithFormat:@"subscriptionUUID != %@", uuid]];
    [store saveSubscribedRules:remaining error:nil];
    [mergeLock unlock];
}

- (nullable FLEXingSubscription *)subscriptionWithUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    [_lock lock];
    FLEXingSubscription *found = nil;
    for (FLEXingSubscription *sub in _subscriptions) {
        if ([sub.subscriptionUUID isEqualToString:uuid]) {
            found = sub;
            break;
        }
    }
    [_lock unlock];
    return found;
}

- (nullable NSString *)displayNameForUUID:(NSString *)uuid {
    return [self subscriptionWithUUID:uuid].name;
}

- (BOOL)moveSubscriptionWithUUID:(NSString *)uuid byOffset:(NSInteger)offset {
    if (uuid.length == 0 || offset == 0) return NO;

    [_lock lock];
    NSUInteger index = NSNotFound;
    for (NSUInteger i = 0; i < _subscriptions.count; i++) {
        if ([_subscriptions[i].subscriptionUUID isEqualToString:uuid]) {
            index = i;
            break;
        }
    }

    BOOL moved = NO;
    if (index != NSNotFound) {
        NSInteger target = (NSInteger)index + offset;
        if (target >= 0 && target < (NSInteger)_subscriptions.count && target != (NSInteger)index) {
            FLEXingSubscription *sub = _subscriptions[index];
            [_subscriptions removeObjectAtIndex:index];
            [_subscriptions insertObject:sub atIndex:(NSUInteger)target];
            [self _saveSubscriptions];
            moved = YES;
        }
    }
    [_lock unlock];
    return moved;
}

// ─── 拉取单个订阅源 ───────────────────────────────────────────────────────────

/// 国行设备未授权 App 联网时，CFNetwork 会直接返回 -1020（NSURLErrorDataNotAllowed，
/// “A data connection is not currently allowed.”）；部分系统版本只表现为
/// -1009（NotConnectedToInternet，“似乎已断开与互联网的连接”）。这两种都不是
/// URL/服务端问题，重试同一个 App 内的连接没有意义，需要换一条链路（SpringBoard 代发）。
static BOOL FLEXingSubscriptionErrorIsNetworkPermissionDenied(NSError *error) {
    if (![error.domain isEqualToString:NSURLErrorDomain]) return NO;
    return error.code == NSURLErrorDataNotAllowed ||
           error.code == NSURLErrorNotConnectedToInternet;
}

/// 直连订阅文件大小上限，防止异常源把内存/磁盘打满。
static const unsigned long long kFLEXingSubscriptionMaxDownloadBytes = 64ULL * 1024 * 1024;

/// 规则库文件在多订阅并发更新时会被同时读改写，必须串行化，
/// 否则后保存的订阅会丢掉前一个订阅刚写入的规则。
static NSLock *FLEXingSubscriptionRuleMergeLock(void) {
    static NSLock *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [NSLock new];
    });
    return lock;
}

/// 把 GitHub 页面链接（Blob / Raw / Gist）转成可直接下载的原始文件地址。
/// 用户从浏览器地址栏复制过来的通常是网页地址，直接请求会拿到 HTML 而不是 JSON。
static NSString *FLEXingNormalizeGitHubRawURLString(NSString *urlString) {
    if (urlString.length == 0) return urlString;

    NSURLComponents *components = [NSURLComponents componentsWithString:urlString];
    if (!components || ![components.scheme.lowercaseString isEqualToString:@"https"]) {
        return urlString;
    }

    NSString *host = components.host.lowercaseString;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *part in [components.path componentsSeparatedByString:@"/"]) {
        if (part.length > 0) [parts addObject:part];
    }

    // https://github.com/{owner}/{repo}/blob/{ref}/{path}
    // https://github.com/{owner}/{repo}/raw/{ref}/{path}
    if (([host isEqualToString:@"github.com"] || [host isEqualToString:@"www.github.com"]) &&
        parts.count >= 5 &&
        ([parts[2] isEqualToString:@"blob"] || [parts[2] isEqualToString:@"raw"])) {
        NSString *owner = parts[0];
        NSString *repo = parts[1];
        NSString *ref = parts[3];
        NSString *path = [[parts subarrayWithRange:NSMakeRange(4, parts.count - 4)]
                          componentsJoinedByString:@"/"];
        return [NSString stringWithFormat:@"https://raw.githubusercontent.com/%@/%@/%@/%@",
                owner, repo, ref, path];
    }

    // https://gist.github.com/{user}/{gistID} → 第一个文件的原始内容
    if ([host isEqualToString:@"gist.github.com"] && parts.count >= 2) {
        return [NSString stringWithFormat:@"https://gist.githubusercontent.com/%@/%@/raw",
                parts[0], parts[1]];
    }

    return urlString;
}

- (void)fetchSubscription:(FLEXingSubscription *)sub
               completion:(void (^)(NSInteger rulesAdded, NSError * _Nullable error))completion {

    NSString *normalizedURLString = FLEXingNormalizeGitHubRawURLString(sub.urlString);
    if (![normalizedURLString isEqualToString:sub.urlString]) {
        NSLog(@"[FlexPatch] 订阅源 %@ 已转换为 GitHub 原始文件地址：%@", sub.name, normalizedURLString);
    }

    NSURL *url = [NSURL URLWithString:normalizedURLString];
    if (!url || ![normalizedURLString hasPrefix:@"https://"]) {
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

    // 独立会话而不是 sharedSession：允许蜂窝 / 昂贵网络，避免默认策略在
    // 无 Wi-Fi 时直接判失败；同时不落磁盘缓存，保证每次都拿最新规则。
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.timeoutIntervalForRequest = 30;
    // 规则文件可能较大，资源超时给到 5 分钟，避免慢速网络下 64MB 文件被提前掐断。
    configuration.timeoutIntervalForResource = 300;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.allowsCellularAccess = YES;
    configuration.allowsExpensiveNetworkAccess = YES;
    configuration.allowsConstrainedNetworkAccess = YES;

    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    NSURLSessionDownloadTask *task =
        [session downloadTaskWithRequest:req
                       completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        [session finishTasksAndInvalidate];

        if (error) {
            if (FLEXingSubscriptionErrorIsNetworkPermissionDenied(error)) {
                NSLog(@"[FlexPatch] 订阅源 %@ 直连被系统拒绝（%ld），尝试 SpringBoard 代发",
                      sub.name, (long)error.code);
                [self _fetchSubscriptionViaBroker:sub
                                          request:req
                                    originalError:error
                                       completion:completion];
                return;
            }
            [self _updateSub:sub error:error.localizedDescription];
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, error); });
            return;
        }

        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class]
            ? (NSHTTPURLResponse *)response : nil;
        NSInteger statusCode = http.statusCode;
        NSDictionary *headers = http.allHeaderFields ?: @{};

        // 304 没有响应体，直接走未变化分支。
        if (statusCode != 304) {
            NSString *invalidMessage = nil;
            if (!location) {
                invalidMessage = @"下载完成但没有收到文件";
            } else {
                NSDictionary *attributes =
                    [NSFileManager.defaultManager attributesOfItemAtPath:location.path error:nil];
                unsigned long long fileSize = [attributes[NSFileSize] unsignedLongLongValue];
                if (statusCode == 200 && fileSize == 0) {
                    invalidMessage = @"订阅源返回了空文件，已保留上一次的规则";
                } else if (fileSize > kFLEXingSubscriptionMaxDownloadBytes) {
                    invalidMessage = @"订阅源文件过大（超过 64MB）";
                }
            }
            if (invalidMessage.length > 0) {
                [self _updateSub:sub error:invalidMessage];
                NSError *invalidError = [NSError errorWithDomain:@"FlexPatch" code:422
                                                        userInfo:@{NSLocalizedDescriptionKey: invalidMessage}];
                if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, invalidError); });
                return;
            }
        }

        // 先校验状态码与体积，再读入内存解析；location 在回调返回后会被系统删除。
        NSData *data = location ? [NSData dataWithContentsOfFile:location.path] : nil;
        if (!data) data = [NSData data];

        [self _finishFetchSubscription:sub
                            statusCode:statusCode
                               headers:headers
                                  data:data
                            completion:completion];
    }];
    [task resume];
}

/// 直连被系统拒绝时的兜底：把同一个请求交给 SpringBoard（Apple 平台进程，
/// 不受国行「应用联网授权」限制）代发，结果回读到本地后走同一套解析逻辑。
- (void)_fetchSubscriptionViaBroker:(FLEXingSubscription *)sub
                            request:(NSURLRequest *)request
                      originalError:(NSError *)originalError
                         completion:(void (^)(NSInteger rulesAdded, NSError * _Nullable error))completion {
    // 代发只是兜底：服务没就绪时立刻返回，不要让用户白等 45 秒。
    if (!FLEXingNetBrokerServerIsAvailable()) {
        NSString *message = [NSString stringWithFormat:
            @"%@\n\n直连被系统拒绝，且没有检测到 SpringBoard 代发服务"
            @"（通常是插件没有注入 SpringBoard，可在「订阅源 → 网络代理诊断」查看）。",
            originalError.localizedDescription ?: @"网络不可用"];
        [self _updateSub:sub error:message];
        NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:message
                                                                      forKey:NSLocalizedDescriptionKey];
        if (originalError) info[NSUnderlyingErrorKey] = originalError;
        NSError *error = [NSError errorWithDomain:NSURLErrorDomain
                                             code:NSURLErrorDataNotAllowed
                                         userInfo:info];
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, error); });
        return;
    }

    NSTimeInterval timeout = request.timeoutInterval > 0 ? request.timeoutInterval : 30.0;
    __weak typeof(self) weakSelf = self;
    FLEXingNetBrokerFetch(request.URL.absoluteString,
                          [request allHTTPHeaderFields],
                          timeout,
                          ^(NSInteger statusCode, NSDictionary *responseHeaders, NSData *data, NSError *brokerError) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        if (brokerError) {
            NSString *reason = brokerError.localizedDescription ?: @"请求失败";
            NSString *message = [NSString stringWithFormat:
                @"%@\n\n如果设备已联网仍然失败，通常是国行设备没有给本 App 授予联网权限"
                @"（系统提示：A data connection is not currently allowed.）。"
                @"请先在「设置 → 蜂窝网络」里允许 FLEXing；若列表中没有这一项，"
                @"可先连接 Wi-Fi 或安装联网权限修复插件后重试。", reason];
            [strongSelf _updateSub:sub error:message];
            NSError *error = [NSError errorWithDomain:NSURLErrorDomain
                                                 code:NSURLErrorDataNotAllowed
                                             userInfo:@{NSLocalizedDescriptionKey: message,
                                                        NSUnderlyingErrorKey: originalError ?: brokerError}];
            if (completion) completion(0, error);
            return;
        }

        [strongSelf _finishFetchSubscription:sub
                                  statusCode:statusCode
                                     headers:responseHeaders
                                        data:data
                                  completion:completion];
    });
}

- (void)_finishFetchSubscription:(FLEXingSubscription *)sub
                      statusCode:(NSInteger)statusCode
                         headers:(NSDictionary *)headers
                            data:(NSData *)data
                      completion:(void (^)(NSInteger rulesAdded, NSError * _Nullable error))completion {

    // 304 Not Modified：缓存仍有效，无需更新
    if (statusCode == 304) {
        NSLog(@"[FlexPatch] 订阅源 %@ 未变化（304）", sub.name);
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, nil); });
        return;
    }

    if (statusCode != 200) {
        NSString *msg = statusCode > 0
            ? [NSString stringWithFormat:@"HTTP %ld", (long)statusCode]
            : @"没有收到 HTTP 响应";
        [self _updateSub:sub error:msg];
        NSError *e = [NSError errorWithDomain:@"FlexPatch" code:statusCode > 0 ? statusCode : 500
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
        NSString *contentType = headers[@"Content-Type"] ?: headers[@"content-type"];
        BOOL looksLikeHTML = [contentType isKindOfClass:NSString.class] &&
                             [contentType.lowercaseString containsString:@"text/html"];
        NSString *msg = looksLikeHTML
            ? @"订阅源返回的是网页而不是规则 JSON。GitHub 链接请使用 Raw 或 Blob 文件地址。"
            : @"订阅源 JSON 格式无效（需为规则数组或 {rules:[...]} 对象）";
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

    // 解析出 0 条可用规则时视为失败：宁可保留上一次成功导入的规则，
    // 也不能把该订阅源的规则清空（否则一次异常响应就会让规则全部消失）。
    if (newRules.count == 0) {
        NSString *msg = @"订阅源里没有解析出可用规则，已保留上一次的规则";
        [self _updateSub:sub error:msg];
        NSError *e = [NSError errorWithDomain:@"FlexPatch" code:422
                                     userInfo:@{NSLocalizedDescriptionKey: msg}];
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, e); });
        return;
    }

    // 合并到订阅缓存：先移除该源的旧规则，再加入新规则。
    // 多个订阅并行更新时，读改写必须串行，否则后保存的会覆盖掉其他订阅刚写入的规则。
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    NSLock *mergeLock = FLEXingSubscriptionRuleMergeLock();
    [mergeLock lock];
    NSMutableArray<FLEXingRule *> *existing = [[store allSubscribedRules] mutableCopy];
    [existing filterUsingPredicate:[NSPredicate predicateWithFormat:@"subscriptionUUID != %@", sub.subscriptionUUID]];
    [existing addObjectsFromArray:newRules];
    NSError *saveError = nil;
    BOOL saved = [store saveSubscribedRules:existing error:&saveError];
    [mergeLock unlock];

    // 写盘失败时规则文件保持旧版本，不能把订阅元数据改成成功。
    if (!saved) {
        NSString *msg = saveError.localizedDescription ?: @"规则写入失败，已保留上一次的规则";
        [self _updateSub:sub error:msg];
        NSError *e = [NSError errorWithDomain:@"FlexPatch" code:500
                                     userInfo:@{NSLocalizedDescriptionKey: msg}];
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, e); });
        return;
    }

    // 更新订阅记录元数据
    FLEXingSubscription *updated = [sub copy];
    updated.ruleCount = newRules.count;
    updated.lastError = nil;
    updated.lastFetchedAt = [self _iso8601Now];
    NSString *etag = headers[@"ETag"];
    if ([etag isKindOfClass:NSString.class] && etag.length > 0) updated.etag = etag;
    [self updateSubscription:updated];

    NSLog(@"[FlexPatch] 订阅源 %@ 拉取完成：%lu 条规则", sub.name, (unsigned long)newRules.count);

    // 通知本进程内的规则列表 / 智能识别中心刷新缓存（Darwin 通知只到注入侧）。
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:FLEXingRuleStoreDidReloadNotification
                                                            object:nil];
    });

    if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(newRules.count, nil); });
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
