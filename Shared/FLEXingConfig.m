//
//  FLEXingConfig.m
//  Shared rootless configuration helpers for FLEXing.
//

#import "FLEXingConfig.h"
#import "FLEXingAppConfig.h"
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>
#import <errno.h>
#import <stdlib.h>
#import <sys/stat.h>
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
static NSString * const FLEX4BetaGlobalAutoShowKey = @"GlobalAutoShow";

NSString *FLEXingPreferencesPath(void) {
    // Must stay ROOT_PATH_NS-based: a hardcoded /var/mobile path is only valid on
    // rootful installs and silently returns nil settings on roothide, where the
    // jailbreak root lives under a randomized jbroot directory.
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.github.devnoname120.flexing.plist");
}

// 容器路径发现：给「启动诊断 trace / 规则审计 / 广告记忆」等共用。
// 注意：实现在这里而非 FLEXingAppConfig.m，因为 FLEXingShare 扩展只编译
// FLEXingConfig.m，引用 AppConfig 会链接失败（2.3.24 CI）。
/// 所有可能的记忆文件路径。管理 App 下用与 FLEXingRuleStore 容器镜像完全相同的
/// 发现逻辑（LSApplicationWorkspace 的真实容器 + 自身容器父目录 + 常见挂载点兜底），
/// 不再只硬编码两个 /var/mobile 前缀——roothide 下前缀与实际路径不一致会全漏。
/// 注入进程只返回「本进程容器」，不越权扫别的 App。
NSArray<NSString *> *FLEXingAppContainerPreferencePaths(NSString *fileName) {
    if (fileName.length == 0) return @[];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *relative = [@"Library/Preferences" stringByAppendingPathComponent:fileName];
    void (^add)(NSString *) = ^(NSString *container) {
        if (container.length == 0) return;
        NSString *p = [container stringByAppendingPathComponent:relative];
        if (![paths containsObject:p]) [paths addObject:p];
    };
    NSString *home = NSHomeDirectory();
    add(home);
#ifdef FLEXING_MANAGER_APP
    @try {
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        SEL defaultSelector = NSSelectorFromString(@"defaultWorkspace");
        SEL listSelector = NSSelectorFromString(@"allInstalledApplications");
        if (workspaceClass && [workspaceClass respondsToSelector:defaultSelector]) {
            id workspace = ((id (*)(id, SEL))[workspaceClass methodForSelector:defaultSelector])(workspaceClass, defaultSelector);
            if (workspace && [workspace respondsToSelector:listSelector]) {
                NSArray *proxies = ((id (*)(id, SEL))[workspace methodForSelector:listSelector])(workspace, listSelector);
                if (![proxies isKindOfClass:NSArray.class]) proxies = nil;
                for (id proxy in proxies) {
                    SEL containerSelector = NSSelectorFromString(@"dataContainerURL");
                    if (![proxy respondsToSelector:containerSelector]) continue;
                    id url = ((id (*)(id, SEL))[proxy methodForSelector:containerSelector])(proxy, containerSelector);
                    if ([url isKindOfClass:NSURL.class]) add([(NSURL *)url path]);
                }
            }
        }
    } @catch (__unused NSException *e) { }

    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    NSString *parent = [home stringByDeletingLastPathComponent];
    if ([parent.lastPathComponent isEqualToString:@"Application"]) [roots addObject:parent];
    [roots addObject:@"/var/mobile/Containers/Data/Application"];
    [roots addObject:@"/private/var/mobile/Containers/Data/Application"];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *root in roots) {
        NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:root error:nil] ?: @[];
        for (NSString *child in children) add([root stringByAppendingPathComponent:child]);
    }
#endif
    return paths;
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

// 追加写之前检查文件大小：trace 只追加不裁剪会无限增长，长期使用后诊断页读取变慢。
// 超过 512KB 时保留最后 200KB，避免丢掉最近的启动现场。
// 2.3.61：改为**按行边界**裁剪并写一条 `trace.trimmed` 标记行。旧实现按字节截断，
// 会把某行切成半行、把某次启动的 `ctor.reached` 裁掉，读取侧只能把后面的
// `launch.summary` 当成孤儿或错挂到上一次启动；现在先丢弃第一个换行前的半行，
// 并在新文件开头记录丢弃字节数，读侧可识别「这里有历史被裁掉」。
static void FLEXingTrimLaunchTraceIfNeeded(const char *fsPath) {
    if (!fsPath) return;
    struct stat st;
    if (stat(fsPath, &st) != 0) return;
    const off_t maxSize = 512 * 1024;
    const off_t keepSize = 200 * 1024;
    if (st.st_size <= maxSize) return;

    off_t start = st.st_size > keepSize ? st.st_size - keepSize : 0;
    int readFD = open(fsPath, O_RDONLY);
    if (readFD < 0) return;
    if (lseek(readFD, start, SEEK_SET) == (off_t)-1) {
        close(readFD);
        return;
    }
    size_t remaining = (size_t)(st.st_size - start);
    char *buffer = malloc(remaining > 0 ? remaining : 1);
    if (!buffer) {
        close(readFD);
        return;
    }
    size_t total = 0;
    while (total < remaining) {
        ssize_t n = read(readFD, buffer + total, remaining - total);
        if (n <= 0) break;
        total += (size_t)n;
    }
    close(readFD);

    // 丢弃从中间读起的半行：找到第一个换行，从它后面开始保留。
    size_t contentStart = 0;
    while (contentStart < total && buffer[contentStart] != '\n') contentStart++;
    if (contentStart < total) contentStart++;   // 跳过换行本身
    size_t keptBytes = contentStart < total ? total - contentStart : 0;

    NSString *marker = [NSString stringWithFormat:
        @"%@ | pid=%d | bundle=%@ | proc=%@ | trace.trimmed | droppedBytes=%lld keptBytes=%zu\n",
        [FLEXingLaunchTraceFormatter() stringFromDate:[NSDate date]],
        getpid(),
        NSBundle.mainBundle.bundleIdentifier ?: @"(none)",
        NSProcessInfo.processInfo.processName ?: @"(none)",
        (long long)(st.st_size - (off_t)keptBytes), keptBytes];
    const char *markerBytes = marker.UTF8String;

    int writeFD = open(fsPath, O_WRONLY | O_TRUNC, 0666);
    if (writeFD >= 0) {
        BOOL markerOK = NO;
        if (markerBytes) {
            size_t markerLength = strlen(markerBytes);
            size_t offset = 0;
            markerOK = YES;
            while (offset < markerLength) {
                ssize_t n = write(writeFD, markerBytes + offset, markerLength - offset);
                if (n <= 0) { markerOK = NO; break; }
                offset += (size_t)n;
            }
        }
        if (markerOK && keptBytes > 0) {
            size_t offset = contentStart;
            while (offset < total) {
                ssize_t n = write(writeFD, buffer + offset, total - offset);
                if (n <= 0) break;
                offset += (size_t)n;
            }
        }
        close(writeFD);
    }
    free(buffer);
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
    FLEXingTrimLaunchTraceIfNeeded(fsPath);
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

// 1.7.31（审查 F1-4）：记下第一个写成功的路径。%ctor 里十几次 trace 每次都对 4 个候选
// 逐一 open()（含共享 Preferences 与 /tmp），在**每个**被注入的 UIKit 进程里都这样；
// 现在只在首次探测时全试，之后只写容器里那一条。文件被外部清掉时自动回退到全试。
static NSString *gFLEXingLaunchTraceWorkingPath = nil;

static NSObject *FLEXingLaunchTraceStateLock(void) {
    static NSObject *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lock = [NSObject new]; });
    return lock;
}

// 1.7.32（审查 F1-4）：注入诊断 trace 总开关。默认开（保持现有诊断能力与诊断页可用）。
// 关掉后 FLEXingTraceLaunch 立即返回，不再往任何 App 容器写 trace 文件 —— 设置 / 信息
// 等未准入进程也不会多出 trace 文件；已准入进程的 trace 也一并停写。
// 进程内缓存：首次调用读一次共享偏好，之后零 IO；运行中切换下次冷启动生效（与其它
// 偏好的进程内缓存策略一致，见 F2-12）。沙盒 App 读不到共享偏好时按默认开处理。
static NSString * const FLEXingDiagnosticsEnabledKey = @"FLEXingDiagnosticsEnabled";
static BOOL gFLEXingDiagnosticsLoaded = NO;
static BOOL gFLEXingDiagnosticsEnabled = YES;

BOOL FLEXingDiagnosticsEnabled(void) {
    @synchronized (FLEXingLaunchTraceStateLock()) {
        if (gFLEXingDiagnosticsLoaded) return gFLEXingDiagnosticsEnabled;
        gFLEXingDiagnosticsLoaded = YES;
        NSDictionary *prefs = FLEXingLoadPreferences();
        id v = prefs[FLEXingDiagnosticsEnabledKey];
        gFLEXingDiagnosticsEnabled = [v isKindOfClass:[NSNumber class]] ? [v boolValue] : YES;
        return gFLEXingDiagnosticsEnabled;
    }
}

void FLEXingSetDiagnosticsEnabled(BOOL enabled) {
    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences() ?: [NSMutableDictionary dictionary];
    preferences[FLEXingDiagnosticsEnabledKey] = @(enabled);
    NSString *directory = [FLEXingPreferencesPath() stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL saved = [preferences writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (saved) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
                                             NULL, NULL, true);
    }
    // 同步刷新本进程缓存：Manager 切完开关后再进诊断页要立刻看到最新状态。
    @synchronized (FLEXingLaunchTraceStateLock()) {
        gFLEXingDiagnosticsEnabled = enabled;
        gFLEXingDiagnosticsLoaded = YES;
    }
}

void FLEXingTraceLaunch(NSString *event, NSString *detail) {
    // 诊断开关关闭：零 IO，直接返回（审查 F1-4）。
    if (!FLEXingDiagnosticsEnabled()) return;
    NSCharacterSet *newlines = [NSCharacterSet newlineCharacterSet];
    NSString *cleanEvent = [[event ?: @"event" componentsSeparatedByCharactersInSet:newlines] componentsJoinedByString:@" "];
    NSString *cleanDetail = [[detail ?: @"" componentsSeparatedByCharactersInSet:newlines] componentsJoinedByString:@" "];
    NSString *line = [NSString stringWithFormat:@"%@ | pid=%d | bundle=%@ | proc=%@ | %@ | %@\n",
                      [FLEXingLaunchTraceFormatter() stringFromDate:[NSDate date]],
                      getpid(),
                      NSBundle.mainBundle.bundleIdentifier ?: @"(none)",
                      NSProcessInfo.processInfo.processName ?: @"(none)",
                      cleanEvent, cleanDetail];

    // 已探明可写路径：只写这一条。
    NSString *cached = nil;
    @synchronized (FLEXingLaunchTraceStateLock()) {
        cached = gFLEXingLaunchTraceWorkingPath;
    }
    if (cached.length > 0) {
        int failure = 0;
        if (FLEXingAppendLaunchTraceLine(cached, line, &failure)) {
            return;
        }
        @synchronized (FLEXingLaunchTraceStateLock()) {
            if ([gFLEXingLaunchTraceWorkingPath isEqualToString:cached]) {
                gFLEXingLaunchTraceWorkingPath = nil;
            }
        }
    }

    // 首次（或路径失效后）：按候选顺序试，第一条写成功就停。
    // 1.9.17：以前这里会把同一条日志写进**每一个**可写路径，而管理 App 读取时
    // 又把所有路径的内容拼起来 —— 同一条事件在诊断页重复出现多遍，满屏噪音，
    // 真正有用的结论被埋掉。一行只落一个文件。
    BOOL anySucceeded = NO;
    for (NSString *path in FLEXingLaunchTraceWritePaths()) {
        int failure = 0;
        if (FLEXingAppendLaunchTraceLine(path, line, &failure)) {
            @synchronized (FLEXingLaunchTraceStateLock()) {
                if (gFLEXingLaunchTraceWorkingPath.length == 0) {
                    gFLEXingLaunchTraceWorkingPath = path;
                }
            }
            anySucceeded = YES;
            break;
        }
        NSLog(@"[FLEXing] launch trace write failed: %@ errno=%d (%s) event=%@",
              path, failure, strerror(failure), cleanEvent);
    }
    if (!anySucceeded) {
        NSLog(@"[FLEXing] launch trace could not be persisted anywhere. event=%@ detail=%@",
              cleanEvent, cleanDetail);
    }
}

NSString *FLEXingCurrentLaunchID(void) {
    static NSString *launchID = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        launchID = [NSString stringWithFormat:@"%d-%08x", getpid(), arc4random()];
    });
    return launchID;
}

void FLEXingTraceLaunchResult(NSString *status, NSInteger rules, NSInteger l1Ok,
                              NSInteger l1Fail, NSInteger l2l3, NSInteger adskip) {
    NSString *detail = [NSString stringWithFormat:
        @"launch=%@ status=%@ rules=%ld l1_ok=%ld l1_fail=%ld l2l3=%ld adskip=%ld",
        FLEXingCurrentLaunchID(),
        status.length ? status : @"unknown",
        (long)rules, (long)l1Ok, (long)l1Fail, (long)l2l3, (long)adskip];
    FLEXingTraceLaunch(@"launch.result", detail);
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
    // 注入进程写不了共享目录，trace 基本都落在各 App 自己的数据容器里
    // （Library/Preferences，极少数兜底到容器 tmp）。这里复用 FLEXingRuleStore
    // 已验证的容器发现逻辑：LSApplicationWorkspace 的 dataContainerURL 为主、
    // 目录扫描兜底。roothide 下只硬编码 /var/mobile/Containers/Data/Application
    // 枚举会失败（或挂载前缀不一致），导致目标 App 写了 trace 但管理 App 一条都读不到，
    // 页面只剩管理 App 自检探针写进共享目录的假记录。
    for (NSString *prefPath in FLEXingAppContainerPreferencePaths(FLEXingLaunchTraceFileName)) {
        NSFileManager *fm = [NSFileManager defaultManager];
        if ([fm fileExistsAtPath:prefPath]) add(prefPath);
        // 倒推出容器根：<container>/Library/Preferences/<file>
        NSString *preferencesDir = [prefPath stringByDeletingLastPathComponent];
        NSString *libraryDir = [preferencesDir stringByDeletingLastPathComponent];
        NSString *container = [libraryDir stringByDeletingLastPathComponent];
        if (container.length > 0) {
            NSString *tmpCandidate = [[container stringByAppendingPathComponent:@"tmp"]
                                      stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
            if ([fm fileExistsAtPath:tmpCandidate]) add(tmpCandidate);
        }
    }
    // roothide 的 jbroot 下也可能存在容器根（不同版本前缀不一致），补一层前缀扫描。
    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSString *prefix in FLEXingRootPrefixCandidates()) {
        NSString *root = [prefix stringByAppendingString:@"/var/mobile/Containers/Data/Application"];
        NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:root error:nil];
        for (NSString *child in children) {
            NSString *container = [root stringByAppendingPathComponent:child];
            NSString *pref = [[container stringByAppendingPathComponent:@"Library/Preferences"]
                              stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
            if ([fileManager fileExistsAtPath:pref]) add(pref);
            NSString *tmp = [[container stringByAppendingPathComponent:@"tmp"]
                             stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
            if ([fileManager fileExistsAtPath:tmp]) add(tmp);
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

NSArray<NSString *> *FLEXingLaunchTraceFileSnippets(void) {
    NSMutableArray<NSString *> *snippets = [NSMutableArray array];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    const NSUInteger maxBytesPerFile = 64 * 1024;
    for (NSString *path in FLEXingLaunchTraceCandidatePaths()) {
        if (![fileManager fileExistsAtPath:path]) continue;
        NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil];
        unsigned long long fileSize = [attributes[NSFileSize] unsignedLongLongValue];
        NSData *data = nil;
        if (fileSize > maxBytesPerFile) {
            // 只读文件尾部：先按字节定位到尾部 64KB，再丢弃第一行半行，保证从整行开始。
            NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
            if (!handle) continue;
            @try {
                [handle seekToFileOffset:fileSize - maxBytesPerFile];
                data = [handle readDataToEndOfFile];
            } @catch (NSException *exception) {
                data = nil;
            }
            [handle closeFile];
            if (!data.length) continue;
            const char *bytes = data.bytes;
            NSUInteger i = 0;
            while (i < data.length && bytes[i] != '\n') i++;
            if (i < data.length) i++;   // 跳过换行本身
            if (i >= data.length) continue;
            data = [data subdataWithRange:NSMakeRange(i, data.length - i)];
        } else {
            data = [NSData dataWithContentsOfFile:path];
        }
        if (!data.length) continue;
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (text.length == 0) continue;
        [snippets addObject:[NSString stringWithFormat:@"--- %@ ---\n%@", path, text]];
    }
    return snippets;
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

// 只探测可写性，不往真实 trace 文件里写垃圾行：
// 文件已存在 → 以 O_WRONLY|O_APPEND 试开（不写）；不存在 → 在同一个目录建临时
// probe 文件写一行再删除。旧实现直接往 trace 里追加 "launch trace write probe"，
// 诊断页「原始日志」里只剩探针、看不到真实启动事件，容易被误判成「写成功但没事件」。
static BOOL FLEXingTestLaunchTraceWritable(NSString *path, int *outErrno) {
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
    if (access(fsPath, F_OK) == 0) {
        int fd = open(fsPath, O_WRONLY | O_APPEND);
        if (fd < 0) {
            if (outErrno) *outErrno = errno;
            return NO;
        }
        close(fd);
        return YES;
    }
    NSString *probePath = [path stringByAppendingString:@".writeprobe"];
    int failure = 0;
    BOOL ok = FLEXingAppendLaunchTraceLine(probePath, @"probe\n", &failure);
    if (ok) unlink(probePath.fileSystemRepresentation);
    if (!ok && outErrno) *outErrno = failure;
    return ok;
}

// 诊断页专用：逐条列出候选路径的「是否存在 / 能否写 / errno」。
// 有了它，即使注入侧一条 trace 都没写成功，诊断页也能直接显示失败原因
// （例如共享目录 EPERM、沙盒 tmp 不可达），而不是只显示一片空白让人误判成
// 「tweak 没被注入」。注意：这里测的是管理 App 自身进程的路径，仅用于判断
// 落盘能力；目标 App 的 trace 从各 App 容器里枚举读取。
NSString *FLEXingLaunchTraceWriteTestReport(void) {
    NSMutableString *report = [NSMutableString string];
    NSFileManager *fileManager = [NSFileManager defaultManager];

    [report appendFormat:@"当前进程：%@ (pid=%d) 诊断开关=%@\n",
     NSBundle.mainBundle.bundleIdentifier ?: @"(none)", getpid(),
     FLEXingDiagnosticsEnabled() ? @"ON" : @"OFF"];

    for (NSString *path in FLEXingLaunchTraceWritePaths()) {
        if (path.length == 0) {
            [report appendString:@"· (路径解析为空)\n"];
            continue;
        }
        BOOL exists = [fileManager fileExistsAtPath:path];
        NSError *readError = nil;
        NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&readError];
        int failure = 0;
        BOOL writable = FLEXingTestLaunchTraceWritable(path, &failure);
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

#ifdef FLEXING_MANAGER_APP
    // 容器发现诊断：把「枚举不到容器」和「容器里没有 trace」区分开。
    NSArray<NSString *> *containerPrefPaths = FLEXingAppContainerPreferencePaths(FLEXingLaunchTraceFileName);
    NSUInteger existingContainerTraces = 0;
    for (NSString *prefPath in containerPrefPaths) {
        if ([fileManager fileExistsAtPath:prefPath]) existingContainerTraces++;
    }
    [report appendFormat:@"\n容器发现：NSHomeDirectory=%@\n"
     @"· 候选容器路径=%lu 个，其中已存在 trace 文件=%lu 个\n",
     NSHomeDirectory(), (unsigned long)containerPrefPaths.count,
     (unsigned long)existingContainerTraces];
#endif

    // 读侧候选：确认管理 App 到底能从哪里读到内容。
    [report appendString:@"\n读侧候选（仅列出实际存在 trace 的文件）：\n"];
    for (NSString *path in FLEXingLaunchTraceCandidatePaths()) {
        if (![fileManager fileExistsAtPath:path]) continue;
        NSData *data = [NSData dataWithContentsOfFile:path];
        [report appendFormat:@"· %@ → %lu bytes\n", path, (unsigned long)data.length];
    }
    return report;
}

NSDictionary *FLEXingLoadPreferences(void) {
    NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:FLEXingPreferencesPath()];
    return [preferences isKindOfClass:NSDictionary.class] ? preferences : @{};
}

NSRecursiveLock *FLEXingPreferencesTransactionLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lock = [NSRecursiveLock new]; });
    return lock;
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

NSString *FLEXingAdjustmentsForBundle(NSString *bundleIdentifier) {
    NSDictionary *settings = FLEXingSettingsForBundle(bundleIdentifier);
    NSString *adjustments = settings[FLEXingAdjustmentsKey];
    return [adjustments isKindOfClass:NSString.class] ? adjustments : @"";
}

BOOL FLEXingSaveSettingsForBundle(NSString *bundleIdentifier, BOOL enabled, BOOL autoShow, NSString *adjustments) {
    if (bundleIdentifier.length == 0) {
        return NO;
    }

    BOOL saved = NO;
    @synchronized (FLEXingPreferencesTransactionLock()) {
        NSMutableDictionary *preferences = FLEXingLoadMutablePreferences();
        NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy];
        if (!applications) {
            applications = [NSMutableDictionary dictionary];
        }

        // 合并写入而不是整块替换：PatchesEnabled / ExplorerEnabled / HookEngine /
        // ExplorerLoadTrigger / AdSkipFallbackEnabled 等 FlexPatch 字段也存放在同一个
        // App 字典里，直接替换会把这些配置抹掉。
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

        saved = [preferences writeToFile:FLEXingPreferencesPath() atomically:YES];
    }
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

#ifdef FLEXING_MANAGER_APP
    // 一次性请求；注入进程可能没有写权限，失败也不影响本次选取。
    NSMutableDictionary *mutable = FLEXingLoadMutablePreferences();
    [mutable removeObjectForKey:FLEXingElementPickRequestKey];
    [mutable writeToFile:FLEXingPreferencesPath() atomically:YES];
    return YES;
#else
    // 1.7.31：注入侧绝不回写共享 plist（沙盒里必失败；SpringBoard 这类非沙盒进程里
    // 会与 Manager 并发写同一文件丢更新，还会把刚保存的其它键整块覆盖回去）。
    // 「一次性」改由本进程容器里的已消费标记保证：同一请求（bundleID + createdAt）
    // 只会被消费一次；Manager 下发新请求时 createdAt 变化，自然重新命中。
    // 过期请求留在共享文件里无害（300 秒窗口 + 标记双重过滤，Manager 下次写入即覆盖）。
    static NSString * const consumedFileName = @"com.github.devnoname120.flexing.elementpick.consumed.plist";
    NSString *home = NSHomeDirectory();
    if (home.length == 0) return YES;
    NSString *path = [[[home stringByAppendingPathComponent:@"Library"]
                       stringByAppendingPathComponent:@"Preferences"]
                      stringByAppendingPathComponent:consumedFileName];
    NSDictionary *consumed = [NSDictionary dictionaryWithContentsOfFile:path];
    if ([consumed isKindOfClass:NSDictionary.class] &&
        [consumed[@"bundleID"] isEqual:target] &&
        [consumed[@"createdAt"] isEqual:createdAt]) {
        return NO;
    }
    [@{@"bundleID": target, @"createdAt": createdAt} writeToFile:path atomically:YES];
    return YES;
#endif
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
