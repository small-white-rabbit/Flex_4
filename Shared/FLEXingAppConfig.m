//
//  FLEXingAppConfig.m
//  FlexPatch
//
//  所有读写都经过 FLEXingConfig 的 plist 路径，不另建文件。
//  向后兼容：字段不存在时从 Enabled 推导默认值。
//

#import "FLEXingAppConfig.h"
#import "FLEXingConfig.h"

// plist key 常量（新增字段）
static NSString * const kPatchesEnabled        = @"PatchesEnabled";
static NSString * const kExplorerEnabled       = @"ExplorerEnabled";
static NSString * const kHookEngine            = @"HookEngine";
static NSString * const kExplorerLoadTrigger   = @"ExplorerLoadTrigger";
static NSString * const kApplicationsKey       = @"Applications";
static NSString * const kDefaultHookEngine     = @"DefaultHookEngine";
static NSString * const kDefaultLoadTrigger    = @"DefaultExplorerLoadTrigger";
// 启动广告备用跳过：root 级总开关 + Applications[bundleID] 级覆盖。默认 NO（直接隐藏更快）。
static NSString * const kAdSkipFallback         = @"AdSkipFallbackEnabled";
// 自定义域名拦截：root 级名单 + 总开关。默认空名单、关闭。
static NSString * const kCustomBlockedHosts     = @"CustomBlockedHosts";
static NSString * const kCustomDomainBlock      = @"CustomDomainBlockEnabled";
// 启动广告跳过位置记忆：共享 plist 里的记录表 + 两级重置令牌；明细落在目标 App 容器。
static NSString * const kAdSkipLearnedPoints    = @"AdSkipLearnedPoints";
// 列表占位自愈（F6）：root 级总开关 + Applications[bundleID] 级覆盖。默认 YES。
static NSString * const kPlaceholderHeal        = @"PlaceholderHealEnabled";
// 摇一摇跳转拦截：root 级总开关 + Applications[bundleID] 级覆盖。默认 YES。
static NSString * const kShakeJumpGuard         = @"ShakeJumpGuardEnabled";
// 摇一摇拦截的适用 App 名单（root 级数组，存 bundleID 字符串）。
static NSString * const kShakeGuardApps         = @"ShakeJumpGuardApps";
static NSString * const kAdSkipLearnedToken    = @"AdSkipLearnedResetToken";
static NSString * const kAdSkipLearnedTokens   = @"AdSkipLearnedResetTokens";
static NSString * const FLEXingAdSkipPointsFile =
    @"com.github.devnoname120.flexing.adskippoints.plist";

NSString * const FLEXingAdSkipPointKeyNX            = @"nx";
NSString * const FLEXingAdSkipPointKeyNY            = @"ny";
NSString * const FLEXingAdSkipPointKeyScreenWidth   = @"sw";
NSString * const FLEXingAdSkipPointKeyScreenHeight  = @"sh";
NSString * const FLEXingAdSkipPointKeyOrientation   = @"ori";
NSString * const FLEXingAdSkipPointKeyHits          = @"hits";
NSString * const FLEXingAdSkipPointKeyChannel       = @"ch";
NSString * const FLEXingAdSkipPointKeyTime          = @"ts";
static NSString * const kAdSkipPointToken           = @"token";
static NSString * const kAdSkipPointGlobalToken     = @"gtoken";
// 阈值 >1e9 表示「清除时刻的 Unix 时间戳」，<=1e9 是升级前遗留的递增计数令牌。
static const NSTimeInterval kAdSkipThresholdEpoch   = 1e9;
// 实现在「统计」段；FLEXingAdSkipLearnedPoint 定义在它前面，先声明避免隐式声明。
static NSDictionary<NSString *, NSDictionary *> *_adSkipAllRecords(void);

// ─── 内部辅助 ─────────────────────────────────────────────────────────────────

static NSDictionary *_appDict(NSString *bundleID) {
    NSDictionary *prefs = FLEXingLoadPreferences();
    NSDictionary *apps  = prefs[kApplicationsKey];
    if (![apps isKindOfClass:NSDictionary.class]) return @{};
    NSDictionary *app = apps[bundleID];
    return [app isKindOfClass:NSDictionary.class] ? app : @{};
}

/// 写入前的损坏检查。
/// 所有写入都是「读全量 → 改一个键 → 写全量」；如果 plist 已经损坏，读回来的是空字典，
/// 写回就等于把用户所有配置（规则开关、占位自愈、摇一摇名单…）一次清空。
/// 出现这种情况先把坏文件备份改名，再让写入继续 —— 有备份可回滚，也不会静默丢配置。
static void FLEXingBackupCorruptedPreferencesIfNeeded(void) {
    NSString *path = FLEXingPreferencesPath();
    if (path.length == 0) return;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:path];
    if ([existing isKindOfClass:NSDictionary.class]) return;

    NSString *backup = [path stringByAppendingFormat:@".corrupt-%lld",
                        (long long)[NSDate date].timeIntervalSince1970];
    NSError *error = nil;
    BOOL moved = [[NSFileManager defaultManager] moveItemAtPath:path toPath:backup error:&error];
    NSLog(@"[FlexPatch] AppConfig 检测到配置文件损坏，已%@：%@",
          moved ? @"备份为" : @"尝试备份失败（继续写入）", moved ? backup : error.localizedDescription);
}

static BOOL _saveBundleKey(NSString *bundleID, NSString *key, id value) {
    FLEXingBackupCorruptedPreferencesIfNeeded();
    NSMutableDictionary *prefs = FLEXingLoadMutablePreferences();
    NSMutableDictionary *apps  = prefs[kApplicationsKey];
    if (![apps isKindOfClass:NSMutableDictionary.class]) {
        apps = [NSMutableDictionary dictionary];
        prefs[kApplicationsKey] = apps;
    }
    NSMutableDictionary *app = [apps[bundleID] mutableCopy] ?: [NSMutableDictionary dictionary];
    app[key] = value;
    apps[bundleID] = app;

    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:prefs
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&err];
    if (!data) {
        NSLog(@"[FlexPatch] AppConfig 写入失败（序列化）：%@", err.localizedDescription);
        return NO;
    }
    BOOL ok = [data writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (ok) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
            NULL, NULL, YES
        );
    }
    return ok;
}

static BOOL _saveRootKey(NSString *key, id value) {
    FLEXingBackupCorruptedPreferencesIfNeeded();
    NSMutableDictionary *prefs = FLEXingLoadMutablePreferences();
    prefs[key] = value;

    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:prefs
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&err];
    if (!data) {
        NSLog(@"[FlexPatch] AppConfig 写入失败（序列化）：%@", err.localizedDescription);
        return NO;
    }
    BOOL ok = [data writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (ok) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
            NULL, NULL, YES
        );
    }
    return ok;
}

// ─── 读取 ─────────────────────────────────────────────────────────────────────

BOOL FLEXingIsPatchesEnabled(NSString *bundleIdentifier) {
    NSDictionary *app = _appDict(bundleIdentifier);
    if (app[kPatchesEnabled]) return [app[kPatchesEnabled] boolValue];
    // 补丁与 FLEX UI 解耦：未单独设置时默认开启。
    // 规则本身按 bundleIdentifier 保存，没有规则就不会有任何效果；
    // 这样取消勾选「启用 FLEX」只关闭 FLEX 面板，不会连带停掉补丁。
    return YES;
}

BOOL FLEXingIsExplorerEnabled(NSString *bundleIdentifier) {
    NSDictionary *app = _appDict(bundleIdentifier);
    if (app[kExplorerEnabled]) return [app[kExplorerEnabled] boolValue];
    return FLEXingIsBundleEnabled(bundleIdentifier);
}

FLEXingHookEngine FLEXingGetHookEngine(NSString *bundleIdentifier) {
    NSDictionary *app = _appDict(bundleIdentifier);
    if (app[kHookEngine]) return (FLEXingHookEngine)[app[kHookEngine] integerValue];
    return FLEXingGetDefaultHookEngine();
}

FLEXingExplorerLoadTrigger FLEXingGetExplorerLoadTrigger(NSString *bundleIdentifier) {
    NSDictionary *app = _appDict(bundleIdentifier);
    if (app[kExplorerLoadTrigger]) return (FLEXingExplorerLoadTrigger)[app[kExplorerLoadTrigger] integerValue];
    return FLEXingGetDefaultExplorerLoadTrigger();
}

FLEXingHookEngine FLEXingGetDefaultHookEngine(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSNumber *value = preferences[kDefaultHookEngine];
    return [value respondsToSelector:@selector(integerValue)]
        ? (FLEXingHookEngine)value.integerValue : FLEXingHookEngineAll;
}

FLEXingExplorerLoadTrigger FLEXingGetDefaultExplorerLoadTrigger(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSNumber *value = preferences[kDefaultLoadTrigger];
    return [value respondsToSelector:@selector(integerValue)]
        ? (FLEXingExplorerLoadTrigger)value.integerValue : FLEXingExplorerLoadTriggerWindowReady;
}

// ─── 启动广告备用跳过（跨进程共享）───────────────────────────────────────────
// 默认关闭：我们识别到广告直接隐藏（主动、快）；AdSkip 式「等出现跳过控件再触发」
// 慢一层，只作为可选备用路径，且绝不落盘成常驻规则。

BOOL FLEXingGetAdSkipFallbackEnabled(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSNumber *value = preferences[kAdSkipFallback];
    return [value respondsToSelector:@selector(boolValue)] ? value.boolValue : NO;
}

NSNumber *FLEXingGetAdSkipFallbackOverride(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
    id value = _appDict(bundleIdentifier)[kAdSkipFallback];
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}

BOOL FLEXingIsAdSkipFallbackEnabledForBundle(NSString *bundleIdentifier) {
    NSNumber *override = FLEXingGetAdSkipFallbackOverride(bundleIdentifier);
    if (override) return override.boolValue;
    return FLEXingGetAdSkipFallbackEnabled();
}

// ─── 启动广告跳过位置记忆 ──────────────────────────────────────────────────────
// 注入进程写不了共享 Preferences（见 FLEXingConfig.m 的 trace 落盘注释），因此记录
// 落在目标 App 自己的数据容器 Library/Preferences 下——读写都在同一进程，永远可靠。
// 管理 App 的「清除」不跨容器删文件，只递增共享 plist 里的重置令牌：目标 App 下次
// 冷启动发现记录里的旧令牌 != 当前令牌，就当作失效丢弃并重新走识别。

static NSString *_adSkipContainerPath(void) {
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                             NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return nil;
    return [[library stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:FLEXingAdSkipPointsFile];
}

// 清除阈值。旧版写的是递增计数（0/1/2…），新版写的是清除时刻时间戳。
static NSTimeInterval _adSkipGlobalThreshold(void) {
    id v = FLEXingLoadPreferences()[kAdSkipLearnedToken];
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0.0;
}

static NSTimeInterval _adSkipAppThreshold(NSString *bundleID) {
    NSDictionary *tokens = FLEXingLoadPreferences()[kAdSkipLearnedTokens];
    if (![tokens isKindOfClass:NSDictionary.class]) return 0.0;
    id v = tokens[bundleID];
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0.0;
}

/// 记录是否仍可用于抢跑：坐标合法 + 学习时间晚于最后一次清除。
/// 2026-12-07 修复：旧版用「记录里的 token == 共享 plist 里的 token」判定，隐含
/// 要求注入进程能读到共享配置。注入进程实际读不到/写入被拒，用户点过一次清除后
/// 新记录永远带着旧 token，被判死 → 独立 App 里永远显示「未学习」。现在只比时间戳，
/// 保存端不需要读任何共享配置；旧版计数型令牌与无 ts 的记录仍兼容。
static BOOL _adSkipRecordValid(NSDictionary *rec, NSString *bundleID) {
    if (![rec isKindOfClass:NSDictionary.class]) return NO;
    NSNumber *nx = rec[FLEXingAdSkipPointKeyNX];
    NSNumber *ny = rec[FLEXingAdSkipPointKeyNY];
    if (![nx respondsToSelector:@selector(doubleValue)] ||
        ![ny respondsToSelector:@selector(doubleValue)]) return NO;
    double x = nx.doubleValue, y = ny.doubleValue;
    if (x < 0.0 || x > 1.0 || y < 0.0 || y > 1.0) return NO;

    NSTimeInterval global = _adSkipGlobalThreshold();
    NSTimeInterval app = _adSkipAppThreshold(bundleID);
    id tsValue = rec[FLEXingAdSkipPointKeyTime];
    NSTimeInterval ts = [tsValue respondsToSelector:@selector(doubleValue)]
        ? [tsValue doubleValue] : 0.0;

    if (global > kAdSkipThresholdEpoch || app > kAdSkipThresholdEpoch) {
        // 有清除动作：必须是在那之后重新学到的坐标。
        return ts > global && ts > app;
    }
    if (ts > 0.0) return YES;  // 旧版计数型阈值无法与时间戳比较，不把新记录判死
    // 极老的升级前记录（无 ts）：退回 token 字段比较。
    id t = rec[kAdSkipPointToken], gt = rec[kAdSkipPointGlobalToken];
    double rt  = [t respondsToSelector:@selector(doubleValue)]  ? [t doubleValue]  : 0.0;
    double rgt = [gt respondsToSelector:@selector(doubleValue)] ? [gt doubleValue] : 0.0;
    return rt == app && rgt == global;
}

static NSDictionary *_adSkipSharedRecords(void) {
    id v = FLEXingLoadPreferences()[kAdSkipLearnedPoints];
    return [v isKindOfClass:NSDictionary.class] ? v : nil;
}

static NSDictionary *_adSkipLocalRecords(void) {
    NSString *path = _adSkipContainerPath();
    if (!path) return nil;
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
    return [d isKindOfClass:NSDictionary.class] ? d : nil;
}

static BOOL _adSkipWriteShared(NSMutableDictionary *prefs) {
    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:prefs
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0 error:&err];
    if (!data) return NO;
    BOOL ok = [data writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (ok) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, YES);
    }
    return ok;
}

NSDictionary *FLEXingAdSkipLearnedPoint(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
    // 关键修复：学习记录由注入进程写在「目标 App 的数据容器」里，管理 App 自己
    // 的容器没有。旧实现只查共享 plist + 本进程容器，导致独立 App 的单 App 设置页
    // 永远显示「未学习」（共享写入在沙盒里通常失败）。统一走全容器汇总。
    NSDictionary *rec = _adSkipAllRecords()[bundleIdentifier];
    return _adSkipRecordValid(rec, bundleIdentifier) ? rec : nil;
}

BOOL FLEXingSaveAdSkipLearnedPoint(NSString *bundleIdentifier, NSDictionary *record) {
    if (bundleIdentifier.length == 0 || ![record isKindOfClass:NSDictionary.class]) return NO;
    NSMutableDictionary *rec = [record mutableCopy];
    // 令牌字段仅为兼容旧版读取路径保留；新版有效性只看 ts，不依赖注入进程读共享配置。
    rec[kAdSkipPointToken]       = @(_adSkipAppThreshold(bundleIdentifier));
    rec[kAdSkipPointGlobalToken] = @(_adSkipGlobalThreshold());
    if (![rec[FLEXingAdSkipPointKeyTime] respondsToSelector:@selector(doubleValue)]) {
        rec[FLEXingAdSkipPointKeyTime] = @([NSDate date].timeIntervalSince1970);
    }

    // 只写本进程容器。绝不 read-modify-write 共享 plist：注入进程拿到的是旧快照，
    // 一旦写成功会把管理 App 刚写入的清除阈值 / 其它配置整体覆盖回去，属于
    // 「影响原有功能」。管理 App 现在会扫全部容器，共享表只作历史兼容读取。
    NSString *path = _adSkipContainerPath();
    if (path.length == 0) return NO;
    NSString *dir = [path stringByDeletingLastPathComponent];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableDictionary *local = [_adSkipLocalRecords() mutableCopy] ?: [NSMutableDictionary dictionary];
    local[bundleIdentifier] = rec;
    if (![local writeToFile:path atomically:YES]) return NO;
    // 注入进程常以 root 运行，默认 0600 会让管理 App 读不到；文件与目录都放开，
    // 与 FLEXingRuleStore 的容器镜像同一套权限处理。
    [fm setAttributes:@{NSFilePosixPermissions: @(0644)} ofItemAtPath:path error:nil];
    [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:dir error:nil];
    return YES;
}

static BOOL _adSkipClearLocalRecords(BOOL all, NSString *bundleID) {
    NSString *path = _adSkipContainerPath();
    if (!path) return NO;
    if (all) return [@{ } writeToFile:path atomically:YES];
    NSMutableDictionary *local = [_adSkipLocalRecords() mutableCopy];
    if (!local || !local[bundleID]) return YES;
    [local removeObjectForKey:bundleID];
    return [local writeToFile:path atomically:YES];
}

BOOL FLEXingClearAdSkipLearnedPoint(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return NO;
    NSMutableDictionary *prefs = FLEXingLoadMutablePreferences();
    NSMutableDictionary *tokens = [prefs[kAdSkipLearnedTokens] mutableCopy] ?: [NSMutableDictionary dictionary];
    // 写「清除时刻」而不是递增计数：目标 App 冷启动学到的新记录 ts 必然更晚，
    // 无需跨进程同步令牌就能自动变成有效记录。
    tokens[bundleIdentifier] = @([NSDate date].timeIntervalSince1970);
    prefs[kAdSkipLearnedTokens] = tokens;
    NSMutableDictionary *shared = [prefs[kAdSkipLearnedPoints] mutableCopy] ?: [NSMutableDictionary dictionary];
    [shared removeObjectForKey:bundleIdentifier];
    if (shared.count) prefs[kAdSkipLearnedPoints] = shared;
    else [prefs removeObjectForKey:kAdSkipLearnedPoints];
    _adSkipClearLocalRecords(NO, bundleIdentifier);
    return _adSkipWriteShared(prefs);
}

BOOL FLEXingClearAllAdSkipLearnedPoints(void) {
    NSMutableDictionary *prefs = FLEXingLoadMutablePreferences();
    prefs[kAdSkipLearnedToken] = @([NSDate date].timeIntervalSince1970);
    [prefs removeObjectForKey:kAdSkipLearnedPoints];
    _adSkipClearLocalRecords(YES, nil);
    return _adSkipWriteShared(prefs);
}

/// 所有可能的记忆文件路径。管理 App 下用与 FLEXingRuleStore 容器镜像完全相同的
/// 发现逻辑（LSApplicationWorkspace 的真实容器 + 自身容器父目录 + 常见挂载点兜底），
/// 不再只硬编码两个 /var/mobile 前缀——roothide 下前缀与实际路径不一致会全漏。
/// 注入进程只返回「本进程容器」，不越权扫别的 App。
static NSArray<NSString *> *_adSkipContainerPaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *relative = [@"Library/Preferences" stringByAppendingPathComponent:FLEXingAdSkipPointsFile];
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

/// 汇总共享 plist + 所有可见容器的记录；同一 bundleID 存在多份时取 ts 最新的
/// （App 重装会换容器 UUID，旧容器里可能残留过期记录）。
static NSDictionary<NSString *, NSDictionary *> *_adSkipAllRecords(void) {
    NSMutableDictionary *all = [NSMutableDictionary dictionary];
    void (^merge)(NSDictionary *) = ^(NSDictionary *d) {
        if (![d isKindOfClass:NSDictionary.class]) return;
        for (NSString *key in d) {
            NSDictionary *rec = d[key];
            if (![rec isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *old = all[key];
            if (!old) { all[key] = rec; continue; }
            id newTS = rec[FLEXingAdSkipPointKeyTime], oldTS = old[FLEXingAdSkipPointKeyTime];
            double a = [newTS respondsToSelector:@selector(doubleValue)] ? [newTS doubleValue] : 0.0;
            double b = [oldTS respondsToSelector:@selector(doubleValue)] ? [oldTS doubleValue] : 0.0;
            if (a >= b) all[key] = rec;
        }
    };
    merge(_adSkipSharedRecords());
    for (NSString *path in _adSkipContainerPaths()) {
        merge([NSDictionary dictionaryWithContentsOfFile:path]);
    }
    return all;
}

NSUInteger FLEXingAdSkipLearnedPointCount(void) {
    NSUInteger count = 0;
    NSDictionary *all = _adSkipAllRecords();
    for (NSString *bundleID in all) {
        if (_adSkipRecordValid(all[bundleID], bundleID)) count++;
    }
    return count;
}

NSString *FLEXingAdSkipLearnedPointSummary(NSString *bundleIdentifier) {
    NSDictionary *rec = FLEXingAdSkipLearnedPoint(bundleIdentifier);
    if (!rec) {
        // 区分「压根没学到」与「学到了但被清除 / 坐标非法」，避免用户以为功能没工作。
        NSDictionary *raw = _adSkipAllRecords()[bundleIdentifier];
        return raw ? @"未学习：发现已失效的旧坐标，下次成功跳过后自动记录"
                   : @"未学习：下次成功跳过后自动记录坐标";
    }
    NSNumber *nx = rec[FLEXingAdSkipPointKeyNX], *ny = rec[FLEXingAdSkipPointKeyNY];
    NSNumber *hits = rec[FLEXingAdSkipPointKeyHits], *ts = rec[FLEXingAdSkipPointKeyTime];
    NSString *ch = rec[FLEXingAdSkipPointKeyChannel] ?: @"?";
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSDateFormatter new];
        fmt.dateFormat = @"MM-dd HH:mm";
    });
    NSString *when = ts ? [fmt stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts.doubleValue]] : @"?";
    return [NSString stringWithFormat:@"已学习：屏幕 %.0f%% × %.0f%% · 成功 %ld 次 · %@ · %@",
            nx.doubleValue * 100, ny.doubleValue * 100,
            (long)([hits respondsToSelector:@selector(integerValue)] ? hits.integerValue : 1),
            ch, when];
}

/// 给设置页确认框用的只读自检：能扫到几份容器记录文件、本 App 那条是否找到 / 有效。
/// 传 nil 时只报全局统计。用于「成功跳过却显示未学习」时快速分辨写入失败与读取失败。
NSString *FLEXingAdSkipLearnedPointDiagnostics(NSString * _Nullable bundleIdentifier) {
    NSUInteger files = 0, readable = 0;
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *path in _adSkipContainerPaths()) {
        if (![fm fileExistsAtPath:path]) continue;
        files++;
        if ([NSDictionary dictionaryWithContentsOfFile:path]) readable++;
    }
    NSDictionary *shared = _adSkipSharedRecords();
    NSMutableString *report = [NSMutableString stringWithFormat:
        @"容器记录文件：%lu 份（可读 %lu 份）\n共享配置记录：%lu 条",
        (unsigned long)files, (unsigned long)readable, (unsigned long)shared.count];
    if (bundleIdentifier.length > 0) {
        NSDictionary *raw = _adSkipAllRecords()[bundleIdentifier];
        NSString *state = !raw ? @"未找到"
            : (_adSkipRecordValid(raw, bundleIdentifier) ? @"已找到且有效"
                                                        : @"已找到但已失效（清除时间晚于学习时间 / 坐标非法）");
        [report appendFormat:@"\n本 App 记录：%@", state];
        if (!raw) {
            [report appendString:@"\n若刚成功跳过仍是「未找到」，请回传目标 App 诊断页里的 adskip.learned.save 记录。"];
        }
    }
    return report;
}

// ─── 自定义域名拦截名单 ───────────────────────────────────────────────────────

NSString *FLEXingNormalizeBlockedHost(NSString *raw) {
    if (![raw isKindOfClass:NSString.class]) return nil;
    NSString *s = [raw stringByTrimmingCharactersInSet:
                   NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    if (s.length == 0 || s.length > 120) return nil;
    // 允许直接粘贴 https://example.com/path，但只取 host 部分。
    NSRange scheme = [s rangeOfString:@"://"];
    if (scheme.location != NSNotFound) s = [s substringFromIndex:NSMaxRange(scheme)];
    NSRange slash = [s rangeOfString:@"/"];
    if (slash.location != NSNotFound) s = [s substringToIndex:slash.location];
    NSRange question = [s rangeOfString:@"?"];
    if (question.location != NSNotFound) s = [s substringToIndex:question.location];
    NSRange colon = [s rangeOfString:@":"]; // 端口不参与匹配
    if (colon.location != NSNotFound) s = [s substringToIndex:colon.location];
    if (s.length < 4 || s.length > 120) return nil;
    if ([s rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]].location != NSNotFound) return nil;
    if ([s rangeOfString:@"*"].location != NSNotFound) return nil;
    NSArray<NSString *> *labels = [s componentsSeparatedByString:@"."];
    if (labels.count < 2) return nil;
    for (NSString *label in labels) {
        if (label.length == 0 || label.length > 63) return nil;
        if ([label rangeOfCharacterFromSet:
             [[NSCharacterSet alphanumericCharacterSet] invertedSet]].location != NSNotFound) return nil;
    }
    NSString *suffix = labels.lastObject;
    if (suffix.length < 2) return nil;
    return s;
}

NSArray<NSString *> *FLEXingCustomBlockedHosts(void) {
    id value = FLEXingLoadPreferences()[kCustomBlockedHosts];
    if (![value isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in (NSArray *)value) {
        NSString *host = FLEXingNormalizeBlockedHost(item);
        if (!host || [seen containsObject:host]) continue;
        [seen addObject:host];
        [out addObject:host];
        if (out.count >= 50) break;
    }
    return out.copy;
}

BOOL FLEXingSaveCustomBlockedHosts(NSArray<NSString *> *hosts) {
    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in (hosts ?: @[])) {
        NSString *host = FLEXingNormalizeBlockedHost(item);
        if (!host || [seen containsObject:host]) continue;
        [seen addObject:host];
        [clean addObject:host];
        if (clean.count >= 50) break;
    }
    return _saveRootKey(kCustomBlockedHosts, clean.copy);
}

BOOL FLEXingIsCustomDomainBlockEnabled(void) {
    id value = FLEXingLoadPreferences()[kCustomDomainBlock];
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : NO;
}

BOOL FLEXingSaveCustomDomainBlockEnabled(BOOL enabled) {
    return _saveRootKey(kCustomDomainBlock, @(enabled));
}

// ─── 写入 ─────────────────────────────────────────────────────────────────────

BOOL FLEXingSavePatchesEnabled(NSString *bundleIdentifier, BOOL enabled) {
    return _saveBundleKey(bundleIdentifier, kPatchesEnabled, @(enabled));
}

BOOL FLEXingSaveExplorerEnabled(NSString *bundleIdentifier, BOOL enabled) {
    return _saveBundleKey(bundleIdentifier, kExplorerEnabled, @(enabled));
}

BOOL FLEXingSaveHookEngine(NSString *bundleIdentifier, FLEXingHookEngine engine) {
    return _saveBundleKey(bundleIdentifier, kHookEngine, @(engine));
}

BOOL FLEXingSaveExplorerLoadTrigger(NSString *bundleIdentifier, FLEXingExplorerLoadTrigger trigger) {
    return _saveBundleKey(bundleIdentifier, kExplorerLoadTrigger, @(trigger));
}

BOOL FLEXingSaveDefaultHookEngine(FLEXingHookEngine engine) {
    return _saveRootKey(kDefaultHookEngine, @(engine));
}

BOOL FLEXingSaveDefaultExplorerLoadTrigger(FLEXingExplorerLoadTrigger trigger) {
    return _saveRootKey(kDefaultLoadTrigger, @(trigger));
}

BOOL FLEXingSaveAdSkipFallbackEnabled(BOOL enabled) {
    return _saveRootKey(kAdSkipFallback, @(enabled));
}

BOOL FLEXingSaveAdSkipFallbackOverride(NSString *bundleIdentifier, BOOL enabled) {
    if (bundleIdentifier.length == 0) return NO;
    return _saveBundleKey(bundleIdentifier, kAdSkipFallback, @(enabled));
}

BOOL FLEXingClearAdSkipFallbackOverride(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return NO;
    NSMutableDictionary *prefs = FLEXingLoadMutablePreferences();
    NSMutableDictionary *apps = prefs[kApplicationsKey];
    if (![apps isKindOfClass:NSDictionary.class]) return YES; // 本就没有覆盖
    NSMutableDictionary *app = [apps[bundleIdentifier] mutableCopy];
    if (!app || ![app objectForKey:kAdSkipFallback]) return YES;
    [app removeObjectForKey:kAdSkipFallback];
    NSMutableDictionary *mutableApps = [apps mutableCopy];
    mutableApps[bundleIdentifier] = app;
    prefs[kApplicationsKey] = mutableApps;

    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:prefs
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0 error:&err];
    if (!data) return NO;
    BOOL ok = [data writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (ok) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, YES);
    }
    return ok;
}

// ─── 列表占位自愈（F6）───────────────────────────────────────────────────────
// 与「启动广告备用跳过」同一套开关形态：root 总开关 + 单 App 覆盖。
// 唯一区别是默认值：自愈默认开启（未设置视为 YES），因为它的触发前提是
// 「整行确实什么都看不到」，收掉这行不会丢失任何用户可见内容。

BOOL FLEXingGetPlaceholderHealEnabled(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSNumber *value = preferences[kPlaceholderHeal];
    return [value respondsToSelector:@selector(boolValue)] ? value.boolValue : YES;
}

NSNumber *FLEXingGetPlaceholderHealOverride(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
    id value = _appDict(bundleIdentifier)[kPlaceholderHeal];
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}

BOOL FLEXingIsPlaceholderHealEnabledForBundle(NSString *bundleIdentifier) {
    NSNumber *override = FLEXingGetPlaceholderHealOverride(bundleIdentifier);
    if (override) return override.boolValue;
    return FLEXingGetPlaceholderHealEnabled();
}

BOOL FLEXingSavePlaceholderHealEnabled(BOOL enabled) {
    return _saveRootKey(kPlaceholderHeal, @(enabled));
}

BOOL FLEXingSavePlaceholderHealOverride(NSString *bundleIdentifier, BOOL enabled) {
    if (bundleIdentifier.length == 0) return NO;
    return _saveBundleKey(bundleIdentifier, kPlaceholderHeal, @(enabled));
}

BOOL FLEXingClearPlaceholderHealOverride(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return NO;
    NSMutableDictionary *prefs = FLEXingLoadMutablePreferences();
    NSMutableDictionary *apps = prefs[kApplicationsKey];
    if (![apps isKindOfClass:NSDictionary.class]) return YES; // 本就没有覆盖
    NSMutableDictionary *app = [apps[bundleIdentifier] mutableCopy];
    if (!app || ![app objectForKey:kPlaceholderHeal]) return YES;
    [app removeObjectForKey:kPlaceholderHeal];
    NSMutableDictionary *mutableApps = [apps mutableCopy];
    mutableApps[bundleIdentifier] = app;
    prefs[kApplicationsKey] = mutableApps;

    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:prefs
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0 error:&err];
    if (!data) return NO;
    BOOL ok = [data writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (ok) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, YES);
    }
    return ok;
}

// ─── 摇一摇跳转拦截 ─────────────────────────────────────────────────────────
// 与「启动广告备用跳过」/「列表占位自愈」同一套开关形态：root 总开关 + 单 App 覆盖，
// 默认开启（广告传感器不启动，App 自己的摇动功能不受影响）。

BOOL FLEXingGetShakeJumpGuardEnabled(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSNumber *value = preferences[kShakeJumpGuard];
    // 默认关闭。1.7.8 曾默认开启，但它会替换广告类里「带通用动词」的方法，
    // 在部分 App 上会打乱广告视图的生命周期（广告反复重建 / 该屏蔽的又冒出来）。
    // 现在改为「名单命中 + 用户显式打开」才生效，默认不碰任何 App。
    return [value respondsToSelector:@selector(boolValue)] ? value.boolValue : NO;
}

NSNumber *FLEXingGetShakeJumpGuardOverride(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
    id value = _appDict(bundleIdentifier)[kShakeJumpGuard];
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}

BOOL FLEXingIsShakeJumpGuardEnabledForBundle(NSString *bundleIdentifier) {
    NSNumber *override = FLEXingGetShakeJumpGuardOverride(bundleIdentifier);
    if (override) return override.boolValue;
    return FLEXingGetShakeJumpGuardEnabled();
}

BOOL FLEXingSaveShakeJumpGuardEnabled(BOOL enabled) {
    return _saveRootKey(kShakeJumpGuard, @(enabled));
}

BOOL FLEXingSaveShakeJumpGuardOverride(NSString *bundleIdentifier, BOOL enabled) {
    if (bundleIdentifier.length == 0) return NO;
    return _saveBundleKey(bundleIdentifier, kShakeJumpGuard, @(enabled));
}

BOOL FLEXingClearShakeJumpGuardOverride(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return NO;
    NSMutableDictionary *prefs = FLEXingLoadMutablePreferences();
    NSMutableDictionary *apps = prefs[kApplicationsKey];
    if (![apps isKindOfClass:NSDictionary.class]) return YES; // 本就没有覆盖
    NSMutableDictionary *app = [apps[bundleIdentifier] mutableCopy];
    if (!app || ![app objectForKey:kShakeJumpGuard]) return YES;
    [app removeObjectForKey:kShakeJumpGuard];
    NSMutableDictionary *mutableApps = [apps mutableCopy];
    mutableApps[bundleIdentifier] = app;
    prefs[kApplicationsKey] = mutableApps;

    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:prefs
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0 error:&err];
    if (!data) return NO;
    BOOL ok = [data writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (ok) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, YES);
    }
    return ok;
}

// ─── 摇一摇拦截「适用 App 名单」──────────────────────────────────────────────

NSArray<NSString *> *FLEXingShakeGuardApps(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    id value = preferences[kShakeGuardApps];
    if (![value isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (id item in (NSArray *)value) {
        if ([item isKindOfClass:NSString.class] && [item length] > 0) [result addObject:item];
    }
    return [result copy];
}

BOOL FLEXingIsShakeGuardAppListed(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return NO;
    return [FLEXingShakeGuardApps() containsObject:bundleIdentifier];
}

BOOL FLEXingSetShakeGuardAppListed(NSString *bundleIdentifier, BOOL listed) {
    if (bundleIdentifier.length == 0) return NO;
    NSMutableArray<NSString *> *apps = [FLEXingShakeGuardApps() mutableCopy] ?: [NSMutableArray array];
    BOOL contains = [apps containsObject:bundleIdentifier];
    if (listed == contains) return YES;
    if (listed) [apps addObject:bundleIdentifier];
    else [apps removeObject:bundleIdentifier];
    return _saveRootKey(kShakeGuardApps, [apps copy]);
}

// ─── 可读描述 ─────────────────────────────────────────────────────────────────

NSString *FLEXingHookEngineName(FLEXingHookEngine engine) {
    switch (engine) {
        case FLEXingHookEngineAll:      return @"全部（L1+L2+L3）";
        case FLEXingHookEngineFlex3:    return @"方式一：Flex3式（仅方法层 L1）";
        case FLEXingHookEngineViewOnly: return @"方式二：视图层（仅 L2/L3）";
        default:                        return @"未知";
    }
}

NSString *FLEXingExplorerLoadTriggerName(FLEXingExplorerLoadTrigger trigger) {
    switch (trigger) {
        case FLEXingExplorerLoadTriggerWindowReady: return @"App 界面就绪时（推荐）";
        case FLEXingExplorerLoadTriggerGesture:     return @"首次手势触发时（更隐蔽）";
        default:                                    return @"未知";
    }
}

NSString *FLEXingHookEngineShortName(FLEXingHookEngine engine) {
    switch (engine) {
        case FLEXingHookEngineAll:      return @"全部";
        case FLEXingHookEngineFlex3:    return @"仅方法层";
        case FLEXingHookEngineViewOnly: return @"仅视图层";
        default:                        return @"未知";
    }
}

NSString *FLEXingExplorerLoadTriggerShortName(FLEXingExplorerLoadTrigger trigger) {
    switch (trigger) {
        case FLEXingExplorerLoadTriggerWindowReady: return @"界面就绪";
        case FLEXingExplorerLoadTriggerGesture:     return @"手势触发";
        default:                                    return @"未知";
    }
}
