//
//  FLEXingLaunchLifecycleAnalyzer.m
//  FlexPatch
//

#import "FLEXingLaunchLifecycleAnalyzer.h"
#import "FLEXingAdControlHeuristics.h"
#import <objc/runtime.h>

/// 结束/跳过词表：独立于 FLEXingMethodAnalyzer 内部词表，只服务于本模块对
/// "哪个方法最可能是结束/跳过动作"的判定，不影响任何现有打分逻辑。
static BOOL FLEXingSelectorLooksLikeFinishOrSkip(NSString *selector) {
    NSString *lower = selector.lowercaseString;
    NSArray<NSString *> *hints = @[@"finish", @"finished", @"didfinish", @"close",
                                   @"dismiss", @"skip", @"complete", @"completed",
                                   @"stop", @"end", @"cancel",
                                   // 开屏倒计时走完 = 结束动作：命中这些说明它就是
                                   // 「时间到 → 收广告」的落点，优先级高于纯 tick。
                                   @"timeup", @"countdownend", @"endcountdown",
                                   @"countdowncomplete", @"countdownfinish",
                                   @"skipad", @"closead", @"hidead"];
    for (NSString *hint in hints) {
        if ([lower containsString:hint]) return YES;
    }
    return NO;
}

@implementation FLEXingLaunchLifecycleAnalyzer

+ (nullable UIViewController *)_hostViewControllerForView:(UIView *)view {
    UIResponder *responder = view.nextResponder;
    NSInteger depth = 0;
    while (responder && depth < 20) {
        if ([responder isKindOfClass:[UIViewController class]]) {
            return (UIViewController *)responder;
        }
        responder = responder.nextResponder;
        depth++;
    }
    return nil;
}

/// 在对象的实例变量里找角色为 Manager/DataModel 的对象型 ivar（最多扫 2 层
/// 父类），不递归进入 ivar 的 ivar——避免无限展开，也避免误触未初始化对象。
+ (nullable id)_managerLikeIvarObjectInObject:(id)object {
    if (!object) return nil;
    Class cls = [object class];
    NSInteger classDepth = 0;
    while (cls && classDepth < 3) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        if (ivars) {
            for (unsigned int i = 0; i < count; i++) {
                const char *typeEncoding = ivar_getTypeEncoding(ivars[i]);
                if (!typeEncoding || typeEncoding[0] != '@') continue; // 只看对象型 ivar

                // 1.7.31（审查 F2-9）：不再 object_getIvar 解引用 —— weak / 未初始化的 ivar
                // 会直接 SIGSEGV，@try 拦不住（与 AI 分析包「绝不 object_getIvar」铁律一致）。
                // 改走 KVC：按 ivar 名取值，异常可捕获。
                const char *ivarName = ivar_getName(ivars[i]);
                if (!ivarName) continue;
                id value = nil;
                @try {
                    value = [object valueForKey:[NSString stringWithUTF8String:ivarName]];
                } @catch (__unused NSException *exception) {
                    continue;
                }
                if (!value) continue;

                NSString *valueClassName = NSStringFromClass([value class]);
                FLEXingAdControlRole role = [FLEXingAdControlHeuristics roleForClassName:valueClassName];
                if (role == FLEXingAdControlRoleManager || role == FLEXingAdControlRoleDataModel) {
                    free(ivars);
                    return value;
                }
            }
            free(ivars);
        }
        cls = class_getSuperclass(cls);
        classDepth++;
    }
    return nil;
}

+ (nullable id)controlObjectCandidateForView:(UIView *)view {
    if (!view) return nil;

    UIViewController *host = [self _hostViewControllerForView:view];
    if (!host) return nil;

    // 优先级①：宿主 VC 本身若类名命中广告相关词表（角色 Page/Manager），
    // 直接把 VC 当控制对象——这是最常见的"开屏 VC 自己管理倒计时"形态。
    NSString *hostClassName = NSStringFromClass(host.class);
    FLEXingAdControlRole hostRole = [FLEXingAdControlHeuristics roleForClassName:hostClassName];
    if (hostRole != FLEXingAdControlRoleUnknown &&
        hostRole != FLEXingAdControlRoleLeafView &&
        hostRole != FLEXingAdControlRoleGenericContainer) {
        return host;
    }

    // 优先级②：VC 上挂着的 Manager/DataModel 型 ivar——常见于"VC 很薄，
    // 真正的开屏逻辑在一个单独的 AdManager 对象里"的形态。
    id managerIvar = [self _managerLikeIvarObjectInObject:host];
    if (managerIvar) return managerIvar;

    // 优先级③：退而求其次，VC 本身（即便类名看不出广告相关），因为它终归是
    // 唯一能确认的、与这块开屏视图直接关联的控制层对象。
    return host;
}

+ (nullable NSString *)controlObjectClassNameForView:(UIView *)view {
    id controlObject = [self controlObjectCandidateForView:view];
    return controlObject ? NSStringFromClass([controlObject class]) : nil;
}

+ (NSArray<FLEXingMethodCandidate *> *)finishCandidatesForControlObject:(id)controlObject
                                                                maxCount:(NSUInteger)maxCount {
    if (!controlObject || maxCount == 0) return @[];

    Class cls = [controlObject class];
    NSString *className = NSStringFromClass(cls);
    if ([className hasPrefix:@"FLEX"] || [className hasPrefix:@"FHS"] ||
        [className hasPrefix:@"FlexPatch"]) {
        return @[];
    }

    NSMutableArray<FLEXingMethodCandidate *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    Class cursor = cls;
    for (NSInteger depth = 0; cursor && depth < 3; depth++, cursor = class_getSuperclass(cursor)) {
        if (cursor == [NSObject class] || cursor == [UIViewController class] ||
            cursor == [UIResponder class]) {
            break;
        }
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cursor, &count);
        if (!methods) continue;

        for (unsigned int i = 0; i < count; i++) {
            NSString *selector = NSStringFromSelector(method_getName(methods[i]));
            if (selector.length == 0 || [selector containsString:@":"]) continue; // 只看 0 参数
            if ([seen containsObject:selector]) continue;

            BOOL matchesLifecycle = [FLEXingMethodAnalyzer selectorLooksLikeLifecycleCallback:selector];
            BOOL matchesFinishOrSkip = FLEXingSelectorLooksLikeFinishOrSkip(selector);
            if (!matchesLifecycle && !matchesFinishOrSkip) continue;

            const char *enc = method_getTypeEncoding(methods[i]);
            NSString *encoding = enc ? [NSString stringWithUTF8String:enc] : @"";
            if (encoding.length == 0) continue;
            char ret = [encoding characterAtIndex:0];
            if (ret != 'v') continue; // S2 严格要求返回 void（§5.2 准入条件②）

            FLEXingMethodCandidate *candidate = [FLEXingMethodCandidate new];
            candidate.className = className;
            candidate.ownerClassName = NSStringFromClass(cursor);
            candidate.selector = selector;
            candidate.typeEncoding = encoding;
            candidate.superclassDepth = depth;
            candidate.isClassMethod = NO;
            candidate.suggestedAction = FLEXingRuleActionInvokeAdFinish;
            candidate.suggestedValueType = FLEXingRuleValueTypeVoid;
            // 优先级：直接命中结束/跳过词的候选排前面；仅命中生命周期词
            // （比如单纯的 timer/tick）的候选分数更低，因为它更可能只是
            // 计时本身而不是"结束"动作。
            candidate.score = matchesFinishOrSkip ? 70 : 40;
            candidate.reasonText = matchesFinishOrSkip
                ? @"命中结束/跳过词表：疑似能触发开屏结束流程的动作方法（未验证，"
                  @"需在真机确认调用后主页能否按预期出现）"
                : @"命中生命周期词表（计时/完成类）：可能与倒计时相关，但未必是"
                  @"结束动作本身（未验证，建议先核对方法具体实现）";

            [seen addObject:selector];
            [result addObject:candidate];
            if (result.count >= maxCount) break;
        }
        free(methods);
        if (result.count >= maxCount) break;
    }

    [result sortUsingComparator:^NSComparisonResult(FLEXingMethodCandidate *a, FLEXingMethodCandidate *b) {
        if (a.score == b.score) return [a.selector compare:b.selector];
        return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
    }];
    return result;
}

@end
