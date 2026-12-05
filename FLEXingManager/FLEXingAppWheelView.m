//
//  FLEXingAppWheelView.m
//  FLEXingManager
//

#import "FLEXingAppWheelView.h"
#import <math.h>

static CGFloat const FLEXingWheelItemWidth = 66.0;
static CGFloat const FLEXingWheelItemHeight = 94.0;
static CGFloat const FLEXingWheelSpacing = 12.0;
static CGFloat const FLEXingWheelIconSide = 54.0;

@implementation FLEXingAppWheelItem
@end

#pragma mark - 滚轮单元

@interface FLEXingAppWheelCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@end

@implementation FLEXingAppWheelCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.contentView.backgroundColor = UIColor.clearColor;

        _iconView = [[UIImageView alloc] initWithFrame:
                     CGRectMake((FLEXingWheelItemWidth - FLEXingWheelIconSide) / 2.0,
                                4.0, FLEXingWheelIconSide, FLEXingWheelIconSide)];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.clipsToBounds = YES;
        _iconView.layer.cornerRadius = FLEXingWheelIconSide * 0.22;
        [self.contentView addSubview:_iconView];

        _nameLabel = [[UILabel alloc] initWithFrame:
                      CGRectMake(0, 4.0 + FLEXingWheelIconSide + 4.0,
                                 FLEXingWheelItemWidth, 26.0)];
        _nameLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
        _nameLabel.textColor = UIColor.secondaryLabelColor;
        _nameLabel.textAlignment = NSTextAlignmentCenter;
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _nameLabel.numberOfLines = 2;
        [self.contentView addSubview:_nameLabel];
    }
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.iconView.image = nil;
    self.nameLabel.text = nil;
    self.contentView.transform = CGAffineTransformIdentity;
    self.contentView.alpha = 1.0;
}

@end

#pragma mark - 滚轮视图

@interface FLEXingAppWheelView () <UICollectionViewDataSource,
                                   UICollectionViewDelegateFlowLayout,
                                   UIScrollViewDelegate>
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, assign, readwrite) NSInteger selectedIndex;
@end

@implementation FLEXingAppWheelView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.clipsToBounds = YES;
        _selectedIndex = 0;
        _emptyText = @"暂无有规则的 App";

        UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
        layout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
        layout.itemSize = CGSizeMake(FLEXingWheelItemWidth, FLEXingWheelItemHeight);
        layout.minimumLineSpacing = FLEXingWheelSpacing;
        layout.minimumInteritemSpacing = 0;
        // 上下各留 3pt，使 94pt 的块在 100pt 高的滚轮里垂直居中。
        layout.sectionInset = UIEdgeInsetsMake(3.0, 0, 3.0, 0);

        _collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero
                                             collectionViewLayout:layout];
        _collectionView.translatesAutoresizingMaskIntoConstraints = NO;
        _collectionView.backgroundColor = UIColor.clearColor;
        _collectionView.showsHorizontalScrollIndicator = NO;
        _collectionView.alwaysBounceHorizontal = YES;
        _collectionView.decelerationRate = UIScrollViewDecelerationRateFast;
        _collectionView.dataSource = self;
        _collectionView.delegate = self;
        [_collectionView registerClass:FLEXingAppWheelCell.class
            forCellWithReuseIdentifier:@"FLEXingAppWheelCell"];
        [self addSubview:_collectionView];

        [NSLayoutConstraint activateConstraints:@[
            [_collectionView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_collectionView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [_collectionView.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_collectionView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        ]];

        _emptyLabel = [[UILabel alloc] init];
        _emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _emptyLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        _emptyLabel.textColor = UIColor.tertiaryLabelColor;
        _emptyLabel.textAlignment = NSTextAlignmentCenter;
        _emptyLabel.text = _emptyText;
        _emptyLabel.hidden = YES;
        [self addSubview:_emptyLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_emptyLabel.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_emptyLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_emptyLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:16.0],
            [_emptyLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-16.0],
        ]];
    }
    return self;
}

#pragma mark - 数据

- (void)setItems:(NSArray<FLEXingAppWheelItem *> *)items {
    _items = [items copy];

    BOOL empty = _items.count == 0;
    self.collectionView.hidden = empty;
    self.emptyLabel.hidden = !empty;
    self.emptyLabel.text = self.emptyText;

    [self.collectionView reloadData];
    if (self.selectedIndex >= (NSInteger)_items.count) {
        self.selectedIndex = MAX(0, (NSInteger)_items.count - 1);
    }
    [self updateContentInset];
    [self scrollToSelectedIndexAnimated:NO];
}

- (void)setEmptyText:(NSString *)emptyText {
    _emptyText = [emptyText copy];
    self.emptyLabel.text = _emptyText;
}

- (void)selectItemAtIndex:(NSInteger)index animated:(BOOL)animated {
    NSInteger clamped = [self clampedIndex:index];
    self.selectedIndex = clamped;
    [self scrollToSelectedIndexAnimated:animated];
}

- (NSInteger)clampedIndex:(NSInteger)index {
    if (self.items.count == 0) return 0;
    return MAX(0, MIN((NSInteger)self.items.count - 1, index));
}

- (CGFloat)stride {
    return FLEXingWheelItemWidth + FLEXingWheelSpacing;
}

/// 左右各留半个屏幕宽度减半个块宽的空白，使首尾图标也能滚到正中。
- (void)updateContentInset {
    CGFloat width = CGRectGetWidth(self.collectionView.bounds);
    if (width <= 0) return;
    CGFloat inset = MAX(0, floor((width - FLEXingWheelItemWidth) / 2.0));
    UIEdgeInsets current = self.collectionView.contentInset;
    if (fabs(current.left - inset) > 0.5 || fabs(current.right - inset) > 0.5) {
        self.collectionView.contentInset = UIEdgeInsetsMake(0, inset, 0, inset);
    }
}

- (void)scrollToSelectedIndexAnimated:(BOOL)animated {
    if (self.items.count == 0) return;
    CGFloat offset = (CGFloat)self.selectedIndex * [self stride];
    [self.collectionView setContentOffset:CGPointMake(offset, 0) animated:animated];
    [self updateCellAppearance];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.collectionView.bounds);
    if (width <= 0) return;
    CGFloat inset = MAX(0, floor((width - FLEXingWheelItemWidth) / 2.0));
    if (fabs(self.collectionView.contentInset.left - inset) > 0.5) {
        BOOL scrolling = self.collectionView.isDragging || self.collectionView.isDecelerating;
        self.collectionView.contentInset = UIEdgeInsetsMake(0, inset, 0, inset);
        // 宽度变化（旋转 / 首帧布局）时重新把选中项摆正；用户正在拖动则不打断。
        if (!scrolling) [self scrollToSelectedIndexAnimated:NO];
    }
    [self updateCellAppearance];
}

#pragma mark - 视觉

/// 居中的图标最大最亮，两侧逐级缩小变淡，形成「滚轮」的层次感。
- (void)updateCellAppearance {
    if (self.items.count == 0) return;
    CGFloat centerX = self.collectionView.contentOffset.x
        + CGRectGetWidth(self.collectionView.bounds) / 2.0;
    for (UICollectionViewCell *cell in self.collectionView.visibleCells) {
        if (![cell isKindOfClass:FLEXingAppWheelCell.class]) continue;
        FLEXingAppWheelCell *appCell = (FLEXingAppWheelCell *)cell;
        CGFloat distance = fabs(cell.center.x - centerX);
        CGFloat ratio = MIN(1.0, distance / [self stride]);
        appCell.contentView.transform = CGAffineTransformMakeScale(1.0 - 0.16 * ratio,
                                                                   1.0 - 0.16 * ratio);
        appCell.contentView.alpha = 1.0 - 0.45 * ratio;

        NSIndexPath *indexPath = [self.collectionView indexPathForCell:cell];
        BOOL selected = indexPath && indexPath.item == self.selectedIndex;
        appCell.iconView.layer.borderWidth = selected ? 2.5 : 0.0;
        appCell.iconView.layer.borderColor = selected
            ? UIColor.systemBlueColor.CGColor : UIColor.clearColor.CGColor;
        appCell.nameLabel.textColor = selected ? UIColor.labelColor : UIColor.secondaryLabelColor;
        appCell.nameLabel.font = selected
            ? [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold]
            : [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
    }
}

#pragma mark - UICollectionView

- (NSInteger)numberOfSectionsInCollectionView:(UICollectionView *)collectionView { return 1; }

- (NSInteger)collectionView:(UICollectionView *)collectionView
     numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)self.items.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    FLEXingAppWheelCell *cell = [collectionView
        dequeueReusableCellWithReuseIdentifier:@"FLEXingAppWheelCell"
                                  forIndexPath:indexPath];
    if (indexPath.item < (NSInteger)self.items.count) {
        FLEXingAppWheelItem *item = self.items[(NSUInteger)indexPath.item];
        cell.iconView.image = item.icon;
        cell.nameLabel.text = item.displayName;
    }
    return cell;
}

- (void)collectionView:(UICollectionView *)collectionView
        didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    NSInteger index = [self clampedIndex:indexPath.item];
    BOOL changed = index != self.selectedIndex;
    [self selectItemAtIndex:index animated:YES];
    [self updateCellAppearance];
    if (changed && self.onSelect) self.onSelect(index);
}

#pragma mark - 滚动吸附

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    [self updateCellAppearance];
}

- (void)scrollViewWillEndDragging:(UIScrollView *)scrollView
                     withVelocity:(CGPoint)velocity
              targetContentOffset:(inout CGPoint *)targetContentOffset {
    if (self.items.count == 0) return;
    NSInteger index = [self clampedIndex:(NSInteger)round(targetContentOffset->x / [self stride])];
    // 以块为单位吸附，保证松手后一定有一个图标停在正中。
    targetContentOffset->x = (CGFloat)index * [self stride];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    [self snapToNearestItem];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) [self snapToNearestItem];
}

- (void)snapToNearestItem {
    if (self.items.count == 0) return;
    NSInteger index = [self clampedIndex:(NSInteger)round(self.collectionView.contentOffset.x
                                                          / [self stride])];
    CGFloat target = (CGFloat)index * [self stride];
    if (fabs(self.collectionView.contentOffset.x - target) > 0.5) {
        [self.collectionView setContentOffset:CGPointMake(target, 0) animated:YES];
    }
    BOOL changed = index != self.selectedIndex;
    self.selectedIndex = index;
    [self updateCellAppearance];
    if (changed && self.onSelect) self.onSelect(index);
}

@end
