//
//  FLEXingTabBarController.m
//  FLEXingManager
//

#import "FLEXingTabBarController.h"
#import "FLEXingHomeViewController.h"
#import "FLEXingPatchListViewController.h"
#import "FLEXingDataViewController.h"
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
    FLEXingDataViewController *transfer =
        [[FLEXingDataViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    FLEXingSettingsViewController *settings =
        [[FLEXingSettingsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];

    // 底部四页：首页（状态/应用开关）、测试台（按 App 切换的规则列表）、
    // 导入导出（规则导入导出）、设置。
    // 导入导出统一收进第三页，别处不再放重复入口。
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

- (void)openImportForFileURL:(NSURL *)url {
    if (!url.isFileURL) return;

    // 冷启动时四页控制器要到 viewDidLoad 才建好，先强制加载再切页。
    [self loadViewIfNeeded];
    self.selectedIndex = 2;

    UINavigationController *navigation = (UINavigationController *)self.selectedViewController;
    if (![navigation isKindOfClass:UINavigationController.class]) return;

    // 回到页根再推预览，避免预览叠在之前打开的详情页上找不回去。
    [navigation popToRootViewControllerAnimated:NO];

    UIViewController *root = navigation.viewControllers.firstObject;
    if (![root isKindOfClass:FLEXingDataViewController.class]) return;
    [(FLEXingDataViewController *)root importExternalFileAtURL:url];
}

@end
