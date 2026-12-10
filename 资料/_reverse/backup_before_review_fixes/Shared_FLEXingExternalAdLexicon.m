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
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableSet *s = [NSMutableSet set];
        for (int i = 0; kFLEXingExtSDKClasses[i] != NULL; i++) [s addObject:FLEXingExtStr(kFLEXingExtSDKClasses[i])];
        set = [s copy];
    });
    return set;
}

static NSDictionary<NSString *, NSSet<NSString *> *> *FLEXingExtAppMap(void) {
    static NSDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary<NSString *, NSMutableSet *> *m = [NSMutableDictionary dictionary];
        for (int i = 0; kFLEXingExtAppClasses[i].a != NULL; i++) {
            NSString *b = FLEXingExtStr(kFLEXingExtAppClasses[i].a);
            NSMutableSet *set = m[b] ?: (m[b] = [NSMutableSet set]);
            [set addObject:FLEXingExtStr(kFLEXingExtAppClasses[i].b)];
        }
        map = [m copy];
    });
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
    NSMutableArray *out = [NSMutableArray array];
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
    for (int i = 0; kFLEXingExtFilters[i].bundle != NULL; i++) {
        if (![keys containsObject:FLEXingExtStr(kFLEXingExtFilters[i].bundle)]) continue;
        [out addObject:@{ @"class": FLEXingExtStr(kFLEXingExtFilters[i].cls),
                          @"selector": FLEXingExtStr(kFLEXingExtFilters[i].sel),
                          @"keys": FLEXingExtStr(kFLEXingExtFilters[i].keys),
                          @"itemClasses": FLEXingExtStr(kFLEXingExtFilters[i].kinds) }];
    }
    return out;
}

NSString *FLEXingExternalLexiconPluginGateForBundle(NSString *bundleID) {
    NSArray<NSString *> *keys = FLEXingExtKeysForBundle(bundleID);
    for (int i = 0; kFLEXingExtGates[i].a != NULL; i++) {
        if ([keys containsObject:FLEXingExtStr(kFLEXingExtGates[i].a)]) return FLEXingExtStr(kFLEXingExtGates[i].b);
    }
    return nil;
}

NSDictionary<NSString *, id> *FLEXingExternalLexiconDiagnostics(NSString *bundleID) {
    NSArray *classes = FLEXingExternalLexiconAdClassesForBundle(bundleID);
    return @{
        @"sdkClassCount": @(FLEXingExtSDKSet().count),
        @"appCount": @(FLEXingExtAppMap().count),
        @"bundleAdClassCount": @(classes.count),
        @"bundleSplashEntries": @(FLEXingExternalLexiconSplashEntriesForBundle(bundleID).count),
        @"bundleStrongEntries": @(FLEXingExternalLexiconStrongEntriesForBundle(bundleID).count),
        @"bundleDataFilterTemplates": @(FLEXingExternalLexiconDataFilterTemplatesForBundle(bundleID).count),
        @"pluginGateVersion": FLEXingExternalLexiconPluginGateForBundle(bundleID) ?: @"",
    };
}
