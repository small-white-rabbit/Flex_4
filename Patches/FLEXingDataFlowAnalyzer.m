//
//  FLEXingDataFlowAnalyzer.m
//  FlexPatch — 数据生命周期追踪器（2.0，只读）
//
//  说明见头文件。所有可变状态都由 gDataFlowLock 保护；对外输出（诊断快照）一律深拷贝成
//  不可变容器——AI 分析包在后台线程序列化 JSON，不能和主线程上的观察钩子共享可变字典。
//

#import "FLEXingDataFlowAnalyzer.h"
#import "FLEXingHookRegistry.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#import <math.h>
#import <string.h>

#pragma mark - 预算

static const NSUInteger kDFMaxOutletSelectors   = 40;    // 旧版 outlets：selector 上限
static const NSUInteger kDFMaxClassesPerOutlet  = 30;    // 旧版 outlets：每个 selector 的条目类上限
static const NSUInteger kDFMaxEvents            = 400;   // 事件环形缓冲
static const NSUInteger kDFMaxSnapshots         = 60;    // arraySnapshots 出口数
static const NSUInteger kDFMaxSnapshotItems     = 300;   // 单次出口采样条目数
static const NSUInteger kDFMaxSequence          = 60;    // 类序列长度
static const NSUInteger kDFMaxInsertedPerEvent  = 8;     // 单事件列出的新增对象数
static const NSUInteger kDFMaxRegistry          = 3000;  // 对象登记表
static const NSUInteger kDFMaxObservedLists     = 8;     // 一次启动最多观察的列表数
static const NSUInteger kDFMaxListEntries       = 16;    // 列表记录总数（列表重建会产生新指针）
static const NSUInteger kDFMaxRowsPerList       = 300;   // 单列表记录的 indexPath 数
static const NSUInteger kDFMaxRowChanges        = 40;    // 单列表行数变化记录
static const NSUInteger kDFMaxSelects           = 20;    // 单列表点击记录
static const NSUInteger kDFMaxBindingScans      = 600;   // 单列表绑定扫描次数
static const NSUInteger kDFMaxBindingsPerCell   = 6;
static const NSUInteger kDFMaxModelFields       = 12;
// 配置出口观察（configOutlets / configCandidates）：只读、只记有界证据，绝不自动改写。
static const NSUInteger kDFMaxConfigOutlets        = 16;   // 配置出口数
static const NSUInteger kDFMaxConfigCandidates     = 24;   // 候选路径数
static const NSUInteger kDFMaxConfigEntriesShown   = 12;   // 单出口列出的入口数
static const NSUInteger kDFMaxConfigKeysPerEntry   = 8;    // 单入口列出的字段数
static const NSUInteger kDFMaxConfigFieldsPerOutlet = 12;  // 单出口汇总的字段名
static const NSUInteger kDFMaxConfigValueLength    = 48;   // 标量值展示上限
static const NSUInteger kDFMaxConfigNodesPerScan   = 4000; // 单次解析遍历节点预算
static const NSInteger  kDFMaxConfigDepth          = 10;   // 遍历深度上限
static const NSTimeInterval kDFConfigObserveMinGap = 0.05; // 两次观察最小间隔（秒）

#pragma mark - 全局状态

static NSMutableDictionary *gDataFlow;                                   // 旧版 outlets（按 bundle）
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *gFieldCache;
static NSLock *gDataFlowLock;
static CFAbsoluteTime gDFEpoch;

static NSMutableArray<NSDictionary *> *gDFEvents;
static NSUInteger gDFEventSeq;
static NSUInteger gDFEventsDropped;
static NSMutableDictionary<NSString *, NSMutableDictionary *> *gDFSnapshots;
static NSUInteger gDFSnapshotsDropped;
static NSMutableDictionary<NSString *, NSMutableDictionary *> *gDFFilterOutcomes;
static NSMutableDictionary<NSNumber *, NSDictionary *> *gDFRegistry;
static NSUInteger gDFRegistryDropped;

static NSMutableDictionary<NSString *, NSMutableDictionary *> *gDFObservedLists;
static NSMutableArray *gDFListHooks;
static NSMutableSet<NSString *> *gDFListHookKeys;
static NSMutableArray<NSDictionary *> *gDFObsSkipped;
static volatile CFAbsoluteTime gDFObsUntil;
static CFAbsoluteTime gDFObsStartedAt;
static NSTimeInterval gDFObsDuration;
static NSUInteger gDFObsGeneration;
static NSUInteger gDFObsRestored;
static NSUInteger gDFObsDeferred;
static NSUInteger gDFObsStarts;

// 配置出口观察（bundle 隔离同 events：一个注入进程只服务一个 App）。
static NSMutableDictionary<NSString *, NSMutableDictionary *> *gDFConfigOutlets;      // key = 展示路径 data.sections[]
static NSMutableDictionary<NSString *, NSMutableDictionary *> *gDFConfigCandidates;   // key = 展示路径 data.sections[].visible
static NSUInteger gDFConfigCandidatesDropped;
static NSUInteger gDFConfigOutletsDropped;
static CFAbsoluteTime gDFConfigLastObserveAt;

static NSLock *FLEXingDataFlowLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gDataFlow = [NSMutableDictionary dictionary];
        gFieldCache = [NSMutableDictionary dictionary];
        gDataFlowLock = [NSLock new];
        gDFEpoch = CFAbsoluteTimeGetCurrent();
        gDFEvents = [NSMutableArray array];
        gDFSnapshots = [NSMutableDictionary dictionary];
        gDFFilterOutcomes = [NSMutableDictionary dictionary];
        gDFRegistry = [NSMutableDictionary dictionary];
        gDFObservedLists = [NSMutableDictionary dictionary];
        gDFListHooks = [NSMutableArray array];
        gDFListHookKeys = [NSMutableSet set];
        gDFObsSkipped = [NSMutableArray array];
        gDFConfigOutlets = [NSMutableDictionary dictionary];
        gDFConfigCandidates = [NSMutableDictionary dictionary];
    });
    return gDataFlowLock;
}

static NSString *FLEXingDataFlowBundleID(NSString *bundleID) {
    NSString *value = bundleID.length > 0 ? bundleID : NSBundle.mainBundle.bundleIdentifier;
    return value.length > 0 ? value : @"unknown";
}

static NSNumber *FLEXingDFNowMs(void) {
    (void)FLEXingDataFlowLock();
    return @((long long)((CFAbsoluteTimeGetCurrent() - gDFEpoch) * 1000.0));
}

static void FLEXingDFInc(NSMutableDictionary *dict, NSString *key) {
    if (!dict || key.length == 0) return;
    dict[key] = @([dict[key] unsignedIntegerValue] + 1);
}

/// 输出前深拷贝：可变容器 → 不可变容器；以「_」开头的内部键（指针集合等）不输出；
/// 非 JSON 类型降级成字符串，保证后台序列化安全。
static id FLEXingDFDeepCopy(id object, NSUInteger depth) {
    if (!object) return [NSNull null];
    if (depth > 8) return @"(depth-limit)";
    if ([object isKindOfClass:NSString.class]) return [object copy];
    if ([object isKindOfClass:NSNumber.class]) {
        double value = [object doubleValue];
        return isfinite(value) ? object : @0;
    }
    if ([object isKindOfClass:NSNull.class]) return object;
    if ([object isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *copy = [NSMutableDictionary dictionaryWithCapacity:[object count]];
        for (id key in (NSDictionary *)object) {
            if (![key isKindOfClass:NSString.class]) continue;
            if ([(NSString *)key hasPrefix:@"_"]) continue;
            copy[key] = FLEXingDFDeepCopy(((NSDictionary *)object)[key], depth + 1);
        }
        return [copy copy];
    }
    if ([object isKindOfClass:NSArray.class]) {
        NSMutableArray *copy = [NSMutableArray arrayWithCapacity:[object count]];
        for (id value in (NSArray *)object) [copy addObject:FLEXingDFDeepCopy(value, depth + 1)];
        return [copy copy];
    }
    if ([object isKindOfClass:NSSet.class]) return @{@"setCount": @([object count])};
    NSString *text = [object description];
    return text.length > 0 ? [text copy] : @"";
}

#pragma mark - 类判定

static BOOL FLEXingDFIsSystemImageName(const char *imageName) {
    if (!imageName) return NO;
    return strncmp(imageName, "/System/", 8) == 0 || strncmp(imageName, "/usr/lib/", 9) == 0 ||
           strncmp(imageName, "/Developer/", 11) == 0 || strncmp(imageName, "/usr/local/", 11) == 0;
}

static BOOL FLEXingDFIsSystemClass(Class cls) {
    if (!cls) return YES;
    return FLEXingDFIsSystemImageName(class_getImageName(cls));
}

static BOOL FLEXingDFIsOwnClassName(const char *name) {
    if (!name) return YES;
    return strncmp(name, "FLEX", 4) == 0 || strncmp(name, "FlexPatch", 9) == 0;
}

BOOL FLEXingDataFlowClassNameLooksLikeAd(NSString *name) {
    if (name.length == 0) return NO;
    NSString *lower = name.lowercaseString;
    static NSArray<NSString *> *strongWords;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        strongWords = @[@"advert", @"banner", @"splash", @"poster", @"gdt", @"buad",
                        @"pangolin", @"csj", @"noahad", @"admanager", @"adview",
                        @"adcell", @"adbanner", @"adbase", @"adcontainer",
                        @"adsplash", @"adfeed", @"adidentity", @"adslot",
                        @"adlabel", @"adimage", @"adrecommend", @"sponsor", @"promoted"];
    });
    for (NSString *word in strongWords) {
        if ([lower containsString:word]) return YES;
    }
    NSString *leaf = [name componentsSeparatedByString:@"."].lastObject ?: name;
    if ([leaf hasPrefix:@"AD"] || [leaf hasPrefix:@"HCAD"] || [leaf hasPrefix:@"GDT"] ||
        [leaf hasPrefix:@"BUAD"] || [leaf hasPrefix:@"ABU"]) return YES;
    NSRange range = [leaf rangeOfString:@"AD"];
    if (range.location != NSNotFound) {
        NSUInteger next = NSMaxRange(range);
        if (next >= leaf.length) return YES;
        if ([[NSCharacterSet uppercaseLetterCharacterSet] characterIsMember:[leaf characterAtIndex:next]]) return YES;
    }
    return NO;
}

/// 字段名的「广告语义」权重：3 = 明确广告字段，2 = ad 前缀 / 驼峰边界，1 = 类型 / 样式类字段，0 = 不关心。
static NSInteger FLEXingDFFieldHintScore(NSString *name) {
    if (name.length == 0) return 0;
    NSString *lower = name.lowercaseString;
    for (NSString *word in @[@"isad", @"advert", @"sponsor", @"promot", @"commercial", @"adtype",
                             @"adinfo", @"admodel", @"adid", @"adflag", @"marketing"]) {
        if ([lower containsString:word]) return 3;
    }
    if ([lower hasPrefix:@"ad"] || [name containsString:@"Ad"] || [name containsString:@"AD"] ||
        [lower containsString:@"_ad"]) return 2;
    for (NSString *word in @[@"type", @"kind", @"style", @"template", @"category", @"card",
                             @"biz", @"source", @"mode", @"flag", @"cellclass", @"celltype"]) {
        if ([lower containsString:word]) return 1;
    }
    return 0;
}

#pragma mark - 旧版 outlets（字段名反射，接口与输出保持不变）

/// 反射属性 / 实例变量名，不调用任何 getter（避免触发展开、懒加载等副作用）。
/// 广告相关词根排在前面，方便在诊断里第一时间看到 type / ad / info 这类字段。
static NSArray<NSString *> *FLEXingDataFlowFieldNamesForClass(NSString *className) {
    if (className.length == 0) return @[];
    [FLEXingDataFlowLock() lock];
    NSArray<NSString *> *cached = gFieldCache[className];
    [FLEXingDataFlowLock() unlock];
    if (cached) return cached;

    Class cls = NSClassFromString(className);
    if (!cls) return @[];
    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    unsigned int count = 0;
    objc_property_t *properties = class_copyPropertyList(cls, &count);
    for (unsigned int i = 0; i < count && i < 120; i++) {
        const char *name = property_getName(properties[i]);
        if (name) [names addObject:[NSString stringWithUTF8String:name]];
    }
    if (properties) free(properties);

    Ivar *ivars = class_copyIvarList(cls, &count);
    for (unsigned int i = 0; i < count && i < 120; i++) {
        const char *name = ivar_getName(ivars[i]);
        if (!name) continue;
        NSString *value = [NSString stringWithUTF8String:name];
        if ([value hasPrefix:@"_"]) value = [value substringFromIndex:1];
        if (value.length > 0) [names addObject:value];
    }
    if (ivars) free(ivars);

    NSArray<NSString *> *hints = @[@"ad", @"type", @"flag", @"info", @"status", @"kind",
                                   @"ext", @"goods", @"live", @"story", @"episode", @"chapter",
                                   @"video", @"item", @"cell", @"model"];
    NSMutableArray<NSString *> *ordered = [NSMutableArray array];
    NSMutableArray<NSString *> *rest = [NSMutableArray array];
    for (NSString *name in names) {
        NSString *lower = name.lowercaseString;
        BOOL interesting = NO;
        for (NSString *hint in hints) {
            if ([lower containsString:hint]) { interesting = YES; break; }
        }
        if (interesting) {
            [ordered addObject:name];
        } else {
            [rest addObject:name];
        }
        if (ordered.count >= 24) break;
    }
    NSMutableArray<NSString *> *result = [NSMutableArray arrayWithArray:ordered];
    [result addObjectsFromArray:[rest subarrayWithRange:NSMakeRange(0, MIN(rest.count, 8))]];
    if (result.count > 24) [result removeObjectsInRange:NSMakeRange(24, result.count - 24)];

    [FLEXingDataFlowLock() lock];
    gFieldCache[className] = [result copy];
    [FLEXingDataFlowLock() unlock];
    return [result copy];
}

static BOOL FLEXingDataFlowIsModel(id item) {
    if (!item) return NO;
    return ![item isKindOfClass:NSString.class] &&
           ![item isKindOfClass:NSNumber.class] &&
           ![item isKindOfClass:NSNull.class] &&
           ![item isKindOfClass:NSArray.class] &&
           ![item isKindOfClass:NSDictionary.class];
}

static void FLEXingDFLegacyObserve(NSString *selector, NSArray *items) {
    if (selector.length == 0 || items.count == 0) return;
    NSString *bundleID = FLEXingDataFlowBundleID(nil);

    NSMutableDictionary *outlets = nil;
    NSMutableDictionary *selectorEntry = nil;
    [FLEXingDataFlowLock() lock];
    outlets = gDataFlow[bundleID];
    if (!outlets) {
        outlets = [NSMutableDictionary dictionary];
        gDataFlow[bundleID] = outlets;
    }
    if (outlets.count >= kDFMaxOutletSelectors && !outlets[selector]) {
        [FLEXingDataFlowLock() unlock];
        return;
    }
    selectorEntry = outlets[selector];
    if (!selectorEntry) {
        selectorEntry = [NSMutableDictionary dictionary];
        outlets[selector] = selectorEntry;
    }
    [FLEXingDataFlowLock() unlock];

    NSInteger inspected = 0;
    for (id item in items) {
        if (inspected >= 8) break;
        if (!FLEXingDataFlowIsModel(item)) continue;
        inspected++;
        NSString *className = NSStringFromClass([item class]);
        if (className.length == 0) continue;

        // 反射放在锁外做，避免与观察记录的读锁嵌套。
        NSArray<NSString *> *fields = FLEXingDataFlowFieldNamesForClass(className);

        [FLEXingDataFlowLock() lock];
        if (selectorEntry.count >= kDFMaxClassesPerOutlet && !selectorEntry[className]) {
            [FLEXingDataFlowLock() unlock];
            continue;
        }
        NSMutableDictionary *entry = selectorEntry[className];
        if (!entry) {
            entry = [NSMutableDictionary dictionaryWithDictionary:@{
                @"class": className,
                @"seen": @0,
                @"fields": fields,
            }];
            selectorEntry[className] = entry;
        }
        entry[@"seen"] = @([entry[@"seen"] integerValue] + 1);
        [FLEXingDataFlowLock() unlock];
    }
}

#pragma mark - 事件 / 数组快照 / 对象登记

/// 调用方必须持有锁。指针只做数值登记，从不解引用。
static void FLEXingDFRegisterLocked(uintptr_t raw, NSString *className, NSString *source,
                                    NSUInteger index, NSString *eventId) {
    if (raw == 0 || className.length == 0) return;
    NSNumber *key = @(raw);
    NSDictionary *existing = gDFRegistry[key];
    // 指针被复用成别的类时覆盖旧记录，避免把新对象误认成旧模型。
    if (existing && [existing[@"className"] isEqualToString:className]) return;
    if (!existing && gDFRegistry.count >= kDFMaxRegistry) {
        gDFRegistryDropped++;
        return;
    }
    gDFRegistry[key] = @{
        @"objectId": [NSString stringWithFormat:@"0x%lx", (unsigned long)raw],
        @"className": className,
        @"source": source ?: @"",
        @"index": @(index),
        @"eventId": eventId ?: @""
    };
}

static void FLEXingDFPushEventLocked(NSDictionary *event) {
    if (!event) return;
    if (gDFEvents.count >= kDFMaxEvents) {
        [gDFEvents removeObjectAtIndex:0];
        gDFEventsDropped++;
    }
    [gDFEvents addObject:event];
}

static void FLEXingDFRecordArrayEvent(NSString *hostClass, NSString *selector, NSArray *items) {
    NSUInteger count = 0;
    NSUInteger limit = 0;
    NSMutableArray<NSNumber *> *pointers = [NSMutableArray array];
    NSMutableArray<NSString *> *classes = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *histogram = [NSMutableDictionary dictionary];
    @try {
        count = items.count;
        limit = MIN(count, kDFMaxSnapshotItems);
        for (NSUInteger i = 0; i < limit; i++) {
            id item = items[i];
            Class cls = item ? object_getClass(item) : Nil;
            NSString *className = cls ? (NSStringFromClass(cls) ?: @"?") : @"(nil)";
            [pointers addObject:@((uintptr_t)(__bridge void *)item)];
            [classes addObject:className];
            histogram[className] = @([histogram[className] unsignedIntegerValue] + 1);
        }
    } @catch (__unused NSException *exception) {
        return;
    }

    NSString *host = hostClass.length > 0 ? hostClass : @"";
    NSString *key = [NSString stringWithFormat:@"%@|%@", host, selector];
    NSNumber *nowMs = FLEXingDFNowMs();

    [FLEXingDataFlowLock() lock];
    NSMutableDictionary *snapshot = gDFSnapshots[key];
    BOOL first = (snapshot == nil);
    if (first) {
        if (gDFSnapshots.count >= kDFMaxSnapshots) {
            gDFSnapshotsDropped++;
            [FLEXingDataFlowLock() unlock];
            return;
        }
        snapshot = [NSMutableDictionary dictionary];
        snapshot[@"key"] = key;
        snapshot[@"hostClass"] = host;
        snapshot[@"selector"] = selector;
        snapshot[@"calls"] = @0;
        snapshot[@"repeatCalls"] = @0;
        snapshot[@"firstSeenMs"] = nowMs;
        gDFSnapshots[key] = snapshot;
    }
    NSUInteger previousCount = first ? 0 : [snapshot[@"lastCount"] unsignedIntegerValue];
    NSSet *previousPointers = [snapshot[@"_pointers"] isKindOfClass:NSSet.class] ? snapshot[@"_pointers"] : [NSSet set];
    NSSet *currentPointers = [NSSet setWithArray:pointers];

    NSMutableArray *inserted = [NSMutableArray array];
    NSMutableArray *adLike = [NSMutableArray array];
    NSUInteger insertedCount = 0;
    NSUInteger removedCount = 0;
    for (NSUInteger i = 0; i < pointers.count; i++) {
        BOOL isNew = first || ![previousPointers containsObject:pointers[i]];
        if (!isNew) continue;
        if (!first) insertedCount++;
        NSDictionary *row = @{
            @"objectId": [NSString stringWithFormat:@"0x%lx", (unsigned long)[pointers[i] unsignedLongValue]],
            @"className": classes[i],
            @"index": @(i)
        };
        if (!first && inserted.count < kDFMaxInsertedPerEvent) [inserted addObject:row];
        if (adLike.count < kDFMaxInsertedPerEvent && FLEXingDataFlowClassNameLooksLikeAd(classes[i])) [adLike addObject:row];
    }
    if (!first) {
        for (NSNumber *pointer in previousPointers) {
            if (![currentPointers containsObject:pointer]) removedCount++;
        }
    }

    snapshot[@"calls"] = @([snapshot[@"calls"] unsignedIntegerValue] + 1);
    BOOL changed = first || count != previousCount || insertedCount > 0 || removedCount > 0;
    NSString *eventId = snapshot[@"lastEventId"];
    if (changed) {
        gDFEventSeq++;
        eventId = [NSString stringWithFormat:@"df%lu", (unsigned long)gDFEventSeq];
        NSString *type = first ? @"array_first_seen"
                       : (count > previousCount ? @"array_grow"
                       : (count < previousCount ? @"array_shrink" : @"array_replace"));
        FLEXingDFPushEventLocked(@{
            @"eventId": eventId,
            @"eventType": type,
            @"relationKind": @"dataFlowEdge",
            @"evidence": @"runtime_observed",
            @"tMs": nowMs,
            @"hostClass": host,
            @"selector": selector,
            @"beforeCount": @(previousCount),
            @"afterCount": @(count),
            @"insertedCount": @(insertedCount),
            @"removedCount": @(removedCount),
            @"insertedObjects": [inserted copy],
            @"adLikeObjects": [adLike copy],
            @"sampledItems": @(limit),
            @"sampled": @(count > limit)
        });
    } else {
        snapshot[@"repeatCalls"] = @([snapshot[@"repeatCalls"] unsignedIntegerValue] + 1);
    }
    NSInteger firstAdIndex = -1;
    for (NSUInteger i = 0; i < classes.count; i++) {
        if (FLEXingDataFlowClassNameLooksLikeAd(classes[i])) { firstAdIndex = (NSInteger)i; break; }
    }
    snapshot[@"lastCount"] = @(count);
    snapshot[@"lastSeenMs"] = nowMs;
    snapshot[@"lastEventId"] = eventId ?: @"";
    snapshot[@"firstAdIndex"] = @(firstAdIndex);
    snapshot[@"classHistogram"] = [histogram copy];
    snapshot[@"sequence"] = [classes subarrayWithRange:NSMakeRange(0, MIN(classes.count, kDFMaxSequence))];
    snapshot[@"_pointers"] = currentPointers;
    for (NSUInteger i = 0; i < pointers.count; i++) {
        FLEXingDFRegisterLocked((uintptr_t)[pointers[i] unsignedLongValue], classes[i], selector, i, eventId);
    }
    [FLEXingDataFlowLock() unlock];
}

void FLEXingDataFlowObserveOutletFromHost(NSString *hostClass, NSString *selector, NSArray *items) {
    if (selector.length == 0 || ![items isKindOfClass:NSArray.class]) return;
    FLEXingDFLegacyObserve(selector, items);
    FLEXingDFRecordArrayEvent(hostClass, selector, items);
}

void FLEXingDataFlowObserveOutlet(NSString *selector, NSArray *items) {
    FLEXingDataFlowObserveOutletFromHost(nil, selector, items);
}

void FLEXingDataFlowNoteFilterOutcome(NSString *hostClass, NSString *selector,
                                      NSUInteger beforeCount, NSUInteger afterCount) {
    if (selector.length == 0) return;
    NSString *host = hostClass.length > 0 ? hostClass : @"";
    NSString *key = [NSString stringWithFormat:@"%@|%@", host, selector];
    NSNumber *nowMs = FLEXingDFNowMs();
    [FLEXingDataFlowLock() lock];
    NSMutableDictionary *row = gDFFilterOutcomes[key];
    if (!row) {
        if (gDFFilterOutcomes.count >= kDFMaxSnapshots) {
            [FLEXingDataFlowLock() unlock];
            return;
        }
        row = [@{@"key": key, @"hostClass": host, @"selector": selector,
                 @"calls": @0, @"removedTotal": @0} mutableCopy];
        gDFFilterOutcomes[key] = row;
    }
    row[@"calls"] = @([row[@"calls"] unsignedIntegerValue] + 1);
    NSUInteger removed = beforeCount > afterCount ? beforeCount - afterCount : 0;
    row[@"removedTotal"] = @([row[@"removedTotal"] unsignedIntegerValue] + removed);
    row[@"lastBefore"] = @(beforeCount);
    row[@"lastAfter"] = @(afterCount);
    row[@"lastMs"] = nowMs;
    [FLEXingDataFlowLock() unlock];
}

#pragma mark - 配置出口观察（只读，候选改写路径来源）

/// 单次 JSON 解析的收集器：遍历过程不持锁，结束后一次性并入全局表（与事件记录同一套预算思路）。
/// 只做容器遍历 + 标量读取，不调用任何 getter，不修改传入对象。
@interface FLEXingDFConfigScan : NSObject
@property (nonatomic, copy) NSString *source;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary *> *outlets;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary *> *candidates;
@property (nonatomic, assign) NSUInteger budget;
@property (nonatomic, assign) NSUInteger droppedOutlets;
@property (nonatomic, assign) NSUInteger droppedCandidates;
@end
@implementation FLEXingDFConfigScan
- (instancetype)init {
    if ((self = [super init])) {
        _outlets = [NSMutableDictionary dictionary];
        _candidates = [NSMutableDictionary dictionary];
    }
    return self;
}
@end

/// 路径拼接与配置改写模块同口径：数组层用「[]」直接接在上一段后面（data.sections[].visible）。
static NSString *FLEXingDFConfigJoinPath(NSArray<NSString *> *stack, NSString *key) {
    NSMutableString *path = [NSMutableString string];
    for (NSString *part in stack) {
        if ([part isEqualToString:@"[]"]) { [path appendString:@"[]"]; continue; }
        if (path.length > 0) [path appendString:@"."];
        [path appendString:part];
    }
    if (key.length > 0) {
        if (path.length > 0) [path appendString:@"."];
        [path appendString:key];
    }
    return [path copy];
}

static NSString *FLEXingDFConfigValueText(id value) {
    if (!value) return @"(nil)";
    if ([value isKindOfClass:NSString.class]) {
        NSString *text = (NSString *)value;
        return text.length > kDFMaxConfigValueLength
            ? [[text substringToIndex:kDFMaxConfigValueLength] stringByAppendingString:@"…"] : [text copy];
    }
    if ([value isKindOfClass:NSNumber.class]) {
        if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return [value boolValue] ? @"true" : @"false";
        return [value stringValue] ?: @"";
    }
    if ([value isKindOfClass:NSDictionary.class]) return @"(dict)";
    if ([value isKindOfClass:NSArray.class]) return @"(array)";
    return NSStringFromClass([value class]) ?: @"?";
}

/// 开关字段名：精确名单 + 驼峰 / 下划线常见拼写（showAd / adEnable / isAdVisible）。
/// 含计数、时间、标题、ID、类型这类后缀的一律不算开关，避免把 displayCount 当开关。
static BOOL FLEXingDFConfigKeyIsSwitch(NSString *key) {
    if (key.length == 0) return NO;
    NSString *lower = key.lowercaseString;
    static NSSet<NSString *> *exact;
    static NSArray<NSString *> *stems;
    static NSArray<NSString *> *nonSwitchWords;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exact = [NSSet setWithArray:@[@"enable", @"enabled", @"isenable", @"isenabled", @"show", @"isshow",
                                      @"visible", @"isvisible", @"display", @"isdisplay", @"displayed", @"isdisplayed",
                                      @"open", @"isopen", @"switch", @"switchon", @"switch_on", @"turnon", @"turn_on",
                                      @"ison", @"is_on"]];
        stems = @[@"show", @"enable", @"enabled", @"visible", @"display", @"displayed", @"open", @"switch"];
        nonSwitchWords = @[@"count", @"num", @"number", @"time", @"duration", @"delay", @"index", @"idx",
                           @"title", @"name", @"text", @"url", @"urls", @"type", @"code", @"desc", @"msg",
                           @"tips", @"icon", @"img", @"image", @"style", @"color", @"id", @"ids"];
    });
    for (NSString *bad in nonSwitchWords) {
        if ([lower containsString:bad]) return NO;
    }
    if ([exact containsObject:lower]) return YES;
    if (lower.length > 24) return NO;
    for (NSString *stem in stems) {
        if ([lower hasPrefix:stem] || [lower hasSuffix:stem]) return YES;
    }
    if (([lower hasPrefix:@"is"] || [lower hasPrefix:@"has"]) && lower.length >= 4) {
        for (NSString *stem in stems) {
            if ([lower containsString:stem]) return YES;
        }
    }
    return NO;
}

/// 开关值：只接受布尔 / 数字 / "0" "1" "true" "false" "yes" "no" "on" "off" 这类可安全置 0 的标量。
static BOOL FLEXingDFConfigIsSwitchValue(id value) {
    if ([value isKindOfClass:NSNumber.class]) return YES;
    if ([value isKindOfClass:NSString.class]) {
        NSString *lower = [(NSString *)value lowercaseString];
        return [@[@"0", @"1", @"true", @"false", @"yes", @"no", @"on", @"off"] containsObject:lower];
    }
    return NO;
}

static BOOL FLEXingDFConfigValueIsOff(id value) {
    if ([value isKindOfClass:NSNumber.class]) return ![value boolValue];
    if ([value isKindOfClass:NSString.class]) {
        return [@[@"0", @"false", @"no", @"off"] containsObject:[(NSString *)value lowercaseString]];
    }
    return NO;
}

/// 候选改写值：布尔 / 数字 → 0（NSNumber），字符串开关 → "0"；同时回填 expectedType，
/// 与 FLEXingAdConfigRewriter 的类型校验口径一致，避免把同名字段改错类型。
static id FLEXingDFConfigReplacementForSwitch(id value, NSString **outType) {
    if ([value isKindOfClass:NSNumber.class]) {
        BOOL isBool = CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
        if (outType) *outType = isBool ? @"boolean" : @"number";
        return @0;
    }
    if ([value isKindOfClass:NSString.class]) {
        if (outType) *outType = @"string";
        return @"0";
    }
    return nil;
}

/// 字符串里的广告语义：只认硬信号（广告二字、SDK 前缀、分隔后的整词 ad/ads、驼峰边界的 Ad/ad+大写），
/// 不认 recommend / banner / sponsor 这类宽松词——数据层过滤的教训同样适用于配置层。
static BOOL FLEXingDFConfigTextHasAdSignal(NSString *text) {
    if (text.length == 0) return NO;
    if ([text rangeOfString:@"广告"].location != NSNotFound) return YES;
    // 长文案（整段 HTML / 描述）只看前缀：避免在 JSON 解析热路径上为大字符串做
    // lowercase 复制与逐词切分，拖慢宿主解析。
    if (text.length > 256) text = [text substringToIndex:256];
    NSString *lower = text.lowercaseString;
    static NSArray<NSString *> *strong;
    static NSCharacterSet *seps;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        strong = @[@"advert", @"gdt", @"buad", @"csj", @"pangle", @"sigmob", @"mintegral", @"applovin",
                   @"ksad", @"kwaiads", @"adslot", @"adunit", @"adzone", @"adbanner", @"adcard", @"adfeed",
                   @"adtag", @"adview", @"adtype", @"adinfo", @"adconfig", @"adpos", @"adlayer", @"admark",
                   @"adflag", @"adshow", @"adenable"];
        seps = [NSCharacterSet characterSetWithCharactersInString:@"_-. /\\:[]&=,|~"];
    });
    for (NSString *word in strong) {
        if ([lower containsString:word]) return YES;
    }
    for (NSString *token in [lower componentsSeparatedByCharactersInSet:seps]) {
        if ([token isEqualToString:@"ad"] || [token isEqualToString:@"ads"]) return YES;
    }
    const char *s = text.UTF8String;
    if (!s) return NO;
    size_t n = strlen(s);
    for (size_t i = 0; i + 1 < n; i++) {
        char c0 = s[i], c1 = s[i + 1];
        if (!((c0 == 'a' || c0 == 'A') && (c1 == 'd' || c1 == 'D'))) continue;
        char prev = i > 0 ? s[i - 1] : '\0';
        char next = (i + 2 < n) ? s[i + 2] : '\0';
        BOOL prevBoundary = (prev == '\0' || prev == '_' || prev == '-' || prev == '.' || prev == '/' ||
                             prev == ' ' || prev == '[' || prev == '&' || prev == '=');
        BOOL nextBoundary = (next == '\0' || next == '_' || next == '-' || next == '.' || next == '/' ||
                             next == ' ' || next == ']' || next == '&');
        BOOL prevLower = (prev >= 'a' && prev <= 'z');
        BOOL prevDigit = (prev >= '0' && prev <= '9');
        BOOL nextUpper = (next >= 'A' && next <= 'Z');
        if (prevBoundary && nextUpper) return YES;                          // adSlot / AdSlot
        if ((prevBoundary || prevLower || prevDigit) && nextBoundary && (c0 == 'A' || c1 == 'D')) return YES; // showAd / AD
        if (prevBoundary && c0 == 'a' && c1 == 'd' && (i + 2 < n) && s[i + 2] == 's') {   // ads / adsFeed
            char after = (i + 3 < n) ? s[i + 3] : '\0';
            if (after == '\0' || after == '_' || after == '-' || after == '.' || after == '/' || after == ' ' ||
                (after >= 'A' && after <= 'Z')) return YES;
        }
    }
    return NO;
}

/// 判断一条配置入口（数组里的字典）是否值得给出候选路径：
/// 同一字典里既有可安全置 0 的开关字段，又有广告硬信号（字段名或标量值）。
static void FLEXingDFConfigConsiderEntry(NSDictionary *dict, NSArray<NSString *> *stack,
                                         NSString *outletPath, FLEXingDFConfigScan *scan) {
    if (![dict isKindOfClass:NSDictionary.class] || dict.count == 0) return;
    NSMutableArray<NSString *> *switchKeys = [NSMutableArray array];
    NSUInteger scanned = 0;
    for (id rawKey in dict) {
        if (scanned++ >= 32) break;
        if (![rawKey isKindOfClass:NSString.class]) continue;
        NSString *key = (NSString *)rawKey;
        id value = dict[key];
        if ([value isKindOfClass:NSDictionary.class] || [value isKindOfClass:NSArray.class] ||
            [value isKindOfClass:NSNull.class]) continue;
        if (FLEXingDFConfigKeyIsSwitch(key) && FLEXingDFConfigIsSwitchValue(value)) {
            if (switchKeys.count < 3) [switchKeys addObject:key];
        }
    }
    if (switchKeys.count == 0) return;

    NSString *signal = nil;
    NSUInteger signalScanned = 0;
    for (id rawKey in dict) {
        if (signalScanned++ >= 64) break;
        if (![rawKey isKindOfClass:NSString.class]) continue;
        NSString *key = (NSString *)rawKey;
        id value = dict[key];
        if ([value isKindOfClass:NSString.class] && FLEXingDFConfigTextHasAdSignal((NSString *)value)) {
            signal = [NSString stringWithFormat:@"%@=%@", key, FLEXingDFConfigValueText(value)];
            break;
        }
    }
    if (!signal) {
        for (NSString *key in switchKeys) {
            if (FLEXingDFConfigTextHasAdSignal(key)) {
                signal = [NSString stringWithFormat:@"开关字段 %@", key];
                break;
            }
        }
    }
    if (!signal) {
        NSUInteger keyScanned = 0;
        for (id rawKey in dict) {
            if (keyScanned++ >= 64) break;
            if (![rawKey isKindOfClass:NSString.class]) continue;
            NSString *key = (NSString *)rawKey;
            if (FLEXingDFConfigTextHasAdSignal(key)) {
                signal = [NSString stringWithFormat:@"字段 %@", key];
                break;
            }
        }
    }
    if (!signal) return;

    NSString *switchKey = nil;
    for (NSString *key in switchKeys) {
        if (FLEXingDFConfigTextHasAdSignal(key)) { switchKey = key; break; }
    }
    if (!switchKey) switchKey = switchKeys.firstObject;
    id switchValue = dict[switchKey];
    if (FLEXingDFConfigValueIsOff(switchValue)) return;   // 已经是关的，不需要候选

    NSString *type = nil;
    id replacement = FLEXingDFConfigReplacementForSwitch(switchValue, &type);
    if (!replacement) return;
    NSString *path = FLEXingDFConfigJoinPath(stack, switchKey);
    if (path.length == 0) return;

    NSMutableDictionary *cand = scan.candidates[path];
    if (!cand) {
        if (scan.candidates.count >= kDFMaxConfigCandidates) { scan.droppedCandidates++; return; }
        cand = [NSMutableDictionary dictionary];
        cand[@"path"] = path;
        cand[@"key"] = switchKey;
        cand[@"expectedType"] = type ?: @"";
        cand[@"replacement"] = replacement;
        cand[@"currentValue"] = FLEXingDFConfigValueText(switchValue);
        cand[@"adSignal"] = signal;
        cand[@"why"] = [NSString stringWithFormat:@"开关 %@=%@，同条目带广告语义（%@）",
                        switchKey, FLEXingDFConfigValueText(switchValue), signal];
        cand[@"outletPath"] = outletPath ?: @"";
        cand[@"source"] = scan.source ?: @"";
        cand[@"hits"] = @0;
        cand[@"_firstMs"] = FLEXingDFNowMs();
        scan.candidates[path] = cand;
    }
    cand[@"hits"] = @([cand[@"hits"] unsignedIntegerValue] + 1);
    cand[@"currentValue"] = FLEXingDFConfigValueText(switchValue);
    cand[@"_lastMs"] = FLEXingDFNowMs();
}

/// 给一个配置出口追加「入口样本」：只保留有限个字段的标量摘要（优先开关 / 类型 / 名字类字段），
/// 让 AI 分析包与界面能看出「这个数组装的是什么配置」，而不是只看到一个路径。
static void FLEXingDFConfigAppendSample(FLEXingDFConfigScan *scan, NSString *outletPath,
                                        NSDictionary *dict, NSUInteger index) {
    if (outletPath.length == 0 || ![dict isKindOfClass:NSDictionary.class] || dict.count == 0) return;
    NSMutableDictionary *meta = scan.outlets[outletPath];
    if (!meta) return;
    NSMutableArray *samples = meta[@"samples"];
    if (samples.count >= kDFMaxConfigEntriesShown) return;

    NSMutableArray<NSString *> *keys = [meta[@"keys"] mutableCopy] ?: [NSMutableArray array];
    NSUInteger rawScanned = 0;
    for (id rawKey in dict) {
        if (rawScanned++ >= 64) break;
        if (![rawKey isKindOfClass:NSString.class]) continue;
        NSString *key = (NSString *)rawKey;
        if ([keys containsObject:key]) continue;
        if (keys.count >= kDFMaxConfigFieldsPerOutlet) break;
        [keys addObject:key];
    }
    meta[@"keys"] = [keys copy];

    NSMutableArray<NSString *> *ordered = [NSMutableArray array];
    for (id rawKey in dict) {
        if (ordered.count >= 64) break;
        if (![rawKey isKindOfClass:NSString.class]) continue;
        NSString *key = (NSString *)rawKey;
        NSString *lower = key.lowercaseString;
        if (FLEXingDFConfigKeyIsSwitch(key) || [lower containsString:@"type"] || [lower isEqualToString:@"kind"] ||
            [lower isEqualToString:@"biz"] || [lower isEqualToString:@"name"] || [lower isEqualToString:@"title"] ||
            [lower isEqualToString:@"id"] || [lower isEqualToString:@"tab"] || [lower isEqualToString:@"tabid"] ||
            [lower isEqualToString:@"module"] || [lower isEqualToString:@"section"]) {
            [ordered addObject:key];
        }
    }
    for (id rawKey in dict) {
        if (ordered.count >= 64) break;
        if (![rawKey isKindOfClass:NSString.class]) continue;
        NSString *key = (NSString *)rawKey;
        if (![ordered containsObject:key]) [ordered addObject:key];
    }
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    for (NSString *key in ordered) {
        if (fields.count >= kDFMaxConfigKeysPerEntry) break;
        id value = dict[key];
        if ([value isKindOfClass:NSDictionary.class] || [value isKindOfClass:NSArray.class]) continue;
        fields[key] = FLEXingDFConfigValueText(value);
    }
    [samples addObject:@{@"index": @(index), @"fields": [fields copy]}];
}

static void FLEXingDFConfigWalk(id node, NSMutableArray<NSString *> *stack, NSString *outletPath,
                                NSInteger depth, FLEXingDFConfigScan *scan) {
    if (!node || scan.budget == 0 || depth > kDFMaxConfigDepth) return;
    scan.budget--;
    if ([node isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = (NSDictionary *)node;
        if (outletPath.length > 0) FLEXingDFConfigConsiderEntry(dict, stack, outletPath, scan);
        NSUInteger visited = 0;
        for (id rawKey in dict) {
            if (scan.budget == 0 || visited++ >= 64) break;
            if (![rawKey isKindOfClass:NSString.class]) continue;
            id value = dict[rawKey];
            if ([value isKindOfClass:NSDictionary.class] || [value isKindOfClass:NSArray.class]) {
                [stack addObject:(NSString *)rawKey];
                FLEXingDFConfigWalk(value, stack, outletPath, depth + 1, scan);
                [stack removeLastObject];
            }
        }
    } else if ([node isKindOfClass:NSArray.class]) {
        NSArray *arr = (NSArray *)node;
        NSString *myOutlet = outletPath;
        BOOL opened = NO;
        if (outletPath.length == 0 && arr.count >= 2) {
            NSUInteger dictCount = 0;
            NSUInteger probe = MIN(arr.count, (NSUInteger)8);
            for (NSUInteger i = 0; i < probe; i++) {
                if ([arr[i] isKindOfClass:NSDictionary.class]) dictCount++;
            }
            if (dictCount >= 2) {
                NSString *path = [FLEXingDFConfigJoinPath(stack, nil) stringByAppendingString:@"[]"];
                if (path.length > 0) {
                    NSMutableDictionary *meta = scan.outlets[path];
                    if (!meta) {
                        if (scan.outlets.count >= kDFMaxConfigOutlets) {
                            scan.droppedOutlets++;
                        } else {
                            meta = [NSMutableDictionary dictionary];
                            meta[@"path"] = path;
                            meta[@"source"] = scan.source ?: @"";
                            meta[@"hits"] = @0;
                            meta[@"itemCount"] = @0;
                            meta[@"keys"] = @[];
                            meta[@"samples"] = [NSMutableArray array];
                            scan.outlets[path] = meta;
                        }
                    }
                    if (meta) {
                        myOutlet = path;
                        opened = YES;
                        meta[@"hits"] = @([meta[@"hits"] unsignedIntegerValue] + 1);
                        meta[@"itemCount"] = @(arr.count);
                    }
                }
            }
        }
        NSUInteger visited = 0;
        for (NSUInteger i = 0; i < arr.count; i++) {
            if (scan.budget == 0 || visited++ >= 200) break;
            id item = arr[i];
            BOOL isContainer = [item isKindOfClass:NSDictionary.class] || [item isKindOfClass:NSArray.class];
            if (!isContainer) continue;
            if (opened && myOutlet.length > 0 && [item isKindOfClass:NSDictionary.class]) {
                FLEXingDFConfigAppendSample(scan, myOutlet, (NSDictionary *)item, i);
            }
            [stack addObject:@"[]"];
            FLEXingDFConfigWalk(item, stack, myOutlet, depth + 1, scan);
            [stack removeLastObject];
        }
    }
}

void FLEXingDataFlowObserveConfigTree(NSString *source, id jsonRoot) {
    if (!jsonRoot) return;
    if (![jsonRoot isKindOfClass:NSDictionary.class] && ![jsonRoot isKindOfClass:NSArray.class]) return;
    (void)FLEXingDataFlowLock();
    // 节流：轮询 / 流式接口短时间反复解析时，不重复做整树遍历。
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gDFConfigLastObserveAt > 0 && now - gDFConfigLastObserveAt < kDFConfigObserveMinGap) return;
    gDFConfigLastObserveAt = now;

    FLEXingDFConfigScan *scan = [FLEXingDFConfigScan new];
    scan.source = source ?: @"";
    scan.budget = kDFMaxConfigNodesPerScan;
    NSMutableArray<NSString *> *stack = [NSMutableArray array];
    @try {
        FLEXingDFConfigWalk(jsonRoot, stack, nil, 0, scan);
    } @catch (__unused NSException *exception) {
        return;   // 观察失败只丢本次样本，绝不向上抛给宿主解析
    }
    if (scan.outlets.count == 0 && scan.candidates.count == 0 &&
        scan.droppedOutlets == 0 && scan.droppedCandidates == 0) return;

    NSNumber *nowMs = FLEXingDFNowMs();
    [FLEXingDataFlowLock() lock];
    gDFConfigOutletsDropped += scan.droppedOutlets;
    gDFConfigCandidatesDropped += scan.droppedCandidates;
    for (NSString *path in scan.outlets) {
        NSMutableDictionary *meta = scan.outlets[path];
        NSMutableDictionary *existing = gDFConfigOutlets[path];
        if (!existing) {
            if (gDFConfigOutlets.count >= kDFMaxConfigOutlets) { gDFConfigOutletsDropped++; continue; }
            existing = [meta mutableCopy];
            existing[@"samples"] = [meta[@"samples"] copy] ?: @[];
            existing[@"keys"] = [meta[@"keys"] copy] ?: @[];
            existing[@"_firstMs"] = nowMs;
            existing[@"_lastMs"] = nowMs;
            gDFConfigOutlets[path] = existing;
            continue;
        }
        existing[@"hits"] = @([existing[@"hits"] unsignedIntegerValue] + [meta[@"hits"] unsignedIntegerValue]);
        existing[@"itemCount"] = meta[@"itemCount"] ?: existing[@"itemCount"];
        existing[@"_lastMs"] = nowMs;
        NSMutableArray *keys = [existing[@"keys"] mutableCopy] ?: [NSMutableArray array];
        for (NSString *key in ([meta[@"keys"] isKindOfClass:NSArray.class] ? meta[@"keys"] : @[])) {
            if (![keys containsObject:key] && keys.count < kDFMaxConfigFieldsPerOutlet) [keys addObject:key];
        }
        existing[@"keys"] = [keys copy];
        NSMutableArray *samples = [existing[@"samples"] mutableCopy] ?: [NSMutableArray array];
        for (NSDictionary *sample in ([meta[@"samples"] isKindOfClass:NSArray.class] ? meta[@"samples"] : @[])) {
            if (samples.count >= kDFMaxConfigEntriesShown) break;
            [samples addObject:sample];
        }
        existing[@"samples"] = [samples copy];
    }
    for (NSString *path in scan.candidates) {
        NSMutableDictionary *cand = scan.candidates[path];
        NSMutableDictionary *existing = gDFConfigCandidates[path];
        if (!existing) {
            if (gDFConfigCandidates.count >= kDFMaxConfigCandidates) { gDFConfigCandidatesDropped++; continue; }
            existing = [cand mutableCopy];
            existing[@"_firstMs"] = nowMs;
            existing[@"_lastMs"] = nowMs;
            gDFConfigCandidates[path] = existing;
            continue;
        }
        existing[@"hits"] = @([existing[@"hits"] unsignedIntegerValue] + [cand[@"hits"] unsignedIntegerValue]);
        existing[@"currentValue"] = cand[@"currentValue"] ?: existing[@"currentValue"];
        existing[@"why"] = cand[@"why"] ?: existing[@"why"];
        existing[@"adSignal"] = cand[@"adSignal"] ?: existing[@"adSignal"];
        existing[@"expectedType"] = cand[@"expectedType"] ?: existing[@"expectedType"];
        existing[@"replacement"] = cand[@"replacement"] ?: existing[@"replacement"];
        existing[@"outletPath"] = cand[@"outletPath"] ?: existing[@"outletPath"];
        existing[@"_lastMs"] = nowMs;
    }
    [FLEXingDataFlowLock() unlock];
}

NSDictionary<NSString *, id> *FLEXingDataFlowConfigSnapshotForBundle(NSString *bundleID) {
    (void)bundleID;
    (void)FLEXingDataFlowLock();
    NSMutableArray *outlets = [NSMutableArray array];
    NSMutableArray *candidates = [NSMutableArray array];
    NSUInteger droppedOutlets = 0;
    NSUInteger droppedCandidates = 0;
    [FLEXingDataFlowLock() lock];
    for (NSString *path in gDFConfigOutlets) {
        NSMutableDictionary *row = [gDFConfigOutlets[path] mutableCopy];
        row[@"firstSeenMs"] = row[@"_firstMs"] ?: @0;
        row[@"lastSeenMs"] = row[@"_lastMs"] ?: @0;
        id copy = FLEXingDFDeepCopy(row, 0);
        if ([copy isKindOfClass:NSDictionary.class]) [outlets addObject:copy];
    }
    for (NSString *path in gDFConfigCandidates) {
        NSMutableDictionary *row = [gDFConfigCandidates[path] mutableCopy];
        row[@"firstSeenMs"] = row[@"_firstMs"] ?: @0;
        row[@"lastSeenMs"] = row[@"_lastMs"] ?: @0;
        id copy = FLEXingDFDeepCopy(row, 0);
        if ([copy isKindOfClass:NSDictionary.class]) [candidates addObject:copy];
    }
    droppedOutlets = gDFConfigOutletsDropped;
    droppedCandidates = gDFConfigCandidatesDropped;
    [FLEXingDataFlowLock() unlock];

    [outlets sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"hits"] compare:a[@"hits"]];
    }];
    [candidates sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"hits"] compare:a[@"hits"]];
    }];
    return @{
        @"configOutlets": outlets,
        @"configCandidates": candidates,
        @"configDropped": @{@"outlets": @(droppedOutlets), @"candidates": @(droppedCandidates)},
        @"limits": @{
            @"maxOutlets": @(kDFMaxConfigOutlets), @"maxCandidates": @(kDFMaxConfigCandidates),
            @"maxEntriesPerOutlet": @(kDFMaxConfigEntriesShown), @"maxKeysPerEntry": @(kDFMaxConfigKeysPerEntry),
            @"maxFieldsPerOutlet": @(kDFMaxConfigFieldsPerOutlet), @"maxNodesPerScan": @(kDFMaxConfigNodesPerScan),
            @"maxDepth": @(kDFMaxConfigDepth)
        },
        @"notes": @[
            @"configOutlets / configCandidates 只来自 JSON 解析观察（NSJSONSerialization），未观察到的配置不会出现在这里。",
            @"候选路径只是证据与建议，确认前不会改写任何数据；确认后由配置改写按该路径置 0，可在配置改写列表按路径停用。"
        ]
    };
}

#pragma mark - Cell ↔ Model 绑定（只读）

static char FLEXingDFTypeChar(const char *type) {
    if (!type) return '\0';
    // 跳过 const / in / out / inout / bycopy / byref / oneway 修饰符。
    while (*type == 'r' || *type == 'n' || *type == 'N' || *type == 'o' ||
           *type == 'O' || *type == 'R' || *type == 'V') type++;
    return *type;
}

/// strong / copy 的对象属性才返回 YES，并回填后备 ivar 名（调用方 free）与声明类型。
static BOOL FLEXingDFPropertyIsStrongObject(objc_property_t property, char **outIvarName, NSString **outDeclared) {
    if (!property) return NO;
    char *type = property_copyAttributeValue(property, "T");
    if (!type) return NO;
    BOOL isObject = type[0] == '@' && type[1] != '?';
    NSString *declared = @"";
    if (isObject && type[1] == '"') {
        NSString *raw = [NSString stringWithUTF8String:type + 2] ?: @"";
        NSRange quote = [raw rangeOfString:@"\""];
        if (quote.location != NSNotFound) raw = [raw substringToIndex:quote.location];
        NSRange angle = [raw rangeOfString:@"<"];
        if (angle.location != NSNotFound) raw = [raw substringToIndex:angle.location];
        declared = raw;
    }
    free(type);
    if (!isObject) return NO;

    char *weak = property_copyAttributeValue(property, "W");
    if (weak) { free(weak); return NO; }
    char *strong = property_copyAttributeValue(property, "&");
    char *copy = property_copyAttributeValue(property, "C");
    BOOL owning = (strong != NULL) || (copy != NULL);
    if (strong) free(strong);
    if (copy) free(copy);
    if (!owning) return NO;

    char *ivarName = property_copyAttributeValue(property, "V");
    if (!ivarName || ivarName[0] == '\0') {
        if (ivarName) free(ivarName);
        return NO;
    }
    if (outIvarName) *outIvarName = ivarName; else free(ivarName);
    if (outDeclared) *outDeclared = declared;
    return YES;
}

/// 对象自身内存里的标量值（对象有效，故安全）。非标量返回 nil。
static id FLEXingDFScalarValue(id object, Ivar ivar) {
    const char *encoding = ivar_getTypeEncoding(ivar);
    if (!object || !encoding) return nil;
    void *slot = (void *)((uint8_t *)(__bridge void *)object + ivar_getOffset(ivar));
    switch (FLEXingDFTypeChar(encoding)) {
        case 'c': return @(*(char *)slot);
        case 'C': return @(*(unsigned char *)slot);
        case 'B': return @(*(bool *)slot);
        case 's': return @(*(short *)slot);
        case 'S': return @(*(unsigned short *)slot);
        case 'i': return @(*(int *)slot);
        case 'I': return @(*(unsigned int *)slot);
        case 'l': return @(*(long *)slot);
        case 'L': return @(*(unsigned long *)slot);
        case 'q': return @(*(long long *)slot);
        case 'Q': return @(*(unsigned long long *)slot);
        case 'f': { float v = *(float *)slot; return isfinite(v) ? @(v) : nil; }
        case 'd': { double v = *(double *)slot; return isfinite(v) ? @(v) : nil; }
        default: return nil;
    }
}

/// 模型上少量「广告语义」字段：标量直接读内存；字符串只读 strong / copy 属性，截断 40 字符。
static NSArray<NSDictionary *> *FLEXingDFModelFields(id model) {
    if (!model) return @[];
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    Class cls = object_getClass(model);
    NSUInteger depth = 0;
    @try {
        while (cls && depth < 6 && !FLEXingDFIsSystemClass(cls)) {
            unsigned int count = 0;
            Ivar *ivars = class_copyIvarList(cls, &count);
            for (unsigned int i = 0; i < count && i < 120; i++) {
                const char *rawName = ivar_getName(ivars[i]);
                if (!rawName) continue;
                NSString *name = [NSString stringWithUTF8String:rawName] ?: @"";
                if ([name hasPrefix:@"_"]) name = [name substringFromIndex:1];
                NSInteger score = FLEXingDFFieldHintScore(name);
                if (score == 0 || [seen containsObject:name]) continue;
                id value = FLEXingDFScalarValue(model, ivars[i]);
                if (!value) continue;
                [seen addObject:name];
                [candidates addObject:@{@"name": name, @"kind": @"scalar", @"value": value,
                                        @"ownerClass": NSStringFromClass(cls) ?: @"", @"_score": @(score)}];
            }
            if (ivars) free(ivars);

            objc_property_t *properties = class_copyPropertyList(cls, &count);
            for (unsigned int i = 0; i < count && i < 120; i++) {
                const char *rawName = property_getName(properties[i]);
                if (!rawName) continue;
                NSString *name = [NSString stringWithUTF8String:rawName] ?: @"";
                NSInteger score = FLEXingDFFieldHintScore(name);
                if (score == 0 || [seen containsObject:name]) continue;
                char *ivarName = NULL;
                NSString *declared = nil;
                if (!FLEXingDFPropertyIsStrongObject(properties[i], &ivarName, &declared)) continue;
                Ivar ivar = class_getInstanceVariable(cls, ivarName);
                free(ivarName);
                if (!ivar || ![declared isEqualToString:@"NSString"]) continue;
                const char *encoding = ivar_getTypeEncoding(ivar);
                if (!encoding || encoding[0] != '@') continue;
                void *raw = *(void **)((uint8_t *)(__bridge void *)model + ivar_getOffset(ivar));
                if (!raw) continue;
                __unsafe_unretained id string = (__bridge id)raw;
                if (![string isKindOfClass:NSString.class]) continue;
                NSString *text = (NSString *)string;
                if (text.length > 40) text = [[text substringToIndex:40] stringByAppendingString:@"…"];
                [seen addObject:name];
                [candidates addObject:@{@"name": name, @"kind": @"string", @"value": text ?: @"",
                                        @"ownerClass": NSStringFromClass(cls) ?: @"", @"_score": @(score)}];
            }
            if (properties) free(properties);
            cls = class_getSuperclass(cls);
            depth++;
        }
    } @catch (__unused NSException *exception) {
    }
    [candidates sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"_score"] compare:a[@"_score"]];
    }];
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    for (NSDictionary *row in candidates) {
        if (result.count >= kDFMaxModelFields) break;
        NSMutableDictionary *clean = [row mutableCopy];
        [clean removeObjectForKey:@"_score"];
        [result addObject:clean];
    }
    return result;
}

/// 绑定值的类型过滤：视图、控制器、图层、常见值对象与集合都不是「数据模型」。
static BOOL FLEXingDFSkipBindingValue(id value, Class cls) {
    if (!value || !cls || class_isMetaClass(cls)) return YES;
    if ([value isKindOfClass:UIView.class] || [value isKindOfClass:UIViewController.class] ||
        [value isKindOfClass:CALayer.class] || [value isKindOfClass:UIImage.class] ||
        [value isKindOfClass:UIColor.class] || [value isKindOfClass:UIFont.class] ||
        [value isKindOfClass:UIGestureRecognizer.class] || [value isKindOfClass:NSString.class] ||
        [value isKindOfClass:NSAttributedString.class] || [value isKindOfClass:NSNumber.class] ||
        [value isKindOfClass:NSValue.class] || [value isKindOfClass:NSDate.class] ||
        [value isKindOfClass:NSURL.class] || [value isKindOfClass:NSData.class] ||
        [value isKindOfClass:NSArray.class] || [value isKindOfClass:NSSet.class] ||
        [value isKindOfClass:NSIndexPath.class] || [value isKindOfClass:NSLayoutConstraint.class] ||
        [value isKindOfClass:NSTimer.class]) {
        return YES;
    }
    return NO;
}

NSArray<NSDictionary<NSString *, id> *> *FLEXingDataFlowModelBindingsForCell(UIView *cell) {
    if (![cell isKindOfClass:UIView.class]) return @[];
    (void)FLEXingDataFlowLock();
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    @try {
        NSMutableSet<NSNumber *> *seenPointers = [NSMutableSet set];
        Class cls = object_getClass(cell);
        NSUInteger depth = 0;
        while (cls && depth < 8 && rows.count < kDFMaxBindingsPerCell) {
            if (cls == UITableViewCell.class || cls == UICollectionViewCell.class ||
                cls == UICollectionReusableView.class || cls == UIView.class) break;
            if (FLEXingDFIsSystemClass(cls) || FLEXingDFIsOwnClassName(class_getName(cls))) {
                cls = class_getSuperclass(cls);
                depth++;
                continue;
            }
            unsigned int count = 0;
            objc_property_t *properties = class_copyPropertyList(cls, &count);
            for (unsigned int i = 0; i < count && i < 160 && rows.count < kDFMaxBindingsPerCell; i++) {
                char *ivarName = NULL;
                NSString *declared = nil;
                if (!FLEXingDFPropertyIsStrongObject(properties[i], &ivarName, &declared)) continue;
                Ivar ivar = class_getInstanceVariable(cls, ivarName);
                NSString *ivarString = [NSString stringWithUTF8String:ivarName] ?: @"";
                free(ivarName);
                if (!ivar) continue;
                const char *encoding = ivar_getTypeEncoding(ivar);
                if (!encoding || encoding[0] != '@') continue;
                void *raw = *(void **)((uint8_t *)(__bridge void *)cell + ivar_getOffset(ivar));
                if (!raw) continue;
                NSNumber *pointerKey = @((uintptr_t)raw);
                if ([seenPointers containsObject:pointerKey]) continue;
                [seenPointers addObject:pointerKey];

                // strong / copy 属性的后备 ivar 在 Cell 存活期间持有有效对象，可以安全发消息。
                __unsafe_unretained id value = (__bridge id)raw;
                Class valueClass = object_getClass(value);
                if (FLEXingDFSkipBindingValue(value, valueClass)) continue;
                BOOL isDictionary = [value isKindOfClass:NSDictionary.class];
                if (!isDictionary && (FLEXingDFIsSystemClass(valueClass) ||
                                      FLEXingDFIsOwnClassName(class_getName(valueClass)))) continue;

                const char *propertyName = property_getName(properties[i]);
                NSString *runtimeClass = NSStringFromClass(valueClass) ?: @"";
                NSMutableDictionary *row = [NSMutableDictionary dictionary];
                row[@"relationKind"] = @"viewBinding";
                row[@"ownerClass"] = NSStringFromClass(cls) ?: @"";
                row[@"property"] = propertyName ? ([NSString stringWithUTF8String:propertyName] ?: @"") : @"";
                row[@"ivar"] = ivarString;
                row[@"declaredClass"] = declared ?: @"";
                row[@"runtimeClass"] = runtimeClass;
                row[@"objectId"] = [NSString stringWithFormat:@"0x%lx", (unsigned long)(uintptr_t)raw];
                row[@"classLooksLikeAd"] = @(FLEXingDataFlowClassNameLooksLikeAd(runtimeClass));
                if (isDictionary) {
                    NSDictionary *dict = (NSDictionary *)value;
                    NSMutableArray<NSString *> *keys = [NSMutableArray array];
                    NSMutableArray<NSDictionary *> *hints = [NSMutableArray array];
                    for (id key in dict) {
                        if (![key isKindOfClass:NSString.class]) continue;
                        if (keys.count < 24) [keys addObject:key];
                        if (hints.count >= kDFMaxModelFields || FLEXingDFFieldHintScore(key) == 0) continue;
                        id hintValue = dict[key];
                        if ([hintValue isKindOfClass:NSNumber.class]) {
                            [hints addObject:@{@"name": key, @"kind": @"scalar", @"value": hintValue}];
                        } else if ([hintValue isKindOfClass:NSString.class]) {
                            NSString *text = hintValue;
                            if (text.length > 40) text = [[text substringToIndex:40] stringByAppendingString:@"…"];
                            [hints addObject:@{@"name": key, @"kind": @"string", @"value": text}];
                        }
                    }
                    [keys sortUsingSelector:@selector(compare:)];
                    row[@"dictionaryKeys"] = keys;
                    row[@"fields"] = hints;
                } else {
                    row[@"fields"] = FLEXingDFModelFields(value);
                }

                [gDataFlowLock lock];
                NSDictionary *registered = gDFRegistry[pointerKey];
                [gDataFlowLock unlock];
                if (registered && [registered[@"className"] isEqualToString:runtimeClass]) {
                    row[@"dataFlowMatch"] = registered;
                    row[@"evidence"] = @"dataflow_pointer_match";
                } else {
                    row[@"evidence"] = @"runtime_strong_property";
                }
                [rows addObject:row];
            }
            if (properties) free(properties);
            cls = class_getSuperclass(cls);
            depth++;
        }
    } @catch (__unused NSException *exception) {
    }
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL am = [a[@"evidence"] isEqualToString:@"dataflow_pointer_match"];
        BOOL bm = [b[@"evidence"] isEqualToString:@"dataflow_pointer_match"];
        if (am != bm) return am ? NSOrderedAscending : NSOrderedDescending;
        BOOL ad = a[@"dictionaryKeys"] != nil;
        BOOL bd = b[@"dictionaryKeys"] != nil;
        if (ad != bd) return ad ? NSOrderedDescending : NSOrderedAscending;
        return NSOrderedSame;
    }];
    return rows;
}

#pragma mark - 列表运行时观察

@interface FLEXingDFListHook : NSObject
@property (nonatomic, assign) Class cls;
@property (nonatomic, assign) SEL sel;
@property (nonatomic, copy) NSString *owner;
@property (nonatomic, copy) NSString *kind;
@property (nonatomic, assign) IMP orig;
@end

@implementation FLEXingDFListHook
@end

static inline BOOL FLEXingDFObsActive(void) {
    return CFAbsoluteTimeGetCurrent() < gDFObsUntil;
}

BOOL FLEXingDataFlowListObservationActive(void) {
    return FLEXingDFObsActive();
}

NSTimeInterval FLEXingDataFlowListObservationRemaining(void) {
    NSTimeInterval remaining = gDFObsUntil - CFAbsoluteTimeGetCurrent();
    return remaining > 0 ? remaining : 0;
}

static NSString *FLEXingDFPointerString(id object) {
    return [NSString stringWithFormat:@"%p", object];
}

/// 调用方必须持有锁。
static NSMutableDictionary *FLEXingDFListEntryLocked(NSString *pointer, NSString *listClass, NSString *kind) {
    if (pointer.length == 0) return nil;
    NSMutableDictionary *entry = gDFObservedLists[pointer];
    if (entry) return entry;
    if (gDFObservedLists.count >= kDFMaxListEntries) return nil;
    entry = [NSMutableDictionary dictionary];
    entry[@"listPointer"] = pointer;
    entry[@"listClass"] = listClass ?: @"";
    entry[@"kind"] = kind ?: @"";
    entry[@"relationKind"] = @"runtimeObservedReference";
    entry[@"cellForCalls"] = @0;
    entry[@"numberOfRowsCalls"] = @0;
    entry[@"heightCalls"] = @0;
    entry[@"sizeCalls"] = @0;
    entry[@"willDisplayCalls"] = @0;
    entry[@"didSelectCalls"] = @0;
    entry[@"rows"] = [NSMutableDictionary dictionary];
    entry[@"sectionCounts"] = [NSMutableDictionary dictionary];
    entry[@"rowCountChanges"] = [NSMutableArray array];
    entry[@"selects"] = [NSMutableArray array];
    entry[@"implementers"] = [NSMutableDictionary dictionary];
    gDFObservedLists[pointer] = entry;
    return entry;
}

static NSString *FLEXingDFListKind(id list) {
    if ([list isKindOfClass:UITableView.class]) return @"UITableView";
    if ([list isKindOfClass:UICollectionView.class]) return @"UICollectionView";
    return @"unknown";
}

/// 调用方必须持有锁。
static NSMutableDictionary *FLEXingDFRowLocked(NSMutableDictionary *entry, NSInteger section, NSInteger row) {
    NSMutableDictionary *rows = entry[@"rows"];
    NSString *key = [NSString stringWithFormat:@"%ld.%ld", (long)section, (long)row];
    NSMutableDictionary *record = rows[key];
    if (record) return record;
    if (rows.count >= kDFMaxRowsPerList) {
        FLEXingDFInc(entry, @"rowsDropped");
        return nil;
    }
    record = [@{@"section": @(section), @"row": @(row)} mutableCopy];
    rows[key] = record;
    return record;
}

static BOOL FLEXingDFIndexPathParts(NSIndexPath *indexPath, NSInteger *section, NSInteger *row) {
    if (![indexPath isKindOfClass:NSIndexPath.class] || indexPath.length < 2) return NO;
    if (section) *section = (NSInteger)[indexPath indexAtPosition:0];
    if (row) *row = (NSInteger)[indexPath indexAtPosition:1];
    return YES;
}

static void FLEXingDFNoteImplementerLocked(NSMutableDictionary *entry, SEL sel, id owner) {
    if (!entry || !sel || !owner) return;
    NSMutableDictionary *implementers = entry[@"implementers"];
    NSString *name = NSStringFromSelector(sel) ?: @"";
    if (name.length > 0 && !implementers[name]) {
        implementers[name] = NSStringFromClass(object_getClass(owner)) ?: @"";
    }
}

static void FLEXingDFAttachBinding(NSMutableDictionary *record, NSArray<NSDictionary *> *bindings) {
    if (!record) return;
    NSMutableArray *trimmed = [NSMutableArray array];
    for (NSDictionary *binding in bindings) {
        if (trimmed.count >= 2) break;
        [trimmed addObject:binding];
    }
    record[@"models"] = trimmed;
    NSDictionary *first = trimmed.firstObject;
    record[@"modelClass"] = first[@"runtimeClass"] ?: @"";
    record[@"bindingEvidence"] = first[@"evidence"] ?: @"none";
}

static void FLEXingDFNoteCell(id owner, id list, NSIndexPath *indexPath, id cell, SEL sel, BOOL fromDisplay) {
    @try {
        NSInteger section = 0, row = 0;
        if (!list || !FLEXingDFIndexPathParts(indexPath, &section, &row)) return;
        NSString *cellClass = cell ? (NSStringFromClass(object_getClass(cell)) ?: @"") : @"(nil)";
        NSString *reuse = @"";
        if (cell && [cell respondsToSelector:@selector(reuseIdentifier)]) {
            id value = [cell reuseIdentifier];
            if ([value isKindOfClass:NSString.class]) reuse = value;
        }
        NSString *pointer = FLEXingDFPointerString(list);
        NSString *listClass = NSStringFromClass(object_getClass(list)) ?: @"";
        NSString *kind = FLEXingDFListKind(list);
        NSNumber *nowMs = FLEXingDFNowMs();
        BOOL needBinding = NO;
        NSMutableDictionary *record = nil;

        [gDataFlowLock lock];
        NSMutableDictionary *entry = FLEXingDFListEntryLocked(pointer, listClass, kind);
        if (entry) {
            FLEXingDFInc(entry, fromDisplay ? @"willDisplayCalls" : @"cellForCalls");
            FLEXingDFNoteImplementerLocked(entry, sel, owner);
            record = FLEXingDFRowLocked(entry, section, row);
            if (record) {
                NSString *previous = record[@"cellClass"];
                if (previous.length > 0 && ![previous isEqualToString:cellClass]) {
                    FLEXingDFInc(record, @"cellClassChanges");
                    record[@"previousCellClass"] = previous;
                    needBinding = YES;
                }
                if (!record[@"models"]) needBinding = YES;
                record[@"cellClass"] = cellClass;
                if (reuse.length > 0) record[@"reuseIdentifier"] = reuse;
                record[@"cellClassLooksLikeAd"] = @(FLEXingDataFlowClassNameLooksLikeAd(cellClass));
                FLEXingDFInc(record, fromDisplay ? @"displayCount" : @"cellForCount");
                record[@"lastSeenMs"] = nowMs;
                NSUInteger scans = [entry[@"bindingScans"] unsignedIntegerValue];
                if (scans >= kDFMaxBindingScans) needBinding = NO;
                if (needBinding) entry[@"bindingScans"] = @(scans + 1);
            }
        }
        [gDataFlowLock unlock];

        if (needBinding && record && [cell isKindOfClass:UIView.class]) {
            NSArray<NSDictionary *> *bindings = FLEXingDataFlowModelBindingsForCell((UIView *)cell);
            [gDataFlowLock lock];
            FLEXingDFAttachBinding(record, bindings);
            [gDataFlowLock unlock];
        }
    } @catch (__unused NSException *exception) {
    }
}

static void FLEXingDFNoteRowCount(id owner, id list, NSInteger section, NSInteger count, SEL sel) {
    @try {
        if (!list) return;
        NSString *pointer = FLEXingDFPointerString(list);
        NSString *listClass = NSStringFromClass(object_getClass(list)) ?: @"";
        NSString *kind = FLEXingDFListKind(list);
        NSNumber *nowMs = FLEXingDFNowMs();
        [gDataFlowLock lock];
        NSMutableDictionary *entry = FLEXingDFListEntryLocked(pointer, listClass, kind);
        if (entry) {
            FLEXingDFInc(entry, @"numberOfRowsCalls");
            FLEXingDFNoteImplementerLocked(entry, sel, owner);
            NSMutableDictionary *sections = entry[@"sectionCounts"];
            NSString *key = [NSString stringWithFormat:@"%ld", (long)section];
            NSNumber *previous = sections[key];
            if (previous && previous.integerValue != count) {
                NSMutableArray *changes = entry[@"rowCountChanges"];
                if (changes.count < kDFMaxRowChanges) {
                    [changes addObject:@{@"section": @(section), @"before": previous, @"after": @(count),
                                         @"tMs": nowMs, @"relationKind": @"dataFlowEdge",
                                         @"evidence": @"runtime_observed"}];
                } else {
                    FLEXingDFInc(entry, @"rowCountChangesDropped");
                }
            }
            if (sections.count < 64 || previous) sections[key] = @(count);
        }
        [gDataFlowLock unlock];
    } @catch (__unused NSException *exception) {
    }
}

static void FLEXingDFNoteMetric(id owner, id list, NSIndexPath *indexPath, SEL sel, NSString *counter,
                                NSString *field, id value) {
    @try {
        NSInteger section = 0, row = 0;
        if (!list || !FLEXingDFIndexPathParts(indexPath, &section, &row)) return;
        NSString *pointer = FLEXingDFPointerString(list);
        NSString *listClass = NSStringFromClass(object_getClass(list)) ?: @"";
        NSString *kind = FLEXingDFListKind(list);
        [gDataFlowLock lock];
        NSMutableDictionary *entry = FLEXingDFListEntryLocked(pointer, listClass, kind);
        if (entry) {
            FLEXingDFInc(entry, counter);
            FLEXingDFNoteImplementerLocked(entry, sel, owner);
            NSMutableDictionary *record = FLEXingDFRowLocked(entry, section, row);
            if (record && field.length > 0 && value) record[field] = value;
        }
        [gDataFlowLock unlock];
    } @catch (__unused NSException *exception) {
    }
}

static void FLEXingDFNoteSelect(id owner, id list, NSIndexPath *indexPath, SEL sel) {
    @try {
        NSInteger section = 0, row = 0;
        if (!list || !FLEXingDFIndexPathParts(indexPath, &section, &row)) return;
        NSString *pointer = FLEXingDFPointerString(list);
        NSString *listClass = NSStringFromClass(object_getClass(list)) ?: @"";
        NSString *kind = FLEXingDFListKind(list);
        NSString *ownerClass = owner ? (NSStringFromClass(object_getClass(owner)) ?: @"") : @"";
        NSNumber *nowMs = FLEXingDFNowMs();
        [gDataFlowLock lock];
        NSMutableDictionary *entry = FLEXingDFListEntryLocked(pointer, listClass, kind);
        if (entry) {
            FLEXingDFInc(entry, @"didSelectCalls");
            FLEXingDFNoteImplementerLocked(entry, sel, owner);
            NSMutableDictionary *record = FLEXingDFRowLocked(entry, section, row);
            if (record) FLEXingDFInc(record, @"selectCount");
            NSMutableArray *selects = entry[@"selects"];
            if (selects.count < kDFMaxSelects) {
                [selects addObject:@{@"section": @(section), @"row": @(row),
                                     @"cellClass": record[@"cellClass"] ?: @"",
                                     @"modelClass": record[@"modelClass"] ?: @"",
                                     @"delegateClass": ownerClass,
                                     @"selector": NSStringFromSelector(sel) ?: @"",
                                     @"tMs": nowMs}];
            }
        }
        [gDataFlowLock unlock];
    } @catch (__unused NSException *exception) {
    }
}

static IMP FLEXingDFMakeListIMP(FLEXingDFListHook *hook) {
    SEL sel = hook.sel;
    NSString *kind = hook.kind;
    if ([kind isEqualToString:@"cellFor"]) {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self_, __unsafe_unretained id list,
                                               __unsafe_unretained NSIndexPath *indexPath) {
            IMP orig = hook.orig;
            if (!orig) return nil;
            id cell = ((id (*)(id, SEL, id, NSIndexPath *))orig)(self_, sel, list, indexPath);
            if (FLEXingDFObsActive()) FLEXingDFNoteCell(self_, list, indexPath, cell, sel, NO);
            return cell;
        });
    }
    if ([kind isEqualToString:@"numberOf"]) {
        return imp_implementationWithBlock(^NSInteger(__unsafe_unretained id self_, __unsafe_unretained id list,
                                                      NSInteger section) {
            IMP orig = hook.orig;
            if (!orig) return 0;
            NSInteger count = ((NSInteger (*)(id, SEL, id, NSInteger))orig)(self_, sel, list, section);
            if (FLEXingDFObsActive()) FLEXingDFNoteRowCount(self_, list, section, count, sel);
            return count;
        });
    }
    if ([kind isEqualToString:@"height"]) {
        return imp_implementationWithBlock(^CGFloat(__unsafe_unretained id self_, __unsafe_unretained id list,
                                                    __unsafe_unretained NSIndexPath *indexPath) {
            IMP orig = hook.orig;
            if (!orig) return 0;
            CGFloat height = ((CGFloat (*)(id, SEL, id, NSIndexPath *))orig)(self_, sel, list, indexPath);
            if (FLEXingDFObsActive()) {
                FLEXingDFNoteMetric(self_, list, indexPath, sel, @"heightCalls", @"height",
                                    isfinite(height) ? @(height) : @0);
            }
            return height;
        });
    }
    if ([kind isEqualToString:@"size"]) {
        return imp_implementationWithBlock(^CGSize(__unsafe_unretained id self_, __unsafe_unretained id list,
                                                   __unsafe_unretained id layout,
                                                   __unsafe_unretained NSIndexPath *indexPath) {
            IMP orig = hook.orig;
            if (!orig) return CGSizeZero;
            CGSize size = ((CGSize (*)(id, SEL, id, id, NSIndexPath *))orig)(self_, sel, list, layout, indexPath);
            if (FLEXingDFObsActive()) {
                NSDictionary *value = @{@"width": isfinite(size.width) ? @(size.width) : @0,
                                        @"height": isfinite(size.height) ? @(size.height) : @0};
                FLEXingDFNoteMetric(self_, list, indexPath, sel, @"sizeCalls", @"size", value);
            }
            return size;
        });
    }
    if ([kind isEqualToString:@"willDisplay"]) {
        return imp_implementationWithBlock(^void(__unsafe_unretained id self_, __unsafe_unretained id list,
                                                 __unsafe_unretained id cell,
                                                 __unsafe_unretained NSIndexPath *indexPath) {
            IMP orig = hook.orig;
            if (orig) ((void (*)(id, SEL, id, id, NSIndexPath *))orig)(self_, sel, list, cell, indexPath);
            if (FLEXingDFObsActive()) FLEXingDFNoteCell(self_, list, indexPath, cell, sel, YES);
        });
    }
    if ([kind isEqualToString:@"didSelect"]) {
        return imp_implementationWithBlock(^void(__unsafe_unretained id self_, __unsafe_unretained id list,
                                                 __unsafe_unretained NSIndexPath *indexPath) {
            IMP orig = hook.orig;
            // 先记录再调用原实现：原实现可能 push / present，之后列表状态会变。
            if (FLEXingDFObsActive()) FLEXingDFNoteSelect(self_, list, indexPath, sel);
            if (orig) ((void (*)(id, SEL, id, NSIndexPath *))orig)(self_, sel, list, indexPath);
        });
    }
    return NULL;
}

/// 只在类自身的方法表里找，不走 class_getInstanceMethod（不触发消息解析）。
static Method FLEXingDFOwnMethod(Class cls, SEL sel) {
    if (!cls || !sel) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) { found = methods[i]; break; }
    }
    if (methods) free(methods);
    return found;
}

static BOOL FLEXingDFIntegerType(char c) {
    return c == 'q' || c == 'Q' || c == 'l' || c == 'L' || c == 'i' || c == 'I';
}

/// 签名校验：返回类型与参数个数 / 关键参数类型必须与协议声明一致，否则不碰。
static BOOL FLEXingDFSignatureMatches(Method method, NSString *kind) {
    if (!method) return NO;
    unsigned int argc = method_getNumberOfArguments(method);
    char *returnType = method_copyReturnType(method);
    char rt = FLEXingDFTypeChar(returnType);
    BOOL returnsSize = returnType && strstr(returnType, "CGSize") != NULL && rt == '{';
    if (returnType) free(returnType);

    BOOL argsAreObjects = YES;
    for (unsigned int i = 2; i < argc; i++) {
        char *argType = method_copyArgumentType(method, i);
        char at = FLEXingDFTypeChar(argType);
        if (argType) free(argType);
        BOOL isSectionArg = [kind isEqualToString:@"numberOf"] && i == 3;
        if (isSectionArg) {
            if (!FLEXingDFIntegerType(at)) return NO;
        } else if (at != '@') {
            argsAreObjects = NO;
        }
    }
    if (!argsAreObjects) return NO;
    if ([kind isEqualToString:@"cellFor"]) return argc == 4 && rt == '@';
    if ([kind isEqualToString:@"numberOf"]) return argc == 4 && FLEXingDFIntegerType(rt);
    if ([kind isEqualToString:@"height"]) return argc == 4 && (rt == 'd' || rt == 'f');
    if ([kind isEqualToString:@"size"]) return argc == 5 && returnsSize;
    if ([kind isEqualToString:@"willDisplay"]) return argc == 5 && rt == 'v';
    if ([kind isEqualToString:@"didSelect"]) return argc == 4 && rt == 'v';
    return NO;
}

static NSUInteger FLEXingDFInstallListHook(Class targetClass, SEL sel, NSString *kind, NSMutableArray *skipped) {
    if (!targetClass || !sel) return 0;
    NSString *selectorName = NSStringFromSelector(sel) ?: @"";
    NSString *targetName = NSStringFromClass(targetClass) ?: @"";
    Class implementer = Nil;
    Method method = NULL;
    NSUInteger depth = 0;
    for (Class cursor = targetClass; cursor && depth < 24; cursor = class_getSuperclass(cursor), depth++) {
        method = FLEXingDFOwnMethod(cursor, sel);
        if (method) { implementer = cursor; break; }
    }
    if (!method || !implementer) {
        // 委托 / 数据源方法没实现属正常（可选协议方法）；cellFor / numberOf 缺失才值得提示。
        if ([kind isEqualToString:@"cellFor"] || [kind isEqualToString:@"numberOf"]) {
            [skipped addObject:@{@"class": targetName, @"selector": selectorName,
                                 @"reason": @"类链上没有直接实现（可能经由消息转发 / 代理对象），无法观察"}];
        }
        return 0;
    }
    if (FLEXingDFIsSystemClass(implementer) || FLEXingDFIsOwnClassName(class_getName(implementer))) {
        [skipped addObject:@{@"class": targetName, @"selector": selectorName,
                             @"implementer": NSStringFromClass(implementer) ?: @"",
                             @"reason": @"实现位于系统 / 插件自身类，观察会波及全局，已跳过"}];
        return 0;
    }
    if (!FLEXingDFSignatureMatches(method, kind)) {
        [skipped addObject:@{@"class": targetName, @"selector": selectorName,
                             @"implementer": NSStringFromClass(implementer) ?: @"",
                             @"reason": @"方法签名与协议声明不一致，已跳过"}];
        return 0;
    }
    NSString *owner = [NSString stringWithFormat:@"DFListObs.%s.%@", class_getName(implementer), selectorName];
    [gDataFlowLock lock];
    BOOL known = [gDFListHookKeys containsObject:owner];
    [gDataFlowLock unlock];
    if (known) return 0;

    FLEXingDFListHook *hook = [FLEXingDFListHook new];
    hook.cls = implementer;
    hook.sel = sel;
    hook.owner = owner;
    hook.kind = kind;
    hook.orig = method_getImplementation(method);
    IMP imp = FLEXingDFMakeListIMP(hook);
    if (!imp) return 0;
    IMP previous = FLEXingHookRegistryInstall(method, implementer, sel, NO, owner, imp);
    if (!previous) return 0;
    hook.orig = previous;

    [gDataFlowLock lock];
    [gDFListHookKeys addObject:owner];
    [gDFListHooks addObject:hook];
    [gDataFlowLock unlock];
    return 1;
}

static void FLEXingDFRestoreListHooks(void) {
    [gDataFlowLock lock];
    NSArray *hooks = [gDFListHooks copy];
    [gDFListHooks removeAllObjects];
    [gDFListHookKeys removeAllObjects];
    [gDataFlowLock unlock];
    NSUInteger restored = 0;
    NSUInteger deferred = 0;
    for (FLEXingDFListHook *hook in hooks) {
        if (FLEXingHookRegistryRestore(hook.cls, hook.sel, NO, hook.owner)) {
            restored++;
        } else {
            // 别的模块在链顶：登记表已标记撤销，等链顶离开时自动跳过；在此之前钩子只直通。
            deferred++;
        }
    }
    [gDataFlowLock lock];
    gDFObsRestored += restored;
    gDFObsDeferred += deferred;
    [gDataFlowLock unlock];
}

static NSArray<UIWindow *> *FLEXingDFAppWindows(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    @try {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes.allObjects) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            if (scene.activationState != UISceneActivationStateForegroundActive) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (![window isKindOfClass:UIWindow.class]) continue;
                if (window.hidden || window.alpha <= 0.01) continue;
                if (FLEXingDFIsOwnClassName(class_getName(object_getClass(window)))) continue;
                [windows addObject:window];
            }
        }
    } @catch (__unused NSException *exception) {
    }
    return windows;
}

NSDictionary<NSString *, id> *FLEXingDataFlowStartListObservation(NSArray<UIWindow *> *windows, NSTimeInterval duration) {
    if (![NSThread isMainThread]) return @{@"error": @"必须在主线程启动列表观察"};
    (void)FLEXingDataFlowLock();
    NSTimeInterval clamped = MIN(MAX(duration, 5.0), 120.0);
    NSArray<UIWindow *> *targets = windows.count > 0 ? windows : FLEXingDFAppWindows();

    NSMutableArray<UIView *> *lists = [NSMutableArray array];
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithArray:targets ?: @[]];
    NSUInteger head = 0;
    while (head < queue.count && head < 4000 && lists.count < kDFMaxObservedLists) {
        UIView *view = queue[head++];
        if (![view isKindOfClass:UIView.class]) continue;
        if (FLEXingDFIsOwnClassName(class_getName(object_getClass(view)))) continue;
        if (view.hidden || view.alpha <= 0.01) continue;
        if (([view isKindOfClass:UITableView.class] || [view isKindOfClass:UICollectionView.class]) &&
            view.window && view.bounds.size.width > 1 && view.bounds.size.height > 1) {
            [lists addObject:view];
        }
        if (queue.count < 6000) [queue addObjectsFromArray:view.subviews ?: @[]];
    }

    NSUInteger newHooks = 0;
    NSMutableArray *skipped = [NSMutableArray array];
    NSMutableArray *listRows = [NSMutableArray array];
    for (UIView *list in lists) {
        @try {
            BOOL isTable = [list isKindOfClass:UITableView.class];
            id dataSource = isTable ? ((UITableView *)list).dataSource : ((UICollectionView *)list).dataSource;
            id delegate = isTable ? ((UITableView *)list).delegate : ((UICollectionView *)list).delegate;
            Class dataSourceClass = dataSource ? object_getClass(dataSource) : Nil;
            Class delegateClass = delegate ? object_getClass(delegate) : Nil;
            if (isTable) {
                newHooks += FLEXingDFInstallListHook(dataSourceClass, @selector(tableView:cellForRowAtIndexPath:), @"cellFor", skipped);
                newHooks += FLEXingDFInstallListHook(dataSourceClass, @selector(tableView:numberOfRowsInSection:), @"numberOf", skipped);
                newHooks += FLEXingDFInstallListHook(delegateClass, @selector(tableView:heightForRowAtIndexPath:), @"height", skipped);
                newHooks += FLEXingDFInstallListHook(delegateClass, @selector(tableView:willDisplayCell:forRowAtIndexPath:), @"willDisplay", skipped);
                newHooks += FLEXingDFInstallListHook(delegateClass, @selector(tableView:didSelectRowAtIndexPath:), @"didSelect", skipped);
            } else {
                newHooks += FLEXingDFInstallListHook(dataSourceClass, @selector(collectionView:cellForItemAtIndexPath:), @"cellFor", skipped);
                newHooks += FLEXingDFInstallListHook(dataSourceClass, @selector(collectionView:numberOfItemsInSection:), @"numberOf", skipped);
                newHooks += FLEXingDFInstallListHook(delegateClass, @selector(collectionView:layout:sizeForItemAtIndexPath:), @"size", skipped);
                newHooks += FLEXingDFInstallListHook(delegateClass, @selector(collectionView:willDisplayCell:forItemAtIndexPath:), @"willDisplay", skipped);
                newHooks += FLEXingDFInstallListHook(delegateClass, @selector(collectionView:didSelectItemAtIndexPath:), @"didSelect", skipped);
            }
            NSString *pointer = FLEXingDFPointerString(list);
            NSString *listClass = NSStringFromClass(object_getClass(list)) ?: @"";
            NSString *dsName = dataSourceClass ? (NSStringFromClass(dataSourceClass) ?: @"") : @"";
            NSString *dgName = delegateClass ? (NSStringFromClass(delegateClass) ?: @"") : @"";
            [gDataFlowLock lock];
            NSMutableDictionary *entry = FLEXingDFListEntryLocked(pointer, listClass, isTable ? @"UITableView" : @"UICollectionView");
            if (entry) {
                entry[@"dataSourceClass"] = dsName;
                entry[@"delegateClass"] = dgName;
                entry[@"dataSourcePointer"] = dataSource ? FLEXingDFPointerString(dataSource) : @"0x0";
                entry[@"delegatePointer"] = delegate ? FLEXingDFPointerString(delegate) : @"0x0";
            }
            [gDataFlowLock unlock];
            [listRows addObject:@{@"listPointer": pointer, @"listClass": listClass,
                                  @"dataSourceClass": dsName, @"delegateClass": dgName}];
        } @catch (__unused NSException *exception) {
        }
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    [gDataFlowLock lock];
    if (now >= gDFObsUntil) gDFObsStartedAt = now;
    gDFObsDuration = clamped;
    gDFObsUntil = now + clamped;
    gDFObsGeneration++;
    gDFObsStarts++;
    NSUInteger generation = gDFObsGeneration;
    for (NSDictionary *row in skipped) {
        if (gDFObsSkipped.count >= 40) break;
        [gDFObsSkipped addObject:row];
    }
    NSUInteger activeHooks = gDFListHooks.count;
    [gDataFlowLock unlock];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((clamped + 0.5) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [gDataFlowLock lock];
        BOOL same = gDFObsGeneration == generation;
        [gDataFlowLock unlock];
        if (same) FLEXingDFRestoreListHooks();
    });

    NSLog(@"[FlexPatch] 列表运行时观察：%lu 个列表，新装 %lu 个只读钩子，%.0f 秒后自动摘除",
          (unsigned long)lists.count, (unsigned long)newHooks, clamped);
    return @{
        @"listCount": @(lists.count),
        @"newHooks": @(newHooks),
        @"activeHooks": @(activeHooks),
        @"durationSeconds": @(clamped),
        @"lists": listRows,
        @"skipped": skipped
    };
}

void FLEXingDataFlowStopListObservation(void) {
    (void)FLEXingDataFlowLock();
    [gDataFlowLock lock];
    gDFObsUntil = 0;
    gDFObsGeneration++;
    [gDataFlowLock unlock];
    FLEXingDFRestoreListHooks();
}

/// 调用方必须持有锁。把单个列表记录整理成可导出的不可变结构。
static NSDictionary *FLEXingDFListSummaryLocked(NSMutableDictionary *entry, BOOL includeRows) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *key in entry) {
        if ([key isEqualToString:@"rows"]) continue;
        out[key] = FLEXingDFDeepCopy(entry[key], 0);
    }
    NSDictionary *rowsByKey = entry[@"rows"];
    NSArray *rows = [rowsByKey.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult s = [a[@"section"] compare:b[@"section"]];
        return s != NSOrderedSame ? s : [a[@"row"] compare:b[@"row"]];
    }];
    NSMutableDictionary<NSString *, NSNumber *> *cellHistogram = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *modelHistogram = [NSMutableDictionary dictionary];
    for (NSDictionary *row in rows) {
        NSString *cellClass = row[@"cellClass"];
        if (cellClass.length > 0) cellHistogram[cellClass] = @([cellHistogram[cellClass] unsignedIntegerValue] + 1);
        NSString *modelClass = row[@"modelClass"];
        if (modelClass.length > 0) modelHistogram[modelClass] = @([modelHistogram[modelClass] unsignedIntegerValue] + 1);
    }
    out[@"distinctRows"] = @(rows.count);
    out[@"cellClassHistogram"] = [cellHistogram copy];
    out[@"modelClassHistogram"] = [modelHistogram copy];

    // 广告行与它的前后邻居：邻居是「必须保留」的正常内容，任何屏蔽动作都不能波及它们。
    NSMutableArray *adRows = [NSMutableArray array];
    for (NSUInteger i = 0; i < rows.count && adRows.count < 20; i++) {
        NSDictionary *row = rows[i];
        BOOL adCell = [row[@"cellClassLooksLikeAd"] boolValue];
        BOOL adModel = FLEXingDataFlowClassNameLooksLikeAd(row[@"modelClass"]);
        if (!adCell && !adModel) continue;
        NSMutableArray *neighbors = [NSMutableArray array];
        for (NSInteger delta = -1; delta <= 1; delta += 2) {
            NSInteger j = (NSInteger)i + delta;
            if (j < 0 || j >= (NSInteger)rows.count) continue;
            NSDictionary *other = rows[(NSUInteger)j];
            if (![other[@"section"] isEqual:row[@"section"]]) continue;
            [neighbors addObject:@{@"section": other[@"section"] ?: @0, @"row": other[@"row"] ?: @0,
                                   @"cellClass": other[@"cellClass"] ?: @"",
                                   @"modelClass": other[@"modelClass"] ?: @"",
                                   @"looksLikeAd": @([other[@"cellClassLooksLikeAd"] boolValue] ||
                                                     FLEXingDataFlowClassNameLooksLikeAd(other[@"modelClass"]))}];
        }
        [adRows addObject:@{@"section": row[@"section"] ?: @0, @"row": row[@"row"] ?: @0,
                            @"cellClass": row[@"cellClass"] ?: @"", @"modelClass": row[@"modelClass"] ?: @"",
                            @"adByCellClass": @(adCell), @"adByModelClass": @(adModel),
                            @"height": row[@"height"] ?: [NSNull null],
                            @"neighbors": neighbors}];
    }
    out[@"adLikeRows"] = adRows;
    if (includeRows) out[@"rows"] = FLEXingDFDeepCopy(rows, 0);
    return out;
}

NSDictionary<NSString *, id> *FLEXingDataFlowListObservationForList(UIView *listView) {
    if (!listView) return nil;
    (void)FLEXingDataFlowLock();
    NSString *pointer = FLEXingDFPointerString(listView);
    [gDataFlowLock lock];
    NSMutableDictionary *entry = gDFObservedLists[pointer];
    NSDictionary *summary = entry ? FLEXingDFListSummaryLocked(entry, NO) : nil;
    [gDataFlowLock unlock];
    return summary;
}

#pragma mark - 诊断输出

NSDictionary<NSString *, id> *FLEXingDataFlowDiagnosticsForBundle(NSString *bundleID) {
    NSString *key = FLEXingDataFlowBundleID(bundleID);
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    [FLEXingDataFlowLock() lock];
    NSDictionary *outlets = gDataFlow[key];
    for (NSString *selector in outlets) {
        NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
        for (NSString *className in outlets[selector]) {
            [items addObject:[outlets[selector][className] copy]];
        }
        [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [b[@"seen"] compare:a[@"seen"]];
        }];
        [result addObject:@{@"selector": selector, @"items": items}];
    }

    NSArray *events = FLEXingDFDeepCopy(gDFEvents, 0);
    NSMutableArray *snapshots = [NSMutableArray array];
    for (NSString *snapshotKey in gDFSnapshots) {
        NSMutableDictionary *snapshot = gDFSnapshots[snapshotKey];
        NSMutableDictionary *row = [FLEXingDFDeepCopy(snapshot, 0) mutableCopy];
        NSDictionary *histogram = snapshot[@"classHistogram"];
        NSArray *sortedClasses = [histogram.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [histogram[b] compare:histogram[a]];
        }];
        NSMutableArray *top = [NSMutableArray array];
        for (NSString *className in sortedClasses) {
            if (top.count >= 20) break;
            [top addObject:@{@"className": className, @"count": histogram[className] ?: @0,
                             @"looksLikeAd": @(FLEXingDataFlowClassNameLooksLikeAd(className))}];
        }
        row[@"classHistogram"] = top;
        [snapshots addObject:row];
    }
    NSArray *filterOutcomes = FLEXingDFDeepCopy(gDFFilterOutcomes.allValues, 0);
    NSMutableArray *lists = [NSMutableArray array];
    for (NSString *pointer in gDFObservedLists) {
        [lists addObject:FLEXingDFListSummaryLocked(gDFObservedLists[pointer], YES)];
    }
    NSMutableArray *hooks = [NSMutableArray array];
    for (FLEXingDFListHook *hook in gDFListHooks) {
        [hooks addObject:@{@"class": hook.cls ? (NSStringFromClass(hook.cls) ?: @"") : @"",
                           @"selector": hook.sel ? (NSStringFromSelector(hook.sel) ?: @"") : @"",
                           @"kind": hook.kind ?: @""}];
    }
    NSTimeInterval remaining = gDFObsUntil - CFAbsoluteTimeGetCurrent();
    NSDictionary *listObservation = @{
        @"active": @(remaining > 0),
        @"remainingSeconds": @(remaining > 0 ? remaining : 0),
        @"durationSeconds": @(gDFObsDuration),
        @"starts": @(gDFObsStarts),
        @"startedAtMs": @((long long)((gDFObsStartedAt > 0 ? gDFObsStartedAt - gDFEpoch : 0) * 1000.0)),
        @"activeHooks": hooks,
        @"restoredHooks": @(gDFObsRestored),
        @"deferredHooks": @(gDFObsDeferred),
        @"skipped": FLEXingDFDeepCopy(gDFObsSkipped, 0),
        @"lists": lists
    };
    NSDictionary *registry = @{@"count": @(gDFRegistry.count), @"limit": @(kDFMaxRegistry),
                               @"dropped": @(gDFRegistryDropped)};
    NSUInteger eventsDropped = gDFEventsDropped;
    NSUInteger snapshotsDropped = gDFSnapshotsDropped;
    [FLEXingDataFlowLock() unlock];
    NSDictionary *configSnapshot = FLEXingDataFlowConfigSnapshotForBundle(bundleID);

    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"selector"] compare:b[@"selector"]];
    }];
    [snapshots sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"calls"] compare:a[@"calls"]];
    }];
    return @{
        @"schemaVersion": @2,
        @"outlets": result,
        @"events": events ?: @[],
        @"eventsDropped": @(eventsDropped),
        @"arraySnapshots": snapshots,
        @"snapshotsDropped": @(snapshotsDropped),
        @"filterOutcomes": filterOutcomes ?: @[],
        @"configOutlets": configSnapshot[@"configOutlets"] ?: @[],
        @"configCandidates": configSnapshot[@"configCandidates"] ?: @[],
        @"configDropped": configSnapshot[@"configDropped"] ?: @{},
        @"configLimits": configSnapshot[@"limits"] ?: @{},
        @"configNotes": configSnapshot[@"notes"] ?: @[],
        @"objectRegistry": registry,
        @"listObservation": listObservation,
        @"limits": @{
            @"maxEvents": @(kDFMaxEvents), @"maxSnapshots": @(kDFMaxSnapshots),
            @"maxSnapshotItems": @(kDFMaxSnapshotItems), @"maxRegistry": @(kDFMaxRegistry),
            @"maxObservedLists": @(kDFMaxObservedLists), @"maxRowsPerList": @(kDFMaxRowsPerList),
            @"maxBindingScansPerList": @(kDFMaxBindingScans)
        },
        @"notes": @[
            @"events / arraySnapshots 只来自已被数据层接管的出口（FilterAdItems / 外部情报模板 selector）；没有接管的出口不会出现在这里，不代表不存在。",
            @"listObservation 只在用户启动观察后的时间窗口内记录；行号是观察期间见过的 indexPath，不是完整数据源。",
            @"objectId 是进程内指针，仅用于同一次运行内关联；跨启动无效。"
        ]
    };
}

void FLEXingDataFlowResetForBundle(NSString *bundleID) {
    NSString *key = FLEXingDataFlowBundleID(bundleID);
    [FLEXingDataFlowLock() lock];
    [gDataFlow removeObjectForKey:key];
    [gDFEvents removeAllObjects];
    gDFEventsDropped = 0;
    [gDFSnapshots removeAllObjects];
    gDFSnapshotsDropped = 0;
    [gDFFilterOutcomes removeAllObjects];
    [gDFRegistry removeAllObjects];
    gDFRegistryDropped = 0;
    [gDFObservedLists removeAllObjects];
    [gDFObsSkipped removeAllObjects];
    [gDFConfigOutlets removeAllObjects];
    [gDFConfigCandidates removeAllObjects];
    gDFConfigOutletsDropped = 0;
    gDFConfigCandidatesDropped = 0;
    gDFConfigLastObserveAt = 0;   // 重置后允许立即重新观察，不会被上一次的节流窗口挡掉
    [FLEXingDataFlowLock() unlock];
}
