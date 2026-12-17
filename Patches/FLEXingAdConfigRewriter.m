//
//  FLEXingAdConfigRewriter.m
//  FlexPatch
//

#import "FLEXingAdConfigRewriter.h"
#import "FLEXingLaunchGuard.h"
#import "FLEXingDataFlowAnalyzer.h"
#import "Shared/FLEXingAppConfig.h"
#import "Shared/FLEXingExternalAdLexicon.h"
#import <objc/runtime.h>
#import <CoreFoundation/CoreFoundation.h>

// MSHookMessageEx 来自 libsubstrate（ElleKit 在 roothide 下实现该符号）。
// 与 FLEXingUnitEngine 一致：弱符号，取不到时退回 method_setImplementation。
extern void MSHookMessageEx(Class _class, SEL message, IMP hook, IMP *old) __attribute__((weak_import));

static NSString *gFLEXingAdRewriteBundleID;
static id (*gFLEXingOrigJSONObjectWithData)(Class, SEL, NSData *, NSJSONReadingOptions, NSError **);

static NSString *FLEXingAdRewriteEnabledKey(NSString *bundleID) {
    return [@"FLEXing.adConfigRewrite." stringByAppendingString:bundleID ?: @""];
}

static NSString *FLEXingAdRewriteDisabledPathsKey(NSString *bundleID) {
    return [@"FLEXing.adConfigRewrite.disabledPaths." stringByAppendingString:bundleID ?: @""];
}

BOOL FLEXingAdConfigRewriteEnabledForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return NO;
    NSNumber *stored = [[NSUserDefaults standardUserDefaults]
        objectForKey:FLEXingAdRewriteEnabledKey(bundleID)];
    if (stored) return stored.boolValue;
    // 未显式设置：只有导入过该 App 的配置键、或用户确认过配置候选路径才默认启用，
    // 避免对普通 App 做无意义的 JSON 改写。
    return FLEXingExternalLexiconRawAdConfigKeysForBundle(bundleID).count > 0 ||
           FLEXingAdConfigConfirmedCandidatesForBundle(bundleID).count > 0;
}

void FLEXingAdConfigRewriteSetEnabledForBundle(NSString *bundleID, BOOL enabled) {
    if (bundleID.length == 0) return;
    [[NSUserDefaults standardUserDefaults] setBool:enabled
                                            forKey:FLEXingAdRewriteEnabledKey(bundleID)];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

NSArray<NSString *> *FLEXingAdConfigRewriteKeysForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return @[];
    return FLEXingExternalLexiconRawAdConfigKeysForBundle(bundleID) ?: @[];
}

#pragma mark - 审计 / 按路径停用

static const NSUInteger kFLEXingAdRewriteMaxAuditPaths = 120;
static const NSUInteger kFLEXingAdRewriteMaxChangesPerParse = 200;

static NSLock *gFLEXingAdRewriteAuditLock;
static NSMutableDictionary<NSString *, NSMutableDictionary *> *gFLEXingAdRewriteAudit;
static NSSet<NSString *> *gFLEXingAdRewriteDisabledPaths;   // 当前进程 App 的停用路径缓存
static int64_t gFLEXingAdRewriteParses = 0;
static int64_t gFLEXingAdRewriteRewrittenParses = 0;
static int64_t gFLEXingAdRewriteChangedValues = 0;
static int64_t gFLEXingAdRewriteSkippedDisabled = 0;
static int64_t gFLEXingAdRewriteAuditDropped = 0;

static NSLock *FLEXingAdRewriteAuditLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gFLEXingAdRewriteAuditLock = [NSLock new];
        gFLEXingAdRewriteAudit = [NSMutableDictionary dictionary];
    });
    return gFLEXingAdRewriteAuditLock;
}

NSArray<NSString *> *FLEXingAdConfigRewriteDisabledPathsForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return @[];
    NSArray *stored = [[NSUserDefaults standardUserDefaults] arrayForKey:FLEXingAdRewriteDisabledPathsKey(bundleID)];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (id value in stored ?: @[]) {
        if ([value isKindOfClass:NSString.class] && [(NSString *)value length] > 0) [paths addObject:value];
    }
    return paths;
}

static NSSet<NSString *> *FLEXingAdRewriteDisabledPathSet(void) {
    NSLock *lock = FLEXingAdRewriteAuditLock();
    [lock lock];
    NSSet<NSString *> *cached = gFLEXingAdRewriteDisabledPaths;
    [lock unlock];
    if (cached) return cached;
    NSSet<NSString *> *loaded = [NSSet setWithArray:FLEXingAdConfigRewriteDisabledPathsForBundle(gFLEXingAdRewriteBundleID)];
    [lock lock];
    gFLEXingAdRewriteDisabledPaths = loaded;
    [lock unlock];
    return loaded;
}

void FLEXingAdConfigRewriteSetPathDisabled(NSString *bundleID, NSString *path, BOOL disabled) {
    if (bundleID.length == 0 || path.length == 0) return;
    NSMutableOrderedSet<NSString *> *paths =
        [NSMutableOrderedSet orderedSetWithArray:FLEXingAdConfigRewriteDisabledPathsForBundle(bundleID)];
    if (disabled) {
        [paths addObject:path];
    } else {
        [paths removeObject:path];
    }
    [[NSUserDefaults standardUserDefaults] setObject:paths.array forKey:FLEXingAdRewriteDisabledPathsKey(bundleID)];
    [[NSUserDefaults standardUserDefaults] synchronize];
    if ([bundleID isEqualToString:gFLEXingAdRewriteBundleID ?: @""]) {
        NSLock *lock = FLEXingAdRewriteAuditLock();
        [lock lock];
        gFLEXingAdRewriteDisabledPaths = [NSSet setWithArray:paths.array];
        [lock unlock];
    }
}

#pragma mark - 配置候选确认（dataFlow 观察 → 用户确认）

static const NSUInteger kFLEXingAdMaxConfirmedCandidates = 32;

static NSString *FLEXingAdRewriteCandidatesKey(NSString *bundleID) {
    return [@"FLEXing.adConfigCandidates." stringByAppendingString:bundleID ?: @""];
}

static NSLock *FLEXingAdCandidatesLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSMutableDictionary<NSString *, NSArray *> *gFLEXingAdCandidatesCache;

static NSString *FLEXingAdCandidatesNormalizeType(id type) {
    if (![type isKindOfClass:NSString.class]) return nil;
    NSString *lower = [(NSString *)type lowercaseString];
    if ([lower isEqualToString:@"boolean"] || [lower isEqualToString:@"bool"]) return @"boolean";
    if ([lower isEqualToString:@"number"] || [lower isEqualToString:@"integer"] || [lower isEqualToString:@"int"] ||
        [lower isEqualToString:@"double"] || [lower isEqualToString:@"float"]) return @"number";
    if ([lower isEqualToString:@"string"]) return @"string";
    return nil;
}

/// 替换值必须与声明的类型一致：字符串开关只接受字符串，布尔 / 数字开关只接受 NSNumber。
/// 否则「字符串字段被写成数字 0」会改变宿主配置的字段类型，可能让 App 判定配置非法。
static id FLEXingAdCandidatesNormalizeReplacement(id replacement, NSString *type) {
    if ([type isEqualToString:@"string"]) {
        return [replacement isKindOfClass:NSString.class] ? replacement : @"0";
    }
    if ([type isEqualToString:@"boolean"] || [type isEqualToString:@"number"]) {
        if ([replacement isKindOfClass:NSNumber.class]) return replacement;
        if ([replacement isKindOfClass:NSString.class]) return @([(NSString *)replacement doubleValue]);
        return @0;
    }
    return (replacement && ![replacement isKindOfClass:NSNull.class]) ? replacement : @0;
}

NSArray<NSDictionary<NSString *, id> *> *FLEXingAdConfigConfirmedCandidatesForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return @[];
    NSLock *lock = FLEXingAdCandidatesLock();
    [lock lock];
    NSArray *cached = gFLEXingAdCandidatesCache[bundleID];
    [lock unlock];
    if (cached) return cached;

    NSArray *stored = [[NSUserDefaults standardUserDefaults] arrayForKey:FLEXingAdRewriteCandidatesKey(bundleID)];
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (id raw in stored ?: @[]) {
        if (![raw isKindOfClass:NSDictionary.class] || items.count >= kFLEXingAdMaxConfirmedCandidates) continue;
        NSDictionary *entry = raw;
        NSString *path = [entry[@"path"] isKindOfClass:NSString.class] ? entry[@"path"] : @"";
        NSString *declared = [entry[@"declaredPath"] isKindOfClass:NSString.class] ? entry[@"declaredPath"] : @"";
        if (path.length == 0 && declared.length == 0) continue;
        if (declared.length == 0) declared = [path stringByReplacingOccurrencesOfString:@"[]" withString:@""];
        if (path.length == 0) path = declared;
        NSString *key = [entry[@"key"] isKindOfClass:NSString.class] ? entry[@"key"] : @"";
        if (key.length == 0) key = [declared componentsSeparatedByString:@"."].lastObject ?: @"";
        if (key.length == 0) continue;
        NSMutableDictionary *item = [NSMutableDictionary dictionary];
        item[@"path"] = path;
        item[@"declaredPath"] = declared;
        item[@"key"] = key;
        NSString *type = FLEXingAdCandidatesNormalizeType(entry[@"expectedType"]);
        if (type) item[@"expectedType"] = type;
        item[@"replacement"] = FLEXingAdCandidatesNormalizeReplacement(entry[@"replacement"], type);
        item[@"source"] = @"candidate";
        [items addObject:[item copy]];
    }
    NSArray *result = [items copy];
    [lock lock];
    if (!gFLEXingAdCandidatesCache) gFLEXingAdCandidatesCache = [NSMutableDictionary dictionary];
    gFLEXingAdCandidatesCache[bundleID] = result;
    [lock unlock];
    return result;
}

static void FLEXingAdConfigWriteCandidates(NSString *bundleID, NSArray<NSDictionary *> *items) {
    if (bundleID.length == 0) return;
    [[NSUserDefaults standardUserDefaults] setObject:(items ?: @[]) forKey:FLEXingAdRewriteCandidatesKey(bundleID)];
    [[NSUserDefaults standardUserDefaults] synchronize];
    NSLock *lock = FLEXingAdCandidatesLock();
    [lock lock];
    if (!gFLEXingAdCandidatesCache) gFLEXingAdCandidatesCache = [NSMutableDictionary dictionary];
    gFLEXingAdCandidatesCache[bundleID] = [items copy] ?: @[];
    [lock unlock];
}

BOOL FLEXingAdConfigConfirmCandidateForBundle(NSString *bundleID, NSString *path,
                                              NSString *expectedType, id replacement) {
    if (bundleID.length == 0 || path.length == 0) return NO;
    NSString *displayPath = path;
    NSString *declaredPath = [path stringByReplacingOccurrencesOfString:@"[]" withString:@""];
    NSString *key = [declaredPath componentsSeparatedByString:@"."].lastObject ?: @"";
    if (key.length == 0) return NO;

    NSMutableArray *items = [NSMutableArray array];
    for (NSDictionary *existing in FLEXingAdConfigConfirmedCandidatesForBundle(bundleID)) {
        if (![existing[@"path"] isEqualToString:displayPath] &&
            ![existing[@"declaredPath"] isEqualToString:declaredPath]) {
            [items addObject:existing];
        }
    }
    if (items.count >= kFLEXingAdMaxConfirmedCandidates) return NO;
    NSMutableDictionary *item = [NSMutableDictionary dictionary];
    item[@"path"] = displayPath;
    item[@"declaredPath"] = declaredPath;
    item[@"key"] = key;
    NSString *type = FLEXingAdCandidatesNormalizeType(expectedType);
    if (type) item[@"expectedType"] = type;
    item[@"replacement"] = FLEXingAdCandidatesNormalizeReplacement(replacement, type);
    item[@"source"] = @"candidate";
    [items addObject:[item copy]];
    FLEXingAdConfigWriteCandidates(bundleID, items);
    return YES;
}

void FLEXingAdConfigRemoveCandidateForBundle(NSString *bundleID, NSString *path) {
    if (bundleID.length == 0 || path.length == 0) return;
    NSString *declaredPath = [path stringByReplacingOccurrencesOfString:@"[]" withString:@""];
    NSMutableArray *items = [NSMutableArray array];
    for (NSDictionary *existing in FLEXingAdConfigConfirmedCandidatesForBundle(bundleID)) {
        if ([existing[@"path"] isEqualToString:path] ||
            [existing[@"declaredPath"] isEqualToString:declaredPath]) continue;
        [items addObject:existing];
    }
    FLEXingAdConfigWriteCandidates(bundleID, items);
    // 同时清掉该路径在停用列表里的标记（带 [] 与不带 [] 两种写法都清），避免取消后残留停用状态。
    if ([FLEXingAdConfigRewriteDisabledPathsForBundle(bundleID) containsObject:path]) {
        FLEXingAdConfigRewriteSetPathDisabled(bundleID, path, NO);
    }
    if (![declaredPath isEqualToString:path] &&
        [FLEXingAdConfigRewriteDisabledPathsForBundle(bundleID) containsObject:declaredPath]) {
        FLEXingAdConfigRewriteSetPathDisabled(bundleID, declaredPath, NO);
    }
}

void FLEXingAdConfigRewriteResetAudit(void) {
    NSLock *lock = FLEXingAdRewriteAuditLock();
    [lock lock];
    [gFLEXingAdRewriteAudit removeAllObjects];
    [lock unlock];
    gFLEXingAdRewriteParses = 0;
    gFLEXingAdRewriteRewrittenParses = 0;
    gFLEXingAdRewriteChangedValues = 0;
    gFLEXingAdRewriteSkippedDisabled = 0;
    gFLEXingAdRewriteAuditDropped = 0;
}

/// 审计里的值只保留类型与简短文本，避免把整段配置写进诊断。
static NSString *FLEXingAdRewriteValueText(id value) {
    if (!value) return @"(nil)";
    if ([value isKindOfClass:NSString.class]) {
        NSString *text = value;
        return text.length > 40 ? [[text substringToIndex:40] stringByAppendingString:@"…"] : text;
    }
    if ([value isKindOfClass:NSNumber.class]) {
        if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) {
            return [value boolValue] ? @"true" : @"false";
        }
        return [value stringValue] ?: @"";
    }
    return NSStringFromClass([value class]) ?: @"?";
}

static NSString *FLEXingAdRewriteValueType(id value) {
    if ([value isKindOfClass:NSString.class]) return @"string";
    if ([value isKindOfClass:NSNumber.class]) {
        return CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID() ? @"boolean" : @"number";
    }
    return NSStringFromClass([value class]) ?: @"?";
}

/// 由路径栈 + 当前键拼出完整路径。数组层用「[]」直接接在上一段后面：data.items[].showAd。
static NSString *FLEXingAdRewritePath(NSArray<NSString *> *stack, NSString *key) {
    NSMutableString *path = [NSMutableString string];
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithArray:stack ?: @[]];
    if (key.length > 0) [parts addObject:key];
    for (NSString *part in parts) {
        if ([part isEqualToString:@"[]"]) {
            [path appendString:@"[]"];
            continue;
        }
        if (path.length > 0) [path appendString:@"."];
        [path appendString:part];
    }
    return path;
}

static void FLEXingAdRewriteNoteChange(NSMutableArray *changes, NSString *path, NSString *key,
                                       id original, id replacement, NSString *matchedBy) {
    if (!changes || changes.count >= kFLEXingAdRewriteMaxChangesPerParse) return;
    [changes addObject:@{
        @"path": path ?: @"",
        @"key": key ?: @"",
        @"originalValue": FLEXingAdRewriteValueText(original),
        @"originalType": FLEXingAdRewriteValueType(original),
        @"replacementValue": FLEXingAdRewriteValueText(replacement),
        @"matchedBy": matchedBy ?: @""
    }];
}

static void FLEXingAdRewriteCommitChanges(NSArray<NSDictionary *> *changes) {
    if (changes.count == 0) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSLock *lock = FLEXingAdRewriteAuditLock();
    [lock lock];
    for (NSDictionary *change in changes) {
        NSString *path = change[@"path"];
        if (path.length == 0) continue;
        NSMutableDictionary *entry = gFLEXingAdRewriteAudit[path];
        if (!entry) {
            if (gFLEXingAdRewriteAudit.count >= kFLEXingAdRewriteMaxAuditPaths) {
                gFLEXingAdRewriteAuditDropped++;
                continue;
            }
            entry = [change mutableCopy];
            entry[@"hits"] = @0;
            entry[@"firstHitTime"] = @(now);
            entry[@"distinctOriginalValues"] = [NSMutableArray array];
            gFLEXingAdRewriteAudit[path] = entry;
        }
        entry[@"hits"] = @([entry[@"hits"] unsignedIntegerValue] + 1);
        entry[@"lastHitTime"] = @(now);
        entry[@"lastOriginalValue"] = change[@"originalValue"] ?: @"";
        NSMutableArray *distinct = entry[@"distinctOriginalValues"];
        NSString *original = change[@"originalValue"] ?: @"";
        if (distinct.count < 6 && ![distinct containsObject:original]) [distinct addObject:original];
    }
    [lock unlock];
}

NSDictionary<NSString *, id> *FLEXingAdConfigRewriteDiagnosticsForBundle(NSString *bundleID) {
    NSString *bundle = bundleID.length > 0 ? bundleID : (gFLEXingAdRewriteBundleID ?: @"");
    NSMutableArray *paths = [NSMutableArray array];
    NSLock *lock = FLEXingAdRewriteAuditLock();
    [lock lock];
    for (NSString *path in gFLEXingAdRewriteAudit) {
        NSMutableDictionary *row = [gFLEXingAdRewriteAudit[path] mutableCopy];
        row[@"distinctOriginalValues"] = [row[@"distinctOriginalValues"] copy] ?: @[];
        [paths addObject:[row copy]];
    }
    [lock unlock];
    NSSet<NSString *> *disabled = [NSSet setWithArray:FLEXingAdConfigRewriteDisabledPathsForBundle(bundle)];
    NSMutableArray *annotated = [NSMutableArray array];
    for (NSDictionary *row in paths) {
        NSMutableDictionary *copy = [row mutableCopy];
        copy[@"disabled"] = @([disabled containsObject:row[@"path"] ?: @""]);
        [annotated addObject:copy];
    }
    [annotated sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"hits"] compare:a[@"hits"]];
    }];
    // 同一字段名出现在多个路径：逐条列出，提示分别验证。
    NSMutableDictionary<NSString *, NSMutableArray *> *byKey = [NSMutableDictionary dictionary];
    for (NSDictionary *row in annotated) {
        NSString *key = row[@"key"] ?: @"";
        if (key.length == 0) continue;
        if (!byKey[key]) byKey[key] = [NSMutableArray array];
        [byKey[key] addObject:row[@"path"] ?: @""];
    }
    NSMutableArray *sharedKeys = [NSMutableArray array];
    for (NSString *key in byKey) {
        if (byKey[key].count > 1) [sharedKeys addObject:@{@"key": key, @"paths": [byKey[key] copy]}];
    }
    return @{
        @"enabled": @(FLEXingAdConfigRewriteEnabledForBundle(bundle)),
        @"configKeyCount": @(FLEXingAdConfigRewriteKeysForBundle(bundle).count),
        @"parses": @(gFLEXingAdRewriteParses),
        @"rewrittenParses": @(gFLEXingAdRewriteRewrittenParses),
        @"changedValues": @(gFLEXingAdRewriteChangedValues),
        @"skippedDisabled": @(gFLEXingAdRewriteSkippedDisabled),
        @"auditDropped": @(gFLEXingAdRewriteAuditDropped),
        @"paths": annotated,
        @"sameKeyMultiplePaths": sharedKeys,
        @"disabledPaths": disabled.allObjects ?: @[],
        @"confirmedCandidates": FLEXingAdConfigConfirmedCandidatesForBundle(bundle) ?: @[],
        @"confirmedCandidateCount": @(FLEXingAdConfigConfirmedCandidatesForBundle(bundle).count),
        @"verification": @"改写只证明「字段被置 0」，不证明广告因此消失。验证方法：对单条路径调用按路径停用（A），"
                         @"重新拉取配置后对比广告是否重新出现（B）；同名字段在不同路径必须分别验证。"
                         @"关闭总开关或停用路径后，下一次解析即保留原始值，重启 App 可完全还原。"
                         @"匹配方式 candidate 表示该路径由用户从 dataFlow 配置候选中确认。"
    };
}

#pragma mark - JSON 深层改写

/// 类型校验：只在原始值与情报声明的类型一致时改写，避免把同名字段的
/// 字符串 / 枚举误改成 0。未声明 expectedType 时保持旧行为（只改标量）。
static BOOL FLEXingAdValueMatchesExpectedType(id value, NSString *expectedType) {
    if (expectedType.length == 0) return YES;
    NSString *type = expectedType.lowercaseString;
    CFTypeID typeID = CFGetTypeID((__bridge CFTypeRef)value);
    if ([type isEqualToString:@"boolean"] || [type isEqualToString:@"bool"]) {
        return typeID == CFBooleanGetTypeID();
    }
    if ([type isEqualToString:@"number"] || [type isEqualToString:@"integer"] ||
        [type isEqualToString:@"int"] || [type isEqualToString:@"double"]) {
        return [value isKindOfClass:NSNumber.class] && typeID != CFBooleanGetTypeID();
    }
    if ([type isEqualToString:@"string"]) {
        return [value isKindOfClass:NSString.class];
    }
    return YES;
}

static id FLEXingAdReplacementForEntry(NSDictionary *entry) {
    id replacement = entry[@"replacement"];
    return replacement ?: @0;
}

/// 无 path 的扁平键：沿用「字段名全局匹配」，兼容旧情报与内置键表。
/// stack 记录当前路径，用于审计与按路径停用；changes 收集本次解析的改写明细。
static NSInteger FLEXingAdRewriteNode(id node, NSSet<NSString *> *keys,
                                      NSInteger depth, NSInteger *budget,
                                      NSMutableArray<NSString *> *stack,
                                      NSMutableArray *changes,
                                      NSSet<NSString *> *disabledPaths) {
    if (!node || *budget <= 0 || depth > 10) return 0;
    NSInteger changed = 0;

    if ([node isKindOfClass:NSMutableDictionary.class]) {
        NSMutableDictionary *dict = (NSMutableDictionary *)node;
        for (id key in [dict allKeys]) {
            if ((*budget)-- <= 0) break;
            id value = dict[key];
            BOOL keyMatched = [key isKindOfClass:NSString.class] && [keys containsObject:key];
            if (keyMatched &&
                ![value isKindOfClass:NSDictionary.class] &&
                ![value isKindOfClass:NSArray.class] &&
                ![value isKindOfClass:NSNull.class]) {
                NSString *path = FLEXingAdRewritePath(stack, key);
                if ([disabledPaths containsObject:path]) {
                    gFLEXingAdRewriteSkippedDisabled++;
                    continue;
                }
                // 扁平键没有路径约束，只改「布尔 / 数字 / 布尔字符串」这类开关值，
                // 避免把同名业务字段的文案、枚举字符串清空。
                id replacement = nil;
                if ([value isKindOfClass:NSNumber.class]) {
                    replacement = @0;
                } else if ([value isKindOfClass:NSString.class]) {
                    NSString *lower = [(NSString *)value lowercaseString];
                    if ([lower isEqualToString:@"1"] || [lower isEqualToString:@"true"] ||
                        [lower isEqualToString:@"yes"] || [lower isEqualToString:@"on"]) {
                        replacement = @"0";
                    }
                }
                if (replacement) {
                    FLEXingAdRewriteNoteChange(changes, path, key, value, replacement, @"flatKey");
                    dict[key] = replacement;
                    changed++;
                }
                continue;
            }
            if ([value isKindOfClass:NSMutableDictionary.class] ||
                [value isKindOfClass:NSMutableArray.class]) {
                [stack addObject:[key isKindOfClass:NSString.class] ? key : @"?"];
                changed += FLEXingAdRewriteNode(value, keys, depth + 1, budget, stack, changes, disabledPaths);
                [stack removeLastObject];
            }
        }
    } else if ([node isKindOfClass:NSMutableArray.class]) {
        for (id value in (NSMutableArray *)node) {
            if ((*budget)-- <= 0) break;
            if ([value isKindOfClass:NSMutableDictionary.class] ||
                [value isKindOfClass:NSMutableArray.class]) {
                [stack addObject:@"[]"];
                changed += FLEXingAdRewriteNode(value, keys, depth + 1, budget, stack, changes, disabledPaths);
                [stack removeLastObject];
            }
        }
    }
    return changed;
}

/// 有 path 的条目：构建点分路径字典树，一次遍历按下探命中；
/// 数组元素沿用当前节点的子树，因此 "config.items.enableAd" 可命中 items 数组内每一项。
static NSMutableDictionary *FLEXingAdPathTrie(NSArray<NSDictionary<NSString *, id> *> *entries) {
    NSMutableDictionary *root = [NSMutableDictionary dictionary];
    for (NSDictionary<NSString *, id> *entry in entries) {
        NSString *path = entry[@"path"];
        if (![path isKindOfClass:NSString.class] || path.length == 0) continue;
        NSMutableDictionary *cursor = root;
        for (NSString *part in [path componentsSeparatedByString:@"."]) {
            if (part.length == 0) continue;
            NSMutableDictionary *next = cursor[part];
            if (![next isKindOfClass:NSMutableDictionary.class]) {
                next = [NSMutableDictionary dictionary];
                cursor[part] = next;
            }
            cursor = next;
        }
        cursor[@"__entry"] = entry;
    }
    return root;
}

static NSInteger FLEXingAdRewriteTrieNode(id node, NSDictionary *trie,
                                          NSInteger depth, NSInteger *budget,
                                          NSMutableArray<NSString *> *stack,
                                          NSMutableArray *changes,
                                          NSSet<NSString *> *disabledPaths) {
    if (!node || trie.count == 0 || *budget <= 0 || depth > 12) return 0;
    NSInteger changed = 0;

    if ([node isKindOfClass:NSMutableDictionary.class]) {
        NSMutableDictionary *dict = (NSMutableDictionary *)node;
        for (id key in [dict allKeys]) {
            if ((*budget)-- <= 0) break;
            if (![key isKindOfClass:NSString.class]) continue;
            id value = dict[key];
            NSDictionary *next = trie[key];
            if (![next isKindOfClass:NSDictionary.class]) continue;

            NSDictionary *entry = next[@"__entry"];
            if ([entry isKindOfClass:NSDictionary.class] &&
                ![value isKindOfClass:NSDictionary.class] &&
                ![value isKindOfClass:NSArray.class] &&
                ![value isKindOfClass:NSNull.class] &&
                FLEXingAdValueMatchesExpectedType(value, entry[@"expectedType"])) {
                NSString *path = FLEXingAdRewritePath(stack, key);
                NSString *declaredPath = [entry[@"path"] isKindOfClass:NSString.class] ? entry[@"path"] : @"";
                if ([disabledPaths containsObject:path] ||
                    (declaredPath.length > 0 && [disabledPaths containsObject:declaredPath])) {
                    gFLEXingAdRewriteSkippedDisabled++;
                    continue;
                }
                id replacement = FLEXingAdReplacementForEntry(entry);
                NSString *matchedBy = [entry[@"matchedBy"] isKindOfClass:NSString.class] ? entry[@"matchedBy"] : @"path";
                FLEXingAdRewriteNoteChange(changes, path, key, value, replacement, matchedBy);
                dict[key] = replacement;
                changed++;
                continue;
            }
            if ([value isKindOfClass:NSMutableDictionary.class] ||
                [value isKindOfClass:NSMutableArray.class]) {
                [stack addObject:key];
                changed += FLEXingAdRewriteTrieNode(value, next, depth + 1, budget, stack, changes, disabledPaths);
                [stack removeLastObject];
            }
        }
    } else if ([node isKindOfClass:NSMutableArray.class]) {
        for (id value in (NSMutableArray *)node) {
            if ((*budget)-- <= 0) break;
            if ([value isKindOfClass:NSMutableDictionary.class] ||
                [value isKindOfClass:NSMutableArray.class]) {
                [stack addObject:@"[]"];
                changed += FLEXingAdRewriteTrieNode(value, trie, depth + 1, budget, stack, changes, disabledPaths);
                [stack removeLastObject];
            }
        }
    }
    return changed;
}

/// 深拷贝成可变容器；标量原样返回。payload 一般只有几十 KB，不在这里做截断。
static id FLEXingAdDeepMutableCopy(id node, NSInteger depth) {
    if (!node || depth > 10) return node;
    if ([node isKindOfClass:NSDictionary.class]) {
        NSDictionary *source = (NSDictionary *)node;
        NSMutableDictionary *copy = [NSMutableDictionary dictionaryWithCapacity:source.count];
        for (id key in source) {
            copy[key] = FLEXingAdDeepMutableCopy(source[key], depth + 1) ?: [NSNull null];
        }
        return copy;
    }
    if ([node isKindOfClass:NSArray.class]) {
        NSArray *source = (NSArray *)node;
        NSMutableArray *copy = [NSMutableArray arrayWithCapacity:source.count];
        for (id value in source) {
            [copy addObject:FLEXingAdDeepMutableCopy(value, depth + 1) ?: [NSNull null]];
        }
        return copy;
    }
    return node;
}

static id FLEXingHookJSONObjectWithData(Class self, SEL cmd, NSData *data,
                                        NSJSONReadingOptions options, NSError **error) {
    id original = gFLEXingOrigJSONObjectWithData
        ? gFLEXingOrigJSONObjectWithData(self, cmd, data, options, error) : nil;
    if (!original) return original;
    // 运行中撤销授权 / 进入安全模式时，已安装的钩子必须立即失效，不能继续改宿主数据。
    if (!FLEXingIsBundleAdmittedForPatches(gFLEXingAdRewriteBundleID)) return original;
    if ([[FLEXingLaunchGuard sharedGuard] shouldSkipAllRulesForBundle:gFLEXingAdRewriteBundleID]) {
        return original;
    }

    // 配置出口观察（只读）：记录像模块 / 入口配置的数组与带广告语义的开关字段，
    // 产出待确认的候选路径给 dataFlow 与 AI 分析包。与改写开关无关，失败也不影响解析。
    @try {
        FLEXingDataFlowObserveConfigTree(@"NSJSONSerialization", original);
    } @catch (__unused NSException *exception) { }

    if (!FLEXingAdConfigRewriteEnabledForBundle(gFLEXingAdRewriteBundleID)) return original;

    // 改写条目 = 外部情报的配置键 + 用户确认过的配置候选路径（按完整路径匹配，互不覆盖）。
    NSArray<NSDictionary<NSString *, id> *> *extEntries =
        FLEXingExternalLexiconRawAdConfigKeyEntriesForBundle(gFLEXingAdRewriteBundleID) ?: @[];
    NSArray<NSDictionary<NSString *, id> *> *confirmed =
        FLEXingAdConfigConfirmedCandidatesForBundle(gFLEXingAdRewriteBundleID) ?: @[];
    NSMutableArray<NSDictionary<NSString *, id> *> *entries =
        [NSMutableArray arrayWithCapacity:extEntries.count + confirmed.count];
    [entries addObjectsFromArray:extEntries];
    for (NSDictionary *candidate in confirmed) {
        NSString *declaredPath = [candidate[@"declaredPath"] isKindOfClass:NSString.class] ? candidate[@"declaredPath"] : @"";
        if (declaredPath.length == 0) declaredPath = [candidate[@"path"] isKindOfClass:NSString.class] ? candidate[@"path"] : @"";
        if (declaredPath.length == 0) continue;
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[@"path"] = declaredPath;
        entry[@"key"] = candidate[@"key"] ?: @"";
        if (candidate[@"expectedType"]) entry[@"expectedType"] = candidate[@"expectedType"];
        entry[@"replacement"] = candidate[@"replacement"] ?: @0;
        entry[@"matchedBy"] = @"candidate";
        [entries addObject:entry];
    }
    if (entries.count == 0) return original;

    @try {
        NSMutableSet<NSString *> *flatKeys = [NSMutableSet set];
        NSMutableArray<NSDictionary<NSString *, id> *> *pathEntries = [NSMutableArray array];
        for (NSDictionary<NSString *, id> *entry in entries) {
            NSString *key = entry[@"key"];
            NSString *path = entry[@"path"];
            if ([path isKindOfClass:NSString.class] && path.length > 0) {
                [pathEntries addObject:entry];
            } else if ([key isKindOfClass:NSString.class] && key.length > 0) {
                [flatKeys addObject:key];
            }
        }

        gFLEXingAdRewriteParses++;
        NSSet<NSString *> *disabledPaths = FLEXingAdRewriteDisabledPathSet() ?: [NSSet set];
        id mutable = FLEXingAdDeepMutableCopy(original, 0);
        NSInteger budget = 60000;
        NSInteger changed = 0;
        NSMutableArray *changes = [NSMutableArray array];
        if (flatKeys.count > 0) {
            NSMutableArray<NSString *> *stack = [NSMutableArray array];
            changed += FLEXingAdRewriteNode(mutable, flatKeys, 0, &budget, stack, changes, disabledPaths);
        }
        if (pathEntries.count > 0) {
            NSMutableArray<NSString *> *stack = [NSMutableArray array];
            changed += FLEXingAdRewriteTrieNode(mutable, FLEXingAdPathTrie(pathEntries), 0, &budget,
                                                stack, changes, disabledPaths);
        }
        if (changed > 0) {
            gFLEXingAdRewriteRewrittenParses++;
            gFLEXingAdRewriteChangedValues += changed;
            FLEXingAdRewriteCommitChanges(changes);
            NSLog(@"[FlexPatch] 广告配置改写：命中 %ld 个键（%@）",
                  (long)changed, gFLEXingAdRewriteBundleID);
            return mutable;
        }
    } @catch (__unused NSException *exception) {
        // 任何异常都退回原始解析结果，绝不因为改写影响宿主解析。
    }
    return original;
}

void FLEXingAdConfigRewriterStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gFLEXingAdRewriteBundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
        if (gFLEXingAdRewriteBundleID.length == 0) return;

        Class cls = [NSJSONSerialization class];
        SEL sel = @selector(JSONObjectWithData:options:error:);
        Method method = class_getClassMethod(cls, sel);
        if (!method) return;

        IMP originalIMP = method_getImplementation(method);
        IMP hookIMP = (IMP)FLEXingHookJSONObjectWithData;
        // 先保存原实现：即使 Hook 库没有回填 old 指针，也不会丢掉原始解析。
        gFLEXingOrigJSONObjectWithData =
            (id (*)(Class, SEL, NSData *, NSJSONReadingOptions, NSError **))originalIMP;
        if (MSHookMessageEx != NULL) {
            Class metaClass = object_getClass(cls);
            MSHookMessageEx(metaClass, sel, hookIMP,
                            (IMP *)&gFLEXingOrigJSONObjectWithData);
        } else {
            method_setImplementation(method, hookIMP);
        }
    });
}
