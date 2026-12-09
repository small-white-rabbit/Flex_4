//
//  FLEXingAdConfigRewriter.m
//  FlexPatch
//

#import "FLEXingAdConfigRewriter.h"
#import "FLEXingLaunchGuard.h"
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

BOOL FLEXingAdConfigRewriteEnabledForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return NO;
    NSNumber *stored = [[NSUserDefaults standardUserDefaults]
        objectForKey:FLEXingAdRewriteEnabledKey(bundleID)];
    if (stored) return stored.boolValue;
    // 未显式设置：只有导入过该 App 的配置键才默认启用，避免对普通 App 做无意义的 JSON 改写。
    return FLEXingExternalLexiconRawAdConfigKeysForBundle(bundleID).count > 0;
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
static NSInteger FLEXingAdRewriteNode(id node, NSSet<NSString *> *keys,
                                      NSInteger depth, NSInteger *budget) {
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
                // 扁平键没有路径约束，只改「布尔 / 数字 / 布尔字符串」这类开关值，
                // 避免把同名业务字段的文案、枚举字符串清空。
                BOOL changedValue = NO;
                if ([value isKindOfClass:NSNumber.class]) {
                    dict[key] = @0;
                    changedValue = YES;
                } else if ([value isKindOfClass:NSString.class]) {
                    NSString *lower = [(NSString *)value lowercaseString];
                    if ([lower isEqualToString:@"1"] || [lower isEqualToString:@"true"] ||
                        [lower isEqualToString:@"yes"] || [lower isEqualToString:@"on"]) {
                        dict[key] = @"0";
                        changedValue = YES;
                    }
                }
                if (changedValue) changed++;
                continue;
            }
            if ([value isKindOfClass:NSMutableDictionary.class] ||
                [value isKindOfClass:NSMutableArray.class]) {
                changed += FLEXingAdRewriteNode(value, keys, depth + 1, budget);
            }
        }
    } else if ([node isKindOfClass:NSMutableArray.class]) {
        for (id value in (NSMutableArray *)node) {
            if ((*budget)-- <= 0) break;
            if ([value isKindOfClass:NSMutableDictionary.class] ||
                [value isKindOfClass:NSMutableArray.class]) {
                changed += FLEXingAdRewriteNode(value, keys, depth + 1, budget);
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
                                          NSInteger depth, NSInteger *budget) {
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
                dict[key] = FLEXingAdReplacementForEntry(entry);
                changed++;
                continue;
            }
            if ([value isKindOfClass:NSMutableDictionary.class] ||
                [value isKindOfClass:NSMutableArray.class]) {
                changed += FLEXingAdRewriteTrieNode(value, next, depth + 1, budget);
            }
        }
    } else if ([node isKindOfClass:NSMutableArray.class]) {
        for (id value in (NSMutableArray *)node) {
            if ((*budget)-- <= 0) break;
            if ([value isKindOfClass:NSMutableDictionary.class] ||
                [value isKindOfClass:NSMutableArray.class]) {
                changed += FLEXingAdRewriteTrieNode(value, trie, depth + 1, budget);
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
    if (!FLEXingAdConfigRewriteEnabledForBundle(gFLEXingAdRewriteBundleID)) return original;

    NSArray<NSDictionary<NSString *, id> *> *entries =
        FLEXingExternalLexiconRawAdConfigKeyEntriesForBundle(gFLEXingAdRewriteBundleID);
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

        id mutable = FLEXingAdDeepMutableCopy(original, 0);
        NSInteger budget = 60000;
        NSInteger changed = 0;
        if (flatKeys.count > 0) {
            changed += FLEXingAdRewriteNode(mutable, flatKeys, 0, &budget);
        }
        if (pathEntries.count > 0) {
            changed += FLEXingAdRewriteTrieNode(mutable, FLEXingAdPathTrie(pathEntries), 0, &budget);
        }
        if (changed > 0) {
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