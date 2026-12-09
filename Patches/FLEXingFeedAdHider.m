//
//  FLEXingFeedAdHider.m
//  FlexPatch — 信息流广告视图兜底隐藏
//

#import "FLEXingFeedAdHider.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingPlaceholderHealer.h"
#import "FLEXingRuleStore.h"
#import "FLEXingAdMemory.h"
#import "FLEXingAdDiagnostics.h"
#import "FLEXingViewEngine.h"

/// 最多接管多少个类：广告视图体系通常只有几十个类，上限只防极端 App。
static const NSInteger kFeedAdMaxClasses = 96;
/// 从广告视图向上找 contentView 宿主的深度上限。
static const NSInteger kFeedAdHostDepth = 16;

#pragma mark - 记录

@interface FLEXingFeedAdHookRecord : NSObject
@property (nonatomic) Class cls;
@property (nonatomic, copy) NSString *className;
@property (nonatomic) IMP originalIMP;
@property (nonatomic) BOOL addedMethod;
@end

@implementation FLEXingFeedAdHookRecord
@end

static NSMutableDictionary<NSString *, FLEXingFeedAdHookRecord *> *gFeedAdRecords;
static NSLock *gFeedAdLock;
static NSMutableArray<NSString *> *gFeedAdHitLog;
static NSUInteger gFeedAdHitCount;
static BOOL gFeedAdInstalled;
static BOOL gFeedAdEnabled;
static NSString *gFeedAdBundleID;
static dispatch_once_t gFeedAdOnce;
static dispatch_queue_t gFeedAdScanQueue;

/// 沿父类链找记录：钩子可能装在族根上，实例却是它的子类。
static FLEXingFeedAdHookRecord *FLEXingFeedAdRecordForClass(Class cls) {
    NSInteger guard = 0;
    Class cursor = cls;
    while (cursor && guard++ < 16) {
        FLEXingFeedAdHookRecord *record =
            gFeedAdRecords[NSStringFromClass(cursor)];
        if (record) return record;
        cursor = class_getSuperclass(cursor);
    }
    return nil;
}

#pragma mark - 判定

/// 纯 C 的粗筛：只用来把 7 万多个类压到几十个再做 ObjC 分词判定。
/// 「ad 两端必须是词边界」：Header / Load / Upload / Address / Adapter 都不会命中，
/// ListADBaseView / NativeAdView / GDTAdView 会命中。
static BOOL FLEXingFeedAdNameHasAdBoundary(const char *name) {
    if (!name || !*name) return NO;
    size_t length = strlen(name);
    for (size_t i = 0; i + 1 < length; i++) {
        char a = name[i];
        char b = name[i + 1];
        if ((a != 'a' && a != 'A') || (b != 'd' && b != 'D')) continue;
        char previous = (i > 0) ? name[i - 1] : 0;
        char next = (i + 2 < length) ? name[i + 2] : 0;
        BOOL leftOK = (a == 'A') || !(previous >= 'a' && previous <= 'z');
        BOOL rightOK = !(next >= 'a' && next <= 'z');
        if (leftOK && rightOK) return YES;
    }
    return NO;
}

static BOOL FLEXingFeedAdNameContains(const char *name, const char *needle) {
    return name && needle && strcasestr(name, needle) != NULL;
}

static BOOL FLEXingFeedAdClassIsViewSubclass(Class cls) {
    NSInteger guard = 0;
    Class cursor = cls;
    while (cursor && guard++ < 24) {
        if (cursor == [UIView class]) return YES;
        cursor = class_getSuperclass(cursor);
    }
    return NO;
}

/// Cell / ReusableView 体系：这类类被 hidden 后复用到普通行，正常内容会整行消失。
/// 共用 Cell 的广告收敛是 F5 受控坍陷的职责，本模块不碰。
static BOOL FLEXingFeedAdClassIsCellLike(Class cls) {
    NSInteger guard = 0;
    Class cursor = cls;
    while (cursor && guard++ < 24) {
        if (cursor == [UICollectionViewCell class] ||
            cursor == [UICollectionReusableView class] ||
            cursor == [UITableViewCell class] ||
            cursor == [UITableViewHeaderFooterView class]) {
            return YES;
        }
        cursor = class_getSuperclass(cursor);
    }
    return NO;
}

/// 广告语义：自身类名不命中时沿父类链向上再查至多 3 层。
/// HCMainListVerticalVideoView 这类样式子类自身不带 ad 词，语义在基类上。
static BOOL FLEXingFeedAdClassLooksLikeAd(Class cls) {
    NSInteger guard = 0;
    Class cursor = cls;
    while (cursor && guard++ < 4) {
        NSString *name = NSStringFromClass(cursor);
        if (name.length > 0 &&
            [FLEXingAdControlHeuristics classNameLooksLikeAdRelated:name]) return YES;
        cursor = class_getSuperclass(cursor);
    }
    return NO;
}

/// 只处理「位于某个带 contentView 的宿主（Cell）子树里」的广告视图。
/// 全屏广告（启动图 / 插屏 / 海报）的视图挂不到 cell 上，不归本模块管。
static BOOL FLEXingFeedAdViewSitsInCell(UIView *view) {
    NSInteger guard = 0;
    UIView *cursor = view.superview;
    while (cursor && guard++ < kFeedAdHostDepth) {
        if ([cursor respondsToSelector:@selector(contentView)]) {
            UIView *contentView = [(id)cursor contentView];
            if (contentView) return YES;
        }
        cursor = cursor.superview;
    }
    return NO;
}

#pragma mark - 钩子

static void FLEXingFeedAdDidMoveToSuperview(id self, SEL _cmd) {
    // 无论开关状态如何都必须转发原实现：钩子已进方法表，漏掉这一步会让视图的
    // 布局回调整段消失（列表直接不刷新）。
    FLEXingFeedAdHookRecord *record = FLEXingFeedAdRecordForClass([self class]);
    if (!record) return;
    if (record.originalIMP) {
        ((void (*)(id, SEL))record.originalIMP)(self, _cmd);
    }
    if (!gFeedAdEnabled) return;

    if (![self isKindOfClass:[UIView class]]) return;
    UIView *view = (UIView *)self;
    if (view.hidden || view.alpha <= 0.01) return;
    if (!FLEXingFeedAdViewSitsInCell(view)) return;

    [FLEXingViewEngine markHiddenByRule:view];
    view.hidden = YES;
    [FLEXingAdDiagnostics noteClassOnce:FLEXingAdDiagnosticsKindViewHidden
                              className:NSStringFromClass([self class])
                                  extra:@{ @"frame": NSStringFromCGRect(view.frame),
                                           @"cell": NSStringFromClass(view.superview.class) ?: @"" }];
    // 藏掉之后立刻把这一行登记成空白行，让行高在下一帧就收掉。
    // 钩子是在 App 的布局回调里跑的，延到下一个 runloop 再登记，避免在布局中改布局。
    dispatch_async(dispatch_get_main_queue(), ^{
        [[FLEXingPlaceholderHealer sharedHealer] noteHiddenContentInCellContainingView:view];
    });

    NSString *name = NSStringFromClass([self class]);
    [gFeedAdLock lock];
    gFeedAdHitCount++;
    if (gFeedAdHitLog.count >= 12) [gFeedAdHitLog removeObjectAtIndex:0];
    [gFeedAdHitLog addObject:name ?: @""];
    [gFeedAdLock unlock];
}

#pragma mark - 补扫已存在的视图树

/// 钩子装好之前就已经挂在 cell 里的广告视图，不会再触发 didMoveToSuperview，
/// 必须在安装完成时补扫一次；启动早期的信息流广告就落在这个窗口里。
static void FLEXingFeedAdSweepExistingView(UIView *view, NSInteger depth, NSInteger *visited) {
    if (!view || depth > 40 || *visited >= 4000) return;
    (*visited)++;

    if (!view.hidden && view.alpha > 0.01) {
        const char *rawName = class_getName([view class]);
        NSString *name = rawName ? [NSString stringWithUTF8String:rawName] : @"";
        BOOL coarse = name.length > 0 &&
            (FLEXingFeedAdNameHasAdBoundary(rawName) ||
             FLEXingFeedAdNameContains(rawName, "banner") ||
             FLEXingFeedAdNameContains(rawName, "splash") ||
             FLEXingFeedAdNameContains(rawName, "interstitial"));
        if (coarse && FLEXingFeedAdClassLooksLikeAd([view class]) &&
            !FLEXingFeedAdClassIsCellLike([view class]) &&
            FLEXingFeedAdViewSitsInCell(view)) {
            [FLEXingViewEngine markHiddenByRule:view];
            view.hidden = YES;
            [[FLEXingPlaceholderHealer sharedHealer] noteHiddenContentInCellContainingView:view];
            [gFeedAdLock lock];
            gFeedAdHitCount++;
            if (gFeedAdHitLog.count >= 12) [gFeedAdHitLog removeObjectAtIndex:0];
            [gFeedAdHitLog addObject:name];
            [gFeedAdLock unlock];
        }
    }
    for (UIView *subview in view.subviews) {
        FLEXingFeedAdSweepExistingView(subview, depth + 1, visited);
    }
}

static void FLEXingFeedAdSweepAllWindows(void) {
    if (!gFeedAdEnabled) return;
    NSInteger visited = 0;
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        FLEXingFeedAdSweepExistingView(window, 0, &visited);
        if (visited >= 4000) break;
    }
}

#pragma mark - 安装

/// 在后台队列上挑类，主线程装钩子。
static NSArray<NSString *> *FLEXingFeedAdCollectClassNames(void) {
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return @[];
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (!classes) return @[];
    count = objc_getClassList(classes, count);

    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (int i = 0; i < count; i++) {
        Class cls = classes[i];
        const char *rawName = class_getName(cls);
        if (!rawName) continue;
        // 粗筛：省掉 7 万次 NSString 分词。
        BOOL coarse = FLEXingFeedAdNameHasAdBoundary(rawName) ||
            FLEXingFeedAdNameContains(rawName, "banner") ||
            FLEXingFeedAdNameContains(rawName, "splash") ||
            FLEXingFeedAdNameContains(rawName, "interstitial") ||
            FLEXingFeedAdNameContains(rawName, "sponsor") ||
            FLEXingFeedAdNameContains(rawName, "pangle") ||
            FLEXingFeedAdNameContains(rawName, "csj") ||
            FLEXingFeedAdNameContains(rawName, "gdt");
        if (!coarse) continue;

        NSString *name = [NSString stringWithUTF8String:rawName];
        // 系统类不碰：UIView 自己的 didMoveToSuperview 是所有 App 的布局热路径。
        if ([name hasPrefix:@"UI"] || [name hasPrefix:@"_UI"] ||
            [name hasPrefix:@"NS"] || [name hasPrefix:@"__"]) continue;
        if (!FLEXingFeedAdClassIsViewSubclass(cls)) continue;
        if (FLEXingFeedAdClassIsCellLike(cls)) continue;
        // 用户点过「这不是广告」的类，即使名字像也不接管。
        if (FLEXingAdMemoryIsRejectedClass(gFeedAdBundleID, name)) continue;
        if (!FLEXingFeedAdClassLooksLikeAd(cls)) continue;
        // 只装「广告类族根」：父类也带广告语义时跳过。
        // 父子两级都装钩子会出事 —— 子类实例先走子类钩子，其原实现里调
        // [super didMoveToSuperview] 又进入父类钩子，而钩子按 [self class] 找记录
        // 依然命中子类，于是再次调用子类原实现 → 无限递归、直接爆栈。
        Class parent = class_getSuperclass(cls);
        if (parent && FLEXingFeedAdClassLooksLikeAd(parent)) continue;
        [result addObject:name];
        if ((NSInteger)result.count >= kFeedAdMaxClasses) break;
    }

    // 记忆补全：名字不带 ad token、但同族以前被确认过的视图类。
    // 这是「换样式就漏」的正解 —— 新样式的类名往往只是换了后缀（Video / Atlas / Web），
    // 靠族根记忆命中，不必等下一次人工分析。
    if (gFeedAdBundleID.length > 0) {
        for (NSString *name in FLEXingAdMemoryConfirmedClasses(gFeedAdBundleID)) {
            if ((NSInteger)result.count >= kFeedAdMaxClasses) break;
            if ([result containsObject:name]) continue;
            Class cls = NSClassFromString(name);
            if (!cls) continue;
            if (!FLEXingFeedAdClassIsViewSubclass(cls)) continue;
            if (FLEXingFeedAdClassIsCellLike(cls)) continue;
            if (FLEXingAdMemoryIsRejectedClass(gFeedAdBundleID, name)) continue;
            Class parent = class_getSuperclass(cls);
            if (parent &&
                (FLEXingFeedAdClassLooksLikeAd(parent) ||
                 FLEXingAdMemoryIsKnownAdClass(gFeedAdBundleID, NSStringFromClass(parent)))) {
                continue;
            }
            [result addObject:name];
        }
    }
    free(classes);
    return result;
}

#pragma mark - 公开接口

@implementation FLEXingFeedAdHider

+ (instancetype)sharedHider {
    static FLEXingFeedAdHider *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [FLEXingFeedAdHider new];
    });
    return instance;
}

- (BOOL)_installHookForClassName:(NSString *)className {
    Class cls = NSClassFromString(className);
    if (!cls) return NO;
    if (gFeedAdRecords[className]) return YES;

    FLEXingFeedAdHookRecord *record = [FLEXingFeedAdHookRecord new];
    record.cls = cls;
    record.className = className;

    Method ownMethod = NULL;
    unsigned int methodCount = 0;
    Method *methods = class_copyMethodList(cls, &methodCount);
    for (unsigned int i = 0; i < methodCount; i++) {
        if (method_getName(methods[i]) == @selector(didMoveToSuperview)) {
            ownMethod = methods[i];
            break;
        }
    }
    free(methods);

    if (ownMethod) {
        record.originalIMP = method_setImplementation(
            ownMethod, (IMP)FLEXingFeedAdDidMoveToSuperview);
        record.addedMethod = NO;
    } else {
        Class superclass = class_getSuperclass(cls);
        IMP superIMP = superclass
            ? class_getMethodImplementation(superclass, @selector(didMoveToSuperview))
            : NULL;
        if (!superIMP) return NO;
        record.originalIMP = superIMP;
        record.addedMethod = YES;
        if (!class_addMethod(cls, @selector(didMoveToSuperview),
                             (IMP)FLEXingFeedAdDidMoveToSuperview, "v@:")) {
            return NO;
        }
    }
    gFeedAdRecords[className] = record;
    return YES;
}

- (void)startForBundle:(NSString *)bundleIdentifier {
    dispatch_once(&gFeedAdOnce, ^{
        gFeedAdRecords = [NSMutableDictionary dictionary];
        gFeedAdLock = [NSLock new];
        gFeedAdHitLog = [NSMutableArray array];
        gFeedAdScanQueue = dispatch_queue_create(
            "com.flexpatch.feedad.scan", DISPATCH_QUEUE_SERIAL);
    });

    // 记忆按 App 存，重复启动时也要更新（用户可能先开别的 App 再切回来）。
    gFeedAdBundleID = [bundleIdentifier copy];

    // ─── 1.7.30：本模块依赖占位自愈（F6）回收行高，两者必须同生共死 ─────────
    // 这里只负责把「cell 里的广告视图」hidden，被藏出来的那块高度没人收 —
    // 行高回收完全交给 F6。而 F6 自己要求「确实有启用规则」才启动（零规则时
    // 被判成空白的行是 App 自己的骨架屏，收掉会打乱分页记账）。
    // 于是出现了一个更隐蔽的同款问题：零规则 App 里本模块照旧启动、藏掉广告，
    // F6 却没跑 → 留下一个永久空白洞（且视口高度变了，宿主的懒加载阈值照样错位）。
    // 所以闸门与 F6 完全对齐：没有启用规则就不接管任何类。
    NSString *gateBundle = bundleIdentifier ?: @"";
    if (![[FLEXingRuleStore sharedStore] hasEnabledRulesForBundle:gateBundle]) {
        NSLog(@"[FlexPatch] 信息流广告兜底隐藏：%@ 没有启用规则，不接管（行高无人回收会留空白洞）",
              gateBundle);
        // 已经装过（运行中把规则删空）时必须真停：光「拒绝启动」不会撤掉已装的
        // 类级钩子，广告照样被 hidden，而 F6 已经停了。
        [self stop];
        return;
    }

    @synchronized (self) {
        gFeedAdEnabled = YES;
        if (gFeedAdInstalled) return;
        gFeedAdInstalled = YES;
    }

    NSString *bundleID = bundleIdentifier ?: @"";
    dispatch_async(gFeedAdScanQueue, ^{
        NSArray<NSString *> *names = FLEXingFeedAdCollectClassNames();
        dispatch_async(dispatch_get_main_queue(), ^{
            NSInteger installed = 0;
            for (NSString *name in names) {
                if ([self _installHookForClassName:name]) installed++;
            }
            NSLog(@"[FlexPatch] 信息流广告兜底隐藏：%@ 接管 %ld/%lu 个广告视图类",
                  bundleID, (long)installed, (unsigned long)names.count);
            // 首屏 + 信息流刚加载完的广告：补扫三次，之后不再打扰（零常驻开销）。
            FLEXingFeedAdSweepAllWindows();
            for (NSNumber *delay in @[@1.0, @3.0, @6.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    FLEXingFeedAdSweepAllWindows();
                });
            }
        });
    });
}

- (void)stop {
    NSDictionary<NSString *, FLEXingFeedAdHookRecord *> *snapshot = nil;
    @synchronized (self) {
        gFeedAdEnabled = NO;
        if (!gFeedAdInstalled) return;
        gFeedAdInstalled = NO;
        // 刻意不清空 gFeedAdRecords：钩子函数要靠这张表找回原实现。
        // 表一清空，class_addMethod 装上的钩子就会「什么都不做」，
        // 该类的 didMoveToSuperview 等于被抹掉，列表布局会直接坏掉。
        snapshot = [gFeedAdRecords copy];
    }
    for (FLEXingFeedAdHookRecord *record in snapshot.allValues) {
        Class cls = record.cls;
        if (!cls || record.addedMethod) continue;   // addMethod 装上的无法撤除
        Method method = class_getInstanceMethod(cls, @selector(didMoveToSuperview));
        if (method && record.originalIMP) {
            method_setImplementation(method, record.originalIMP);
        }
    }
}

- (NSDictionary<NSString *, id> *)diagnostics {
    [gFeedAdLock lock];
    NSArray<NSString *> *hits = [gFeedAdHitLog copy];
    NSUInteger count = gFeedAdHitCount;
    [gFeedAdLock unlock];

    NSMutableArray<NSString *> *classNames = [NSMutableArray array];
    for (FLEXingFeedAdHookRecord *record in gFeedAdRecords.allValues) {
        if (record.className.length > 0) [classNames addObject:record.className];
    }
    return @{
        @"installed": @(gFeedAdInstalled),
        @"enabled": @(gFeedAdEnabled),
        @"classCount": @(classNames.count),
        @"classes": classNames,
        @"hitCount": @(count),
        @"recentHits": hits ?: @[],
    };
}

@end
