//
//  FLEXingAppDelegate.m
//  FLEXingManager
//

#import "FLEXingAppDelegate.h"
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import "FLEXingTabBarController.h"
#import "FLEXingCIContextGuard.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"

// 注入侧把规则写进目标 App 自己的沙盒后只会发 Darwin 通知；本 App 收到就立即导入，
// 有新增时再广播 App 内通知，让首页 / 测试台 / App 详情页自动刷新（无需手动下拉）。
static void FLEXingManagerRulesChangedCallback(CFNotificationCenterRef center,
                                               void *observer,
                                               CFStringRef name,
                                               const void *object,
                                               CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUInteger imported = [FLEXingRuleStore importRulesFromApplicationContainers];
        if (imported == 0) {
            // 目标 App 直接写到了共享文件时没有可导入的容器副本，重新读盘即可。
            [[FLEXingRuleStore sharedStore] reloadFromDisk];
        }
        // 无论来源是容器还是共享文件，都让当前页面重新取数。
        // 导入为 0 时不会写文件，因此不会形成通知回环。
        CFNotificationCenterPostNotification(CFNotificationCenterGetLocalCenter(),
                                             (__bridge CFStringRef)FLEXingManagerRulesDidSyncNotification,
                                             NULL, NULL, YES);
    });
}

// 未捕获异常的落盘：管理 App 里「分享面板点『更多』闪退」这类现场，系统只会给一段
// 崩溃日志，用户很难捞。这里把异常名 / reason / 前几帧调用栈写进注入诊断同一条 trace，
// 下次复现后直接打开「设置 → 注入诊断」就能看到原因。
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
    self.window.backgroundColor = UIColor.systemGroupedBackgroundColor;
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
    [FLEXingRuleStore importRulesFromApplicationContainers];
    [FLEXingRuleStore diagnosticDump];

    // 1.7.28：注入侧从「默认放行」改成「必须显式授权」。这里做一次性兼容迁移，
    // 把「有规则但 Applications 里没有条目」的 App 补登记为显式授权，
    // 保证升级后用户已有的规则不会突然失效。只补不覆盖，首页另有兜底。
    // 必须在用户没打开 Manager 直接开目标 App 的场景下也生效，故放在启动时。
    NSArray<FLEXingRule *> *localRules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
    NSMutableArray<NSString *> *ruleBundles = [NSMutableArray array];
    for (FLEXingRule *rule in localRules) {
        NSString *bundleID = rule.bundleIdentifier ?: @"";
        if (bundleID.length && ![ruleBundles containsObject:bundleID]) {
            [ruleBundles addObject:bundleID];
        }
    }
    FLEXingRegisterBundlesForPatches(ruleBundles);

    // 应用枚举要遍历多个 bundle 目录，首次较慢。启动后在后台预热缓存，
    // 用户点「+」进入应用列表时通常已可直接命中，不再等待扫描。
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [FLEXingAppEnumerator installedApplications];
    });
    return YES;
}

@end
