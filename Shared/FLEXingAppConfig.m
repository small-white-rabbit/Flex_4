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

// ─── 内部辅助 ─────────────────────────────────────────────────────────────────

static NSDictionary *_appDict(NSString *bundleID) {
    NSDictionary *prefs = FLEXingLoadPreferences();
    NSDictionary *apps  = prefs[kApplicationsKey];
    if (![apps isKindOfClass:NSDictionary.class]) return @{};
    NSDictionary *app = apps[bundleID];
    return [app isKindOfClass:NSDictionary.class] ? app : @{};
}

static BOOL _saveBundleKey(NSString *bundleID, NSString *key, id value) {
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

static NSInteger _adSkipGlobalToken(void) {
    id v = FLEXingLoadPreferences()[kAdSkipLearnedToken];
    return [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 0;
}

static NSInteger _adSkipAppToken(NSString *bundleID) {
    NSDictionary *tokens = FLEXingLoadPreferences()[kAdSkipLearnedTokens];
    if (![tokens isKindOfClass:NSDictionary.class]) return 0;
    id v = tokens[bundleID];
    return [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 0;
}

/// 记录是否仍可用于抢跑：坐标合法 + 两级重置令牌都还是保存时的值。
static BOOL _adSkipRecordValid(NSDictionary *rec, NSString *bundleID) {
    if (![rec isKindOfClass:NSDictionary.class]) return NO;
    NSNumber *nx = rec[FLEXingAdSkipPointKeyNX];
    NSNumber *ny = rec[FLEXingAdSkipPointKeyNY];
    if (![nx respondsToSelector:@selector(doubleValue)] ||
        ![ny respondsToSelector:@selector(doubleValue)]) return NO;
    double x = nx.doubleValue, y = ny.doubleValue;
    if (x < 0.0 || x > 1.0 || y < 0.0 || y > 1.0) return NO;
    id t = rec[kAdSkipPointToken], gt = rec[kAdSkipPointGlobalToken];
    NSInteger rt  = [t respondsToSelector:@selector(integerValue)]  ? [t integerValue]  : 0;
    NSInteger rgt = [gt respondsToSelector:@selector(integerValue)] ? [gt integerValue] : 0;
    return rt == _adSkipAppToken(bundleID) && rgt == _adSkipGlobalToken();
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
    NSDictionary *shared = _adSkipSharedRecords()[bundleIdentifier];
    NSDictionary *local  = _adSkipLocalRecords()[bundleIdentifier];
    BOOL sharedOK = _adSkipRecordValid(shared, bundleIdentifier);
    BOOL localOK  = _adSkipRecordValid(local, bundleIdentifier);
    if (!sharedOK && !localOK) return nil;
    if (sharedOK && !localOK) return shared;
    if (localOK && !sharedOK) return local;
    // 都有效时取更新时间更近的一条（容器记录通常更贴近本进程最近一次成功）。
    id a = local[FLEXingAdSkipPointKeyTime], b = shared[FLEXingAdSkipPointKeyTime];
    double ta = [a respondsToSelector:@selector(doubleValue)] ? [a doubleValue] : 0;
    double tb = [b respondsToSelector:@selector(doubleValue)] ? [b doubleValue] : 0;
    return ta >= tb ? local : shared;
}

BOOL FLEXingSaveAdSkipLearnedPoint(NSString *bundleIdentifier, NSDictionary *record) {
    if (bundleIdentifier.length == 0 || ![record isKindOfClass:NSDictionary.class]) return NO;
    NSMutableDictionary *rec = [record mutableCopy];
    rec[kAdSkipPointToken]       = @(_adSkipAppToken(bundleIdentifier));
    rec[kAdSkipPointGlobalToken] = @(_adSkipGlobalToken());

    BOOL anyOK = NO;
    // ① 本进程容器：注入进程唯一保证可写的位置。
    NSString *path = _adSkipContainerPath();
    if (path.length > 0) {
        NSString *dir = [path stringByDeletingLastPathComponent];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSMutableDictionary *local = [_adSkipLocalRecords() mutableCopy] ?: [NSMutableDictionary dictionary];
        local[bundleIdentifier] = rec;
        if ([local writeToFile:path atomically:YES]) {
            anyOK = YES;
            // 放开权限，让有 no-sandbox 权限的管理 App 能扫到这份记录。
            [fm setAttributes:@{NSFilePosixPermissions: @(0644)} ofItemAtPath:path error:nil];
            [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:dir error:nil];
        }
    }
    // ② 共享 plist：best-effort。写成功时管理 App 能直接显示统计并直接删记录；
    //    注入进程被沙盒拒绝也没关系，容器记录 + 重置令牌机制照样完整生效。
    NSMutableDictionary *prefs = FLEXingLoadMutablePreferences();
    NSMutableDictionary *shared = [prefs[kAdSkipLearnedPoints] mutableCopy] ?: [NSMutableDictionary dictionary];
    shared[bundleIdentifier] = rec;
    prefs[kAdSkipLearnedPoints] = shared;
    if (_adSkipWriteShared(prefs)) anyOK = YES;
    return anyOK;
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
    NSInteger t = [tokens[bundleIdentifier] respondsToSelector:@selector(integerValue)]
        ? [tokens[bundleIdentifier] integerValue] : 0;
    tokens[bundleIdentifier] = @(t + 1);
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
    prefs[kAdSkipLearnedToken] = @(_adSkipGlobalToken() + 1);
    [prefs removeObjectForKey:kAdSkipLearnedPoints];
    _adSkipClearLocalRecords(YES, nil);
    return _adSkipWriteShared(prefs);
}

/// 管理 App 编译期带 FLEXING_MANAGER_APP 且有 no-sandbox 权限，扫描全部数据容器汇总；
/// 注入进程只看到共享 plist + 自己的容器，双方读到的有效记录集合一致（令牌校验统一）。
static NSDictionary<NSString *, NSDictionary *> *_adSkipAllRecords(void) {
    NSMutableDictionary *all = [NSMutableDictionary dictionary];
    NSDictionary *shared = _adSkipSharedRecords();
    if (shared) [all addEntriesFromDictionary:shared];
    NSDictionary *local = _adSkipLocalRecords();
    if (local) [all addEntriesFromDictionary:local];
#ifdef FLEXING_MANAGER_APP
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *relative = [@"Library/Preferences" stringByAppendingPathComponent:FLEXingAdSkipPointsFile];
    NSArray<NSString *> *roots = @[@"/var/mobile/Containers/Data/Application",
                                   @"/private/var/mobile/Containers/Data/Application"];
    for (NSString *root in roots) {
        NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:root error:nil] ?: @[];
        for (NSString *child in children) {
            NSString *p = [[root stringByAppendingPathComponent:child]
                           stringByAppendingPathComponent:relative];
            NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
            if (![d isKindOfClass:NSDictionary.class]) continue;
            for (NSString *k in d) if (!all[k]) all[k] = d[k];
        }
    }
#endif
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
    if (!rec) return @"未学习：下次成功跳过后自动记录坐标";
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
