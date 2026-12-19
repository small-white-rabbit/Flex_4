//
//  FLEXingViewEngine.m
//  FlexPatch
//

#import "FLEXingViewEngine.h"
#import "FLEXingRuleStore.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingAdDiagnostics.h"
#import "FLEXingPlaceholderHealer.h"
#import "FLEXingRuleAudit.h"
#import "FLEXingLaunchAdTerminator.h"
#import "Shared/FLEXingConfig.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

/// 结构容器判定定义在文件后半段，类级 layoutSubviews 钩子（前半段）也要用。
static BOOL FLEXingIsStructuralInteractionView(UIView *view);

/// 记录某个视图已经应用过哪些规则，避免重复触发（例如 removeFromSuperview 后重插）
static const void *kFLEXingAppliedRuleUUIDsKey = &kFLEXingAppliedRuleUUIDsKey;

/// 占位回收：追加的高度约束统一打这个标识，恢复时可精确摘除。
static NSString * const kFLEXingCollapseHeightIdentifier = @"flexpatch.collapse.height";
/// 同一视图实例是否已经执行过占位回收（防止 layoutSubviews 反复调用死循环）。
static const void *kFLEXingCollapseAppliedKey = &kFLEXingCollapseAppliedKey;
/// 同一实例「已排队但还没执行」的占位回收：layoutSubviews 在滚动时每秒会来几十次，
/// 不能每次都往主队列塞一个 block（1.7.7~1.7.10 卡顿的同类热路径）。
static const void *kFLEXingCollapsePendingKey = &kFLEXingCollapsePendingKey;
/// 实际被压扁的容器（可能是目标视图自身，也可能是广告专用槽位父容器）。
/// 1.7.31：不再用 OBJC_ASSOCIATION_ASSIGN 裸挂视图 —— 容器先于 view 释放时它就是悬垂
/// 指针，FLEXingRestoreCollapsedSpace 对它发消息直接 use-after-free。改用弱引用盒子
/// （OBJC_ASSOCIATION_WEAK_* 要 iOS 17+，低版本没有；盒子在全部部署目标上都成立）。
static const void *kFLEXingCollapsedContainerKey = &kFLEXingCollapsedContainerKey;

@interface FLEXingWeakViewBox : NSObject
@property (nonatomic, weak) UIView *view;
@end

@implementation FLEXingWeakViewBox
@end

static FLEXingWeakViewBox *FLEXingCollapsedContainerBox(UIView *view) {
    id box = objc_getAssociatedObject(view, kFLEXingCollapsedContainerKey);
    return [box isKindOfClass:[FLEXingWeakViewBox class]] ? box : nil;
}
/// 被归零高度约束的原始 constant（挂在约束对象上，恢复时写回）。
static const void *kFLEXingOriginalConstantKey = &kFLEXingOriginalConstantKey;
/// 被降优先级的最小高度约束（height >= N）的原始 priority。
static const void *kFLEXingOriginalPriorityKey = &kFLEXingOriginalPriorityKey;
/// 纯 frame 布局被压扁前的原始 frame。
static const void *kFLEXingOriginalFrameKey = &kFLEXingOriginalFrameKey;

// 规则改动视图外观前记录的原始值。关闭规则开关时必须按这些值还原：
// 只清规则表 / 还原 IMP 不会撤销「已经写在视图实例上」的 hidden / alpha /
// 交互状态，屏幕上的旧视图会一直保持被规则改过的样子，看起来就是「关了开关
// 规则还在生效」，而重新创建的视图正常，于是不同 App 表现不一致。
static const void *kFLEXingRuleOriginalHiddenKey = &kFLEXingRuleOriginalHiddenKey;
static const void *kFLEXingRuleOriginalAlphaKey = &kFLEXingRuleOriginalAlphaKey;
static const void *kFLEXingRuleOriginalInteractionKey = &kFLEXingRuleOriginalInteractionKey;

static void FLEXingCollapseSpaceForViewDepth(UIView *view, NSInteger depth);
static void FLEXingRestoreCollapsedSpace(UIView *view);

/// 隐藏前只在第一次记录原始状态，重复隐藏（持久隐藏钩子每帧调用）不会覆盖。
static void FLEXingApplyRuleHidden(UIView *view) {
    if (!view) return;
    if (!objc_getAssociatedObject(view, kFLEXingRuleOriginalHiddenKey)) {
        objc_setAssociatedObject(view, kFLEXingRuleOriginalHiddenKey, @(view.hidden),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    view.hidden = YES;
    // 跨模块统一标记：持久隐藏（layoutSubviews 钩子）/ 普通隐藏都要让启动广告复核
    // 知道「这是规则藏掉的」，备用跳过才不会把它当自己跳成功或白白干等。
    FLEXingLaunchAdTerminatorMarkViewHiddenByRule(view);
}

/// 递归还原一个视图子树里所有被规则改过的外观与占位。
static void FLEXingRestoreRuleEffectsForView(UIView *view) {
    if (!view) return;

    id originalHidden = objc_getAssociatedObject(view, kFLEXingRuleOriginalHiddenKey);
    if (originalHidden) {
        view.hidden = [originalHidden boolValue];
        objc_setAssociatedObject(view, kFLEXingRuleOriginalHiddenKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    id originalAlpha = objc_getAssociatedObject(view, kFLEXingRuleOriginalAlphaKey);
    if (originalAlpha) {
        view.alpha = [originalAlpha doubleValue];
        objc_setAssociatedObject(view, kFLEXingRuleOriginalAlphaKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    id originalInteraction = objc_getAssociatedObject(view, kFLEXingRuleOriginalInteractionKey);
    if (originalInteraction) {
        view.userInteractionEnabled = [originalInteraction boolValue];
        objc_setAssociatedObject(view, kFLEXingRuleOriginalInteractionKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (FLEXingCollapsedContainerBox(view)) {
        FLEXingRestoreCollapsedSpace(view);
    }

    for (UIView *subview in view.subviews) {
        FLEXingRestoreRuleEffectsForView(subview);
    }
}

// ─── 持久隐藏（抗复用）────────────────────────────────────────────────────────
// 普通 Hidden 规则只在视图首次出现时设置一次；cell 复用或 App 重新赋值 hidden
// 后会失效。这里在目标类的 -layoutSubviews 上装一个钩子，每次布局后强制隐藏。

@interface FLEXingPersistentHideRecord : NSObject
@property (nonatomic, assign) Class cls;
@property (nonatomic, assign) IMP originalIMP;
@property (nonatomic, assign) BOOL addedMethod;
@property (nonatomic, strong) NSMutableSet<NSString *> *ruleUUIDs;
/// 仅 F5（CollapseAdCell）使用：规则 className 指向的是 Cell 内部的广告子视图时，
/// 记录这些「锚点类名」。类级 Hook 装在 Cell 类上，只有当前 contentView 子树里
/// 确实出现锚点类才坍陷，普通行复用时自动还原，比按类名模糊判断更精确。
/// 为空表示老行为：规则 className 本身就是广告 Cell 类，仍走宽泛子树判断。
@property (nonatomic, strong) NSMutableSet<NSString *> *anchorClassNames;
/// 同一 Cell 类上若还有「老路径」F5 规则（className 就是 Cell 类，无锚点），
/// 置 YES：判据在锚点精确匹配之外再并上宽泛子树判断，保证老规则语义不被新规则改写。
@property (nonatomic, assign) BOOL wideAdSignal;
@end

@implementation FLEXingPersistentHideRecord
@end

static NSMutableDictionary<NSString *, FLEXingPersistentHideRecord *> *FLEXingPersistentHideMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

// ─── 批次 3：CollapseAdCell（F5）持久坍陷（独立于 PersistentHidden，零耦合） ──
// 刻意使用独立的类级钩子映射表，不复用/不修改上面的 FLEXingPersistentHideMap
// 与 FLEXingPersistentHideLayoutSubviews：即便将来同一个类上同时存在
// PersistentHidden 与 CollapseAdCell 两类规则，二者的钩子互不影响，现有
// PersistentHidden 功能的行为与风险面保持零改动。
//
// 关键差异：目标不是 cell 本身（UITableViewCell / UICollectionReusableView
// 被 FLEXingIsProtectedSpaceView 保护，直接坍陷会被挡住，这是刻意保留的全局
// 保护语义，不在这里绕过），而是 cell 的 contentView——它是一个普通 UIView，
// 不受保护；坍陷 contentView 的内部约束，在自适应行高（UITableViewAutomaticDimension /
// self-sizing cell）场景下会让该行的计算高度趋近于 0。

static NSMutableDictionary<NSString *, FLEXingPersistentHideRecord *> *FLEXingCollapseCellMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

// 类级 layoutSubviews 钩子是文件内 static C 函数，定义在 @implementation 之前；
// ARC 要求调用点能看到选择器声明，所以查表方法在这里先行声明。
@interface FLEXingViewEngine (FLEXingPersistentHookLookup)
- (FLEXingPersistentHideRecord *)_matchedPersistentRecordForClass:(Class)cls
                                                      collapseCell:(BOOL)collapseCell;
@end

/// 在给定视图子树里查找广告相关类名（最多 2 层）。F5 是类级钩子，只有
/// 当前这个 cell 确实含有广告 SDK 视图时才坍陷，避免同一 cell 类被普通行复用时误伤。
/// 这是 F5 的「老路径」：规则 className 本身就是广告 Cell 类时用它做内容复核。
static BOOL FLEXingViewSubtreeLooksAdRelated(UIView *view, NSInteger depth) {
    if (!view || depth > 2) return NO;
    // 复用成普通行时 App 常把广告子视图隐藏而不是移除；隐藏子树不再算广告信号。
    if (depth > 0 && (view.hidden || view.alpha <= 0.01)) return NO;
    if ([FLEXingAdControlHeuristics classNameLooksLikeAdRelated:NSStringFromClass(view.class)]) {
        return YES;
    }
    for (UIView *subview in view.subviews) {
        if (FLEXingViewSubtreeLooksAdRelated(subview, depth + 1)) return YES;
    }
    return NO;
}

/// 找到「自身带 contentView 的可折叠容器」：优先 view 自己，否则沿父链向上找
/// 最近的一个（最多 12 层）。F5 只坍陷这个容器的 contentView，绝不碰容器本身——
/// 容器是可复用 Cell，直接写 hidden / alpha / frame 会随复用污染普通行。
static UIView *FLEXingEnclosingContentViewHost(UIView *view) {
    UIView *cursor = view;
    NSInteger guard = 0;
    while (cursor && guard++ < 12) {
        if ([cursor respondsToSelector:@selector(contentView)] &&
            [(id)cursor contentView]) return cursor;
        cursor = cursor.superview;
    }
    return nil;
}

/// 在 contentView 子树里精确查找「锚点类名」（即 F5 规则 className 指向的广告
/// 子视图类）。layoutSubviews 每帧都会跑，必须有硬预算：≤4 层、≤60 节点，
/// 且只做类名字符串比较，不跑 CamelCase 分词，避免列表滚动时掉帧。
/// 锚点匹配允许「自身类 → 最多两层父类」：覆盖 App 自定义子类与 KVO 动态子类
/// （NSKVONotifying_XXX），否则规则里记的类名会因为这些包装类而永远匹配不上。
static BOOL FLEXingViewClassMatchesAnchors(UIView *view, NSSet<NSString *> *anchors) {
    if (anchors.count == 0) return NO;
    Class cls = view.class;
    NSInteger guard = 0;
    while (cls && guard++ < 3) {
        if ([anchors containsObject:NSStringFromClass(cls)]) return YES;
        cls = class_getSuperclass(cls);
    }
    return NO;
}

/// F5 安装期的「广告语义」门禁：锚点类自身，或它运行时父类链（至多 3 层）里
/// 任意一级是广告相关类名，即认为该锚点确实属于广告视图体系。
/// 为什么要看父类链：信息流广告常把广告语义放在 SDK 基类
/// （CQNativeAdView / GDTNativeAdView…），而 App/SDK 实际使用的是具体样式子类
/// （CQNativeViewStyle103），子类名本身不再带 ad token。只查自身会把这类合法
/// 锚点误判成普通视图、静默拒绝安装；完全去掉门禁又会让任意普通类名可装 Hook。
/// 与钩子期 FLEXingViewClassMatchesAnchors 的「自身 → 父类」思路保持一致，
/// 且系统 UIView 父类链（UIView / UIResponder / NSObject）不含广告特征，
/// 普通视图仍会被拒绝，防误伤语义不变。
static BOOL FLEXingAnchorClassIsAdRelated(Class cls) {
    NSInteger guard = 0;
    while (cls && guard++ < 4) {   // 自身 + 至多 3 层父类
        NSString *name = NSStringFromClass(cls);
        if (name.length > 0 &&
            [FLEXingAdControlHeuristics classNameLooksLikeAdRelated:name]) return YES;
        cls = class_getSuperclass(cls);
    }
    return NO;
}

/// 广告「类族根」：沿父类链向上找到最高的「仍带广告语义」的类。
/// 信息流广告的样式类经常是同一基类下的一大家子（HCMainListADBigImageView /
/// HCMainListADVerticalImageView / HCMainListADVerticalVideoView … 全都继承
/// HCMainListADBaseView）。规则安装时只记采样到的那一个具体类，就会出现
/// 「这次是大图被拦、下次换成视频样式又冒出来」—— 锚点跟着具体类走，覆盖率永远
/// 只有采样到的那一种。把族根一并记为锚点，等于一次覆盖整族（含以后新增的样式类）。
static NSString *FLEXingAdClassFamilyRootName(Class cls) {
    if (!cls) return nil;
    NSString *root = nil;
    Class cursor = cls;
    NSInteger guard = 0;
    while (cursor && guard++ < 12) {
        NSString *name = NSStringFromClass(cursor);
        if (name.length == 0) break;
        if (![FLEXingAdControlHeuristics classNameLooksLikeAdRelated:name]) break;
        root = name;
        cursor = class_getSuperclass(cursor);
    }
    return root;
}

static BOOL FLEXingContentViewHasAnchorDepth(UIView *view, NSInteger depth,
                                             NSSet<NSString *> *anchors,
                                             NSInteger *visited) {
    if (!view || depth > 4 || *visited >= 60) return NO;
    (*visited)++;
    // 复用成普通行时 App 常把广告子视图隐藏而非移除；隐藏的子树不该再算广告信号，
    // 否则这一行的 contentView 会被继续压成零高度（空白行）。
    if (depth > 0 && (view.hidden || view.alpha <= 0.01)) return NO;
    if (FLEXingViewClassMatchesAnchors(view, anchors)) return YES;
    for (UIView *subview in view.subviews) {
        if (FLEXingContentViewHasAnchorDepth(subview, depth + 1, anchors, visited)) return YES;
    }
    return NO;
}

static BOOL FLEXingContentViewHasAnchor(UIView *contentView, NSSet<NSString *> *anchors) {
    if (!contentView || anchors.count == 0) return NO;
    NSInteger visited = 0;
    return FLEXingContentViewHasAnchorDepth(contentView, 0, anchors, &visited);
}

/// F5 的内容判据：有锚点走精确匹配（新路径），无锚点退回宽泛子树判断（老路径）。
/// 钩子与安装时的即时坍陷必须共用同一个判据，否则会出现「先坍陷、下一帧又还原」闪烁。
static BOOL FLEXingContentViewHasAdSignal(UIView *contentView,
                                          NSSet<NSString *> *anchors,
                                          BOOL wide) {
    if (!contentView) return NO;
    if (anchors.count > 0) {
        if (FLEXingContentViewHasAnchor(contentView, anchors)) return YES;
        // 纯锚点规则不做宽泛判断：精确匹配已够用，宽泛反而可能误伤普通行。
        if (!wide) return NO;
    }
    return FLEXingViewSubtreeLooksAdRelated(contentView, 0);
}

static void FLEXingPersistentCollapseCellLayoutSubviews(id self, SEL _cmd) {
    // 1.7.31：查表在 _lock 内完成（卸载清表同样持 _lock）。以前这里无锁直读
    // NSMutableDictionary，热重载在后台队列上 removeAllObjects 时并发读写可崩。
    // 记录对象在安装后不再改写，拿到引用后可在锁外安全使用。
    FLEXingPersistentHideRecord *matched =
        [[FLEXingViewEngine sharedEngine] _matchedPersistentRecordForClass:[self class]
                                                              collapseCell:YES];
    // 映射表已被清空（卸载/热重载）但钩子尚未恢复时，绝不能再继续坍陷——
    // 否则所有 cell 的 contentView 会被永久压扁，列表直接不可用。
    // 此时也调不到原实现（orig 只记在记录里）：清表与还原 IMP 现在同在主线程一次完成，
    // 中间不会插入布局，这里只是防御。
    if (!matched) return;
    if (matched.originalIMP) {
        ((void (*)(id, SEL))matched.originalIMP)(self, _cmd);
    }
    if (![self isKindOfClass:[UIView class]]) return;

    // self 现在是 contentView 的宿主（Cell），不是广告子视图：F5 的类级 Hook
    // 安装在宿主类上，坍陷目标始终是它的 contentView。
    UIView *host = (UIView *)self;
    UIView *contentView = nil;
    if ([host respondsToSelector:@selector(contentView)]) {
        contentView = [(id)host contentView];
    }
    if (!contentView) return;

    NSSet<NSString *> *anchors = [matched.anchorClassNames copy];
    BOOL wide = matched.wideAdSignal;
    BOOL hasSignal = FLEXingContentViewHasAdSignal(contentView, anchors, wide);
    BOOL collapsed = objc_getAssociatedObject(contentView, kFLEXingCollapseAppliedKey) != nil;
    // 已坍陷且仍是广告行 / 未坍陷且不是广告行：都无需动作，直接返回，避免
    // 每帧 layoutSubviews 都往主队列塞一个 block。
    if (hasSignal == collapsed) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        // 异步执行时该 cell 可能已被复用成普通行，必须重新判定，不能沿用
        // layoutSubviews 当时的结论，否则会把普通行压成空白。
        UIView *cv = nil;
        if ([host respondsToSelector:@selector(contentView)]) {
            cv = [(id)host contentView];
        }
        if (!cv) return;
        BOOL nowSignal = FLEXingContentViewHasAdSignal(cv, anchors, wide);
        BOOL nowCollapsed = objc_getAssociatedObject(cv, kFLEXingCollapseAppliedKey) != nil;
        if (nowSignal && !nowCollapsed) {
            FLEXingCollapseSpaceForViewDepth(cv, 0);
        } else if (!nowSignal && nowCollapsed) {
            // cell 被复用为普通行时，把上一次广告行留下的坍陷约束还原，
            // 否则普通行会继承零高度、整行消失。
            FLEXingRestoreCollapsedSpace(cv);
            [cv.superview setNeedsLayout];
            [cv.superview layoutIfNeeded];
        }
    });
}

static void FLEXingPersistentHideLayoutSubviews(id self, SEL _cmd) {
    // 找到 self 最近的被 Hook 类，保证子类自己的 layoutSubviews 不被跳过。
    // 查表同样在 _lock 内（见 FLEXingPersistentCollapseCellLayoutSubviews）。
    FLEXingPersistentHideRecord *matched =
        [[FLEXingViewEngine sharedEngine] _matchedPersistentRecordForClass:[self class]
                                                              collapseCell:NO];
    if (matched && matched.originalIMP) {
        ((void (*)(id, SEL))matched.originalIMP)(self, _cmd);
    }
    // 记录已不在：规则被卸载，绝不能再把视图 hidden（之前这里无视记录继续隐藏，
    // 卸载窗口期藏掉的视图再也没人恢复）。
    if (!matched) return;
    if ([self isKindOfClass:[UIView class]]) {
        UIView *view = (UIView *)self;
        // 类级钩子按类名命中全部实例：万一命中的是某个页面的根视图 / 转场容器，
        // 隐藏它同样会留下吞触摸的隐形遮罩（同 _applyRuleCore 的结构容器保护）。
        if (FLEXingIsStructuralInteractionView(view)) return;
        if (!view.hidden) FLEXingApplyRuleHidden(view);
        // 约束变更不放在 layoutSubviews 内部做，避免触发二次布局；下一轮主循环回收占位。
        // 合并同一实例在 block 执行前的所有重复排队：判定语义完全不变（每次布局后
        // 仍会执行一次占位回收），只是不再让主队列堆满内容相同的 block。
        if (objc_getAssociatedObject(view, kFLEXingCollapsePendingKey)) return;
        objc_setAssociatedObject(view, kFLEXingCollapsePendingKey, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        dispatch_async(dispatch_get_main_queue(), ^{
            objc_setAssociatedObject(view, kFLEXingCollapsePendingKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
//   5. 容器与父视图之间的 top/bottom 贴边间距一起归零 —— 只压高度时，
//      父视图仍会按上下内边距撑开，屏幕上留下「广告没了、上下各几 pt 空白」；
//   6. 非 Auto Layout 视图直接 frame 高度归零。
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

/// 隐藏 / 透明 / 禁用交互 / 移除的禁区：**主界面窗口里**的页面根视图与 UIKit 转场 / 容器视图。
/// 真实案例（虎扑 8.2.70）：一条选中开屏容器生成的「隐藏 UIView（仅此处）」规则
/// （ancestorSignature=UITransitionView>HPNativeWebWindow, sameClassIndex=0）在之后
/// 命中了「全部频道」弹层 HCClassicNavigationSortViewController 的根视图（也是普通 UIView、
/// 同样是 UITransitionView 的第 0 个 UIView 子视图）。根视图被 hidden 后弹层内容不可见，
/// 但承载它的 UITransitionView 仍在窗口最上层、参与 hitTest 并吞掉全部触摸 ——
/// 屏幕看起来停在首页，实际点哪里都没反应，只有独立窗口的 FLEX 面板还能唤出。
///
/// 2.3.75 回归修正：保护范围必须排除两类开屏屏蔽目标，否则「修好虎扑、弄坏七猫」。
/// ① UIWindow 自身：`window.hidden=YES` 让整个窗口退出 hitTest 链，不会留下吞触摸的
///    隐形遮罩；七猫 8.11.20 的「隐藏 QMAppAd.QMSplashWindow」(action=4) 与
///    「持久隐藏 QMAppAd.QMSplashWindow（仅此处）」(action=15) 正是开屏屏蔽主力规则，
///    该类继承 QMAd.YYSplashWindow → UIWindow，2.3.74 一刀切把它们全拒了，广告重新出现。
/// ② 独立开屏 / 广告窗口内部的视图：主界面在另一个窗口，隐藏广告窗口里任何一层都不会
///    让主界面失去触摸（该窗口通常还被规则整体 hidden）。用统一开屏类名判据区分：
///    QMAd.YYSplashWindow / QMAppAd.QMSplashWindow 命中，YYReader.YYAppWindow /
///    HPNativeWebWindow 不命中。
static BOOL FLEXingIsStructuralInteractionView(UIView *view) {
    if (!view) return YES;
    // ① 窗口自身永远允许隐藏：这是关闭独立开屏窗口最干净的手段。
    if ([view isKindOfClass:[UIWindow class]]) return NO;
    // ② 独立开屏 / 广告窗口内部不做结构容器保护（主界面在别的窗口）。
    UIWindow *window = view.window;
    if (window) {
        NSString *windowClass = NSStringFromClass(window.class) ?: @"";
        if (windowClass.length > 0 &&
            FLEXingLaunchAdTerminatorClassLooksLaunch(windowClass)) return NO;
    }
    static NSArray<NSString *> *containerNames;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        containerNames = @[@"UITransitionView", @"UIDropShadowView", @"UILayoutContainerView",
                           @"UINavigationTransitionView", @"UIViewControllerWrapperView"];
    });
    NSString *name = NSStringFromClass(view.class) ?: @"";
    if ([containerNames containsObject:name]) return YES;
    for (NSString *containerName in containerNames) {
        Class cls = NSClassFromString(containerName);
        if (cls && [view isKindOfClass:cls]) return YES;
    }
    if (FLEXingViewIsViewControllerRoot(view)) return YES;
    return NO;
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

/// 归零「被折叠容器 ↔ 父视图」之间的上下贴边间距。
/// 只把高度压到 0 时，父视图若仍按 top/bottom 内边距排版，这块空间不会被收掉，
/// 屏幕上就是「广告没了、上下还各留几 pt」的空白。真正决定留白的是间距约束，
/// 不是广告视图本身，所以这里和高度一起处理。
/// 只认两端分别为该容器与其 superview（或其 layoutGuide）的 top / bottom 约束：
/// 这类约束只属于这一块槽位，不会牵连相邻兄弟节点；原始 constant 一并归档，
/// 恢复时由 FLEXingRestoreCollapsedConstraints 写回。
/// 刻意跳过「contentView ↔ Cell」：那是宿主自己管理的贴边约束，表格行高由
/// F6 占位自愈的尺寸通道负责，不在这里改。父视图自带固定高度时也跳过 ——
/// 那时留白由父视图自己的高度决定，归零间距收不掉空间，只会让兄弟节点位移。
static void FLEXingZeroHostSpacingConstraintsForView(UIView *view) {
    if (!view) return;
    UIView *host = view.superview;
    if (!host) return;
    if ([host isKindOfClass:[UITableViewCell class]] ||
        [host isKindOfClass:[UICollectionReusableView class]]) return;

    // 父视图自己有固定高度时，这块留白由父视图决定：归零间距既收不掉空间，
    // 又会让贴着被折叠视图的兄弟节点整体位移。这种情况交给「专用槽位折叠」处理。
    for (NSLayoutConstraint *c in host.constraints) {
        if (c.firstItem == host && c.secondItem == nil &&
            c.firstAttribute == NSLayoutAttributeHeight &&
            c.relation == NSLayoutRelationEqual && c.constant > 0) return;
    }

    // 间距约束装在两端视图的公共祖先上，通常就是 host；view 自身持有的也一并检查。
    for (UIView *holder in @[view, host]) {
        for (NSLayoutConstraint *c in [holder.constraints copy]) {
            id first = c.firstItem;
            id second = c.secondItem;
            BOOL firstIsView = (first == view);
            BOOL secondIsView = (second == view);
            if (!firstIsView && !secondIsView) continue;

            id other = firstIsView ? second : first;
            BOOL otherIsHost = (other == host);
            if (!otherIsHost && [other isKindOfClass:[UILayoutGuide class]]) {
                otherIsHost = ([(UILayoutGuide *)other owningView] == host);
            }
            if (!otherIsHost) continue;

            NSLayoutAttribute attribute = firstIsView ? c.firstAttribute : c.secondAttribute;
            if (attribute != NSLayoutAttributeTop &&
                attribute != NSLayoutAttributeBottom) continue;
            if (c.relation != NSLayoutRelationEqual || c.constant == 0) continue;

            if (!objc_getAssociatedObject(c, kFLEXingOriginalConstantKey)) {
                objc_setAssociatedObject(c, kFLEXingOriginalConstantKey,
                                         @(c.constant), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            c.constant = 0;
        }
    }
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
        // Auto Layout：先归零已有高度约束，再补一条 height=0 约束压住固有内容高度，
        // 最后收掉容器与父视图之间的上下贴边间距（否则父视图仍会按内边距撑开留白）。
        FLEXingZeroHeightConstraintsForView(container);
        FLEXingInstallZeroHeightConstraint(container);
        FLEXingZeroHostSpacingConstraintsForView(container);
    }

    // 记下实际被压扁的容器，恢复时用它摘约束。弱引用盒子：不延长容器寿命。
    FLEXingWeakViewBox *box = [FLEXingWeakViewBox new];
    box.view = container;
    objc_setAssociatedObject(view, kFLEXingCollapsedContainerKey, box,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    [container setNeedsLayout];
    [container.superview setNeedsLayout];
}

/// 撤销占位回收（恢复隐藏/规则时调用，主线程）。
static void FLEXingRestoreCollapsedSpace(UIView *view) {
    if (!view) return;
    // 容器已释放（弱引用归零）时退回 view 自身：view 还活着，对它摘约束是安全的。
    FLEXingWeakViewBox *box = FLEXingCollapsedContainerBox(view);
    UIView *container = box.view ?: view;
    FLEXingRemoveCollapseConstraints(container);
    FLEXingRestoreCollapsedConstraints(container);

    NSValue *originalFrame = objc_getAssociatedObject(container, kFLEXingOriginalFrameKey);
    if (originalFrame) {
        container.frame = originalFrame.CGRectValue;
        objc_setAssociatedObject(container, kFLEXingOriginalFrameKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    objc_setAssociatedObject(view, kFLEXingCollapsedContainerKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(view, kFLEXingCollapseAppliedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

@interface FLEXingViewEngine ()
/// ruleUUID → 归档原值（用于 L3 恢复）
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<FLEXingReclaimTarget *> *> *archivedTargets;
/// 延迟规则（L2/L3，待视图出现时匹配）
@property (nonatomic, strong) NSMutableArray<FLEXingRule *> *deferredRules;
/// className → 该类的延迟规则桶：视图入窗时只取自己类别的规则，避免每视图全量遍历。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<FLEXingRule *> *> *deferredRulesByClass;
/// 已注册延迟规则的 UUID，O(1) 去重。
@property (nonatomic, strong) NSMutableSet<NSString *> *deferredRuleUUIDs;
/// 视图规则命中统计（ruleUUID → 次数 / CFD 时间戳），与 L1 一起用于跨进程展示。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *ruleHitCounts;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *ruleLastHitTimes;
@property (nonatomic, strong) NSLock *lock;
- (BOOL)rule:(FLEXingRule *)rule matchesView:(UIView *)view;
- (BOOL)_installPersistentHiddenForView:(UIView *)view rule:(FLEXingRule *)rule;
- (BOOL)_installCollapseAdCellForView:(UIView *)view rule:(FLEXingRule *)rule;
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

+ (BOOL)isProtectedInteractionContainer:(UIView *)view {
    return FLEXingIsStructuralInteractionView(view);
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

+ (void)markHiddenByRule:(UIView *)view {
    if (!view) return;
    FLEXingApplyRuleHidden(view);
}

+ (void)restoreAllAppliedRuleEffects {
    // 还原会改视图状态，必须在主线程；调用方（卸载规则）已在主线程，这里兜底。
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self restoreAllAppliedRuleEffects]; });
        return;
    }
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        FLEXingRestoreRuleEffectsForView(window);
    }
}

- (instancetype)initPrivate {
    self = [super init];
    _archivedTargets = [NSMutableDictionary dictionary];
    _deferredRules   = [NSMutableArray array];
    _deferredRulesByClass = [NSMutableDictionary dictionary];
    _deferredRuleUUIDs = [NSMutableSet set];
    _ruleHitCounts   = [NSMutableDictionary dictionary];
    _ruleLastHitTimes = [NSMutableDictionary dictionary];
    _lock            = [NSLock new];
    return self;
}

/// 类级 layoutSubviews 钩子的入口查表：沿父类链找最近一条记录，全程持 _lock。
/// 两张映射表（PersistentHidden / CollapseAdCell）都只在这里和各自安装、卸载处访问。
- (FLEXingPersistentHideRecord *)_matchedPersistentRecordForClass:(Class)cls
                                                      collapseCell:(BOOL)collapseCell {
    NSMutableDictionary<NSString *, FLEXingPersistentHideRecord *> *map =
        collapseCell ? FLEXingCollapseCellMap() : FLEXingPersistentHideMap();
    FLEXingPersistentHideRecord *matched = nil;
    [_lock lock];
    Class cursor = cls;
    while (cursor && !matched) {
        matched = map[NSStringFromClass(cursor)];
        cursor = class_getSuperclass(cursor);
    }
    [_lock unlock];
    return matched;
}

// ─── 应用规则到视图 ───────────────────────────────────────────────────────────

- (FLEXingViewApplyResult)applyRule:(FLEXingRule *)rule toView:(UIView *)view {
    FLEXingViewApplyResult result = [self _applyRuleCore:rule toView:view];
    // 命中成功或不可恢复（如 removeFromSuperview）都算这条规则真的作用到了视图。
    if (result == FLEXingViewApplyResultSuccess ||
        result == FLEXingViewApplyResultUnrecoverable) {
        [self _tickRuleHit:rule];
        // 「命中 ≠ 有效」：命中只说明动作执行了，用户看不看得见要过一会儿再看。
        // 只登记观察，不改变任何视图状态（见 FLEXingRuleAudit.h）。
        [[FLEXingRuleAudit sharedAudit] auditRule:rule appliedToView:view];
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

    // 【结构容器保护】主界面窗口里的页面根视图 / 系统转场容器绝不能被隐藏 / 透明 /
    // 禁用交互 / 移除：隐藏根视图只会让页面内容不可见，承载它的转场层
    //（UITransitionView 等）仍在窗口最上层并吞掉全部触摸，整页变成「点不动的隐形遮罩」。
    // 只看作用在视图上的动作，不改写、不停用旧规则（规则兼容第一）：命中禁区时
    // 仅拒绝本次应用并记 trace。UIWindow 自身与独立开屏 / 广告窗口内的视图不在禁区
    //（见 FLEXingIsStructuralInteractionView 注释），否则七猫开屏窗口规则会被误拒。
    // 另放行类级持久隐藏（preciseTargeting=NO，按整个类名安装 layoutSubviews 钩子）
    // —— 开屏宿主整页隐藏走这条路径，且系统类已在 _installPersistentHiddenForView 拒绝。
    BOOL hidingAction = (rule.action == FLEXingRuleActionHidden ||
                         rule.action == FLEXingRuleActionAlphaZero ||
                         rule.action == FLEXingRuleActionDisableInteraction ||
                         rule.action == FLEXingRuleActionRemoveFromSuperview ||
                         rule.action == FLEXingRuleActionPersistentHidden);
    if (hidingAction && FLEXingIsStructuralInteractionView(view)) {
        BOOL classLevelPersistentHide =
            (rule.action == FLEXingRuleActionPersistentHidden && !rule.preciseTargeting);
        if (!classLevelPersistentHide) {
            FLEXingTraceLaunch(@"rule.guard.structural",
                [NSString stringWithFormat:@"class=%@ action=%ld precise=%d rule=%@",
                 NSStringFromClass(view.class) ?: @"?", (long)rule.action,
                 rule.preciseTargeting ? 1 : 0, rule.name ?: rule.ruleUUID ?: @""]);
            return FLEXingViewApplyResultProtectedTarget;
        }
    }

    switch (rule.action) {

        // ── L2 ────────────────────────────────────────────────────────────────

        case FLEXingRuleActionHidden: {
            dispatch_async(dispatch_get_main_queue(), ^{
                // 异步入队后视图可能才挂到 VC 上成为页面根视图：入队后再核一次禁区。
                if (FLEXingIsStructuralInteractionView(view)) return;
                FLEXingApplyRuleHidden(view);
                // 开屏复核用：被规则藏掉 ≠ 广告结束（App 可能仍在等倒计时）。
                FLEXingLaunchAdTerminatorMarkViewHiddenByRule(view);
                // 只隐藏会让 Auto Layout 继续预留这块空间（用户看到的"广告没了、空白还在"）。
                // 隐藏后立即回收占位；需要保留占位的场景请改用「设为透明」。
                FLEXingCollapseSpaceForViewDepth(view, 0);
                // 列表（IGListKit / 固定尺寸布局）里 frame / 约束都压不住行高，
                // 行高只认 delegate 的 sizeForItem。刚藏掉的这一行如果还没滚进视野，
                // 自愈扫描看不到它，用户滚过去就会先看到一块空白 —— 这里直接把
                // 「这一行是空的」登记进去，下一帧布局就收掉。
                // 1.9.3：用户规则亲自隐藏属于确定性信号，走 noteRuleHidden… 直通确认，
                // 省掉 2 轮观察（稳态下那是 1.2s 的可见空白）。
                [[FLEXingPlaceholderHealer sharedHealer] noteRuleHiddenContentInView:view];
                // 被用户/规则当成广告藏掉、类名却不在广告词表里 → 词表缺口的最强线索。
                // 记进识别诊断（按类去重），下次不用再靠分析包找这几个类。
                NSString *hiddenName = NSStringFromClass(view.class);
                if (hiddenName.length > 0 &&
                    ![FLEXingAdControlHeuristics classNameLooksLikeAdRelated:hiddenName]) {
                    [FLEXingAdDiagnostics noteClassOnce:FLEXingAdDiagnosticsKindUncategorizedAd
                                              className:hiddenName
                                                  extra:@{ @"reason": @"rule-hidden",
                                                            @"frame": NSStringFromCGRect(view.frame) }];
                }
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
                if (FLEXingIsStructuralInteractionView(view)) return;
                if (!objc_getAssociatedObject(view, kFLEXingRuleOriginalAlphaKey)) {
                    objc_setAssociatedObject(view, kFLEXingRuleOriginalAlphaKey, @(view.alpha),
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                if (!objc_getAssociatedObject(view, kFLEXingRuleOriginalInteractionKey)) {
                    objc_setAssociatedObject(view, kFLEXingRuleOriginalInteractionKey,
                                             @(view.userInteractionEnabled),
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                view.alpha = 0.0;
                view.userInteractionEnabled = NO;
                FLEXingLaunchAdTerminatorMarkViewHiddenByRule(view);
            });
            rule.installStatus = @"installed";
            return FLEXingViewApplyResultSuccess;
        }

        case FLEXingRuleActionDisableInteraction: {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (FLEXingIsStructuralInteractionView(view)) return;
                if (!objc_getAssociatedObject(view, kFLEXingRuleOriginalInteractionKey)) {
                    objc_setAssociatedObject(view, kFLEXingRuleOriginalInteractionKey,
                                             @(view.userInteractionEnabled),
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                view.userInteractionEnabled = NO;
            });
            rule.installStatus = @"installed";
            return FLEXingViewApplyResultSuccess;
        }

        case FLEXingRuleActionRemoveFromSuperview: {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (FLEXingIsStructuralInteractionView(view)) return;
                FLEXingLaunchAdTerminatorMarkViewHiddenByRule(view);
                [view removeFromSuperview];
            });
            rule.recoverable = NO;
            rule.installStatus = @"needsReboot";
            return FLEXingViewApplyResultUnrecoverable;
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
        // 本动作（层级为 L3）本身不直接改任何视图属性，只负责读取配对状态并
        // 返回明确结果：真正的高度归零由配对的 L1 规则（ReturnValue 动作，
        // hook heightForRowAtIndexPath: 返回 0）完成，两者必须同装同卸。
        // pairedRuleUUID 非空已由 FLEXingRuleModel.validationError 在安装前
        // 强制校验；这里再做一次运行时核验，防止配对规则中途被单独卸载。
        case FLEXingRuleActionReclaimRowHeight: {
            if (rule.pairedRuleUUID.length == 0) {
                rule.installStatus = @"缺少配对的数量规则（pairedRuleUUID），拒绝安装";
                return FLEXingViewApplyResultUnsupportedAction;
            }
            FLEXingRule *pairedRule = nil;
            for (FLEXingRule *r in [[FLEXingRuleStore sharedStore] localRulesForBundle:rule.bundleIdentifier]) {
                if ([r.ruleUUID isEqualToString:rule.pairedRuleUUID]) { pairedRule = r; break; }
            }
            if (!pairedRule || !pairedRule.enabled) {
                rule.installStatus = @"配对的数量规则不存在或已停用，行高归零不会生效";
                return FLEXingViewApplyResultUnsupportedAction;
            }
            rule.installStatus = [NSString stringWithFormat:
                @"行高归零由配对规则「%@」负责（L1 hook heightForRow 返回 0），本标记确认配对关系正常",
                pairedRule.name ?: pairedRule.ruleUUID];
            return FLEXingViewApplyResultSuccess;
        }

        // ── 批次 3 新增：CollapseAdCell（F5）已确认广告 cell 的受控高度坍陷 ──
        case FLEXingRuleActionCollapseAdCell: {
            if ([self _installCollapseAdCellForView:view rule:rule]) {
                rule.installStatus = @"installed";
                return FLEXingViewApplyResultSuccess;
            }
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
        // 批次 3 新增：最佳努力恢复——尝试还原 contentView 已被坍陷的约束/高度；
        // 与现有 PersistentHidden 一致的已知限制：类级 layoutSubviews 钩子本身
        // 不在这里卸载（需要 uninstallAllPersistentRules 整体卸载），单条规则
        // revert 只能恢复“已经发生过坍陷的那个具体 contentView 实例”。
        case FLEXingRuleActionCollapseAdCell: {
            // 撤销时传进来的可能是广告子视图（规则 className 指向子视图的场景），
            // 也可能是 Cell 本身。统一向上找到 contentView 宿主再还原，不能只认 view 自己。
            UIView *host = FLEXingEnclosingContentViewHost(view);
            UIView *contentView = nil;
            if (host && [host respondsToSelector:@selector(contentView)]) {
                contentView = [(id)host contentView];
            }
            if (contentView) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    FLEXingRestoreCollapsedSpace(contentView);
                    [contentView.superview setNeedsLayout];
                    [contentView.superview layoutIfNeeded];
                });
            }
            break;
        }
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
        FLEXingApplyRuleHidden(view);
        FLEXingCollapseSpaceForViewDepth(view, 0);
        // 同 Hidden：固定尺寸布局里行高只认 sizeForItem，必须让自愈立刻记账。
        // 1.9.3：走「规则亲自隐藏」入口，直通确认（省 2 轮观察）。
        [[FLEXingPlaceholderHealer sharedHealer] noteRuleHiddenContentInView:view];
        NSString *hiddenName = NSStringFromClass(view.class);
        if (hiddenName.length > 0 &&
            ![FLEXingAdControlHeuristics classNameLooksLikeAdRelated:hiddenName]) {
            [FLEXingAdDiagnostics noteClassOnce:FLEXingAdDiagnosticsKindUncategorizedAd
                                      className:hiddenName
                                          extra:@{ @"reason": @"rule-persistent-hidden",
                                                    @"frame": NSStringFromCGRect(view.frame) }];
        }
    });
    return YES;
}

// 批次 3 新增：CollapseAdCell（F5）的类级钩子安装，结构与
// _installPersistentHiddenForView:rule: 完全平行，但写入独立的
// FLEXingCollapseCellMap，钩子函数是 FLEXingPersistentCollapseCellLayoutSubviews，
// 且安装时不设置 view.hidden（坍陷发生在 contentView 上，由钩子函数内部触发）。
//
// 关键修正（根治「规则 className 指向广告子视图时静默失效」）：
// 全局探索按类名聚合视图，信息流广告命中的常常是 Cell 内部的广告子视图类
// （GDTNativeAdView / XXAdCardView…），而不是 Cell 类本身。老逻辑把 Hook 装在
// 子视图类上，可子视图没有 contentView，钩子里的坍陷分支永远进不去，规则外表
// 显示「已生效」、实际什么都不做。现在：
//   1) 沿父链找到真正带 contentView 的宿主（Cell），把类级 Hook 装在宿主类上；
//   2) 把规则 className 记为「锚点类名」，钩子只对 contentView 子树里确实含
//      锚点类的那一行坍陷，普通行复用时自动还原（误杀范围不扩大）；
//   3) 规则 className 本身就是广告 Cell 类时保持老行为（无锚点、宽泛判断）。
// 宿主若是系统类（UITableViewCell / _UICollection…）一律拒绝 Hook，避免拖慢全局列表。
- (BOOL)_installCollapseAdCellForView:(UIView *)view rule:(FLEXingRule *)rule {
    NSString *anchorClassName = NSStringFromClass(view.class);
    if (anchorClassName.length == 0) return NO;
    // 安装期硬门禁与 FLEXingRuleModel.validationError 保持一致：编辑器保存路径
    // 有校验，但手工拼装/导入的 JSON 可能绕过，这里必须再核一次。
    if (rule.layer != FLEXingRuleLayerL2) {
        rule.installStatus = @"广告 Cell 受控坍陷属于 L2 动作，当前规则层级不符";
        return NO;
    }
    if (rule.detectionConfidence < 80) {
        rule.installStatus = @"广告 Cell 受控坍陷要求识别置信度 ≥ 80，已拒绝安装";
        return NO;
    }
    if (!rule.recoverable) {
        rule.installStatus = @"广告 Cell 受控坍陷必须标记为可恢复（recoverable=YES）";
        return NO;
    }
    // 规则 className 必须带广告语义，防止拿一个普通类名把整类列表装成可坍陷。
    // 具体样式子类（CQNativeViewStyle103 等）自身不含 ad token、广告语义在 SDK
    // 基类（CQNativeAdView）上：自身不命中时沿运行时父类链向上再查至多 3 层。
    if (!FLEXingAnchorClassIsAdRelated(view.class)) {
        rule.installStatus = @"F5 仅允许作用于广告相关类名；"
                              @"当前类名及其父类链（≤3 层）均不含广告特征，拒绝坍陷以免误伤正常行";
        return NO;
    }

    // 定位真正要坍陷的 contentView 宿主。view 自身有 contentView 时就是老路径。
    UIView *host = FLEXingEnclosingContentViewHost(view);
    if (!host) {
        rule.installStatus = @"未找到带 contentView 的 Cell 容器，F5 无法坍陷；"
                              @"该广告更适合用持久隐藏 / 数据层规则处理";
        return NO;
    }
    Class cls = host.class;
    if (!cls) return NO;
    NSString *className = NSStringFromClass(cls);
    if (className.length == 0) return NO;
    // 不碰系统类：UITableViewCell / _UICollection… 的 layoutSubviews 被改会影响整个 App。
    if ([className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"]) {
        rule.installStatus = @"广告子视图所在的 Cell 是系统类，拒绝 Hook 系统类以免拖慢全局列表；"
                              @"请改用数据层 / 插入点规则";
        return NO;
    }
    // host == view ⇒ 规则 className 就是 Cell 类（老行为，无锚点）；
    // host != view ⇒ 规则 className 是 Cell 内的广告子视图（新行为，精确锚点）。
    NSString *anchor = (host == view) ? nil : anchorClassName;

    [_lock lock];
    FLEXingPersistentHideRecord *record = FLEXingCollapseCellMap()[className];
    if (!record) {
        record = [FLEXingPersistentHideRecord new];
        record.cls = cls;
        record.ruleUUIDs = [NSMutableSet set];
        record.anchorClassNames = [NSMutableSet set];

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
                                                          (IMP)FLEXingPersistentCollapseCellLayoutSubviews);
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
                            (IMP)FLEXingPersistentCollapseCellLayoutSubviews, "v@:");
        }
        FLEXingCollapseCellMap()[className] = record;
    }
    if (!record.anchorClassNames) record.anchorClassNames = [NSMutableSet set];
    if (anchor.length > 0) {
        [record.anchorClassNames addObject:anchor];
        // 同时记族根：一处规则覆盖整族样式类，避免「换个广告样式就漏」。
        NSString *familyRoot = FLEXingAdClassFamilyRootName(view.class);
        if (familyRoot.length > 0) [record.anchorClassNames addObject:familyRoot];
    } else {
        // 老路径规则（className 即 Cell 类）：保留宽泛子树判断的语义。
        record.wideAdSignal = YES;
    }
    // 刻意**不**把「装过规则」当成广告证据写入类族记忆。
    // 用户在设计阶段会批量给一堆类加规则来试效果（有些连他自己都不知道作用），
    // 拿这种信号去扩宽自动判定，等于把试验污染固化成长期结论。记忆只认两件事：
    //   ① 类名硬证据（数据层剔除过广告条目）；② 用户在「广告类族记忆」页手动标记。
    // 规则是否真的有效，看规则自身的命中次数即可，与记忆无关。
    [record.ruleUUIDs addObject:rule.ruleUUID ?: @""];
    NSSet<NSString *> *anchors = [record.anchorClassNames copy];
    BOOL wide = record.wideAdSignal;
    [_lock unlock];

    // 当前瞬间可能还没加载出广告子视图；钩子已经装好，后续排版会再次判断，
    // 因此这里不提前失败，只在确实识别到广告信号时先坍陷一次。
    // 判据必须与钩子内 FLEXingContentViewHasAdSignal 完全一致，否则会先坍陷再还原闪烁。
    UIView *contentView = [(id)host contentView];
    if (contentView && FLEXingContentViewHasAdSignal(contentView, anchors, wide)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            FLEXingCollapseSpaceForViewDepth(contentView, 0);
        });
    }
    return YES;
}

- (void)uninstallAllPersistentRules {
    // 1.7.31：还原 layoutSubviews 的 IMP 必须在主线程 —— 清表与还原之间若插入一次布局，
    // 钩子会拿不到记录而跳过原实现，整张列表停止布局。调用方（_teardownAllModules /
    // 热重载）已在主线程，这里兜底。
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self uninstallAllPersistentRules]; });
        return;
    }
    // 两类钩子可能在同一个类上叠加安装（PersistentHidden + CollapseAdCell）：
    // 后安装者的 originalIMP 会指向前一个钩子。若仍按旧逻辑“先恢复持久隐藏、
    // 再恢复坍陷”，最终 layoutSubviews 会被恢复成另一个钩子函数，而其映射表
    // 已被清空，导致 layoutSubviews 变成空实现、整个列表不再布局。
    // 这里统一收集两张表，按“链头”（真正的原始 IMP）恢复一次。
    NSDictionary<NSString *, FLEXingPersistentHideRecord *> *persistentSnapshot;
    NSDictionary<NSString *, FLEXingPersistentHideRecord *> *collapseSnapshot;
    [_lock lock];
    persistentSnapshot = [FLEXingPersistentHideMap() copy];
    collapseSnapshot = [FLEXingCollapseCellMap() copy];
    [FLEXingPersistentHideMap() removeAllObjects];
    [FLEXingCollapseCellMap() removeAllObjects];
    [_lock unlock];

    NSMutableSet<NSString *> *classNames = [NSMutableSet set];
    [classNames addObjectsFromArray:persistentSnapshot.allKeys];
    [classNames addObjectsFromArray:collapseSnapshot.allKeys];

    // addedMethod=YES 的记录先不动：它的 originalIMP 可能是父类上的另一个钩子，
    // 必须等父类恢复完、再取父类“最终”的实现，否则会留下指向空映射的钩子。
    NSMutableArray<FLEXingPersistentHideRecord *> *deferredAddedMethods = [NSMutableArray array];

    for (NSString *className in classNames) {
        FLEXingPersistentHideRecord *persistent = persistentSnapshot[className];
        FLEXingPersistentHideRecord *collapse = collapseSnapshot[className];
        FLEXingPersistentHideRecord *base = persistent ?: collapse;
        if (!base) continue;

        if (base.addedMethod) {
            [deferredAddedMethods addObject:base];
            continue;
        }

        // 从 base 的 originalIMP 出发，遇到我们自己的钩子就继续追溯到更早的原始 IMP。
        IMP original = base.originalIMP;
        NSInteger guard = 0;
        while (guard++ < 4 && original) {
            FLEXingPersistentHideRecord *next = nil;
            if (original == (IMP)FLEXingPersistentHideLayoutSubviews) {
                next = persistent;
            } else if (original == (IMP)FLEXingPersistentCollapseCellLayoutSubviews) {
                next = collapse;
            } else {
                break;
            }
            if (!next || next == base || !next.originalIMP) break;
            original = next.originalIMP;
        }

        if (original) {
            Method method = class_getInstanceMethod(base.cls, @selector(layoutSubviews));
            if (method) {
                method_setImplementation(method, original);
            }
        }
    }

    // 按继承深度升序处理：先恢复父类，子类再取父类最终实现。
    [deferredAddedMethods sortUsingComparator:^NSComparisonResult(FLEXingPersistentHideRecord *a,
                                                                  FLEXingPersistentHideRecord *b) {
        NSInteger da = 0, db = 0;
        for (Class c = a.cls; c; c = class_getSuperclass(c)) da++;
        for (Class c = b.cls; c; c = class_getSuperclass(c)) db++;
        if (da == db) return NSOrderedSame;
        return da < db ? NSOrderedAscending : NSOrderedDescending;
    }];
    for (FLEXingPersistentHideRecord *record in deferredAddedMethods) {
        Class superclass = class_getSuperclass(record.cls);
        IMP superIMP = superclass
            ? class_getMethodImplementation(superclass, @selector(layoutSubviews)) : NULL;
        if (superIMP) {
            class_replaceMethod(record.cls, @selector(layoutSubviews), superIMP, "v@:");
        }
    }
}

// ─── 延迟规则注册 ─────────────────────────────────────────────────────────────

- (void)registerDeferredRule:(FLEXingRule *)rule {
    NSString *uuid = rule.ruleUUID ?: @"";
    [_lock lock];
    // 以 ruleUUID 去重（O(1)），避免规则多时每次注册都线性扫数组。
    if (uuid.length > 0 && [_deferredRuleUUIDs containsObject:uuid]) {
        [_lock unlock];
        return;
    }
    [_deferredRules addObject:rule];
    if (uuid.length > 0) [_deferredRuleUUIDs addObject:uuid];
    NSString *className = rule.className;
    if (className.length > 0) {
        NSMutableArray<FLEXingRule *> *bucket = _deferredRulesByClass[className];
        if (!bucket) {
            bucket = [NSMutableArray array];
            _deferredRulesByClass[className] = bucket;
        }
        [bucket addObject:rule];
    }
    [_lock unlock];
}

- (void)unregisterDeferredRule:(FLEXingRule *)rule {
    NSString *uuid = rule.ruleUUID ?: @"";
    [_lock lock];
    if (uuid.length > 0) {
        for (NSInteger i = (NSInteger)_deferredRules.count - 1; i >= 0; i--) {
            if ([_deferredRules[(NSUInteger)i].ruleUUID isEqualToString:uuid]) {
                [_deferredRules removeObjectAtIndex:(NSUInteger)i];
            }
        }
        [_deferredRuleUUIDs removeObject:uuid];
    }
    NSString *className = rule.className;
    NSMutableArray<FLEXingRule *> *bucket = className.length > 0 ? _deferredRulesByClass[className] : nil;
    if (bucket) {
        for (NSInteger i = (NSInteger)bucket.count - 1; i >= 0; i--) {
            if ([bucket[(NSUInteger)i].ruleUUID isEqualToString:uuid]) {
                [bucket removeObjectAtIndex:(NSUInteger)i];
            }
        }
        if (bucket.count == 0) [_deferredRulesByClass removeObjectForKey:className];
    }
    [_lock unlock];
}

- (void)unregisterAllDeferredRules {
    [_lock lock];
    [_deferredRules removeAllObjects];
    [_deferredRulesByClass removeAllObjects];
    [_deferredRuleUUIDs removeAllObjects];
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
        // 【优化点】规则要求特定 Window 时，view 尚未挂载到 Window 也必须拒绝匹配；
        // 原逻辑在 windowClass=nil 时放行，可能在延迟挂载/复用期间误命中。
        if (windowClass.length == 0 || ![rule.windowClass isEqualToString:windowClass]) {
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

    NSString *className = NSStringFromClass(view.class);
    if (className.length == 0) return;

    // 按 className 取桶：每个视图只遍历自己类别的规则，而不是全部 L2/L3 规则。
    [_lock lock];
    NSArray<FLEXingRule *> *rules = [_deferredRulesByClass[className] copy];
    [_lock unlock];
    if (rules.count == 0) return;

    NSMutableSet<NSString *> *appliedUUIDs = objc_getAssociatedObject(view, kFLEXingAppliedRuleUUIDsKey);

    for (FLEXingRule *rule in rules) {
        if (rule.layer == FLEXingRuleLayerL1 || !rule.enabled) continue;
        if (rule.className.length == 0 || ![rule.className isEqualToString:className]) continue;
        if (![self rule:rule matchesView:view]) continue;

        NSString *uuid = rule.ruleUUID ?: @"";
        if (uuid.length == 0) continue;
        if ([appliedUUIDs containsObject:uuid]) continue;

        // 1.9.17：单条规则异常必须隔离。之前这里没有 @try，一条规则在 applyRule 里
        // 抛异常（KVC / 约束 / 选择子不存在…）会中断整批，同一视图上后面的规则全部
        // 不再执行 —— 现象就是「规则整体无效，屏蔽掉某一条后其余突然全部生效」。
        FLEXingViewApplyResult result = FLEXingViewApplyResultUnsupportedAction;
        @try {
            result = [self applyRule:rule toView:view];
        } @catch (NSException *exception) {
            FLEXingTraceLaunch(@"rule.apply.failed",
                [NSString stringWithFormat:@"class=%@ uuid=%@ reason=%@",
                    className, rule.ruleUUID ?: @"", exception.reason ?: @""]);
            continue;
        }
        // ProtectedTarget 也记为「已处理」：结构容器不会中途变成普通视图，
        // 每轮 didMoveToSuperview 重复撞闸只会刷 trace，没有任何收益。
        if (result == FLEXingViewApplyResultSuccess ||
            result == FLEXingViewApplyResultUnrecoverable ||
            result == FLEXingViewApplyResultProtectedTarget) {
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
