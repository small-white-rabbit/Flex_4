//
//  FLEXingCIContextGuard.m
//  FLEXingManager
//
//  ── 崩溃真相（FLEXingManager-2026-12-08-012844.ips，1.7.14）────────────
//  用户在系统分享面板点「更多」后约 180ms 闪退。主线程 EXC_BAD_ACCESS / SIGSEGV，
//  pc=0（跳到空指针），调用链完全在系统代码里：
//
//    MobileIcons  +[CIContext(IconServicesAdditions) _MI_sharedIconCompositorContext]
//      → -[CIContext initWithOptions:]
//      → +[CIContext(Internal) internalContextWithEAGLContext:options:]
//      → CI::GLContext::GLContext(...)       ← 间接调用空指针，直接段错误
//
//  同一份日志里能对上前因（都在闪退前 1ms 内）：
//    IOGPU       Failed to create an IOAccelDevice... IOServiceOpen returned
//                kIOReturn(0xE00002E2)          ← kIOReturnNotPermitted，拿不到 GPU
//    AGXMetalG14 AGX: signpost enablement notifications queue is uninitialized
//    CoreImage   No Metal renderer available.    ← Metal 设备为 nil，退回 EAGL
//    CoreImage   Unable to get macro state for the GLContext: 0x0.
//
//  也就是说：「更多」那一页（_UIActivityUserDefaultsViewController，列出全部分享
//  目标、每条都带 App 图标）第一次触发本进程的 MobileIcons 图标合成器；合成器
//  建 CIContext 时因为本进程拿不到 GPU 而崩在系统自己的构造函数里。这是系统
//  代码里的空指针，@try/@catch 抓不到，只能在它外面绕开。
//
//  ── 修法（两层，都只在「本进程没有 Metal 设备」时才生效）─────────────
//  ① 直接接管 +[CIContext _MI_sharedIconCompositorContext]：换成我们自建的
//     软件渲染 CIContext。这是崩溃的确切入口，换掉它最干净，也不依赖系统是否
//     尊重 kCIContextUseSoftwareRenderer。
//  ② 兜底再 swizzle -[CIContext initWithOptions:]：任何仍走默认路径的
//     CIContext 都补上软件渲染标记，避免再从 EAGL 兜底撞进同一个空指针。
//
//  有 Metal 的进程（普通沙盒 App）两层都不生效，行为完全不变——所以这个补丁
//  只加在管理 App 自己进程里，不进注入 dylib。
//

#import "FLEXingCIContextGuard.h"
#import <CoreImage/CoreImage.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <pthread.h>
#import <CoreFoundation/CoreFoundation.h>
#import "../Shared/FLEXingConfig.h"

static IMP gFLEXingOriginalCIContextInitWithOptions = NULL;
static IMP gFLEXingOriginalSharedIconCompositorContext = NULL;
static CIContext *gFLEXingSoftwareIconCompositor = nil;
static pthread_mutex_t gFLEXingIconCompositorLock = PTHREAD_MUTEX_INITIALIZER;

BOOL FLEXingMetalDeviceUsable(void) {
    // 只探一次：第一次调用会拉起 Metal/AGX 驱动（几十毫秒），之后复用结果。
    static int8_t cached = -1;
    if (cached >= 0) return cached == 1;

    BOOL usable = NO;
    const char *candidates[] = {
        "/System/Library/Frameworks/Metal.framework/Metal",
        "Metal.framework/Metal",
    };
    for (size_t index = 0; index < sizeof(candidates) / sizeof(candidates[0]) && !usable; index++) {
        void *handle = dlopen(candidates[index], RTLD_LAZY);
        if (handle == NULL) continue;
        // MTLCreateSystemDefaultDevice 是 Create 规则（+1），拿到后自己释放。
        CFTypeRef (*createDevice)(void) = (CFTypeRef (*)(void))dlsym(handle, "MTLCreateSystemDefaultDevice");
        if (createDevice == NULL) continue;
        CFTypeRef device = createDevice();
        usable = (device != NULL);
        if (device != NULL) CFRelease(device);
    }
    // 句柄不 dlclose：系统随时可能再用到 Metal，留着更安全。
    cached = usable ? 1 : 0;
    return usable;
}

/// 自建一个纯 CPU 的图标合成上下文。图标合成只需要 createCGImage / 位图合成，
/// 软件渲染器完全够用，省掉 GPU 设备这一整条依赖。
static CIContext *FLEXingSoftwareIconCompositor(void) {
    pthread_mutex_lock(&gFLEXingIconCompositorLock);
    @autoreleasepool {
        if (gFLEXingSoftwareIconCompositor == nil) {
            NSDictionary *options = @{ kCIContextUseSoftwareRenderer: @YES };
            gFLEXingSoftwareIconCompositor = [CIContext contextWithOptions:options];
        }
    }
    CIContext *context = gFLEXingSoftwareIconCompositor;
    pthread_mutex_unlock(&gFLEXingIconCompositorLock);
    return context;
}

/// 第 ① 层：接管 MobileIcons 的共享图标合成器。
static id FLEXingSharedIconCompositorContext(id self, SEL _cmd) {
    CIContext *context = FLEXingSoftwareIconCompositor();
    if (context != nil) {
        static BOOL traced = NO;
        if (!traced) {
            traced = YES;
            FLEXingTraceLaunch(@"ci.iconctx", @"state=software-fallback");
        }
        return context;
    }

    // 软件上下文都建不起来：交回系统实现（此时多半本来就会崩，但至少不是我们
    // 主动改变了行为，日志里也能看出 forwarded=orig）。
    FLEXingTraceLaunch(@"ci.iconctx", @"state=software-nil-forwarded");
    if (gFLEXingOriginalSharedIconCompositorContext != NULL) {
        return ((id (*)(id, SEL))gFLEXingOriginalSharedIconCompositorContext)(self, _cmd);
    }
    return nil;
}

/// 第 ② 层：没有 Metal 时给所有 CIContext 补软件渲染标记。
static id FLEXingCIContextInitWithOptions(id self, SEL _cmd, NSDictionary *options) {
    if (FLEXingMetalDeviceUsable()) {
        return ((id (*)(id, SEL, NSDictionary *))gFLEXingOriginalCIContextInitWithOptions)(self, _cmd, options);
    }

    // 调用方已经指定过软件渲染：直接交回原实现，避免无限递归。
    id existing = options[kCIContextUseSoftwareRenderer];
    if ([existing respondsToSelector:@selector(boolValue)] && [existing boolValue]) {
        return ((id (*)(id, SEL, NSDictionary *))gFLEXingOriginalCIContextInitWithOptions)(self, _cmd, options);
    }

    NSMutableDictionary *patched = options ? [options mutableCopy] : [NSMutableDictionary dictionary];
    patched[kCIContextUseSoftwareRenderer] = @YES;
    id context = ((id (*)(id, SEL, NSDictionary *))gFLEXingOriginalCIContextInitWithOptions)(self, _cmd, patched);

    static BOOL tracedFirstHit = NO;
    if (!tracedFirstHit) {
        tracedFirstHit = YES;
        FLEXingTraceLaunch(@"ci.guard.soft",
                           [NSString stringWithFormat:@"metal=0 forwarded=%@",
                            context ? @"ok" : @"nil"]);
    }
    return context;
}

/// 第 ① 层需要 MobileIcons 已加载（category 的方法才在 CIContext 元类上）。
static BOOL FLEXingInstallSharedIconCompositorGuard(void) {
    static int8_t state = -1;   // -1 未试 / 0 失败 / 1 已装
    if (state >= 0) return state == 1;

    if (!FLEXingMetalDeviceUsable()) {
        // 把 MobileIcons 提前拉起来，否则类方法还不存在，装不上。
        dlopen("/System/Library/PrivateFrameworks/MobileIcons.framework/MobileIcons", RTLD_LAZY);
    }

    SEL selector = NSSelectorFromString(@"_MI_sharedIconCompositorContext");
    Method method = class_getClassMethod(CIContext.class, selector);
    if (method == NULL || method_getImplementation(method) == (IMP)FLEXingSharedIconCompositorContext) {
        state = 0;
        FLEXingTraceLaunch(@"ci.iconctx", method ? @"state=already-installed" : @"state=selector-missing");
        return NO;
    }

    gFLEXingOriginalSharedIconCompositorContext = method_getImplementation(method);
    method_setImplementation(method, (IMP)FLEXingSharedIconCompositorContext);
    state = 1;
    FLEXingTraceLaunch(@"ci.iconctx", @"state=installed");
    return YES;
}

void FLEXingInstallCIContextGuard(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;

    // 先装兜底层，再装接管层：接管层内部建上下文时会走兜底层，顺序反了也没事，
    // 但这样能保证「接管层建上下文」那一刻兜底已经就位。
    Method initWithOptions = class_getInstanceMethod(CIContext.class, @selector(initWithOptions:));
    if (initWithOptions == NULL) {
        FLEXingTraceLaunch(@"ci.guard", @"state=selector-missing");
    } else {
        IMP original = method_getImplementation(initWithOptions);
        if (original != NULL && original != (IMP)FLEXingCIContextInitWithOptions) {
            gFLEXingOriginalCIContextInitWithOptions = original;
            method_setImplementation(initWithOptions, (IMP)FLEXingCIContextInitWithOptions);
            FLEXingTraceLaunch(@"ci.guard", @"state=installed");
        } else {
            FLEXingTraceLaunch(@"ci.guard", @"state=already-installed");
        }
    }

    FLEXingInstallSharedIconCompositorGuard();
}
