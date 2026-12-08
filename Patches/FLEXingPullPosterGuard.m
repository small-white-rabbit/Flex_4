//
//  FLEXingPullPosterGuard.m
//  FlexPatch — 下拉海报广告（「二楼」/ 刷新广告）拦截
//
//  设计取舍：
//   * 只认「类名像海报广告」的视图控制器，不做泛化的「拦住所有广告页」：
//     泛化拦截会波及启动广告、激励视频等已经由规则 / 备用跳过处理的链路，
//     一旦拦错，用户看到的是「点了没反应」，比看到广告更糟。
//   * 两层拦截：类级方法（最准时）+ present 兜底（最稳），任何一层命中都够。
//     类级要求类已经加载，所以带 1 秒 × 20 次的重试；present 兜底在启动时就装好，
//     不受类加载时序影响，也不依赖 App 走哪个入口。
//   * 拦截后调用 VC 的 closeClosure：App 用它复位下拉头 / 刷新态。不调用的话，
//     广告被拦掉但状态机以为「广告正在展示」，刷新可能一直转圈。
//   * 摇一摇跳转是广告 VC 内部的互动（HCADShakeMotionPlugin + shakeJumpTipView），
//     广告不展示时它根本不会启动；仍然把 autoJumpAction / jumpTipAction 一并禁掉，
//     防止 App 换了新入口直接 present 同一个 VC 时又活过来。
//

#import "FLEXingPullPosterGuard.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>
#import <ctype.h>
#import "FLEXingAppConfig.h"

#pragma mark - 类名判定

/// 1.7.32（审查 F2-14）：present 兜底钩子装在 UIViewController 上，每次 present 都要判一次。
/// 原来用 NSStringFromClass + lowercaseString + containsString，每周期分配两个临时 NSString。
/// 类名是纯 ASCII，直接拿 class_getName 的 C 字符串做大小写不敏感子串匹配，零分配。
static BOOL FLEXingPPCStrContainsCI(const char *hay, const char *needle) {
    if (!hay || !needle) return NO;
    size_t nlen = strlen(needle);
    if (nlen == 0) return YES;
    for (const char *p = hay; *p; p++) {
        const char *h = p, *n = needle;
        while (*h && *n && tolower((unsigned char)*h) == tolower((unsigned char)*n)) { h++; n++; }
        if (!*n) return YES;
    }
    return NO;
}

/// 海报广告 VC 的类名特征（小写子串，容忍模块前缀与版本后缀）：
///   HCADManager.HCPullPosterADV2ViewController   ← 虎扑推荐页「下拉二楼」
///   HCADManager.HCSDKPosterADViewController      ← 同族 SDK 版本
static BOOL FLEXingPPClassNameLooksLikePosterAd(const char *className) {
    if (!className || className[0] == '\0') return NO;
    if (FLEXingPPCStrContainsCI(className, "pullposterad")) return YES;
    if (FLEXingPPCStrContainsCI(className, "posteradviewcontroller")) return YES;
    return NO;
}

static BOOL FLEXingPPClassChainLooksLikePosterAd(Class cls) {
    NSInteger guard = 0;
    while (cls && guard++ < 4) {   // 兼容 KVO / 运行时动态子类
        if (FLEXingPPClassNameLooksLikePosterAd(class_getName(cls))) return YES;
        cls = class_getSuperclass(cls);
    }
    return NO;
}

#pragma mark - 钩子记录

@interface FLEXingPPHookRecord : NSObject
@property (nonatomic, assign) Class cls;
@property (nonatomic, assign) SEL sel;
@property (nonatomic, assign) IMP original;
@property (nonatomic, assign) BOOL added;   // YES = 本模块 class_addMethod 加的
@end

@implementation FLEXingPPHookRecord
@end

static NSMutableArray<FLEXingPPHookRecord *> *gPPRecords;
static IMP gPPPresentOriginal = NULL;

static Method FLEXingPPOwnMethod(Class cls, SEL selector) {
    if (!cls) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) {
            found = methods[i];
            break;
        }
    }
    free(methods);
    return found;
}

/// 装一个「空实现」钩子（幂等）。返回是否装到了东西。
static BOOL FLEXingPPInstallNoop(Class cls, SEL selector, IMP hook) {
    if (!cls || !selector || !hook) return NO;
    if (!gPPRecords) gPPRecords = [NSMutableArray array];
    for (FLEXingPPHookRecord *record in gPPRecords) {
        if (record.cls == cls && record.sel == selector) return NO;   // 已装过
    }

    FLEXingPPHookRecord *record = [FLEXingPPHookRecord new];
    record.cls = cls;
    record.sel = selector;

    Method own = FLEXingPPOwnMethod(cls, selector);
    if (own) {
        IMP original = method_setImplementation(own, hook);
        if (!original) return NO;
        record.original = original;
        record.added = NO;
        [gPPRecords addObject:record];
        return YES;
    }

    Method inherited = class_getInstanceMethod(cls, selector);
    if (!inherited) return NO;   // 类里根本没有这个方法，不强加
    const char *typeEncoding = method_getTypeEncoding(inherited);
    IMP superIMP = method_getImplementation(inherited);
    if (!typeEncoding || !superIMP) return NO;
    if (!class_addMethod(cls, selector, hook, typeEncoding)) return NO;
    record.original = superIMP;
    record.added = YES;
    [gPPRecords addObject:record];
    return YES;
}

#pragma mark - 私有接口

@interface FLEXingPullPosterGuard ()
@property (nonatomic, copy)   NSString *bundleIdentifier;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, strong) NSTimer *resolveTimer;
@property (nonatomic, assign) NSUInteger resolveAttempts;
@property (nonatomic, assign) NSUInteger suppressedCount;
@property (nonatomic, copy)   NSString *lastSuppressedClass;
@property (nonatomic, copy)   NSString *lastChannel;
@property (nonatomic, strong) NSMutableSet<NSString *> *hookedClassNames;

- (BOOL)shouldSuppressViewController:(UIViewController *)viewController;
- (void)noteSuppressed:(id)object channel:(NSString *)channel;
- (void)notifyAdClosedForObject:(id)object;
- (void)installPresentGuard;
- (NSUInteger)resolveOnce;
- (void)startResolveRetry;
- (void)_resolveTick:(NSTimer *)timer;
- (void)revertAllHooks;
- (void)_stopOnMain;
@end

#pragma mark - 钩子实现

static void FLEXingPPShowFromView(id self, SEL _cmd, id sourceView) {
    FLEXingPullPosterGuard *guard = [FLEXingPullPosterGuard sharedGuard];
    // 不调用原实现：广告 VC 的展示、埋点、互动计时器全部由它自己启动，跳过即消失。
    [guard noteSuppressed:self channel:@"showFromViewWithSourceView:"];
    [guard notifyAdClosedForObject:self];
}

static void FLEXingPPAutoJump(id self, SEL _cmd) {
    [[FLEXingPullPosterGuard sharedGuard] noteSuppressed:self channel:@"autoJumpAction"];
}

static void FLEXingPPJumpTip(id self, SEL _cmd, id mode, id sldType) {
    [[FLEXingPullPosterGuard sharedGuard] noteSuppressed:self channel:@"jumpTipAction（摇一摇/点击跳转）"];
}

static void FLEXingPPPresentViewController(id self, SEL _cmd, UIViewController *viewController,
                                           BOOL animated, void (^completion)(void)) {
    FLEXingPullPosterGuard *guard = [FLEXingPullPosterGuard sharedGuard];
    if ([guard shouldSuppressViewController:viewController]) {
        [guard noteSuppressed:viewController channel:@"presentViewController"];
        // 调用方可能在 completion 里收尾（恢复刷新态）；不调用会让页面停在「正在打开广告」。
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion();
            });
        }
        return;
    }
    // 先把 orig 读到局部变量再调用：还原与钩子同在主线程，这里只是防御性兜底，
    // 绝不在调用点解引用可能已置空的全局 IMP。
    IMP original = gPPPresentOriginal;
    if (!original) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(); });
        }
        return;
    }
    ((void (*)(id, SEL, id, BOOL, id))original)(self, _cmd, viewController,
                                                animated, completion);
}

#pragma mark - 实现

@implementation FLEXingPullPosterGuard

+ (void)initialize {
    if (self != [FLEXingPullPosterGuard class]) return;
    gPPRecords = [NSMutableArray array];
}

+ (instancetype)sharedGuard {
    static FLEXingPullPosterGuard *guard;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        guard = [FLEXingPullPosterGuard new];
    });
    return guard;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _hookedClassNames = [NSMutableSet set];
    }
    return self;
}

#pragma mark 启动 / 停止

- (void)startForBundle:(NSString *)bundleIdentifier {
    NSString *bundle = [bundleIdentifier copy] ?: @"";
    @synchronized (self) {
        self.bundleIdentifier = bundle;
        self.enabled = FLEXingIsBundleAdmittedForPatches(bundle);
        if (self.started) return;
        self.started = YES;
    }
    if (!self.enabled) {
        NSLog(@"[FlexPatch] 下拉海报广告拦截：%@ 未启用补丁规则，跳过", bundle);
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self installPresentGuard];
        [self startResolveRetry];
    });
}

- (void)stop {
    // started 先同步翻回去：调用方（热重载）常在同一线程上紧接着 startForBundle，
    // 否则那次 start 会被「already started」吞掉。
    @synchronized (self) {
        self.started = NO;
    }
    // 1.7.31：停机只能在主线程 —— resolveTimer 挂在主 RunLoop 上，gPPRecords /
    // gPPPresentOriginal 与 present 钩子、resolveOnce 全在主线程读写。以前热重载在
    // 后台队列上清表、置 NULL，与主线程的 addObject: / 解引用并发。
    // 串行队列 → 主队列 FIFO：随后同线程发起的 start 排在本块之后，顺序不乱。
    if ([NSThread isMainThread]) {
        [self _stopOnMain];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ [self _stopOnMain]; });
    }
}

- (void)_stopOnMain {
    [self.resolveTimer invalidate];
    self.resolveTimer = nil;
    self.resolveAttempts = 0;
    [self revertAllHooks];
}

#pragma mark 安装

- (void)installPresentGuard {
    if (gPPPresentOriginal) return;
    Method method = class_getInstanceMethod([UIViewController class],
                                            @selector(presentViewController:animated:completion:));
    if (!method) return;
    gPPPresentOriginal = method_setImplementation(method, (IMP)FLEXingPPPresentViewController);
    if (gPPPresentOriginal) {
        NSLog(@"[FlexPatch] 下拉海报广告拦截：已装 present 兜底");
    }
}

/// 解析并安装类级钩子，返回本轮新装的类数。
- (NSUInteger)resolveOnce {
    NSArray<NSString *> *names = @[
        @"HCADManager.HCPullPosterADV2ViewController",
        @"HCADManager.HCSDKPosterADViewController",
    ];
    NSUInteger installed = 0;
    for (NSString *name in names) {
        Class cls = NSClassFromString(name);
        if (!cls) continue;

        BOOL any = NO;
        any = FLEXingPPInstallNoop(cls, @selector(showFromViewWithSourceView:),
                                   (IMP)FLEXingPPShowFromView) || any;
        any = FLEXingPPInstallNoop(cls, @selector(autoJumpAction),
                                   (IMP)FLEXingPPAutoJump) || any;
        any = FLEXingPPInstallNoop(cls, @selector(jumpTipActionWithInteractiveMode:sldType:),
                                   (IMP)FLEXingPPJumpTip) || any;
        if (any) {
            installed++;
            [self.hookedClassNames addObject:name];
            NSLog(@"[FlexPatch] 下拉海报广告拦截：已在 %@ 接管展示入口", name);
        }
    }
    return installed;
}

- (void)startResolveRetry {
    if (self.resolveTimer) return;
    [self resolveOnce];   // 类已加载时立刻生效，不等第一次定时器
    self.resolveAttempts = 0;
    NSTimer *timer = [NSTimer timerWithTimeInterval:1.0
                                             target:self
                                           selector:@selector(_resolveTick:)
                                           userInfo:nil
                                            repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.resolveTimer = timer;
}

- (void)_resolveTick:(NSTimer *)timer {
    self.resolveAttempts++;
    [self resolveOnce];
    // 20 秒还没等到类加载，就不再轮询（App 里没有这个广告位）。
    if (self.resolveAttempts >= 20) {
        [timer invalidate];
        if (self.resolveTimer == timer) self.resolveTimer = nil;
    }
}

#pragma mark 判定 / 记录

- (BOOL)shouldSuppressViewController:(UIViewController *)viewController {
    if (!viewController) return NO;
    if (!self.enabled) return NO;
    return FLEXingPPClassChainLooksLikePosterAd([viewController class]);
}

- (void)noteSuppressed:(id)object channel:(NSString *)channel {
    if (!object) return;
    NSString *className = NSStringFromClass([object class]);
    NSUInteger count = 0;
    BOOL verbose = NO;
    @synchronized (self) {
        self.suppressedCount += 1;
        count = self.suppressedCount;
        self.lastSuppressedClass = className;
        self.lastChannel = channel;
        verbose = (count <= 3);   // 只在前几次打调用栈，避免刷屏
    }

    if (!verbose) {
        NSLog(@"[FlexPatch] 下拉海报广告已拦截：%@（第 %lu 次）", channel, (unsigned long)count);
        return;
    }
    NSArray<NSString *> *symbols = [NSThread callStackSymbols];
    NSUInteger limit = MIN(symbols.count, (NSUInteger)9);
    NSString *stack = [[symbols subarrayWithRange:NSMakeRange(0, limit)]
                       componentsJoinedByString:@" <- "];
    NSLog(@"[FlexPatch] 下拉海报广告已拦截：%@ @ %@（第 %lu 次）\n调用栈：%@",
          channel, className, (unsigned long)count, stack);
}

/// 通知 App「广告已关闭」：调用 VC 的 closeClosure，让下拉头 / 刷新态按正常路径复原。
/// 只调一次；不是 block 就放弃（避免把别的东西当 block 调用导致崩溃）。
- (void)notifyAdClosedForObject:(id)object {
    if (!object) return;
    static void *kPPClosureCalledKey = &kPPClosureCalledKey;
    if (objc_getAssociatedObject(object, kPPClosureCalledKey)) return;
    objc_setAssociatedObject(object, kPPClosureCalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    dispatch_async(dispatch_get_main_queue(), ^{
        id closure = nil;
        @try {
            closure = [object valueForKey:@"closeClosure"];
        } @catch (__unused NSException *exception) {
            closure = nil;
        }
        if (!closure) return;
        if (![closure isKindOfClass:NSClassFromString(@"NSBlock")]) {
            NSLog(@"[FlexPatch] 下拉海报广告拦截：closeClosure 不是 block（%@），跳过回调",
                  NSStringFromClass([closure class]));
            return;
        }
        void (^block)(void) = (void (^)(void))closure;
        @try {
            block();
        } @catch (NSException *exception) {
            NSLog(@"[FlexPatch] 下拉海报广告拦截：closeClosure 抛异常：%@", exception.reason);
        }
    });
}

#pragma mark 还原

/// 只在主线程调用（_stopOnMain）：与 installPresentGuard / resolveOnce 串行。
- (void)revertAllHooks {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self revertAllHooks]; });
        return;
    }
    if (gPPPresentOriginal) {
        Method method = class_getInstanceMethod([UIViewController class],
                                                @selector(presentViewController:animated:completion:));
        if (method) method_setImplementation(method, gPPPresentOriginal);
        gPPPresentOriginal = NULL;
    }

    for (FLEXingPPHookRecord *record in gPPRecords) {
        Class cls = record.cls;
        if (!cls || !record.original) continue;
        if (record.added) {
            // 我们自己加的方法：换回父类实现等价于「移除」，不动父类本身。
            Class superclass = class_getSuperclass(cls);
            Method inherited = superclass ? class_getInstanceMethod(superclass, record.sel) : NULL;
            if (inherited) {
                class_replaceMethod(cls, record.sel, method_getImplementation(inherited),
                                    method_getTypeEncoding(inherited));
            }
        } else {
            Method own = FLEXingPPOwnMethod(cls, record.sel);
            if (own) method_setImplementation(own, record.original);
        }
    }
    [gPPRecords removeAllObjects];
    [self.hookedClassNames removeAllObjects];
}

#pragma mark 诊断

- (NSDictionary<NSString *, id> *)diagnostics {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"enabled"] = @(self.enabled);
    info[@"bundle"] = self.bundleIdentifier ?: @"";
    info[@"suppressedCount"] = @(self.suppressedCount);
    info[@"lastSuppressedClass"] = self.lastSuppressedClass ?: @"";
    info[@"lastChannel"] = self.lastChannel ?: @"";
    info[@"hookedClasses"] = [[self.hookedClassNames allObjects] copy];
    info[@"presentGuard"] = @(gPPPresentOriginal != NULL);
    return info;
}

@end
