//
//  FLEXingConfig.m
//  Shared rootless configuration helpers for FLEXing.
//

#import "FLEXingConfig.h"
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>
#import <errno.h>
#import <mach/mach_time.h>

// ─── 进程启动计时（冷启动窗口判定）──────────────────────────────────────────
// 2026-12-07 血泪：NSProcessInfo.systemUptime 是「设备开机时长」，不是进程启动
// 时长。此前备用跳过用它做 `> 10.0` / `<= 10.0` 判定，设备开机几分钟后这些条件
// 就恒为真/假，导致 33 次扫描全部在调用扫描函数前 return、事件钩子永不激活——
// 功能完全空转。这里用 mach_absolute_time 单调时钟，基准在 dylib 加载（constructor）
// 时取一次，得到真正的「本进程启动至今」秒数。
static uint64_t gFLEXingProcessStartMachTime = 0;
static mach_timebase_info_data_t gFLEXingMachTimebase;

__attribute__((constructor))
static void FLEXingProcessStartMarker(void) {
    gFLEXingProcessStartMachTime = mach_absolute_time();
    mach_timebase_info(&gFLEXingMachTimebase);
}

NSTimeInterval FLEXingProcessElapsedSinceLaunch(void) {
    if (gFLEXingProcessStartMachTime == 0) return 0.0;
    uint64_t elapsed = mach_absolute_time() - gFLEXingProcessStartMachTime;
    if (gFLEXingMachTimebase.denom == 0) return 0.0;
    // numer/denom 把 mach tick 转纳秒，再转秒。
    return (NSTimeInterval)elapsed * (NSTimeInterval)gFLEXingMachTimebase.numer
           / (NSTimeInterval)gFLEXingMachTimebase.denom / 1e9;
}

// The tweak and the Settings pane resolve the same preference file through this
// helper. ROOT_PATH_NS maps to jbroot() on roothide and to
// THEOS_PACKAGE_INSTALL_PREFIX on rootless, so both processes agree on the path.
#ifdef FLEXING_MANAGER_APP
// 独立 App 不硬链 libroothide；路径在运行时解析，见本文件末尾 FLEXingResolveRootPath。
#else
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>
#endif

NSString * const FLEXingPreferencesChangedNotification = @"com.github.devnoname120.flexing.preferenceschanged";

static NSString * const FLEXingApplicationsKey = @"Applications";
static NSString * const FLEXingEnabledKey = @"Enabled";
static NSString * const FLEXingAutoShowKey = @"AutoShow";
static NSString * const FLEXingAdjustmentsKey = @"Adjustments";
static NSString * const FLEXingUpdatedKey = @"Updated";
static NSString * const FLEXingNetworkMonitoringKey = @"NetworkMonitoring";
static NSString * const FLEX4BetaGlobalAutoShowKey = @"GlobalAutoShow";
static NSString * const FLEX4BetaForceOpenApplicationsKey = @"ForceOpenApplications";
static NSString * const FLEX4BetaForceOpenLaunchLogsKey = @"ForceOpenLaunchLogs";

NSString *FLEXingPreferencesPath(void) {
    // Must stay ROOT_PATH_NS-based: a hardcoded /var/mobile path is only valid on
    // rootful installs and silently returns nil settings on roothide, where the
    // jailbreak root lives under a randomized jbroot directory.
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.github.devnoname120.flexing.plist");
}

// ─── 启动链路追踪（注入诊断）──────────────────────────────────────────────
// 核心约束：日志必须在 tweak 生命周期的最早期、且完全不依赖 FLEX / plist 写入 /
// 主线程 UI 就能落盘。用 POSIX open(O_APPEND) + write 单行追加，多进程并发不会
// 互相覆盖（不像共享 plist 的 read-modify-write）。
//
// 2026-12-07 修复「注入诊断页整页空白」：原实现只写两个路径，两个在注入进程里
// 都必然失败，且失败被静默吞掉，导致诊断页永远空白、四轮排查全部失去依据：
//   ① jbroot 路径：trace 文件首次不存在时 jbroot() 原样返回真实 /var/mobile/...，
//      注入进程是沙盒，写共享 Preferences 目录被拒 → open() 返回 -1；
//   ② /tmp 路径：注入 App 里的 /tmp 是它自己沙盒内的 tmp，管理 App 根本读不到。
// 现改为「多候选全部尝试」：优先写本进程容器（沙盒内一定可写，与 FLEXingRuleStore
// 的容器镜像同一思路），再补沙盒 tmp / jbroot / 真实 /tmp；并新增路径自检报告，
// 让诊断页即使在写不进去时也能显示每条路径的 errno，而不是一片空白。
static NSString * const FLEXingLaunchTraceFileName = @"com.github.devnoname120.flexing.launchtrace.log";

NSString *FLEXingLaunchTracePath(void) {
    return [[FLEXingPreferencesPath() stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
}

static NSString *FLEXingLaunchTraceTmpPath(void) {
    return [@"/tmp" stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
}

// 本进程沙盒容器内的 trace 路径：注入进程唯一保证可写的位置。
// 独立 App 有 no-sandbox 权限，可以反过来扫描各 App 容器把它读出来。
static NSString *FLEXingLaunchTraceContainerPath(void) {
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return nil;
    NSString *preferences = [library stringByAppendingPathComponent:@"Preferences"];
    return [preferences stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
}

// 本进程沙盒 tmp：容器目录不可用时的第二道兜底。
static NSString *FLEXingLaunchTraceSandboxTmpPath(void) {
    NSString *tmp = NSTemporaryDirectory();
    if (tmp.length == 0) return nil;
    return [tmp stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
}

// 注入侧写入候选：全部尝试，只要有一条成功即可（沙盒决定了只有前两条现实可用）。
static NSArray<NSString *> *FLEXingLaunchTraceWritePaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *path) {
        if (path.length && ![paths containsObject:path]) [paths addObject:path];
    };
    add(FLEXingLaunchTraceContainerPath());
    add(FLEXingLaunchTraceSandboxTmpPath());
    add(FLEXingLaunchTracePath());
    add(FLEXingLaunchTraceTmpPath());
    return paths;
}

static NSDateFormatter *FLEXingLaunchTraceFormatter(void) {
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"MM-dd HH:mm:ss.SSS";
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    });
    return formatter;
}

// 返回是否真的写成功；失败原因（errno）由调用方按需记录，绝不再静默吞掉。
static BOOL FLEXingAppendLaunchTraceLine(NSString *path, NSString *line, int *outErrno) {
    if (outErrno) *outErrno = 0;
    if (path.length == 0) {
        if (outErrno) *outErrno = ENOENT;
        return NO;
    }
    const char *fsPath = path.fileSystemRepresentation;
    if (!fsPath) {
        if (outErrno) *outErrno = EINVAL;
        return NO;
    }
    int fd = open(fsPath, O_WRONLY | O_CREAT | O_APPEND, 0666);
    if (fd < 0) {
        if (outErrno) *outErrno = errno;
        return NO;
    }
    const char *bytes = line.UTF8String;
    BOOL ok = YES;
    if (bytes) {
        size_t length = strlen(bytes);
        if (length) {
            ssize_t written = write(fd, bytes, length);
            if (written < 0) {
                ok = NO;
                if (outErrno) *outErrno = errno;
            }
        }
    }
    close(fd);
    return ok;
}

void FLEXingTraceLaunch(NSString *event, NSString *detail) {
    NSCharacterSet *newlines = [NSCharacterSet newlineCharacterSet];
    NSString *cleanEvent = [[event ?: @"event" componentsSeparatedByCharactersInSet:newlines] componentsJoinedByString:@" "];
    NSString *cleanDetail = [[detail ?: @"" componentsSeparatedByCharactersInSet:newlines] componentsJoinedByString:@" "];
    NSString *line = [NSString stringWithFormat:@"%@ | pid=%d | bundle=%@ | proc=%@ | %@ | %@\n",
                      [FLEXingLaunchTraceFormatter() stringFromDate:[NSDate date]],
                      getpid(),
                      NSBundle.mainBundle.bundleIdentifier ?: @"(none)",
                      NSProcessInfo.processInfo.processName ?: @"(none)",
                      cleanEvent, cleanDetail];

    // 全部候选都写：容器路径保证沙盒内可写，其余作为跨进程可见性的补充。
    // 任何一条成功即可，全部失败时把 errno 落到 NSLog，至少系统日志里还有痕迹。
    BOOL anySucceeded = NO;
    for (NSString *path in FLEXingLaunchTraceWritePaths()) {
        int failure = 0;
        if (FLEXingAppendLaunchTraceLine(path, line, &failure)) {
            anySucceeded = YES;
        } else if (!anySucceeded) {
            NSLog(@"[FLEXing] launch trace write failed: %@ errno=%d (%s) event=%@",
                  path, failure, strerror(failure), cleanEvent);
        }
    }
    if (!anySucceeded) {
        NSLog(@"[FLEXing] launch trace could not be persisted anywhere. event=%@ detail=%@",
              cleanEvent, cleanDetail);
    }
}

static NSArray<NSString *> *FLEXingLaunchTraceCandidatePaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *path) {
        if (path.length && ![paths containsObject:path]) [paths addObject:path];
    };
    add(FLEXingLaunchTracePath());
    add(FLEXingLaunchTraceContainerPath());
    add(FLEXingLaunchTraceSandboxTmpPath());
#ifdef FLEXING_MANAGER_APP
    NSString *relative = [@"/var/mobile/Library/Preferences"
                          stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
    for (NSString *prefix in FLEXingRootPrefixCandidates()) {
        add([prefix stringByAppendingString:relative]);
    }
    // 注入进程写不了共享目录，trace 现在落在各 App 自己的数据容器里（沙盒内一定
    // 可写）。独立 App 有 no-sandbox 权限，扫描全部数据容器把它读出来——这与
    // FLEXingRuleStore 的容器镜像读取是同一套已验证机制。
    NSString *containerRelative =
        [@"Library/Preferences" stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSArray<NSString *> *containerRoots = @[@"/var/mobile/Containers/Data/Application",
                                           @"/private/var/mobile/Containers/Data/Application"];
    for (NSString *root in containerRoots) {
        NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:root error:nil];
        for (NSString *child in children) {
            NSString *candidate = [[root stringByAppendingPathComponent:child]
                                   stringByAppendingPathComponent:containerRelative];
            if ([fileManager fileExistsAtPath:candidate]) add(candidate);
        }
    }
#endif
    add(FLEXingLaunchTraceTmpPath());
    return paths;
}

NSString *FLEXingLaunchTraceContents(void) {
    NSMutableString *combined = [NSMutableString string];
    for (NSString *path in FLEXingLaunchTraceCandidatePaths()) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data.length) continue;
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text.length) continue;
        [combined appendFormat:@"--- %@ ---\n%@\n", path, text];
    }
    const NSUInteger limit = 240 * 1024;
    if (combined.length > limit) return [combined substringFromIndex:combined.length - limit];
    return combined;
}

BOOL FLEXingClearLaunchTrace(void) {
    BOOL removed = NO;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSString *path in FLEXingLaunchTraceCandidatePaths()) {
        if ([fileManager fileExistsAtPath:path] && [fileManager removeItemAtPath:path error:nil]) {
            removed = YES;
        }
    }
    return removed;
}

// 诊断页专用：逐条列出候选路径的「是否存在 / 能否写 / errno」。
// 有了它，即使注入侧一条 trace 都没写成功，诊断页也能直接显示失败原因
// （例如共享目录 EPERM、沙盒 tmp 不可达），而不是只显示一片空白让人误判成
// 「tweak 没被注入」。
NSString *FLEXingLaunchTraceWriteTestReport(void) {
    NSMutableString *report = [NSMutableString string];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *probe = @"[FLEXing] launch trace write probe\n";

    [report appendFormat:@"当前进程：%@ (pid=%d)\n",
     NSBundle.mainBundle.bundleIdentifier ?: @"(none)", getpid()];

    for (NSString *path in FLEXingLaunchTraceWritePaths()) {
        if (path.length == 0) {
            [report appendString:@"· (路径解析为空)\n"];
            continue;
        }
        BOOL exists = [fileManager fileExistsAtPath:path];
        NSError *readError = nil;
        NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&readError];
        int failure = 0;
        BOOL writable = FLEXingAppendLaunchTraceLine(path, probe, &failure);
        [report appendFormat:@"· %@\n    存在=%@ 现有字节=%lu 可写=%@",
         path, exists ? @"YES" : @"NO", (unsigned long)data.length,
         writable ? @"YES" : @"NO"];
        if (!writable) {
            [report appendFormat:@" errno=%d (%s)", failure, strerror(failure)];
        }
        if (readError) {
            [report appendFormat:@" 读错误=%@", readError.localizedDescription];
        }
        [report appendString:@"\n"];
    }

    // 读侧候选：确认管理 App 到底能从哪里读到内容。
    [report appendString:@"\n读侧候选：\n"];
    for (NSString *path in FLEXingLaunchTraceCandidatePaths()) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        [report appendFormat:@"· %@ → %lu bytes\n", path, (unsigned long)data.length];
    }
    return report;
}

NSDictionary *FLEXingLoadPreferences(void) {
    NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:FLEXingPreferencesPath()];
    return [preferences isKindOfClass:NSDictionary.class] ? preferences : @{};
}

NSMutableDictionary *FLEXingLoadMutablePreferences(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSMutableDictionary *mutablePreferences = [preferences mutableCopy];
    if (!mutablePreferences) {
        mutablePreferences = [NSMutableDictionary dictionary];
    }

    NSDictionary *applications = mutablePreferences[FLEXingApplicationsKey];
    if (![applications isKindOfClass:NSDictionary.class]) {
        mutablePreferences[FLEXingApplicationsKey] = [NSMutableDictionary dictionary];
    } else if (![applications isKindOfClass:NSMutableDictionary.class]) {
        mutablePreferences[FLEXingApplicationsKey] = [applications mutableCopy];
    }

    if (!mutablePreferences[FLEXingNetworkMonitoringKey]) {
        mutablePreferences[FLEXingNetworkMonitoringKey] = @YES;
    }

    if (!mutablePreferences[FLEX4BetaGlobalAutoShowKey]) {
        mutablePreferences[FLEX4BetaGlobalAutoShowKey] = @YES;
    }

    return mutablePreferences;
}

static NSDictionary *FLEXingApplicationsDictionary(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSDictionary *applications = preferences[FLEXingApplicationsKey];
    return [applications isKindOfClass:NSDictionary.class] ? applications : @{};
}

BOOL FLEXingHasSettingsForBundle(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) {
        return NO;
    }

    NSDictionary *settings = FLEXingApplicationsDictionary()[bundleIdentifier];
    return [settings isKindOfClass:NSDictionary.class];
}

NSDictionary *FLEXingSettingsForBundle(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) {
        return @{};
    }

    NSDictionary *settings = FLEXingApplicationsDictionary()[bundleIdentifier];
    return [settings isKindOfClass:NSDictionary.class] ? settings : @{};
}

BOOL FLEXingIsBundleEnabled(NSString *bundleIdentifier) {
    NSDictionary *settings = FLEXingSettingsForBundle(bundleIdentifier);
    NSNumber *enabled = settings[FLEXingEnabledKey];
    // Opt-in by default: an app runs FLEX only after it is explicitly selected in
    // the standalone app (Settings -> 应用管理). Treating "no entry" as enabled is
    // what made the tweak run inside every UIKit process.
    return [enabled respondsToSelector:@selector(boolValue)] ? enabled.boolValue : NO;
}

BOOL FLEXingShouldAutoShowBundle(NSString *bundleIdentifier) {
    NSDictionary *settings = FLEXingSettingsForBundle(bundleIdentifier);
    NSNumber *autoShow = settings[FLEXingAutoShowKey];
    if ([autoShow respondsToSelector:@selector(boolValue)]) {
        return autoShow.boolValue;
    }
    return FLEX4BetaGlobalAutoShowEnabled();
}

BOOL FLEX4BetaGlobalAutoShowEnabled(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSNumber *enabled = preferences[FLEX4BetaGlobalAutoShowKey];
    return [enabled respondsToSelector:@selector(boolValue)] ? enabled.boolValue : YES;
}

BOOL FLEX4BetaSaveGlobalAutoShowEnabled(BOOL enabled) {
    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences();
    preferences[FLEX4BetaGlobalAutoShowKey] = @(enabled);

    NSString *directory = [FLEXingPreferencesPath() stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];

    BOOL saved = [preferences writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (saved) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, true);
    }
    return saved;
}

NSArray<NSString *> *FLEX4BetaForceOpenBundleIdentifiers(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSArray *bundleIdentifiers = preferences[FLEX4BetaForceOpenApplicationsKey];
    if (![bundleIdentifiers isKindOfClass:NSArray.class]) {
        return @[];
    }

    NSMutableArray<NSString *> *validBundleIdentifiers = [NSMutableArray array];
    for (id value in bundleIdentifiers) {
        if ([value isKindOfClass:NSString.class] && [(NSString *)value length] > 0) {
            [validBundleIdentifiers addObject:value];
        }
    }
    return validBundleIdentifiers;
}

BOOL FLEX4BetaIsForceOpenBundle(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) {
        return NO;
    }
    return [FLEX4BetaForceOpenBundleIdentifiers() containsObject:bundleIdentifier];
}

BOOL FLEX4BetaSetForceOpenBundle(NSString *bundleIdentifier, BOOL enabled) {
    if (bundleIdentifier.length == 0) {
        return NO;
    }

    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences();
    NSMutableArray<NSString *> *forceOpenApplications = [preferences[FLEX4BetaForceOpenApplicationsKey] mutableCopy];
    if (!forceOpenApplications) {
        forceOpenApplications = [NSMutableArray array];
    }

    if (enabled) {
        if (![forceOpenApplications containsObject:bundleIdentifier]) {
            [forceOpenApplications addObject:bundleIdentifier];
        }

        NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy];
        if (!applications) {
            applications = [NSMutableDictionary dictionary];
        }

        NSDictionary *existingSettings = [applications[bundleIdentifier] isKindOfClass:NSDictionary.class] ? applications[bundleIdentifier] : @{};
        NSString *adjustments = [existingSettings[FLEXingAdjustmentsKey] isKindOfClass:NSString.class] ? existingSettings[FLEXingAdjustmentsKey] : @"Force Open";
        applications[bundleIdentifier] = @{
            FLEXingEnabledKey: @YES,
            FLEXingAutoShowKey: @YES,
            FLEXingAdjustmentsKey: adjustments.length ? adjustments : @"Force Open",
            FLEXingUpdatedKey: @([[NSDate date] timeIntervalSince1970])
        };
        preferences[FLEXingApplicationsKey] = applications;
    } else {
        [forceOpenApplications removeObject:bundleIdentifier];
    }

    preferences[FLEX4BetaForceOpenApplicationsKey] = forceOpenApplications;

    NSString *directory = [FLEXingPreferencesPath() stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];

    BOOL saved = [preferences writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (saved) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, true);
    }
    return saved;
}

static NSString *FLEX4BetaLogSafeString(id value) {
    if ([value isKindOfClass:NSString.class]) {
        return (NSString *)value;
    }
    if ([value respondsToSelector:@selector(description)]) {
        return [value description] ?: @"";
    }
    return @"";
}

NSArray<NSDictionary *> *FLEX4BetaForceOpenLaunchLogs(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSArray *logs = preferences[FLEX4BetaForceOpenLaunchLogsKey];
    if (![logs isKindOfClass:NSArray.class]) {
        return @[];
    }

    NSMutableArray<NSDictionary *> *validLogs = [NSMutableArray array];
    for (id entry in logs) {
        if ([entry isKindOfClass:NSDictionary.class]) {
            [validLogs addObject:entry];
        }
    }
    return validLogs;
}

BOOL FLEX4BetaAppendForceOpenLaunchLog(NSString *bundleIdentifier, NSString *appName, NSString *event, NSString *detail) {
    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences();
    NSMutableArray<NSDictionary *> *logs = [preferences[FLEX4BetaForceOpenLaunchLogsKey] mutableCopy];
    if (!logs) {
        logs = [NSMutableArray array];
    }

    NSDictionary *entry = @{
        @"Time": @([[NSDate date] timeIntervalSince1970]),
        @"Bundle": FLEX4BetaLogSafeString(bundleIdentifier),
        @"App": FLEX4BetaLogSafeString(appName),
        @"Event": FLEX4BetaLogSafeString(event),
        @"Detail": FLEX4BetaLogSafeString(detail)
    };

    [logs insertObject:entry atIndex:0];
    while (logs.count > 120) {
        [logs removeLastObject];
    }
    preferences[FLEX4BetaForceOpenLaunchLogsKey] = logs;

    NSString *directory = [FLEXingPreferencesPath() stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];

    BOOL saved = [preferences writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (saved) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, true);
    }
    return saved;
}

BOOL FLEX4BetaClearForceOpenLaunchLogs(void) {
    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences();
    [preferences removeObjectForKey:FLEX4BetaForceOpenLaunchLogsKey];

    NSString *directory = [FLEXingPreferencesPath() stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];

    BOOL saved = [preferences writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (saved) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, true);
    }
    return saved;
}

BOOL FLEXingNetworkMonitoringEnabled(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSNumber *enabled = preferences[FLEXingNetworkMonitoringKey];
    return [enabled respondsToSelector:@selector(boolValue)] ? enabled.boolValue : YES;
}

NSString *FLEXingAdjustmentsForBundle(NSString *bundleIdentifier) {
    NSDictionary *settings = FLEXingSettingsForBundle(bundleIdentifier);
    NSString *adjustments = settings[FLEXingAdjustmentsKey];
    return [adjustments isKindOfClass:NSString.class] ? adjustments : @"";
}

BOOL FLEXingSaveSettingsForBundle(NSString *bundleIdentifier, BOOL enabled, BOOL autoShow, NSString *adjustments) {
    if (bundleIdentifier.length == 0) {
        return NO;
    }

    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences();
    NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy];
    if (!applications) {
        applications = [NSMutableDictionary dictionary];
    }

    // 合并写入而不是整块替换：PatchesEnabled / ExplorerEnabled / HookEngine /
    // ExplorerLoadTrigger 等 FlexPatch 字段也存放在同一个 App 字典里，直接替换会
    // 把这些配置抹掉。
    id existingSettings = applications[bundleIdentifier];
    NSMutableDictionary *settings = [existingSettings isKindOfClass:NSDictionary.class]
        ? [existingSettings mutableCopy] : [NSMutableDictionary dictionary];
    settings[FLEXingEnabledKey] = @(enabled);
    settings[FLEXingAutoShowKey] = @(autoShow);
    settings[FLEXingAdjustmentsKey] = adjustments ?: @"";
    settings[FLEXingUpdatedKey] = @([[NSDate date] timeIntervalSince1970]);
    applications[bundleIdentifier] = settings;

    preferences[FLEXingApplicationsKey] = applications;

    NSString *directory = [FLEXingPreferencesPath() stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];

    BOOL saved = [preferences writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (saved) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, true);
    }

    return saved;
}

// ─── “在目标 App 中选取元素”请求 ─────────────────────────────────────────────
// 独立 App 与目标 App 是两个进程，App 看不到对方的视图层级，只能把“去选取”的
// 意图写进共享偏好：目标 App 启动时 tweak 读到就自动打开 FLEX 选取器。

static NSString * const FLEXingElementPickRequestKey = @"ElementPickRequest";

BOOL FLEXingRequestElementPick(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) {
        return NO;
    }

    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences();
    preferences[FLEXingElementPickRequestKey] = @{
        @"bundleID": bundleIdentifier,
        @"createdAt": @([[NSDate date] timeIntervalSince1970]),
    };

    NSString *directory = [FLEXingPreferencesPath() stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];

    BOOL saved = [preferences writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (saved) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, true);
    }
    return saved;
}

BOOL FLEXingConsumeElementPickRequestForBundle(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) {
        return NO;
    }

    NSDictionary *preferences = FLEXingLoadPreferences();
    NSDictionary *request = preferences[FLEXingElementPickRequestKey];
    if (![request isKindOfClass:NSDictionary.class]) {
        return NO;
    }

    NSString *target = request[@"bundleID"];
    NSNumber *createdAt = request[@"createdAt"];
    if (![target isKindOfClass:NSString.class] || ![target isEqualToString:bundleIdentifier]) {
        return NO;
    }

    double age = [[NSDate date] timeIntervalSince1970] - createdAt.doubleValue;
    if (age < 0 || age > 300.0) {
        return NO;
    }

    // 一次性请求；注入进程可能没有写权限，失败也不影响本次选取。
    NSMutableDictionary *mutable = FLEXingLoadMutablePreferences();
    [mutable removeObjectForKey:FLEXingElementPickRequestKey];
    [mutable writeToFile:FLEXingPreferencesPath() atomically:YES];
    return YES;
}

#ifdef FLEXING_MANAGER_APP
#import <dlfcn.h>

// FLEXingManager 专用：运行时解析 jbroot，使本 App 与注入侧读写同一份规则文件，
// 同时避免在编译期硬链 libroothide.dylib 导致 dyld 启动阶段找不到库而闪退。
static void *g_libroothideHandle = NULL;
static const char *(*g_jbroot)(const char *) = NULL;
static NSString *g_fallbackJBRoot = nil;
static dispatch_once_t g_resolverOnce;

static void FLEXingInitRootPathResolver(void) {
    // App 装在 <jbroot>/Applications/FLEXingManager.app，mainBundle 路径上溯两级即 jbroot。
    // 分享扩展（PlugIns/FLEXingShare.appex）位于 App 内一层，先剥掉 PlugIns 再上溯，
    // 否则算出来的 jbroot 会落在 PlugIns 里，收件箱/共享偏好就会写到错误位置。
    NSString *bundlePath = [NSBundle mainBundle].bundlePath ?: @"";
    NSRange pluginsRange = [bundlePath rangeOfString:@"/PlugIns/"];
    if (pluginsRange.location != NSNotFound) {
        bundlePath = [bundlePath substringToIndex:pluginsRange.location];
    }
    NSString *jbRoot = [[bundlePath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    g_fallbackJBRoot = [jbRoot copy];

    // 优先加载系统 libroothide 并调用其 jbroot()，与注入侧走完全相同的解析逻辑。
    NSString *dylibPath = [jbRoot stringByAppendingPathComponent:@"usr/lib/libroothide.dylib"];
    void *handle = dlopen(dylibPath.fileSystemRepresentation, RTLD_NOW);
    if (handle) {
        g_jbroot = (const char *(*)(const char *))dlsym(handle, "jbroot");
        if (g_jbroot) {
            g_libroothideHandle = handle; // 保持打开，进程退出时回收
        } else {
            dlclose(handle);
        }
    }
}

NSString *FLEXingResolveRootPath(NSString *path) {
    if (path.length == 0) return path;
    dispatch_once(&g_resolverOnce, ^{ FLEXingInitRootPathResolver(); });

    if (g_jbroot) {
        const char *resolved = g_jbroot(path.UTF8String);
        if (resolved) {
            NSString *result = [NSString stringWithUTF8String:resolved];
            if (result.length) return result;
            // jbroot() 返回内部缓存指针，不可 free
        }
    }

    // 回退：dlopen 失败（如沙盒或依赖缺失）时用 bundle 推算的 jbroot 直接拼接。
    // 标准 .deb 安装布局（<jbroot>/Applications/FLEXingManager.app）下与 jbroot() 结果一致。
    if (g_fallbackJBRoot.length == 0) return path;
    if ([path hasPrefix:@"/"]) return [g_fallbackJBRoot stringByAppendingString:path];
    return [g_fallbackJBRoot stringByAppendingPathComponent:path];
}

NSString *FLEXingBundleJBRootPath(void) {
    dispatch_once(&g_resolverOnce, ^{ FLEXingInitRootPathResolver(); });
    return g_fallbackJBRoot ?: @"";
}

NSArray<NSString *> *FLEXingRootPrefixCandidates(void) {
    NSMutableArray<NSString *> *prefixes = [NSMutableArray array];
    void (^addPrefix)(NSString *) = ^(NSString *path) {
        if (path.length == 0) return;
        NSString *normalized = [path hasSuffix:@"/"] ? [path substringToIndex:path.length - 1] : path;
        if (normalized.length == 0) return;
        if (![prefixes containsObject:normalized]) [prefixes addObject:normalized];
    };

    // 安装位置推算的 jbroot 只在真正位于某个 jbroot 内时才有效（/ 会被下面的
    // 真实路径候选覆盖，这里直接忽略）。
    NSString *bundleRoot = FLEXingBundleJBRootPath();
    if (![bundleRoot isEqualToString:@"/"]) addPrefix(bundleRoot);

    // roothide 的 jbroot 是 /var/containers/Bundle/Application 下的隐藏目录。
    // App 可能以 deb 或 TrollStore 方式安装，安装位置上溯不一定等于 jbroot，
    // 直接按目录名发现最可靠；只认包含 usr/lib 的条目，避免误判普通容器。
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSArray<NSString *> *containerRoots = @[@"/var/containers/Bundle/Application",
                                           @"/private/var/containers/Bundle/Application"];
    for (NSString *root in containerRoots) {
        NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:root error:nil];
        for (NSString *child in children) {
            if (![child hasPrefix:@".jbroot"]) continue;
            NSString *candidate = [root stringByAppendingPathComponent:child];
            if ([fileManager fileExistsAtPath:[candidate stringByAppendingPathComponent:@"usr/lib"]]) {
                addPrefix(candidate);
            }
        }
    }

    // rootless 布局。
    if ([fileManager fileExistsAtPath:@"/var/jb/usr/lib"]) addPrefix(@"/var/jb");
    return prefixes;
}
#endif
