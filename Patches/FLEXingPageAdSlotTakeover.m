//
//  FLEXingPageAdSlotTakeover.m
//  FlexPatch — 整页广告位接管，见头文件说明
//

#import "FLEXingPageAdSlotTakeover.h"
#import "FLEXingHookRegistry.h"
#import "FLEXingAdSDKPresets.h"
#import "Shared/FLEXingAdMemory.h"
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingExternalAdLexicon.h"
#import <objc/runtime.h>
#import <objc/message.h>

static BOOL gPSEnabled = NO;
static NSString *gPSBundleID;
static NSInteger gPSPageSkips = 0;
static NSInteger gPSCVTakeovers = 0;
static NSInteger gPSReverts = 0;
static NSMutableArray<NSString *> *gPSLog;
static NSString *gPSDowngradeNote;
static BOOL gPSDowngradeDisabled = NO;
static NSMutableDictionary *gPSState;

static NSString * const kFLEXingPSStateFile = @"com.github.devnoname120.flexing.pageslot.plist";
static const NSTimeInterval kFLEXingPSStableDelay = 8.0;

static void FLEXingPSNote(NSString *event, NSString *detail);
static NSMutableSet<NSString *> *FLEXingPSDisabledClasses(void);

static NSString *FLEXingPSAppVersion(void) {
    NSString *v = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
    return v.length > 0 ? v : @"0";
}

static NSString *FLEXingPSStatePath(void) {
    NSString *library = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    if (library.length == 0) return nil;
    return [[library stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:kFLEXingPSStateFile];
}

static void FLEXingPSSaveState(void) {
    NSString *path = FLEXingPSStatePath();
    if (path.length == 0 || !gPSState) return;
    gPSState[@"updatedAt"] = @([NSDate date].timeIntervalSince1970);
    if (![gPSState writeToFile:path atomically:YES]) {
        FLEXingPSNote(@"pageslot.state.writefail", path);
    }
}

/// 读取并做「模块 + App + 版本」校验：版本变了就把旧版本的黑名单与降级状态一起作废。
/// 上次装钩后没活到 8 秒稳定点（pending 且非 stable）→ 本次整个模块停用，避免
/// 「某个 App 因整页接管闪退，下次冷启动原样再装一遍」。
static BOOL FLEXingPSLoadStateForStart(NSString *bundleID) {
    NSString *path = FLEXingPSStatePath();
    NSDictionary *d = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    gPSState = [d isKindOfClass:NSDictionary.class] ? [d mutableCopy] : [NSMutableDictionary dictionary];
    NSString *version = FLEXingPSAppVersion();
    BOOL sameVersion = [gPSState[@"version"] isEqual:version] &&
                       [gPSState[@"bundle"] isEqual:(bundleID ?: @"")];
    if (!sameVersion) {
        gPSState = [@{
            @"bundle": bundleID ?: @"",
            @"version": version,
            @"disabledClasses": [NSMutableArray array],
            @"pending": @YES,
            @"stable": @NO,
        } mutableCopy];
        return YES;
    }
    BOOL lastStable = [gPSState[@"stable"] boolValue];
    BOOL lastPending = [gPSState[@"pending"] boolValue];
    if (lastPending && !lastStable) {
        gPSDowngradeDisabled = YES;
        gPSDowngradeNote = @"上次冷启动未到稳定点，已自动停用整页广告位接管（升级 App 后重试）";
        FLEXingPSNote(@"pageslot.downgrade", gPSDowngradeNote);
        return NO;
    }
    for (NSString *cls in gPSState[@"disabledClasses"]) {
        if ([cls isKindOfClass:NSString.class] && cls.length > 0) [FLEXingPSDisabledClasses() addObject:cls];
    }
    gPSState[@"pending"] = @YES;
    gPSState[@"stable"] = @NO;
    return YES;
}

/// 把某个 dataSource 类拉黑并落盘：下次冷启动直接跳过它，不再原样再试。
static void FLEXingPSAddDisabled(NSString *clsName) {
    if (clsName.length == 0) return;
    [FLEXingPSDisabledClasses() addObject:clsName];
    if (!gPSState) return;
    NSArray *existing = gPSState[@"disabledClasses"];
    NSMutableArray *arr = [existing isKindOfClass:NSArray.class]
        ? [existing mutableCopy] : [NSMutableArray array];
    if (![arr containsObject:clsName]) [arr addObject:clsName];
    gPSState[@"disabledClasses"] = arr;
    FLEXingPSSaveState();
}

static void FLEXingPSNote(NSString *event, NSString *detail) {
    FLEXingTraceLaunch(event, detail ?: @"");
    if (!gPSLog) gPSLog = [NSMutableArray array];
    if (gPSLog.count < 40) [gPSLog addObject:[NSString stringWithFormat:@"%@ %@", event, detail ?: @""]];
}

#pragma mark - 判据（比视图层严：只认硬证据）

static BOOL FLEXingPSHasAdWord(const char *name) {
    if (!name) return NO;
    size_t n = strlen(name);
    for (size_t i = 0; i + 1 < n; i++) {
        if (name[i] != 'A' || (name[i + 1] != 'D' && name[i + 1] != 'd')) continue;
        char prev = i > 0 ? name[i - 1] : '\0';
        char next = (i + 2 < n) ? name[i + 2] : '\0';
        BOOL beforeOK = (prev == '\0' || prev == '.' || prev == '_' ||
                         (prev >= 'a' && prev <= 'z') || (prev >= '0' && prev <= '9') ||
                         ((prev >= 'A' && prev <= 'Z') && name[i + 1] == 'd'));
        BOOL afterOK = (next == '\0' || next == '.' || next == '_' || next == 's' ||
                        (next >= 'A' && next <= 'Z') || (next >= '0' && next <= '9'));
        if (beforeOK && afterOK) return YES;
    }
    return NO;
}

static BOOL FLEXingPSClassIsAd(Class cls) {
    if (!cls) return NO;
    static NSCache<NSString *, NSNumber *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 2048; });
    NSString *name = NSStringFromClass(cls);
    if (name.length == 0) return NO;
    NSNumber *cached = [cache objectForKey:name];
    if (cached) return cached.boolValue;
    BOOL verdict = NO;
    if (gPSBundleID.length > 0 && FLEXingAdMemoryIsRejectedClass(gPSBundleID, name)) {
        verdict = NO;
    } else {
        Class cursor = cls;
        NSInteger guard = 0;
        while (cursor && guard++ < 4 && !verdict) {
            const char *cn = class_getName(cursor);
            if (!cn || strncmp(cn, "UI", 2) == 0 || strncmp(cn, "_UI", 3) == 0 || strncmp(cn, "NS", 2) == 0) break;
            NSString *n = [NSString stringWithUTF8String:cn];
            NSString *lower = n.lowercaseString;
            if ([lower hasPrefix:@"flex"]) break;
            verdict = FLEXingPSHasAdWord(cn) || [lower containsString:@"advert"] ||
                      [FLEXingAdSDKPresets sdkNameForClassName:n].length > 0 ||
                      FLEXingExternalLexiconIsKnownAdClass(gPSBundleID, n) ||
                      (gPSBundleID.length > 0 && FLEXingAdMemoryIsKnownAdClass(gPSBundleID, n));
            cursor = class_getSuperclass(cursor);
        }
    }
    [cache setObject:@(verdict) forKey:name];
    return verdict;
}

/// 子树里是否有一个广告类视图铺满 root 的 ≥ ratio（深度 ≤6、节点 ≤240）。
static BOOL FLEXingPSViewHasCoveringAd(UIView *root, CGFloat ratio) {
    if (!root) return NO;
    CGFloat area = root.bounds.size.width * root.bounds.size.height;
    if (area <= 1) return NO;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    NSInteger visited = 0;
    while (stack.count > 0 && visited++ < 240) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        NSInteger d = depths.lastObject.integerValue; [depths removeLastObject];
        if (v != root && FLEXingPSClassIsAd(v.class)) {
            CGRect r = [v convertRect:v.bounds toView:root];
            if (r.size.width * r.size.height >= area * ratio) return YES;
        }
        if (d >= 6) continue;
        for (UIView *s in v.subviews) { [stack addObject:s]; [depths addObject:@(d + 1)]; }
    }
    return NO;
}

/// 页面是否有任何可见内容（白屏判定）：可见且有尺寸的叶子 / 文本 / 图片视图。
static BOOL FLEXingPSViewHasVisibleContent(UIView *root) {
    if (!root || root.hidden || root.alpha < 0.01) return NO;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSInteger visited = 0;
    while (stack.count > 0 && visited++ < 400) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if (v.hidden || v.alpha < 0.01 || v.bounds.size.width < 4 || v.bounds.size.height < 4) continue;
        if ([v isKindOfClass:UILabel.class] && ((UILabel *)v).text.length > 0) return YES;
        if ([v isKindOfClass:UIImageView.class] && ((UIImageView *)v).image) return YES;
        if (NSClassFromString(@"WKWebView") && [v isKindOfClass:NSClassFromString(@"WKWebView")]) return YES;
        if (v.layer.contents) return YES;
        [stack addObjectsFromArray:v.subviews];
    }
    return NO;
}

static BOOL FLEXingPSItemIsAd(id item) {
    if (!item || item == [NSNull null]) return NO;
    if ([item isKindOfClass:NSString.class] || [item isKindOfClass:NSNumber.class] ||
        [item isKindOfClass:NSDictionary.class] || [item isKindOfClass:NSArray.class]) return NO;
    if (FLEXingPSClassIsAd(object_getClass(item))) return YES;
    if ([item isKindOfClass:UIViewController.class]) {
        UIViewController *vc = item;
        return vc.isViewLoaded && FLEXingPSViewHasCoveringAd(vc.view, 0.8);
    }
    for (NSString *key in @[@"isAd", @"isAdvertisement", @"isAdvertise", @"isSponsored", @"isPromoted"]) {
        // 只对真有该 getter 的对象取值：被接管的 getter 每次调用都会过滤整组，不能靠 KVC 异常探测。
        if (![item respondsToSelector:NSSelectorFromString(key)]) continue;
        @try {
            id v = [item valueForKey:key];
            if ([v isKindOfClass:NSNumber.class] && [v boolValue]) return YES;
        } @catch (__unused NSException *e) {}
    }
    return NO;
}

#pragma mark - 钩子登记

@interface FLEXingPSHook : NSObject
@property (nonatomic, assign) Method method;
@property (nonatomic, assign) IMP original;
@property (nonatomic, copy) NSString *label;
@property (nonatomic, assign) Class host;
@property (nonatomic, assign) SEL selector;
@property (nonatomic, assign) BOOL isClassMethod;
@end
@implementation FLEXingPSHook
@end

static NSMutableArray<FLEXingPSHook *> *FLEXingPSHooks(void) {
    static NSMutableArray *a; static dispatch_once_t o; dispatch_once(&o, ^{ a = [NSMutableArray array]; }); return a;
}
static NSMutableSet<NSValue *> *FLEXingPSHookedMethods(void) {
    static NSMutableSet *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [NSMutableSet set]; }); return s;
}
static NSMutableSet<NSString *> *FLEXingPSDisabledClasses(void) {
    static NSMutableSet *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [NSMutableSet set]; }); return s;
}
static NSHashTable<UICollectionView *> *FLEXingPSCollectionViews(void) {
    static NSHashTable *t; static dispatch_once_t o; dispatch_once(&o, ^{ t = [NSHashTable weakObjectsHashTable]; }); return t;
}
static NSMutableDictionary<NSString *, FLEXingPSHook *> *FLEXingPSGetterHooks(void) {
    static NSMutableDictionary *d; static dispatch_once_t o; dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; }); return d;
}

static Method FLEXingPSOwnOrInherited(Class cls, SEL sel) {
    NSInteger guard = 0;
    while (cls && guard++ < 6) {
        const char *cn = class_getName(cls);
        if (!cn || strncmp(cn, "UI", 2) == 0 || strncmp(cn, "NS", 2) == 0 || strncmp(cn, "_UI", 3) == 0) return NULL;
        unsigned int count = 0;
        Method *ms = class_copyMethodList(cls, &count);
        Method found = NULL;
        for (unsigned int i = 0; i < count; i++) if (method_getName(ms[i]) == sel) { found = ms[i]; break; }
        free(ms);
        if (found) return found;
        cls = class_getSuperclass(cls);
    }
    return NULL;
}

static void FLEXingPSRegister(Method m, IMP orig, NSString *label,
                              Class host, SEL selector, BOOL isClassMethod) {
    FLEXingPSHook *h = [FLEXingPSHook new];
    h.method = m; h.original = orig; h.label = label;
    h.host = host; h.selector = selector; h.isClassMethod = isClassMethod;
    [FLEXingPSHooks() addObject:h];
    [FLEXingPSHookedMethods() addObject:[NSValue valueWithPointer:m]];
}

#pragma mark - UIPageViewController

static void FLEXingPSScheduleWhiteCheck(UIPageViewController *pvc, NSString *dsClass) {
    __weak UIPageViewController *weakPVC = pvc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIPageViewController *p = weakPVC;
        UIViewController *cur = p.viewControllers.firstObject;
        if (!p || !p.view.window || !cur.isViewLoaded) return;
        if (!FLEXingPSViewHasVisibleContent(cur.view)) {
            FLEXingPSAddDisabled(dsClass);
            gPSReverts++;
            FLEXingPSNote(@"pageslot.revert.blank", dsClass);
        }
    });
}

static void FLEXingPSInstallPageDataSource(id dataSource) {
    if (!dataSource || !gPSEnabled) return;
    Class cls = object_getClass(dataSource);
    NSString *clsName = NSStringFromClass(cls);
    for (NSInteger dir = 0; dir < 2; dir++) {
        SEL sel = dir == 0 ? @selector(pageViewController:viewControllerAfterViewController:)
                           : @selector(pageViewController:viewControllerBeforeViewController:);
        Method m = FLEXingPSOwnOrInherited(cls, sel);
        if (!m || [FLEXingPSHookedMethods() containsObject:[NSValue valueWithPointer:m]]) continue;
        NSString *label = [NSString stringWithFormat:@"%@ -%@", clsName, NSStringFromSelector(sel)];
        typedef id (*PageIMP)(id, SEL, id, id);
        __block PageIMP orig = NULL;
        IMP imp = imp_implementationWithBlock(^id(__unsafe_unretained id self_, __unsafe_unretained id pvc,
                                                   __unsafe_unretained id vc) {
            id next = orig ? orig(self_, sel, pvc, vc) : nil;
            if (!gPSEnabled || !next || [FLEXingPSDisabledClasses() containsObject:clsName]) return next;
            NSInteger hops = 0;
            while (next && hops < 2 && FLEXingPSItemIsAd(next)) {
                id after = orig(self_, sel, pvc, next);
                if (!after || after == next) break;
                FLEXingPSNote(@"pageslot.page.skip", NSStringFromClass(object_getClass(next)));
                next = after; hops++;
            }
            if (hops > 0) {
                gPSPageSkips += hops;
                if ([pvc isKindOfClass:UIPageViewController.class]) FLEXingPSScheduleWhiteCheck(pvc, clsName);
            }
            return next;
        });
        orig = (PageIMP)FLEXingHookRegistryInstall(m, cls, sel, NO, label, imp);
        if (!orig) continue;
        FLEXingPSRegister(m, (IMP)orig, label, cls, sel, NO);
        FLEXingPSNote(@"pageslot.page.install", clsName);
    }
}

#pragma mark - UICollectionView 分页列表

static NSTimer *gPSTimer;

static NSArray<NSString *> *FLEXingPSArrayGetters(Class cls) {
    NSMutableArray *out = [NSMutableArray array];
    NSInteger guard = 0;
    while (cls && guard++ < 3) {
        const char *cn = class_getName(cls);
        if (!cn || strncmp(cn, "UI", 2) == 0 || strncmp(cn, "NS", 2) == 0 || strncmp(cn, "_UI", 3) == 0) break;
        unsigned int count = 0;
        objc_property_t *props = class_copyPropertyList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *attrs = property_getAttributes(props[i]);
            if (!attrs || (!strstr(attrs, "T@\"NSArray\"") && !strstr(attrs, "T@\"NSMutableArray\""))) continue;
            NSString *getter = nil;
            const char *g = strstr(attrs, ",G");
            if (g) {
                const char *end = strchr(g + 2, ',');
                getter = [[NSString alloc] initWithBytes:g + 2 length:(end ? (size_t)(end - g - 2) : strlen(g + 2))
                                                encoding:NSUTF8StringEncoding];
            } else {
                getter = [NSString stringWithUTF8String:property_getName(props[i])];
            }
            if (getter.length > 0 && ![out containsObject:getter]) [out addObject:getter];
        }
        free(props);
        cls = class_getSuperclass(cls);
    }
    return out;
}

static NSArray *FLEXingPSFilterArray(NSArray *arr) {
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:arr.count];
    for (id item in arr) if (!FLEXingPSItemIsAd(item)) [kept addObject:item];
    if (kept.count == arr.count || kept.count == 0) return arr;   // 全是广告时不动（避免整列删空）
    return [arr isKindOfClass:NSMutableArray.class] ? kept : [kept copy];
}

static void FLEXingPSRevertGetter(NSString *key, UICollectionView *cv, NSString *reason) {
    FLEXingPSHook *h = FLEXingPSGetterHooks()[key];
    if (h.host && h.selector) {
        FLEXingHookRegistryRestore(h.host, h.selector, h.isClassMethod, h.label);
    } else if (h.method && h.original) {
        method_setImplementation(h.method, h.original);
    }
    [FLEXingPSGetterHooks() removeObjectForKey:key];
    [FLEXingPSHookedMethods() removeObject:[NSValue valueWithPointer:h.method]];
    gPSReverts++;
    FLEXingPSNote(@"pageslot.cv.revert", [NSString stringWithFormat:@"%@ %@", key, reason]);
    if (cv.window) { @try { [cv reloadData]; } @catch (__unused NSException *e) {} }
}

static void FLEXingPSTryTakeover(UICollectionView *cv, NSIndexPath *adIP) {
    id<UICollectionViewDataSource> ds = cv.dataSource;
    if (!ds || cv.numberOfSections != 1) return;
    Class dsCls = object_getClass(ds);
    NSString *dsName = NSStringFromClass(dsCls);
    if ([FLEXingPSDisabledClasses() containsObject:dsName]) return;
    NSInteger n = [cv numberOfItemsInSection:0];
    if (n < 2 || adIP.item >= n) return;
    for (NSString *getterName in FLEXingPSArrayGetters(dsCls)) {
        SEL sel = NSSelectorFromString(getterName);
        Method m = FLEXingPSOwnOrInherited(dsCls, sel);
        if (!m || method_getNumberOfArguments(m) != 2) continue;
        NSString *key = [NSString stringWithFormat:@"%@ -%@", dsName, getterName];
        if (FLEXingPSGetterHooks()[key]) return;
        id value = nil;
        @try { value = ((id (*)(id, SEL))objc_msgSend)(ds, sel); } @catch (__unused NSException *e) { continue; }
        if (![value isKindOfClass:NSArray.class] || [(NSArray *)value count] != (NSUInteger)n) continue;
        NSArray *arr = value;
        if (!FLEXingPSItemIsAd(arr[adIP.item])) continue;            // 身份证明：广告位上的元素确是广告
        NSArray *filtered = FLEXingPSFilterArray(arr);
        if (filtered == arr) continue;
        // 证实身份 → 接管 getter
        typedef id (*GetterIMP)(id, SEL);
        __block GetterIMP orig = NULL;
        IMP imp = imp_implementationWithBlock(^id(__unsafe_unretained id self_) {
            id r = orig ? orig(self_, sel) : nil;
            if (!gPSEnabled || ![r isKindOfClass:NSArray.class]) return r;
            return FLEXingPSFilterArray(r);
        });
        orig = (GetterIMP)FLEXingHookRegistryInstall(m, dsCls, sel, NO, key, imp);
        if (!orig) continue;
        FLEXingPSHook *h = [FLEXingPSHook new];
        h.method = m; h.original = (IMP)orig; h.label = key;
        h.host = dsCls; h.selector = sel; h.isClassMethod = NO;
        FLEXingPSGetterHooks()[key] = h;
        [FLEXingPSHookedMethods() addObject:[NSValue valueWithPointer:m]];
        // 复核：dataSource 自己报的行数必须同步减少，否则（App 直接读 ivar）立即撤销。
        NSInteger expected = (NSInteger)filtered.count;
        NSInteger reported = -1;
        @try {
            if ([ds respondsToSelector:@selector(collectionView:numberOfItemsInSection:)])
                reported = [ds collectionView:cv numberOfItemsInSection:0];
        } @catch (__unused NSException *e) {}
        if (reported != expected) {
            FLEXingPSRevertGetter(key, nil, [NSString stringWithFormat:@"count %ld≠%ld", (long)reported, (long)expected]);
            FLEXingPSAddDisabled(dsName);
            return;
        }
        gPSCVTakeovers++;
        FLEXingPSNote(@"pageslot.cv.takeover", [NSString stringWithFormat:@"%@ %ld→%ld", key, (long)n, (long)expected]);
        @try { [cv reloadData]; } @catch (__unused NSException *e) {
            FLEXingPSRevertGetter(key, cv, @"reload exception");
            FLEXingPSAddDisabled(dsName);
            return;
        }
        __weak UICollectionView *weakCV = cv;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UICollectionView *c = weakCV;
            if (!c.window) return;
            BOOL anyContent = NO;
            for (UICollectionViewCell *cell in c.visibleCells) {
                if (FLEXingPSViewHasVisibleContent(cell.contentView)) { anyContent = YES; break; }
            }
            if (!anyContent) {
                FLEXingPSRevertGetter(key, c, @"blank");
                FLEXingPSAddDisabled(dsName);
            }
        });
        return;
    }
    // 证明不了身份：只记诊断，不猜。
    FLEXingPSAddDisabled(dsName);
    FLEXingPSNote(@"pageslot.cv.unproven", dsName);
}

static void FLEXingPSTick(void) {
    if (!gPSEnabled) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    CGSize screen = UIScreen.mainScreen.bounds.size;
    for (UICollectionView *cv in FLEXingPSCollectionViews().allObjects) {
        if (!cv.window || !cv.pagingEnabled || cv.isDragging || cv.isDecelerating || cv.isTracking) continue;
        CGRect inWindow = [cv convertRect:cv.bounds toView:cv.window];
        if (inWindow.size.width < screen.width * 0.8 || inWindow.size.height < screen.height * 0.6) continue;
        if (!cv.dataSource || [FLEXingPSDisabledClasses() containsObject:NSStringFromClass(object_getClass(cv.dataSource))]) continue;
        for (UICollectionViewCell *cell in cv.visibleCells) {
            if (cell.bounds.size.width < cv.bounds.size.width * 0.8) continue;
            if (!FLEXingPSViewHasCoveringAd(cell.contentView, 0.8)) continue;
            NSIndexPath *ip = [cv indexPathForCell:cell];
            if (ip) FLEXingPSTryTakeover(cv, ip);
            break;
        }
    }
}

#pragma mark - 系统入口（setDataSource:）

static IMP gPSOrigPageSetDS;
static IMP gPSOrigCVSetDS;

static void FLEXingPSHookedPageSetDataSource(UIPageViewController *self_, SEL _cmd, id ds) {
    if (gPSOrigPageSetDS) ((void (*)(id, SEL, id))gPSOrigPageSetDS)(self_, _cmd, ds);
    if (gPSEnabled && ds) FLEXingPSInstallPageDataSource(ds);
}

static void FLEXingPSHookedCVSetDataSource(UICollectionView *self_, SEL _cmd, id ds) {
    if (gPSOrigCVSetDS) ((void (*)(id, SEL, id))gPSOrigCVSetDS)(self_, _cmd, ds);
    if (gPSEnabled && ds) [FLEXingPSCollectionViews() addObject:self_];
}

@implementation FLEXingPageAdSlotTakeover

+ (instancetype)sharedTakeover {
    static FLEXingPageAdSlotTakeover *t; static dispatch_once_t o; dispatch_once(&o, ^{ t = [self new]; }); return t;
}

- (void)startForBundle:(NSString *)bundleIdentifier {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self startForBundle:bundleIdentifier]; });
        return;
    }
    gPSBundleID = [bundleIdentifier copy];
    if (gPSEnabled) return;
    if (gPSDowngradeDisabled) {
        FLEXingPSNote(@"pageslot.start.skipped", gPSDowngradeNote ?: @"");
        return;
    }
    if (!FLEXingPSLoadStateForStart(bundleIdentifier)) return;   // 上次异常退出，本次停用
    gPSEnabled = YES;
    FLEXingPSSaveState();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kFLEXingPSStableDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!gPSState) return;
        gPSState[@"stable"] = @YES;
        gPSState[@"pending"] = @NO;
        FLEXingPSSaveState();
        FLEXingPSNote(@"pageslot.stable", @"");
    });
    Method pm = class_getInstanceMethod(UIPageViewController.class, @selector(setDataSource:));
    if (pm && !gPSOrigPageSetDS)
        gPSOrigPageSetDS = FLEXingHookRegistryInstall(pm, UIPageViewController.class, @selector(setDataSource:), NO,
                                                      @"pageslot.pvc.setDataSource",
                                                      (IMP)FLEXingPSHookedPageSetDataSource);
    Method cm = class_getInstanceMethod(UICollectionView.class, @selector(setDataSource:));
    if (cm && !gPSOrigCVSetDS)
        gPSOrigCVSetDS = FLEXingHookRegistryInstall(cm, UICollectionView.class, @selector(setDataSource:), NO,
                                                    @"pageslot.cv.setDataSource",
                                                    (IMP)FLEXingPSHookedCVSetDataSource);
    if (!gPSTimer) {
        gPSTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) { FLEXingPSTick(); }];
        gPSTimer.tolerance = 0.5;
    }
    FLEXingPSNote(@"pageslot.start", bundleIdentifier);
}

- (void)stop {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self stop]; });
        return;
    }
    if (!gPSEnabled && FLEXingPSHooks().count == 0 && FLEXingPSGetterHooks().count == 0) return;
    gPSEnabled = NO;
    // 主动停止不是崩溃：标记稳定点，避免下次冷启动被误判成「上次异常退出」。
    if (gPSState) {
        gPSState[@"pending"] = @NO;
        gPSState[@"stable"] = @YES;
        FLEXingPSSaveState();
    }
    [gPSTimer invalidate]; gPSTimer = nil;
    Method pm = class_getInstanceMethod(UIPageViewController.class, @selector(setDataSource:));
    if (pm && gPSOrigPageSetDS) {
        FLEXingHookRegistryRestore(UIPageViewController.class, @selector(setDataSource:), NO,
                                   @"pageslot.pvc.setDataSource");
        gPSOrigPageSetDS = NULL;
    }
    Method cm = class_getInstanceMethod(UICollectionView.class, @selector(setDataSource:));
    if (cm && gPSOrigCVSetDS) {
        FLEXingHookRegistryRestore(UICollectionView.class, @selector(setDataSource:), NO,
                                   @"pageslot.cv.setDataSource");
        gPSOrigCVSetDS = NULL;
    }
    for (FLEXingPSHook *h in FLEXingPSHooks()) {
        if (h.host && h.selector) FLEXingHookRegistryRestore(h.host, h.selector, h.isClassMethod, h.label);
    }
    for (FLEXingPSHook *h in FLEXingPSGetterHooks().allValues) {
        if (h.host && h.selector) FLEXingHookRegistryRestore(h.host, h.selector, h.isClassMethod, h.label);
    }
    [FLEXingPSHooks() removeAllObjects];
    [FLEXingPSGetterHooks() removeAllObjects];
    [FLEXingPSHookedMethods() removeAllObjects];
    [FLEXingPSCollectionViews() removeAllObjects];
    FLEXingPSNote(@"pageslot.stop", @"");
}

- (NSDictionary<NSString *, id> *)diagnostics {
    NSMutableArray *hooks = [NSMutableArray array];
    for (FLEXingPSHook *h in FLEXingPSHooks()) [hooks addObject:h.label ?: @""];
    for (FLEXingPSHook *h in FLEXingPSGetterHooks().allValues) [hooks addObject:h.label ?: @""];
    return @{
        @"enabled": @(gPSEnabled),
        @"downgradeDisabled": @(gPSDowngradeDisabled),
        @"downgradeNote": gPSDowngradeNote ?: @"",
        @"persistedDisabledClasses": gPSState[@"disabledClasses"] ?: @[],
        @"pageSkips": @(gPSPageSkips),
        @"collectionTakeovers": @(gPSCVTakeovers),
        @"reverts": @(gPSReverts),
        @"disabledClasses": FLEXingPSDisabledClasses().allObjects ?: @[],
        @"trackedCollectionViews": @(FLEXingPSCollectionViews().count),
        @"hooks": hooks,
        @"log": [gPSLog copy] ?: @[],
    };
}

@end
