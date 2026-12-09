//
//  FLEXingDataFlowAnalyzer.m
//  FlexPatch
//

#import "FLEXingDataFlowAnalyzer.h"
#import <objc/runtime.h>

static NSMutableDictionary *gDataFlow;
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *gFieldCache;
static NSLock *gDataFlowLock;

static NSLock *FLEXingDataFlowLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gDataFlow = [NSMutableDictionary dictionary];
        gFieldCache = [NSMutableDictionary dictionary];
        gDataFlowLock = [NSLock new];
    });
    return gDataFlowLock;
}

static NSString *FLEXingDataFlowBundleID(NSString *bundleID) {
    NSString *value = bundleID.length > 0 ? bundleID : NSBundle.mainBundle.bundleIdentifier;
    return value.length > 0 ? value : @"unknown";
}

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

void FLEXingDataFlowObserveOutlet(NSString *selector, NSArray *items) {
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
    if (outlets.count >= 40 && !outlets[selector]) {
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
        if (selectorEntry.count >= 30 && !selectorEntry[className]) {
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
    [FLEXingDataFlowLock() unlock];

    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"selector"] compare:b[@"selector"]];
    }];
    return @{@"outlets": result};
}

void FLEXingDataFlowResetForBundle(NSString *bundleID) {
    NSString *key = FLEXingDataFlowBundleID(bundleID);
    [FLEXingDataFlowLock() lock];
    [gDataFlow removeObjectForKey:key];
    [FLEXingDataFlowLock() unlock];
}