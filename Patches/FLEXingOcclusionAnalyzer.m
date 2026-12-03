//
//  FLEXingOcclusionAnalyzer.m
//  FlexPatch — 父链占位分析器
//

#import "FLEXingOcclusionAnalyzer.h"

@interface FLEXingOcclusionAnalyzer ()
- (FLEXingOcclusionNode *)_classifyLayer:(UIView *)parent
                                   child:(UIView *)child
                                   depth:(NSInteger)depth;
@end

@interface FLEXingOcclusionNode ()
@property (nonatomic, weak) UIView *view;
@property (nonatomic) NSInteger depth;
@property (nonatomic) FLEXingOcclusionRole role;
@property (nonatomic) FLEXingOcclusionRecommendation recommendation;
@property (nonatomic, copy) NSArray<NSString *> *constraintIdentifiersToReclaim;
@property (nonatomic) BOOL constraintsRecoverable;
@property (nonatomic, copy) NSString *reasonText;
- (instancetype)initWithView:(UIView *)view
                       depth:(NSInteger)depth
                        role:(FLEXingOcclusionRole)role
              recommendation:(FLEXingOcclusionRecommendation)recommendation
 constraintIdentifiersToReclaim:(NSArray<NSString *> *)identifiers
                  reasonText:(NSString *)reasonText;
@end

@implementation FLEXingOcclusionNode

- (instancetype)initWithView:(UIView *)view
                       depth:(NSInteger)depth
                        role:(FLEXingOcclusionRole)role
              recommendation:(FLEXingOcclusionRecommendation)recommendation
 constraintIdentifiersToReclaim:(NSArray<NSString *> *)identifiers
                  reasonText:(NSString *)reasonText {
    self = [super init];
    if (self) {
        _view = view;
        _depth = depth;
        _role = role;
        _recommendation = recommendation;
        _constraintIdentifiersToReclaim = [identifiers copy] ?: @[];
        _constraintsRecoverable = YES;
        _reasonText = [reasonText copy] ?: @"";
    }
    return self;
}

@end

@interface FLEXingSiblingRelation ()
@property (nonatomic, weak) UIView *parentView;
@property (nonatomic) NSInteger siblingCount;
@property (nonatomic) NSInteger sameClassSiblingCount;
@property (nonatomic) NSInteger indexAmongSameClass;
@property (nonatomic) BOOL sameClassHideAffectsSiblings;
@property (nonatomic) BOOL parentIsStackView;
@property (nonatomic, copy) NSString *summaryText;
@end

@implementation FLEXingSiblingRelation
@end

// ─── 判定辅助 ────────────────────────────────────────────────────────────────

static BOOL FLEXingIsSystemClass(Class cls) {
    NSString *name = NSStringFromClass(cls);
    return [name hasPrefix:@"UI"] || [name hasPrefix:@"_UI"];
}

static BOOL FLEXingIsClearColor(UIColor *color) {
    if (!color) return YES;
    CGColorRef cgColor = color.CGColor;
    if (!cgColor) return YES;
    return CGColorGetAlpha(cgColor) < 0.01;
}

/// 本层自身是否承载可见内容（不是纯包裹容器）。
static BOOL FLEXingHasOwnVisibleContent(UIView *view) {
    if (!view) return NO;

    if (view.backgroundColor && !FLEXingIsClearColor(view.backgroundColor)) return YES;
    if (view.layer.borderWidth > 0) return YES;
    if (view.layer.shadowOpacity > 0) return YES;
    // layer.mask 本身不可见，不能作为"承载内容"依据。
    if (view.layer.contents != nil) return YES;

    for (CALayer *sublayer in view.layer.sublayers) {
        if ([sublayer isKindOfClass:[CAGradientLayer class]] ||
            [sublayer isKindOfClass:[CAShapeLayer class]]) {
            return YES;
        }
    }

    if ([view isKindOfClass:UILabel.class]) {
        UILabel *label = (UILabel *)view;
        if (label.text.length > 0 || label.attributedText.string.length > 0) return YES;
    }
    if ([view isKindOfClass:UIImageView.class]) {
        if (((UIImageView *)view).image != nil) return YES;
    }
    if ([view isKindOfClass:UIButton.class]) {
        UIButton *button = (UIButton *)view;
        if (button.currentTitle.length > 0 || button.currentImage != nil) return YES;
    }

    // 自定义 UIView 子类 + drawRect: 无法静态判断。保守策略：非系统类且只有一个
    // 子视图时按"有可见内容"处理，避免误判为纯包裹容器后被连带隐藏。
    if (!FLEXingIsSystemClass(view.class) && view.subviews.count == 1) return YES;

    return NO;
}

/// 引擎会清零「父视图上涉及目标视图的宽高约束」，分析器必须同样覆盖。
static void FLEXingCollectCandidateSizeConstraints(UIView *view,
                                                   NSMutableArray<NSLayoutConstraint *> *outConstraints) {
    if (!view) return;

    for (NSLayoutConstraint *c in view.constraints) {
        if (c.firstItem == view && c.secondItem == nil &&
            (c.firstAttribute == NSLayoutAttributeWidth ||
             c.firstAttribute == NSLayoutAttributeHeight)) {
            [outConstraints addObject:c];
        }
    }

    UIView *parent = view.superview;
    if (parent) {
        for (NSLayoutConstraint *c in parent.constraints) {
            if ((c.firstItem == view || c.secondItem == view) &&
                (c.firstAttribute == NSLayoutAttributeWidth ||
                 c.firstAttribute == NSLayoutAttributeHeight)) {
                [outConstraints addObject:c];
            }
        }
    }
}

static BOOL FLEXingConstraintInvolvesOtherLiveView(NSLayoutConstraint *constraint,
                                                   NSArray *excluding) {
    NSMutableArray *items = [NSMutableArray array];
    if (constraint.firstItem) [items addObject:constraint.firstItem];
    if (constraint.secondItem) [items addObject:constraint.secondItem];

    for (id item in items) {
        if ([excluding containsObject:item]) continue;

        if ([item isKindOfClass:UIView.class]) {
            UIView *other = (UIView *)item;
            // window == nil 但仍在视图树中的视图（转场/复用中）同样视为存活。
            if (other.window != nil || other.superview != nil) return YES;
        } else if ([item isKindOfClass:UILayoutGuide.class]) {
            UILayoutGuide *guide = (UILayoutGuide *)item;
            UIView *owner = guide.owningView;
            if (owner && ![excluding containsObject:owner]) return YES;
        }
    }
    return NO;
}

static BOOL FLEXingHasExplicitSizeConstraint(UIView *view) {
    for (NSLayoutConstraint *c in view.constraints) {
        if (c.firstItem == view && c.secondItem == nil &&
            (c.firstAttribute == NSLayoutAttributeWidth ||
             c.firstAttribute == NSLayoutAttributeHeight)) {
            return YES;
        }
    }
    return NO;
}

// ─── 分析器 ──────────────────────────────────────────────────────────────────

@implementation FLEXingOcclusionAnalyzer

+ (instancetype)sharedAnalyzer {
    static FLEXingOcclusionAnalyzer *analyzer;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ analyzer = [FLEXingOcclusionAnalyzer new]; });
    return analyzer;
}

- (NSArray<FLEXingOcclusionNode *> *)analyzeChainForView:(UIView *)view
                                                 maxDepth:(NSInteger)maxDepth {
    if (!view) return @[];
    if (maxDepth <= 0) maxDepth = 5;

    NSMutableArray<FLEXingOcclusionNode *> *nodes = [NSMutableArray array];

    // 首版一律建议 Hidden，保守；RemoveFromSuperview 不可恢复，不自动推断。
    [nodes addObject:[[FLEXingOcclusionNode alloc]
        initWithView:view
               depth:0
                role:FLEXingOcclusionRoleTarget
      recommendation:FLEXingOcclusionRecommendationHidden
constraintIdentifiersToReclaim:@[]
          reasonText:@"目标元素本身，建议隐藏"]];

    UIView *current = view;
    UIView *parent = view.superview;
    NSInteger depth = 1;

    while (parent && depth <= maxDepth) {
        FLEXingOcclusionNode *node = [self _classifyLayer:parent child:current depth:depth];

        // UIStackView 特判：隐藏 arranged subview 会自动抽离；但 Stack 自身若有显式
        // 宽高约束，隐藏后不会收缩，必须改为建议回收并从本层向上继续分析。
        if (node.role == FLEXingOcclusionRoleStackArrangedChild &&
            FLEXingHasExplicitSizeConstraint(parent)) {
            NSMutableArray<NSLayoutConstraint *> *candidates = [NSMutableArray array];
            FLEXingCollectCandidateSizeConstraints(parent, candidates);
            NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
            NSUInteger anonymous = 0;
            for (NSLayoutConstraint *c in candidates) {
                if (c.identifier.length > 0) [identifiers addObject:c.identifier];
                else anonymous++;
            }
            node.recommendation = identifiers.count > 0
                ? FLEXingOcclusionRecommendationReclaimConstraints
                : FLEXingOcclusionRecommendationReclaimFrame;
            node.constraintIdentifiersToReclaim = identifiers;
            node.constraintsRecoverable = (anonymous == 0);
            node.reasonText = @"UIStackView 排列子视图，但自身有显式宽高约束，需回收";
        }

        [nodes addObject:node];

        if (node.role == FLEXingOcclusionRoleSharedContainerStop ||
            node.role == FLEXingOcclusionRoleVisibleContentCarrier) {
            break;
        }

        current = parent;
        parent = parent.superview;
        depth++;
    }

    return nodes;
}

- (FLEXingOcclusionNode *)_classifyLayer:(UIView *)parent
                                   child:(UIView *)child
                                   depth:(NSInteger)depth {
    // 规则 0：UIStackView 特判，优先判断。必须用 arrangedSubviews 而不是 subviews。
    if ([parent isKindOfClass:UIStackView.class]) {
        UIStackView *stack = (UIStackView *)parent;
        if ([stack.arrangedSubviews containsObject:child]) {
            return [[FLEXingOcclusionNode alloc]
                initWithView:parent
                       depth:depth
                        role:FLEXingOcclusionRoleStackArrangedChild
              recommendation:FLEXingOcclusionRecommendationNone
    constraintIdentifiersToReclaim:@[]
                  reasonText:@"UIStackView 排列子视图，隐藏后自动抽离，无需回收约束"];
        }
    }

    // 规则 1：容器内还有其它子视图，不能整体处理。
    // 同时统计"与目标同类"的兄弟数量：这是按类名隐藏会误伤其它模块的根源。
    NSUInteger liveSiblingCount = 0;
    NSUInteger sameClassSiblingCount = 0;
    NSString *childClass = NSStringFromClass(child.class);
    for (UIView *sibling in parent.subviews) {
        if (sibling == child) continue;
        liveSiblingCount++;
        if ([NSStringFromClass(sibling.class) isEqualToString:childClass]) {
            sameClassSiblingCount++;
        }
    }
    if (liveSiblingCount > 0) {
        NSString *reason = [NSString stringWithFormat:@"容器内还有 %lu 个其它子视图，不能整体处理",
                            (unsigned long)liveSiblingCount];
        if (sameClassSiblingCount > 0) {
            reason = [reason stringByAppendingFormat:
                      @"；其中 %lu 个与目标同类，按类隐藏会一起消失，应改为按序号精确隐藏",
                      (unsigned long)sameClassSiblingCount];
        }
        return [[FLEXingOcclusionNode alloc]
            initWithView:parent
                   depth:depth
                    role:FLEXingOcclusionRoleSharedContainerStop
          recommendation:FLEXingOcclusionRecommendationNone
constraintIdentifiersToReclaim:@[]
              reasonText:reason];
    }

    // 规则 2：本层自身承载可见内容，保留用户决定权。
    if (FLEXingHasOwnVisibleContent(parent)) {
        return [[FLEXingOcclusionNode alloc]
            initWithView:parent
                   depth:depth
                    role:FLEXingOcclusionRoleVisibleContentCarrier
          recommendation:FLEXingOcclusionRecommendationManualConfirm
constraintIdentifiersToReclaim:@[]
              reasonText:@"该层自身有可见内容，隐藏可能影响其它展示，需用户确认"];
    }

    // 规则 3：纯包裹容器，检查尺寸来源。
    NSMutableArray<NSLayoutConstraint *> *candidates = [NSMutableArray array];
    FLEXingCollectCandidateSizeConstraints(parent, candidates);

    NSMutableArray<NSLayoutConstraint *> *sharedConstraints = [NSMutableArray array];
    NSMutableArray<NSLayoutConstraint *> *reclaimable = [NSMutableArray array];
    NSArray *excluding = @[parent, child];
    for (NSLayoutConstraint *c in candidates) {
        if (FLEXingConstraintInvolvesOtherLiveView(c, excluding)) {
            [sharedConstraints addObject:c];
        } else {
            [reclaimable addObject:c];
        }
    }

    if (sharedConstraints.count > 0 && reclaimable.count == 0) {
        return [[FLEXingOcclusionNode alloc]
            initWithView:parent
                   depth:depth
                    role:FLEXingOcclusionRoleConstraintShared
          recommendation:FLEXingOcclusionRecommendationNone
constraintIdentifiersToReclaim:@[]
              reasonText:@"宽高约束与其它视图共享，回收会误伤，已跳过"];
    }

    NSMutableArray<NSString *> *namedIdentifiers = [NSMutableArray array];
    NSUInteger anonymousCount = 0;
    for (NSLayoutConstraint *c in reclaimable) {
        if (c.identifier.length > 0) {
            [namedIdentifiers addObject:c.identifier];
        } else {
            anonymousCount++;
        }
    }

    if (namedIdentifiers.count > 0) {
        NSString *reason = @"纯包裹容器，回收自身宽高约束即可让其收缩为 0";
        if (anonymousCount > 0) {
            reason = [reason stringByAppendingFormat:@"（%lu 条匿名约束不可恢复，回收后需重启还原）",
                      (unsigned long)anonymousCount];
        }
        FLEXingOcclusionNode *node = [[FLEXingOcclusionNode alloc]
            initWithView:parent
                   depth:depth
                    role:FLEXingOcclusionRolePureWrapper
          recommendation:FLEXingOcclusionRecommendationReclaimConstraints
constraintIdentifiersToReclaim:namedIdentifiers
              reasonText:reason];
        // 存在匿名约束时整层无法完全恢复，标记为不可恢复。
        node.constraintsRecoverable = (anonymousCount == 0);
        return node;
    }

    if (anonymousCount > 0) {
        // 全部匿名时无法归档恢复，退化为回收 frame，避免生成不可恢复的约束规则。
        return [[FLEXingOcclusionNode alloc]
            initWithView:parent
                   depth:depth
                    role:FLEXingOcclusionRolePureWrapper
          recommendation:FLEXingOcclusionRecommendationReclaimFrame
constraintIdentifiersToReclaim:@[]
              reasonText:@"宽高约束均为匿名，无法归档恢复；建议回收 frame"];
    }

    // 规则 4：无显式宽高约束，靠 intrinsicContentSize 被子视图撑开。
    return [[FLEXingOcclusionNode alloc]
        initWithView:parent
               depth:depth
                role:FLEXingOcclusionRolePureWrapper
      recommendation:FLEXingOcclusionRecommendationReclaimFrame
constraintIdentifiersToReclaim:@[]
          reasonText:@"无显式宽高约束，建议回收 frame"];
}

// 兄弟关系分析：解决"A/B/C/D 同类名，隐藏 C 却把其它一起隐藏"的误伤问题。
- (FLEXingSiblingRelation *)analyzeSiblingsForView:(UIView *)view {
    FLEXingSiblingRelation *relation = [FLEXingSiblingRelation new];

    UIView *parent = view.superview;
    relation.parentView = parent;
    if (!view || !parent) {
        relation.summaryText = @"无法获取父容器，只能按类名匹配";
        return relation;
    }

    NSString *viewClass = NSStringFromClass(view.class);
    NSInteger siblingCount = 0;
    NSInteger sameClassCount = 0;
    NSInteger indexAmongSameClass = 0;
    for (UIView *sibling in parent.subviews) {
        siblingCount++;
        if (![NSStringFromClass(sibling.class) isEqualToString:viewClass]) continue;
        if (sibling == view) indexAmongSameClass = sameClassCount;
        sameClassCount++;
    }

    relation.siblingCount = siblingCount;
    relation.sameClassSiblingCount = sameClassCount;
    relation.indexAmongSameClass = indexAmongSameClass;
    relation.sameClassHideAffectsSiblings = sameClassCount > 1;
    relation.parentIsStackView = [parent isKindOfClass:UIStackView.class];

    if (sameClassCount <= 1) {
        relation.summaryText = @"父级内没有同类兄弟，按类隐藏只影响当前元素";
        return relation;
    }

    NSMutableString *text = [NSMutableString stringWithFormat:
        @"父级 %@ 内还有 %ld 个同类元素（同名共 %ld 个），按类隐藏会一起消失；可在父级按序号精确隐藏第 %ld 个",
        NSStringFromClass(parent.class),
        (long)(sameClassCount - 1),
        (long)sameClassCount,
        (long)(indexAmongSameClass + 1)];
    if (relation.parentIsStackView) {
        [text appendString:@"（父级是 UIStackView，隐藏后自动抽离，不会留空位）"];
    }
    relation.summaryText = text;
    return relation;
}

@end
