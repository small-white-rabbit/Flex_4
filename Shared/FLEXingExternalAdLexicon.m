//
//  FLEXingExternalAdLexicon.m
//  FlexPatch — 外部情报库实现（只读查表）
//

#import "FLEXingExternalAdLexicon.h"
#import <mach-o/dyld.h>

typedef struct { const char *a; const char *b; } FLEXingExtPair;
typedef struct { const char *bundle; const char *cls; const char *sel; int kind; } FLEXingExtSplashEntry;
typedef struct { const char *bundle; const char *cls; const char *sel; const char *keys; const char *kinds; } FLEXingExtFilterEntry;

#include "FLEXingExternalAdLexicon.inc"

/// 默认不内嵌第三方情报；所有外部情报必须由用户显式导入。
static const NSInteger kFLEXingExtEmbeddedVersion = 0;
static NSDictionary *gExtOverride;
static NSString *gExtOverridePath;
static NSInteger gExtGeneration = 0;
static dispatch_once_t gExtLoadOnce;
static NSObject *FLEXingExtLockObject(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

NSString *FLEXingExternalLexiconOverridePath(void) {
    NSString *library = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    if (library.length == 0) return nil;
    return [[library stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:@"flexing.externalrules.plist"];
}

static NSString *FLEXingExtExecutionEnabledKey(void) {
    return @"FLEXingExternalLexiconExecutableRulesEnabled";
}

BOOL FLEXingExternalLexiconExecutableRulesEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:FLEXingExtExecutionEnabledKey()];
}

void FLEXingExternalLexiconSetExecutableRulesEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:FLEXingExtExecutionEnabledKey()];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

static NSError *FLEXingExtImportError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"FLEXingExternalAdLexicon" code:code
                            userInfo:@{NSLocalizedDescriptionKey: message ?: @"外部情报导入失败"}];
}

/// v2 规则是否与广告识别相关。插件常把广告管理器 / 插入器 / 配置类标成
/// 「界面净化」或「其他」，只认「广告」tag 会把红果这类关键类全部丢掉；
/// 这里放宽到类名 / selector 命中广告语义词。注意：放宽只影响「类名先验」，
/// 这些类仍然只作为候选展示，不会自动变成可执行规则。
static BOOL FLEXingExtRuleLooksAdRelated(NSDictionary *entry) {
    NSArray *tags = [entry[@"tags"] isKindOfClass:NSArray.class] ? entry[@"tags"] : @[];
    if ([tags containsObject:@"广告"]) return YES;
    NSString *cls = [entry[@"cls"] isKindOfClass:NSString.class] ? entry[@"cls"] : @"";
    NSString *sel = [entry[@"sel"] isKindOfClass:NSString.class] ? entry[@"sel"] : @"";
    NSString *lower = [[NSString stringWithFormat:@"%@ %@", cls, sel] lowercaseString];
    if (lower.length == 0) return NO;
    NSArray<NSString *> *tokens = @[
        @"advert", @"admanager", @"adconfig", @"adinsert", @"adloader", @"adrequest",
        @"adservice", @"adplayer", @"adview", @"adbanner", @"adsdk", @"adunit",
        @"adslot", @"adinspire", @"adimpression", @"storyad", @"readingad",
        @"nativead", @"feedad", @"splashad",
    ];
    for (NSString *token in tokens) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

static NSDictionary *FLEXingExtNormalizeImportedData(NSDictionary *source, NSError **error) {
    if (![source isKindOfClass:NSDictionary.class]) {
        if (error) *error = FLEXingExtImportError(1, @"文件根节点必须是字典对象。");
        return nil;
    }
    NSString *schema = [source[@"schema"] isKindOfClass:NSString.class] ? source[@"schema"] : @"";
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if ([schema isEqualToString:@"FLEXing.ExternalAdRules/v2"]) {
        // 原始提取 JSON 只导入广告类 / 数据层模板；不导入第三方插件开关、越狱检测、
        // 破解与会员逻辑，也不把无法可靠判定的 selector 自动变成可执行规则。
        NSMutableSet<NSString *> *sdkClasses = [NSMutableSet set];
        NSDictionary *lexicon = [source[@"classLexicon"] isKindOfClass:NSDictionary.class]
            ? source[@"classLexicon"] : @{};
        for (NSString *group in lexicon) {
            if ([group containsString:@"自研广告"] || ![lexicon[group] isKindOfClass:NSDictionary.class]) continue;
            for (id className in [lexicon[group] allKeys]) {
                if ([className isKindOfClass:NSString.class] && [className length] > 0) {
                    [sdkClasses addObject:className];
                }
            }
        }
        NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *apps = [NSMutableDictionary dictionary];
        for (NSDictionary *entry in ([source[@"rules"] isKindOfClass:NSArray.class] ? source[@"rules"] : @[])) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            NSArray *tags = [entry[@"tags"] isKindOfClass:NSArray.class] ? entry[@"tags"] : @[];
            if (![tags containsObject:@"广告"] && !FLEXingExtRuleLooksAdRelated(entry)) continue;
            NSString *cls = [entry[@"cls"] isKindOfClass:NSString.class] ? entry[@"cls"] : @"";
            if (cls.length == 0) continue;
            NSArray *bundles = [entry[@"bundles"] isKindOfClass:NSArray.class] ? entry[@"bundles"] : @[];
            for (id bundle in bundles) {
                if (![bundle isKindOfClass:NSString.class] || [bundle length] == 0) continue;
                NSMutableSet *set = apps[bundle] ?: (apps[bundle] = [NSMutableSet set]);
                [set addObject:cls];
            }
        }
        NSDictionary *hongguo = [source[@"hongguofn"] isKindOfClass:NSDictionary.class]
            ? source[@"hongguofn"] : @{};
        NSString *hongguoBundle = [hongguo[@"bundle"] isKindOfClass:NSString.class]
            ? hongguo[@"bundle"] : @"";
        if (hongguoBundle.length > 0) {
            NSMutableSet *set = apps[hongguoBundle] ?: (apps[hongguoBundle] = [NSMutableSet set]);
            for (id cls in ([hongguo[@"adClasses"] isKindOfClass:NSArray.class] ? hongguo[@"adClasses"] : @[])) {
                if ([cls isKindOfClass:NSString.class] && [cls length] > 0) [set addObject:cls];
            }
        }
        NSMutableArray *filters = [NSMutableArray array];
        for (NSDictionary *entry in ([source[@"dataFilters"] isKindOfClass:NSArray.class] ? source[@"dataFilters"] : @[])) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            NSString *cls = [entry[@"cls"] isKindOfClass:NSString.class] ? entry[@"cls"] : @"";
            NSString *sel = [entry[@"sel"] isKindOfClass:NSString.class] ? entry[@"sel"] : @"";
            NSDictionary *conds = [entry[@"conds"] isKindOfClass:NSDictionary.class] ? entry[@"conds"] : @{};
            NSArray *bundles = [entry[@"bundles"] isKindOfClass:NSArray.class] ? entry[@"bundles"] : @[];
            if (cls.length == 0 || sel.length == 0) continue;
            NSArray *keyArray = [conds[@"keys"] isKindOfClass:NSArray.class] ? conds[@"keys"] : @[];
            NSArray *itemClassArray = [conds[@"isKindOf"] isKindOfClass:NSArray.class] ? conds[@"isKindOf"] : @[];
            NSString *keys = [keyArray componentsJoinedByString:@","];
            NSString *itemClasses = [itemClassArray componentsJoinedByString:@","];
            for (id bundle in bundles) {
                if (![bundle isKindOfClass:NSString.class] || [bundle length] == 0) continue;
                [filters addObject:@{@"bundle": bundle, @"class": cls, @"selector": sel,
                                     @"keys": keys, @"itemClasses": itemClasses}];
            }
        }
        NSMutableArray *adConfigKeys = [NSMutableArray array];
        for (id keyEntry in ([hongguo[@"adConfigKeys"] isKindOfClass:NSArray.class] ? hongguo[@"adConfigKeys"] : @[])) {
            if (hongguoBundle.length == 0) break;
            if ([keyEntry isKindOfClass:NSString.class] && [keyEntry length] > 0) {
                [adConfigKeys addObject:@{@"bundle": hongguoBundle, @"key": keyEntry}];
                continue;
            }
            if (![keyEntry isKindOfClass:NSDictionary.class]) continue;
            NSString *key = [keyEntry[@"key"] isKindOfClass:NSString.class] ? keyEntry[@"key"] : @"";
            NSString *path = [keyEntry[@"path"] isKindOfClass:NSString.class] ? keyEntry[@"path"] : @"";
            if (key.length == 0 && path.length == 0) continue;
            NSMutableDictionary *item = [NSMutableDictionary dictionary];
            item[@"bundle"] = hongguoBundle;
            if (key.length > 0) item[@"key"] = key;
            if (path.length > 0) item[@"path"] = path;
            NSString *expectedType = keyEntry[@"expectedType"];
            if ([expectedType isKindOfClass:NSString.class] && expectedType.length > 0) {
                item[@"expectedType"] = expectedType;
            }
            id replacement = keyEntry[@"replacement"];
            if (replacement && ![replacement isKindOfClass:NSNull.class]) {
                item[@"replacement"] = replacement;
            }
            [adConfigKeys addObject:item];
        }
        NSMutableDictionary *appStrings = [NSMutableDictionary dictionary];
        for (NSString *bundle in apps) appStrings[bundle] = [[apps[bundle] allObjects] sortedArrayUsingSelector:@selector(compare:)];
        out[@"schema"] = @"FLEXing.ExternalAdLexicon/v1";
        out[@"version"] = @1;
        out[@"sdkClasses"] = [[sdkClasses allObjects] sortedArrayUsingSelector:@selector(compare:)];
        out[@"apps"] = appStrings;
        out[@"filters"] = filters;
        out[@"adConfigKeys"] = adConfigKeys;
    } else {
        out = [source mutableCopy];
        if (![out[@"schema"] isKindOfClass:NSString.class]) out[@"schema"] = @"FLEXing.ExternalAdLexicon/v1";
        if (![out[@"version"] isKindOfClass:NSNumber.class]) out[@"version"] = @1;
    }

    NSArray *sdk = [out[@"sdkClasses"] isKindOfClass:NSArray.class] ? out[@"sdkClasses"] : @[];
    NSDictionary *apps = [out[@"apps"] isKindOfClass:NSDictionary.class] ? out[@"apps"] : @{};
    NSArray *splash = [out[@"splash"] isKindOfClass:NSArray.class] ? out[@"splash"] : @[];
    NSArray *strong = [out[@"strong"] isKindOfClass:NSArray.class] ? out[@"strong"] : @[];
    NSArray *filters = [out[@"filters"] isKindOfClass:NSArray.class] ? out[@"filters"] : @[];
    NSArray *keys = [out[@"adConfigKeys"] isKindOfClass:NSArray.class] ? out[@"adConfigKeys"] : @[];
    BOOL hasApps = NO;
    for (id value in apps.allValues) if ([value isKindOfClass:NSArray.class] && [value count] > 0) { hasApps = YES; break; }
    if (sdk.count == 0 && !hasApps && splash.count == 0 && strong.count == 0 && filters.count == 0 && keys.count == 0) {
        if (error) *error = FLEXingExtImportError(2, @"没有可用情报：至少需要 SDK 类、App 专属类、开屏方法、数据层模板或配置键之一。");
        return nil;
    }
    NSInteger version = [out[@"version"] integerValue];
    if (version <= kFLEXingExtEmbeddedVersion) out[@"version"] = @(kFLEXingExtEmbeddedVersion + 1);
    return [out copy];
}

BOOL FLEXingExternalLexiconImportData(NSDictionary *data, NSError **error) {
    NSError *validationError = nil;
    NSDictionary *normalized = FLEXingExtNormalizeImportedData(data, &validationError);
    if (!normalized) { if (error) *error = validationError; return NO; }
    NSString *path = FLEXingExternalLexiconOverridePath();
    if (path.length == 0) {
        if (error) *error = FLEXingExtImportError(3, @"无法确定当前 App 容器路径。");
        return NO;
    }
    NSString *directory = [path stringByDeletingLastPathComponent];
    NSError *directoryError = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:directory
                                   withIntermediateDirectories:YES attributes:nil error:&directoryError]) {
        if (error) *error = directoryError ?: FLEXingExtImportError(4, @"无法创建情报库目录。");
        return NO;
    }
    if (![normalized writeToFile:path atomically:YES]) {
        if (error) *error = FLEXingExtImportError(5, @"写入外部情报库失败。");
        return NO;
    }
    if (!FLEXingExternalLexiconReloadOverride()) {
        if (error) *error = FLEXingExtImportError(6, @"文件已写入，但重新加载失败；请检查数据格式。");
        return NO;
    }
    FLEXingExternalLexiconSetExecutableRulesEnabled(NO);
    return YES;
}

BOOL FLEXingExternalLexiconReloadOverride(void) {
    NSString *path = FLEXingExternalLexiconOverridePath();
    if (path.length == 0) return NO;
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![d isKindOfClass:NSDictionary.class]) {
        @synchronized (FLEXingExtLockObject()) {
            if (gExtOverride) { gExtOverride = nil; gExtOverridePath = nil; gExtGeneration++; }
        }
        return NO;
    }
    // 版本与完整性校验：默认无内嵌表；导入内容至少要有一个有效情报类别。
    NSError *validationError = nil;
    NSDictionary *validated = FLEXingExtNormalizeImportedData(d, &validationError);
    if (!validated || [validated[@"version"] integerValue] <= kFLEXingExtEmbeddedVersion) return NO;
    d = validated;
    @synchronized (FLEXingExtLockObject()) {
        gExtOverride = [d copy];
        gExtOverridePath = path;
        gExtGeneration++;
    }
    return YES;
}

static void FLEXingExtLoadOverrideOnce(void) {
    dispatch_once(&gExtLoadOnce, ^{ FLEXingExternalLexiconReloadOverride(); });
}

static NSString *FLEXingExtStr(const char *s) {
    return s ? ([NSString stringWithUTF8String:s] ?: @"") : @"";
}

/// 主可执行文件名：微信等插件只按 Executables 过滤，表里记作 "exe:WeChat"。
static NSString *FLEXingExtExecutableKey(void) {
    static NSString *key;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *exe = NSBundle.mainBundle.executablePath.lastPathComponent;
        key = exe.length > 0 ? [@"exe:" stringByAppendingString:exe] : @"";
    });
    return key;
}

static NSArray<NSString *> *FLEXingExtKeysForBundle(NSString *bundleID) {
    NSMutableArray *keys = [NSMutableArray array];
    if (bundleID.length > 0) [keys addObject:bundleID];
    NSString *exe = FLEXingExtExecutableKey();
    if (exe.length > 0 && [bundleID isEqualToString:NSBundle.mainBundle.bundleIdentifier ?: @""]) {
        [keys addObject:exe];
    }
    return keys;
}

static NSSet<NSString *> *FLEXingExtSDKSet(void) {
    static NSSet *set;
    static NSInteger builtGeneration = -1;
    FLEXingExtLoadOverrideOnce();
    if (set && builtGeneration == gExtGeneration) return set;
    NSMutableSet *s = [NSMutableSet set];
    NSDictionary *override = nil;
    @synchronized (FLEXingExtLockObject()) { override = [gExtOverride copy]; }
    for (int i = 0; kFLEXingExtSDKClasses[i] != NULL; i++) [s addObject:FLEXingExtStr(kFLEXingExtSDKClasses[i])];
    for (id c in override[@"sdkClasses"]) {
        if ([c isKindOfClass:NSString.class] && [c length] > 0) [s addObject:c];
    }
    set = [s copy];
    builtGeneration = gExtGeneration;
    return set;
}

static NSDictionary<NSString *, NSSet<NSString *> *> *FLEXingExtAppMap(void) {
    static NSDictionary *map;
    static NSInteger builtGeneration = -1;
    FLEXingExtLoadOverrideOnce();
    if (map && builtGeneration == gExtGeneration) return map;
    NSMutableDictionary<NSString *, NSMutableSet *> *m = [NSMutableDictionary dictionary];
    NSDictionary *override = nil;
    @synchronized (FLEXingExtLockObject()) { override = [gExtOverride copy]; }
    for (int i = 0; kFLEXingExtAppClasses[i].a != NULL; i++) {
        NSString *b = FLEXingExtStr(kFLEXingExtAppClasses[i].a);
        NSMutableSet *set = m[b] ?: (m[b] = [NSMutableSet set]);
        [set addObject:FLEXingExtStr(kFLEXingExtAppClasses[i].b)];
    }
    NSDictionary *apps = override[@"apps"];
    if ([apps isKindOfClass:NSDictionary.class]) {
        for (NSString *bundle in apps) {
            NSArray *classes = apps[bundle];
            if (![bundle isKindOfClass:NSString.class] || ![classes isKindOfClass:NSArray.class]) continue;
            NSMutableSet *set = m[bundle] ?: (m[bundle] = [NSMutableSet set]);
            for (id c in classes) if ([c isKindOfClass:NSString.class] && [c length] > 0) [set addObject:c];
        }
    }
    map = [m copy];
    builtGeneration = gExtGeneration;
    return map;
}

BOOL FLEXingExternalLexiconIsKnownSDKClass(NSString *className) {
    if (className.length == 0) return NO;
    NSString *bare = [className hasPrefix:@"+"] ? [className substringFromIndex:1] : className;
    return [FLEXingExtSDKSet() containsObject:bare];
}

NSArray<NSString *> *FLEXingExternalLexiconSDKClassNames(void) {
    return [[FLEXingExtSDKSet() allObjects] sortedArrayUsingSelector:@selector(compare:)];
}

BOOL FLEXingExternalLexiconIsKnownAdClass(NSString *bundleID, NSString *className) {
    if (className.length == 0 || !FLEXingExternalLexiconExecutableRulesEnabled()) return NO;
    NSString *bare = [className hasPrefix:@"+"] ? [className substringFromIndex:1] : className;
    for (NSString *key in FLEXingExtKeysForBundle(bundleID)) {
        if ([FLEXingExtAppMap()[key] containsObject:bare]) return YES;
    }
    return NO;
}

NSArray<NSString *> *FLEXingExternalLexiconAdClassesForBundle(NSString *bundleID) {
    NSMutableOrderedSet *out = [NSMutableOrderedSet orderedSet];
    for (NSString *key in FLEXingExtKeysForBundle(bundleID)) {
        NSSet *set = FLEXingExtAppMap()[key];
        if (set) [out addObjectsFromArray:[set.allObjects sortedArrayUsingSelector:@selector(compare:)]];
    }
    return out.array;
}

static NSArray<NSDictionary *> *FLEXingExtEntries(const FLEXingExtSplashEntry *table, NSString *bundleID) {
    NSArray<NSString *> *keys = FLEXingExtKeysForBundle(bundleID);
    if (keys.count == 0) return @[];
    FLEXingExtLoadOverrideOnce();
    NSMutableArray *out = [NSMutableArray array];
    NSString *arrayKey = (table == kFLEXingExtSplash) ? @"splash" : @"strong";
    NSDictionary *override = nil;
    @synchronized (FLEXingExtLockObject()) { override = [gExtOverride copy]; }
    NSArray *overrideArr = override[arrayKey];
    if ([overrideArr isKindOfClass:NSArray.class]) {
        for (NSDictionary *e in overrideArr) {
            if (![e isKindOfClass:NSDictionary.class]) continue;
            NSString *b = e[@"bundle"];
            if (![b isKindOfClass:NSString.class] || ![keys containsObject:b]) continue;
            [out addObject:@{ @"class": e[@"class"] ?: @"",
                              @"selector": e[@"selector"] ?: @"",
                              @"kind": e[@"kind"] ?: @0 }];
        }
    }
    for (int i = 0; table[i].bundle != NULL; i++) {
        NSString *b = FLEXingExtStr(table[i].bundle);
        if (![keys containsObject:b]) continue;
        [out addObject:@{ @"class": FLEXingExtStr(table[i].cls),
                          @"selector": FLEXingExtStr(table[i].sel),
                          @"kind": @(table[i].kind) }];
    }
    return out;
}

BOOL FLEXingExternalLexiconHasSplashRulesForBundle(NSString *bundleID) {
    return FLEXingExternalLexiconSplashEntriesForBundle(bundleID).count > 0;
}

NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconRawSplashEntriesForBundle(NSString *bundleID) {
    return FLEXingExtEntries(kFLEXingExtSplash, bundleID);
}

NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconSplashEntriesForBundle(NSString *bundleID) {
    return FLEXingExternalLexiconExecutableRulesEnabled()
        ? FLEXingExternalLexiconRawSplashEntriesForBundle(bundleID) : @[];
}

NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconRawStrongEntriesForBundle(NSString *bundleID) {
    return FLEXingExtEntries(kFLEXingExtStrong, bundleID);
}

NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconStrongEntriesForBundle(NSString *bundleID) {
    return FLEXingExternalLexiconExecutableRulesEnabled()
        ? FLEXingExternalLexiconRawStrongEntriesForBundle(bundleID) : @[];
}

NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconRawDataFilterTemplatesForBundle(NSString *bundleID) {
    NSArray<NSString *> *keys = FLEXingExtKeysForBundle(bundleID);
    NSMutableArray *out = [NSMutableArray array];
    FLEXingExtLoadOverrideOnce();
    NSDictionary *override = nil;
    @synchronized (FLEXingExtLockObject()) { override = [gExtOverride copy]; }
    NSArray *overrideArr = override[@"filters"];
    if ([overrideArr isKindOfClass:NSArray.class]) {
        for (NSDictionary *e in overrideArr) {
            if (![e isKindOfClass:NSDictionary.class]) continue;
            NSString *b = e[@"bundle"];
            if (![b isKindOfClass:NSString.class] || ![keys containsObject:b]) continue;
            [out addObject:@{ @"class": e[@"class"] ?: @"",
                              @"selector": e[@"selector"] ?: @"",
                              @"keys": e[@"keys"] ?: @"",
                              @"itemClasses": e[@"itemClasses"] ?: @"" }];
        }
    }
    for (int i = 0; kFLEXingExtFilters[i].bundle != NULL; i++) {
        if (![keys containsObject:FLEXingExtStr(kFLEXingExtFilters[i].bundle)]) continue;
        [out addObject:@{ @"class": FLEXingExtStr(kFLEXingExtFilters[i].cls),
                          @"selector": FLEXingExtStr(kFLEXingExtFilters[i].sel),
                          @"keys": FLEXingExtStr(kFLEXingExtFilters[i].keys),
                          @"itemClasses": FLEXingExtStr(kFLEXingExtFilters[i].kinds) }];
    }
    return out;
}

NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconRawAdConfigKeyEntriesForBundle(NSString *bundleID) {
    NSArray<NSString *> *bundleKeys = FLEXingExtKeysForBundle(bundleID);
    if (bundleKeys.count == 0) return @[];

    NSMutableOrderedSet<NSString *> *seen = [NSMutableOrderedSet orderedSet];
    NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray array];

    void (^append)(NSDictionary *) = ^(NSDictionary *entry) {
        if (![entry isKindOfClass:NSDictionary.class]) return;
        NSString *key = [entry[@"key"] isKindOfClass:NSString.class] ? entry[@"key"] : @"";
        NSString *path = [entry[@"path"] isKindOfClass:NSString.class] ? entry[@"path"] : @"";
        if (key.length == 0 && path.length == 0) return;
        NSString *identity = path.length > 0 ? path : key;
        if ([seen containsObject:identity]) return;
        [seen addObject:identity];
        NSMutableDictionary *copy = [NSMutableDictionary dictionary];
        if (key.length > 0) copy[@"key"] = key;
        if (path.length > 0) copy[@"path"] = path;
        if ([entry[@"expectedType"] isKindOfClass:NSString.class]) {
            copy[@"expectedType"] = entry[@"expectedType"];
        }
        if (entry[@"replacement"] &&
            ![entry[@"replacement"] isKindOfClass:NSNull.class]) {
            copy[@"replacement"] = entry[@"replacement"];
        }
        [out addObject:copy];
    };

    FLEXingExtLoadOverrideOnce();
    NSDictionary *override = nil;
    @synchronized (FLEXingExtLockObject()) { override = [gExtOverride copy]; }
    NSArray *overrideArr = override[@"adConfigKeys"];
    if ([overrideArr isKindOfClass:NSArray.class]) {
        for (id e in overrideArr) {
            if (![e isKindOfClass:NSDictionary.class]) continue;
            NSString *b = e[@"bundle"];
            if (![b isKindOfClass:NSString.class] || ![bundleKeys containsObject:b]) continue;
            append(e);
        }
    }
    for (int i = 0; kFLEXingExtAdConfigKeys[i].a != NULL; i++) {
        if ([bundleKeys containsObject:FLEXingExtStr(kFLEXingExtAdConfigKeys[i].a)]) {
            append(@{ @"key": FLEXingExtStr(kFLEXingExtAdConfigKeys[i].b) });
        }
    }
    return [out copy];
}

NSArray<NSString *> *FLEXingExternalLexiconRawAdConfigKeysForBundle(NSString *bundleID) {
    NSArray<NSDictionary<NSString *, id> *> *entries =
        FLEXingExternalLexiconRawAdConfigKeyEntriesForBundle(bundleID);
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:entries.count];
    for (NSDictionary<NSString *, id> *entry in entries) {
        NSString *key = entry[@"key"];
        if (![key isKindOfClass:NSString.class] || key.length == 0) {
            // 只有 path 的条目：用路径末段作为展示 / 计数用的字段名。
            NSString *path = entry[@"path"];
            if ([path isKindOfClass:NSString.class] && path.length > 0) {
                key = [path componentsSeparatedByString:@"."].lastObject;
            }
        }
        if ([key isKindOfClass:NSString.class] && key.length > 0) [out addObject:key];
    }
    return out;
}

NSString *FLEXingExternalLexiconRawPluginGateForBundle(NSString *bundleID) {
    NSArray<NSString *> *keys = FLEXingExtKeysForBundle(bundleID);
    FLEXingExtLoadOverrideOnce();
    NSDictionary *override = nil;
    @synchronized (FLEXingExtLockObject()) { override = [gExtOverride copy]; }
    NSDictionary *gates = override[@"gates"];
    if ([gates isKindOfClass:NSDictionary.class]) {
        for (NSString *key in keys) {
            id value = gates[key];
            if ([value isKindOfClass:NSString.class] && [value length] > 0) return value;
        }
    }
    for (int i = 0; kFLEXingExtGates[i].a != NULL; i++) {
        if ([keys containsObject:FLEXingExtStr(kFLEXingExtGates[i].a)]) return FLEXingExtStr(kFLEXingExtGates[i].b);
    }
    return nil;
}

NSDictionary<NSString *, id> *FLEXingExternalLexiconDiagnostics(NSString *bundleID) {
    FLEXingExtLoadOverrideOnce();
    NSArray *classes = FLEXingExternalLexiconAdClassesForBundle(bundleID);
    NSDictionary *override = nil;
    NSString *overridePath = nil;
    @synchronized (FLEXingExtLockObject()) {
        override = [gExtOverride copy];
        overridePath = [gExtOverridePath copy];
    }
    return @{
        @"sdkClassCount": @(FLEXingExtSDKSet().count),
        @"appCount": @(FLEXingExtAppMap().count),
        @"bundleAdClassCount": @(classes.count),
        @"bundleSplashEntries": @(FLEXingExternalLexiconRawSplashEntriesForBundle(bundleID).count),
        @"bundleStrongEntries": @(FLEXingExternalLexiconRawStrongEntriesForBundle(bundleID).count),
        @"bundleDataFilterTemplates": @(FLEXingExternalLexiconRawDataFilterTemplatesForBundle(bundleID).count),
        @"bundleAdConfigKeyCount": @(FLEXingExternalLexiconRawAdConfigKeysForBundle(bundleID).count),
        @"pluginGateVersion": FLEXingExternalLexiconRawPluginGateForBundle(bundleID) ?: @"",
        @"overrideLoaded": @(override != nil),
        @"executionEnabled": @(FLEXingExternalLexiconExecutableRulesEnabled()),
        @"overrideVersion": override[@"version"] ?: @0,
        @"overridePath": overridePath ?: @"",
        @"embeddedVersion": @(kFLEXingExtEmbeddedVersion),
        @"overrideReading": @"默认不内嵌第三方规则；用户导入的情报保存在当前 App 容器 Preferences/flexing.externalrules.plist。执行型开屏 / App 类规则默认关闭；数据层模板只供草稿和 AI 上下文，不自动注入 UnitEngine。",
    };
}
