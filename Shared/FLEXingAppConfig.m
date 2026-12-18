//
//  FLEXingAppConfig.m
//  FlexPatch
//
//  所有读写都经过 FLEXingConfig 的 plist 路径，不另建文件。
//  向后兼容：字段不存在时从 Enabled 推导默认值。
//

#import "FLEXingAppConfig.h"
#import "FLEXingConfig.h"
#import "FLEXingExternalAdLexicon.h"

// plist key 常量（新增字段）
static NSString * const kPatchesEnabled        = @"PatchesEnabled";
static NSString * const kExplorerEnabled       = @"ExplorerEnabled";
static NSString * const kHookEngine            = @"HookEngine";
static NSString * const kExplorerLoadTrigger   = @"ExplorerLoadTrigger";
static NSString * const kApplicationsKey       = @"Applications";
static NSString * const kDefaultHookEngine     = @"DefaultHookEngine";
static NSString * const kDefaultLoadTrigger    = @"DefaultExplorerLoadTrigger";
// 启动广告备用跳过：只有 Applications[bundleID] 级开关，没有 root 总开关。
static NSString * const kAdSkipFallback         = @"AdSkipFallbackEnabled";
static NSString * const kAdSkipFallbackUpdated  = @"AdSkipFallbackUpdated";
// 注入进程写不了共享 Preferences（沙盒）：探索页快捷开关的覆盖记录落在目标 App 容器里。
// 记录字段：Bundle / Enabled / Updated；与共享 override 按 Updated 时间戳取新者生效。
static NSString * const FLEXingAdSkipOverrideFile =
    @"com.github.devnoname120.flexing.adskipoverride.plist";
static NSString * const kAdSkipOverrideBundle  = @"Bundle";
static NSString * const kAdSkipOverrideEnabled = @"Enabled";
static NSString * const kAdSkipOverrideUpdated = @"Updated";
static NSString * const kAdSkipOverrideCleared = @"Cleared"; // 注入侧「恢复默认」标记（共享 override 清不掉时按时间戳压住它）
// 自定义域名拦截：root 级名单 + 总开关。默认空名单、关闭。
static NSString * const kCustomBlockedHosts     = @"CustomBlockedHosts";
static NSString * const kCustomDomainBlock      = @"CustomDomainBlockEnabled";
// 启动广告跳过位置记忆：历史记录表 + 明细（明细落在目标 App 容器）。
static NSString * const kAdSkipLearnedPoints    = @"AdSkipLearnedPoints";
// 列表占位自愈（F6）：只有 Applications[bundleID] 级开关。默认 YES。
static NSString * const kPlaceholderHeal        = @"PlaceholderHealEnabled";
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
NSString * const FLEXingAdSkipPointKeyHistory       = @"hist";
NSString * const FLEXingAdSkipPointKeyMemoryFires   = @"mf";
// 实现在「位置记忆」段末；FLEXingAdSkipLearnedPoint 定义在它前面，先声明避免隐式声明。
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
/// 写回就等于把用户所有配置（规则开关、占位自愈、跳过位置…）一次清空。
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
    // 读全量 → 改一个键 → 写全量必须作为整体串行，否则与其它线程/队列（如离开设置页
    // 时的 FLEXingSaveSettingsForBundle）并发会互相覆盖，丢掉刚开启的备用跳过等配置。
    BOOL ok = NO;
    @synchronized (FLEXingPreferencesTransactionLock()) {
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
        ok = [data writeToFile:FLEXingPreferencesPath() atomically:YES];
    }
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
    BOOL ok = NO;
    @synchronized (FLEXingPreferencesTransactionLock()) {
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
        ok = [data writeToFile:FLEXingPreferencesPath() atomically:YES];
    }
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

BOOL FLEXingIsBundleAdmittedForPatches(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return NO;
    // ─── 1.7.30：Force Open 不再等同于补丁授权 ────────────────────────────
    // Force Open 解决的是「FLEX 面板压不进这个 App」，而补丁授权解决的是
    // 「要不要在目标进程里装 hook、扫类表、收行高」。旧逻辑把两者合并，于是
    // 在 Force Open 列表里点过一次的 App 就永久准入 —— 用户之后把「去广告
    // 规则」开关关掉，它照样注入运行。实测中国移动就是在这个状态下（开关关闭、
    // 零规则）跑起了列表占位自愈，滚两下就崩。
    // 注意：历史 Force Open 勾选会写入 Enabled=YES，所以升级前勾选过、但没动过
    // 开关的 App 仍会走下面的 Enabled 兜底被准入。
    NSDictionary *app = _appDict(bundleIdentifier);
    // ─── 1.7.28：注入进程默认完全惰性 ───────────────────────────────────
    // 旧逻辑的问题：FLEXingIsPatchesEnabled 对「Applications 里没有条目」的
    // bundle 返回 YES，于是每个被注入的 UIKit 进程（菜鸟 / 静听 / 茄子 / 微信…）
    // 都会跑完整规则安装链，后台全类表扫描、hook、通知监听一个不少，即使
    // 用户从没在「应用加载」里勾选过它、也没有任何规则。1.7.28 的多 App
    // 启动闪退就是这个「默认放行」把风险扩散到全系统的。
    // 现在：没登记 = 没授权，%ctor 直接 return，连 libFLEX 都不 dlopen。
    if (app.count == 0) return NO;

    id patches = app[kPatchesEnabled];
    if ([patches respondsToSelector:@selector(boolValue)]) return [patches boolValue];

    // 没有单独的 PatchesEnabled 时，以「应用加载」的勾选为准。
    id enabled = app[@"Enabled"];
    if ([enabled respondsToSelector:@selector(boolValue)]) return [enabled boolValue];
    return NO;
}

BOOL FLEXingIsExplorerEnabled(NSString *bundleIdentifier) {
    NSDictionary *app = _appDict(bundleIdentifier);
    if (app[kExplorerEnabled]) return [app[kExplorerEnabled] boolValue];
    return FLEXingIsBundleEnabled(bundleIdentifier);
}

/// 准入来源（诊断用）：把「为什么这个 App 被准入 / 被拒绝」写进 trace，
/// 下次再看到「开关明明是关的却还在注入」，一眼定位是哪道闸门开的。
NSString *FLEXingPatchesAdmissionReason(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return @"no-bundle-id";
    NSDictionary *app = _appDict(bundleIdentifier);
    if (app.count == 0) return @"denied:no-entry";
    id patches = app[kPatchesEnabled];
    if ([patches respondsToSelector:@selector(boolValue)]) {
        return [patches boolValue] ? @"granted:PatchesEnabled" : @"denied:PatchesEnabled=NO";
    }
    id enabled = app[@"Enabled"];
    if ([enabled respondsToSelector:@selector(boolValue)]) {
        return [enabled boolValue] ? @"granted:Enabled(fallback)" : @"denied:Enabled=NO";
    }
    return @"denied:no-explicit-permission";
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

// ─── 启动广告备用跳过（按 App 开关，跨进程共享）───────────────────────────────
// 它比「识别到广告直接隐藏」慢一层，只作为可选备用路径，且绝不落盘成常驻规则。

/// 目标 App 容器里的备用跳过覆盖记录（探索页快捷开关在注入沙盒里只能写这里）。
/// 管理 App 下会扫全部可见容器，注入进程下只扫本进程容器（同一份代码）。
static NSDictionary *_adSkipContainerOverrideRecord(NSString *bundleIdentifier) {
    NSDictionary *best = nil;
    double bestTS = -1.0;
    for (NSString *path in FLEXingAppContainerPreferencePaths(FLEXingAdSkipOverrideFile)) {
        NSDictionary *rec = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![rec isKindOfClass:NSDictionary.class]) continue;
        NSString *owner = rec[kAdSkipOverrideBundle];
        if (![owner isKindOfClass:NSString.class] || ![owner isEqualToString:bundleIdentifier]) continue;
        BOOL cleared = [rec[kAdSkipOverrideCleared] boolValue];
        if (!cleared && ![rec[kAdSkipOverrideEnabled] isKindOfClass:NSNumber.class]) continue;
        double ts = [rec[kAdSkipOverrideUpdated] respondsToSelector:@selector(doubleValue)]
            ? [rec[kAdSkipOverrideUpdated] doubleValue] : 0.0;
        if (!best || ts >= bestTS) { best = rec; bestTS = ts; }
    }
    return best;
}

static BOOL _adSkipWriteContainerRecord(NSString *bundleIdentifier, NSDictionary *fields) {
    NSString *path = FLEXingAppContainerPreferencePaths(FLEXingAdSkipOverrideFile).firstObject;
    if (![fields isKindOfClass:NSDictionary.class] || fields.count == 0 || path.length == 0) return NO;
    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableDictionary *rec = [fields mutableCopy];
    rec[kAdSkipOverrideBundle]  = bundleIdentifier;
    rec[kAdSkipOverrideUpdated] = @([NSDate date].timeIntervalSince1970);
    BOOL ok = [rec writeToFile:path atomically:YES];
    if (ok) {
        [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @(0644)}
                                        ofItemAtPath:path error:nil];
    }
    return ok;
}

static BOOL _adSkipWriteContainerOverride(NSString *bundleIdentifier, BOOL enabled) {
    return _adSkipWriteContainerRecord(bundleIdentifier, @{kAdSkipOverrideEnabled: @(enabled)});
}

static BOOL _adSkipWriteContainerClear(NSString *bundleIdentifier) {
    return _adSkipWriteContainerRecord(bundleIdentifier, @{kAdSkipOverrideCleared: @YES});
}

/// 删除容器里的覆盖记录（注入进程只有本容器；管理 App 会扫全部容器，用于「恢复默认」）。
static void _adSkipRemoveContainerOverrides(NSString *bundleIdentifier) {
    for (NSString *path in FLEXingAppContainerPreferencePaths(FLEXingAdSkipOverrideFile)) {
        NSDictionary *rec = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![rec isKindOfClass:NSDictionary.class]) continue;
        NSString *owner = rec[kAdSkipOverrideBundle];
        if (![owner isKindOfClass:NSString.class] || ![owner isEqualToString:bundleIdentifier]) continue;
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
}

NSNumber *FLEXingGetAdSkipFallbackOverride(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
    NSDictionary *app = _appDict(bundleIdentifier);
    NSNumber *shared = [app[kAdSkipFallback] isKindOfClass:NSNumber.class] ? app[kAdSkipFallback] : nil;
    double sharedTS = [app[kAdSkipFallbackUpdated] respondsToSelector:@selector(doubleValue)]
        ? [app[kAdSkipFallbackUpdated] doubleValue] : 0.0;

    // 探索页快捷开关只能把覆盖写进目标 App 容器（注入进程写共享 plist 必失败）；
    // 管理 App 写共享 override 时带 Updated 时间戳，两边按时间戳取新者生效。
    NSDictionary *containerRec = _adSkipContainerOverrideRecord(bundleIdentifier);
    if (containerRec) {
        double containerTS = [containerRec[kAdSkipOverrideUpdated] respondsToSelector:@selector(doubleValue)]
            ? [containerRec[kAdSkipOverrideUpdated] doubleValue] : 0.0;
        if (!shared || containerTS > sharedTS) {
            if ([containerRec[kAdSkipOverrideCleared] boolValue]) return nil;
            return containerRec[kAdSkipOverrideEnabled];
        }
    }
    return shared;
}

BOOL FLEXingIsAdSkipFallbackEnabledForBundle(NSString *bundleIdentifier) {
    NSNumber *override = FLEXingGetAdSkipFallbackOverride(bundleIdentifier);
    if (override) return override.boolValue;
    // 2026-12-09（方案 §3「开关口径」）：外部情报库里有本 App 开屏预防条目的，
    // 「开屏处理」默认开；用户在单 App 设置里显式关闭（override=NO）仍然优先。
    return FLEXingExternalLexiconHasSplashRulesForBundle(bundleIdentifier);
}

// ─── 启动广告跳过位置记忆 ──────────────────────────────────────────────────────
// 注入进程写不了共享 Preferences（见 FLEXingConfig.m 的 trace 落盘注释），因此记录
// 落在目标 App 自己的数据容器 Library/Preferences 下——读写都在同一进程，永远可靠。
// 关闭单 App 开关时由管理 App 扫描全部容器文件删除该 App 的记录；不再有「清除时刻
// 令牌」那套跨进程同步，记录生效与否只看坐标本身是否合法。

static NSString *_adSkipContainerPath(void) {
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                             NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return nil;
    return [[library stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:FLEXingAdSkipPointsFile];
}

/// 记录是否仍可用于抢跑：只要最新坐标合法即可。历史点（hist）与记忆抢跑计数（mf）
/// 由调用方自行解释，配置层不做淘汰。
static BOOL _adSkipRecordValid(NSDictionary *rec) {
    if (![rec isKindOfClass:NSDictionary.class]) return NO;
    NSNumber *nx = rec[FLEXingAdSkipPointKeyNX];
    NSNumber *ny = rec[FLEXingAdSkipPointKeyNY];
    if (![nx respondsToSelector:@selector(doubleValue)] ||
        ![ny respondsToSelector:@selector(doubleValue)]) return NO;
    double x = nx.doubleValue, y = ny.doubleValue;
    return x >= 0.0 && x <= 1.0 && y >= 0.0 && y <= 1.0;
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

NSUInteger FLEXingRegisterBundlesForPatches(NSArray<NSString *> *bundleIdentifiers) {
    if (bundleIdentifiers.count == 0) return 0;
    FLEXingBackupCorruptedPreferencesIfNeeded();
    NSMutableDictionary *prefs = FLEXingLoadMutablePreferences();
    NSMutableDictionary *apps = [prefs[kApplicationsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (![apps isKindOfClass:NSMutableDictionary.class]) apps = [NSMutableDictionary dictionary];

    NSUInteger added = 0;
    NSTimeInterval now = [NSDate.date timeIntervalSince1970];
    for (NSString *bundleID in bundleIdentifiers) {
        if (![bundleID isKindOfClass:NSString.class] || bundleID.length == 0) continue;
        NSDictionary *existing = apps[bundleID];
        if ([existing isKindOfClass:NSDictionary.class] && existing.count > 0) continue;
        // 只补「显式授权」，不擅自打开 FLEX 面板（Enabled/AutoShow 保持 NO），
        // 这样升级后规则继续生效，调试面板的行为也不变。
        apps[bundleID] = @{
            @"Enabled": @NO,
            @"AutoShow": @NO,
            @"PatchesEnabled": @YES,
            @"Adjustments": @"",
            @"Updated": @(now + (double)added),
        };
        added++;
    }
    if (added == 0) return 0;

    prefs[kApplicationsKey] = apps;
    BOOL ok = _adSkipWriteShared(prefs);
    NSLog(@"[FlexPatch] 显式准入迁移：补登记 %lu 个有规则的 App（只补不覆盖）%@",
          (unsigned long)added, ok ? @"" : @"（写盘失败）");
    return ok ? added : 0;
}

NSDictionary *FLEXingAdSkipLearnedPoint(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
    // 关键修复：学习记录由注入进程写在「目标 App 的数据容器」里，管理 App 自己
    // 的容器没有。旧实现只查共享 plist + 本进程容器，导致独立 App 的单 App 设置页
    // 永远显示「未学习」（共享写入在沙盒里通常失败）。统一走全容器汇总。
    NSDictionary *rec = _adSkipAllRecords()[bundleIdentifier];
    return _adSkipRecordValid(rec) ? rec : nil;
}

BOOL FLEXingSaveAdSkipLearnedPoint(NSString *bundleIdentifier, NSDictionary *record) {
    if (bundleIdentifier.length == 0 || ![record isKindOfClass:NSDictionary.class]) return NO;
    NSMutableDictionary *rec = [record mutableCopy];
    if (![rec[FLEXingAdSkipPointKeyTime] respondsToSelector:@selector(doubleValue)]) {
        rec[FLEXingAdSkipPointKeyTime] = @([NSDate date].timeIntervalSince1970);
    }

    // 只写本进程容器。绝不 read-modify-write 共享 plist：注入进程拿到的是旧快照，
    // 一旦写成功会把管理 App 刚写入的配置整体覆盖回去，属于「影响原有功能」。
    // 管理 App 现在会扫全部容器，共享表只作历史兼容读取。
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

BOOL FLEXingClearAdSkipLearnedPoint(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return NO;
    // 1) 共享表里的历史记录（旧版本写入路径）一并删掉，避免容器已删除、共享快照
    //    却把旧坐标带回来。不是每条记录都还在共享表里，所以「本来就没有」不算失败。
    //    与其它偏好写入共用事务锁，避免扫描容器期间被其他线程写偏好覆盖。
    BOOL ok = YES;
    @synchronized (FLEXingPreferencesTransactionLock()) {
        NSMutableDictionary *prefs = FLEXingLoadMutablePreferences();
        NSMutableDictionary *shared = [prefs[kAdSkipLearnedPoints] mutableCopy];
        BOOL sharedChanged = NO;
        if ([shared isKindOfClass:NSMutableDictionary.class] && shared[bundleIdentifier]) {
            [shared removeObjectForKey:bundleIdentifier];
            sharedChanged = YES;
            if (shared.count) prefs[kAdSkipLearnedPoints] = shared;
            else [prefs removeObjectForKey:kAdSkipLearnedPoints];
        }
        ok = sharedChanged ? _adSkipWriteShared(prefs) : YES;
    }

    // 2) 学习记录落在各 App 容器里：逐个容器文件删掉这个 bundle 的键。
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *path in FLEXingAppContainerPreferencePaths(FLEXingAdSkipPointsFile)) {
        NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![file isKindOfClass:NSDictionary.class] || !file[bundleIdentifier]) continue;
        NSMutableDictionary *mutable = [file mutableCopy];
        [mutable removeObjectForKey:bundleIdentifier];
        if (![mutable writeToFile:path atomically:YES]) ok = NO;
        [fm setAttributes:@{NSFilePosixPermissions: @(0644)} ofItemAtPath:path error:nil];
    }
    return ok;
}

/// 启动广告跳过位置记忆的候选文件路径（本进程容器 / 全部容器）。
static NSArray<NSString *> *_adSkipContainerPaths(void) {
    return FLEXingAppContainerPreferencePaths(FLEXingAdSkipPointsFile);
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

BOOL FLEXingSaveAdSkipFallbackOverride(NSString *bundleIdentifier, BOOL enabled) {
    if (bundleIdentifier.length == 0) return NO;
#ifdef FLEXING_MANAGER_APP
    // 管理 App：写共享配置并带上时间戳；读取侧与容器覆盖记录按时间戳比新旧。
    BOOL ok = NO;
    @synchronized (FLEXingPreferencesTransactionLock()) {
        ok = _saveBundleKey(bundleIdentifier, kAdSkipFallback, @(enabled));
        if (ok) {
            _saveBundleKey(bundleIdentifier, kAdSkipFallbackUpdated,
                           @([NSDate date].timeIntervalSince1970));
        }
    }
#else
    // 注入进程写共享 Preferences 会被沙盒拒绝（探索页快捷开关就属于这条路径）：
    // 改存本 App 容器覆盖文件，下次冷启动由 FLEXingGetAdSkipFallbackOverride 读回。
    BOOL ok = _adSkipWriteContainerOverride(bundleIdentifier, enabled);
#endif
    // 关闭即清除：不留旧坐标给下次冷启动，重新打开时从识别开始重新学习。
    if (!enabled) FLEXingClearAdSkipLearnedPoint(bundleIdentifier);
    return ok;
}

BOOL FLEXingClearAdSkipFallbackOverride(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return NO;
    BOOL ok = YES;
#ifdef FLEXING_MANAGER_APP
    BOOL sharedChanged = NO;
    @synchronized (FLEXingPreferencesTransactionLock()) {
        NSMutableDictionary *prefs = FLEXingLoadMutablePreferences();
        NSMutableDictionary *apps = prefs[kApplicationsKey];
        if ([apps isKindOfClass:NSDictionary.class]) {
            NSMutableDictionary *app = [apps[bundleIdentifier] mutableCopy];
            if (app && ([app objectForKey:kAdSkipFallback] || [app objectForKey:kAdSkipFallbackUpdated])) {
                [app removeObjectForKey:kAdSkipFallback];
                [app removeObjectForKey:kAdSkipFallbackUpdated];
                NSMutableDictionary *mutableApps = [apps mutableCopy];
                mutableApps[bundleIdentifier] = app;
                prefs[kApplicationsKey] = mutableApps;

                NSError *err = nil;
                NSData *data = [NSPropertyListSerialization dataWithPropertyList:prefs
                                                                          format:NSPropertyListBinaryFormat_v1_0
                                                                         options:0 error:&err];
                if (data) {
                    ok = [data writeToFile:FLEXingPreferencesPath() atomically:YES];
                    sharedChanged = ok;
                } else {
                    ok = NO;
                }
            }
        }
    }
    if (sharedChanged) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, YES);
    }
    // 容器覆盖记录一并清掉，避免「恢复默认」后旧容器记录按时间戳把值带回来。
    _adSkipRemoveContainerOverrides(bundleIdentifier);
#else
    // 注入进程清不掉共享 override：写一条更新的「已恢复默认」标记压住它。
    ok = _adSkipWriteContainerClear(bundleIdentifier);
#endif
    return ok;
}

// ─── 列表占位自愈（F6）───────────────────────────────────────────────────────
// 只有单 App 开关，没有全局总开关。未设置时默认开启，因为它的触发前提是
// 「整行确实什么都看不到」，收掉这行不会丢失任何用户可见内容。

NSNumber *FLEXingGetPlaceholderHealOverride(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
    id value = _appDict(bundleIdentifier)[kPlaceholderHeal];
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}

BOOL FLEXingIsPlaceholderHealEnabledForBundle(NSString *bundleIdentifier) {
    NSNumber *override = FLEXingGetPlaceholderHealOverride(bundleIdentifier);
    return override ? override.boolValue : YES;
}

BOOL FLEXingSavePlaceholderHealOverride(NSString *bundleIdentifier, BOOL enabled) {
    if (bundleIdentifier.length == 0) return NO;
    return _saveBundleKey(bundleIdentifier, kPlaceholderHeal, @(enabled));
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
