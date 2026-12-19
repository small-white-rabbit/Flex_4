//
//  FLEXingActionMenu.m
//  FLEXingManager
//

#import "FLEXingActionMenu.h"

static const CGFloat kMenuCardWidth     = 304.0;
static const CGFloat kMenuCornerRadius  = 18.0;
static const CGFloat kMenuHPadding      = 16.0;
static const CGFloat kMenuHeaderHeight  = 58.0;
static const CGFloat kMenuRowSlimHeight = 46.0;
static const CGFloat kMenuRowDualHeight = 56.0;
static const CGFloat kMenuIconTileSide  = 30.0;
static const CGFloat kMenuIconPointSize = 15.5;
static const CGFloat kMenuGroupGap      = 6.0;
static const CGFloat kMenuBottomInset   = 6.0;

static FLEXingActionMenu *sVisibleMenu = nil;

static CGFloat FLEXingActionMenuHairline(void) {
    UIScreen *screen = UIScreen.mainScreen;
    CGFloat scale = screen.scale > 0 ? screen.scale : 2.0;
    return 1.0 / scale;
}

@implementation FLEXingActionMenuItem

+ (instancetype)itemWithTitle:(NSString *)title
                     subtitle:(NSString *)subtitle
                  systemImage:(NSString *)systemImage
                         tint:(UIColor *)tint
                  destructive:(BOOL)destructive
                      checked:(BOOL)checked
              separatorBefore:(BOOL)separatorBefore
                    badgeText:(NSString *)badgeText
                      handler:(void (^)(void))handler {
    FLEXingActionMenuItem *item = [[FLEXingActionMenuItem alloc] init];
    item.title = title;
    item.subtitle = subtitle;
    item.systemImageName = systemImage;
    item.tintColor = tint;
    item.destructive = destructive;
    item.checked = checked;
    item.separatorBefore = separatorBefore;
    item.badgeText = badgeText;
    item.handler = handler;
    return item;
}

@end

#pragma mark - 行视图

@interface FLEXingActionMenuRow : UIControl
@property (nonatomic, strong) FLEXingActionMenuItem *item;
@property (nonatomic, strong) UIView *iconTile;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UIImageView *checkView;
@property (nonatomic, strong) UILabel *badgeLabel;
@end

@implementation FLEXingActionMenuRow

- (instancetype)initWithItem:(FLEXingActionMenuItem *)item {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _item = item;
        self.backgroundColor = UIColor.clearColor;
        self.exclusiveTouch = YES;

        UIColor *tint = item.tintColor;
        if (!tint) tint = item.destructive ? UIColor.systemRedColor : UIColor.secondaryLabelColor;

        UIImage *symbol = nil;
        if (item.systemImageName.length > 0) {
            UIImageSymbolConfiguration *cfg =
                [UIImageSymbolConfiguration configurationWithPointSize:kMenuIconPointSize
                                                               weight:UIImageSymbolWeightMedium];
            symbol = [UIImage systemImageNamed:item.systemImageName withConfiguration:cfg];
        }

        _iconTile = [[UIView alloc] initWithFrame:CGRectZero];
        _iconTile.backgroundColor = [tint colorWithAlphaComponent:0.14];
        _iconTile.layer.cornerRadius = 9.0;
        if (@available(iOS 13.0, *)) _iconTile.layer.cornerCurve = kCACornerCurveContinuous;
        _iconTile.userInteractionEnabled = NO;
        _iconTile.hidden = (symbol == nil);
        [self addSubview:_iconTile];

        _iconView = [[UIImageView alloc] initWithImage:symbol];
        _iconView.tintColor = tint;
        _iconView.contentMode = UIViewContentModeCenter;
        _iconView.userInteractionEnabled = NO;
        [_iconTile addSubview:_iconView];

        _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightRegular];
        _titleLabel.textColor = item.destructive ? UIColor.systemRedColor : UIColor.labelColor;
        _titleLabel.text = item.title;
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _titleLabel.userInteractionEnabled = NO;
        [self addSubview:_titleLabel];

        if (item.subtitle.length > 0) {
            _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            _subtitleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
            _subtitleLabel.textColor = item.destructive
                ? [UIColor.systemRedColor colorWithAlphaComponent:0.72]
                : UIColor.secondaryLabelColor;
            _subtitleLabel.text = item.subtitle;
            _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            _subtitleLabel.userInteractionEnabled = NO;
            [self addSubview:_subtitleLabel];
        }

        if (item.badgeText.length > 0) {
            _badgeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            _badgeLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
            _badgeLabel.textColor = tint;
            _badgeLabel.backgroundColor = [tint colorWithAlphaComponent:0.14];
            _badgeLabel.textAlignment = NSTextAlignmentCenter;
            _badgeLabel.layer.cornerRadius = 11.0;
            _badgeLabel.layer.masksToBounds = YES;
            _badgeLabel.text = item.badgeText;
            _badgeLabel.userInteractionEnabled = NO;
            [self addSubview:_badgeLabel];
        }

        if (item.checked) {
            UIImageSymbolConfiguration *checkCfg =
                [UIImageSymbolConfiguration configurationWithPointSize:15
                                                               weight:UIImageSymbolWeightSemibold];
            _checkView = [[UIImageView alloc] initWithImage:
                [UIImage systemImageNamed:@"checkmark" withConfiguration:checkCfg]];
            _checkView.tintColor = UIColor.systemBlueColor;
            _checkView.contentMode = UIViewContentModeCenter;
            _checkView.userInteractionEnabled = NO;
            [self addSubview:_checkView];
        }
    }
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.backgroundColor = highlighted ? UIColor.tertiarySystemFillColor : UIColor.clearColor;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;

    CGFloat iconX = kMenuHPadding;
    CGFloat iconY = (h - kMenuIconTileSide) / 2.0;
    self.iconTile.frame = CGRectMake(iconX, iconY, kMenuIconTileSide, kMenuIconTileSide);
    self.iconView.frame = self.iconTile.bounds;

    CGFloat trailingReserve = kMenuHPadding;
    if (self.checkView) {
        CGFloat side = 20.0;
        self.checkView.frame = CGRectMake(w - 14.0 - side, (h - side) / 2.0, side, side);
        trailingReserve = 14.0 + side + 8.0;
    }
    if (self.badgeLabel) {
        CGSize fit = [self.badgeLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, 24.0)];
        CGFloat bw = MAX(26.0, ceil(fit.width) + 14.0);
        CGFloat bh = 22.0;
        self.badgeLabel.frame = CGRectMake(w - 14.0 - bw, (h - bh) / 2.0, bw, bh);
        trailingReserve = 14.0 + bw + 8.0;
    }

    CGFloat textX = self.iconTile.hidden ? kMenuHPadding : (CGRectGetMaxX(self.iconTile.frame) + 11.0);
    CGFloat textW = MAX(0.0, w - textX - trailingReserve);
    CGFloat titleH = ceil(self.titleLabel.font.lineHeight);

    if (self.subtitleLabel) {
        CGFloat subH = ceil(self.subtitleLabel.font.lineHeight);
        CGFloat spacing = 1.0;
        CGFloat total = titleH + spacing + subH;
        CGFloat top = floor((h - total) / 2.0);
        self.titleLabel.frame = CGRectMake(textX, top, textW, titleH);
        self.subtitleLabel.frame = CGRectMake(textX, top + titleH + spacing, textW, subH);
    } else {
        self.titleLabel.frame = CGRectMake(textX, floor((h - titleH) / 2.0), textW, titleH);
    }
}

@end

#pragma mark - 菜单

@interface FLEXingActionMenu ()
@property (nonatomic, copy) NSString *menuTitle;
@property (nonatomic, copy) NSString *menuSubtitle;
@property (nonatomic, strong) UIImage *menuIcon;
@property (nonatomic, copy) NSArray<FLEXingActionMenuItem *> *items;
@property (nonatomic, strong) UIControl *overlay;
@property (nonatomic, strong) UIView *shadowView;
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, copy) void (^pendingHandler)(void);
@property (nonatomic, assign) BOOL dismissing;
@end

@implementation FLEXingActionMenu

+ (void)showWithTitle:(NSString *)title
             subtitle:(NSString *)subtitle
                 icon:(UIImage *)icon
                items:(NSArray<FLEXingActionMenuItem *> *)items
           anchorView:(UIView *)anchorView {
    if (items.count == 0) return;
    UIWindow *window = anchorView.window;
    if (!window) return;
    if (sVisibleMenu) [sVisibleMenu dismissAnimated:NO executeHandler:NO];

    FLEXingActionMenu *menu = [[FLEXingActionMenu alloc] init];
    menu.menuTitle = title;
    menu.menuSubtitle = subtitle;
    menu.menuIcon = icon;
    menu.items = items;
    sVisibleMenu = menu;
    [menu presentInWindow:window anchorView:anchorView];
}

- (void)presentInWindow:(UIWindow *)window anchorView:(UIView *)anchorView {
    CGRect windowBounds = window.bounds;
    CGFloat screenWidth = windowBounds.size.width;
    CGFloat screenHeight = windowBounds.size.height;
    UIEdgeInsets safeInsets = window.safeAreaInsets;
    CGFloat topSafe = MAX(safeInsets.top, 12.0);
    CGFloat bottomSafe = MAX(safeInsets.bottom, 12.0);

    // ── 尺寸：先算内容高度，超出屏幕可容纳高度时改为卡片内滚动 ──
    CGFloat hairline = FLEXingActionMenuHairline();
    CGFloat cardWidth = MIN(kMenuCardWidth, screenWidth - 24.0);
    CGFloat headerHeight = (self.menuTitle.length > 0 || self.menuSubtitle.length > 0)
        ? kMenuHeaderHeight : 0.0;

    CGFloat contentHeight = headerHeight;
    NSUInteger idx = 0;
    for (FLEXingActionMenuItem *item in self.items) {
        if (idx > 0) {
            if (item.separatorBefore) contentHeight += kMenuGroupGap;
            contentHeight += hairline;
        }
        contentHeight += (item.subtitle.length > 0) ? kMenuRowDualHeight : kMenuRowSlimHeight;
        idx++;
    }
    contentHeight += kMenuBottomInset;
    contentHeight = ceil(contentHeight);

    CGFloat maxCardHeight = MAX(200.0, screenHeight - topSafe - bottomSafe - 20.0);
    CGFloat cardHeight = MIN(contentHeight, maxCardHeight);
    BOOL needsScroll = contentHeight > cardHeight + 0.5;

    // ── 位置：优先后分组头右下方，放不下则翻到上方，再不行夹在安全区内 ──
    CGRect anchorRect = [anchorView convertRect:anchorView.bounds toView:window];
    CGFloat x = CGRectGetMaxX(anchorRect) - cardWidth;
    x = MAX(12.0, MIN(x, screenWidth - 12.0 - cardWidth));

    CGFloat yBelow = CGRectGetMaxY(anchorRect) + 4.0;
    CGFloat yAbove = CGRectGetMinY(anchorRect) - cardHeight - 4.0;
    CGFloat maxY = screenHeight - bottomSafe - 10.0 - cardHeight;
    CGFloat y;
    if (yBelow <= maxY) {
        y = yBelow;
    } else if (yAbove >= topSafe + 10.0) {
        y = yAbove;
    } else {
        y = MAX(topSafe + 10.0, MIN(yBelow, maxY));
    }

    // ── 遮罩 ──
    self.overlay = [[UIControl alloc] initWithFrame:windowBounds];
    self.overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.overlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.30];
    self.overlay.alpha = 0.0;
    [self.overlay addTarget:self action:@selector(overlayTapped) forControlEvents:UIControlEventTouchUpInside];
    [window addSubview:self.overlay];

    // ── 卡片：外层负责阴影，内层负责裁圆角 ──
    self.shadowView = [[UIView alloc] initWithFrame:CGRectMake(x, y, cardWidth, cardHeight)];
    self.shadowView.backgroundColor = UIColor.clearColor;
    self.shadowView.layer.shadowColor = UIColor.blackColor.CGColor;
    self.shadowView.layer.shadowOpacity = 0.20;
    self.shadowView.layer.shadowRadius = 24.0;
    self.shadowView.layer.shadowOffset = CGSizeMake(0.0, 12.0);
    self.shadowView.layer.shadowPath =
        [UIBezierPath bezierPathWithRoundedRect:self.shadowView.bounds
                                   cornerRadius:kMenuCornerRadius].CGPath;

    self.cardView = [[UIView alloc] initWithFrame:self.shadowView.bounds];
    self.cardView.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    self.cardView.layer.cornerRadius = kMenuCornerRadius;
    if (@available(iOS 13.0, *)) self.cardView.layer.cornerCurve = kCACornerCurveContinuous;
    self.cardView.clipsToBounds = YES;
    [self.shadowView addSubview:self.cardView];

    UIScrollView *scrollView = [[UIScrollView alloc] initWithFrame:self.cardView.bounds];
    scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scrollView.backgroundColor = UIColor.clearColor;
    scrollView.showsVerticalScrollIndicator = needsScroll;
    scrollView.scrollEnabled = needsScroll;
    scrollView.alwaysBounceVertical = needsScroll;
    scrollView.delaysContentTouches = NO;
    scrollView.canCancelContentTouches = NO;
    scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.cardView addSubview:scrollView];

    UIView *content = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, cardWidth, contentHeight)];
    content.backgroundColor = UIColor.clearColor;
    [scrollView addSubview:content];
    scrollView.contentSize = CGSizeMake(cardWidth, contentHeight);

    // ── 标题区：App 图标 + 名称 + 副标题 ──
    CGFloat cursorY = 0.0;
    if (headerHeight > 0) {
        CGFloat iconSide = 32.0;
        CGFloat iconX = kMenuHPadding;
        CGFloat textX = kMenuHPadding;
        if (self.menuIcon) {
            UIImageView *iconView = [[UIImageView alloc] initWithImage:self.menuIcon];
            iconView.frame = CGRectMake(iconX, (headerHeight - iconSide) / 2.0, iconSide, iconSide);
            iconView.layer.cornerRadius = 8.0;
            iconView.clipsToBounds = YES;
            iconView.contentMode = UIViewContentModeScaleAspectFill;
            [content addSubview:iconView];
            textX = iconX + iconSide + 10.0;
        }
        CGFloat textW = MAX(0.0, cardWidth - textX - kMenuHPadding);
        if (self.menuTitle.length > 0 && self.menuSubtitle.length > 0) {
            UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
            titleLabel.textColor = UIColor.labelColor;
            titleLabel.text = self.menuTitle;
            titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            CGFloat titleH = ceil(titleLabel.font.lineHeight);
            titleLabel.frame = CGRectMake(textX, 9.0, textW, titleH);
            [content addSubview:titleLabel];

            UILabel *subLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            subLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
            subLabel.textColor = UIColor.secondaryLabelColor;
            subLabel.text = self.menuSubtitle;
            subLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            CGFloat subH = ceil(subLabel.font.lineHeight);
            subLabel.frame = CGRectMake(textX, 9.0 + titleH + 1.0, textW, subH);
            [content addSubview:subLabel];
        } else {
            UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
            titleLabel.textColor = UIColor.labelColor;
            titleLabel.text = self.menuTitle.length > 0 ? self.menuTitle : self.menuSubtitle;
            titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            CGFloat titleH = ceil(titleLabel.font.lineHeight);
            titleLabel.frame = CGRectMake(textX, floor((headerHeight - titleH) / 2.0), textW, titleH);
            [content addSubview:titleLabel];
        }

        UIView *headerLine = [[UIView alloc] initWithFrame:
            CGRectMake(kMenuHPadding, headerHeight - hairline, cardWidth - kMenuHPadding * 2.0, hairline)];
        headerLine.backgroundColor = UIColor.separatorColor;
        [content addSubview:headerLine];
        cursorY = headerHeight;
    }

    // ── 操作行：着色图标底座 + 16pt 标题 + 12pt 副标题（可选）+ 勾选 / 角标 ──
    idx = 0;
    for (FLEXingActionMenuItem *item in self.items) {
        if (idx > 0) {
            if (item.separatorBefore) cursorY += kMenuGroupGap;
            CGFloat lineX = item.separatorBefore ? kMenuHPadding : 57.0;
            UIView *line = [[UIView alloc] initWithFrame:
                CGRectMake(lineX, cursorY, cardWidth - lineX, hairline)];
            line.backgroundColor = UIColor.separatorColor;
            [content addSubview:line];
            cursorY += hairline;
        }
        CGFloat rowHeight = (item.subtitle.length > 0) ? kMenuRowDualHeight : kMenuRowSlimHeight;
        FLEXingActionMenuRow *row = [[FLEXingActionMenuRow alloc] initWithItem:item];
        row.frame = CGRectMake(0.0, cursorY, cardWidth, rowHeight);
        [row addTarget:self action:@selector(rowTapped:) forControlEvents:UIControlEventTouchUpInside];
        [content addSubview:row];
        cursorY += rowHeight;
        idx++;
    }

    [window addSubview:self.shadowView];

    // ── 出现动画 ──
    self.shadowView.alpha = 0.0;
    self.shadowView.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [UIView animateWithDuration:0.22
                          delay:0.0
         usingSpringWithDamping:0.86
          initialSpringVelocity:0.4
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.overlay.alpha = 1.0;
        self.shadowView.alpha = 1.0;
        self.shadowView.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)rowTapped:(FLEXingActionMenuRow *)row {
    if (self.dismissing) return;
    self.pendingHandler = row.item.handler;
    [self dismissAnimated:YES executeHandler:YES];
}

- (void)overlayTapped {
    [self dismissAnimated:YES executeHandler:NO];
}

- (void)dismissAnimated:(BOOL)animated executeHandler:(BOOL)executeHandler {
    if (self.dismissing) return;
    self.dismissing = YES;

    void (^cleanup)(void) = ^{
        [self.overlay removeFromSuperview];
        [self.shadowView removeFromSuperview];
        if (sVisibleMenu == self) sVisibleMenu = nil;
        void (^handler)(void) = executeHandler ? self.pendingHandler : nil;
        self.pendingHandler = nil;
        if (handler) handler();
    };

    if (!animated) {
        cleanup();
        return;
    }
    [UIView animateWithDuration:0.15
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.overlay.alpha = 0.0;
        self.shadowView.alpha = 0.0;
        self.shadowView.transform = CGAffineTransformMakeScale(0.96, 0.96);
    } completion:^(BOOL finished) {
        cleanup();
    }];
}

@end
