//
//  FLEXingViewEngine.m
//  FlexPatch
//

#import "FLEXingViewEngine.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

/// 记录某个视图已经应用过哪些规则，避免重复触发（例如 removeFromSuperview 后重插）
static const void *kFLEXingAppliedRuleUUIDsKey = &kFLEXingAppliedRuleUUIDsKey;

@interface FLEXingViewEngine ()
/// ruleUUID → 归档原值（用于 L3 恢复）
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<FLEXingReclaimTarget *> *> *archivedTargets;
/// 延迟规则（L2/L3，待视图出现时匹配）
@property (nonatomic, strong) NSMutableArray<FLEXingRule *> *deferredRules;
@property (nonatomic, strong) NSLock *lock;
- (BOOL)rule:(FLEXingRule *)rule matchesView:(UIView *)view;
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
    _lock            = [NSLock new];
    return self;
}

// ─── 应用规则到视图 ───────────────────────────────────────────────────────────

- (FLEXingViewApplyResult)applyRule:(FLEXingRule *)rule toView:(UIView *)view {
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

    if (rule.ancestorSignature.length == 0) return YES;

    NSArray<NSString *> *expected = [rule.ancestorSignature componentsSeparatedByString:@">"];
    UIView *current = view.superview;
    for (NSString *className in expected) {
        if (className.length == 0) continue;
        if (!current) return NO;
        if (![className isEqualToString:NSStringFromClass(current.class)]) return NO;
        current = current.superview;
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
