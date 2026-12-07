//
//  FLEXingShakeJumpGuard.m
//  FlexPatch — 「摇一摇跳转」拦截
//

#import "FLEXingShakeJumpGuard.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <string.h>
#include <strings.h>
#include <stdlib.h>
#import "FLEXingAppConfig.h"

#pragma mark - 类名白名单

/// 广告专属的摇一摇 / 传感器类（小写子串匹配，容忍模块前缀与版本后缀）。
///
/// 只收「名字一看就是广告 SDK」的类：
///   HCADManager.HCADShakeMotionPlugin / HCADVerFullScreenShakeMotionPlugin  ← 虎扑自研广告模块
///   HCADManager.HCADShakeJumpTipView / HCVerFullScreenShakeJumpTipView      ← 摇一摇提示气泡
///   HCInterstitialShakeView / HCNativeShakeView                             ← 插屏 / 信息流广告的摇一摇视图
///   CSJShakeTriggerManager / UgenShakeTriggerManager                        ← 穿山甲
///   CSJAccelerometerMotionManager / CSJSplashShakeComponentView             ← 穿山甲启动图
///   GDTShakeManager / GDTDeviceSensor / GDTMotionController                 ← 广点通
///   NASplashMotionManager / NAWebMotionManager                              ← 其它聚合 SDK
///
/// 刻意不收：HCMotionDetector、HCShakeView、HCMotionParam、CSJMotionManager 之外的通用
/// 传感器类 —— 这些可能被 App 自己的「摇一摇」功能（签到、反馈）复用，拦了会误伤。
static const char * const kFLEXingSJClassPatterns[] = {
    "shakemotionplugin",          // HCADShakeMotionPlugin / HCADVerFullScreenShakeMotionPlugin
    "shakejumptip",               // HCADShakeJumpTipView / HCVerFullScreenShakeJumpTipView
    "interstitialshakeview",      // HCInterstitialShakeView
    "nativeshakeview",            // HCNativeShakeView
    "shaketriggermanager",        // CSJShakeTriggerManager / UgenShakeTriggerManager
    "accelerometermotionmanager", // CSJAccelerometerMotionManager
    "shakecomponentview",         // CSJSplashShakeComponentView
    "dynamicshakedecorator",      // CSJDynamicShakeDecorator / CSJDynamicInteractionShake2_3Decorator
    "gdtshakemanager",            // GDTShakeManager
    "gdtdevicesensor",            // GDTDeviceSensor / GDTDeviceSensorOpt
    "gdtmotioncontroller",        // GDTMotionController
    "nasplashmotionmanager",      // NASplashMotionManager
    "nawebmotionmanager",         // NAWebMotionManager
};
static const size_t kFLEXingSJClassPatternCount =
    sizeof(kFLEXingSJClassPatterns) / sizeof(kFLEXingSJClassPatterns[0]);

/// 大小写不敏感的子串查找，纯 C 实现。
/// 原来对每个类做 NSStringFromClass + lowercaseString + 13 次 containsString ——
/// 虎扑这种几万个类的进程，一轮全表扫描就是几十万次 NSString 分配，
/// 放在主线程上每秒一次会直接拖出可见卡顿。
static BOOL FLEXingSJContainsCI(const char *haystack, const char *needle) {
    if (!haystack || !needle || needle[0] == '\0') return NO;
    size_t length = strlen(needle);
    for (const char *cursor = haystack; *cursor; cursor++) {
        if (strncasecmp(cursor, needle, length) == 0) return YES;
    }
    return NO;
}

static BOOL FLEXingSJClassNameIsTarget(const char *className) {
    if (!className || className[0] == '\0') return NO;
    for (size_t i = 0; i < kFLEXingSJClassPatternCount; i++) {
        if (FLEXingSJContainsCI(className, kFLEXingSJClassPatterns[i])) return YES;
    }
    return NO;
}

#pragma mark - 方法名过滤

/// 这些前缀一律不碰：属性存取器、生命周期、内存管理、内省。
/// 换掉 setter 最危险 —— SDK 内部还会读回自己的状态，一旦读不到就会走异常分支。
static NSArray<NSString *> *FLEXingSJSkippedPrefixes(void) {
    static NSArray<NSString *> *prefixes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        prefixes = @[
            @"set", @"get", @"is", @"has", @"can", @"should", @"willChange", @"didChange",
            @"init", @"alloc", @"new", @"copy", @"mutableCopy", @"dealloc", @"release",
            @"retain", @"autorelease", @"description", @"debugDescription", @"forward",
            @"responds", @"perform", @"value", @"addObserver", @"removeObserver",
            @".cxx", @"_",
        ];
    });
    return prefixes;
}

/// 「启动 / 注册 / 触发」这类动词：命中就当摇一摇的启动入口。
/// 只认「选择器名里明确带摇动 / 传感器词根」的方法。
///
/// 1.7.8 曾把 start / begin / setup / prepare / install / attach / schedule /
/// launch / open / play / run / enable / activate / register / resume / continue
/// 这些**通用动词**全部清空。对广告 SDK 的摇一摇类来说，`setup` / `install` /
/// `attach` / `open` 往往同时是广告视图生命周期的骨架方法：把它们换成空实现，
/// SDK 的状态机会错乱 —— 视图建不起来、或认为「广告未就绪」而重新请求，
/// 表现为「原本能屏蔽的信息流广告又冒出来」+ 反复重建导致的页面卡顿。
/// 现在反过来收窄：只有名字里含 shake / motion / sensor / acceler / gyro 的
/// 无返回值方法才动，属性存取器与生命周期方法一律放过。
static BOOL FLEXingSJSelectorIsActivator(NSString *selector) {
    if (selector.length == 0) return NO;
    NSString *lower = [selector lowercaseString];
    for (NSString *skip in FLEXingSJSkippedPrefixes()) {
        if ([lower hasPrefix:skip]) return NO;
    }
    static NSArray<NSString *> *roots;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        roots = @[@"shake", @"motion", @"sensor", @"acceler", @"gyro"];
    });
    for (NSString *root in roots) {
        if ([lower containsString:root]) return YES;
    }
    return NO;
}

#pragma mark - 钩子记录

@interface FLEXingSJHookRecord : NSObject
@property (nonatomic, assign) Class cls;
@property (nonatomic, assign) SEL sel;
@property (nonatomic, assign) IMP original;
@end

@implementation FLEXingSJHookRecord
@end

static NSMutableArray<FLEXingSJHookRecord *> *gSJRecords;
static NSUInteger gSJSuppressedCount = 0;

static Method FLEXingSJOwnMethod(Class cls, SEL selector) {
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

/// 空实现：签名是 (id, SEL)，只用于返回 void 的方法。
/// arm64 下多余参数由调用方压栈、被调方忽略即可，不改返回值语义（void 无返回值）。
static void FLEXingSJNoopIMP(id self, SEL _cmd) {
    NSUInteger count = 0;
    @synchronized ([FLEXingShakeJumpGuard class]) {
        gSJSuppressedCount += 1;
        count = gSJSuppressedCount;
    }
    if (count <= 5) {
        NSLog(@"[FlexPatch] 摇一摇拦截：已拦下 %@ - %@（第 %lu 次）",
              NSStringFromClass([self class]), NSStringFromSelector(_cmd), (unsigned long)count);
    }
}

#pragma mark - 实现

@interface FLEXingShakeJumpGuard ()
@property (nonatomic, copy)   NSString *bundleIdentifier;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, strong) NSTimer *resolveTimer;
@property (nonatomic, assign) NSUInteger resolveAttempts;
@property (nonatomic, strong) NSMutableSet<NSString *> *hookedClassNames;

- (NSUInteger)resolveOnce;
- (NSUInteger)_installNoopHooksForClass:(Class)cls;
- (void)startResolveRetry;
- (void)_scheduleScan;
- (void)_resolveTick:(NSTimer *)timer;
- (void)revertAllHooks;
@end

@implementation FLEXingShakeJumpGuard

+ (void)initialize {
    if (self != [FLEXingShakeJumpGuard class]) return;
    gSJRecords = [NSMutableArray array];
}

+ (instancetype)sharedGuard {
    static FLEXingShakeJumpGuard *guard;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        guard = [FLEXingShakeJumpGuard new];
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
    BOOL listed = FLEXingIsShakeGuardAppListed(bundle);
    @synchronized (self) {
        self.bundleIdentifier = bundle;
        // 双重门禁：全局/单 App 开关 + 「适用 App 名单」。
        // 名单之外一律不动手 —— 带摇一摇广告的 App 很少，少装一套 hook 就少一处风险。
        self.enabled = listed && FLEXingIsShakeJumpGuardEnabledForBundle(bundle);
        if (self.started) return;
        self.started = YES;
    }
    if (!self.enabled) {
        NSLog(@"[FlexPatch] 摇一摇拦截：%@ 未启用（%@），跳过", bundle,
              listed ? @"开关关闭" : @"不在适用 App 名单内");
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self startResolveRetry];
    });
}

- (void)stop {
    // NSTimer 必须在它被调度的线程（主线程）上 invalidate，否则计时器不会停。
    NSTimer *timer = self.resolveTimer;
    self.resolveTimer = nil;
    if (timer) {
        if ([NSThread isMainThread]) {
            [timer invalidate];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{ [timer invalidate]; });
        }
    }
    [self revertAllHooks];
    @synchronized (self) {
        self.started = NO;
        self.enabled = NO;
    }
}

#pragma mark 解析 / 安装

/// 这一轮里对所有已加载类做一次白名单筛查并装 hook。
/// 调用方保证在专用串行队列上执行（见 _scheduleScan），内部再持 self 锁，
/// 与主线程的 revertAllHooks / diagnostics 互斥。
- (NSUInteger)resolveOnce {
    if (!self.enabled) return 0;

    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return 0;
    Class *classes = (Class *)malloc(sizeof(Class) * (NSUInteger)count);
    if (!classes) return 0;
    count = objc_getClassList(classes, count);

    NSUInteger installedClasses = 0;
    for (int i = 0; i < count; i++) {
        Class cls = classes[i];
        if (!cls) continue;
        // 先做纯 C 匹配，只有命中白名单的极少数类才付出 NSString 的代价。
        const char *name = class_getName(cls);
        if (!FLEXingSJClassNameIsTarget(name)) continue;

        NSString *className = [NSString stringWithUTF8String:name];
        if (className.length == 0) continue;
        if ([self.hookedClassNames containsObject:className]) continue;

        NSUInteger installed = [self _installNoopHooksForClass:cls];
        if (installed > 0) {
            installedClasses += 1;
            [self.hookedClassNames addObject:className];
            NSLog(@"[FlexPatch] 摇一摇拦截：已在 %@ 接管 %lu 个启动方法",
                  className, (unsigned long)installed);
        }
    }
    free(classes);
    return installedClasses;
}

- (NSUInteger)_installNoopHooksForClass:(Class)cls {
    unsigned int methodCount = 0;
    Method *methods = class_copyMethodList(cls, &methodCount);   // 只取本类自己的方法
    if (!methods) return 0;

    NSUInteger installed = 0;
    for (unsigned int i = 0; i < methodCount; i++) {
        Method method = methods[i];
        SEL selector = method_getName(method);
        if (!selector) continue;

        const char *typeEncoding = method_getTypeEncoding(method);
        // 只换返回 void 的方法：非 void 换成空实现会让调用方拿到垃圾返回值。
        if (!typeEncoding || typeEncoding[0] != 'v') continue;

        NSString *selectorName = NSStringFromSelector(selector);
        if (!FLEXingSJSelectorIsActivator(selectorName)) continue;

        BOOL already = NO;
        for (FLEXingSJHookRecord *record in gSJRecords) {
            if (record.cls == cls && record.sel == selector) { already = YES; break; }
        }
        if (already) continue;

        IMP original = method_setImplementation(method, (IMP)FLEXingSJNoopIMP);
        if (!original) continue;

        FLEXingSJHookRecord *record = [FLEXingSJHookRecord new];
        record.cls = cls;
        record.sel = selector;
        record.original = original;
        [gSJRecords addObject:record];
        installed += 1;
    }
    free(methods);
    return installed;
}

- (void)startResolveRetry {
    if (self.resolveTimer) return;
    self.resolveAttempts = 0;
    [self _scheduleScan];   // 类已加载时立刻生效，不等第一次定时器（后台执行）
    NSTimer *timer = [NSTimer timerWithTimeInterval:1.5
                                             target:self
                                           selector:@selector(_resolveTick:)
                                           userInfo:nil
                                            repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.resolveTimer = timer;
}

- (void)_resolveTick:(NSTimer *)timer {
    self.resolveAttempts++;
    [self _scheduleScan];
    // 15 秒还没等到：广告 SDK 这个 App 里没启用，收工。
    if (self.resolveAttempts >= 10) {
        [timer invalidate];
        if (self.resolveTimer == timer) self.resolveTimer = nil;
    }
}

/// 全表扫描必须离开主线程。
/// objc_getClassList 取的是全进程类表，虎扑这类 App 有几万个类；哪怕匹配已经优化成
/// 纯 C 子串查找，一轮也要遍历整张表。放在主线程的 1s 定时器里跑，会形成
/// 「每秒卡一下、持续 20 秒」的观感 —— 现在改为串行后台队列，主线程零占用。
- (void)_scheduleScan {
    if (!self.enabled) return;
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.flexing.shakeguard.scan", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(queue, ^{
        @synchronized (self) {
            if (!self.enabled) return;
            [self resolveOnce];
        }
    });
}

#pragma mark 还原

- (void)revertAllHooks {
    // 后台扫描也可能正在改这两张表，还原必须与它互斥。
    @synchronized (self) {
        for (FLEXingSJHookRecord *record in gSJRecords) {
            Method own = FLEXingSJOwnMethod(record.cls, record.sel);
            if (own && record.original) method_setImplementation(own, record.original);
        }
        [gSJRecords removeAllObjects];
        [self.hookedClassNames removeAllObjects];
    }
}

#pragma mark 诊断

- (NSArray<NSString *> *)hookedMethodDescriptions {
    NSMutableArray<NSString *> *rows = [NSMutableArray array];
    for (FLEXingSJHookRecord *record in gSJRecords) {
        [rows addObject:[NSString stringWithFormat:@"%@ - %@",
                         NSStringFromClass(record.cls), NSStringFromSelector(record.sel)]];
    }
    return [rows copy];
}

- (NSDictionary<NSString *, id> *)diagnostics {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"enabled"] = @(self.enabled);
    info[@"bundle"] = self.bundleIdentifier ?: @"";
    info[@"suppressedCount"] = @(gSJSuppressedCount);
    @synchronized (self) {
        info[@"hookedClasses"] = [[self.hookedClassNames allObjects] copy] ?: @[];
        info[@"hookedMethods"] = [self hookedMethodDescriptions];
    }
    return info;
}

@end
