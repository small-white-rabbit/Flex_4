//
//  FLEXingShareCenter.m
//  FlexPatch
//

#import "FLEXingShareCenter.h"
#import "FLEXingConfig.h"
#import "FLEXingNoticePanel.h"
#import <objc/runtime.h>
#import <string.h>

// ─── 宿主解析 ────────────────────────────────────────────────────────────────

static BOOL FLEXingShareWindowIsFLEXWindow(UIWindow *window) {
    if (!window) return NO;
    // FLEX 用透明浮层窗口承载面板；类名固定以 FLEX 开头，热路径不分配字符串。
    const char *name = class_getName(object_getClass(window));
    return name && strncmp(name, "FLEX", 4) == 0;
}

static UIViewController *FLEXingShareKeyWindowRoot(void) {
    UIWindow *fallback = nil;

    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *window in windowScene.windows) {
                if (window.hidden || window.alpha <= 0.01) continue;
                if (FLEXingShareWindowIsFLEXWindow(window)) continue;
                if (window.isKeyWindow) return window.rootViewController;
                if (!fallback) fallback = window;
            }
        }
    }

    if (!fallback) {
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            if (window.hidden || FLEXingShareWindowIsFLEXWindow(window)) continue;
            if (!fallback) fallback = window;
        }
    }

    return fallback.rootViewController;
}

// 菜单窗口收起后要把焦点还给宿主；场景化 App 里 keyWindow 可能已经是 nil，
// 这时退回到「根控制器所在的那个窗口」。
static UIWindow *FLEXingShareCurrentKeyWindow(void) {
    UIWindow *window = UIApplication.sharedApplication.keyWindow;
    if (window) return window;
    UIViewController *root = FLEXingShareKeyWindowRoot();
    return root.view.window;
}

UIViewController *FLEXingShareResolveHost(UIViewController *preferred) {    UIViewController *host = preferred;

    if (!host) {
        host = FLEXingShareKeyWindowRoot();
    } else if (!host.isViewLoaded || host.view.window == nil) {
        // 视图不在窗口里时 present 会抛 "not in the window hierarchy"，直接换宿主。
        host = FLEXingShareKeyWindowRoot();
    }

    // 已经被 present 出别的东西时，追到最上层，避免 "already presenting"。
    NSInteger guard = 0;
    while (host.presentedViewController && guard++ < 16) {
        host = host.presentedViewController;
    }

    if (host.isBeingDismissed || host.view.window == nil) {
        host = FLEXingShareKeyWindowRoot();
    }

    return host;
}

// ─── 自绘分享菜单（不透明卡片 + 独立窗口）─────────────────────────────────────
// 为什么不用 UIAlertController：注入进 FLEX 透明窗口时系统 actionSheet 会近乎全透明
// （和提示面板同一个病因）；管理 App 里虽然正常，但统一一套实现更好维护。

static UIWindow *gShareMenuWindow = nil;
static UIWindow *gShareMenuPreviousKey = nil;
static void (^gShareMenuSelect)(NSInteger index) = nil;

@interface FLEXingShareMenuRootController : UIViewController
@end

@implementation FLEXingShareMenuRootController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    self.view.opaque = NO;
}
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAllButUpsideDown;
}
@end

static UIWindowScene *FLEXingShareMenuScene(void) {
    if (@available(iOS 13.0, *)) {
        UIWindowScene *fallback = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            if (scene.activationState == UISceneActivationStateForegroundActive) {
                return (UIWindowScene *)scene;
            }
            if (!fallback) fallback = (UIWindowScene *)scene;
        }
        return fallback;
    }
    return nil;
}

static void FLEXingShareMenuDismiss(NSInteger selected, BOOL cancelled) {
    UIWindow *window = gShareMenuWindow;
    if (!window) {
        void (^cb)(NSInteger) = gShareMenuSelect;
        gShareMenuSelect = nil;
        if (!cancelled && cb) cb(selected);
        return;
    }

    gShareMenuWindow = nil;
    void (^cb)(NSInteger) = gShareMenuSelect;
    gShareMenuSelect = nil;

    window.hidden = YES;
    window.rootViewController = nil;
    UIWindow *previous = gShareMenuPreviousKey ?: FLEXingShareCurrentKeyWindow();
    gShareMenuPreviousKey = nil;
    if (previous && !previous.hidden) [previous makeKeyWindow];
    if (cancelled || !cb) return;

    // 关键：菜单窗口彻底收起后再弹下一层（系统分享面板），
    // 否则两个层级窗口同时在转场，系统面板的「更多」最容易连带崩。
    dispatch_async(dispatch_get_main_queue(), ^{
        cb(selected);
    });
}

static UIButton *FLEXingShareMenuButton(NSString *title, BOOL destructive) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    [button setTitle:title forState:UIControlStateNormal];
    UIColor *color = destructive ? UIColor.systemRedColor : UIColor.systemBlueColor;
    [button setTitleColor:color forState:UIControlStateNormal];
    [button setTitleColor:[color colorWithAlphaComponent:0.5] forState:UIControlStateHighlighted];
    button.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.8;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

static UIView *FLEXingShareMenuHairline(void) {
    UIView *line = [[UIView alloc] init];
    line.backgroundColor = UIColor.separatorColor;
    line.translatesAutoresizingMaskIntoConstraints = NO;
    // 普通 UIView 没有 intrinsicContentSize，在纵向 UIStackView 里会被压成 0 高，
    // 必须显式给 0.5pt 高度，否则分隔线全部消失。
    [line.heightAnchor constraintEqualToConstant:0.5].active = YES;
    return line;
}

static void FLEXingShareMenuPresent(UIViewController *host,
                                    NSString *title,
                                    NSString *subtitle,
                                    NSArray<NSString *> *actionTitles,
                                    NSInteger destructiveIndex,
                                    void (^onSelect)(NSInteger index)) {
    (void)host;   // 菜单自带窗口，宿主只用于语义对照
    if (gShareMenuWindow != nil || actionTitles.count == 0) return;

    UIWindowScene *scene = FLEXingShareMenuScene();
    CGRect bounds = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    if (bounds.size.width < 40.0 || bounds.size.height < 40.0) return;

    gShareMenuPreviousKey = FLEXingShareCurrentKeyWindow();

    UIWindow *window = nil;
    if (@available(iOS 13.0, *)) {
        if (scene) window = [[UIWindow alloc] initWithWindowScene:scene];
    }
    if (!window) window = [[UIWindow alloc] initWithFrame:bounds];
    window.frame = bounds;
    window.windowLevel = UIWindowLevelAlert + 100;
    window.backgroundColor = UIColor.clearColor;
    window.opaque = NO;

    FLEXingShareMenuRootController *root = [[FLEXingShareMenuRootController alloc] init];
    window.rootViewController = root;
    UIView *hostView = root.view;
    hostView.backgroundColor = UIColor.clearColor;

    UIView *dim = [[UIView alloc] init];
    dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    dim.translatesAutoresizingMaskIntoConstraints = NO;
    [hostView addSubview:dim];
    [NSLayoutConstraint activateConstraints:@[
        [dim.topAnchor constraintEqualToAnchor:hostView.topAnchor],
        [dim.leadingAnchor constraintEqualToAnchor:hostView.leadingAnchor],
        [dim.trailingAnchor constraintEqualToAnchor:hostView.trailingAnchor],
        [dim.bottomAnchor constraintEqualToAnchor:hostView.bottomAnchor],
    ]];

    CGFloat cardWidth = MIN(360.0, bounds.size.width - 40.0);
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = UIColor.systemBackgroundColor;
    card.layer.cornerRadius = 16.0;
    if (@available(iOS 13.0, *)) card.layer.cornerCurve = kCACornerCurveContinuous;
    card.clipsToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [hostView addSubview:card];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:stack];

    if (title.length > 0 || subtitle.length > 0) {
        UIView *header = [[UIView alloc] init];
        header.translatesAutoresizingMaskIntoConstraints = NO;
        UIStackView *headerStack = [[UIStackView alloc] init];
        headerStack.axis = UILayoutConstraintAxisVertical;
        headerStack.spacing = 4.0;
        headerStack.alignment = UIStackViewAlignmentFill;
        headerStack.translatesAutoresizingMaskIntoConstraints = NO;
        [header addSubview:headerStack];

        UILabel *titleLabel = [[UILabel alloc] init];
        titleLabel.text = title ?: @"";
        titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        titleLabel.textColor = UIColor.labelColor;
        titleLabel.textAlignment = NSTextAlignmentCenter;
        titleLabel.numberOfLines = 0;
        [headerStack addArrangedSubview:titleLabel];

        if (subtitle.length > 0) {
            UILabel *subLabel = [[UILabel alloc] init];
            subLabel.text = subtitle;
            subLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
            subLabel.textColor = UIColor.secondaryLabelColor;
            subLabel.textAlignment = NSTextAlignmentCenter;
            subLabel.numberOfLines = 0;
            [headerStack addArrangedSubview:subLabel];
        }

        [NSLayoutConstraint activateConstraints:@[
            [headerStack.topAnchor constraintEqualToAnchor:header.topAnchor constant:16.0],
            [headerStack.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-14.0],
            [headerStack.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:20.0],
            [headerStack.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-20.0],
        ]];
        [stack addArrangedSubview:header];
        [stack addArrangedSubview:FLEXingShareMenuHairline()];
    }

    gShareMenuSelect = [onSelect copy];

    for (NSUInteger index = 0; index < actionTitles.count; index++) {
        NSString *actionTitle = actionTitles[index];
        BOOL destructive = ((NSInteger)index == destructiveIndex);
        UIButton *button = FLEXingShareMenuButton(actionTitle, destructive);
        NSInteger selectedIndex = (NSInteger)index;
        [button addAction:[UIAction actionWithHandler:^(UIAction *action) {
            FLEXingShareMenuDismiss(selectedIndex, NO);
        }] forControlEvents:UIControlEventTouchUpInside];

        UIView *row = [[UIView alloc] init];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:button];
        [NSLayoutConstraint activateConstraints:@[
            [button.topAnchor constraintEqualToAnchor:row.topAnchor],
            [button.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
            [button.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16.0],
            [button.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16.0],
            [row.heightAnchor constraintEqualToConstant:50.0],
        ]];
        [stack addArrangedSubview:row];
        if (index + 1 < actionTitles.count) [stack addArrangedSubview:FLEXingShareMenuHairline()];
    }

    [stack addArrangedSubview:FLEXingShareMenuHairline()];
    UIButton *cancelButton = FLEXingShareMenuButton(@"取消", NO);
    cancelButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [cancelButton addAction:[UIAction actionWithHandler:^(UIAction *action) {
        FLEXingShareMenuDismiss(-1, YES);
    }] forControlEvents:UIControlEventTouchUpInside];
    UIView *cancelRow = [[UIView alloc] init];
    cancelRow.translatesAutoresizingMaskIntoConstraints = NO;
    [cancelRow addSubview:cancelButton];
    [NSLayoutConstraint activateConstraints:@[
        [cancelButton.topAnchor constraintEqualToAnchor:cancelRow.topAnchor],
        [cancelButton.bottomAnchor constraintEqualToAnchor:cancelRow.bottomAnchor],
        [cancelButton.leadingAnchor constraintEqualToAnchor:cancelRow.leadingAnchor constant:16.0],
        [cancelButton.trailingAnchor constraintEqualToAnchor:cancelRow.trailingAnchor constant:-16.0],
        [cancelRow.heightAnchor constraintEqualToConstant:50.0],
    ]];
    [stack addArrangedSubview:cancelRow];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
        [card.centerXAnchor constraintEqualToAnchor:hostView.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:hostView.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:cardWidth],
    ]];

    gShareMenuWindow = window;
    [window makeKeyAndVisible];
}

// ─── 系统分享面板 ────────────────────────────────────────────────────────────

BOOL FLEXingPresentSystemShareSheet(UIViewController *host,
                                    UIView *anchorView,
                                    NSArray *items,
                                    NSString *traceTag,
                                    FLEXingShareCleanupBlock cleanup) {
    if (items.count == 0) return NO;

    UIViewController *presenter = FLEXingShareResolveHost(host);
    if (!presenter) {
        FLEXingTraceLaunch(@"share.sheet.no-host", traceTag ?: @"");
        return NO;
    }

    UIActivityViewController *activity =
        [[UIActivityViewController alloc] initWithActivityItems:items applicationActivities:nil];

    UIPopoverPresentationController *popover = activity.popoverPresentationController;
    if (popover) {
        UIView *anchor = anchorView ?: presenter.view;
        popover.sourceView = anchor;
        popover.sourceRect = CGRectMake(CGRectGetMidX(anchor.bounds), CGRectGetMidY(anchor.bounds), 1.0, 1.0);
        popover.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }

    activity.completionWithItemsHandler = ^(UIActivityType type, BOOL completed,
                                            NSArray *returnedItems, NSError *activityError) {
        FLEXingTraceLaunch(@"share.sheet.finish",
                           [NSString stringWithFormat:@"tag=%@ type=%@ completed=%@ error=%@",
                            traceTag ?: @"", type ?: @"", completed ? @"YES" : @"NO",
                            activityError.localizedDescription ?: @""]);
        if (cleanup) cleanup();
    };

    // 「更多」那一层是系统 ShareSheetUI 自己渲染的，崩起来我们抓不到；
    // 至少把「已弹出」这一刻记下来，下次闪退后能在注入诊断里看到最后一步。
    FLEXingTraceLaunch(@"share.sheet.present",
                       [NSString stringWithFormat:@"tag=%@ host=%@ items=%lu",
                        traceTag ?: @"", NSStringFromClass(presenter.class), (unsigned long)items.count]);

    @try {
        [presenter presentViewController:activity animated:YES completion:nil];
        return YES;
    } @catch (NSException *exception) {
        FLEXingTraceLaunch(@"share.sheet.throw",
                           [NSString stringWithFormat:@"tag=%@ reason=%@",
                            traceTag ?: @"", exception.reason ?: @""]);
        if (cleanup) cleanup();
        return NO;
    }
}

// ─── 存储到「文件」─────────────────────────────────────────────────────────

@interface FLEXingSharePickerDelegate : NSObject <UIDocumentPickerDelegate>
@property (nonatomic, copy) FLEXingShareCleanupBlock cleanup;
@end

@implementation FLEXingSharePickerDelegate
- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (self.cleanup) self.cleanup();
    self.cleanup = nil;
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    if (self.cleanup) self.cleanup();
    self.cleanup = nil;
}
@end

// 文档选择器的 delegate 是弱引用，这里自己拿住，直到回调结束。
static NSMutableArray<FLEXingSharePickerDelegate *> *gSharePickerDelegates = nil;

BOOL FLEXingExportFileToFilesApp(UIViewController *host,
                                 UIView *anchorView,
                                 NSURL *fileURL,
                                 FLEXingShareCleanupBlock cleanup) {
    if (!fileURL.isFileURL) return NO;

    UIViewController *presenter = FLEXingShareResolveHost(host);
    if (!presenter) return NO;

    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initWithURL:fileURL inMode:UIDocumentPickerModeExportToService];

    FLEXingSharePickerDelegate *delegate = [[FLEXingSharePickerDelegate alloc] init];
    delegate.cleanup = cleanup;
    picker.delegate = delegate;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gSharePickerDelegates = [NSMutableArray array];
    });
    [gSharePickerDelegates addObject:delegate];

    if (picker.popoverPresentationController && anchorView) {
        picker.popoverPresentationController.sourceView = anchorView;
        picker.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(anchorView.bounds), CGRectGetMidY(anchorView.bounds), 1.0, 1.0);
    }

    FLEXingTraceLaunch(@"share.files.present", fileURL.lastPathComponent ?: @"");
    @try {
        [presenter presentViewController:picker animated:YES completion:nil];
    } @catch (NSException *exception) {
        FLEXingTraceLaunch(@"share.files.throw", exception.reason ?: @"");
        [gSharePickerDelegates removeObject:delegate];
        if (cleanup) cleanup();
        return NO;
    }

    // 回调后清掉强引用（把 delegate 释放掉，避免数组无限增长）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gSharePickerDelegates.count > 4) {
            [gSharePickerDelegates removeObjectsInRange:NSMakeRange(0, gSharePickerDelegates.count - 4)];
        }
    });
    return YES;
}

BOOL FLEXingCopyTextToPasteboard(NSString *text) {
    if (text.length == 0) return NO;
    UIPasteboard.generalPasteboard.string = text;
    return YES;
}

// ─── 三通道菜单 ─────────────────────────────────────────────────────────────

void FLEXingPresentShareMenu(UIViewController *host,
                             UIView *anchorView,
                             NSArray *items,
                             NSString *clipboardText,
                             NSString *title,
                             FLEXingShareCleanupBlock cleanup) {
    if (items.count == 0) return;

    NSURL *fileURL = nil;
    for (id item in items) {
        if ([item isKindOfClass:NSURL.class] && ((NSURL *)item).isFileURL) {
            fileURL = (NSURL *)item;
            break;
        }
    }

    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    [titles addObject:@"系统分享面板（微信 / QQ / AirDrop / 拷贝）"];
    if (fileURL) [titles addObject:@"存储到「文件」App"];
    if (clipboardText.length > 0) [titles addObject:@"拷贝到剪贴板"];

    FLEXingShareCleanupBlock finished = [cleanup copy];

    FLEXingShareMenuPresent(host, title, fileURL ? fileURL.lastPathComponent : nil, titles, -1,
                            ^(NSInteger index) {
        if (index == 0) {
            BOOL ok = FLEXingPresentSystemShareSheet(host, anchorView, items,
                                                     title ?: @"menu", finished);
            if (!ok) {
                if (finished) finished();
                NSString *detail = @"系统分享面板没能弹出来。可以改用「存储到「文件」App」，或在文件 App 里手动打开导出的文件。";
                if (fileURL) {
                    detail = [NSString stringWithFormat:@"系统分享面板没能弹出来。\n\n文件已生成：\n%@\n\n可改用「存储到「文件」App」。", fileURL.path ?: @""];
                }
                FLEXingShowNotice(@"分享不可用", detail);
            }
            return;
        }

        NSInteger next = 1;
        if (fileURL && index == next) {
            BOOL ok = FLEXingExportFileToFilesApp(host, anchorView, fileURL, finished);
            if (!ok && finished) finished();
            return;
        }
        next += fileURL ? 1 : 0;

        if (clipboardText.length > 0 && index == next) {
            FLEXingCopyTextToPasteboard(clipboardText);
            if (finished) finished();
        }
    });
}
