//
//  FLEXingTabBarController.m
//  FLEXingManager
//

#import "FLEXingTabBarController.h"
#import "FLEXingPatchListViewController.h"
#import "FLEXingSubscriptionsViewController.h"
#import "FLEXingSettingsViewController.h"

@implementation FLEXingTabBarController

- (void)viewDidLoad {
    [super viewDidLoad];

    if (@available(iOS 15.0, *)) {
        UITabBarAppearance *appearance = [[UITabBarAppearance alloc] init];
        [appearance configureWithDefaultBackground];
        self.tabBar.standardAppearance = appearance;
        self.tabBar.scrollEdgeAppearance = appearance;
    }

    FLEXingPatchListViewController *patches =
        [[FLEXingPatchListViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    FLEXingSubscriptionsViewController *subscriptions =
        [[FLEXingSubscriptionsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    FLEXingSettingsViewController *settings =
        [[FLEXingSettingsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];

    self.viewControllers = @[
        [self navigationControllerWithRoot:patches
                                     title:@"补丁"
                                 imageName:@"square.stack.3d.up"],
        [self navigationControllerWithRoot:subscriptions
                                     title:@"订阅"
                                 imageName:@"arrow.down.circle"],
        [self navigationControllerWithRoot:settings
                                     title:@"设置"
                                 imageName:@"gearshape"],
    ];
    self.selectedIndex = 0;
}

- (UINavigationController *)navigationControllerWithRoot:(UIViewController *)root
                                                   title:(NSString *)title
                                               imageName:(NSString *)imageName {
    UINavigationController *navigationController =
        [[UINavigationController alloc] initWithRootViewController:root];
    navigationController.tabBarItem = [[UITabBarItem alloc] initWithTitle:title
                                                                    image:[UIImage systemImageNamed:imageName]
                                                            selectedImage:nil];
    return navigationController;
}

@end
