//
//  FLEXingAppWheelView.m
//  FLEXingManager
//
//  两种布局，按「一圈 App 能否占满一屏」自动切换：
//   · 循环模式（占得满）：数据首尾相接重复若干组，滚动到缓冲边缘时无感回卷，
//     永远能一直滚；停下时**正中间**那个图标就是选中项，左右两侧始终有图标，
//     视觉上以选中项为中心左右对称。
//   · 对称模式（占不满）：不循环（否则一屏里会重复出现同一批 App），只放一组，
//     整体水平居中、左右留白相等，所有 App 一次可见，点选即切换。
//

#import "FLEXingAppWheelView.h"
#import <math.h>

static CGFloat const FLEXingWheelItemWidth = 66.0;
static CGFloat const FLEXingWheelItemHeight = 94.0;
static CGFloat const FLEXingWheelSpacing = 12.0;
static CGFloat const FLEXingWheelIconSide = 54.0;

/// 循环模式的虚拟组数：按 App 数量动态取奇数，中间那一组是初始落点。
/// 流畅度优先：虚拟 cell 总数控制在约 1200 个，组数上限 51、下限 21。
/// 21 组缓冲足够一次快速滑动；每次停止后都会归一化回中间组，不会累积漂移。
static NSInteger FLEXingWheelRepeatCount(NSInteger itemCount) {
    if (itemCount <= 0) return 1;
    NSInteger repeat = (NSInteger)(1200 / itemCount);
    if (repeat < 21) repeat = 21;
    if (repeat > 51) repeat = 51;
    if (repeat % 2 == 0) repeat += 1; // 奇数：中间组唯一
    return repeat;
}

@implementation FLEXingAppWheelItem
@end

#pragma mark - 滚轮单元

@interface FLEXingAppWheelCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
/// 选中外观缓存：滚动每帧只更新 transform/alpha，只有「中间项变了」才改字体/边框。
@property (nonatomic, assign) BOOL selectedAppearance;
- (void)setSelectedAppearance:(BOOL)selected;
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
    [self setSelectedAppearance:NO];
}

- (void)setSelectedAppearance:(BOOL)selected {
    if (_selectedAppearance == selected) return;
    _selectedAppearance = selected;
    self.iconView.layer.borderWidth = selected ? 2.5 : 0.0;
    self.iconView.layer.borderColor = selected
        ? UIColor.systemBlueColor.CGColor : UIColor.clearColor.CGColor;
    self.nameLabel.textColor = selected ? UIColor.labelColor : UIColor.secondaryLabelColor;
    self.nameLabel.font = selected
        ? [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold]
        : [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
}

@end

#pragma mark - 滚轮视图

@interface FLEXingAppWheelView () <UICollectionViewDataSource,
                                   UICollectionViewDelegateFlowLayout,
                                   UIScrollViewDelegate>
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UICollectionViewFlowLayout *flowLayout;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, assign, readwrite) NSInteger selectedIndex;
/// 是否循环（一圈占满一屏且至少 2 个 App）；否则对称居中平铺。
@property (nonatomic, assign) BOOL looping;
/// 循环模式下的虚拟组数 / 虚拟 cell 总数 / 一组宽度。
@property (nonatomic, assign) NSInteger repeatCount;
@property (nonatomic, assign) NSInteger virtualCount;
@property (nonatomic, assign) CGFloat groupWidth;
/// 上一次布局宽度，用于旋转 / 首帧布局后重算模式。
@property (nonatomic, assign) CGFloat lastWidth;
/// scrollViewDidScroll 里改 contentOffset 的防递归标志。
@property (nonatomic, assign) BOOL rebasing;
@end

@implementation FLEXingAppWheelView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.clipsToBounds = YES;
        _selectedIndex = 0;
        _emptyText = @"暂无有规则的 App";
        _lastWidth = 0;

        UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
        layout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
        layout.itemSize = CGSizeMake(FLEXingWheelItemWidth, FLEXingWheelItemHeight);
        layout.minimumLineSpacing = FLEXingWheelSpacing;
        layout.minimumInteritemSpacing = 0;
        // 上下各留 3pt，使 94pt 的块在 100pt 高的滚轮里垂直居中；
        // 左右留白在 reconfigure 里按模式动态设置。
        layout.sectionInset = UIEdgeInsetsMake(3.0, 0, 3.0, 0);
        _flowLayout = layout;

        _collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero
                                             collectionViewLayout:layout];
        _collectionView.translatesAutoresizingMaskIntoConstraints = NO;
        _collectionView.backgroundColor = UIColor.clearColor;
        _collectionView.showsHorizontalScrollIndicator = NO;
        _collectionView.decelerationRate = UIScrollViewDecelerationRateFast;
        if ([_collectionView respondsToSelector:@selector(setContentInsetAdjustmentBehavior:)]) {
            _collectionView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
        }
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

#pragma mark - 几何

- (CGFloat)stride {
    return FLEXingWheelItemWidth + FLEXingWheelSpacing;
}

/// 一组 App 实际占用的宽度（最后一个块后面不再加间距）。
- (CGFloat)oneGroupContentWidth {
    NSInteger count = (NSInteger)self.items.count;
    if (count == 0) return 0;
    return (CGFloat)count * [self stride] - FLEXingWheelSpacing;
}

- (NSInteger)clampedIndex:(NSInteger)index {
    if (self.items.count == 0) return 0;
    return MAX(0, MIN((NSInteger)self.items.count - 1, index));
}

/// 中间组的起始虚拟下标。
- (NSInteger)middleGroupStart {
    return (self.repeatCount / 2) * (NSInteger)self.items.count;
}

#pragma mark - 数据 / 模式

- (void)setItems:(NSArray<FLEXingAppWheelItem *> *)items {
    BOOL sameIdentity = [self itemsHaveSameIdentity:items];
    _items = [items copy];

    BOOL empty = _items.count == 0;
    self.collectionView.hidden = empty;
    self.emptyLabel.hidden = !empty;
    self.emptyLabel.text = self.emptyText;

    if (self.selectedIndex >= (NSInteger)_items.count) {
        self.selectedIndex = MAX(0, (NSInteger)_items.count - 1);
    }

    // viewWillAppear / 规则增删刷新时，App 顺序和数量通常没变。
    // 这种高频路径只更新可见 cell，不 reloadData、不重算 layout、不重置 offset，
    // 避免 Tab 切换或返回时整条滚轮闪一下。
    if (sameIdentity) {
        [self refreshVisibleCells];
        return;
    }
    [self reconfigure];
}

- (BOOL)itemsHaveSameIdentity:(NSArray<FLEXingAppWheelItem *> *)items {
    if (items.count != self.items.count) return NO;
    for (NSUInteger i = 0; i < items.count; i++) {
        NSString *oldID = self.items[i].bundleIdentifier ?: @"";
        NSString *newID = items[i].bundleIdentifier ?: @"";
        if (![oldID isEqualToString:newID]) return NO;
    }
    return YES;
}

- (void)refreshVisibleCells {
    NSInteger count = (NSInteger)self.items.count;
    if (count == 0) return;
    for (UICollectionViewCell *cell in self.collectionView.visibleCells) {
        if (![cell isKindOfClass:FLEXingAppWheelCell.class]) continue;
        NSIndexPath *indexPath = [self.collectionView indexPathForCell:cell];
        if (!indexPath) continue;
        FLEXingAppWheelItem *item = self.items[(NSUInteger)(indexPath.item % count)];
        FLEXingAppWheelCell *appCell = (FLEXingAppWheelCell *)cell;
        appCell.iconView.image = item.icon;
        appCell.nameLabel.text = item.displayName;
    }
}

- (void)setEmptyText:(NSString *)emptyText {
    _emptyText = [emptyText copy];
    self.emptyLabel.text = _emptyText;
}

/// 依据当前宽度决定循环 / 对称模式，重建数据源并把选中项摆正。
/// reloadData 之后必须 layoutIfNeeded 再设 offset，否则 contentSize 尚未更新，
/// offset 会被 clamp 回 0 —— 这正是旧版「最左才是选中」的根因。
- (void)reconfigure {
    CGFloat width = CGRectGetWidth(self.collectionView.bounds);
    NSInteger count = (NSInteger)self.items.count;
    self.lastWidth = width;

    if (count == 0 || width <= 0) {
        self.looping = NO;
        self.repeatCount = 1;
        self.virtualCount = count;
        self.groupWidth = 0;
        self.collectionView.scrollEnabled = NO;
        [self.collectionView reloadData];
        return;
    }

    // 一圈占不满一屏 → 对称模式：不循环，避免屏幕上重复出现同一批 App。
    BOOL looping = count >= 2 && [self oneGroupContentWidth] >= width;
    self.looping = looping;
    self.repeatCount = looping ? FLEXingWheelRepeatCount(count) : 1;
    self.virtualCount = looping ? count * self.repeatCount : count;
    self.groupWidth = (CGFloat)count * [self stride];

    CGFloat inset;
    if (looping) {
        // 左右各留「半屏减半块」，使任意块都能滚到正中。
        inset = MAX(0, floor((width - FLEXingWheelItemWidth) / 2.0));
    } else {
        // 整组居中：左右留白相等，形成对称式布局。
        inset = MAX(0, floor((width - [self oneGroupContentWidth]) / 2.0));
    }
    // 留白走 flow layout 的 sectionInset，而不是 scrollView.contentInset：
    // sectionInset 会真实计入内容坐标系，cell.frame.x 与 contentOffset 同坐标系，
    // 「第 i 块居中 ⇔ offset = i * stride」才严格成立，按 cell.center 算缩放/高亮
    // 也不会整体偏移半个屏幕（旧版「最左是选中」的根因）。
    // 改 inset / reloadData / 设 offset 都会触发 scrollViewDidScroll，统一屏蔽。
    self.rebasing = YES;
    self.flowLayout.sectionInset = UIEdgeInsetsMake(3.0, inset, 3.0, inset);
    [self.flowLayout invalidateLayout];
    self.collectionView.contentInset = UIEdgeInsetsZero;
    self.collectionView.scrollEnabled = looping;
    self.collectionView.alwaysBounceHorizontal = looping;

    [self.collectionView reloadData];
    [self.collectionView layoutIfNeeded];

    CGFloat initialOffset = looping
        ? (CGFloat)([self middleGroupStart] + self.selectedIndex) * [self stride]
        : 0.0;
    [self.collectionView setContentOffset:CGPointMake(initialOffset, 0) animated:NO];
    self.rebasing = NO;
    [self updateCellAppearance];
}

- (void)selectItemAtIndex:(NSInteger)index animated:(BOOL)animated {
    NSInteger clamped = [self clampedIndex:index];
    // 数据刷新时经常重复选中同一个 App：不重置 offset、不打断正在进行的滚动。
    if (clamped == self.selectedIndex) {
        [self updateCellAppearance];
        return;
    }
    self.selectedIndex = clamped;
    if (!self.looping || self.items.count == 0) {
        [self updateCellAppearance];
        return;
    }

    NSInteger count = (NSInteger)self.items.count;
    CGFloat stride = [self stride];
    // 保持当前所在的虚拟组，避免只为了换个选中项就多滚一整圈。
    NSInteger currentVirtual = (NSInteger)round(self.collectionView.contentOffset.x / stride);
    NSInteger group = (NSInteger)floor((double)currentVirtual / (double)count);
    NSInteger targetVirtual = group * count + clamped;
    [self scrollToVirtualIndex:targetVirtual animated:animated];
}

- (void)scrollToVirtualIndex:(NSInteger)virtualIndex animated:(BOOL)animated {
    if (self.items.count == 0 || !self.looping) {
        [self updateCellAppearance];
        return;
    }
    CGFloat offset = (CGFloat)virtualIndex * [self stride];
    [self.collectionView setContentOffset:CGPointMake(offset, 0) animated:animated];
    [self updateCellAppearance];
}

/// 把 offset 平移整数个「组宽」回到中间组：内容首尾相接，视觉完全不变，
/// 这样长时间反复滚动也不会逐渐漂到物理边界。
- (void)rebaseToMiddleGroupIfNeeded {
    if (!self.looping || self.items.count == 0) return;
    CGFloat gw = self.groupWidth;
    if (gw <= 0) return;
    CGFloat middle = (CGFloat)(self.repeatCount / 2) * gw;
    CGFloat offset = self.collectionView.contentOffset.x;
    CGFloat groups = floor((offset - middle) / gw);
    CGFloat target = offset - groups * gw;
    if (fabs(target - offset) > 0.5) {
        self.rebasing = YES;
        self.collectionView.contentOffset = CGPointMake(target, 0);
        self.rebasing = NO;
    }
}

#pragma mark - 布局

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.collectionView.bounds);
    if (width <= 0) return;
    if (fabs(width - self.lastWidth) > 0.5) {
        // 旋转 / 首帧布局导致宽度变化：重算模式并重新摆正；拖动中不打断。
        BOOL scrolling = self.collectionView.isDragging || self.collectionView.isDecelerating;
        if (!scrolling) [self reconfigure];
    }
    // 滚动外观统一由 scrollViewDidScroll 驱动，避免 layout 期间每帧重复计算。
}

#pragma mark - 视觉

/// 正中间的图标最大最亮并带蓝框（即选中项），两侧逐级缩小变淡。
/// 单个 cell 在显示前也走这里，避免首帧先以 1.0 倍出现、下一帧才缩到目标尺寸。
- (void)updateAppearanceForCell:(FLEXingAppWheelCell *)appCell {
    if (self.items.count == 0) return;
    CGFloat stride = [self stride];
    CGFloat centerX = self.collectionView.contentOffset.x
        + CGRectGetWidth(self.collectionView.bounds) / 2.0;
    CGFloat distance = fabs(appCell.center.x - centerX);
    // 对称模式一屏放得下：所有图标等大等亮，只用蓝框区分选中，保持左右对称。
    CGFloat ratio = self.looping ? MIN(1.0, distance / stride) : 0.0;
    appCell.contentView.transform = CGAffineTransformMakeScale(1.0 - 0.16 * ratio,
                                                               1.0 - 0.16 * ratio);
    appCell.contentView.alpha = 1.0 - 0.45 * ratio;

    BOOL selected;
    if (self.looping) {
        selected = distance < stride * 0.5;
    } else {
        NSIndexPath *indexPath = [self.collectionView indexPathForCell:appCell];
        selected = indexPath && indexPath.item == self.selectedIndex;
    }
    // setter 内部有状态缓存，只有中间项真正变化时才碰 font/border。
    [appCell setSelectedAppearance:selected];
}

/// 循环模式下「选中」按几何中心判定，滚动时高亮自然跟着中间走。
- (void)updateCellAppearance {
    if (self.items.count == 0) return;
    for (UICollectionViewCell *cell in self.collectionView.visibleCells) {
        if (![cell isKindOfClass:FLEXingAppWheelCell.class]) continue;
        [self updateAppearanceForCell:(FLEXingAppWheelCell *)cell];
    }
}

#pragma mark - UICollectionView

- (NSInteger)numberOfSectionsInCollectionView:(UICollectionView *)collectionView { return 1; }

- (NSInteger)collectionView:(UICollectionView *)collectionView
     numberOfItemsInSection:(NSInteger)section {
    return self.virtualCount;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    FLEXingAppWheelCell *cell = [collectionView
        dequeueReusableCellWithReuseIdentifier:@"FLEXingAppWheelCell"
                                  forIndexPath:indexPath];
    NSInteger count = (NSInteger)self.items.count;
    if (count > 0) {
        NSInteger real = indexPath.item % count;
        FLEXingAppWheelItem *item = self.items[(NSUInteger)real];
        cell.iconView.image = item.icon;
        cell.nameLabel.text = item.displayName;
    }
    [self updateAppearanceForCell:cell];
    return cell;
}

- (void)collectionView:(UICollectionView *)collectionView
       willDisplayCell:(UICollectionViewCell *)cell
    forItemAtIndexPath:(NSIndexPath *)indexPath {
    if ([cell isKindOfClass:FLEXingAppWheelCell.class]) {
        [self updateAppearanceForCell:(FLEXingAppWheelCell *)cell];
    }
}

- (void)collectionView:(UICollectionView *)collectionView
        didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    NSInteger count = (NSInteger)self.items.count;
    if (count == 0) return;
    NSInteger real = indexPath.item % count;
    // 点「当前已选中」的图标 = 直接打开 App；点其它图标仍只负责滚动切换，
    // 避免用户滑选 App 时误触启动。
    if (real == self.selectedIndex) {
        if (self.onActivate) self.onActivate(real);
        return;
    }

    self.selectedIndex = real;
    // 点哪个就把哪个滚到正中（循环模式）；对称模式一屏放得下，只换高亮。
    if (self.looping) [self scrollToVirtualIndex:indexPath.item animated:YES];
    else [self updateCellAppearance];
    if (self.onSelect) self.onSelect(real);
}

#pragma mark - 滚动 / 吸附 / 回卷

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    // 回卷 / 重建期间的嵌套回调直接跳过，减少每帧重复遍历 visibleCells。
    if (self.rebasing) return;
    [self updateCellAppearance];
    if (!self.looping || self.groupWidth <= 0) return;

    // 极端快速滑动的边界兜底：越过一整组缓冲时平移一组宽度回来。
    // 因为数据是首尾相接重复的，这个「瞬移」在视觉上无缝。
    CGFloat gw = self.groupWidth;
    CGFloat offset = scrollView.contentOffset.x;
    CGFloat lower = gw;
    CGFloat upper = gw * (CGFloat)(self.repeatCount - 1);
    CGFloat target = offset;
    // 一次极快滑动可能跨过多组，循环平移直到落回缓冲区间。
    while (target < lower) target += gw;
    while (target > upper) target -= gw;
    if (fabs(target - offset) > 0.5) {
        self.rebasing = YES;
        scrollView.contentOffset = CGPointMake(target, 0);
        self.rebasing = NO;
    }
}

- (void)scrollViewWillEndDragging:(UIScrollView *)scrollView
                     withVelocity:(CGPoint)velocity
              targetContentOffset:(inout CGPoint *)targetContentOffset {
    if (!self.looping || self.items.count == 0) return;
    CGFloat stride = [self stride];
    NSInteger virtualIndex = (NSInteger)round(targetContentOffset->x / stride);
    // 以块为单位吸附，保证松手后一定有一个图标停在正中。
    targetContentOffset->x = (CGFloat)virtualIndex * stride;
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    [self snapToNearestItem];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) [self snapToNearestItem];
}

- (void)scrollViewDidEndScrollingAnimation:(UIScrollView *)scrollView {
    // 吸附或点击滚动结束后都归一化回中间组，避免长时间使用逐渐漂到边界。
    [self rebaseToMiddleGroupIfNeeded];
}

- (void)snapToNearestItem {
    if (!self.looping || self.items.count == 0) {
        [self updateCellAppearance];
        return;
    }
    CGFloat stride = [self stride];
    CGFloat offset = self.collectionView.contentOffset.x;
    NSInteger virtualIndex = (NSInteger)round(offset / stride);
    CGFloat target = (CGFloat)virtualIndex * stride;
    BOOL animating = fabs(offset - target) > 0.5;
    if (animating) {
        [self.collectionView setContentOffset:CGPointMake(target, 0) animated:YES];
    }

    NSInteger count = (NSInteger)self.items.count;
    NSInteger real = virtualIndex % count;
    if (real < 0) real += count;
    BOOL changed = real != self.selectedIndex;
    self.selectedIndex = real;
    [self updateCellAppearance];
    // 吸附无需动画时立刻归一化；需要动画则等动画结束再做，避免打断减速。
    if (!animating) [self rebaseToMiddleGroupIfNeeded];
    if (changed && self.onSelect) self.onSelect(real);
}

@end
