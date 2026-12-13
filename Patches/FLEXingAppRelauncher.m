//
//  FLEXingAppRelauncher.m
//  FlexPatch — 冷启动重启
//

#import "FLEXingAppRelauncher.h"
#import "FLEXingLaunchAdTerminator.h"
#import "Shared/FLEXingConfig.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <unistd.h>
#import <stdlib.h>

static NSTimeInterval gLastRelaunchAt = 0;
static NSString *gLastRelaunchPath = nil;
static NSString *gLastRelaunchError = nil;
static BOOL gRelaunchScheduled = NO;

typedef int (*FLEXingSBSLaunchFn)(CFStringRef identifier, Boolean suspended);

static NSInteger gLSWorkspaceTried = 0;
static NSInteger gLSWorkspaceOK = 0;
static NSInteger gSBSTried = 0;
static NSInteger gSBSOK = 0;

@implementation FLEXingAppRelauncher

+ (BOOL)canRelaunchBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return NO;
    NSString *current = NSBundle.mainBundle.bundleIdentifier ?: @"";
    if (![bundleID isEqualToString:current]) return NO;
#if TARGET_OS_SIMULATOR
    return NO;
#else
    if (gRelaunchScheduled) return NO;
    return YES;
#endif
}

#pragma mark - 路径 1：LSApplicationWorkspace

+ (BOOL)_relaunchViaLSWorkspace:(NSString *)bundleID {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!workspaceClass) {
        gLastRelaunchError = @"LSApplicationWorkspace 不可用";
        return NO;
    }
    gLSWorkspaceTried++;
    id workspace = ((id (*)(id, SEL))objc_msgSend)(workspaceClass, NSSelectorFromString(@"defaultWorkspace"));
    if (!workspace) {
        gLastRelaunchError = @"defaultWorkspace 返回 nil";
        return NO;
    }
    SEL openSel = NSSelectorFromString(@"openApplicationWithBundleID:");
    if (![(NSObject *)workspace respondsToSelector:openSel]) {
        gLastRelaunchError = @"openApplicationWithBundleID: 不存在";
        return NO;
    }
    BOOL opened = NO;
    @try {
        opened = ((BOOL (*)(id, SEL, id))objc_msgSend)(workspace, openSel, bundleID);
    } @catch (NSException *e) {
        gLastRelaunchError = [NSString stringWithFormat:@"openApplication 抛异常：%@", e.reason ?: @"?"];
        return NO;
    }
    if (!opened) {
        gLastRelaunchError = @"openApplication 返回 NO";
        return NO;
    }
    gLSWorkspaceOK++;
    return YES;
}

#pragma mark - 路径 2：SpringBoardServices

+ (BOOL)_relaunchViaSpringBoardServices:(NSString *)bundleID {
    void *handle = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
                          RTLD_LAZY | RTLD_LOCAL);
    if (!handle) {
        gLastRelaunchError = @"SpringBoardServices dlopen 失败";
        return NO;
    }
    FLEXingSBSLaunchFn launch = (FLEXingSBSLaunchFn)dlsym(handle, "SBSLaunchApplicationWithIdentifier");
    if (!launch) {
        dlclose(handle);
        gLastRelaunchError = @"SBSLaunchApplicationWithIdentifier 不存在";
        return NO;
    }
    gSBSTried++;
    int err = launch((__bridge CFStringRef)bundleID, (Boolean)0);
    dlclose(handle);
    if (err != 0) {
        gLastRelaunchError = [NSString stringWithFormat:@"SBSLaunch 返回 %d", err];
        return NO;
    }
    gSBSOK++;
    return YES;
}

#pragma mark - 主流程

+ (BOOL)relaunchBundle:(NSString *)bundleID afterDelay:(NSTimeInterval)delay {
    if (![self canRelaunchBundle:bundleID]) return NO;

    NSString *path = nil;
    if ([self _relaunchViaLSWorkspace:bundleID]) {
        path = @"LSApplicationWorkspace";
    } else if ([self _relaunchViaSpringBoardServices:bundleID]) {
        path = @"SpringBoardServices";
    } else {
        return NO;
    }

    gRelaunchScheduled = YES;
    gLastRelaunchPath = path;
    gLastRelaunchAt = [NSDate date].timeIntervalSince1970;
    NSTimeInterval wait = MAX(0.25, MIN(delay, 2.0));

    FLEXingTraceLaunch(@"adprobe.relaunch", [NSString stringWithFormat:@"path=%@ delay=%.2f", path, wait]);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        // 退出前把钩子收干净：留着「改了一半的 IMP」被杀掉，下次冷启动会看到半装状态。
        FLEXingLaunchAdTerminatorTeardown();
        // _exit 不跑 atexit / 静态析构，避免广告 SDK 的析构路径在退出瞬间抛异常。
        _exit(0);
    });
    return YES;
}

+ (NSDictionary<NSString *, id> *)diagnostics {
    return @{
        @"available": @([self canRelaunchBundle:NSBundle.mainBundle.bundleIdentifier ?: @""]),
        @"lastPath": gLastRelaunchPath ?: @"",
        @"lastAt": @(gLastRelaunchAt),
        @"lastError": gLastRelaunchError ?: @"",
        @"lsTried": @(gLSWorkspaceTried),
        @"lsOK": @(gLSWorkspaceOK),
        @"sbsTried": @(gSBSTried),
        @"sbsOK": @(gSBSOK),
    };
}

@end
