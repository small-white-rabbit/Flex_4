//
//  FLEXingRuleDisplayCell.m
//

#import "FLEXingRuleDisplayCell.h"

#pragma mark - 跑马灯容器（超出宽度才滚动）

@interface FLEXingMarqueeView : UIView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, strong) UIFont *font;
@property (nonatomic, strong) UIColor *textColor;
- (void)stopMarquee;
@end

@implementation FLEXingMarqueeView {
    UIScrollView *_scrollView;
    UILabel *_label;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.clipsToBounds = YES;
        _scrollView = [[UIScrollView alloc] init];
        _scrollView.scrollEnabled = NO;
        _scrollView.userInteractionEnabled = NO;
        _scrollView.showsHorizontalScrollIndicator = NO;
        _scrollView.showsVerticalScrollIndicator = NO;
        _scrollView.backgroundColor = UIColor.clearColor;
        _scrollView.clipsToBounds = YES;
        _label = [[UILabel alloc] init];
        _label.numberOfLines = 1;
        _label.lineBreakMode = NSLineBreakByClipping;
        _label.backgroundColor = UIColor.clearColor;
        [_scrollView addSubview:_label];
        [self addSubview:_scrollView];
    }
    return self;
}

- (void)setText:(NSString *)text {
    if (_text == text || [_text isEqualToString:text]) return;
    _text = [text copy];
    _label.text = _text;
    [self setNeedsLayout];
}

- (void)setFont:(UIFont *)font {
    _font = font;
    _label.font = font;
    [self setNeedsLayout];
}

- (void)setTextColor:(UIColor *)textColor {
    _textColor = textColor;
    _label.textColor = textColor;
}

- (void)stopMarquee {
    [_scrollView.layer removeAnimationForKey:@"marquee"];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _scrollView.frame = self.bounds;
    [self updateMarquee];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self updateMarquee];
}

- (void)updateMarquee {
    [_scrollView.layer removeAnimationForKey:@"marquee"];
    _scrollView.contentOffset = CGPointZero;

    CGFloat width = self.bounds.size.width;
    CGFloat height = self.bounds.size.height;
    if (width <= 0 || height <= 0) return;

    CGFloat textWidth = ceil([_label sizeThatFits:CGSizeMake(CGFLOAT_MAX, height)].width);
    _label.frame = CGRectMake(0, 0, textWidth, height);
    _scrollView.contentSize = CGSizeMake(textWidth, height);

    CGFloat overflow = textWidth - width;
    if (overflow <= 2.0 || !self.window || _label.text.length == 0) return;

    // 匀速往返：首尾各停 0.8s，中间按 30pt/s 滚动，长文本不会一闪而过。
    const CGFloat speed = 30.0;
    const CGFloat pause = 0.8;
    CGFloat moveDuration = overflow / speed;
    CGFloat total = moveDuration + pause * 2.0;

    CAKeyframeAnimation *animation = [CAKeyframeAnimation animationWithKeyPath:@"bounds.origin.x"];
    animation.values = @[@0.0, @0.0, @(overflow), @(overflow)];
    animation.keyTimes = @[@0.0, @(pause / total), @((pause + moveDuration) / total), @1.0];
    animation.duration = total;
    animation.repeatCount = HUGE_VALF;
    animation.autoreverses = YES;
    animation.calculationMode = kCAAnimationLinear;
    [_scrollView.layer addAnimation:animation forKey:@"marquee"];
}

@end

#pragma mark - 三行规则 cell

@implementation FLEXingRuleDisplayCell {
    FLEXingMarqueeView *_targetView;
    UIView *_targetDot;
}

+ (CGFloat)rowHeight {
    return 70.0;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        _nameLabel.textColor = UIColor.labelColor;
        _nameLabel.numberOfLines = 1;
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

        _targetView = [[FLEXingMarqueeView alloc] init];
        _targetView.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        _targetView.textColor = UIColor.secondaryLabelColor;

        // 返回值类型色点：放在左侧留白里，不挤占现有三行文字排版。
        _targetDot = [[UIView alloc] init];
        _targetDot.hidden = YES;
        _targetDot.layer.cornerRadius = 4.0;

        _actionLabel = [[UILabel alloc] init];
        _actionLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        _actionLabel.textColor = UIColor.secondaryLabelColor;
        _actionLabel.numberOfLines = 1;
        _actionLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_targetView];
        [self.contentView addSubview:_actionLabel];
        [self.contentView addSubview:_targetDot];
    }
    return self;
}

- (void)setTargetText:(NSString *)text dotColor:(UIColor *)dotColor {
    _targetView.text = text ?: @"";
    _targetDot.backgroundColor = dotColor;
    _targetDot.hidden = (dotColor == nil);
}

- (void)prepareForReuse {
    [super prepareForReuse];
    [_targetView stopMarquee];
    _targetDot.backgroundColor = nil;
    _targetDot.hidden = YES;
    _nameLabel.textColor = UIColor.labelColor;
    _actionLabel.textColor = UIColor.secondaryLabelColor;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // contentView 已扣除 accessoryView / 多选勾选框，直接用固定左右边距即可。
    CGFloat width = self.contentView.bounds.size.width;
    const CGFloat leading = 16.0;
    const CGFloat trailing = 16.0;
    CGFloat contentWidth = MAX(0.0, width - leading - trailing);

    _nameLabel.frame = CGRectMake(leading, 7.0, contentWidth, 20.0);
    _targetView.frame = CGRectMake(leading, 29.0, contentWidth, 16.0);
    _actionLabel.frame = CGRectMake(leading, 47.0, contentWidth, 16.0);
    // 色点与第二行垂直居中对齐，位于 leading 左侧留白，不影响文字布局。
    _targetDot.frame = CGRectMake(4.0, 33.0, 8.0, 8.0);
}

@end
