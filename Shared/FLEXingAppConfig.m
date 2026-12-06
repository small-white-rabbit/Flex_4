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
