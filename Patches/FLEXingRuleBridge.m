//
//  FLEXingRuleBridge.m
//  FlexPatch
//

#import "FLEXingRuleBridge.h"
#import <UIKit/UIKit.h>
#import "FLEXingRuleEditorController.h"
#import "FLEXingRuleInstaller.h"
#import "FLEXingUnitEngine.h"
#import <objc/runtime.h>

@interface FLEXingRuleBridge ()
@property (nonatomic) BOOL entryRegistered;
@end

@implementation FLEXingRuleBridge

+ (instancetype)sharedBridge {
    static FLEXingRuleBridge *b;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ b = [FLEXingRuleBridge new]; });
    return b;
}

// ─── FLEX 全局菜单注册 ────────────────────────────────────────────────────────

- (void)registerFLEXEntryIfNeeded:(id)flexManager {
    if (self.entryRegistered || !flexManager) return;

    // 优先尝试新 API（带 ViewController block）
    SEL newSel = NSSelectorFromString(@"registerGlobalEntryWithName:viewControllerFutureBlock:");
    SEL oldSel = NSSelectorFromString(@"registerGlobalEntryWithName:action:");

    if ([flexManager respondsToSelector:newSel]) {
        // 新 API：传入返回 UIViewController 的 block
        typedef UIViewController * (^FLEXViewControllerBlock)(void);
        FLEXViewControllerBlock block = ^UIViewController * {
            return [[FLEXingRuleEditorController alloc] initForCurrentBundle];
        };
        ((void(*)(id,SEL,NSString*,FLEXViewControllerBlock))
         [flexManager methodForSelector:newSel])(flexManager, newSel, @"FlexPatch 规则", block);

        self.entryRegistered = YES;
        NSLog(@"[FlexPatch] 已注册 FLEX 全局菜单入口（新 API）");

    } else if ([flexManager respondsToSelector:oldSel]) {
        // 旧 API：action block
        typedef void (^FLEXActionBlock)(__kindof UITableViewController *host);
        FLEXActionBlock action = ^(__kindof UITableViewController *host) {
            FLEXingRuleEditorController *vc = [[FLEXingRuleEditorController alloc] initForCurrentBundle];
            if (host.navigationController) {
                [host.navigationController pushViewController:vc animated:YES];
            } else {
                UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
                [(UIViewController *)host presentViewController:nav animated:YES completion:nil];
            }
        };
        ((void(*)(id,SEL,NSString*,FLEXActionBlock))
         [flexManager methodForSelector:oldSel])(flexManager, oldSel, @"FlexPatch 规则", action);

        self.entryRegistered = YES;
        NSLog(@"[FlexPatch] 已注册 FLEX 全局菜单入口（旧 API）");

    } else {
        NSLog(@"[FlexPatch] FLEXManager 不支持 global entry 注册，跳过");
    }

    // setSkippedViewPredicate: 让 FLEX 视图选择器跳过 FlexPatch 自身覆盖层
    SEL skipSel = NSSelectorFromString(@"setSkippedViewPredicate:");
    if ([flexManager respondsToSelector:skipSel]) {
        BOOL (^predicate)(UIView *) = ^BOOL(UIView *view) {
            return [NSStringFromClass([view class]) hasPrefix:@"FLEXing"] ||
                   [NSStringFromClass([view class]) hasPrefix:@"FlexPatch"];
        };
        ((void(*)(id,SEL,id))[flexManager methodForSelector:skipSel])(flexManager, skipSel, predicate);
    }

    // ── 第二个 globals 入口："从当前前台视图创建规则" ──────────────────────────
    // FLEX 没有暴露视图选中事件回调，使用公开 API 注册操作入口：
    // 用户在 FLEX 中浏览完视图后，切到 Globals 点击此条目，
    // 自动抓取当前 keyWindow 最顶层的非 FLEX 视图作为目标。
    SEL viewRuleSel = NSSelectorFromString(@"registerGlobalEntryWithName:action:");
    if ([flexManager respondsToSelector:viewRuleSel]) {
        typedef void (^FLEXActionBlock)(__kindof UITableViewController *host);
        __weak typeof(self) weakSelf = self;
        FLEXActionBlock viewAction = ^(__kindof UITableViewController *host) {
            [weakSelf _presentDraftFromTopViewViaHost:host];
        };
        ((void(*)(id,SEL,NSString*,FLEXActionBlock))
         [flexManager methodForSelector:viewRuleSel])(flexManager, viewRuleSel,
             @"FlexPatch — 对当前视图创建规则", viewAction);
        NSLog(@"[FlexPatch] 已注册「对当前视图创建规则」入口");
    }
}

// ─── 辅助：从最顶层非FLEX视图生成L2草稿并弹出编辑器 ─────────────────────────

- (void)_presentDraftFromTopViewViaHost:(__kindof UITableViewController *)host {
    // 找 keyWindow 最顶层的非 FLEX / 非 FlexPatch 视图
    UIWindow *keyWindow = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow) { keyWindow = w; break; }
    }
    if (!keyWindow) {
        [self _showAlert:@"无法获取 keyWindow" host:host]; return;
    }

    UIView *target = [self _topNonFLEXViewInView:keyWindow];
    if (!target) {
        [self _showAlert:@"未找到合适的目标视图" host:host]; return;
    }

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    FLEXingRule *draft = [self draftL2RuleFromView:target bundleID:bundleID];

    // 弹出规则详情编辑器（isNew=YES，让用户确认后保存）
    FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
        initWithRule:draft bundleID:bundleID isNew:YES];
    detail.onSaved = ^(FLEXingRule *rule) {
        [[FLEXingRuleInstaller sharedInstaller] reloadRules];
    };
    if (host.navigationController) {
        [host.navigationController pushViewController:detail animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc]
            initWithRootViewController:detail];
        [(UIViewController *)host presentViewController:nav animated:YES completion:nil];
    }
}

- (UIView *)_topNonFLEXViewInView:(UIView *)view {
    // 深度优先，返回最深的非 FLEX 叶子视图
    for (UIView *sub in view.subviews.reverseObjectEnumerator) {
        NSString *cls = NSStringFromClass([sub class]);
        if ([cls hasPrefix:@"FLEX"] || [cls hasPrefix:@"FLEXing"] || [cls hasPrefix:@"FlexPatch"]) {
            continue;
        }
        UIView *deeper = [self _topNonFLEXViewInView:sub];
        if (deeper) return deeper;
    }
    NSString *selfCls = NSStringFromClass([view class]);
    if ([selfCls hasPrefix:@"FLEX"] || [selfCls hasPrefix:@"FLEXing"] || [selfCls hasPrefix:@"FlexPatch"]) {
        return nil;
    }
    return view;
}

- (void)_showAlert:(NSString *)msg host:(__kindof UITableViewController *)host {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"FlexPatch" message:msg
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [(UIViewController *)host presentViewController:alert animated:YES completion:nil];
}

// ─── 入口1：视图选择器 → L2 规则草稿 ─────────────────────────────────────────

- (FLEXingRule *)draftL2RuleFromView:(UIView *)view bundleID:(NSString *)bundleID {
    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:bundleID];
    rule.layer    = FLEXingRuleLayerL2;
    rule.action   = FLEXingRuleActionHidden;  // 默认动作
    rule.className = NSStringFromClass([view class]);

    // 自动填充祖先签名
    NSMutableArray *ancestors = [NSMutableArray array];
    UIView *current = view.superview;
    NSInteger depth = 0;
    while (current && depth < 4) {
        [ancestors addObject:NSStringFromClass([current class])];
        current = current.superview;
        depth++;
    }
    rule.ancestorSignature = [ancestors componentsJoinedByString:@">"];

    // 窗口类
    UIWindow *window = view.window;
    if (window) rule.windowClass = NSStringFromClass([window class]);

    // name 默认用类名
    rule.name = [NSString stringWithFormat:@"隐藏 %@", rule.className];
    rule.recoverable = YES;
    return rule;
}

// ─── 入口2：Heap Objects 实例 → 方法列表 ─────────────────────────────────────

- (NSArray<NSDictionary *> *)methodListForObject:(id)object {
    if (!object) return @[];
    return [self methodListForClassName:NSStringFromClass([object class])];
}

// ─── 入口3：类名 → 方法列表 ──────────────────────────────────────────────────

- (NSArray<NSDictionary *> *)methodListForClassName:(NSString *)className {
    Class cls = objc_getClass(className.UTF8String);
    if (!cls) return @[];

    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];

    // 实例方法
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    for (unsigned int i = 0; i < count; i++) {
        SEL sel = method_getName(methods[i]);
        const char *enc = method_getTypeEncoding(methods[i]);
        NSString *selStr = NSStringFromSelector(sel);
        NSString *encStr = enc ? [NSString stringWithUTF8String:enc] : @"";
        [result addObject:@{
            @"selector":     selStr,
            @"typeEncoding": encStr,
            @"isClassMethod": @NO,
            @"className":    className,
            @"display":      [NSString stringWithFormat:@"- %@", selStr],
            @"subtitle":     [NSString stringWithFormat:@"%@ • %@", className,
                              [FLEXingUnitEngine readableDescriptionForTypeEncoding:encStr]],
        }];
    }
    free(methods);

    // 类方法（元类）
    Class meta = object_getClass(cls);
    Method *classMethods = class_copyMethodList(meta, &count);
    for (unsigned int i = 0; i < count; i++) {
        SEL sel = method_getName(classMethods[i]);
        const char *enc = method_getTypeEncoding(classMethods[i]);
        NSString *selStr = NSStringFromSelector(sel);
        NSString *encStr = enc ? [NSString stringWithUTF8String:enc] : @"";
        [result addObject:@{
            @"selector":     selStr,
            @"typeEncoding": encStr,
            @"isClassMethod": @YES,
            @"className":    className,
            @"display":      [NSString stringWithFormat:@"+ %@", selStr],
            @"subtitle":     [NSString stringWithFormat:@"%@ • %@", className,
                              [FLEXingUnitEngine readableDescriptionForTypeEncoding:encStr]],
        }];
    }
    free(classMethods);

    // 按 selector 名排序
    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"selector"] localizedCaseInsensitiveCompare:b[@"selector"]];
    }];
    return result;
}

// ─── 入口4：方法列表行 → L1 规则草稿（最短路径） ──────────────────────────────

- (FLEXingRule *)draftL1RuleFromClass:(NSString *)className
                             selector:(NSString *)selector
                        isClassMethod:(BOOL)isClassMethod
                         typeEncoding:(NSString *)typeEncoding
                             bundleID:(NSString *)bundleID {
    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:bundleID];
    rule.layer         = FLEXingRuleLayerL1;
    rule.className     = className;
    rule.selector      = selector;
    rule.isClassMethod = isClassMethod;
    rule.typeEncoding  = typeEncoding;
    rule.action        = FLEXingRuleActionSkip;    // 默认 skip，用户可改
    rule.valueType     = FLEXingRuleValueTypeVoid;
    rule.name          = [NSString stringWithFormat:@"%@ %@", isClassMethod ? @"+" : @"-", selector];

    // 阶段1：自动检查签名是否支持
    NSString *unsupported = [FLEXingUnitEngine unsupportedReasonForTypeEncoding:typeEncoding];
    if (unsupported) {
        rule.installStatus = [NSString stringWithFormat:@"⚠ %@", unsupported];
    }
    // abiValidated 默认 NO，需用户在编辑器中确认
    rule.abiValidated = NO;
    return rule;
}

@end
