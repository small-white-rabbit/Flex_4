//
//  FLEXingAppDelegate.m
//  FLEXingManager
//

#import "FLEXingAppDelegate.h"
#import <UIKit/UIKit.h>
#import "FLEXingRootViewController.h"

@implementation FLEXingAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    // P7 路径一致性：FLEXingManager 不硬链 libroothide（否则 dyld 启动崩溃），
    // 改由 FLEXingResolveRootPath 运行时解析 jbroot，与注入侧读写同一份规则。
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    FLEXingRootViewController *rootViewController = [[FLEXingRootViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *navigationController = [[UINavigationController alloc] initWithRootViewController:rootViewController];
    self.window.rootViewController = navigationController;
    [self.window makeKeyAndVisible];
    return YES;
}

@end
