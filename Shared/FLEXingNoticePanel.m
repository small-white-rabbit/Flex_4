//
//  FLEXingNoticePanel.m
//  FlexPatch
//
//  自绘提示 / 确认面板。见头文件注释：目的是绕开
//    · iOS 玻璃材质弹窗在 FLEX 透明窗口上「只剩几个字、背景透明」；
//    · 宿主 App / 广告 SDK 把窗口层级顶到 alert 之上造成的遮挡。
//

#import "FLEXingNoticePanel.h"
#import "FLEXingUIStyle.h"

// ─── 面板状态 ────────────────────────────────────────────────────────────────

static UIWindow *gFLEXingPanelWindow = nil;
static UIWindow *gFLEXingPanelPreviousKey = nil;
static void (^gFLEXingPanelConfirm)(void) = nil;
static UIView  *gFLEXingPanelDim = nil;
static UIView  *gFLEXingPanelCard = nil;

// ─── 根控制器：透明、参与旋转、不接管状态栏 ──────────────────────────────────

@interface FLEXingNoticePanelRootController : UIViewController
@end

@implementation FLEXingNoticePanelRootController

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

// ─── 窗口宿主 ────────────────────────────────────────────────────────────────

static UIWindowScene *FLEXingPanelTargetScene(void) {
    if (@available(iOS 13.0, *)) {
        UIWindowScene *fallback = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            if (scene.activationState == UISceneActivationStateForegroundActive) {
                return windowScene;
            }
            if (!fallback) fallback = windowScene;
        }
        return fallback;
    }
    return nil;
}

// ─── 关闭 ────────────────────────────────────────────────────────────────────

static void FLEXingPanelDismiss(BOOL confirmed) {
    UIWindow *window = gFLEXingPanelWindow;
    if (!window) {
        // 没有面板时确认回调也要执行，避免调用方逻辑被吞掉。
        void (^cb)(void) = gFLEXingPanelConfirm;
        gFLEXingPanelConfirm = nil;
        if (confirmed && cb) cb();
        return;
    }

    void (^cb)(void) = gFLEXingPanelConfirm;
    gFLEXingPanelConfirm = nil;
    gFLEXingPanelWindow = nil;

    UIView *dim = gFLEXingPanelDim;
    UIView *card = gFLEXingPanelCard;
    gFLEXingPanelDim = nil;
    gFLEXingPanelCard = nil;

    [UIView animateWithDuration:0.16
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        dim.alpha = 0.0;
        card.alpha = 0.0;
        card.transform = CGAffineTransformMakeScale(0.96, 0.96);
    } completion:^(BOOL finished) {
        window.hidden = YES;
        window.rootViewController = nil;
        UIWindow *previous = gFLEXingPanelPreviousKey;
        gFLEXingPanelPreviousKey = nil;
        if (previous && !previous.hidden) [previous makeKeyWindow];
        if (confirmed && cb) cb();
    }];
}

BOOL FLEXingNoticePanelIsVisible(void) {
    return gFLEXingPanelWindow != nil;
}

// ─── 构建 ────────────────────────────────────────────────────────────────────

static UIButton *FLEXingPanelButton(NSString *title, UIColor *color) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:color forState:UIControlStateNormal];
    [button setTitleColor:[color colorWithAlphaComponent:0.55] forState:UIControlStateHighlighted];
    // 宿主 App 的 UIButton appearance 可能改字体族，这里显式写死系统字体。
    button.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.8;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

static UIView *FLEXingPanelHairline(void) {
    UIView *line = [[UIView alloc] init];
    line.backgroundColor = UIColor.separatorColor;
    line.translatesAutoresizingMaskIntoConstraints = NO;
    return line;
}

static void FLEXingPanelPresent(NSString *title,
                                NSString *message,
                                NSString *confirmTitle,
                                NSString *cancelTitle,
                                BOOL destructive,
                                void (^onConfirm)(void)) {
    if (gFLEXingPanelWindow != nil) return;   // 同一时刻只保留一层，避免叠窗

    UIWindowScene *scene = FLEXingPanelTargetScene();
    CGRect bounds = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    if (bounds.size.width < 40.0 || bounds.size.height < 40.0) return;

    gFLEXingPanelPreviousKey = UIApplication.sharedApplication.keyWindow;

    UIWindow *window = nil;
    if (@available(iOS 13.0, *)) {
        if (scene) window = [[UIWindow alloc] initWithWindowScene:scene];
    }
    if (!window) window = [[UIWindow alloc] initWithFrame:bounds];
    window.frame = bounds;
    // 层级必须高于宿主 App / 广告 SDK 的悬浮窗（它们常把窗口顶到 alert 以上）。
    window.windowLevel = UIWindowLevelAlert + 100;
    window.backgroundColor = UIColor.clearColor;
    window.opaque = NO;

    FLEXingNoticePanelRootController *root = [[FLEXingNoticePanelRootController alloc] init];
    window.rootViewController = root;

    UIView *host = root.view;
    host.backgroundColor = UIColor.clearColor;

    // ── 遮罩：半透明黑，负责挡住背后点击 ──────────────────────────────────
    UIView *dim = [[UIView alloc] init];
    dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    dim.translatesAutoresizingMaskIntoConstraints = NO;
    dim.userInteractionEnabled = YES;
    [host addSubview:dim];
    [NSLayoutConstraint activateConstraints:@[
        [dim.topAnchor constraintEqualToAnchor:host.topAnchor],
        [dim.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
        [dim.trailingAnchor constraintEqualToAnchor:host.trailingAnchor],
        [dim.bottomAnchor constraintEqualToAnchor:host.bottomAnchor],
    ]];

    // ── 卡片：不透明底色，不受宿主 appearance 影响 ─────────────────────────
    CGFloat cardWidth = MIN(320.0, bounds.size.width - 56.0);
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = UIColor.systemBackgroundColor;
    card.layer.cornerRadius = 16.0;
    if (@available(iOS 13.0, *)) card.layer.cornerCurve = kCACornerCurveContinuous;
    card.clipsToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:card];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:stack];

    // 标题
    if (title.length > 0) {
        UILabel *titleLabel = [[UILabel alloc] init];
        titleLabel.text = title;
        titleLabel.numberOfLines = 0;
        titleLabel.textAlignment = NSTextAlignmentCenter;
        titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        titleLabel.textColor = FLEXingUIPrimaryTextColor();
        titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

        UIView *titleWrap = [[UIView alloc] init];
        titleWrap.translatesAutoresizingMaskIntoConstraints = NO;
        [titleWrap addSubview:titleLabel];
        [NSLayoutConstraint activateConstraints:@[
            [titleLabel.topAnchor constraintEqualToAnchor:titleWrap.topAnchor constant:20.0],
            [titleLabel.bottomAnchor constraintEqualToAnchor:titleWrap.bottomAnchor constant:-4.0],
            [titleLabel.leadingAnchor constraintEqualToAnchor:titleWrap.leadingAnchor constant:20.0],
            [titleLabel.trailingAnchor constraintEqualToAnchor:titleWrap.trailingAnchor constant:-20.0],
        ]];
        [stack addArrangedSubview:titleWrap];
    }

    // 正文：用 UITextView 承载，内容过长时可滚动而不是把卡片撑出屏幕。
    if (message.length > 0) {
        UITextView *messageView = [[UITextView alloc] init];
        messageView.text = message;
        messageView.editable = NO;
        messageView.selectable = NO;
        messageView.scrollEnabled = NO;
        messageView.backgroundColor = UIColor.clearColor;
        messageView.textContainerInset = UIEdgeInsetsZero;
        messageView.textContainer.lineFragmentPadding = 0;
        messageView.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
        messageView.textColor = FLEXingUIPrimaryTextColor();
        messageView.translatesAutoresizingMaskIntoConstraints = NO;

        CGFloat textWidth = cardWidth - 40.0;
        CGSize fit = [messageView sizeThatFits:CGSizeMake(textWidth, CGFLOAT_MAX)];
        CGFloat maxHeight = bounds.size.height * 0.46;
        CGFloat textHeight = MIN(fit.height, maxHeight);
        if (fit.height > maxHeight) messageView.scrollEnabled = YES;

        UIView *textWrap = [[UIView alloc] init];
        textWrap.translatesAutoresizingMaskIntoConstraints = NO;
        [textWrap addSubview:messageView];
        [NSLayoutConstraint activateConstraints:@[
            [messageView.topAnchor constraintEqualToAnchor:textWrap.topAnchor constant:(title.length > 0 ? 0.0 : 20.0)],
            [messageView.bottomAnchor constraintEqualToAnchor:textWrap.bottomAnchor constant:-18.0],
            [messageView.leadingAnchor constraintEqualToAnchor:textWrap.leadingAnchor constant:20.0],
            [messageView.trailingAnchor constraintEqualToAnchor:textWrap.trailingAnchor constant:-20.0],
            [messageView.heightAnchor constraintEqualToConstant:MAX(textHeight, 20.0)],
        ]];
        [stack addArrangedSubview:textWrap];
    } else if (title.length > 0) {
        // 只有标题时补一段底部留白，避免标题贴边。
        UIView *spacer = [[UIView alloc] init];
        [spacer.heightAnchor constraintEqualToConstant:16.0].active = YES;
        [stack addArrangedSubview:spacer];
    }

    // ── 按钮区 ────────────────────────────────────────────────────────────
    UIView *buttonRow = [[UIView alloc] init];
    buttonRow.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *topLine = FLEXingPanelHairline();
    [buttonRow addSubview:topLine];

    NSMutableArray<UIView *> *buttons = [NSMutableArray array];
    UIButton *cancelButton = nil;
    UIButton *confirmButton = nil;
    if (confirmTitle.length > 0 && cancelTitle.length > 0) {
        cancelButton = FLEXingPanelButton(cancelTitle, FLEXingUIPrimaryTextColor());
        [cancelButton addAction:[UIAction actionWithHandler:^(UIAction *action) {
            FLEXingPanelDismiss(NO);
        }] forControlEvents:UIControlEventTouchUpInside];
        confirmButton = FLEXingPanelButton(confirmTitle,
                                           destructive ? FLEXingUIDestructiveColor() : FLEXingUIAccentColor());
        [confirmButton addAction:[UIAction actionWithHandler:^(UIAction *action) {
            FLEXingPanelDismiss(YES);
        }] forControlEvents:UIControlEventTouchUpInside];
        [buttons addObject:cancelButton];
        [buttons addObject:confirmButton];
    } else {
        confirmButton = FLEXingPanelButton(confirmTitle.length > 0 ? confirmTitle : @"好",
                                           destructive ? FLEXingUIDestructiveColor() : FLEXingUIAccentColor());
        [confirmButton addAction:[UIAction actionWithHandler:^(UIAction *action) {
            FLEXingPanelDismiss(YES);
        }] forControlEvents:UIControlEventTouchUpInside];
        [buttons addObject:confirmButton];
    }

    UIStackView *buttonStack = [[UIStackView alloc] initWithArrangedSubviews:buttons];
    buttonStack.axis = UILayoutConstraintAxisHorizontal;
    buttonStack.distribution = UIStackViewDistributionFillEqually;
    buttonStack.spacing = 0;
    buttonStack.translatesAutoresizingMaskIntoConstraints = NO;
    [buttonRow addSubview:buttonStack];

    [NSLayoutConstraint activateConstraints:@[
        [topLine.topAnchor constraintEqualToAnchor:buttonRow.topAnchor],
        [topLine.leadingAnchor constraintEqualToAnchor:buttonRow.leadingAnchor],
        [topLine.trailingAnchor constraintEqualToAnchor:buttonRow.trailingAnchor],
        [topLine.heightAnchor constraintEqualToConstant:0.5],

        [buttonStack.topAnchor constraintEqualToAnchor:buttonRow.topAnchor constant:0.5],
        [buttonStack.leadingAnchor constraintEqualToAnchor:buttonRow.leadingAnchor],
        [buttonStack.trailingAnchor constraintEqualToAnchor:buttonRow.trailingAnchor],
        [buttonStack.bottomAnchor constraintEqualToAnchor:buttonRow.bottomAnchor],
        [buttonStack.heightAnchor constraintEqualToConstant:48.0],
    ]];

    // 两个按钮之间的竖分隔线：贴在确认按钮左侧。
    if (cancelButton && confirmButton) {
        UIView *vLine = FLEXingPanelHairline();
        [buttonRow addSubview:vLine];
        [NSLayoutConstraint activateConstraints:@[
            [vLine.centerXAnchor constraintEqualToAnchor:buttonRow.centerXAnchor],
            [vLine.topAnchor constraintEqualToAnchor:buttonRow.topAnchor constant:8.0],
            [vLine.bottomAnchor constraintEqualToAnchor:buttonRow.bottomAnchor constant:-8.0],
            [vLine.widthAnchor constraintEqualToConstant:0.5],
        ]];
    }

    [stack addArrangedSubview:buttonRow];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],

        [card.centerXAnchor constraintEqualToAnchor:host.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:host.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:cardWidth],
    ]];

    gFLEXingPanelWindow = window;
    gFLEXingPanelDim = dim;
    gFLEXingPanelCard = card;
    gFLEXingPanelConfirm = [onConfirm copy];

    [window makeKeyAndVisible];

    dim.alpha = 0.0;
    card.alpha = 0.0;
    card.transform = CGAffineTransformMakeScale(1.04, 1.04);
    [UIView animateWithDuration:0.18
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        dim.alpha = 1.0;
        card.alpha = 1.0;
        card.transform = CGAffineTransformIdentity;
    } completion:nil];
}

// ─── 公开入口 ────────────────────────────────────────────────────────────────

void FLEXingShowNotice(NSString *title, NSString *message) {
    dispatch_block_t work = ^{
        FLEXingPanelPresent(title, message, @"好", nil, NO, nil);
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

void FLEXingShowConfirm(NSString *title,
                        NSString *message,
                        NSString *confirmTitle,
                        NSString *cancelTitle,
                        BOOL destructive,
                        void (^onConfirm)(void)) {
    dispatch_block_t work = ^{
        // cancelTitle 为 nil 表示「单按钮提示」：不要再补一个「取消」，
        // 否则「导入完成 / 已清除」这类纯提示会多出一个取消键。
        FLEXingPanelPresent(title,
                            message,
                            confirmTitle.length > 0 ? confirmTitle : @"确认",
                            cancelTitle,
                            destructive,
                            onConfirm);
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}
