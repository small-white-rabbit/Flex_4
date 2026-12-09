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

/// 内嵌表版本：容器文件里的 version 必须严格大于它才会被采用。
static const NSInteger kFLEXingExtEmbeddedVersion = 2;
static NSDictionary *gExtOverride;
static NSString *gExtOverridePath;
static NSInteger gExtGeneration = 0;
static dispatch_once_t gExtLoadOnce;

static NSString *FLEXingExtOverridePath(void) {
    NSString *library = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    if (library.length == 0) return nil;
    return [[library stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:@"flexing.externalrules.plist"];
}

BOOL FLEXingExternalLexiconReloadOverride(void) {
    NSString *path = FLEXingExtOverridePath();
    if (path.length == 0) return NO;
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![d isKindOfClass:NSDictionary.class]) {
        if (gExtOverride) { gExtOverride = nil; gExtOverridePath = nil; gExtGeneration++; }
        return NO;
    }
    // 版本与完整性校验：宁可继续用内嵌表，也不让半截文件把词库清空。
    NSInteger version = [d[@"version"] integerValue];
    NSArray *sdk = d[@"sdkClasses"];
    if (version <= kFLEXingExtEmbeddedVersion ||
        ![sdk isKindOfClass:NSArray.class] || sdk.count == 0) {
        return NO;
    }
    gExtOverride = [d copy];
    gExtOverridePath = path;
    gExtGeneration++;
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
    for (int i = 0; kFLEXingExtSDKClasses[i] != NULL; i++) [s addObject:FLEXingExtStr(kFLEXingExtSDKClasses[i])];
    for (id c in gExtOverride[@"sdkClasses"]) {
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
    for (int i = 0; kFLEXingExtAppClasses[i].a != NULL; i++) {
        NSString *b = FLEXingExtStr(kFLEXingExtAppClasses[i].a);
        NSMutableSet *set = m[b] ?: (m[b] = [NSMutableSet set]);
        [set addObject:FLEXingExtStr(kFLEXingExtAppClasses[i].b)];
    }
    NSDictionary *apps = gExtOverride[@"apps"];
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

BOOL FLEXingExternalLexiconIsKnownAdClass(NSString *bundleID, NSString *className) {
    if (className.length == 0) return NO;
    if (FLEXingExternalLexiconIsKnownSDKClass(className)) return YES;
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
    NSArray *overrideArr = gExtOverride[arrayKey];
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

NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconSplashEntriesForBundle(NSString *bundleID) {
    return FLEXingExtEntries(kFLEXingExtSplash, bundleID);
}

NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconStrongEntriesForBundle(NSString *bundleID) {
    return FLEXingExtEntries(kFLEXingExtStrong, bundleID);
}

NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconDataFilterTemplatesForBundle(NSString *bundleID) {
    NSArray<NSString *> *keys = FLEXingExtKeysForBundle(bundleID);
    NSMutableArray *out = [NSMutableArray array];
    FLEXingExtLoadOverrideOnce();
    NSArray *overrideArr = gExtOverride[@"filters"];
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

NSArray<NSString *> *FLEXingExternalLexiconAdConfigKeysForBundle(NSString *bundleID) {
    NSArray<NSString *> *bundleKeys = FLEXingExtKeysForBundle(bundleID);
    if (bundleKeys.count == 0) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    FLEXingExtLoadOverrideOnce();
    NSArray *overrideArr = gExtOverride[@"adConfigKeys"];
    if ([overrideArr isKindOfClass:NSArray.class]) {
        for (NSDictionary *e in overrideArr) {
            if (![e isKindOfClass:NSDictionary.class]) continue;
            NSString *b = e[@"bundle"], *k = e[@"key"];
            if ([b isKindOfClass:NSString.class] && [bundleKeys containsObject:b] &&
                [k isKindOfClass:NSString.class] && k.length > 0) {
                [out addObject:k];
            }
        }
    }
    for (int i = 0; kFLEXingExtAdConfigKeys[i].a != NULL; i++) {
        if ([bundleKeys containsObject:FLEXingExtStr(kFLEXingExtAdConfigKeys[i].a)]) {
            [out addObject:FLEXingExtStr(kFLEXingExtAdConfigKeys[i].b)];
        }
    }
    return [out copy];
}

NSString *FLEXingExternalLexiconPluginGateForBundle(NSString *bundleID) {
    NSArray<NSString *> *keys = FLEXingExtKeysForBundle(bundleID);
    FLEXingExtLoadOverrideOnce();
    NSDictionary *gates = gExtOverride[@"gates"];
    if ([gates isKindOfClass:NSDictionary.class]) {
        for (NSString *key in keys) {
            id v = gates[key];
            if ([v isKindOfClass:NSString.class] && [v length] > 0) return v;
        }
    }
    for (int i = 0; kFLEXingExtGates[i].a != NULL; i++) {
        if ([keys containsObject:FLEXingExtStr(kFLEXingExtGates[i].a)]) return FLEXingExtStr(kFLEXingExtGates[i].b);
    }
    return nil;
}

NSDictionary<NSString *, id> *FLEXingExternalLexiconDiagnostics(NSString *bundleID) {
    FLEXingExtLoadOverrideOnce();
    // 打开诊断时再读一次容器文件：用户/工具替换词库后不必重装 tweak。
    FLEXingExternalLexiconReloadOverride();
    NSArray *classes = FLEXingExternalLexiconAdClassesForBundle(bundleID);
    return @{
        @"sdkClassCount": @(FLEXingExtSDKSet().count),
        @"appCount": @(FLEXingExtAppMap().count),
        @"bundleAdClassCount": @(classes.count),
        @"bundleSplashEntries": @(FLEXingExternalLexiconSplashEntriesForBundle(bundleID).count),
        @"bundleStrongEntries": @(FLEXingExternalLexiconStrongEntriesForBundle(bundleID).count),
        @"bundleDataFilterTemplates": @(FLEXingExternalLexiconDataFilterTemplatesForBundle(bundleID).count),
        @"bundleAdConfigKeyCount": @(FLEXingExternalLexiconAdConfigKeysForBundle(bundleID).count),
        @"pluginGateVersion": FLEXingExternalLexiconPluginGateForBundle(bundleID) ?: @"",
        @"overrideLoaded": @(gExtOverride != nil),
        @"overrideVersion": gExtOverride[@"version"] ?: @0,
        @"overridePath": gExtOverridePath ?: @"",
        @"embeddedVersion": @(kFLEXingExtEmbeddedVersion),
        @"overrideReading": @"容器 Preferences/flexing.externalrules.plist 的 version 必须大于 embeddedVersion，"
                            @"且 sdkClasses 为非空数组才会被采用；否则继续用内嵌兜底。",
    };
}
