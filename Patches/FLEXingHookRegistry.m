//
//  FLEXingHookRegistry.m
//  FlexPatch — 全局钩子仲裁实现
//

#import "FLEXingHookRegistry.h"

@interface FLEXingHookOwner : NSObject
@property (nonatomic, copy) NSString *owner;
@property (nonatomic, assign) IMP installed;
@property (nonatomic, assign) IMP previous;
@property (nonatomic, assign) BOOL revoked;
@end

@implementation FLEXingHookOwner
@end

static NSMutableDictionary<NSString *, NSMutableDictionary *> *FLEXingHookChains(void) {
    static NSMutableDictionary *chains;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ chains = [NSMutableDictionary dictionary]; });
    return chains;
}

static NSLock *FLEXingHookLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSString *FLEXingHookKey(Class cls, SEL sel, BOOL isClassMethod) {
    if (!cls || !sel) return nil;
    const char *cn = class_getName(cls);
    if (!cn) return nil;
    return [NSString stringWithFormat:@"%c|%s|%s", isClassMethod ? 'M' : 'C', cn, sel_getName(sel)];
}

IMP FLEXingHookRegistryInstall(Method method, Class cls, SEL sel, BOOL isClassMethod,
                               NSString *owner, IMP hookIMP) {
    if (!method || !cls || !sel || !hookIMP || owner.length == 0) return NULL;
    NSString *key = FLEXingHookKey(cls, sel, isClassMethod);
    if (key.length == 0) return NULL;

    NSLock *lock = FLEXingHookLock();
    [lock lock];
    IMP current = method_getImplementation(method);
    NSMutableDictionary *chain = FLEXingHookChains()[key];
    if (!chain) {
        chain = [@{
            @"base": [NSValue valueWithPointer:current],
            @"method": [NSValue valueWithPointer:method],
            @"owners": [NSMutableArray array],
        } mutableCopy];
        FLEXingHookChains()[key] = chain;
    } else {
        chain[@"method"] = [NSValue valueWithPointer:method];
    }
    NSMutableArray<FLEXingHookOwner *> *owners = chain[@"owners"];
    // 同一 owner 重复安装：不叠加，直接把上次那条置为 revoked，避免自链递归。
    for (FLEXingHookOwner *old in owners) {
        if ([old.owner isEqualToString:owner] && !old.revoked) old.revoked = YES;
    }
    FLEXingHookOwner *entry = [FLEXingHookOwner new];
    entry.owner = owner;
    entry.installed = hookIMP;
    entry.previous = current;
    [owners addObject:entry];
    method_setImplementation(method, hookIMP);
    [lock unlock];
    return current;
}

BOOL FLEXingHookRegistryRestore(Class cls, SEL sel, BOOL isClassMethod, NSString *owner) {
    if (!cls || !sel || owner.length == 0) return NO;
    NSString *key = FLEXingHookKey(cls, sel, isClassMethod);
    if (key.length == 0) return NO;

    NSLock *lock = FLEXingHookLock();
    [lock lock];
    NSMutableDictionary *chain = FLEXingHookChains()[key];
    NSMutableArray<FLEXingHookOwner *> *owners = chain[@"owners"];
    if (!owners) { [lock unlock]; return NO; }

    FLEXingHookOwner *mine = nil;
    for (FLEXingHookOwner *e in owners.reverseObjectEnumerator) {
        if (!e.revoked && [e.owner isEqualToString:owner]) { mine = e; break; }
    }
    if (!mine) {
        for (FLEXingHookOwner *e in owners.reverseObjectEnumerator) {
            if ([e.owner isEqualToString:owner]) { mine = e; break; }
        }
    }
    if (!mine) { [lock unlock]; return NO; }

    Method m = (Method)[chain[@"method"] pointerValue];
    if (!m) { [lock unlock]; return NO; }
    IMP current = method_getImplementation(m);
    BOOL isTop = (current == mine.installed);

    mine.revoked = YES;
    if (!isTop) {
        // 自己不在链顶：不动 Method，避免把上层钩子覆盖成过期实现。
        [lock unlock];
        return NO;
    }

    // 自己是链顶：跳到最近一个未撤销的 owner，否则回到 base。
    IMP next = (IMP)[chain[@"base"] pointerValue];
    for (NSInteger i = (NSInteger)owners.count - 1; i >= 0; i--) {
        FLEXingHookOwner *e = owners[(NSUInteger)i];
        if (!e.revoked && e.installed) { next = e.installed; break; }
    }
    method_setImplementation(m, next);

    // 清掉已撤销且不在链顶的尾部记录；全空就删链。
    NSMutableArray *keep = [NSMutableArray array];
    for (FLEXingHookOwner *e in owners) if (!e.revoked) [keep addObject:e];
    if (keep.count == 0) {
        [FLEXingHookChains() removeObjectForKey:key];
    } else {
        chain[@"owners"] = keep;
    }
    [lock unlock];
    return YES;
}

BOOL FLEXingHookRegistryHasLiveChain(Class cls, SEL sel, BOOL isClassMethod) {
    NSString *key = FLEXingHookKey(cls, sel, isClassMethod);
    if (key.length == 0) return NO;
    NSLock *lock = FLEXingHookLock();
    [lock lock];
    NSDictionary *chain = FLEXingHookChains()[key];
    NSArray<FLEXingHookOwner *> *owners = chain[@"owners"];
    BOOL live = NO;
    for (FLEXingHookOwner *e in owners) {
        if (!e.revoked && e.installed) { live = YES; break; }
    }
    [lock unlock];
    return live;
}

NSDictionary<NSString *, id> *FLEXingHookRegistryDiagnostics(void) {
    NSLock *lock = FLEXingHookLock();
    [lock lock];
    NSMutableArray *chains = [NSMutableArray array];
    NSMutableArray *conflicts = [NSMutableArray array];
    for (NSString *key in FLEXingHookChains()) {
        NSMutableDictionary *chain = FLEXingHookChains()[key];
        NSMutableArray<FLEXingHookOwner *> *owners = chain[@"owners"];
        NSMutableArray *rows = [NSMutableArray array];
        NSInteger live = 0;
        for (FLEXingHookOwner *e in owners) {
            [rows addObject:@{
                @"owner": e.owner ?: @"",
                @"revoked": @(e.revoked),
                @"installed": @((uintptr_t)e.installed),
            }];
            if (!e.revoked) live++;
        }
        [chains addObject:@{ @"key": key, @"liveOwners": @(live), @"owners": rows }];
        if (live > 1) [conflicts addObject:@{ @"key": key, @"liveOwners": @(live) }];
    }
    [lock unlock];
    return @{
        @"chainCount": @(chains.count),
        @"conflictCount": @(conflicts.count),
        @"conflicts": conflicts,
        @"chains": chains,
    };
}