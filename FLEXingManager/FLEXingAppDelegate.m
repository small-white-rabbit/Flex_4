//
//  FLEXingAppDelegate.m
//  FLEXingManager
//

#import "FLEXingAppDelegate.h"
#import "FLEXingDesignSystem.h"
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import "FLEXingTabBarController.h"
#import "FLEXingCIContextGuard.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Shared/FLEXingAdMemory.h"

// 注入侧把规则写进目标 App 自己的沙盒后只会发 Darwin 通知；本 App 收到就立即导入，
// 有新增时再广播 App 内通知，让首页 / 测试台 / App 详情页自动刷新（无需手动下拉）。
// 本进程写盘 → Darwin 通知 → 再次导入，会形成自激回路：导入读到的容器镜像比刚写的
// 共享文件旧，容易把启停改回旧值。用一个短时间窗识别「自己写的回声」。
static BOOL FLEXingManagerSyncDeferred = NO;

static void FLEXingManagerSyncRulesFromContainers(void) {
    [FLEXingRuleStore syncRulesInBackgroundWithCompletion:^(NSUInteger imported) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetLocalCenter(),
                                             (__bridge CFStringRef)FLEXingManagerRulesDidSyncNotification,
                                             NULL, NULL, YES);
    }];
}

/// 广告类族记忆已改成跨 App 的公共资料库：管理 App 启动 / 回前台时把各 App 容器里
/// 学到的强标识广告类汇总进共享公共库文件（注入 App 只读，不碰共享配置）。
static void FLEXingManagerSyncAdMemoryPublicLibrary(void) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        FLEXingAdMemorySyncPublicLibrary();
    });
}

static void FLEXingManagerRulesChangedCallback(CFNotificationCenterRef center,
                                               void *observer,
                                               CFStringRef name,
                                               const void *object,
                                               CFDictionaryRef userInfo) {
    // 1.5 秒内本进程刚写过盘：这条通知大概率是自己发出的回声，直接同步会立刻又触发
    // 一次全量容器导入（表现为「关闭全部没反应 / 切页后又全打开了」）。
    // 但不能丢掉通知——其它进程可能刚好也写了规则，所以延后到时间窗结束再同步一次。
    CFTimeInterval sinceLocalWrite = CFAbsoluteTimeGetCurrent() - [FLEXingRuleStore lastRuleWriteTime];
    if (sinceLocalWrite >= 0 && sinceLocalWrite < 1.5) {
        if (FLEXingManagerSyncDeferred) return;
        FLEXingManagerSyncDeferred = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            FLEXingManagerSyncDeferred = NO;
            FLEXingManagerSyncRulesFromContainers();
        });
        return;
    }
    // 容器扫描放到串行后台队列，完成后再回主线程通知页面刷新，避免切前台卡住。
    FLEXingManagerSyncRulesFromContainers();
}

// 未捕获异常的落盘：管理 App 里「分享面板点『更多』闪退」这类现场，系统只会给一段
// 崩溃日志，用户很难捞。这里把异常名 / reason / 前几帧调用栈写进启动 trace，
// 便于后续排查。
static void FLEXingManagerUncaughtExceptionHandler(NSException *exception) {
    NSArray<NSString *> *symbols = exception.callStackSymbols ?: @[];
    NSUInteger frameLimit = MIN(symbols.count, (NSUInteger)12);
    NSString *stack = [[symbols subarrayWithRange:NSMakeRange(0, frameLimit)]
                       componentsJoinedByString:@" ⏎ "];
    FLEXingTraceLaunch(@"crash.exception",
                       [NSString stringWithFormat:@"name=%@ reason=%@ stack=%@",
                        exception.name ?: @"", exception.reason ?: @"", stack ?: @""]);
}

@implementation FLEXingAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    NSSetUncaughtExceptionHandler(&FLEXingManagerUncaughtExceptionHandler);

    // 分享面板「更多」闪退的定点修复：本进程拿不到 Metal 设备（IOServiceOpen
    // 开 IOAccelDevice 返回 kIOReturnNotPermitted → CoreImage 回退 EAGL →
    // CI::GLContext 里调空指针）时，让 CIContext 改走软件渲染。
    // 必须在任何 CoreImage / MobileIcons 图标合成之前装好，故放在建窗口之前。
    FLEXingInstallCIContextGuard();

    FLEXingTraceLaunch(@"manager.launch",
                       [NSString stringWithFormat:@"bundle=%@ version=%@",
                        NSBundle.mainBundle.bundleIdentifier ?: @"",
                        [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @""]);

    // P7 路径一致性：FLEXingManager 不硬链 libroothide（否则 dyld 启动崩溃），
    // 改由 FLEXingResolveRootPath 运行时解析 jbroot，与注入侧读写同一份规则。
    // 设置项已合并进本 App：根控制器为四页 Tab（首页 / 测试台 / 导入导出 / 设置）。
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    // 与列表页底色一致，避免启动屏结束到首帧之间闪一下白屏。
    self.window.backgroundColor = FLEXingDSColorBackground();
    self.window.rootViewController = [[FLEXingTabBarController alloc] init];
    [self.window makeKeyAndVisible];

    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)(self),
                                    FLEXingManagerRulesChangedCallback,
                                    (__bridge CFStringRef)FLEXingRulesChangedNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);

    // 先建立共享规则文件：目标 App 容器受沙盒保护读不了，只能靠这份文件同步。
    [FLEXingRuleStore prepareSharedRuleStorage];

    // 启动即 dump，便于和注入侧日志对比定位规则落点。
    // 容器导入与诊断 dump 都可能扫全部 App 容器，放到首帧之后的后台执行，避免拖慢启动。
    void (^registerRuleBundles)(void) = ^{
        NSArray<FLEXingRule *> *localRules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
        NSMutableArray<NSString *> *ruleBundles = [NSMutableArray array];
        for (FLEXingRule *rule in localRules) {
            NSString *bundleID = rule.bundleIdentifier ?: @"";
            if (bundleID.length && ![ruleBundles containsObject:bundleID]) {
                [ruleBundles addObject:bundleID];
            }
        }
        FLEXingRegisterBundlesForPatches(ruleBundles);
    };

    // 1.7.28：注入侧从「默认放行」改成「必须显式授权」。这里做一次性兼容迁移，
    // 把「有规则但 Applications 里没有条目」的 App 补登记为显式授权，
    // 保证升级后用户已有的规则不会突然失效。只补不覆盖，首页另有兜底。
    registerRuleBundles();
    [FLEXingRuleStore syncRulesInBackgroundWithCompletion:^(NSUInteger imported) {
        if (imported > 0) registerRuleBundles();
        CFNotificationCenterPostNotification(CFNotificationCenterGetLocalCenter(),
                                             (__bridge CFStringRef)FLEXingManagerRulesDidSyncNotification,
                                             NULL, NULL, YES);
    }];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [FLEXingRuleStore diagnosticDump];
    });
    FLEXingManagerSyncAdMemoryPublicLibrary();

    // 应用枚举要遍历多个 bundle 目录，首次较慢。启动后在后台预热缓存，
    // 用户点「+」进入应用列表时通常已可直接命中，不再等待扫描。
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [FLEXingAppEnumerator installedApplications];
    });

    // 「用 FLEXing 打开」冷启动：文件 URL 从 launchOptions 进来（此时不会回调
    // application:openURL:options:）。等首帧布局完成后再切页，避免根控制器还没建好。
    NSURL *launchFileURL = launchOptions[UIApplicationLaunchOptionsURLKey];
    if ([launchFileURL isKindOfClass:NSURL.class] && launchFileURL.isFileURL) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self openImportedFileURL:launchFileURL];
        });
    }
    return YES;
}

#pragma mark - 「用 FLEXing 打开」文件

- (void)applicationDidBecomeActive:(UIApplication *)application {
    // 目标 App 在后台学习的新记忆，回到管理 App 时汇总进公共资料库。
    FLEXingManagerSyncAdMemoryPublicLibrary();
}

- (BOOL)application:(UIApplication *)application
            openURL:(NSURL *)url
            options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    if (!url.isFileURL) return NO;
    [self openImportedFileURL:url];
    return YES;
}

/// 文件默认进「导入导出」页的文件导入链路（解析 → 预览 → 勾选写入），
/// 而不是让用户再去分享收件箱里手动找。
- (void)openImportedFileURL:(NSURL *)url {
    if (!url.isFileURL) return;

    // 冷启动时同一个文件可能既出现在 launchOptions 又回调 openURL，
    // 用短时间窗去重，避免一次打开推出两层导入预览。
    static NSString *lastPath = nil;
    static CFAbsoluteTime lastTime = 0;
    NSString *path = url.path ?: @"";
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (path.length && [path isEqualToString:lastPath] && now - lastTime < 2.0) return;
    lastPath = path;
    lastTime = now;

    UIViewController *root = self.window.rootViewController;
    if (![root isKindOfClass:FLEXingTabBarController.class]) return;
    FLEXingTabBarController *tabBar = (FLEXingTabBarController *)root;

    void (^beginImport)(void) = ^{
        // 有弹窗时先收起，否则预览页会推在被遮挡的导航栈里，看起来像「没反应」。
        UIViewController *presented = tabBar.presentedViewController;
        if (presented) {
            [presented dismissViewControllerAnimated:NO completion:^{
                [tabBar openImportForFileURL:url];
            }];
            return;
        }
        [tabBar openImportForFileURL:url];
    };

    // 冷启动 / 从后台唤起时先等激活转场结束再切页推预览，避免布局中间态。
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        beginImport();
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), beginImport);
    }
}

@end
