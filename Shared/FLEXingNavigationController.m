//
//  FLEXingNavigationController.m
//  FlexPatch
//

#import "FLEXingNavigationController.h"

@interface FLEXingNavigationController () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UISwipeGestureRecognizer *navigationBarDismissSwipe;
@end

@implementation FLEXingNavigationController

- (void)viewDidLoad {
    [super viewDidLoad];

    // 换掉系统边缘返回手势的 delegate：iOS 在左栏按钮不是系统返回按钮时
    // 会把这个手势关掉，FLEXing 的页面基本都是自定义左栏按钮。
    // 只按栈深放行，根页右滑不会触发（否则会出现页面假死）。
    self.interactivePopGestureRecognizer.delegate = self;
    self.interactivePopGestureRecognizer.enabled = YES;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self installNavigationBarDismissSwipeIfNeeded];
}

#pragma mark - 导航栏下滑关闭弹窗

- (void)installNavigationBarDismissSwipeIfNeeded {
    if (self.navigationBarDismissSwipe) return;
    if (!self.presentingViewController) return;

    UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleNavigationBarDismissSwipe:)
    ];
    swipe.direction = UISwipeGestureRecognizerDirectionDown;
    swipe.delegate = self;
    [self.navigationBar addGestureRecognizer:swipe];
    self.navigationBarDismissSwipe = swipe;
}

- (void)handleNavigationBarDismissSwipe:(UISwipeGestureRecognizer *)swipe {
    if (swipe.state != UIGestureRecognizerStateRecognized) return;
    if (![self canDismissModal]) return;
    [self.presentingViewController dismissViewControllerAnimated:YES completion:nil];
}

- (BOOL)canDismissModal {
    if (!self.presentingViewController) return NO;
    if (self.isBeingPresented || self.isBeingDismissed) return NO;
    // 上面还压着 alert / 选择页时先不抢，交给它自己处理。
    if (self.presentedViewController) return NO;
    return YES;
}

#pragma mark - UIGestureRecognizerDelegate

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == self.interactivePopGestureRecognizer) {
        return self.viewControllers.count > 1 &&
               !self.isBeingPresented && !self.isBeingDismissed;
    }
    if (gestureRecognizer == self.navigationBarDismissSwipe) {
        return [self canDismissModal];
    }
    return YES;
}

@end
