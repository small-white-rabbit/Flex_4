//
//  Tweak.m
//  FLEXing
//
//  Created by Tanner Bennett on 2016-07-11
//  Copyright © 2016 Tanner Bennett. All rights reserved.
//

#import "Interfaces.h"
#import <UIKit/UIKit.h>
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingAppConfig.h"
#import "Shared/FLEXingUIStyle.h"
#import "Shared/FLEXingNavigationController.h"
#import "Shared/FLEXingNoticePanel.h"
#import "Shared/FLEXingProcessIdentity.h"
#import "Patches/FLEXingRuleInstaller.h"
#import "Patches/FLEXingRuleBridge.h"
#import "Patches/FLEXingRuleStore.h"
#import "Patches/FLEXingLaunchGuard.h"
#import "Patches/FLEXingLaunchAdTerminator.h"
#import "Patches/FLEXingLazyLoadController.h"
#import "Patches/FLEXingViewEngine.h"
#import <rootless.h>
#import <HBLog.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>

#if TARGET_OS_SIMULATOR
#import <UIKit/UIFunctions.h>
#define realPath(path) [UISystemRootDirectory() stringByAppendingPathComponent:path]
#else
#define realPath(path) path
#endif

BOOL initialized = NO;
id manager = nil;
SEL show = nil;
BOOL didAutoShowExplorer = NO;
NSString *currentBundleIdentifier = nil;
BOOL currentBundleAllowsFLEX = NO;
BOOL currentBundleShouldAutoShow = NO;

static NSHashTable *windowsWithGestures = nil;
// 只有目标 App 的新模块启动完成后才在 UIView 热路径上做 L2/L3 规则匹配，
// 避免对未启用 FLEX 的进程产生任何额外开销。
static BOOL flexpatchRulesActive = NO;

/// 规则在本进程「真的会生效」吗？三条件缺一不可：允许装补丁、没进安全模式、
/// 库里确实有启用中的规则。
/// 之前这条判断在各处被简化成「走到这里就 = YES」（bootstrap 里直接赋值 YES），
/// 于是零规则 / 安全模式的进程也把 UIView didMoveToSuperview 的钩子点亮，
/// 每秒还在视图树上做全量补扫 —— 与「开关关着还在跑」是同一类越界。
static BOOL FLEXingRulesShouldBeActiveForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return NO;
    if (!FLEXingIsBundleAdmittedForPatches(bundleID)) return NO;
    if ([[FLEXingLaunchGuard sharedGuard] shouldSkipAllRulesForBundle:bundleID]) return NO;
    return [[FLEXingRuleStore sharedStore] hasEnabledRulesForBundle:bundleID];
}

// 递归遍历已存在的视图树，补上 didMoveToSuperview hook 覆盖不到的早期视图。
static void FLEXingApplyDeferredRulesToViewTree(UIView *view) {
    if (!flexpatchRulesActive || !view) return;
    [[FLEXingViewEngine sharedEngine] applyDeferredRulesToView:view];
    for (UIView *subview in view.subviews) {
        FLEXingApplyDeferredRulesToViewTree(subview);
    }
}

/// 供 installer 在热重载 / 卸载后调用（声明见 FLEXingRuleInstaller.h，weak）。
/// 规则是运行中加进来的时候，注入入口早已跑完，标志还停在「没有规则」的 NO，
/// 必须由这里翻回来，否则新加的 L2/L3 规则要等下次冷启动才生效。
static void FLEXingInstallRuleViewHooksOnce(void);

void FLEXingSetPatchRulesActive(BOOL active) {
    flexpatchRulesActive = active;
    if (!active) return;
    // 1.7.31：运行中才授权的进程（%ctor 走的是 skip.disabled / 仅备用跳过分支）在构造期
    // 没装 UIView 钩子；这里补装，否则 L2/L3 热路径永远不触发（幂等，只装一次）。
    FLEXingInstallRuleViewHooksOnce();
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            FLEXingApplyDeferredRulesToViewTree(window);
        }
    });
}

static id (*FLXGetManager)();
static SEL (*FLXRevealSEL)();
// 1.7.31：不再是文件级 static —— FLEXingLazyLoadController 运行中延迟载入 FLEX 时要填它，
// 否则延迟路径下 FLEX 窗口识别不到自己（安全窗口标记 / 手势排除都失效）。
// 1.7.34（多 App 主线程 SIGBUS 修复）：非 static 让它能跨编译单元 extern，但也会被导出进动态
// 符号表。%ctor 的 flexAlreadyLoaded 分支与 LazyLoad 的 alreadyLoaded 分支都用
// dlsym(RTLD_DEFAULT, "FLXWindowClass")（handle==NULL 时等价），会在全局符号表先命中本 dylib
// 的这个「变量」（数据对象），把变量地址当函数指针，调用即跳到数据页 → KERN_PROTECTION_FAILURE。
// 加 visibility("hidden")：保留同 dylib 内跨编译单元链接，但不导出，dlsym 只会命中 libFLEX 真函数。
Class (*FLXWindowClass)(void) __attribute__((visibility("hidden"))) = NULL;

inline BOOL isFLEXingManagerProcess() {
    return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.github.devnoname120.flexing.manager"];
}

// FLEX4BetaAppInjectionPathFixMarker
// FLEX4BetaAutoFlexOptionAMarker
// AutoFLEX-style runtime guard: allow the framework filter to reach UIKit apps,
// then stop immediately unless the process looks like a foreground app bundle.
//
// 1.7.31：三个判定函数的实现统一收口到 Shared/FLEXingProcessIdentity.h（F3-2）——
// 以前这里与 FLEXingNetworkAdBlocker 各有一份「扩展 / 服务进程」判据，一份多认
// /Extensions/、一份多认 bundle id 黑名单。函数名保留：构建期
// flex4-autoflex-option-a.py 按调用点做锚点匹配。
static BOOL FLEX4BetaPathIsAppExtension(NSString *path) {
    return FLEXingProcessPathIsAppExtension(path);
}

static BOOL FLEX4BetaPathLooksLikeAppBundle(NSString *path) {
    return FLEXingProcessPathLooksLikeAppBundle(path);
}

static BOOL FLEX4BetaBundleIdentifierLooksUnsafe(NSString *bundleIdentifier) {
    return FLEXingProcessBundleIdentifierLooksUnsafe(bundleIdentifier);
}

// 分享扩展 / 分享面板宿主 / XPC 服务 / 远程视图宿主 / FLEXingManager 自身：只用
// Foundation 的路径与 bundle id，不读共享偏好、不碰 jbroot。命中后 %ctor 立刻 return
// —— 这类进程是系统自己的 UI 服务，注入侧任何动作（加载 FLEX、装钩子、写共享
// plist、落 trace）都可能让它崩，用户看到的现象就是「分享面板点『更多』闪退」。
// 它必须是 %ctor 的第一行（F1-3），早于任何 trace / 偏好读取。
static BOOL FLEX4BetaIsShareServiceProcess(void) {
    return FLEXingProcessIsServiceOrExtension();
}

inline bool isLikelyUIProcess() {
    NSString *executablePath = NSProcessInfo.processInfo.arguments.firstObject ?: @"";
    NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
    NSString *executableName = NSProcessInfo.processInfo.processName ?: @"";
    NSString *bundleIdentifier = NSBundle.mainBundle.bundleIdentifier ?: @"";
    HBLogInfo(@"FLEXing: executablePath: %@ bundlePath: %@ bundleIdentifier: %@ processName: %@", executablePath, bundlePath, bundleIdentifier, executableName);

    if ([bundleIdentifier isEqualToString:@"com.apple.springboard"] || [executablePath hasSuffix:@"CoreServices/SpringBoard.app/SpringBoard"]) {
        return YES;
    }

    if (FLEX4BetaBundleIdentifierLooksUnsafe(bundleIdentifier)) {
        return NO;
    }

    if (FLEX4BetaPathIsAppExtension(executablePath) || FLEX4BetaPathIsAppExtension(bundlePath)) {
        return NO;
    }

#if TARGET_OS_SIMULATOR
    if ([executablePath containsString:@"/data/Containers/Bundle/Application"] || [bundlePath containsString:@"/data/Containers/Bundle/Application"]) {
        return YES;
    }
#endif

    if (FLEX4BetaPathLooksLikeAppBundle(executablePath) || FLEX4BetaPathLooksLikeAppBundle(bundlePath)) {
        return YES;
    }

    // Last safe fallback for unusual app launchers: require a bundle id and UIApplication runtime.
    // This helps app-like processes whose paths are normalized differently, but keeps daemons out.
    Class applicationClass = NSClassFromString(@"UIApplication");
    if (applicationClass && bundleIdentifier.length > 0 && ![bundleIdentifier hasPrefix:@"com.apple."]) {
        return YES;
    }

    return NO;
}

inline bool isSnapchatApp() {
    return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.toyopagroup.picaboo"];
}

inline BOOL flexAlreadyLoaded() {
    return NSClassFromString(@"FLEXExplorerToolbar") != nil || NSClassFromString(@"FLEXExplorerViewController") != nil;
}

inline BOOL isSpringBoardProcess() {
    // SpringBoard used to bypass the per-app allowlist so the status-bar entry
    // point always worked. With the allowlist in place it obeys the same rule as
    // every other process: FLEX loads only when SpringBoard is selected in
    // Settings -> FLEX 4 Beta. 保留函数名：构建期 flex4-autoflex-option-a.py
    // 的 %ctor 补丁按这些调用点做锚点匹配。
    return NO;
}

static NSString *FLEXingDisplayNameForCurrentProcess(void) {
    NSString *displayName = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (displayName.length == 0) {
        displayName = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"];
    }
    if (displayName.length == 0) {
        displayName = currentBundleIdentifier ?: @"Current App";
    }
    return displayName;
}

static NSString *FLEXingCurrentBundleIdentifier(void) {
    return currentBundleIdentifier.length ? currentBundleIdentifier : (NSBundle.mainBundle.bundleIdentifier ?: @"");
}

static id FLEX4BetaPerformNoArg(id target, NSString *selectorName) {
    SEL selector = NSSelectorFromString(selectorName);
    if (!target || ![target respondsToSelector:selector]) {
        return nil;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    return [target performSelector:selector];
#pragma clang diagnostic pop
}

// ─── FlexPatch 新模块启动（集中在此，%ctor 只调用一次）────────────────────────
static void FLEXingInstallExplorerQuickAddHook(void);
static void FLEXingInstallExplorerFilterHook(void);
static void FLEXingInstallFLEXWindowLayoutHooks(void);

static void FLEXingBootstrapNewModules(NSString *bundleID, id flexManager) {
    // 1. 启动守卫检查 + 规则安装（installForCurrentBundle 内部处理守卫、安装、markStable）
    [[FLEXingRuleInstaller sharedInstaller] installForCurrentBundle];

    // 2. 注册 FLEX 面板"FlexPatch 规则"入口
    [[FLEXingRuleBridge sharedBridge] registerFLEXEntryIfNeeded:flexManager];

    // 3. LazyLoadController 已在 installForCurrentBundle 内部调用，此处保留作备用路径
    //    （如果 PatchesEnabled=NO 但 ExplorerEnabled=YES，installForCurrentBundle 会跳过
    //     规则安装但仍需启动 FLEX UI 加载）
    [[FLEXingLazyLoadController sharedController] startForBundle:bundleID];

    // 4. 允许 UIView 在进入父视图时匹配 L2/L3 规则（元素隐藏/透明/回收）
    //    1.7.30：不再无条件点亮 —— 零规则 / 安全模式 / 未授权时钩子和补扫都是纯开销，
    //    而且会让「本进程在跑规则」这个判断与真实情况不符（后续按它做的决策全歪）。
    flexpatchRulesActive = FLEXingRulesShouldBeActiveForBundle(bundleID);
    if (flexpatchRulesActive) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            for (UIWindow *window in UIApplication.sharedApplication.windows) {
                FLEXingApplyDeferredRulesToViewTree(window);
            }
        });
    }

    // 5. FLEX 视图选择器：选中元素后显示「＋ 添加到规则」
    //    必须在 libFLEX 载入之后安装，Logos 的 %hook 此时才找得到 FLEX 的类。
    FLEXingInstallExplorerQuickAddHook();

    // 5.1 类详情顶部筛选（全部 / 方法），同样依赖 libFLEX 已载入
    FLEXingInstallExplorerFilterHook();

    // 5.2 FLEX 窗口顶部安全区 / key 归属修复（依赖 libFLEX 已载入）
    FLEXingInstallFLEXWindowLayoutHooks();

    // 6. 独立 App 发起的「在目标 App 中选取元素」：自动打开 FLEX 选取器
    if (FLEXingConsumeElementPickRequestForBundle(bundleID)) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (flexManager && show) {
                [flexManager performSelector:show];
                HBLogInfo(@"[FlexPatch] 已按选取请求自动打开 FLEX");
            }
        });
    }

    HBLogInfo(@"[FlexPatch] ✓ 新模块启动完成（%@）", bundleID);
}

// ─── 1.7.31：Logos 钩子分组（审查 F1-2）────────────────────────────────────────
// 未分组的 %hook 由 Logos 在用户 %ctor 之前自动 %init，等于装进**每一个**被注入的
// UIKit 进程（SpringBoard、设置/信息等系统 App、分享面板宿主）。现在全部进组，
// 由 %ctor 在准入门禁之后显式 %init：
//   · FLEXingUI   —— FLEX 面板相关（窗口手势、状态栏入口、sheet 半高、FLEX 窗口外观归一）；
//   · FLEXingRules—— L2/L3 元素规则的 didMoveToSuperview / didMoveToWindow 热路径，运行中授权时按需补装。
// 每组只能 %init 一次（重复 %init 会让 %orig 链指向自己的钩子 → 无限递归），
// 统一经 FLEXingInstall*HooksOnce 安装。
static void FLEXingInstallFLEXUIHooksOnce(void);

// 已经是 key 的窗口不会再触发 becomeKeyWindow：FLEX 在运行中才延迟载入时，
// 入口手势要在这里补挂到现有窗口上（主线程）。
static NSHashTable<UIWindow *> *FLEXingWindowsWithGestures(void) {
    if (!windowsWithGestures) {
        windowsWithGestures = [NSHashTable weakObjectsHashTable];
    }
    return windowsWithGestures;
}

static void FLEXingAttachEntryGestureToWindowIfNeeded(UIWindow *window) {
    if (!initialized || !manager || !show || !window) return;
    BOOL isFLEXWindow = FLXWindowClass && [window isKindOfClass:FLXWindowClass()];
    if (isFLEXWindow || [window isKindOfClass:[UIStatusBarWindow class]]) return;
    if ([FLEXingWindowsWithGestures() containsObject:window]) return;
    [FLEXingWindowsWithGestures() addObject:window];

    // Add 3-finger long-press gesture for apps without a status bar
    UILongPressGestureRecognizer *tap = [[UILongPressGestureRecognizer alloc] initWithTarget:manager action:show];
    tap.minimumPressDuration = .5;
    tap.numberOfTouchesRequired = 3;
    [window addGestureRecognizer:tap];
}

/// 供 FLEXingLazyLoadController 在延迟载入 FLEX 之后调用（主线程）：
/// 补装 FLEX UI 钩子，并把入口手势挂到已经存在的窗口上。
/// 1.7.33（CI 链接修复）：FLEXingLazyLoadController.m（C 链接）以裸 extern 引用本函数，
/// 这里定义在 .xm（C++ 链接），必须 extern "C" 才能匹配，否则 C 侧报 Undefined symbol。
extern "C" void FLEXingFLEXUIDidBecomeAvailable(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ FLEXingFLEXUIDidBecomeAvailable(); });
        return;
    }
    FLEXingInstallFLEXUIHooksOnce();
    // 运行中才延迟载入 FLEX 的路径（LazyLoadController）也要补上窗口安全区修复，
    // 内部 dispatch_once，重复调用无副作用。
    FLEXingInstallFLEXWindowLayoutHooks();
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        FLEXingAttachEntryGestureToWindowIfNeeded(window);
    }
}

// ─── 启动广告窗口压制：保证 FLEX 功能栏始终可点 ───────────────────────────────
// FLEXWindow 的层级固定为 UIWindowLevelAlert - 1。部分 App 的开屏广告会单独建一个
// 高层级 UIWindow（例如 QMAd.YYSplashWindow / QMAppAd.QMSplashWindow），层级高于
// FLEXWindow，于是「广告盖住功能栏、点哪里都落到广告窗口」。
// 不移除、不隐藏广告（避免打断 App 自己的开屏流程），只把这类窗口压到 FLEXWindow
// 之下；FLEX 窗口除工具栏外是透明的，广告其余区域仍能正常收到点击。
// 只在 FLEX 面板真的显示过之后才记录窗口（weak），避免为了查层级提前创建
// FLEXExplorerViewController / 工具栏。
static __weak UIWindow *gFLEXingFLEXWindow = nil;

static UIWindow *FLEXingCurrentFLEXWindow(void) {
    UIWindow *window = gFLEXingFLEXWindow;
    if (!window || window.hidden || window.alpha < 0.01) return nil;
    return window;
}

/// 系统自带的浮层窗口（状态栏 / 键盘 / 文本特效 / 旋转容器 …）判定：类名带这些词
/// 一律不碰。之前这里直接按「UI / _UI / NS 前缀」整体跳过，等于把窗口压制对
/// 「裸 UIWindow」完全关掉 —— 而不少广告 SDK 的开屏 / 浮层窗口恰恰就是
/// [[UIWindow alloc] init] 建出来的，类名就叫 UIWindow，于是永远不会被降级。
static BOOL FLEXingWindowClassIsSystemOverlay(const char *name) {
    if (!name || !name[0]) return YES;
    if (strncmp(name, "FLEX", 4) == 0) return YES;
    static const char *tokens[] = {
        "StatusBar", "TextEffects", "Keyboard", "TextAssistant",
        "ApplicationRotation", "RemoteApplication", "RemoteSheet",
        "Popover", "AlertControllerShim", "TouchPassThrough",
    };
    for (size_t i = 0; i < sizeof(tokens) / sizeof(tokens[0]); i++) {
        if (strstr(name, tokens[i])) return YES;
    }
    // 裸 UIWindow 是广告 SDK 最常用的开屏 / 浮层窗口类型，必须放行，
    // 继续按根视图控制器和子视图类名判定。
    if (strcmp(name, "UIWindow") == 0) return NO;
    if (strncmp(name, "_UI", 3) == 0 || strncmp(name, "NS", 2) == 0) return YES;
    return NO;
}

/// 是否「启动广告 / 启动页」窗口。FLEX 自己的窗口和系统窗口（状态栏、键盘、
/// 文本特效等）一律跳过，避免把面板和系统 UI 也压下去。
static BOOL FLEXingWindowLooksLikeLaunchAd(UIWindow *window) {
    if (!window) return NO;
    const char *classNameC = class_getName(object_getClass(window));
    if (FLEXingWindowClassIsSystemOverlay(classNameC)) return NO;
    NSString *className = NSStringFromClass(object_getClass(window)) ?: @"";
    if (FLEXingLaunchAdTerminatorClassLooksLaunch(className)) return YES;

    // 部分 SDK 用普通 UIWindow + 开屏 VC：再看根 VC / 最上层 modal 的类名。
    UIViewController *root = window.rootViewController;
    if (root) {
        if (FLEXingLaunchAdTerminatorClassLooksLaunch(NSStringFromClass(object_getClass(root)) ?: @"")) return YES;
        UIViewController *top = root;
        NSInteger guard = 0;
        while (top.presentedViewController && guard++ < 4) top = top.presentedViewController;
        if (top != root &&
            FLEXingLaunchAdTerminatorClassLooksLaunch(NSStringFromClass(object_getClass(top)) ?: @"")) return YES;
    }

    // 普通 UIWindow + 广告子视图：只看窗口最上面几层（预算 24 个视图），
    // 命中开屏 / 广告类名就当作广告窗口，避免整窗全量遍历。
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:window];
    NSInteger budget = 24;
    while (stack.count > 0 && budget-- > 0) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if (![view isKindOfClass:UIWindow.class]) {
            NSString *viewClassName = NSStringFromClass(object_getClass(view)) ?: @"";
            if (FLEXingLaunchAdTerminatorClassLooksLaunch(viewClassName)) return YES;
        }
        NSArray<UIView *> *subviews = view.subviews;
        NSUInteger start = subviews.count > 6 ? subviews.count - 6 : 0;
        for (NSUInteger i = subviews.count; i > start; i--) {
            [stack addObject:subviews[i - 1]];
        }
    }
    return NO;
}

static void FLEXingDemoteLaunchAdWindowAboveFLEX(UIWindow *window) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ FLEXingDemoteLaunchAdWindowAboveFLEX(window); });
        return;
    }
    if (!initialized || isFLEXingManagerProcess() || !window) return;

    UIWindow *flexWindow = FLEXingCurrentFLEXWindow();
    if (!flexWindow || flexWindow == window) return;
    if (flexWindow.hidden || flexWindow.alpha < 0.01) return;
    if (window.hidden || window.alpha < 0.01) return;
    if (window.windowLevel < flexWindow.windowLevel) return;
    if (!FLEXingWindowLooksLikeLaunchAd(window)) return;

    CGFloat originalLevel = window.windowLevel;
    window.windowLevel = flexWindow.windowLevel - 1.0;
    HBLogInfo(@"[FlexPatch] 启动广告窗口 %@ 层级 %.1f → %.1f，保持在 FLEX 之下",
              NSStringFromClass(object_getClass(window)) ?: @"?",
              (double)originalLevel, (double)window.windowLevel);
}

static void FLEXingDemoteLaunchAdWindowsAboveFLEX(void) {
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        FLEXingDemoteLaunchAdWindowAboveFLEX(window);
    }
}

// ─── FLEX 面板顶部：安全区兜底 + key window 归属 ───────────────────────────────
// 现象：个别宿主 App（例如 YYReader）里，FLEX 的类详情页 / FlexPatch 规则页 /
// 方法选择页顶部会被状态栏和刘海压住；换 App 不复现，关掉全部规则也一样。
// 链路：FLEXWindow 的顶部适配完全依赖 `_canAffectStatusBarAppearance`（实现是
// shouldAffectStatusBarAppearance → isKeyWindow）。宿主 App 自己的开屏 / 广告 /
// 浮层窗口随时会 makeKeyAndVisible 抢回 key，FLEX 窗口一旦不是 key，
// safeAreaInsets.top 就退化成 0，导航栏、搜索框、分段控件所在的一条落到状态栏底下；
// FLEXWindow.pointInside 只接管工具栏，那一条的点击又落到状态栏窗口上，表现就是
// 「盖住且点不动」。规则引擎不参与，所以全关规则也照旧。
// 修法：① FLEX 窗口的 safeAreaInsets.top 不低于状态栏高度；② 展示工具页期间被
// 抢走 key 就夺回来（FLEXWindow.makeKeyWindow 会顺带记下 previousKeyWindow）。

/// 当前场景顶部应该留出的高度：状态栏高度（含刘海），拿不到时退化为其它非 FLEX
/// 窗口的顶部安全区。返回 0 表示宿主隐藏了状态栏且没有任何窗口留过顶部。
static CGFloat FLEXingRequiredTopSafeInsetForFLEXWindow(UIWindow *window) {
    // 查询别的窗口 safeAreaInsets 可能触发一轮布局（进而回到 FLEX 窗口的
    // safeAreaInsets）：加一道重入闸，避免无限递归。
    static BOOL computing = NO;
    if (computing) return 0;
    computing = YES;
    CGFloat top = 0;
    if (@available(iOS 13.0, *)) {
        UIStatusBarManager *statusBar = window.windowScene.statusBarManager;
        if (statusBar && !statusBar.statusBarHidden) {
            top = CGRectGetHeight(statusBar.statusBarFrame);
        }
    } else {
        top = CGRectGetHeight(UIApplication.sharedApplication.statusBarFrame);
    }
    if (top < 0.5) {
        for (UIWindow *other in UIApplication.sharedApplication.windows) {
            if (other == window || other.hidden || other.alpha < 0.01) continue;
            if (FLEXingIsFLEXWindow(other)) continue;
            top = MAX(top, other.safeAreaInsets.top);
        }
    }
    computing = NO;
    return top;
}

/// 真机定位用：FLEX 窗口的 key 归属 / 顶部安全区 / 是否展示工具页写进 trace。
/// 只在状态变化时记一条，避免窗口频繁切换时刷爆日志。
static void FLEXingTraceFLEXWindowState(NSString *event) {
    UIWindow *flexWindow = FLEXingCurrentFLEXWindow();
    if (!flexWindow) return;
    NSString *detail = [NSString stringWithFormat:@"key=%@ top=%.1f level=%.0f presented=%@",
        flexWindow.isKeyWindow ? @"YES" : @"NO",
        (double)flexWindow.safeAreaInsets.top,
        (double)flexWindow.windowLevel,
        flexWindow.rootViewController.presentedViewController ? @"YES" : @"NO"];
    static NSString *lastDetail = nil;
    static CFAbsoluteTime lastTime = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (lastDetail && [lastDetail isEqualToString:detail] && now - lastTime < 3.0) return;
    lastDetail = detail;
    lastTime = now;
    FLEXingTraceLaunch(event, detail);
}

/// 宿主 App 的窗口成为 key 时：面板正在展示工具页就抢回 key。
/// 只显示工具栏时不打扰宿主输入，这与 FLEX 自己 presentViewController 的做法一致。
static void FLEXingReclaimKeyForFLEXIfNeeded(UIWindow *newKeyWindow) {
    static BOOL reclaiming = NO;
    static CFAbsoluteTime lastReclaim = 0;
    if (reclaiming || !newKeyWindow) return;

    UIWindow *flexWindow = FLEXingCurrentFLEXWindow();
    if (!flexWindow || flexWindow == newKeyWindow) return;
    if (!flexWindow.rootViewController.presentedViewController) return;
    if (flexWindow.isKeyWindow) return;
    // 比 FLEX 还高的浮层（alert / 键盘 / 系统弹窗）是用户正在交互的对象，不抢。
    if (newKeyWindow.windowLevel >= flexWindow.windowLevel) return;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    // 宿主反复 makeKeyAndVisible（开屏 / 浮层重试）时按 0.5s 去抖，避免打乒乓。
    if (now - lastReclaim < 0.5) return;

    reclaiming = YES;
    lastReclaim = now;
    [flexWindow makeKeyWindow];
    reclaiming = NO;
    FLEXingTraceFLEXWindowState(@"flex.key.reclaim");
}

%group FLEXingUI
%hook UIWindow
- (BOOL)_shouldCreateContextAsSecure {
    if (isFLEXingManagerProcess()) {
        return %orig;
    }
    return (initialized && FLXWindowClass && [self isKindOfClass:FLXWindowClass()]) ? YES : %orig;
}

- (void)becomeKeyWindow {
    %orig;

    if (isFLEXingManagerProcess() || !initialized) {
        return;
    }

    BOOL isFLEXWindow = FLXWindowClass && [self isKindOfClass:FLXWindowClass()];
    BOOL shouldAutoShow = !didAutoShowExplorer && !isSpringBoardProcess() && currentBundleAllowsFLEX && currentBundleShouldAutoShow;

    if (shouldAutoShow && !isFLEXWindow && manager && show) {
        didAutoShowExplorer = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            [manager performSelector:show];
        });
    }

    // FLEX 是注入进宿主 App 的，宿主进程里 [[UILabel appearance] setFont:] /
    // tintColor / 导航栏 appearance 会一并作用在 FLEX 面板上，导致文字变成宿主
    // App 的字体、甚至整块透明。面板窗口成为 key 时统一一次整棵视图树，之后
    // 新建的视图由 UIView.didMoveToWindow 的兜底逐点补齐。
    if (isFLEXWindow) {
        gFLEXingFLEXWindow = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            FLEXingApplyUniformAppearanceToFLEXWindow(self);
        });
        // 面板先出现、广告后出现时（或广告窗口已经存在）统一压一次。
        FLEXingDemoteLaunchAdWindowsAboveFLEX();
        FLEXingTraceFLEXWindowState(@"flex.key.owned");
    } else {
        // 广告窗口自己成为 key：把它压到 FLEX 之下，避免盖住功能栏。
        FLEXingDemoteLaunchAdWindowAboveFLEX(self);
        // 宿主窗口抢走 key 后 FLEX 窗口顶部安全区会退化成 0（导航栏压到状态栏下），
        // 正在展示工具页时把 key 夺回来。
        if (FLEXingCurrentFLEXWindow() && FLEXingCurrentFLEXWindow() != self) {
            FLEXingTraceFLEXWindowState(@"flex.key.stolen");
        }
        FLEXingReclaimKeyForFLEXIfNeeded(self);
    }

    FLEXingAttachEntryGestureToWindowIfNeeded(self);
}

// 部分开屏窗口先 makeKeyAndVisible、之后才设置 windowLevel；两个入口都检查一次。
- (void)makeKeyAndVisible {
    %orig;
    FLEXingDemoteLaunchAdWindowAboveFLEX(self);
}

- (void)setWindowLevel:(UIWindowLevel)windowLevel {
    %orig;
    FLEXingDemoteLaunchAdWindowAboveFLEX(self);
}

// FLEX 面板只是 hidden = NO 显示出来时不会成为 key window，必须在这里记录窗口。
- (void)setHidden:(BOOL)hidden {
    %orig;
    if (hidden) return;
    if (FLEXingIsFLEXWindow(self)) {
        gFLEXingFLEXWindow = self;
        FLEXingDemoteLaunchAdWindowsAboveFLEX();
        FLEXingTraceFLEXWindowState(@"flex.window.shown");
    } else {
        FLEXingDemoteLaunchAdWindowAboveFLEX(self);
    }
}
%end

%hook UIStatusBarWindow
- (id)initWithFrame:(CGRect)frame {
    self = %orig;
    
    if (!isFLEXingManagerProcess() && initialized && manager && show) {
        // Add long-press gesture to status bar
        [self addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:manager action:show]];
    }
    
    return self;
}
%end

%hook _UISheetPresentationController
- (id)initWithPresentedViewController:(id)present presentingViewController:(id)presenter {
    self = %orig;
    // 1.7.31（审查 F2-6）：检查的是 getter、发的是 setter，且兜底数组在类缺失时会是 @[nil]
    // （直接抛异常）。这些私有 selector / 类随 iOS 版本会消失，而 FLEX 每次以 sheet 弹出
    // 都会走这里 —— 整段包 @try，每个 setter 单独 respondsToSelector，类取不到就跳过。
    if (!isFLEXingManagerProcess() && initialized && [present isKindOfClass:%c(FLEXNavigationController)]) {
        @try {
            // Enable half height sheet
            if ([self respondsToSelector:@selector(_setPresentsAtStandardHalfHeight:)]) {
                [self _setPresentsAtStandardHalfHeight:YES];
            } else {
                Class detentClass = %c(_UISheetDetent);
                if (detentClass && [self respondsToSelector:@selector(_setDetents:)]) {
                    id medium = [(id)detentClass _mediumDetent];
                    id large = [(id)detentClass _largeDetent];
                    if (medium && large) {
                        [self _setDetents:@[medium, large]];
                    }
                }
            }
            // Start fullscreen, 0 for half height
            if ([self respondsToSelector:@selector(_setIndexOfCurrentDetent:)]) {
                [self _setIndexOfCurrentDetent:1];
            }
            // Don't expand unless dragged up
            if ([self respondsToSelector:@selector(_setPrefersScrollingExpandsToLargerDetentWhenScrolledToEdge:)]) {
                [self _setPrefersScrollingExpandsToLargerDetentWhenScrolledToEdge:NO];
            }
            // Don't dim first detent
            if ([self respondsToSelector:@selector(_setIndexOfLastUndimmedDetent:)]) {
                [self _setIndexOfLastUndimmedDetent:1];
            }
        } @catch (__unused NSException *exception) {
            // 私有 API 与当前系统版本不匹配：放弃半高 sheet 配置，FLEX 仍以默认样式弹出。
        }
    }
    
    return self;
}
%end

%hook FLEXManager
%new(@@:@)
+ (NSString *)dlopen:(NSString *)path {
    if (!dlopen(path.UTF8String, RTLD_NOW)) {
        return @(dlerror());
    }
    
    return @"OK";
}
%end

// FLEX 窗口内每一个新入窗的视图都过一次轻量归一：只处理 UILabel / UITextField /
// UITextView / UIButton 自身（O(1)，不递归），把宿主 App 通过 UIAppearance 塞进来的
// 自定义字体换成同字号系统字体、把透明文字色换成统一主文字色。宿主 App 自己的
// 窗口一律直接 return，不改动任何东西。表格滚动时复用的新 cell 也会在这里被覆盖。
%hook UIView
- (void)didMoveToWindow {
    %orig;

    // 热路径守卫：FLEX UI 还没载入时直接返回，不给宿主 App 的视图入窗
    // 增加任何额外开销。
    if (!initialized) return;

    // 再判断窗口是不是 FLEX 自己的：只做 class_getName 前缀比较，零字符串分配；
    // 管理 App 自己的窗口（类名不以 FLEX 开头）同样在这里被挡掉。
    UIWindow *window = self.window;
    if (!FLEXingIsFLEXWindow(window)) return;
    if (isFLEXingManagerProcess()) return;

    // 少数开屏广告不是独立窗口，而是把广告视图直接加到「当前 keyWindow」上；
    // FLEX 面板打开时 keyWindow 就是 FLEX 窗口，广告会盖在功能栏之上并抢走点击。
    // 把它降到 FLEX 根视图之下 / 根视图最底层：广告仍然显示，功能栏保持可点。
    UIViewController *rootVC = window.rootViewController;
    UIView *rootView = rootVC.viewIfLoaded;
    if (rootView && self != rootView) {
        BOOL onWindow = (self.superview == window);
        BOOL inRootView = (self.superview == rootView);
        if (onWindow || inRootView) {
            NSString *viewClassName = NSStringFromClass(object_getClass(self)) ?: @"";
            if (FLEXingLaunchAdTerminatorClassLooksLaunch(viewClassName)) {
                if (onWindow) {
                    NSInteger selfIndex = [window.subviews indexOfObject:self];
                    NSInteger rootIndex = [window.subviews indexOfObject:rootView];
                    if (selfIndex != NSNotFound && rootIndex != NSNotFound && selfIndex > rootIndex) {
                        [window insertSubview:self belowSubview:rootView];
                        HBLogInfo(@"[FlexPatch] 广告视图 %@ 被压到 FLEX 面板之下", viewClassName);
                    }
                } else if ([rootView.subviews indexOfObject:self] > 0) {
                    [rootView insertSubview:self atIndex:0];
                    HBLogInfo(@"[FlexPatch] 广告视图 %@ 被压到 FLEX 根视图最底层", viewClassName);
                }
            }
        }
    }

    // FLEX 内部各页顶部被导航栏切掉：宿主 App 可以通过 UIAppearance 把 UIScrollView
    // 的 contentInsetAdjustmentBehavior 全局设成 Never（分析包的类方法列表看不到这种
    // 设置）。FLEX 的类详情 / 组件详情 / 规则列表 / 方法搜索等页面都会继承这个值，
    // 内容便从导航栏后面开始排。这里统一覆盖 FLEX 窗口内的所有滚动视图，不逐页补丁；
    // 只把 Never 恢复成系统默认 Automatic，正常 App 的 FLEX 页面完全不受影响。
    if ([self isKindOfClass:[UIScrollView class]]) {
        UIScrollView *scrollView = (UIScrollView *)self;
        if (scrollView.contentInsetAdjustmentBehavior == UIScrollViewContentInsetAdjustmentNever) {
            scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
            static BOOL insetRestoreTraced = NO;
            if (!insetRestoreTraced) {
                insetRestoreTraced = YES;
                FLEXingTraceLaunch(@"flex.scrollview.inset-restored",
                    NSStringFromClass(object_getClass(scrollView)) ?: @"?");
            }
            // 首次入窗时系统可能已经按「无内边距」把 offset 停在 0；等本轮布局拿到
            // adjustedContentInset 后，只纠正仍处于这个初始位置的视图，不影响滚动位置。
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!scrollView.window || scrollView.contentOffset.y != 0) return;
                CGFloat top = scrollView.adjustedContentInset.top;
                if (top <= 0) return;
                [scrollView setContentOffset:CGPointMake(scrollView.contentOffset.x, -top) animated:NO];
            });
        }
    }

    if ([self isKindOfClass:[UINavigationBar class]]) {
        FLEXingStyleNavigationBar((UINavigationBar *)self);
    } else if ([self isKindOfClass:[UIToolbar class]]) {
        FLEXingStyleToolbarView((UIToolbar *)self);
    }
    FLEXingNormalizeTextView(self);
}
%end
%end // FLEXingUI

// ─── L2/L3 元素规则：视图进入父视图 / 窗口时匹配 class 并应用 ──────────────────
// 之前 FLEXingViewEngine 只把 L2/L3 规则登记为 deferredRules，却没有触发点，
// 导致「隐藏元素 / 透明 / 移除交互」这类规则永远不生效。这里在 UIView 的
// didMoveToSuperview 上做一次廉价匹配（仅在目标 App 且存在规则时执行）。
//
// 2.3.87：补 didMoveToWindow。弹窗 / 浮层广告常常先在离屏状态把整棵子树建好，
// 再一次性 addSubview 到 UIWindow；子视图的 didMoveToSuperview 发生在 window
// 仍为 nil 时，带 windowClass 的精确规则会被 matchesView: 拒绝，之后整窗挂载
// 只会给子树发 didMoveToWindow，规则就永远漏掉（典型如任务完成弹窗里残留的
// 白色广告底座 UIView）。入窗时整棵子树都会收到 didMoveToWindow，在这里补一次
// 匹配；只处理 self.window != nil（离窗不处理），守卫与 didMoveToSuperview 一致。
%group FLEXingRules
%hook UIView
- (void)didMoveToSuperview {
    %orig;

    if (!flexpatchRulesActive || self.superview == nil) {
        return;
    }
    FLEXingViewEngine *engine = [FLEXingViewEngine sharedEngine];
    if (!engine.hasDeferredRules) {
        return;
    }
    [engine applyDeferredRulesToView:self];
}

- (void)didMoveToWindow {
    %orig;

    if (!flexpatchRulesActive || self.window == nil) {
        return;
    }
    FLEXingViewEngine *engine = [FLEXingViewEngine sharedEngine];
    if (!engine.hasDeferredRules) {
        return;
    }
    [engine applyDeferredRulesToView:self];
}
%end
%end // FLEXingRules

// 两组钩子的唯一安装入口（幂等）。%ctor 在准入门禁之后调用；运行中才授权 / 才载入
// FLEX 的进程由 FLEXingSetPatchRulesActive / FLEXingLazyLoadController 补调。
static void FLEXingInstallFLEXUIHooksOnce(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    %init(FLEXingUI);
}

static void FLEXingInstallRuleViewHooksOnce(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    %init(FLEXingRules);
}

%ctor {
    currentBundleIdentifier = NSBundle.mainBundle.bundleIdentifier ?: @"";

    // ─── 第一道闸（1.7.31，审查 F1-3）：分享扩展 / 分享面板宿主 / 系统 XPC 服务 /
    // 远程视图宿主 / FLEXingManager 自身 —— 立刻退出，不写 trace、不读共享偏好、
    // 不 dlopen libFLEX。
    // Logos 钩子现在全在 %group 里、由本 %ctor 在准入门禁之后才 %init，
    // 这里先行返回即保证进程内零钩子、零 IO。
    if (FLEX4BetaIsShareServiceProcess()) {
        return;
    }

    FLEXingTraceLaunch(@"ctor.reached",
        [NSString stringWithFormat:@"exec=%@ bundlePath=%@ mainExec=%@ launch=%@",
            NSProcessInfo.processInfo.arguments.firstObject ?: @"",
            NSBundle.mainBundle.bundlePath ?: @"",
            NSBundle.mainBundle.executablePath ?: @"",
            FLEXingCurrentLaunchID()]);

    // Manager 的 bundle id 已在 FLEXingProcessBundleIdentifierLooksUnsafe 里（上面已早退），
    // 这里保留一道兜底：救援控制台必须零注入副作用。
    if (isFLEXingManagerProcess()) {
        // 1.9.16：启动结论（供管理 App「注入诊断」页按 App 汇总，清晰判断注入成败）。
        FLEXingTraceLaunch(@"launch.summary", @"已跳过：FLEXing 管理 App 自身进程");
        FLEXingTraceLaunchResult(@"manager", 0, 0, 0, 0, 0);
        HBLogInfo(@"FLEXing: Skipping manager app process.");
        return;
    }

    BOOL likelyUIProcess = isLikelyUIProcess();
    FLEXingTraceLaunch(@"guard.process",
        [NSString stringWithFormat:@"likelyUI=%@ bundle=%@",
            likelyUIProcess ? @"YES" : @"NO", currentBundleIdentifier]);
    if (!likelyUIProcess) {
        FLEXingTraceLaunch(@"skip.non-ui", @"isLikelyUIProcess() returned NO.");
        // 1.9.16：非 UI 进程（后台服务 / 扩展 / XPC）不装规则，给一句清晰结论。
        FLEXingTraceLaunch(@"launch.summary", @"已跳过：非 UI 进程（后台服务 / 扩展 / XPC 等）");
        FLEXingTraceLaunchResult(@"non_ui", 0, 0, 0, 0, 0);
        HBLogInfo(@"FLEXing: Skipping non-app process %@.", currentBundleIdentifier.length ? currentBundleIdentifier : NSProcessInfo.processInfo.processName);
        return;
    }

    BOOL springBoardProcess = isSpringBoardProcess();
    currentBundleAllowsFLEX = springBoardProcess || FLEXingIsBundleEnabled(currentBundleIdentifier);
    currentBundleShouldAutoShow = FLEXingShouldAutoShowBundle(currentBundleIdentifier);

    // 1.7.28：补丁准入从「默认 YES」改成「必须显式授权」。
    // FLEXingIsPatchesEnabled 对 Applications 里没有条目的 bundle 返回 YES，
    // 会让每个被注入的 UIKit 进程都跑完整规则安装链（后台全类表扫描、
    // hook、通知监听），哪怕用户从没在「应用加载」里勾选过它、也没有规则。
    // 现在未登记 = 未授权，下面的 skip.disabled 分支会让 %ctor 直接 return，
    // 连 libFLEX 都不 dlopen。SpringBoard / 备用跳过仍按原样放行。
    BOOL currentBundleAllowsPatches =
        springBoardProcess ||
        FLEXingIsBundleAdmittedForPatches(currentBundleIdentifier);
    // 「启动广告备用跳过」是独立开关：用户可能只为某 App 打开它而关掉 FLEX UI
    // 与规则。此时下面这道门禁会直接 return，installer 根本不被调用，而 watcher
    // 位于 installForCurrentBundle 最开头——错过启动窗口等于功能完全不运行。
    BOOL currentBundleAllowsAdSkipFallback =
        FLEXingIsAdSkipFallbackEnabledForBundle(currentBundleIdentifier);

    FLEXingTraceLaunch(@"settings",
        [NSString stringWithFormat:@"prefs=%@ exists=%@ enabled=%@ patches=%@ admitted=%@ admitReason=%@ autoShow=%@ adSkipFallback=%@",
            FLEXingPreferencesPath(),
            [[NSFileManager defaultManager] fileExistsAtPath:FLEXingPreferencesPath()] ? @"YES" : @"NO",
            FLEXingIsBundleEnabled(currentBundleIdentifier) ? @"YES" : @"NO",
            FLEXingIsPatchesEnabled(currentBundleIdentifier) ? @"YES" : @"NO",
            FLEXingIsBundleAdmittedForPatches(currentBundleIdentifier) ? @"YES" : @"NO",
            FLEXingPatchesAdmissionReason(currentBundleIdentifier),
            FLEXingShouldAutoShowBundle(currentBundleIdentifier) ? @"YES" : @"NO",
            currentBundleAllowsAdSkipFallback ? @"YES" : @"NO"]);
    if (!currentBundleAllowsFLEX && !currentBundleAllowsPatches) {
        if (currentBundleAllowsAdSkipFallback) {
            // 只开备用跳过：不加载 FLEX UI、不装规则、不改 flexpatchRulesActive，
            // 仅在进程最早期同步调一次 installer，把 watcher + 事件钩子武装起来。
            FLEXingTraceLaunch(@"adskip.ctor.only",
                [NSString stringWithFormat:@"%@ processElapsed=%.2f",
                 currentBundleIdentifier, FLEXingProcessElapsedSinceLaunch()]);
            [[FLEXingRuleInstaller sharedInstaller] installForCurrentBundle];
            return;
        }
        FLEXingTraceLaunch(@"skip.disabled", @"Neither FLEX UI nor patches are enabled for this bundle.");
        // 1.9.16：未启用 → 热重载监听器不会注册，保存规则自然没反应，诊断页直接点明。
        FLEXingTraceLaunch(@"launch.summary", @"已跳过：该 App 未启用 FLEX 且未启用去广告 / Hook 规则");
        FLEXingTraceLaunchResult(@"not_enabled", 0, 0, 0, 0, 0);
        HBLogInfo(@"FLEXing: Disabled for %@. Enable FLEX or patches for this app and restart it.", currentBundleIdentifier);
        return;
    }

    // ─── 准入已过：此时才装 Logos 钩子（F1-2）──────────────────────────────────
    // FLEX UI 组覆盖窗口手势 / 状态栏入口 / sheet / FLEX 窗口外观（含 FLEXingLazyLoadController
    // 运行中延迟载入 FLEX 的路径 —— 那条路径只会从下面或 installForCurrentBundle 启动）；
    // 规则组覆盖 L2/L3 热路径（运行中才生效时由 FLEXingSetPatchRulesActive 兜底补装）。
    FLEXingInstallFLEXUIHooksOnce();
    FLEXingInstallRuleViewHooksOnce();

#if TARGET_OS_SIMULATOR
    NSString *standardPath = realPath(@"/Library/MobileSubstrate/DynamicLibraries/libFLEX.dylib");
    NSString *reflexPath =   realPath(@"/Library/MobileSubstrate/DynamicLibraries/libreflex.dylib");
#else
    NSString *standardPath = ROOT_PATH_NS(@"/Library/MobileSubstrate/DynamicLibraries/libFLEX.dylib");
    NSString *reflexPath =   ROOT_PATH_NS(@"/Library/MobileSubstrate/DynamicLibraries/libreflex.dylib");
#endif
    NSFileManager *disk = NSFileManager.defaultManager;
    NSString *libflex = nil;
    NSString *libreflex = nil;
    void *handle = nil;

    if ([disk fileExistsAtPath:standardPath]) {
        libflex = standardPath;
        if ([disk fileExistsAtPath:reflexPath]) {
            libreflex = reflexPath;
        }
    } else {
        // Check if libFLEX resides in the same folder as me
        NSString *executablePath = NSProcessInfo.processInfo.arguments[0];
        NSString *whereIam = executablePath.stringByDeletingLastPathComponent;
        NSString *possibleFlexPath = [whereIam stringByAppendingPathComponent:@"Frameworks/libFLEX.dylib"];
        NSString *possibleReflexPath = [whereIam stringByAppendingPathComponent:@"Frameworks/libreflex.dylib"];
        if ([disk fileExistsAtPath:possibleFlexPath]) {
            libflex = possibleFlexPath;
            if ([disk fileExistsAtPath:possibleReflexPath]) {
                libreflex = possibleReflexPath;
            }
        } else {
            // libFLEX 不在时静默跳过，启动 trace 已记录 skip.no-libflex。
        }
    }

    FLEXingTraceLaunch(libflex ? @"libflex.found" : @"skip.no-libflex",
        [NSString stringWithFormat:@"standard=%@ exists=%@ chosen=%@ reflex=%@",
            standardPath,
            [[NSFileManager defaultManager] fileExistsAtPath:standardPath] ? @"YES" : @"NO",
            libflex ?: @"(none)", libreflex ?: @"(none)"]);
    if (libflex) {
        // Hey Snapchat / Snap Inc devs,
        // This is so users don't get their accounts locked.
        BOOL snapchatApp = isSnapchatApp();

        if (likelyUIProcess && !snapchatApp && currentBundleAllowsFLEX) {
            // 旧版 FlexPatch 自动开启网络监控时，FLEX 会把 enableOnLaunch=YES 写进
            // 宿主自己的 NSUserDefaults。仅删除我们的调用无法撤销它，FLEX +load
            // 仍会自动装网络钩子。升级后一次性清掉遗留状态；之后用户手动开关不受影响。
            NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
            static NSString * const resetKey = @"FlexPatchLegacyNetworkAutoEnableResetV1";
            if (![defaults boolForKey:resetKey]) {
                [defaults setBool:NO forKey:@"com.flex.FLEXNetworkObserver.enableOnLaunch"];
                [defaults setBool:YES forKey:resetKey];
                FLEXingTraceLaunch(@"network.legacy-autorun.reset", @"cleared before libFLEX load");
            }
            handle = dlopen(libflex.UTF8String, RTLD_LAZY);
            
            if (libreflex) {
                dlopen(libreflex.UTF8String, RTLD_NOW);
            }

            FLEXingTraceLaunch(handle ? @"libflex.dlopen.ok" : @"libflex.dlopen.failed",
                [NSString stringWithFormat:@"path=%@ handle=%@", libflex ?: @"", handle ? @"OK" : @"NULL"]);
            HBLogInfo(@"FLEXing: Initialized for %@", currentBundleIdentifier);

            NSString *savedAdjustments = FLEXingAdjustmentsForBundle(currentBundleIdentifier);
            if (savedAdjustments.length > 0) {
                HBLogInfo(@"FLEXing: Saved adjustments for %@: %@", currentBundleIdentifier, savedAdjustments);
            }
        }
    }

    // 1.7.31（审查 F1-8）：FLEX 被别的 tweak 预先加载过时，也要尊重本 App 的「启用 FLEX」
    // 开关 —— 否则用户只开了补丁、关了 FLEX UI 的 App 照样初始化 manager、注册手势。
    if ((handle || flexAlreadyLoaded()) && currentBundleAllowsFLEX) {
        // FLEXing.dylib itself does not hard-link against libFLEX.dylib,
        // instead libFLEX.dylib provides getters for the relevant class
        // objects so that it can be updated independently of THIS tweak.
            FLXGetManager = (id(*)())dlsym(handle, "FLXGetManager");
            FLXRevealSEL = (SEL(*)())dlsym(handle, "FLXRevealSEL");
            FLXWindowClass = (Class(*)())dlsym(handle, "FLXWindowClass");

            FLEXingTraceLaunch(@"flex.symbols",
            [NSString stringWithFormat:@"getManager=%@ revealSEL=%@ windowClass=%@",
                FLXGetManager ? @"OK" : @"NULL", FLXRevealSEL ? @"OK" : @"NULL", FLXWindowClass ? @"OK" : @"NULL"]);
        if (FLXGetManager && FLXRevealSEL) {
            manager = FLXGetManager();
            show = FLXRevealSEL();

            FLEXingWindowsWithGestures();
            initialized = YES;

            // FlexPatch：启动新模块（规则安装、FLEX入口注册、延迟加载、启动守卫）
            FLEXingBootstrapNewModules(currentBundleIdentifier, manager);
        }
    }

    FLEXingTraceLaunch(@"ctor.done",
        [NSString stringWithFormat:@"initialized=%@ manager=%@ show=%@ flexImage=%@",
            initialized ? @"YES" : @"NO", manager ? @"OK" : @"nil", show ? @"OK" : @"nil",
            (handle || flexAlreadyLoaded()) ? @"YES" : @"NO"]);

    // 未勾选「启用 FLEX」时不会 dlopen libFLEX（initialized 保持 NO），但只要
    // 「去广告 / Hook 规则」开着，规则仍要安装生效：走一条不依赖 FLEX 的规则路径。
    if (!initialized && currentBundleAllowsPatches) {
        [[FLEXingRuleInstaller sharedInstaller] installForCurrentBundle];
        // 同上：装载结果决定热路径要不要开，而不是「走到这里就开」。
        flexpatchRulesActive = FLEXingRulesShouldBeActiveForBundle(currentBundleIdentifier);
        if (flexpatchRulesActive) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                for (UIWindow *window in UIApplication.sharedApplication.windows) {
                    FLEXingApplyDeferredRulesToViewTree(window);
                }
            });
        }
        HBLogInfo(@"[FlexPatch] 未启用 FLEX UI，已按补丁开关安装规则（%@）", currentBundleIdentifier);
    }

    // 备用跳过是独立路径：上面的 FLEX / 规则分支之外（例如勾了 FLEX UI 但 libFLEX
    // 没加载成功且规则未开），只要本 App 开了备用跳过，也要确保 installer 被调用
    // 一次把 watcher 武装起来（installer 内部幂等，前面已走过不会重复执行）。
    if (currentBundleAllowsAdSkipFallback) {
        [[FLEXingRuleInstaller sharedInstaller] installForCurrentBundle];
    }

#if TARGET_OS_SIMULATOR
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!isFLEXingManagerProcess() && initialized && manager && show) {
            [manager performSelector:show];
        }
    });
#endif
}

// ─── FLEX 视图选择器：选中元素后一键添加规则 ─────────────────────────────────
// FLEX 是在运行时 dlopen 进来的，Logos 的 %hook 在 tweak 加载时找不到
// FLEXExplorerViewController，所以这里在 FLEX 载入之后用 runtime 动态挂 hook。
// 只做前置声明 + KVC，避免与 FLEX 自己的类声明冲突。
@class FLEXExplorerViewController;

// 类名以 FLEXing 开头，会被 FLEX 的 skippedViewPredicate 排除，不会被当成可选元素。
@interface FLEXingQuickAddButton : UIButton
@end

@implementation FLEXingQuickAddButton
@end

static const void *FLEXingQuickAddButtonKey = &FLEXingQuickAddButtonKey;

static UIView *FLEXingExplorerSelectedView(id explorer) {
    @try {
        id value = [explorer valueForKey:@"selectedView"];
        return [value isKindOfClass:[UIView class]] ? value : nil;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static void FLEXingLayoutQuickAddButton(UIView *hostView, UIButton *button) {
    if (!hostView || !button || button.hidden) {
        return;
    }
    CGFloat width = MAX([button sizeThatFits:CGSizeMake(CGFLOAT_MAX, 32.0)].width + 24.0, 112.0);
    CGFloat top = hostView.safeAreaInsets.top + 10.0;
    button.frame = CGRectMake(CGRectGetWidth(hostView.bounds) - width - 12.0, top, width, 32.0);
}

static void FLEXingRefreshQuickAddButton(id explorer) {
    UIViewController *host = (UIViewController *)explorer;
    UIView *hostView = [host view];
    if (!hostView) {
        return;
    }

    UIButton *button = objc_getAssociatedObject(explorer, FLEXingQuickAddButtonKey);
    if (!FLEXingExplorerSelectedView(explorer)) {
        button.hidden = YES;
        return;
    }

    if (!button) {
        button = [FLEXingQuickAddButton buttonWithType:UIButtonTypeSystem];
        button.backgroundColor = [UIColor colorWithRed:0.0 green:0.48 blue:1.0 alpha:0.92];
        [button setTitle:@"＋ 添加到规则" forState:UIControlStateNormal];
        [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        button.layer.cornerRadius = 16.0;
        button.clipsToBounds = YES;
        // 不自己接收点击：FLEX 的选中手势挂在 explorer.view 上，按钮接管会与手势
        // 抢触摸。这里只做“视觉按钮”，点击由 handleSelectionTap: 的 hook 判断坐标处理。
        button.userInteractionEnabled = NO;
        // 旋转/尺寸变化时保持右上角，无需再 hook 布局方法。
        button.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
        objc_setAssociatedObject(explorer, FLEXingQuickAddButtonKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [hostView addSubview:button];
    }

    button.hidden = NO;
    [hostView bringSubviewToFront:button];
    FLEXingLayoutQuickAddButton(hostView, button);
}

static IMP FLEXingOrigSetSelectedView = NULL;
static IMP FLEXingOrigHandleSelectionTap = NULL;

static void FLEXingSetSelectedViewHook(id self, SEL _cmd, id selectedView) {
    if (FLEXingOrigSetSelectedView) {
        ((void (*)(id, SEL, id))FLEXingOrigSetSelectedView)(self, _cmd, selectedView);
    }
    FLEXingRefreshQuickAddButton(self);
}

// 点击落在「＋ 添加到规则」上时，用当前选中元素直接弹快捷菜单，
// 不再把这次点击当成“选择元素”。
static void FLEXingHandleSelectionTapHook(id self, SEL _cmd, UITapGestureRecognizer *tapGR) {
    UIViewController *host = (UIViewController *)self;
    UIButton *button = objc_getAssociatedObject(self, FLEXingQuickAddButtonKey);

    if (tapGR.state == UIGestureRecognizerStateRecognized) {
        CGPoint point = [tapGR locationInView:[host view]];
        BOOL onQuickAddButton = (button && !button.hidden && CGRectContainsPoint(button.frame, point));
        if (!onQuickAddButton) {
            // 记录用户点选视图的屏幕位置：WKCompositingView 以下的广告是 DOM，
            // 后续「探测网页广告」靠这个坐标做 elementFromPoint 才能命中真实广告元素。
            CGPoint screenPoint = [[host view] convertPoint:point toView:nil];
            if (screenPoint.x >= 0 && screenPoint.y >= 0) {
                [FLEXingRuleBridge sharedBridge].lastSelectionScreenPoint = screenPoint;
            }
        } else {
            UIView *selectedView = FLEXingExplorerSelectedView(self);
            if (selectedView) {
                [[FLEXingRuleBridge sharedBridge] presentQuickAddForView:selectedView host:host];
            }
            return;
        }
    }

    if (FLEXingOrigHandleSelectionTap) {
        ((void (*)(id, SEL, id))FLEXingOrigHandleSelectionTap)(self, _cmd, tapGR);
    }
}

// 必须在 libFLEX.dylib 载入之后调用（见 FLEXingBootstrapNewModules）。

/// 给 cls **自身**装实例方法钩子，绝不改到父类（1.7.31，审查 F2-8）。
/// class_getInstanceMethod 可能返回父类上的 Method：FLEX 升级后若
/// FLEXExplorerViewController 不再自己实现这个选择器，直接 setImplementation 会改到
/// 父类（UIViewController 一级），波及全 App。所以先 class_addMethod：
///   · 成功 = 本类原本没有自己的实现 → 新增零波及，原实现取父类链上的（没有则 NULL，钩子里跳过）；
///   · 失败 = 本类已有实现 → 此时拿到的 Method 一定属于本类，替换即安全。
static BOOL FLEXingReplaceOwnInstanceMethod(Class cls, SEL sel, IMP hook, const char *typeEncoding, IMP *outOrig) {
    if (!cls || !sel || !hook) return NO;
    if (class_addMethod(cls, sel, hook, typeEncoding)) {
        Class superclass = class_getSuperclass(cls);
        Method inherited = superclass ? class_getInstanceMethod(superclass, sel) : NULL;
        if (outOrig) *outOrig = inherited ? method_getImplementation(inherited) : NULL;
        return YES;
    }
    Method own = class_getInstanceMethod(cls, sel);
    if (!own) return NO;
    if (outOrig) *outOrig = method_getImplementation(own);
    method_setImplementation(own, hook);
    return YES;
}

static void FLEXingInstallExplorerQuickAddHook(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class explorerClass = objc_getClass("FLEXExplorerViewController");
        if (!explorerClass) {
            HBLogInfo(@"[FlexPatch] FLEXExplorerViewController 未找到，跳过快捷添加按钮");
            return;
        }

        FLEXingReplaceOwnInstanceMethod(explorerClass, @selector(setSelectedView:),
                                        (IMP)FLEXingSetSelectedViewHook, "v@:@",
                                        &FLEXingOrigSetSelectedView);
        FLEXingReplaceOwnInstanceMethod(explorerClass, NSSelectorFromString(@"handleSelectionTap:"),
                                        (IMP)FLEXingHandleSelectionTapHook, "v@:@",
                                        &FLEXingOrigHandleSelectionTap);

        HBLogInfo(@"[FlexPatch] 已挂载 FLEX 视图选择器快捷添加按钮");
    });
}

// ─── FLEX 类详情：顶部「全部 / 方法」筛选 ────────────────────────────────────
// 类详情页（SHORTCUTS / IVARS / METHODS / CLASS METHODS）的导航标题就是类名，
// 名字一长，右侧再加按钮很难点到。这里直接把导航标题换成「全部 | 方法」分段控件：
// 默认「全部」保持原显示效果，切到「方法」只保留原列表里的实例方法 / 类方法分区。
// 与批量添加按钮一样，FLEX 是运行时 dlopen 的，只能在载入后用 runtime 挂 hook。

static const void *FLEXingExplorerFilterModeKey = &FLEXingExplorerFilterModeKey;
static const void *FLEXingExplorerFilterControlKey = &FLEXingExplorerFilterControlKey;
static const void *FLEXingExplorerFilterTargetKey = &FLEXingExplorerFilterTargetKey;

static IMP gFLEXingOrigExplorerViewDidLoad = NULL;
static IMP gFLEXingOrigExplorerMakeSections = NULL;

// FLEXMetadataKind：1 Properties / 2 ClassProperties / 3 Ivars /
// 4 Methods / 5 ClassMethods / 6 ClassHierarchy / 7 Protocols / 8 Other
static const NSInteger FLEXingMetadataKindMethods = 4;
static const NSInteger FLEXingMetadataKindClassMethods = 5;

static NSArray *FLEXingExplorerFilteredSections(id explorer, NSArray *sections) {
    if (![sections isKindOfClass:[NSArray class]]) return @[];
    NSInteger mode = [objc_getAssociatedObject(explorer, FLEXingExplorerFilterModeKey) integerValue];
    if (mode != 1) return sections;

    SEL kindSel = NSSelectorFromString(@"metadataKind");
    NSMutableArray *result = [NSMutableArray array];
    for (id section in sections) {
        if (![NSStringFromClass([section class]) isEqualToString:@"FLEXMetadataSection"]) continue;
        if (![section respondsToSelector:kindSel]) continue;
        IMP imp = [section methodForSelector:kindSel];
        NSInteger kind = ((NSInteger (*)(id, SEL))imp)(section, kindSel);
        if (kind == FLEXingMetadataKindMethods || kind == FLEXingMetadataKindClassMethods) {
            [result addObject:section];
        }
    }
    return result.copy;
}

static NSArray *FLEXingExplorerMakeSectionsHook(id self, SEL _cmd) {
    NSArray *sections = gFLEXingOrigExplorerMakeSections
        ? ((NSArray *(*)(id, SEL))gFLEXingOrigExplorerMakeSections)(self, _cmd) : @[];
    return FLEXingExplorerFilteredSections(self, sections);
}

/// 切换分段：重建一次分区（FLEX 只在初始化时调用 makeSections），再刷新表格。
static void FLEXingExplorerApplyFilterMode(id explorer, NSInteger mode) {
    objc_setAssociatedObject(explorer, FLEXingExplorerFilterModeKey, @(mode),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SEL sel = NSSelectorFromString(@"makeSections");
    if (![explorer respondsToSelector:sel]) return;
    IMP imp = class_getMethodImplementation([explorer class], sel);
    if (!imp) return;
    NSArray *sections = ((NSArray *(*)(id, SEL))imp)(explorer, sel);
    @try {
        [explorer setValue:sections forKey:@"allSections"];
    } @catch (__unused NSException *exception) {
        return;
    }
    NSUInteger oldCount = sections.count;
    id table = nil;
    @try {
        table = [explorer valueForKey:@"tableView"];
    } @catch (__unused NSException *exception) {
        table = nil;
    }
    if ([table isKindOfClass:[UITableView class]]) {
        [(UITableView *)table reloadData];
    }
    HBLogInfo(@"[FlexPatch] 类详情筛选 mode=%ld 分区 %lu -> %lu",
              (long)mode, (unsigned long)oldCount, (unsigned long)sections.count);
}

@interface FLEXingExplorerFilterTarget : NSObject
@property (nonatomic, weak) UIViewController *host;
@end

@implementation FLEXingExplorerFilterTarget
- (void)filterChanged:(UISegmentedControl *)sender {
    UIViewController *host = self.host;
    if (!host) return;
    FLEXingExplorerApplyFilterMode(host, sender.selectedSegmentIndex);
}
@end

static void FLEXingExplorerViewDidLoadHook(id self, SEL _cmd) {
    if (gFLEXingOrigExplorerViewDidLoad) {
        ((void (*)(id, SEL))gFLEXingOrigExplorerViewDidLoad)(self, _cmd);
    }

    if (![self isKindOfClass:[UIViewController class]]) return;
    if (objc_getAssociatedObject(self, FLEXingExplorerFilterControlKey)) return;

    UIViewController *host = (UIViewController *)self;
    UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:@[@"全部", @"方法"]];
    control.selectedSegmentIndex = 0;
    control.tintColor = FLEXingUIAccentColor();

    FLEXingExplorerFilterTarget *target = [FLEXingExplorerFilterTarget new];
    target.host = host;
    [control addTarget:target
                action:@selector(filterChanged:)
      forControlEvents:UIControlEventValueChanged];

    objc_setAssociatedObject(self, FLEXingExplorerFilterTargetKey, target,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, FLEXingExplorerFilterControlKey, control,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    host.navigationItem.titleView = control;
}

static void FLEXingInstallExplorerFilterHook(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class explorerClass = objc_getClass("FLEXObjectExplorerViewController");
        if (!explorerClass) {
            HBLogInfo(@"[FlexPatch] FLEXObjectExplorerViewController 未找到，跳过类详情筛选");
            return;
        }
        FLEXingReplaceOwnInstanceMethod(explorerClass, @selector(viewDidLoad),
                                        (IMP)FLEXingExplorerViewDidLoadHook, "v@:",
                                        &gFLEXingOrigExplorerViewDidLoad);
        FLEXingReplaceOwnInstanceMethod(explorerClass, NSSelectorFromString(@"makeSections"),
                                        (IMP)FLEXingExplorerMakeSectionsHook, "@@:",
                                        &gFLEXingOrigExplorerMakeSections);
        HBLogInfo(@"[FlexPatch] 已挂载类详情「全部 / 方法」筛选");
    });
}

// ─── FLEX 窗口：顶部安全区兜底 / 被抢 key 后夺回 ─────────────────────────────
static IMP gFLEXingOrigFLEXWindowSafeAreaInsets = NULL;
static IMP gFLEXingOrigFLEXWindowCanBecomeKey = NULL;
static IMP gFLEXingOrigFLEXWindowPrivateCanBecomeKey = NULL;

static UIEdgeInsets FLEXingFLEXWindowSafeAreaInsetsHook(id self, SEL _cmd) {
    UIEdgeInsets insets = gFLEXingOrigFLEXWindowSafeAreaInsets
        ? ((UIEdgeInsets (*)(id, SEL))gFLEXingOrigFLEXWindowSafeAreaInsets)(self, _cmd)
        : UIEdgeInsetsZero;
    // 正常情况（FLEX 窗口是 key）顶部已经有状态栏高度，直接返回，布局热路径零开销。
    if (insets.top >= 20.0) return insets;

    CGFloat required = FLEXingRequiredTopSafeInsetForFLEXWindow((UIWindow *)self);
    if (required <= insets.top + 0.5) return insets;

    CGFloat original = insets.top;
    insets.top = required;
    static CGFloat lastOriginal = -1;
    if (lastOriginal < 0 || original < lastOriginal - 0.5 || original > lastOriginal + 0.5) {
        lastOriginal = original;
        FLEXingTraceLaunch(@"flex.safearea.fixed",
            [NSString stringWithFormat:@"top=%.1f→%.1f key=%@ level=%.0f",
                (double)original, (double)required,
                [(UIWindow *)self isKeyWindow] ? @"YES" : @"NO",
                (double)((UIWindow *)self).windowLevel]);
    }
    return insets;
}

static BOOL FLEXingFLEXWindowCanBecomeKeyHook(id self, SEL _cmd) {
    UIWindow *window = (UIWindow *)self;
    // 展示工具页期间必须允许成为 key：宿主抢走 key 后 FLEXWindow.resignKeyWindow
    // 会清空 previousKeyWindow，delegate 的判定随之变成 NO，之后再也夺不回 key。
    if (!window.isHidden && window.rootViewController.presentedViewController) return YES;
    return gFLEXingOrigFLEXWindowCanBecomeKey
        ? ((BOOL (*)(id, SEL))gFLEXingOrigFLEXWindowCanBecomeKey)(self, _cmd) : YES;
}

static BOOL FLEXingFLEXWindowPrivateCanBecomeKeyHook(id self, SEL _cmd) {
    UIWindow *window = (UIWindow *)self;
    if (!window.isHidden && window.rootViewController.presentedViewController) return YES;
    return gFLEXingOrigFLEXWindowPrivateCanBecomeKey
        ? ((BOOL (*)(id, SEL))gFLEXingOrigFLEXWindowPrivateCanBecomeKey)(self, _cmd) : YES;
}

static void FLEXingInstallFLEXWindowLayoutHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class flexWindowClass = objc_getClass("FLEXWindow");
        if (!flexWindowClass) {
            HBLogInfo(@"[FlexPatch] FLEXWindow 未找到，跳过面板顶部安全区修复");
            return;
        }

        // FLEXWindow 在 +initialize 里用 class_addMethod 补 `_canAffectStatusBarAppearance` /
        // `_canBecomeKeyWindow` 两个私有方法，先发一条消息把 +initialize 触发掉，
        // 才能把这两个实现一起换掉。
        [(id)flexWindowClass class];

        Method safeArea = class_getInstanceMethod([UIWindow class], @selector(safeAreaInsets));
        FLEXingReplaceOwnInstanceMethod(flexWindowClass, @selector(safeAreaInsets),
                                        (IMP)FLEXingFLEXWindowSafeAreaInsetsHook,
                                        safeArea ? method_getTypeEncoding(safeArea) : "{UIEdgeInsets=dddd}@:",
                                        &gFLEXingOrigFLEXWindowSafeAreaInsets);

        Method canBecomeKey = class_getInstanceMethod([UIWindow class], @selector(canBecomeKeyWindow));
        const char *canBecomeKeyTypes = canBecomeKey ? method_getTypeEncoding(canBecomeKey) : "B@:";
        FLEXingReplaceOwnInstanceMethod(flexWindowClass, @selector(canBecomeKeyWindow),
                                        (IMP)FLEXingFLEXWindowCanBecomeKeyHook, canBecomeKeyTypes,
                                        &gFLEXingOrigFLEXWindowCanBecomeKey);
        FLEXingReplaceOwnInstanceMethod(flexWindowClass, NSSelectorFromString(@"_canBecomeKeyWindow"),
                                        (IMP)FLEXingFLEXWindowPrivateCanBecomeKeyHook, canBecomeKeyTypes,
                                        &gFLEXingOrigFLEXWindowPrivateCanBecomeKey);

        HBLogInfo(@"[FlexPatch] 已挂载 FLEX 窗口顶部安全区修复");
    });
}

