//
//  FLEXingAppDelegate.m
//  FLEXingManager
//

#import "FLEXingAppDelegate.h"
#import <UIKit/UIKit.h>
#import "FLEXingRootViewController.h"
#import <rootless.h> // 仅为下方 P7 真机验证注释行提供 ROOT_PATH_NS 声明

@implementation FLEXingAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    // P7 真机验证提示（链接层面已验证 FLEXingManager 加载了 libroothide.dylib，
    // 与注入侧 FLEXing.dylib 一致；建议在实机上临时取消下行注释，比对本 App 与
    // 目标 App 内打印的 ROOT_PATH_NS 结果是否完全相同）：
    // NSLog(@"[FlexPatch][App] ROOT_PATH_NS = %@", ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.roothide.flexpatch.plist"));
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    FLEXingRootViewController *rootViewController = [[FLEXingRootViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *navigationController = [[UINavigationController alloc] initWithRootViewController:rootViewController];
    self.window.rootViewController = navigationController;
    [self.window makeKeyAndVisible];
    return YES;
}

@end
