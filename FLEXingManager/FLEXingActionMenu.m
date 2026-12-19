//
//  FLEXingActionMenu.m
//  FLEXingManager
//
//  视觉规范与 FLEXingNoticePanel / FLEXingShareCenter 对齐：
//    · 卡片：systemBackground、16pt 连续圆角、0.5pt 分隔色描边、轻微阴影；
//    · 遮罩：0.45 黑；入场 0.18s 淡入 + 1.03→1 缩放，退场 0.16s；
//    · 字体：标题 16 semibold / 行标题 16 regular / 副标题 12 / 角标 12 等宽数字；
//    · 图标：单色 SF Symbol（普通 secondaryLabel，删除红，勾选蓝），不再用彩色方块底。
//

#import "FLEXingActionMenu.h"
#import "FLEXingDesignSystem.h"

static const CGFloat kMenuCardWidth      = 300.0;
static const CGFloat kMenuInset          = 16.0;
static const CGFloat kMenuHeaderHeight   = 56.0;
static const CGFloat kMenuRowSlimHeight  = 44.0;
static const CGFloat kMenuRowDualHeight  = 54.0;
static const CGFloat kMenuIconColumn     = 22.0;
static const CGFloat kMenuIconPointSize  = 16.0;
static const CGFloat kMenuTextGap        = 10.0;
static const CGFloat kMenuGroupGap       = 6.0;
static const CGFloat kMenuBottomInset    = 6.0;

static FLEXingActionMenu *sVisibleMenu = nil;

@implementation FLEXingActionMenuItem

+ (instancetype)itemWithTitle:(NSString *)title
                     subtitle:(NSString *)subtitle
                  systemImage:(NSString *)systemImage
                  destructive:(BOOL)destructive
                      checked:(BOOL)checked
              separatorBefore:(BOOL)separatorBefore
                    badgeText:(NSString *)badgeText
                      handler:(void (^)(void))handler {
    FLEXingActionMenuItem *item = [[FLEXingActionMenuItem alloc] init];
    item.title = title;
    item.subtitle = subtitle;
    item.systemImageName = systemImage;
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

        UIColor *iconColor = item.isDestructive
            ? FLEXingDSColorDanger() : FLEXingDSColorTextSecondary();
        UIImage *symbol = FLEXingDSSymbol(item.systemImageName,
                                          kMenuIconPointSize, UIImageSymbolWeightMedium);
        if (symbol) {
            _iconView = [[UIImageView alloc] initWithImage:symbol];
            _iconView.tintColor = iconColor;
            _iconView.contentMode = UIViewContentModeCenter;
            _iconView.userInteractionEnabled = NO;
            [self addSubview:_iconView];
        }

        _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _titleLabel.font = FLEXingDSFontRowTitle();
        _titleLabel.textColor = item.isDestructive
            ? FLEXingDSColorDanger() : FLEXingDSColorTextPrimary();
        _titleLabel.text = item.title;
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _titleLabel.userInteractionEnabled = NO;
        [self addSubview:_titleLabel];

        if (item.subtitle.length > 0) {
            _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            _subtitleLabel.font = FLEXingDSFontFootnote();
            _subtitleLabel.textColor = item.isDestructive
                ? [FLEXingDSColorDanger() colorWithAlphaComponent:0.72]
                : FLEXingDSColorTextSecondary();
            _subtitleLabel.text = item.subtitle;
            _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            _subtitleLabel.userInteractionEnabled = NO;
            [self addSubview:_subtitleLabel];
        }

        if (item.badgeText.length > 0) {
            _badgeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            _badgeLabel.font = FLEXingDSFontNumeric(12.0);
            _badgeLabel.textColor = FLEXingDSColorWarning();
            _badgeLabel.backgroundColor = FLEXingDSColorWarningTint();
            _badgeLabel.textAlignment = NSTextAlignmentCenter;
            _badgeLabel.layer.cornerRadius = 11.0;
            _badgeLabel.layer.masksToBounds = YES;
            _badgeLabel.text = item.badgeText;
            _badgeLabel.userInteractionEnabled = NO;
            [self addSubview:_badgeLabel];
        }

        if (item.checked) {
            UIImage *check = FLEXingDSSymbol(@"checkmark", 15.0, UIImageSymbolWeightSemibold);
            if (check) {
                _checkView = [[UIImageView alloc] initWithImage:check];
                _checkView.tintColor = FLEXingDSColorAccent();
                _checkView.contentMode = UIViewContentModeCenter;
                _checkView.userInteractionEnabled = NO;
                [self addSubview:_checkView];
            }
        }
    }
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.backgroundColor = highlighted ? FLEXingDSColorFillSubtle() : UIColor.clearColor;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;

    CGFloat textX = kMenuInset;
    if (self.iconView) {
        self.iconView.frame = CGRectMake(kMenuInset, (h - kMenuIconColumn) / 2.0,
                                         kMenuIconColumn, kMenuIconColumn);
        textX = kMenuInset + kMenuIconColumn + kMenuTextGap;
    }

    CGFloat trailingReserve = kMenuInset;
    if (self.checkView) {
        CGFloat side = 20.0;
        self.checkView.frame = CGRectMake(w - kMenuInset - side, (h - side) / 2.0, side, side);
        trailingReserve = kMenuInset + side + 8.0;
    }
    if (self.badgeLabel) {
        CGSize fit = [self.badgeLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, 24.0)];
        CGFloat bw = MAX(26.0, ceil(fit.width) + 14.0);
        CGFloat bh = 22.0;
        self.badgeLabel.frame = CGRectMake(w - kMenuInset - bw, (h - bh) / 2.0, bw, bh);
        trailingReserve = kMenuInset + bw + 8.0;
    }

    CGFloat textW = MAX(0.0, w - textX - trailingReserve);
    CGFloat titleH = ceil(self.titleLabel.font.lineHeight);
    if (self.subtitleLabel) {
        CGFloat subH = ceil(self.subtitleLabel.font.lineHeight);
        CGFloat total = titleH + 1.0 + subH;
        CGFloat top = floor((h - total) / 2.0);
        self.titleLabel.frame = CGRectMake(textX, top, textW, titleH);
        self.subtitleLabel.frame = CGRectMake(textX, top + titleH + 1.0, textW, subH);
    } else {
        self.titleLabel.frame = CGRectMake(textX, floor((h - titleH) / 2.0), textW, titleH);
    }
}

@end

#pragma mark - 卡片（描边随深浅模式刷新）

@interface FLEXingActionMenuCardView : UIView
@end

@implementation FLEXingActionMenuCardView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = FLEXingDSColorPanelSurface();
        self.layer.cornerRadius = FLEXingDSRadiusPanel();
        if (@available(iOS 13.0, *)) self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.borderWidth = FLEXingDSHairline();
        self.layer.borderColor = FLEXingDSColorSeparator().CGColor;
        self.clipsToBounds = YES;
    }
    return self;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    self.layer.borderColor = FLEXingDSColorSeparator().CGColor;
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
@property (nonatomic, strong) FLEXingActionMenuCardView *cardView;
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
    CGFloat hairline = FLEXingDSHairline();

    // ── 尺寸：先算内容高度；超过屏幕可容纳高度时改为卡片内滚动 ──
    CGFloat cardWidth = MIN(kMenuCardWidth, screenWidth - kMenuInset * 2.0);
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

    // ── 位置：优先挂在分组头「…」正下方，放不下则翻到上方 ──
    CGRect anchorRect = [anchorView convertRect:anchorView.bounds toView:window];
    CGFloat x = CGRectGetMaxX(anchorRect) - cardWidth;
    x = MAX(kMenuInset, MIN(x, screenWidth - kMenuInset - cardWidth));

    CGFloat yBelow = CGRectGetMaxY(anchorRect) + 6.0;
    CGFloat yAbove = CGRectGetMinY(anchorRect) - cardHeight - 6.0;
    CGFloat topLimit = topSafe + 10.0;
    CGFloat bottomLimit = screenHeight - bottomSafe - 10.0;
    CGFloat y;
    if (yBelow + cardHeight <= bottomLimit) {
        y = yBelow;
    } else if (yAbove >= topLimit) {
        y = yAbove;
    } else {
        y = MAX(topLimit, MIN(yBelow, bottomLimit - cardHeight));
    }

    // ── 遮罩 ──
    self.overlay = [[UIControl alloc] initWithFrame:windowBounds];
    self.overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.overlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:FLEXingDSDimAlpha()];
    self.overlay.alpha = 0.0;
    [self.overlay addTarget:self action:@selector(overlayTapped) forControlEvents:UIControlEventTouchUpInside];
    [window addSubview:self.overlay];

    // ── 卡片：外层阴影，内层圆角裁切 ──
    self.shadowView = [[UIView alloc] initWithFrame:CGRectMake(x, y, cardWidth, cardHeight)];
    self.shadowView.backgroundColor = UIColor.clearColor;
    self.shadowView.layer.shadowColor = UIColor.blackColor.CGColor;
    self.shadowView.layer.shadowOpacity = 0.12;
    self.shadowView.layer.shadowRadius = 18.0;
    self.shadowView.layer.shadowOffset = CGSizeMake(0.0, 8.0);
    self.shadowView.layer.shadowPath =
        [UIBezierPath bezierPathWithRoundedRect:self.shadowView.bounds
                                   cornerRadius:FLEXingDSRadiusPanel()].CGPath;

    self.cardView = [[FLEXingActionMenuCardView alloc] initWithFrame:self.shadowView.bounds];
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

    // ── 标题区：App 图标 + 应用名 + 规则摘要 ──
    CGFloat cursorY = 0.0;
    if (headerHeight > 0) {
        CGFloat iconSide = 28.0;
        CGFloat textX = kMenuInset;
        if (self.menuIcon) {
            UIImageView *iconView = [[UIImageView alloc] initWithImage:self.menuIcon];
            iconView.frame = CGRectMake(kMenuInset, (headerHeight - iconSide) / 2.0,
                                        iconSide, iconSide);
            iconView.layer.cornerRadius = 7.0;
            if (@available(iOS 13.0, *)) iconView.layer.cornerCurve = kCACornerCurveContinuous;
            iconView.clipsToBounds = YES;
            iconView.contentMode = UIViewContentModeScaleAspectFill;
            [content addSubview:iconView];
            textX = kMenuInset + iconSide + kMenuTextGap;
        }
        CGFloat textW = MAX(0.0, cardWidth - textX - kMenuInset);

        if (self.menuSubtitle.length > 0) {
            UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            titleLabel.font = FLEXingDSFontCardTitle();
            titleLabel.textColor = FLEXingDSColorTextPrimary();
            titleLabel.text = self.menuTitle;
            titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            CGFloat titleH = ceil(titleLabel.font.lineHeight);

            UILabel *subLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            subLabel.font = FLEXingDSFontFootnote();
            subLabel.textColor = FLEXingDSColorTextSecondary();
            subLabel.text = self.menuSubtitle;
            subLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            CGFloat subH = ceil(subLabel.font.lineHeight);

            CGFloat total = titleH + 1.0 + subH;
            CGFloat top = floor((headerHeight - total) / 2.0);
            titleLabel.frame = CGRectMake(textX, top, textW, titleH);
            subLabel.frame = CGRectMake(textX, top + titleH + 1.0, textW, subH);
            [content addSubview:titleLabel];
            [content addSubview:subLabel];
        } else {
            UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
            titleLabel.font = FLEXingDSFontCardTitle();
            titleLabel.textColor = FLEXingDSColorTextPrimary();
            titleLabel.text = self.menuTitle;
            titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            CGFloat titleH = ceil(titleLabel.font.lineHeight);
            titleLabel.frame = CGRectMake(textX, floor((headerHeight - titleH) / 2.0), textW, titleH);
            [content addSubview:titleLabel];
        }

        UIView *headerLine = [[UIView alloc] initWithFrame:
            CGRectMake(kMenuInset, headerHeight - hairline, cardWidth - kMenuInset * 2.0, hairline)];
        headerLine.backgroundColor = FLEXingDSColorSeparator();
        [content addSubview:headerLine];
        cursorY = headerHeight;
    }

    // ── 操作行 ──
    idx = 0;
    for (FLEXingActionMenuItem *item in self.items) {
        if (idx > 0) {
            if (item.separatorBefore) cursorY += kMenuGroupGap;
            CGFloat lineX = item.separatorBefore
                ? kMenuInset : (kMenuInset + kMenuIconColumn + kMenuTextGap);
            UIView *line = [[UIView alloc] initWithFrame:
                CGRectMake(lineX, cursorY, cardWidth - lineX, hairline)];
            line.backgroundColor = FLEXingDSColorSeparator();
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

    // ── 出现动画：与提示面板一致（淡入 + 1.03→1） ──
    self.shadowView.alpha = 0.0;
    CGFloat presentScale = FLEXingDSPanelPresentScale();
    self.shadowView.transform = CGAffineTransformMakeScale(presentScale, presentScale);
    [UIView animateWithDuration:FLEXingDSAnimationPanelPresent()
                          delay:0.0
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
    CGFloat dismissScale = FLEXingDSPanelDismissScale();
    [UIView animateWithDuration:FLEXingDSAnimationPanelDismiss()
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.overlay.alpha = 0.0;
        self.shadowView.alpha = 0.0;
        self.shadowView.transform = CGAffineTransformMakeScale(dismissScale, dismissScale);
    } completion:^(BOOL finished) {
        cleanup();
    }];
}

@end
