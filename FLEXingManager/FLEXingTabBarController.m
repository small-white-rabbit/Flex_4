//
//  FLEXingTabBarController.m
//  FLEXingManager
//

#import "FLEXingTabBarController.h"
#import "FLEXingHomeViewController.h"
#import "FLEXingPatchListViewController.h"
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

    FLEXingHomeViewController *home =
        [[FLEXingHomeViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    FLEXingPatchListViewController *patches =
        [[FLEXingPatchListViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    FLEXingSettingsViewController *settings =
        [[FLEXingSettingsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];

    // 首页承载状态与常用入口；订阅与导入收进规则/首页的二级页面，避免底部四页过于分散。
    self.viewControllers = @[
        [self navigationControllerWithRoot:home
                                     title:@"首页"
                                 imageName:@"house"],
        [self navigationControllerWithRoot:patches
                                     title:@"规则"
                                 imageName:@"square.stack.3d.up"],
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
