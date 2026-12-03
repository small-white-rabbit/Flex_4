//
//  FLEXingViewEngine.m
//  FlexPatch
//

#import "FLEXingViewEngine.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

/// 记录某个视图已经应用过哪些规则，避免重复触发（例如 removeFromSuperview 后重插）
static const void *kFLEXingAppliedRuleUUIDsKey = &kFLEXingAppliedRuleUUIDsKey;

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
        ((UIView *)self).hidden = YES;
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
                // 也处理父视图对该视图的约束
                UIView *parent = view.superview;
                if (parent) {
                    for (NSLayoutConstraint *c in parent.constraints) {
                        if ((c.firstItem == view || c.secondItem == view) &&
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
                view.frame = CGRectZero;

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
            if (view) dispatch_async(dispatch_get_main_queue(), ^{ view.hidden = NO; });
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
            if (archived.count > 0 && view) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    // 仅恢复归档了 identifier 的约束
                    NSMutableSet *ids = [NSMutableSet set];
                    for (FLEXingReclaimTarget *t in archived) {
                        if (t.constraintIdentifier.length > 0) [ids addObject:t.constraintIdentifier];
                    }
                    for (NSLayoutConstraint *c in view.constraints) {
                        for (FLEXingReclaimTarget *t in archived) {
                            if ([c.identifier isEqualToString:t.constraintIdentifier]) {
                                c.constant = t.originalConstant;
                            }
                        }
                    }
                    [view.superview setNeedsLayout];
                    [view.superview layoutIfNeeded];
                });
            }
            break;
        case FLEXingRuleActionReclaimFrame:
            if (archived.firstObject && view) {
                CGRect orig = archived.firstObject.originalFrame;
                dispatch_async(dispatch_get_main_queue(), ^{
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
