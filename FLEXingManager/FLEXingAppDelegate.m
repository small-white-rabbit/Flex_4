//
//  FLEXingAppDelegate.m
//  FLEXingManager
//

#import "FLEXingAppDelegate.h"
#import <UIKit/UIKit.h>
#import "FLEXingTabBarController.h"

@implementation FLEXingAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    // P7 路径一致性：FLEXingManager 不硬链 libroothide（否则 dyld 启动崩溃），
    // 改由 FLEXingResolveRootPath 运行时解析 jbroot，与注入侧读写同一份规则。
    // 设置项已合并进本 App：根控制器为三页 Tab（补丁 / 订阅 / 设置）。
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    // 与三页列表的底色一致，避免启动屏结束到首帧之间闪一下白屏。
    self.window.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.window.rootViewController = [[FLEXingTabBarController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}

@end
