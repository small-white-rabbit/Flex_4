//
//  FLEXingViewEngine.m
//  FlexPatch
//

#import "FLEXingViewEngine.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

/// 记录某个视图已经应用过哪些规则，避免重复触发（例如 removeFromSuperview 后重插）
static const void *kFLEXingAppliedRuleUUIDsKey = &kFLEXingAppliedRuleUUIDsKey;

/// 占位回收：追加的高度约束统一打这个标识，恢复时可精确摘除。
static NSString * const kFLEXingCollapseHeightIdentifier = @"flexpatch.collapse.height";
/// 同一视图实例是否已经执行过占位回收（防止 layoutSubviews 反复调用死循环）。
static const void *kFLEXingCollapseAppliedKey = &kFLEXingCollapseAppliedKey;
/// 实际被压扁的容器（可能是目标视图自身，也可能是广告专用槽位父容器）。
static const void *kFLEXingCollapsedContainerKey = &kFLEXingCollapsedContainerKey;
/// 被归零高度约束的原始 constant（挂在约束对象上，恢复时写回）。
static const void *kFLEXingOriginalConstantKey = &kFLEXingOriginalConstantKey;
/// 被降优先级的最小高度约束（height >= N）的原始 priority。
static const void *kFLEXingOriginalPriorityKey = &kFLEXingOriginalPriorityKey;
/// 纯 frame 布局被压扁前的原始 frame。
static const void *kFLEXingOriginalFrameKey = &kFLEXingOriginalFrameKey;

static void FLEXingCollapseSpaceForViewDepth(UIView *view, NSInteger depth);

// ─── 持久隐藏（抗复用）────────────────────────────────────────────────────────
// 普通 Hidden 规则只在视图首次出现时设置一次；cell 复用或 App 重新赋值 hidden
// 后会失效。这里在目标类的 -layoutSubviews 上装一个钩子，每次布局后强制隐藏。

@interface FLEXingPersistentHideRecord : NSObject
@property (nonatomic, assign) Class cls;
@property (nonatomic, assign) IMP originalIMP;
@property (nonatomic, assign) BOOL addedMethod;
@property (nonatomic, strong) NSMutableSet<NSString *> *ruleUUIDs;
@end

@implementation FLEXingPersistentHideRecord
@end

static NSMutableDictionary<NSString *, FLEXingPersistentHideRecord *> *FLEXingPersistentHideMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

static void FLEXingPersistentHideLayoutSubviews(id self, SEL _cmd) {
    // 找到 self 最近的被 Hook 类，保证子类自己的 layoutSubviews 不被跳过。
    FLEXingPersistentHideRecord *matched = nil;
    Class cursor = [self class];
    while (cursor && !matched) {
        matched = FLEXingPersistentHideMap()[NSStringFromClass(cursor)];
        cursor = class_getSuperclass(cursor);
    }
    if (matched && matched.originalIMP) {
        ((void (*)(id, SEL))matched.originalIMP)(self, _cmd);
    }
    if ([self isKindOfClass:[UIView class]]) {
        UIView *view = (UIView *)self;
        view.hidden = YES;
        // 约束变更不放在 layoutSubviews 内部做，避免触发二次布局；下一轮主循环回收占位。
        dispatch_async(dispatch_get_main_queue(), ^{
            FLEXingCollapseSpaceForViewDepth(view, 0);
        });
    }
}

/// 与 ReclaimConstraints 清零范围保持一致的候选约束集合：
/// 自身宽高约束 + 父视图上涉及该视图的宽高约束。
static NSArray<NSLayoutConstraint *> *FLEXingCandidateSizeConstraintsForView(UIView *view) {
    NSMutableArray<NSLayoutConstraint *> *result = [NSMutableArray array];
    if (!view) return result;

    for (NSLayoutConstraint *c in view.constraints) {
        if (c.firstItem == view && c.secondItem == nil &&
            (c.firstAttribute == NSLayoutAttributeWidth ||
             c.firstAttribute == NSLayoutAttributeHeight)) {
            [result addObject:c];
        }
    }

    UIView *parent = view.superview;
    if (parent) {
        for (NSLayoutConstraint *c in parent.constraints) {
            if ((c.firstItem == view || c.secondItem == view) &&
                (c.firstAttribute == NSLayoutAttributeWidth ||
                 c.firstAttribute == NSLayoutAttributeHeight)) {
                [result addObject:c];
            }
        }
    }
    return result;
}

/// 约束是否引用了除目标视图之外的存活视图。
/// window == nil 但仍在视图树中的视图（转场/复用中）同样视为存活。
static BOOL FLEXingConstraintInvolvesOtherLiveView(NSLayoutConstraint *constraint, NSArray *excluding) {
    NSMutableArray *items = [NSMutableArray array];
    if (constraint.firstItem) [items addObject:constraint.firstItem];
    if (constraint.secondItem) [items addObject:constraint.secondItem];

    for (id item in items) {
        if ([excluding containsObject:item]) continue;

        if ([item isKindOfClass:UIView.class]) {
            UIView *other = (UIView *)item;
            if (other.window != nil || other.superview != nil) return YES;
        } else if ([item isKindOfClass:UILayoutGuide.class]) {
            UILayoutGuide *guide = (UILayoutGuide *)item;
            UIView *owner = guide.owningView;
            if (owner && ![excluding containsObject:owner]) return YES;
        }
    }
    return NO;
}

// ─── 占位回收（去留白）──────────────────────────────────────────────────────
// 单纯 hidden 只是不绘制，Auto Layout 仍按约束为它保留宽高 —— 这就是"广告没了、
// 空白还在"的根因。这里的策略是逐级把"负责这块空间的容器"压扁：
//   1. UIStackView 的 arrangedSubview：hidden 即自动收拢，直接结束；
//   2. 父容器是这块广告的专用槽位（只有一个子视图）→ 折叠父容器，
//      连它自带的内边距、背景、固定高度一起收掉；
//   3. 否则归零目标视图自身/父视图上的高度约束；
//   4. 再补一条 height=0 的必选（优先级 999，可被系统安全打破）约束兜底；
//   5. 非 Auto Layout 视图直接 frame 高度归零。
// 每一步都受"系统关键容器保护"约束，绝不折叠 cell / scrollView / VC 根视图。

/// 框架关键容器：折叠会破坏列表、导航或页面根布局，一律不动。
static BOOL FLEXingIsProtectedSpaceView(UIView *view) {
    if (!view) return YES;
    if ([view isKindOfClass:[UIWindow class]]) return YES;
    if ([view isKindOfClass:[UIScrollView class]]) return YES;          // 含 UITableView / UICollectionView
    if ([view isKindOfClass:[UITableViewCell class]]) return YES;
    if ([view isKindOfClass:[UICollectionReusableView class]]) return YES; // 含 UICollectionViewCell
    if ([view isKindOfClass:[UIAlertController class]]) return YES;
    if ([view isKindOfClass:[UINavigationBar class]]) return YES;
    if ([view isKindOfClass:[UITabBar class]]) return YES;
    if ([view isKindOfClass:[UIToolbar class]]) return YES;
    return NO;
}

/// 该视图是否是某个 UIViewController 的根视图：折叠它等于隐藏整个页面。
static BOOL FLEXingViewIsViewControllerRoot(UIView *view) {
    if (!view) return NO;
    id next = view.nextResponder;
    if (![next isKindOfClass:[UIViewController class]]) return NO;
    return [(UIViewController *)next view] == view;
}

/// 父容器是否只是这块广告的"专用槽位"：
/// 只有一个子视图，且不是框架容器 / VC 根视图 / cell 的内容容器。
static BOOL FLEXingIsDedicatedAdSlot(UIView *parent, UIView *child) {
    if (!parent || parent.subviews.count != 1 || parent.subviews.firstObject != child) return NO;
    if (FLEXingIsProtectedSpaceView(parent)) return NO;
    if (FLEXingViewIsViewControllerRoot(parent)) return NO;
    // cell 的 contentView：折叠它不会改变固定行高，还可能破坏 cell 复用。
    UIView *grandparent = parent.superview;
    if ([grandparent isKindOfClass:[UITableViewCell class]] ||
        [grandparent isKindOfClass:[UICollectionReusableView class]]) return NO;
    return YES;
}

/// 遍历视图自身与其父视图持有的约束。
static void FLEXingEnumerateViewConstraints(UIView *view, void (^block)(NSLayoutConstraint *c)) {
    if (!view || !block) return;
    for (NSLayoutConstraint *c in [view.constraints copy]) block(c);
    UIView *parent = view.superview;
    if (parent) {
        for (NSLayoutConstraint *c in [parent.constraints copy]) block(c);
    }
}

/// 归零「目标视图高度 == 固定值」的约束（宽度由 ReclaimConstraints 负责）。
/// 只处理 secondItem 为空的自高度约束，避免误改比例约束（view.height = 0.5*parent.height）。
/// 原始 constant 归档到约束对象上，恢复时写回。
static void FLEXingZeroHeightConstraintsForView(UIView *view) {
    FLEXingEnumerateViewConstraints(view, ^(NSLayoutConstraint *c) {
        if (c.firstItem != view || c.firstAttribute != NSLayoutAttributeHeight ||
            c.secondItem != nil) return;

        if (c.relation == NSLayoutRelationGreaterThanOrEqual) {
            // height >= N：改 constant 无法变矮，直接把优先级降到最低，让 height=0 生效。
            if (c.priority > 1) {
                if (!objc_getAssociatedObject(c, kFLEXingOriginalPriorityKey)) {
                    objc_setAssociatedObject(c, kFLEXingOriginalPriorityKey,
                                             @(c.priority), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                c.priority = 1;
            }
            return;
        }

        if (c.relation == NSLayoutRelationEqual && c.constant != 0) {
            if (!objc_getAssociatedObject(c, kFLEXingOriginalConstantKey)) {
                objc_setAssociatedObject(c, kFLEXingOriginalConstantKey,
                                         @(c.constant), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            c.constant = 0;
        }
    });
}

/// 为视图追加 height=0 约束；已存在则把 constant 拉回 0。
static void FLEXingInstallZeroHeightConstraint(UIView *view) {
    if (!view) return;
    for (NSLayoutConstraint *c in view.constraints) {
        if ([c.identifier isEqualToString:kFLEXingCollapseHeightIdentifier] &&
            c.firstItem == view && c.firstAttribute == NSLayoutAttributeHeight) {
            if (c.constant != 0) c.constant = 0;
            if (!c.active) c.active = YES;
            return;
        }
    }
    NSLayoutConstraint *constraint = [NSLayoutConstraint constraintWithItem:view
                                                                  attribute:NSLayoutAttributeHeight
                                                                  relatedBy:NSLayoutRelationEqual
                                                                     toItem:nil
                                                                  attribute:NSLayoutAttributeNotAnAttribute
                                                                 multiplier:1.0
                                                                   constant:0];
    constraint.identifier = kFLEXingCollapseHeightIdentifier;
    // 999：足够强以压住固有内容高度，又不会被 Auto Layout 当作无法满足的必选约束。
    constraint.priority = UILayoutPriorityRequired - 1;
    [view addConstraint:constraint];
}

/// 摘除本引擎追加的 height=0 约束（恢复时调用）。
static void FLEXingRemoveCollapseConstraints(UIView *view) {
    if (!view) return;
    NSMutableArray<NSLayoutConstraint *> *toRemove = [NSMutableArray array];
    for (NSLayoutConstraint *c in view.constraints) {
        if ([c.identifier isEqualToString:kFLEXingCollapseHeightIdentifier]) {
            [toRemove addObject:c];
        }
    }
    for (NSLayoutConstraint *c in toRemove) {
        c.active = NO;
        [view removeConstraint:c];
    }
}

/// 恢复被归零的高度约束（与 FLEXingZeroHeightConstraintsForView 配对）。
static void FLEXingRestoreCollapsedConstraints(UIView *view) {
    if (!view) return;
    FLEXingEnumerateViewConstraints(view, ^(NSLayoutConstraint *c) {
        NSNumber *originalConstant = objc_getAssociatedObject(c, kFLEXingOriginalConstantKey);
        if (originalConstant) {
            c.constant = originalConstant.doubleValue;
            objc_setAssociatedObject(c, kFLEXingOriginalConstantKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        NSNumber *originalPriority = objc_getAssociatedObject(c, kFLEXingOriginalPriorityKey);
        if (originalPriority) {
            c.priority = originalPriority.floatValue;
            objc_setAssociatedObject(c, kFLEXingOriginalPriorityKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    });
}

static void FLEXingCollapseSpaceForViewDepth(UIView *view, NSInteger depth) {
    if (!view || depth > 3) return;
    if (FLEXingIsProtectedSpaceView(view)) return;
    if (FLEXingViewIsViewControllerRoot(view)) return;

    // 同一实例只处理一次：layoutSubviews 钩子每帧都会调用，重复加约束会死循环。
    if (objc_getAssociatedObject(view, kFLEXingCollapseAppliedKey)) return;
    objc_setAssociatedObject(view, kFLEXingCollapseAppliedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // UIStackView 会为 hidden 的 arrangedSubview 自动收拢空间，不需要额外加约束。
    if ([view.superview isKindOfClass:[UIStackView class]]) {
        view.hidden = YES;
        return;
    }

    // 沿"专用广告槽位"向上找真正要压扁的容器（最多 3 层），
    // 这样能把槽位自带的高度、内边距、背景一起收掉，而不只是藏起里面的广告视图。
    UIView *container = view;
    NSInteger hop = depth;
    while (hop < 3) {
        UIView *parent = container.superview;
        if (!parent || !FLEXingIsDedicatedAdSlot(parent, container)) break;
        container = parent;
        hop++;
    }

    // UIStackView 会自动为 hidden 的 arrangedSubview 收拢空间，不需要也不应再加约束。
    if ([container.superview isKindOfClass:[UIStackView class]]) {
        container.hidden = YES;
        return;
    }

    if (container.translatesAutoresizingMaskIntoConstraints) {
        // 纯 frame 布局：只回收高度，保留 x/y/宽度，避免把相邻内容横向挤掉。
        CGRect frame = container.frame;
        if (frame.size.height != 0) {
            if (!objc_getAssociatedObject(container, kFLEXingOriginalFrameKey)) {
                objc_setAssociatedObject(container, kFLEXingOriginalFrameKey,
                                         [NSValue valueWithCGRect:frame],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            container.frame = CGRectMake(frame.origin.x, frame.origin.y, frame.size.width, 0);
        }
    } else {
        // Auto Layout：先归零已有高度约束，再补一条 height=0 约束压住固有内容高度。
        FLEXingZeroHeightConstraintsForView(container);
        FLEXingInstallZeroHeightConstraint(container);
    }

    // 记下实际被压扁的容器，恢复时用它摘约束。ASSIGN 避免关联对象持有视图。
    objc_setAssociatedObject(view, kFLEXingCollapsedContainerKey, container,
                             OBJC_ASSOCIATION_ASSIGN);

    [container setNeedsLayout];
    [container.superview setNeedsLayout];
}

/// 撤销占位回收（恢复隐藏/规则时调用，主线程）。
static void FLEXingRestoreCollapsedSpace(UIView *view) {
    if (!view) return;
    UIView *container = objc_getAssociatedObject(view, kFLEXingCollapsedContainerKey) ?: view;
    FLEXingRemoveCollapseConstraints(container);
    FLEXingRestoreCollapsedConstraints(container);

    NSValue *originalFrame = objc_getAssociatedObject(container, kFLEXingOriginalFrameKey);
    if (originalFrame) {
        container.frame = originalFrame.CGRectValue;
        objc_setAssociatedObject(container, kFLEXingOriginalFrameKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    objc_setAssociatedObject(view, kFLEXingCollapsedContainerKey, nil, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(view, kFLEXingCollapseAppliedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

@interface FLEXingViewEngine ()
/// ruleUUID → 归档原值（用于 L3 恢复）
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<FLEXingReclaimTarget *> *> *archivedTargets;
/// 延迟规则（L2/L3，待视图出现时匹配）
@property (nonatomic, strong) NSMutableArray<FLEXingRule *> *deferredRules;
/// 视图规则命中统计（ruleUUID → 次数 / CFD 时间戳），与 L1 一起用于跨进程展示。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *ruleHitCounts;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *ruleLastHitTimes;
@property (nonatomic, strong) NSLock *lock;
- (BOOL)rule:(FLEXingRule *)rule matchesView:(UIView *)view;
- (BOOL)_installPersistentHiddenForView:(UIView *)view rule:(FLEXingRule *)rule;
- (FLEXingViewApplyResult)_applyRuleCore:(FLEXingRule *)rule toView:(UIView *)view;
- (void)_tickRuleHit:(FLEXingRule *)rule;
@end

@implementation FLEXingViewEngine

+ (instancetype)sharedEngine {
    static FLEXingViewEngine *e;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ e = [[FLEXingViewEngine alloc] initPrivate]; });
    return e;
}

+ (void)collapseSpaceForView:(UIView *)view {
    if (!view) return;
    void (^work)(void) = ^{
        FLEXingCollapseSpaceForViewDepth(view, 0);
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (instancetype)initPrivate {
    self = [super init];
    _archivedTargets = [NSMutableDictionary dictionary];
    _deferredRules   = [NSMutableArray array];
    _ruleHitCounts   = [NSMutableDictionary dictionary];
    _ruleLastHitTimes = [NSMutableDictionary dictionary];
    _lock            = [NSLock new];
    return self;
}

// ─── 应用规则到视图 ───────────────────────────────────────────────────────────

- (FLEXingViewApplyResult)applyRule:(FLEXingRule *)rule toView:(UIView *)view {
    FLEXingViewApplyResult result = [self _applyRuleCore:rule toView:view];
    // 命中成功或不可恢复（如 removeFromSuperview）都算这条规则真的作用到了视图。
    if (result == FLEXingViewApplyResultSuccess ||
        result == FLEXingViewApplyResultUnrecoverable) {
        [self _tickRuleHit:rule];
    }
    return result;
}

- (void)_tickRuleHit:(FLEXingRule *)rule {
    NSString *uuid = rule.ruleUUID;
    if (uuid.length == 0) return;
    [_lock lock];
    _ruleHitCounts[uuid] = @([_ruleHitCounts[uuid] integerValue] + 1);
    _ruleLastHitTimes[uuid] = @(CFAbsoluteTimeGetCurrent());
    [_lock unlock];
}

- (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)hitSnapshot {
    NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
    [_lock lock];
    for (NSString *uuid in _ruleHitCounts) {
        snapshot[uuid] = @{
            @"count": _ruleHitCounts[uuid],
            @"last":  _ruleLastHitTimes[uuid] ?: @(0),
        };
    }
    [_lock unlock];
    return snapshot;
}

- (FLEXingViewApplyResult)_applyRuleCore:(FLEXingRule *)rule toView:(UIView *)view {
    if (!view) return FLEXingViewApplyResultViewNil;

    switch (rule.action) {

        // ── L2 ────────────────────────────────────────────────────────────────

        case FLEXingRuleActionHidden: {
            dispatch_async(dispatch_get_main_queue(), ^{
                view.hidden = YES;
                // 只隐藏会让 Auto Layout 继续预留这块空间（用户看到的"广告没了、空白还在"）。
                // 隐藏后立即回收占位；需要保留占位的场景请改用「设为透明」。
                FLEXingCollapseSpaceForViewDepth(view, 0);
            });
            rule.installStatus = @"installed";
            return FLEXingViewApplyResultSuccess;
        }

        // 持久隐藏：在类上装 layoutSubviews 钩子，复用/重新显示后仍然保持隐藏。
        case FLEXingRuleActionPersistentHidden: {
            if ([self _installPersistentHiddenForView:view rule:rule]) {
                rule.installStatus = @"installed";
                return FLEXingViewApplyResultSuccess;
            }
            return FLEXingViewApplyResultUnsupportedAction;
        }

        case FLEXingRuleActionAlphaZero: {
            dispatch_async(dispatch_get_main_queue(), ^{
                view.alpha = 0.0;
                view.userInteractionEnabled = NO;
            });
            rule.installStatus = @"installed";
            return FLEXingViewApplyResultSuccess;
        }

        case FLEXingRuleActionDisableInteraction: {
            dispatch_async(dispatch_get_main_queue(), ^{
                view.userInteractionEnabled = NO;
            });
            rule.installStatus = @"installed";
            return FLEXingViewApplyResultSuccess;
        }

        case FLEXingRuleActionRemoveFromSuperview: {
            dispatch_async(dispatch_get_main_queue(), ^{
                [view removeFromSuperview];
            });
            rule.recoverable = NO;
            rule.installStatus = @"needsReboot";
            return FLEXingViewApplyResultUnrecoverable;
        }

        case FLEXingRuleActionFinishCountdown: {
            // 尝试调用常见的倒计时结束 selector
            dispatch_async(dispatch_get_main_queue(), ^{
                SEL selectors[] = {
                    NSSelectorFromString(@"finishCountdown"),
                    NSSelectorFromString(@"skipCountdown"),
                    NSSelectorFromString(@"closeAd"),
                    NSSelectorFromString(@"skipAd"),
                };
                for (NSUInteger i = 0; i < sizeof(selectors)/sizeof(SEL); i++) {
                    if ([view respondsToSelector:selectors[i]]) {
                        // 安全调用，不用 performSelector（静态分析警告）
                        ((void(*)(id,SEL))[view methodForSelector:selectors[i]])(view, selectors[i]);
                        break;
                    }
                }
            });
            rule.installStatus = @"installed";
            return FLEXingViewApplyResultSuccess;
        }

        case FLEXingRuleActionActivateControl: {
            dispatch_async(dispatch_get_main_queue(), ^{
                // 找第一个 UIButton 或 UIControl 子视图并发送 touchUpInside
                for (UIView *sub in view.subviews) {
                    if ([sub isKindOfClass:UIControl.class]) {
                        [(UIControl *)sub sendActionsForControlEvents:UIControlEventTouchUpInside];
                        break;
                    }
                }
            });
            rule.installStatus = @"installed";
            return FLEXingViewApplyResultSuccess;
        }

        // ── L3：约束归零 ───────────────────────────────────────────────────────

        case FLEXingRuleActionReclaimConstraints: {
            // 同步二次校验：约束可能被其它存活兄弟共享，直接清零会误伤。
            // 检测必须在 dispatch_async 之前完成，命中时本次规则不算生效。
            for (NSLayoutConstraint *c in FLEXingCandidateSizeConstraintsForView(view)) {
                if (FLEXingConstraintInvolvesOtherLiveView(c, @[view])) {
                    rule.installStatus = nil;
                    return FLEXingViewApplyResultConstraintShared;
                }
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                NSMutableArray<FLEXingReclaimTarget *> *archived = [NSMutableArray array];
                for (NSLayoutConstraint *c in view.constraints) {
                    // 仅处理视图自身的宽/高约束（firstItem == view && secondItem == nil）
                    if (c.firstItem == view && c.secondItem == nil &&
                        (c.firstAttribute == NSLayoutAttributeWidth ||
                         c.firstAttribute == NSLayoutAttributeHeight)) {
                        FLEXingReclaimTarget *t = [FLEXingReclaimTarget
                            targetWithConstraintIdentifier:c.identifier ?: @""
                            originalConstant:c.constant];
                        t.archived = YES;
                        c.constant = 0;
                        [archived addObject:t];
                    }
                }
                // 也处理父视图持有的「目标视图宽/高 == 固定值」约束。
                UIView *parent = view.superview;
                if (parent) {
                    for (NSLayoutConstraint *c in parent.constraints) {
                        if (c.firstItem == view && c.secondItem == nil &&
                            (c.firstAttribute == NSLayoutAttributeWidth ||
                             c.firstAttribute == NSLayoutAttributeHeight)) {
                            FLEXingReclaimTarget *t = [FLEXingReclaimTarget
                                targetWithConstraintIdentifier:c.identifier ?: @""
                                originalConstant:c.constant];
                            t.archived = YES;
                            c.constant = 0;
                            [archived addObject:t];
                        }
                    }
                    [parent setNeedsLayout];
                    [parent layoutIfNeeded];
                }

                // 约束归零后仍可能被固有内容高度 / 上层容器撑开，再执行一次占位回收。
                FLEXingCollapseSpaceForViewDepth(view, 0);

                [self->_lock lock];
                self->_archivedTargets[rule.ruleUUID] = archived;
                [self->_lock unlock];
            });
            rule.installStatus = @"installed";
            return FLEXingViewApplyResultSuccess;
        }

        // ── L3：frame 归零 ─────────────────────────────────────────────────────

        case FLEXingRuleActionReclaimFrame: {
            dispatch_async(dispatch_get_main_queue(), ^{
                FLEXingReclaimTarget *t = [FLEXingReclaimTarget targetWithOriginalFrame:view.frame];
                t.archived = YES;
                // 不再直接把 frame 置为 CGRectZero（Auto Layout 下一帧就会覆盖，且会连宽度
                // 一起抹掉）。统一交给占位回收：有约束时补 height=0，纯 frame 布局时
                // 只把高度归零、保留宽度，两种模式都能真正去掉留白。
                FLEXingCollapseSpaceForViewDepth(view, 0);

                UIView *parent = view.superview;
                if (parent) {
                    [parent setNeedsLayout];
                    [parent layoutIfNeeded];
                }

                [self->_lock lock];
                self->_archivedTargets[rule.ruleUUID] = [NSMutableArray arrayWithObject:t];
                [self->_lock unlock];
            });
            rule.installStatus = @"installed";
            return FLEXingViewApplyResultSuccess;
        }

        // ── L3：列表行高 ───────────────────────────────────────────────────────
        // reclaimRowHeight 在阶段1通过 L1 hook tableView:heightForRowAtIndexPath: 实现
        // 此处仅记录意图，实际由 FLEXingUnitEngine 的 L1 规则驱动
        case FLEXingRuleActionReclaimRowHeight: {
            rule.installStatus = @"reclaimRowHeight 需配合 L1 规则，请在规则编辑器中选择目标 heightForRow 方法";
            return FLEXingViewApplyResultUnsupportedAction;
        }

        default:
            return FLEXingViewApplyResultUnsupportedAction;
    }
}

// ─── 恢复（逆序） ─────────────────────────────────────────────────────────────

- (BOOL)revertRule:(FLEXingRule *)rule forView:(UIView *)view needsReboot:(BOOL *)needsReboot {
    if (!rule.recoverable) {
        if (needsReboot) *needsReboot = YES;
        return NO;
    }

    [_lock lock];
    NSMutableArray<FLEXingReclaimTarget *> *archived = _archivedTargets[rule.ruleUUID];
    [_lock unlock];

    switch (rule.action) {
        case FLEXingRuleActionHidden:
            if (view) dispatch_async(dispatch_get_main_queue(), ^{
                view.hidden = NO;
                FLEXingRestoreCollapsedSpace(view);
            });
            break;
        case FLEXingRuleActionAlphaZero:
            if (view) dispatch_async(dispatch_get_main_queue(), ^{
                view.alpha = 1.0;
                view.userInteractionEnabled = YES;
            });
            break;
        case FLEXingRuleActionDisableInteraction:
            if (view) dispatch_async(dispatch_get_main_queue(), ^{ view.userInteractionEnabled = YES; });
            break;
        case FLEXingRuleActionReclaimConstraints:
            if (view) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    // 归档时约束可能挂在 view 自身，也可能挂在父视图上，两处都要恢复。
                    NSMutableArray<NSLayoutConstraint *> *pools = [NSMutableArray array];
                    [pools addObjectsFromArray:view.constraints];
                    if (view.superview) [pools addObjectsFromArray:view.superview.constraints];
                    for (NSLayoutConstraint *c in pools) {
                        for (FLEXingReclaimTarget *t in archived) {
                            if (t.constraintIdentifier.length > 0 &&
                                [c.identifier isEqualToString:t.constraintIdentifier]) {
                                c.constant = t.originalConstant;
                            }
                        }
                    }
                    // 摘掉占位回收追加的 height=0 约束，并还原被归零的原始高度。
                    FLEXingRestoreCollapsedSpace(view);
                    [view.superview setNeedsLayout];
                    [view.superview layoutIfNeeded];
                });
            }
            break;
        case FLEXingRuleActionReclaimFrame:
            if (view) {
                CGRect orig = archived.firstObject ? archived.firstObject.originalFrame : view.frame;
                dispatch_async(dispatch_get_main_queue(), ^{
                    FLEXingRestoreCollapsedSpace(view);
                    view.frame = orig;
                    [view.superview setNeedsLayout];
                    [view.superview layoutIfNeeded];
                });
            }
            break;
        default:
            break;
    }

    if (needsReboot) *needsReboot = NO;
    return YES;
}

// ─── 持久隐藏 ────────────────────────────────────────────────────────────────

- (BOOL)_installPersistentHiddenForView:(UIView *)view rule:(FLEXingRule *)rule {
    Class cls = view.class;
    if (!cls) return NO;
    NSString *className = NSStringFromClass(cls);
    if (className.length == 0) return NO;
    // 不碰系统类：UIView 的 layoutSubviews 被改会影响整个 App。
    if ([className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"]) return NO;

    [_lock lock];
    FLEXingPersistentHideRecord *record = FLEXingPersistentHideMap()[className];
    if (!record) {
        record = [FLEXingPersistentHideRecord new];
        record.cls = cls;
        record.ruleUUIDs = [NSMutableSet set];

        // 只处理本类自己实现的 layoutSubviews；没实现就补一个，原实现指向父类。
        Method ownMethod = NULL;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(methods[i]) == @selector(layoutSubviews)) {
                ownMethod = methods[i];
                break;
            }
        }
        free(methods);

        if (ownMethod) {
            record.originalIMP = method_setImplementation(ownMethod,
                                                          (IMP)FLEXingPersistentHideLayoutSubviews);
            record.addedMethod = NO;
        } else {
            Class superclass = class_getSuperclass(cls);
            IMP superIMP = superclass
                ? class_getMethodImplementation(superclass, @selector(layoutSubviews)) : NULL;
            if (!superIMP) {
                [_lock unlock];
                return NO;
            }
            record.originalIMP = superIMP;
            record.addedMethod = YES;
            class_addMethod(cls, @selector(layoutSubviews),
                            (IMP)FLEXingPersistentHideLayoutSubviews, "v@:");
        }
        FLEXingPersistentHideMap()[className] = record;
    }
    [record.ruleUUIDs addObject:rule.ruleUUID ?: @""];
    [_lock unlock];

    dispatch_async(dispatch_get_main_queue(), ^{
        view.hidden = YES;
        FLEXingCollapseSpaceForViewDepth(view, 0);
    });
    return YES;
}

- (void)uninstallAllPersistentRules {
    NSDictionary<NSString *, FLEXingPersistentHideRecord *> *snapshot;
    [_lock lock];
    snapshot = [FLEXingPersistentHideMap() copy];
    [FLEXingPersistentHideMap() removeAllObjects];
    [_lock unlock];

    for (FLEXingPersistentHideRecord *record in snapshot.allValues) {
        if (record.addedMethod) {
            Class superclass = class_getSuperclass(record.cls);
            IMP superIMP = superclass
                ? class_getMethodImplementation(superclass, @selector(layoutSubviews)) : NULL;
            if (superIMP) {
                class_replaceMethod(record.cls, @selector(layoutSubviews), superIMP, "v@:");
            }
        } else {
            Method method = class_getInstanceMethod(record.cls, @selector(layoutSubviews));
            if (method && record.originalIMP) {
                method_setImplementation(method, record.originalIMP);
            }
        }
    }
}

// ─── 延迟规则注册 ─────────────────────────────────────────────────────────────

- (void)registerDeferredRule:(FLEXingRule *)rule {
    [_lock lock];
    // 以 ruleUUID 去重
    for (FLEXingRule *r in _deferredRules) {
        if ([r.ruleUUID isEqualToString:rule.ruleUUID]) {
            [_lock unlock];
            return;
        }
    }
    [_deferredRules addObject:rule];
    [_lock unlock];
}

- (void)unregisterDeferredRule:(FLEXingRule *)rule {
    [_lock lock];
    [_deferredRules filterUsingPredicate:[NSPredicate predicateWithFormat:@"ruleUUID != %@", rule.ruleUUID]];
    [_lock unlock];
}

- (void)unregisterAllDeferredRules {
    [_lock lock];
    [_deferredRules removeAllObjects];
    [_lock unlock];
}

- (BOOL)hasDeferredRules {
    [_lock lock];
    BOOL has = _deferredRules.count > 0;
    [_lock unlock];
    return has;
}

// 从 FLEX 选中元素创建的规则带有结构特征（windowClass + 祖先链）。只按 className
// 匹配会命中外层同类的全部视图（常见如 UIView），表现为“整层 UI 被隐藏”。
// preciseTargeting=NO 的规则（手填类名 / 旧规则）保持原来的类级行为。
- (BOOL)rule:(FLEXingRule *)rule matchesView:(UIView *)view {
    if (!rule.preciseTargeting) return YES;

    if (rule.windowClass.length > 0) {
        UIWindow *window = view.window;
        NSString *windowClass = window ? NSStringFromClass(window.class) : nil;
        if (windowClass.length > 0 && ![rule.windowClass isEqualToString:windowClass]) {
            return NO;
        }
    }

    if (rule.ancestorSignature.length > 0) {
        NSArray<NSString *> *expected = [rule.ancestorSignature componentsSeparatedByString:@">"];
        UIView *current = view.superview;
        for (NSString *className in expected) {
            if (className.length == 0) continue;
            if (!current) return NO;
            if (![className isEqualToString:NSStringFromClass(current.class)]) return NO;
            current = current.superview;
        }
    }

    // 同名兄弟按序号定位：父容器里 A/B/C/D 类名完全一致时，仅靠类名与祖先链
    // 无法区分，必须比对"在同类兄弟中的顺序"，否则会把这几个一起隐藏。
    if (rule.siblingIndexTargeting) {
        UIView *parent = view.superview;
        if (!parent) return NO;
        NSString *viewClass = NSStringFromClass(view.class);
        NSInteger index = 0;
        BOOL found = NO;
        for (UIView *sibling in parent.subviews) {
            if (![NSStringFromClass(sibling.class) isEqualToString:viewClass]) continue;
            if (sibling == view) {
                found = YES;
                break;
            }
            index++;
        }
        if (!found || index != rule.sameClassIndex) return NO;
    }
    return YES;
}

- (void)applyDeferredRulesToView:(UIView *)view {
    if (!view) return;

    [_lock lock];
    NSArray<FLEXingRule *> *rules = [_deferredRules copy];
    [_lock unlock];
    if (rules.count == 0) return;

    NSString *className = NSStringFromClass(view.class);
    if (className.length == 0) return;

    NSMutableSet<NSString *> *appliedUUIDs = objc_getAssociatedObject(view, kFLEXingAppliedRuleUUIDsKey);

    for (FLEXingRule *rule in rules) {
        if (rule.layer == FLEXingRuleLayerL1 || !rule.enabled) continue;
        if (rule.className.length == 0 || ![rule.className isEqualToString:className]) continue;
        if (![self rule:rule matchesView:view]) continue;

        NSString *uuid = rule.ruleUUID ?: @"";
        if (uuid.length == 0) continue;
        if ([appliedUUIDs containsObject:uuid]) continue;

        FLEXingViewApplyResult result = [self applyRule:rule toView:view];
        if (result == FLEXingViewApplyResultSuccess ||
            result == FLEXingViewApplyResultUnrecoverable) {
            if (!appliedUUIDs) {
                appliedUUIDs = [NSMutableSet set];
                objc_setAssociatedObject(view, kFLEXingAppliedRuleUUIDsKey,
                                         appliedUUIDs, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            [appliedUUIDs addObject:uuid];
        }
    }
}

@end
