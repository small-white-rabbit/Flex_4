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
