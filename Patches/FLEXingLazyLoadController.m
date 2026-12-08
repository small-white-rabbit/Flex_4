//
//  FLEXingLazyLoadController.m
//  FlexPatch
//
//  Tweak.xm 零改动：直接声明 extern 引用 Tweak.xm 里的文件作用域全局变量。
//  当 Tweak.xm 的 %hook UIWindow 触发时，它读取 manager/show/initialized；
//  我们在这里填充这三个变量，让 Tweak.xm 的逻辑自然接管手势响应和 AutoShow。
//

#import "FLEXingLazyLoadController.h"
#import "FLEXingRuleBridge.h"
#import "Shared/FLEXingAppConfig.h"
#import "Shared/FLEXingConfig.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>

#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>

// ─── 引用 Tweak.xm 的全局变量（同一编译单元合并后可见） ──────────────────────
// 注意：这些 extern 声明必须与 Tweak.xm 中的定义类型完全一致
extern BOOL initialized;
extern id   manager;
extern SEL  show;
extern BOOL didAutoShowExplorer;
// 1.7.31：Tweak.xm 里 FLEX 窗口类的 provider（延迟载入后由这里填，钩子才能认出自己的窗口）
extern Class (*FLXWindowClass)(void);
// 1.7.31：Logos 钩子改为按组、准入门禁之后才 %init。延迟载入 FLEX 的进程在构造期
// 还没装 FLEX UI 组与状态栏入口，载入成功后必须补装（两函数都幂等、只在主线程做）。
extern void FLEXingFLEXUIDidBecomeAvailable(void);
extern void FLEXingInstallStatusBarEntryHooksOnce(void);

// dlsym 函数指针类型（与 Tweak.xm 相同）
static id  (*FLXGetManager)(void)  = NULL;
static SEL (*FLXRevealSEL)(void)   = NULL;
static Class (*LazyFLXWindowClass)(void) = NULL;

// ─── FLEXingLazyLoadController ────────────────────────────────────────────────

@interface FLEXingLazyLoadController ()
@property (nonatomic, copy, nullable) NSString *bundleID;
@property (nonatomic) BOOL started;
@property (nonatomic) BOOL loaded;
// 方案B：手势识别器（轻量，仅用于触发加载）
@property (nonatomic, strong, nullable) UILongPressGestureRecognizer *triggerGesture;
@end

@implementation FLEXingLazyLoadController

+ (instancetype)sharedController {
    static FLEXingLazyLoadController *c;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ c = [FLEXingLazyLoadController new]; });
    return c;
}

- (void)startForBundle:(NSString *)bundleID {
    if (self.started) return;
    self.started = YES;
    self.bundleID = bundleID;

    // ExplorerEnabled 检查
    if (!FLEXingIsExplorerEnabled(bundleID)) {
        NSLog(@"[FlexPatch] ExplorerEnabled=NO for %@，跳过 FLEX UI 加载", bundleID);
        return;
    }

    FLEXingExplorerLoadTrigger trigger = FLEXingGetExplorerLoadTrigger(bundleID);

    if (trigger == FLEXingExplorerLoadTriggerWindowReady) {
        // 方案A：监听 UIWindowDidBecomeKeyNotification
        [[NSNotificationCenter defaultCenter]
            addObserver:self
               selector:@selector(_windowBecameKey:)
                   name:UIWindowDidBecomeKeyNotification
                 object:nil];
        NSLog(@"[FlexPatch] LazyLoad 方案A：等待 UIWindow 就绪", bundleID);
    } else {
        // 方案B：在主队列注册极轻量手势监听
        // 实际手势安装延迟到第一个 UIWindow 出现，用通知触发一次性安装
        [[NSNotificationCenter defaultCenter]
            addObserver:self
               selector:@selector(_installGestureTrigger:)
                   name:UIWindowDidBecomeKeyNotification
                 object:nil];
        NSLog(@"[FlexPatch] LazyLoad 方案B：等待首次手势触发");
    }
}

// ─── 方案A：Window 就绪时加载 ─────────────────────────────────────────────────

- (void)_windowBecameKey:(NSNotification *)note {
    // 只触发一次
    [[NSNotificationCenter defaultCenter] removeObserver:self
        name:UIWindowDidBecomeKeyNotification object:nil];
    [self _performLoad];
}

// ─── 方案B：安装手势触发器 ────────────────────────────────────────────────────

- (void)_installGestureTrigger:(NSNotification *)note {
    [[NSNotificationCenter defaultCenter] removeObserver:self
        name:UIWindowDidBecomeKeyNotification object:nil];

    UIWindow *window = note.object;
    if (![window isKindOfClass:UIWindow.class]) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        UILongPressGestureRecognizer *gr = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(_gestureFired:)];
        gr.minimumPressDuration = 0.5;
        gr.numberOfTouchesRequired = 3;
        [window addGestureRecognizer:gr];
        self.triggerGesture = gr;
        NSLog(@"[FlexPatch] LazyLoad 方案B：手势触发器已安装");
    });
}

- (void)_gestureFired:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;
    // 移除触发器（已触发，不再需要）
    [gr.view removeGestureRecognizer:gr];
    self.triggerGesture = nil;
    [self _performLoad];
}

// ─── 实际加载逻辑 ─────────────────────────────────────────────────────────────

- (void)_performLoad {
    if (self.loaded) return;
    self.loaded = YES;

    dispatch_async(dispatch_get_main_queue(), ^{
        [self _doLoad];
    });
}

- (void)_doLoad {
    NSString *bundleID = self.bundleID ?: @"";

    // 确认当前进程允许加载 FLEX
    if (!FLEXingIsBundleEnabled(bundleID) && !FLEXingIsExplorerEnabled(bundleID)) {
        NSLog(@"[FlexPatch] LazyLoad：Bundle 未在白名单中，跳过");
        return;
    }

    // 寻找 libFLEX.dylib 路径（复用 Tweak.xm 的路径逻辑）
    NSString *standardPath = ROOT_PATH_NS(@"/Library/MobileSubstrate/DynamicLibraries/libFLEX.dylib");
    NSString *reflexPath   = ROOT_PATH_NS(@"/Library/MobileSubstrate/DynamicLibraries/libreflex.dylib");

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *libflexPath = nil;

    if ([fm fileExistsAtPath:standardPath]) {
        libflexPath = standardPath;
    } else {
        // 备选：与本 dylib 同目录的 Frameworks/
        NSString *execPath = NSProcessInfo.processInfo.arguments[0];
        NSString *fwDir    = [execPath.stringByDeletingLastPathComponent
                              stringByAppendingPathComponent:@"Frameworks/libFLEX.dylib"];
        if ([fm fileExistsAtPath:fwDir]) libflexPath = fwDir;
    }

    if (!libflexPath) {
        NSLog(@"[FlexPatch] LazyLoad：找不到 libFLEX.dylib，FLEX UI 无法加载");
        return;
    }

    // 检查 FLEX 是否已被其他途径加载
    BOOL alreadyLoaded = NSClassFromString(@"FLEXExplorerToolbar") != nil
                      || NSClassFromString(@"FLEXExplorerViewController") != nil;

    void *handle = nil;
    if (!alreadyLoaded) {
        handle = dlopen(libflexPath.UTF8String, RTLD_LAZY);
        if (!handle) {
            NSLog(@"[FlexPatch] LazyLoad：dlopen libFLEX 失败：%s", dlerror());
            return;
        }
        // 也加载 libreflex（可选）
        if ([fm fileExistsAtPath:reflexPath]) {
            dlopen(reflexPath.UTF8String, RTLD_NOW);
        }
    }

    // 取函数指针（与 Tweak.xm 相同的 dlsym 路径）
    FLXGetManager  = (id(*)(void))dlsym(handle ?: RTLD_DEFAULT, "FLXGetManager");
    FLXRevealSEL   = (SEL(*)(void))dlsym(handle ?: RTLD_DEFAULT, "FLXRevealSEL");
    LazyFLXWindowClass = (Class(*)(void))dlsym(handle ?: RTLD_DEFAULT, "FLXWindowClass");

    if (!FLXGetManager || !FLXRevealSEL) {
        NSLog(@"[FlexPatch] LazyLoad：dlsym 取 FLXGetManager/FLXRevealSEL 失败");
        return;
    }

    // 填充 Tweak.xm 的全局变量（让其 %hook UIWindow 逻辑可以接管）
    manager     = FLXGetManager();
    show        = FLXRevealSEL();
    FLXWindowClass = LazyFLXWindowClass;
    initialized = YES;

    NSLog(@"[FlexPatch] ✓ FLEX UI 已延迟加载（%@）", bundleID);

    // 1.7.31：Logos 钩子按组、准入门禁之后才 %init。延迟载入的进程在构造期就装好了
    // FLEX UI 组（%ctor 在准入门禁之后统一安装），这里兜底幂等再调一次，并把入口手势
    // 挂到已经成为 key 的窗口上；状态栏长按入口在构造期 FLEX 还没载入时没装，这里补上。
    FLEXingFLEXUIDidBecomeAvailable();
    FLEXingInstallStatusBarEntryHooksOnce();

    // 通知 FLEXingRuleBridge 注册 FLEX 面板入口
    [[FLEXingRuleBridge sharedBridge] registerFLEXEntryIfNeeded:manager];

    // 若 AutoShow 开启且尚未自动显示，则立即显示
    if (FLEXingShouldAutoShowBundle(bundleID) && !didAutoShowExplorer && manager && show) {
        didAutoShowExplorer = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (manager && show) [manager performSelector:show];
        });
    }
}

// ─── 查询 ─────────────────────────────────────────────────────────────────────

- (BOOL)isExplorerLoaded {
    return self.loaded && initialized && manager != nil;
}

- (void)forceLoadNow {
    [self _performLoad];
}

@end
