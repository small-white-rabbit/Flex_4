//
//  FLEXingPageSlotHealer.m
//  FlexPatch
//
//  「去掉广告却整页空白」的根治：UC 小说 / 漫画 / 图集把整页广告做成翻页器
//  页序列里的一页。视图层 Hidden / 归零 / F6 行高坍陷只改变这一页画什么，
//  改变不了页数 —— 页槽位由 pageDataSource 决定，隐藏广告必然留下空白页。
//  1.7.25 只做了诊断（fullPageAdSlots），1.7.26 在这里补上真正的修复。
//
//  做法：接管翻页器数据源「取相邻页 VC」的出口（UIPageViewController 标准
//  签名 + 阅读器自定义带 preloadType/turnPage 的签名），发现整页广告 VC 时
//  以它为 reference 沿**原链**再取一页，让广告 VC 根本不进入复用页容器。
//  · 不改 contentOffset，不动 itemBeginPoint / resetScrollViewContentSize
//    那套阅读进度记账（1.7.25 明确禁止强改偏移，会跳章 / 来回弹）；
//  · 不硬编码任何 App 类名：目标用 selector 精确集合 + 签名校验发现，
//    整页广告 VC 用「语义 getter + 视图结构」双通道判定；
//  · 拿不到下一页 / 回到自己 / 抛异常时原样返回，绝不返回 nil 打断页链；
//  · 全类表扫描只在启动阶段的后台串行队列做 3 次（与数据层同款），
//    不是主线程定时器；翻页路径的判定有节点上限、深度上限、@try 兜底。
//

#import "FLEXingPageSlotHealer.h"
#import "FLEXingAppConfig.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <UIKit/UIKit.h>
#import <stdint.h>
#import <string.h>
#import <dispatch/dispatch.h>

#pragma mark - 接管记录

@interface FLEXingPSHook : NSObject
@property (nonatomic, assign) Class cls;
@property (nonatomic, copy) NSString *selector;
@property (nonatomic, assign) NSInteger signature;
@property (nonatomic, assign) IMP originalIMP;
@property (nonatomic, assign) NSUInteger hitCount;
@property (nonatomic, assign) NSUInteger skippedCount;
@property (nonatomic, strong) NSMutableArray<NSString *> *skippedVCClasses;
@end

@implementation FLEXingPSHook
- (instancetype)init {
    self = [super init];
    if (self) _skippedVCClasses = [NSMutableArray array];
    return self;
}
@end

// 只认这几种精确签名：返回对象，前两个用户参数是对象，其余是 int / BOOL。
// 任何别的组合（结构体、浮点、更多参数）一律不碰，绝不靠前缀猜方法。
typedef NS_ENUM(NSInteger, FLEXingPSSignature) {
    FLEXingPSSignatureNone = 0,
    FLEXingPSSignatureOO   = 1,   // @ @
    FLEXingPSSignatureOOI  = 2,   // @ @ i
    FLEXingPSSignatureOOIB = 3,   // @ @ i B
};

static NSMutableArray<FLEXingPSHook *> *gPSHooks;
static NSMutableSet<NSString *> *gPSHookKeys;
static NSLock *gPSLock;
static BOOL gPSInstalled = NO;
static BOOL gPSEnabled = NO;
static NSString *gPSBundleID;
static dispatch_queue_t gPSQueue;
static id gPSWindowObserver;
static NSUInteger gPSWindowScans = 0;
static NSDate *gPSLastWindowScan;

// 诊断计数（原子，翻页路径低频但可能被多个队列碰到）
static volatile int32_t gPSHookHits = 0;
static volatile int32_t gPSSkippedPages = 0;
static volatile int32_t gPSSemanticCandidates = 0;
static volatile int32_t gPSStructureRejects = 0;
static volatile int32_t gPSExceptions = 0;
static volatile int32_t gPSInstalledCount = 0;
static volatile int32_t gPSUnsupportedSignatures = 0;

static NSLock *FLEXingPSLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gPSLock = [NSLock new]; });
    return gPSLock;
}
static NSMutableArray<FLEXingPSHook *> *FLEXingPSHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gPSHooks = [NSMutableArray array]; });
    return gPSHooks;
}
static NSMutableSet<NSString *> *FLEXingPSHookKeys(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gPSHookKeys = [NSMutableSet set]; });
    return gPSHookKeys;
}

#pragma mark - 广告类名的窄口径判定

/// 与数据层同口径：只收 SDK 前缀 + AD 整词，绝不含 recommend / banner 这类
/// 弱词。判宽了会把「看过这本书的人都在读」的推荐页当成广告页整页跳过。
static BOOL FLEXingPSClassNameLooksLikeAd(NSString *name) {
    if (name.length == 0) return NO;
    NSString *lower = name.lowercaseString;
    static NSArray<NSString *> *strong;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        strong = @[@"advert", @"adview", @"adbanner", @"adcell", @"adcontainer",
                   @"adslot", @"adsplash", @"adfeed", @"adimage", @"adlabel",
                   @"gdt", @"buad", @"pangolin", @"csj", @"noahad", @"ksad",
                   @"sigmob", @"mintegral", @"pangle"];
    });
    for (NSString *word in strong) {
        if ([lower containsString:word]) return YES;
    }
    NSString *leaf = [name componentsSeparatedByString:@"."].lastObject ?: name;
    if ([leaf hasPrefix:@"AD"] || [leaf hasPrefix:@"GDT"] ||
        [leaf hasPrefix:@"BUAD"] || [leaf hasPrefix:@"HCAD"] || [leaf hasPrefix:@"ABU"]) return YES;
    NSRange range = [leaf rangeOfString:@"AD"];
    if (range.location != NSNotFound) {
        NSUInteger next = NSMaxRange(range);
        if (next >= leaf.length) return YES;
        if ([[NSCharacterSet uppercaseLetterCharacterSet]
                characterIsMember:[leaf characterAtIndex:next]]) return YES;
    }
    return NO;
}

#pragma mark - 整页广告 VC 判定

/// 有界遍历：深度 <= 6、总节点 <= 80。绝不碰视图属性之外的东西。
static void FLEXingPSWalkView(UIView *view, NSUInteger depth, NSUInteger *budget,
                              void (^visit)(UIView *v)) {
    if (!view || depth > 6 || !budget || *budget == 0) return;
    *budget -= 1;
    visit(view);
    for (UIView *sub in view.subviews) {
        if (*budget == 0) break;
        FLEXingPSWalkView(sub, depth + 1, budget, visit);
    }
}

/// 结构证据：页内有「整页宽 + 广告类 + 已被插件隐藏 / 归零」的覆盖视图，
/// 且没有可见文本。UC 小说广告页 = 空的正文容器 + 390x0 的
/// UCNBExtendTouchAdView(hidden) + 0x0 的广告模板；正文页由 CoreText 绘制，
/// 子树里根本没有广告类视图；书末推荐页 / 评论页都有可见 UILabel。
static BOOL FLEXingPSViewHasCollapsedAdOverlay(UIView *root) {
    if (!root) return NO;
    CGFloat pageW = CGRectGetWidth(root.bounds);
    if (pageW < 200.0) return NO;
    __block BOOL overlay = NO;
    __block NSUInteger visibleTextNodes = 0;
    NSUInteger budget = 80;
    FLEXingPSWalkView(root, 0, &budget, ^(UIView *v) {
        if (visibleTextNodes > 0) return;
        if (!v.hidden && v.alpha > 0.01 && [v isKindOfClass:UILabel.class] &&
            ((UILabel *)v).text.length > 0 &&
            CGRectGetWidth(v.bounds) > 1.0 && CGRectGetHeight(v.bounds) > 1.0) {
            visibleTextNodes++;
        }
        if (overlay) return;
        BOOL wide = CGRectGetWidth(v.bounds) >= pageW * 0.8;
        BOOL cleared = v.hidden || v.alpha <= 0.01 || CGRectGetHeight(v.bounds) <= 1.0;
        if (wide && cleared && FLEXingPSClassNameLooksLikeAd(NSStringFromClass(v.class))) {
            overlay = YES;
        }
    });
    if (visibleTextNodes > 0) return NO;
    return overlay;
}

/// 语义候选：整页广告 BOOL getter。**只用来筛候选，不单独下结论** ——
/// UC 的 isFullAdOrCommentPage 名字里带 Comment，整页评论页也会返回 YES，
/// 直接用会把正常内容页跳掉，必须过一遍结构复核。
static BOOL FLEXingPSVCHasAdSemanticGetter(id vc) {
    static NSArray<NSString *> *getters;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        getters = @[@"isFullAdOrCommentPage", @"isFullAdPage", @"isFullPageAd",
                    @"isAdPage", @"isFullScreenAdPage", @"isHcAd", @"isNoahAd"];
    });
    for (NSString *name in getters) {
        SEL sel = NSSelectorFromString(name);
        if (![vc respondsToSelector:sel]) continue;
        NSMethodSignature *sig = [vc methodSignatureForSelector:sel];
        if (!sig || sig.numberOfArguments != 2) continue;
        const char *ret = sig.methodReturnType;
        if (!ret || (ret[0] != 'B' && ret[0] != 'c' && ret[0] != 'b')) continue;
        BOOL (*fn)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
        if (fn(vc, sel)) return YES;
    }
    return NO;
}

static BOOL FLEXingPSVCIsFullPageAd(id vc) {
    if (!vc) return NO;
    @try {
        if (![vc isKindOfClass:UIViewController.class]) return NO;
        BOOL semantic = FLEXingPSVCHasAdSemanticGetter(vc);
        if (semantic) __sync_fetch_and_add(&gPSSemanticCandidates, 1);

        if (!semantic) {
            // 没有语义 getter 的 App：只能靠结构。view 未加载就放过，
            // 绝不为了判定去触发 loadView（避免数据源方法里产生布局副作用）。
            if (![vc isViewLoaded]) return NO;
            return FLEXingPSViewHasCollapsedAdOverlay([vc view]);
        }
        // 有语义候选：用结构复核排除「共享 getter 的整页评论页 / 推荐页」。
        // 这里允许取 view —— 数据源返回的 VC 马上就要进视图层级，
        // view 必然被加载，只是提前几十毫秒；仍用 @try 兜底。
        UIView *root = [vc view];
        BOOL confirmed = FLEXingPSViewHasCollapsedAdOverlay(root);
        if (!confirmed) __sync_fetch_and_add(&gPSStructureRejects, 1);
        return confirmed;
    } @catch (NSException *exception) {
        __sync_fetch_and_add(&gPSExceptions, 1);
        return NO;
    }
}

#pragma mark - 目标出口

/// 精确 selector 集合（UIKit 标准 UIPageViewControllerDataSource 两个 + 阅读器
/// 自定义带 preloadType / turnPage 的两个）。绝不做前缀匹配。
static NSSet<NSString *> *FLEXingPSTargetSelectors(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"pageViewController:viewControllerAfterViewController:",
            @"pageViewController:viewControllerBeforeViewController:",
            @"pageViewController:viewControllerAfterViewController:preloadType:turnPage:",
            @"pageViewController:viewControllerBeforeViewController:preloadType:",
        ]];
    });
    return set;
}

static BOOL FLEXingPSArgTypeIsInt(char c) { return c == 'i' || c == 'I'; }
static BOOL FLEXingPSArgTypeIsBool(char c) { return c == 'B' || c == 'c' || c == 'b'; }

static FLEXingPSSignature FLEXingPSSignatureForMethod(Method method) {
    if (!method) return FLEXingPSSignatureNone;
    char *rt = method_copyReturnType(method);
    char r = rt ? rt[0] : '\0';
    free(rt);
    if (r != '@') return FLEXingPSSignatureNone;

    NSUInteger total = method_getNumberOfArguments(method);
    if (total < 4) return FLEXingPSSignatureNone;   // self, _cmd, pager, refVC
    for (unsigned int i = 2; i < 4; i++) {
        char *at = method_copyArgumentType(method, i);
        char c = at ? at[0] : '\0';
        free(at);
        if (c != '@') return FLEXingPSSignatureNone;
    }
    if (total == 4) return FLEXingPSSignatureOO;
    if (total == 5) {
        char *at = method_copyArgumentType(method, 4);
        char c = at ? at[0] : '\0';
        free(at);
        return FLEXingPSArgTypeIsInt(c) ? FLEXingPSSignatureOOI : FLEXingPSSignatureNone;
    }
    if (total == 6) {
        char *a4 = method_copyArgumentType(method, 4);
        char *a5 = method_copyArgumentType(method, 5);
        char c4 = a4 ? a4[0] : '\0', c5 = a5 ? a5[0] : '\0';
        free(a4); free(a5);
        if (FLEXingPSArgTypeIsInt(c4) && FLEXingPSArgTypeIsBool(c5)) return FLEXingPSSignatureOOIB;
    }
    return FLEXingPSSignatureNone;
}

#pragma mark - 跳过逻辑

/// 最多连跳 2 页。每一步都重新判定，任一环节拿不到下一页就原样交回，
/// 绝不返回 nil（返回 nil 会让翻页器认为到头 / 断链）。
static id FLEXingPSSkipAdPages(FLEXingPSHook *hook, id result, id (^next)(id refVC)) {
    if (!result) return nil;
    id current = result;
    for (NSUInteger i = 0; i < 2; i++) {
        if (!FLEXingPSVCIsFullPageAd(current)) return current;
        id nextVC = nil;
        @try {
            nextVC = next(current);
        } @catch (NSException *exception) {
            __sync_fetch_and_add(&gPSExceptions, 1);
            return current;
        }
        if (!nextVC || nextVC == current) return current;
        NSString *cn = NSStringFromClass([current class]) ?: @"";
        if (hook.skippedVCClasses.count < 12 && ![hook.skippedVCClasses containsObject:cn]) {
            [hook.skippedVCClasses addObject:cn];
        }
        hook.skippedCount += 1;
        __sync_fetch_and_add(&gPSSkippedPages, 1);
        current = nextVC;
    }
    return current;
}

static IMP FLEXingPSMakeIMP(FLEXingPSHook *hook, FLEXingPSSignature sig) {
    SEL sel = NSSelectorFromString(hook.selector);
    __unsafe_unretained FLEXingPSHook *weakHook = hook;

    if (sig == FLEXingPSSignatureOO) {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self_,
                                               __unsafe_unretained id pager,
                                               __unsafe_unretained id refVC) {
            IMP orig = weakHook.originalIMP;
            if (!orig) return nil;
            id result = ((id (*)(id, SEL, id, id))orig)(self_, sel, pager, refVC);
            if (!gPSEnabled) return result;
            __sync_fetch_and_add(&gPSHookHits, 1);
            weakHook.hitCount += 1;
            return FLEXingPSSkipAdPages(weakHook, result, ^id(id ref) {
                return ((id (*)(id, SEL, id, id))orig)(self_, sel, pager, ref);
            });
        });
    }
    if (sig == FLEXingPSSignatureOOI) {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self_,
                                               __unsafe_unretained id pager,
                                               __unsafe_unretained id refVC,
                                               int preloadType) {
            IMP orig = weakHook.originalIMP;
            if (!orig) return nil;
            id result = ((id (*)(id, SEL, id, id, int))orig)(self_, sel, pager, refVC, preloadType);
            if (!gPSEnabled) return result;
            __sync_fetch_and_add(&gPSHookHits, 1);
            weakHook.hitCount += 1;
            return FLEXingPSSkipAdPages(weakHook, result, ^id(id ref) {
                return ((id (*)(id, SEL, id, id, int))orig)(self_, sel, pager, ref, preloadType);
            });
        });
    }
    return imp_implementationWithBlock(^id(__unsafe_unretained id self_,
                                           __unsafe_unretained id pager,
                                           __unsafe_unretained id refVC,
                                           int preloadType,
                                           BOOL turnPage) {
        IMP orig = weakHook.originalIMP;
        if (!orig) return nil;
        id result = ((id (*)(id, SEL, id, id, int, BOOL))orig)(self_, sel, pager, refVC,
                                                               preloadType, turnPage);
        if (!gPSEnabled) return result;
        __sync_fetch_and_add(&gPSHookHits, 1);
        weakHook.hitCount += 1;
        return FLEXingPSSkipAdPages(weakHook, result, ^id(id ref) {
            return ((id (*)(id, SEL, id, id, int, BOOL))orig)(self_, sel, pager, ref,
                                                              preloadType, turnPage);
        });
    });
}

#pragma mark - 安装

static BOOL FLEXingPSShouldSkipClass(Class cls) {
    if (!cls) return YES;
    const char *raw = class_getName(cls);
    if (!raw) return YES;
    // 自己的类、系统私有类不碰；它们不会实现业务翻页数据源方法。
    if (strncmp(raw, "FLEXing", 7) == 0 ||
        strncmp(raw, "FlexPatch", 9) == 0 ||
        raw[0] == '_') return YES;
    return NO;
}

static NSUInteger FLEXingPSInstallHooksForClass(Class cls) {
    if (!gPSEnabled || FLEXingPSShouldSkipClass(cls)) return 0;

    // 快路径：84290 个已加载类里绝大多数一个目标 selector 都不响应。
    // 先用 4 次 class_getInstanceMethod 探测（不枚举整个方法表），
    // 只有命中的类才进昂贵的 class_copyMethodList，启动开销可忽略。
    NSMutableArray<NSString *> *matched = nil;
    for (NSString *selName in FLEXingPSTargetSelectors()) {
        if (class_getInstanceMethod(cls, NSSelectorFromString(selName))) {
            if (!matched) matched = [NSMutableArray array];
            [matched addObject:selName];
        }
    }
    if (matched.count == 0) return 0;

    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (!methods) return 0;
    NSUInteger installed = 0;
    for (unsigned int i = 0; i < count; i++) {
        Method method = methods[i];
        NSString *selector = NSStringFromSelector(method_getName(method));
        if (![matched containsObject:selector]) continue;
        FLEXingPSSignature sig = FLEXingPSSignatureForMethod(method);
        if (sig == FLEXingPSSignatureNone) {
            __sync_fetch_and_add(&gPSUnsupportedSignatures, 1);
            continue;
        }
        // 只接管实现在这个类自身的方法：继承来的会在父类那一轮处理，
        // 重复替换会让 orig 指向别的实例的记录，原实现丢失。
        if (class_getInstanceMethod(cls, method_getName(method)) != method) continue;

        const char *raw = class_getName(cls);
        NSString *key = [NSString stringWithFormat:@"%s.%@", raw, selector];
        [FLEXingPSLock() lock];
        BOOL known = [FLEXingPSHookKeys() containsObject:key];
        [FLEXingPSLock() unlock];
        if (known) continue;

        FLEXingPSHook *hook = [FLEXingPSHook new];
        hook.cls = cls;
        hook.selector = selector;
        hook.signature = sig;
        hook.originalIMP = method_getImplementation(method);
        IMP newIMP = FLEXingPSMakeIMP(hook, sig);
        if (!newIMP) continue;
        method_setImplementation(method, newIMP);

        [FLEXingPSLock() lock];
        [FLEXingPSHookKeys() addObject:key];
        [FLEXingPSHooks() addObject:hook];
        [FLEXingPSLock() unlock];
        __sync_fetch_and_add(&gPSInstalledCount, 1);
        NSLog(@"[FlexPatch] 整页广告页跳过：接管 -[%s %@]", raw, selector);
        installed++;
    }
    free(methods);
    return installed;
}

/// 与 FLEXingFeedAdDataFilter 同款：后台串行队列扫描，不是主线程定时器。
/// 只做 3 次（启动 / 2s / 6s），另加窗口变化的节流补扫覆盖「启动很久后才
/// 打开阅读器」的场景（类那时才被加载）。全都有上限，不常驻。
static void FLEXingPSScanAllClasses(void) {
    if (!gPSEnabled) return;
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (!classes) return;
    count = objc_getClassList(classes, count);
    for (int i = 0; i < count; i++) {
        @autoreleasepool {
            (void)FLEXingPSInstallHooksForClass(classes[i]);
        }
    }
    free(classes);
}

static void FLEXingPSScheduleScan(BOOL force) {
    if (!gPSEnabled) return;
    if (!force && gPSWindowScans >= 10) return;
    NSDate *now = [NSDate date];
    if (!force && gPSLastWindowScan && [now timeIntervalSinceDate:gPSLastWindowScan] < 4.0) return;
    gPSLastWindowScan = now;
    if (!force) gPSWindowScans += 1;
    dispatch_async(gPSQueue, ^{ FLEXingPSScanAllClasses(); });
}

#pragma mark - 公开接口

@implementation FLEXingPageSlotHealer

+ (instancetype)sharedHealer {
    static FLEXingPageSlotHealer *healer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ healer = [FLEXingPageSlotHealer new]; });
    return healer;
}

- (void)startForBundle:(NSString *)bundleIdentifier {
    static dispatch_once_t queueOnce;
    dispatch_once(&queueOnce, ^{
        gPSQueue = dispatch_queue_create("com.flexpatch.pageslot.healer",
                                         DISPATCH_QUEUE_SERIAL);
    });
    NSString *bundle = bundleIdentifier ?: @"";
    if (!FLEXingIsPageSlotSkipEnabledForBundle(bundle)) {
        // 单 App 关掉：只让钩子空转，不卸载（卸载后去重表会拦住重装）。
        gPSEnabled = NO;
        return;
    }
    gPSBundleID = [bundle copy];
    gPSEnabled = YES;

    @synchronized (self) {
        if (gPSInstalled) {
            // 开关重新打开 / 热重载：补一次扫描即可，钩子本来就在。
            FLEXingPSScheduleScan(YES);
            return;
        }
        gPSInstalled = YES;
    }

    NSLog(@"[FlexPatch] 整页广告页跳过：%@ 启动（页数据链，不改 contentOffset）", bundle);
    FLEXingPSScheduleScan(YES);
    for (NSNumber *delay in @[@2.0, @6.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            FLEXingPSScheduleScan(YES);
        });
    }
    // 用户可能在启动十几秒后才点进小说：窗口变化时补扫（节流 4s / 最多 10 次）。
    if (!gPSWindowObserver) {
        gPSWindowObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIWindowDidBecomeKeyNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            FLEXingPSScheduleScan(NO);
        }];
    }
}

- (void)stop {
    // 钩子是 method_setImplementation 装的，还原后去重表仍认为「已装」，
    // 再次打开开关就会永久失效 —— 所以只置失效位，保留 IMP。
    gPSEnabled = NO;
    NSLog(@"[FlexPatch] 整页广告页跳过：已停止（钩子空转）");
}

- (NSDictionary<NSString *, id> *)diagnostics {
    NSMutableArray *rows = [NSMutableArray array];
    NSUInteger skipped = 0;
    [FLEXingPSLock() lock];
    NSArray<FLEXingPSHook *> *snapshot = [FLEXingPSHooks() copy];
    [FLEXingPSLock() unlock];
    for (FLEXingPSHook *hook in snapshot) {
        skipped += hook.skippedCount;
        [rows addObject:@{
            @"class": hook.cls ? [NSString stringWithUTF8String:class_getName(hook.cls)] : @"",
            @"selector": hook.selector ?: @"",
            @"signature": @(hook.signature),
            @"hits": @(hook.hitCount),
            @"skipped": @(hook.skippedCount),
            @"skippedVCClasses": [hook.skippedVCClasses copy] ?: @[],
        }];
    }
    return @{
        @"enabled": @(gPSEnabled),
        @"bundleIdentifier": gPSBundleID ?: @"",
        @"hookCount": @(snapshot.count),
        @"hookHits": @(gPSHookHits),
        @"skippedTotal": @(skipped),
        @"semanticCandidates": @(gPSSemanticCandidates),
        @"structureRejects": @(gPSStructureRejects),
        @"unsupportedSignatures": @(gPSUnsupportedSignatures),
        @"exceptions": @(gPSExceptions),
        @"windowScans": @(gPSWindowScans),
        @"hooks": rows,
        @"hint": @"skippedTotal=0 且 hookHits>0：出口接管了但没识别到整页广告 VC，看 semanticCandidates / structureRejects；hookCount=0 说明这个 App 不走这四类取相邻页出口。",
    };
}

@end
