//
//  FLEXingNetBroker.m
//  FlexPatch — 借用 SpringBoard 代发 HTTPS 请求
//

#import "FLEXingNetBroker.h"
#import "FLEXingConfig.h"
#import <CoreFoundation/CoreFoundation.h>
#import <fcntl.h>
#import <unistd.h>

#ifndef FLEXING_MANAGER_APP
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>
#endif

NSString * const FLEXingNetBrokerRequestNotification =
    @"com.github.devnoname120.flexing.netbroker.request";
NSString * const FLEXingNetBrokerResponseNotification =
    @"com.github.devnoname120.flexing.netbroker.response";
NSString * const FLEXingNetBrokerHeartbeatNotification =
    @"com.github.devnoname120.flexing.netbroker.heartbeat";

static NSString * const kFLEXingNetBrokerRequestSuffix  = @".req.json";
static NSString * const kFLEXingNetBrokerResponseSuffix = @".res.json";
static NSString * const kFLEXingNetBrokerBodySuffix     = @".res.body";
/// SpringBoard 侧启动后落的心跳文件，客户端/诊断界面用它判断代发服务是否真的在运行。
static NSString * const kFLEXingNetBrokerStatusFileName = @"server.status.json";
static const NSTimeInterval kFLEXingNetBrokerRequestMaxAge = 120.0;
// 单次订阅响应体上限。规则库可能很大，这里只防 SpringBoard 被异常大响应拖垮；
// 64MB 远高于正常订阅规则体积。响应体单独落文件，不放进 JSON / base64。
static const NSUInteger kFLEXingNetBrokerMaxResponseBytes = 64 * 1024 * 1024;
static const NSTimeInterval kFLEXingNetBrokerPollInterval = 0.12;

static NSString * const kFLEXingNetBrokerRelativeDirectory =
    @"/var/mobile/Library/Preferences/FLEXingNetBroker";

/// 请求/响应文件目录候选。roothide 的 jbroot() 只在文件已存在时才重写路径，
/// 管理 App 与注入侧可能解析出不同目录，所以两边都按「jbroot 候选 + 真实路径」
/// 全量尝试，保证至少有一个共同位置。
static NSArray<NSString *> *FLEXingNetBrokerDirectories(void) {
    NSMutableArray<NSString *> *directories = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *path) {
        if (path.length == 0) return;
        if (![directories containsObject:path]) [directories addObject:path];
    };

    // 真实路径优先：管理 App 与 SpringBoard 都能直接访问，是两边最稳的交集。
    add(kFLEXingNetBrokerRelativeDirectory);
    // 必须传字面量：部分越狱 SDK 的 ROOT_PATH_NS 用 Objective-C 字符串字面量拼接实现。
    add(FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/FLEXingNetBroker"));
#ifdef FLEXING_MANAGER_APP
    for (NSString *prefix in FLEXingRootPrefixCandidates()) {
        add([prefix stringByAppendingString:kFLEXingNetBrokerRelativeDirectory]);
    }
#endif
    // 额外兜底：/var/tmp 对系统进程与 no-sandbox App 都可写。
    add(@"/var/tmp/FLEXingNetBroker");
    return directories;
}

static BOOL FLEXingNetBrokerEnsureDirectoryAtPath(NSString *directory) {
    BOOL isDirectory = NO;
    NSFileManager *manager = NSFileManager.defaultManager;
    if ([manager fileExistsAtPath:directory isDirectory:&isDirectory]) {
        return isDirectory;
    }
    return [manager createDirectoryAtPath:directory
              withIntermediateDirectories:YES
                               attributes:@{NSFilePosixPermissions: @(0755)}
                                    error:nil];
}

/// 选第一个可写目录（客户端写请求用）。都不行时返回 nil。
static NSString *FLEXingNetBrokerWritableDirectory(void) {
    for (NSString *directory in FLEXingNetBrokerDirectories()) {
        if (FLEXingNetBrokerEnsureDirectoryAtPath(directory)) return directory;
    }
    return nil;
}

static void FLEXingNetBrokerPostDarwin(NSString *name) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)name,
                                         NULL, NULL, YES);
}

static BOOL FLEXingNetBrokerIsSpringBoardProcess(void) {
    NSString *bundleIdentifier = NSBundle.mainBundle.bundleIdentifier ?: @"";
    if ([bundleIdentifier isEqualToString:@"com.apple.springboard"]) return YES;
    // 个别越狱/注入器在 %ctor 阶段拿不到 mainBundle 的标识，补进程名与可执行路径判断。
    NSString *processName = NSProcessInfo.processInfo.processName ?: @"";
    if ([processName isEqualToString:@"SpringBoard"]) return YES;
    NSString *executablePath = NSProcessInfo.processInfo.arguments.firstObject ?: @"";
    return [executablePath hasSuffix:@"/SpringBoard.app/SpringBoard"];
}

static NSError *FLEXingNetBrokerError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"FLEXingNetBroker"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"网络代理失败"}];
}

// ─── SpringBoard 侧：代发请求 ────────────────────────────────────────────────

static NSDictionary<NSString *, NSString *> *FLEXingNetBrokerSanitizedHeaders(id raw) {
    if (![raw isKindOfClass:NSDictionary.class]) return @{};
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    [(NSDictionary *)raw enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        if (![key isKindOfClass:NSString.class] || ![value isKindOfClass:NSString.class]) return;
        if ([(NSString *)key length] == 0 || [(NSString *)value length] == 0) return;
        if ([(NSString *)key length] > 64 || [(NSString *)value length] > 1024) return;
        headers[(NSString *)key] = (NSString *)value;
    }];
    return headers;
}

static NSDictionary<NSString *, NSString *> *FLEXingNetBrokerJsonSafeHeaders(NSDictionary *raw) {
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    [raw enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        NSString *name = [key isKindOfClass:NSString.class] ? key : [key description];
        NSString *text = [value isKindOfClass:NSString.class] ? value : [value description];
        if (name.length == 0 || text.length == 0) return;
        headers[name] = text;
    }];
    return headers;
}

static void FLEXingNetBrokerWriteResponse(NSString *requestID,
                                          NSInteger statusCode,
                                          NSDictionary *headers,
                                          NSData *body,
                                          NSString *errorMessage) {
    NSMutableDictionary *payload = [NSMutableDictionary dictionary];
    payload[@"id"] = requestID ?: @"";
    payload[@"status"] = @(statusCode);
    NSDictionary *safeHeaders = FLEXingNetBrokerJsonSafeHeaders(headers ?: @{});
    if (safeHeaders.count > 0) payload[@"headers"] = safeHeaders;
    payload[@"hasBody"] = @(body.length > 0);
    if (errorMessage.length > 0) payload[@"error"] = errorMessage;

    // 请求文件可能落在 jbroot / 真实路径等不同候选目录；响应全量写一遍，
    // 客户端扫到任意一份即可（两边目录映射不一定完全一致）。
    // 先写响应体、再写元数据：客户端看到 .res.json 时 .res.body 一定已就绪。
    NSMutableArray<NSString *> *readyDirectories = [NSMutableArray array];
    for (NSString *directory in FLEXingNetBrokerDirectories()) {
        if (!FLEXingNetBrokerEnsureDirectoryAtPath(directory)) continue;
        if (body.length > 0) {
            NSString *bodyPath = [directory stringByAppendingPathComponent:
                                  [requestID stringByAppendingString:kFLEXingNetBrokerBodySuffix]];
            if (![body writeToFile:bodyPath atomically:YES]) continue;
        }
        [readyDirectories addObject:directory];
    }

    NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!json) {
        NSString *fallback = [NSString stringWithFormat:
            @"{\"id\":\"%@\",\"status\":0,\"error\":\"响应序列化失败\"}", requestID ?: @""];
        json = [fallback dataUsingEncoding:NSUTF8StringEncoding];
    }
    for (NSString *directory in readyDirectories) {
        NSString *path = [directory stringByAppendingPathComponent:
                          [requestID stringByAppendingString:kFLEXingNetBrokerResponseSuffix]];
        [json writeToFile:path atomically:YES];
    }
    FLEXingNetBrokerPostDarwin(FLEXingNetBrokerResponseNotification);
}

/// 定期把「代发服务在线」写到共享目录，客户端据此判断 SpringBoard 侧是否真的装上了。
static void FLEXingNetBrokerWriteHeartbeat(void) {
    NSDictionary *status = @{
        @"bundle": NSBundle.mainBundle.bundleIdentifier ?: @"",
        @"process": NSProcessInfo.processInfo.processName ?: @"",
        @"pid": @(NSProcessInfo.processInfo.processIdentifier),
        @"time": @([NSDate.date timeIntervalSince1970]),
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:status options:0 error:nil];
    if (!json) return;
    for (NSString *directory in FLEXingNetBrokerDirectories()) {
        if (!FLEXingNetBrokerEnsureDirectoryAtPath(directory)) continue;
        [json writeToFile:[directory stringByAppendingPathComponent:kFLEXingNetBrokerStatusFileName]
               atomically:YES];
    }
}

/// 读 SpringBoard 侧心跳：返回 nil 表示从没见到代发服务。
static NSDictionary *FLEXingNetBrokerServerStatus(void) {
    NSFileManager *fileManager = NSFileManager.defaultManager;
    for (NSString *directory in FLEXingNetBrokerDirectories()) {
        NSString *path = [directory stringByAppendingPathComponent:kFLEXingNetBrokerStatusFileName];
        NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil];
        if (!attributes) continue;
        NSData *data = [NSData dataWithContentsOfFile:path];
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSMutableDictionary *status = [json isKindOfClass:NSDictionary.class]
            ? [json mutableCopy] : [NSMutableDictionary dictionary];
        status[@"path"] = path;
        NSDate *modified = attributes[NSFileModificationDate];
        if (modified) status[@"age"] = @([[NSDate date] timeIntervalSinceDate:modified]);
        return status;
    }
    return nil;
}

static void FLEXingNetBrokerServeRequestAtPath(NSString *requestPath) {
    NSFileManager *fileManager = NSFileManager.defaultManager;
    NSData *data = [NSData dataWithContentsOfFile:requestPath];
    if (!data.length) {
        [fileManager removeItemAtPath:requestPath error:nil];
        return;
    }

    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class]) {
        [fileManager removeItemAtPath:requestPath error:nil];
        return;
    }
    NSDictionary *request = json;
    NSString *requestID = request[@"id"];
    if (![requestID isKindOfClass:NSString.class] || requestID.length == 0) {
        [fileManager removeItemAtPath:requestPath error:nil];
        return;
    }

    NSString *urlString = request[@"url"];
    if (![urlString isKindOfClass:NSString.class] || ![urlString hasPrefix:@"https://"]) {
        FLEXingNetBrokerWriteResponse(requestID, 0, nil, nil, @"仅支持 HTTPS 订阅源");
        [fileManager removeItemAtPath:requestPath error:nil];
        return;
    }

    NSNumber *createdAt = request[@"createdAt"];
    if ([createdAt isKindOfClass:NSNumber.class]) {
        NSTimeInterval age = [NSDate.date timeIntervalSince1970] - createdAt.doubleValue;
        if (age > kFLEXingNetBrokerRequestMaxAge) {
            // 过期的请求不再代发，避免 SpringBoard 处理积压时拉起一堆旧连接。
            [fileManager removeItemAtPath:requestPath error:nil];
            return;
        }
    }

    NSTimeInterval timeout = [request[@"timeout"] doubleValue];
    if (timeout < 5.0 || timeout > 45.0) timeout = 30.0;

    NSMutableURLRequest *urlRequest =
        [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]
                                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                            timeoutInterval:timeout];
    NSDictionary<NSString *, NSString *> *headers = FLEXingNetBrokerSanitizedHeaders(request[@"headers"]);
    [headers enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        [urlRequest setValue:value forHTTPHeaderField:key];
    }];

    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.timeoutIntervalForRequest = timeout;
    configuration.timeoutIntervalForResource = timeout + 10.0;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.allowsCellularAccess = YES;
    configuration.allowsExpensiveNetworkAccess = YES;
    configuration.allowsConstrainedNetworkAccess = YES;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];

    __block NSData *responseBody = nil;
    __block NSURLResponse *response = nil;
    __block NSError *responseError = nil;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task =
        [session dataTaskWithRequest:urlRequest
                   completionHandler:^(NSData *body, NSURLResponse *resp, NSError *error) {
            responseBody = body;
            response = resp;
            responseError = error;
            dispatch_semaphore_signal(semaphore);
        }];
    [task resume];

    long waitResult = dispatch_semaphore_wait(
        semaphore,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 15.0) * NSEC_PER_SEC)));
    if (waitResult != 0) {
        [task cancel];
        [session finishTasksAndInvalidate];
        FLEXingNetBrokerWriteResponse(requestID, 0, nil, nil, @"SpringBoard 代发请求超时");
        [fileManager removeItemAtPath:requestPath error:nil];
        return;
    }
    [session finishTasksAndInvalidate];

    if (responseError) {
        FLEXingNetBrokerWriteResponse(requestID, 0, nil, nil,
                                      responseError.localizedDescription ?: @"请求失败");
        [fileManager removeItemAtPath:requestPath error:nil];
        return;
    }

    NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class]
        ? (NSHTTPURLResponse *)response : nil;
    if (!http) {
        FLEXingNetBrokerWriteResponse(requestID, 0, nil, nil, @"没有收到 HTTP 响应");
        [fileManager removeItemAtPath:requestPath error:nil];
        return;
    }
    if (responseBody.length > kFLEXingNetBrokerMaxResponseBytes) {
        FLEXingNetBrokerWriteResponse(requestID, 0, nil, nil, @"订阅源响应过大（超过 64MB）");
        [fileManager removeItemAtPath:requestPath error:nil];
        return;
    }

    FLEXingNetBrokerWriteResponse(requestID, http.statusCode,
                                  http.allHeaderFields, responseBody, nil);
    [fileManager removeItemAtPath:requestPath error:nil];
}

static dispatch_queue_t gFLEXingNetBrokerServerQueue = NULL;
static dispatch_queue_t gFLEXingNetBrokerWorkQueue = NULL;
static dispatch_semaphore_t gFLEXingNetBrokerConcurrency = NULL;
static NSMutableSet<NSString *> *gFLEXingNetBrokerInFlightIDs = nil;

static void FLEXingNetBrokerServePendingRequests(void) {
    if (!gFLEXingNetBrokerInFlightIDs) {
        gFLEXingNetBrokerInFlightIDs = [NSMutableSet set];
    }
    // 心跳最多每分钟写一次，避免频繁落盘。
    static NSTimeInterval lastHeartbeat = 0;
    NSTimeInterval timestamp = [NSDate.date timeIntervalSince1970];
    if (timestamp - lastHeartbeat > 60.0) {
        lastHeartbeat = timestamp;
        FLEXingNetBrokerWriteHeartbeat();
    }

    NSFileManager *fileManager = NSFileManager.defaultManager;
    NSDate *now = NSDate.date;
    for (NSString *directory in FLEXingNetBrokerDirectories()) {
        NSArray<NSString *> *names = [fileManager contentsOfDirectoryAtPath:directory error:nil] ?: @[];
        for (NSString *name in names) {
            if ([name hasSuffix:kFLEXingNetBrokerRequestSuffix]) {
                NSRange suffixRange = [name rangeOfString:kFLEXingNetBrokerRequestSuffix];
                if (suffixRange.location == NSNotFound) continue;
                NSString *requestID = [name substringToIndex:suffixRange.location];
                if (requestID.length == 0) continue;
                // 多个请求可能并行发出；同一份请求文件只代发一次。
                if ([gFLEXingNetBrokerInFlightIDs containsObject:requestID]) continue;
                [gFLEXingNetBrokerInFlightIDs addObject:requestID];

                NSString *requestPath = [directory stringByAppendingPathComponent:name];
                dispatch_async(gFLEXingNetBrokerWorkQueue, ^{
                    dispatch_semaphore_wait(gFLEXingNetBrokerConcurrency, DISPATCH_TIME_FOREVER);
                    FLEXingNetBrokerServeRequestAtPath(requestPath);
                    dispatch_semaphore_signal(gFLEXingNetBrokerConcurrency);
                    dispatch_async(gFLEXingNetBrokerServerQueue, ^{
                        [gFLEXingNetBrokerInFlightIDs removeObject:requestID];
                    });
                });
            } else if ([name hasSuffix:kFLEXingNetBrokerResponseSuffix] ||
                       [name hasSuffix:kFLEXingNetBrokerBodySuffix]) {
                // 客户端异常退出会留下没人读的响应文件，超过 10 分钟清掉。
                NSString *path = [directory stringByAppendingPathComponent:name];
                NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil];
                NSDate *modified = attributes[NSFileModificationDate];
                if (modified && [now timeIntervalSinceDate:modified] > 600.0) {
                    [fileManager removeItemAtPath:path error:nil];
                }
            }
        }
    }
}

static NSMutableArray<dispatch_source_t> *gFLEXingNetBrokerWatchers = nil;
static NSMutableArray<dispatch_source_t> *gFLEXingNetBrokerTimers = nil;
static NSTimeInterval gFLEXingNetBrokerLastScan = 0;

/// Darwin 通知和 vnode 事件可能连续到达（我们自己的写文件也会触发 vnode），
/// 做 150ms 合并，避免同一批请求被反复扫描。
static void FLEXingNetBrokerRequestScan(void) {
    NSTimeInterval now = [NSDate.date timeIntervalSince1970];
    if (now - gFLEXingNetBrokerLastScan < 0.15) return;
    gFLEXingNetBrokerLastScan = now;
    FLEXingNetBrokerServePendingRequests();
}

static void FLEXingNetBrokerWatchDirectory(NSString *directory) {
    if (!FLEXingNetBrokerEnsureDirectoryAtPath(directory)) return;
    int fd = open(directory.fileSystemRepresentation, O_EVTONLY);
    if (fd < 0) return;
    dispatch_source_t source =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)fd,
                               DISPATCH_VNODE_WRITE | DISPATCH_VNODE_EXTEND,
                               gFLEXingNetBrokerServerQueue);
    if (!source) {
        close(fd);
        return;
    }
    dispatch_source_set_event_handler(source, ^{
        FLEXingNetBrokerRequestScan();
    });
    dispatch_source_set_cancel_handler(source, ^{
        close(fd);
    });
    dispatch_resume(source);
    if (!gFLEXingNetBrokerWatchers) gFLEXingNetBrokerWatchers = [NSMutableArray array];
    [gFLEXingNetBrokerWatchers addObject:source];
}

static void FLEXingNetBrokerNotificationCallback(CFNotificationCenterRef center,
                                                 void *observer,
                                                 CFNotificationName name,
                                                 const void *object,
                                                 CFDictionaryRef userInfo) {
    if (!gFLEXingNetBrokerServerQueue) return;
    dispatch_async(gFLEXingNetBrokerServerQueue, ^{
        FLEXingNetBrokerRequestScan();
    });
}

void FLEXingNetBrokerStartServerIfNeeded(void) {
    if (!FLEXingNetBrokerIsSpringBoardProcess()) return;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gFLEXingNetBrokerServerQueue =
            dispatch_queue_create("com.github.devnoname120.flexing.netbroker.server",
                                  DISPATCH_QUEUE_SERIAL);
        gFLEXingNetBrokerWorkQueue =
            dispatch_queue_create("com.github.devnoname120.flexing.netbroker.work",
                                  DISPATCH_QUEUE_CONCURRENT);
        gFLEXingNetBrokerConcurrency = dispatch_semaphore_create(3);
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        FLEXingNetBrokerNotificationCallback,
                                        (__bridge CFStringRef)FLEXingNetBrokerRequestNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        // Darwin 通知在个别越狱/沙盒组合下可能收不到，直接监听目录事件作为第二条唤醒路径。
        for (NSString *directory in FLEXingNetBrokerDirectories()) {
            FLEXingNetBrokerWatchDirectory(directory);
        }

        // 每 5 秒广播一次心跳：管理 App 的「检测实时心跳」靠它判断插件是否
        // 真的跑在 SpringBoard 里，不依赖对共享目录的写入权限。
        gFLEXingNetBrokerTimers = [NSMutableArray array];
        dispatch_source_t heartbeatTimer =
            dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gFLEXingNetBrokerServerQueue);
        dispatch_source_set_timer(heartbeatTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, 0),
                                  5ull * NSEC_PER_SEC,
                                  1ull * NSEC_PER_SEC);
        dispatch_source_set_event_handler(heartbeatTimer, ^{
            FLEXingNetBrokerPostDarwin(FLEXingNetBrokerHeartbeatNotification);
        });
        dispatch_resume(heartbeatTimer);
        [gFLEXingNetBrokerTimers addObject:heartbeatTimer];

        dispatch_async(gFLEXingNetBrokerServerQueue, ^{
            // 启动即落心跳：客户端超时时能区分「服务没装」和「服务在线但没回」。
            FLEXingNetBrokerWriteHeartbeat();
            FLEXingNetBrokerRequestScan();
        });
        NSLog(@"[FlexPatch] 网络代理已在 SpringBoard 就绪");
    });
}

// ─── 客户端侧：写请求 + 轮询响应 ─────────────────────────────────────────────

static void FLEXingNetBrokerComplete(NSInteger statusCode,
                                     NSDictionary *responseHeaders,
                                     NSData *data,
                                     NSError *error,
                                     void (^completion)(NSInteger, NSDictionary *, NSData *, NSError *)) {
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(statusCode, responseHeaders, data, error);
    });
}

static void FLEXingNetBrokerRemoveFiles(NSString *requestID, NSString *suffix) {
    NSFileManager *fileManager = NSFileManager.defaultManager;
    for (NSString *directory in FLEXingNetBrokerDirectories()) {
        [fileManager removeItemAtPath:
            [directory stringByAppendingPathComponent:
                [requestID stringByAppendingString:suffix]] error:nil];
    }
}

static void FLEXingNetBrokerPollResponse(NSString *requestID,
                                         NSDate *deadline,
                                         void (^completion)(NSInteger, NSDictionary *, NSData *, NSError *)) {
    NSFileManager *fileManager = NSFileManager.defaultManager;
    for (NSString *directory in FLEXingNetBrokerDirectories()) {
        NSString *responsePath = [directory stringByAppendingPathComponent:
                                  [requestID stringByAppendingString:kFLEXingNetBrokerResponseSuffix]];
        if (![fileManager fileExistsAtPath:responsePath]) continue;

        NSData *data = [NSData dataWithContentsOfFile:responsePath];
        NSString *bodyPath = [directory stringByAppendingPathComponent:
                              [requestID stringByAppendingString:kFLEXingNetBrokerBodySuffix]];
        NSData *body = [NSData dataWithContentsOfFile:bodyPath];

        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![json isKindOfClass:NSDictionary.class]) {
            FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerRequestSuffix);
            FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerResponseSuffix);
            FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerBodySuffix);
            FLEXingNetBrokerComplete(0, nil, nil,
                                     FLEXingNetBrokerError(500, @"SpringBoard 返回了无法解析的结果"),
                                     completion);
            return;
        }
        NSDictionary *payload = json;
        NSString *message = payload[@"error"];
        if ([message isKindOfClass:NSString.class] && message.length > 0) {
            FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerRequestSuffix);
            FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerResponseSuffix);
            FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerBodySuffix);
            FLEXingNetBrokerComplete(0, nil, nil,
                                     FLEXingNetBrokerError(502, message), completion);
            return;
        }
        if ([payload[@"hasBody"] boolValue] && body.length == 0) {
            FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerRequestSuffix);
            FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerResponseSuffix);
            FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerBodySuffix);
            FLEXingNetBrokerComplete(0, nil, nil,
                                     FLEXingNetBrokerError(500, @"SpringBoard 响应体读取失败"),
                                     completion);
            return;
        }
        FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerRequestSuffix);
        FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerResponseSuffix);
        FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerBodySuffix);

        NSInteger statusCode = [payload[@"status"] integerValue];
        NSDictionary *headers = [payload[@"headers"] isKindOfClass:NSDictionary.class]
            ? payload[@"headers"] : @{};
        FLEXingNetBrokerComplete(statusCode, headers, body ?: [NSData data], nil, completion);
        return;
    }

    if ([deadline timeIntervalSinceNow] <= 0) {
        FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerRequestSuffix);
        FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerResponseSuffix);
        FLEXingNetBrokerRemoveFiles(requestID, kFLEXingNetBrokerBodySuffix);
        NSString *message = FLEXingNetBrokerServerStatus()
            ? @"SpringBoard 代发请求超时（服务在线但未返回结果）"
            : @"SpringBoard 代发服务未就绪：没检测到代发心跳，通常是越狱没有把插件注入 SpringBoard，请注销或重启后重试";
        FLEXingNetBrokerComplete(0, nil, nil,
                                 FLEXingNetBrokerError(504, message),
                                 completion);
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(kFLEXingNetBrokerPollInterval * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FLEXingNetBrokerPollResponse(requestID, deadline, completion);
    });
}

void FLEXingNetBrokerFetch(NSString *urlString,
                           NSDictionary<NSString *, NSString *> *headers,
                           NSTimeInterval timeout,
                           void (^completion)(NSInteger, NSDictionary *, NSData *, NSError *)) {
    if (!completion) return;
    if (![urlString isKindOfClass:NSString.class] || ![urlString hasPrefix:@"https://"]) {
        FLEXingNetBrokerComplete(0, nil, nil,
                                 FLEXingNetBrokerError(400, @"仅支持 HTTPS 订阅源"), completion);
        return;
    }
    NSString *directory = FLEXingNetBrokerWritableDirectory();
    if (directory.length == 0) {
        FLEXingNetBrokerComplete(0, nil, nil,
                                 FLEXingNetBrokerError(500, @"无法创建网络代理目录"), completion);
        return;
    }

    NSString *requestID = NSUUID.UUID.UUIDString;
    NSString *requestPath = [directory stringByAppendingPathComponent:
                             [requestID stringByAppendingString:kFLEXingNetBrokerRequestSuffix]];

    NSTimeInterval effectiveTimeout = MAX(5.0, MIN(timeout, 45.0));
    NSMutableDictionary *request = [NSMutableDictionary dictionary];
    request[@"id"] = requestID;
    request[@"url"] = urlString;
    request[@"timeout"] = @(effectiveTimeout);
    request[@"createdAt"] = @([NSDate.date timeIntervalSince1970]);
    if (headers.count > 0) {
        request[@"headers"] = FLEXingNetBrokerSanitizedHeaders(headers);
    }

    NSData *payload = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
    if (!payload || ![payload writeToFile:requestPath atomically:YES]) {
        FLEXingNetBrokerComplete(0, nil, nil,
                                 FLEXingNetBrokerError(500, @"无法写入网络代理请求（App 沙盒限制）"),
                                 completion);
        return;
    }

    FLEXingNetBrokerPostDarwin(FLEXingNetBrokerRequestNotification);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:effectiveTimeout + 15.0];
    FLEXingNetBrokerPollResponse(requestID, deadline, completion);
}

NSDictionary *FLEXingNetBrokerDiagnostics(void) {
    NSDictionary *status = FLEXingNetBrokerServerStatus();
    NSString *writable = FLEXingNetBrokerWritableDirectory();
    return @{
        @"serverSeen": @(status != nil),
        @"serverStatus": status ?: @{},
        @"writableDirectory": writable ?: @"",
        @"directories": FLEXingNetBrokerDirectories(),
    };
}

BOOL FLEXingNetBrokerServerIsAvailable(void) {
    return FLEXingNetBrokerServerStatus() != nil;
}
