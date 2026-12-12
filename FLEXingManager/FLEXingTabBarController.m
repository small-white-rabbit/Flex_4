//
//  FLEXingTabBarController.m
//  FLEXingManager
//

#import "FLEXingTabBarController.h"
#import "FLEXingHomeViewController.h"
#import "FLEXingPatchListViewController.h"
#import "FLEXingSubscriptionsViewController.h"
#import "FLEXingSettingsViewController.h"
#import "../Shared/FLEXingNavigationController.h"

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
    FLEXingPatchListViewController *testBench =
        [[FLEXingPatchListViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    FLEXingSubscriptionsViewController *transfer =
        [[FLEXingSubscriptionsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    FLEXingSettingsViewController *settings =
        [[FLEXingSettingsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];

    // 底部四页：首页（状态/应用开关）、测试台（按 App 切换的规则列表）、
    // 导入导出（订阅源 + 规则导入导出）、设置。
    // 订阅与导入导出统一收进第三页，别处不再放重复入口。
    self.viewControllers = @[
        [self navigationControllerWithRoot:home
                                     title:@"首页"
                                 imageName:@"house"],
        [self navigationControllerWithRoot:testBench
                                     title:@"测试台"
                                 imageName:@"wrench.and.screwdriver"],
        [self navigationControllerWithRoot:transfer
                                     title:@"导入导出"
                                 imageName:@"arrow.up.arrow.down"],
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
        [[FLEXingNavigationController alloc] initWithRootViewController:root];
    navigationController.tabBarItem = [[UITabBarItem alloc] initWithTitle:title
                                                                    image:[UIImage systemImageNamed:imageName]
                                                            selectedImage:nil];
    return navigationController;
}

@end
