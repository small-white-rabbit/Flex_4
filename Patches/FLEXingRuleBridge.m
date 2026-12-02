//
//  FLEXingRuleBridge.m
//  FlexPatch
//

#import "FLEXingRuleBridge.h"
#import <UIKit/UIKit.h>
#import "FLEXingRuleEditorController.h"
#import "FLEXingRuleInstaller.h"
#import "FLEXingRuleStore.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingViewEngine.h"
#import <objc/runtime.h>

@interface FLEXingRuleBridge ()
@property (nonatomic) BOOL entryRegistered;
- (void)_presentQuickAddSheetForView:(UIView *)view host:(UIViewController *)host;
- (void)_presentChildPickerFromView:(UIView *)view host:(UIViewController *)host;
- (void)_collectChildViewsOfView:(UIView *)view
                           depth:(NSInteger)depth
                            into:(NSMutableArray *)items;
- (NSString *)_positionDescriptionForView:(UIView *)view;
@end

// ─── 内部子元素选择器 ────────────────────────────────────────────────────────
// 空容器、透明或不可交互的子视图在 FLEX 的选点手势里点不到（或总是选到外层），
// 这里允许先选中 UI 层，再沿视图树向下钻取到具体元素后加规则。

@interface FLEXingChildViewItem : NSObject
@property (nonatomic, weak) UIView *view;
@property (nonatomic) NSInteger depth;
@end

@implementation FLEXingChildViewItem
@end

@interface FLEXingChildViewPickerController : UITableViewController
@property (nonatomic, copy) NSArray<FLEXingChildViewItem *> *items;
@property (nonatomic, copy) void (^onPick)(UIView *view);
@end

@implementation FLEXingChildViewPickerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择内部元素";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                             target:self action:@selector(_cancel)];
}

- (void)_cancel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.items.count > 0 ? (NSInteger)self.items.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ChildViewCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"ChildViewCell"];
    }
    cell.indentationWidth = 12.0;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;

    if (self.items.count == 0) {
        cell.indentationLevel = 0;
        cell.textLabel.text = @"当前视图没有可选子元素";
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    FLEXingChildViewItem *item = self.items[(NSUInteger)indexPath.row];
    UIView *view = item.view;
    cell.indentationLevel = item.depth - 1;
    cell.textLabel.text = view ? NSStringFromClass(view.class) : @"（已释放）";
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;

    NSMutableArray<NSString *> *flags = [NSMutableArray array];
    if (view.hidden) [flags addObject:@"hidden"];
    if (view.alpha < 0.01) [flags addObject:@"alpha=0"];
    if (!view.userInteractionEnabled) [flags addObject:@"不可交互"];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"第 %ld 层 · %.0f×%.0f · %@",
                                 (long)item.depth,
                                 CGRectGetWidth(view.bounds), CGRectGetHeight(view.bounds),
                                 flags.count > 0 ? [flags componentsJoinedByString:@" / "] : @"可见"];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row >= (NSInteger)self.items.count) return;

    UIView *view = self.items[(NSUInteger)indexPath.row].view;
    if (!view) return;

    void (^onPick)(UIView *) = self.onPick;
    [self dismissViewControllerAnimated:YES completion:^{
        if (onPick) onPick(view);
    }];
}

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

    // 实机诊断：注入侧启动时把自己解析的所有路径 dump 出来，
    // 与 manager 侧启动 dump 对比，一轮就知道规则写到哪、manager 能读到哪。
    [FLEXingRuleStore diagnosticDump];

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

// ─── 入口1 快捷版：选中视图 → 一步添加规则 ───────────────────────────────────

- (void)presentQuickAddForView:(UIView *)view host:(UIViewController *)host {
    if (!view || !host) return;
    // 手势与按钮可能同时触发，避免重复弹窗。
    if (host.presentedViewController) return;

    [self _presentQuickAddSheetForView:view host:host];
}

- (void)_presentQuickAddSheetForView:(UIView *)view host:(UIViewController *)host {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    FLEXingRule *draft = [self draftL2RuleFromView:view bundleID:bundleID];
    NSString *className = draft.className ?: NSStringFromClass([view class]);

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:className
                         message:[NSString stringWithFormat:@"位置：%@\n默认只作用于此处的元素；需要整类生效请选「所有同类」。",
                                  [self _positionDescriptionForView:view]]
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    void (^addAction)(NSString *, FLEXingRuleAction, BOOL) =
        ^(NSString *title, FLEXingRuleAction action, BOOL precise) {
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *alertAction) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            draft.action = action;
            draft.preciseTargeting = precise;
            [strongSelf _commitQuickRule:draft sourceView:view host:host];
        }]];
    };

    addAction(@"隐藏这个元素（仅此处）", FLEXingRuleActionHidden, YES);
    addAction(@"隐藏所有同类元素", FLEXingRuleActionHidden, NO);
    addAction(@"设为透明（仅此处）", FLEXingRuleActionAlphaZero, YES);
    addAction(@"禁用交互（仅此处）", FLEXingRuleActionDisableInteraction, YES);

    // 空容器 / 透明 / 不可交互的子视图在选点手势里点不到，给一条从当前视图向下
    // 钻取的入口，保证「UI 层下的内部元素」也能加规则。
    if (view.subviews.count > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"选择内部的子元素…"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *alertAction) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf _presentChildPickerFromView:view host:host];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"完整编辑…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *alertAction) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        FLEXingRuleDetailController *detail = [[FLEXingRuleDetailController alloc]
            initWithRule:draft bundleID:bundleID isNew:YES];
        detail.onSaved = ^(FLEXingRule *rule) {
            [[FLEXingRuleInstaller sharedInstaller] reloadRules];
            [[FLEXingViewEngine sharedEngine] applyDeferredRulesToView:view];
        };
        UINavigationController *navigationController =
            [[UINavigationController alloc] initWithRootViewController:detail];
        [host presentViewController:navigationController animated:YES completion:nil];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    // iPad / 横屏下 ActionSheet 必须给出锚点，否则会崩。
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = host.view;
        sheet.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(host.view.bounds), CGRectGetMidY(host.view.bounds), 1, 1);
    }
    [host presentViewController:sheet animated:YES completion:nil];
}

// 展示位置（窗口 → … → 选中视图），让用户确认规则会作用在哪一层。
- (NSString *)_positionDescriptionForView:(UIView *)view {
    NSMutableArray<NSString *> *chain = [NSMutableArray array];
    UIView *current = view;
    NSInteger depth = 0;
    while (current && depth < 5) {
        [chain insertObject:NSStringFromClass(current.class) atIndex:0];
        current = current.superview;
        depth++;
    }
    return [chain componentsJoinedByString:@" › "];
}

- (void)_presentChildPickerFromView:(UIView *)view host:(UIViewController *)host {
    NSMutableArray<FLEXingChildViewItem *> *items = [NSMutableArray array];
    [self _collectChildViewsOfView:view depth:1 into:items];
    if (items.count == 0) {
        [self _showAlert:@"没有可选子元素" host:host];
        return;
    }

    FLEXingChildViewPickerController *picker =
        [[FLEXingChildViewPickerController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    picker.items = items;

    __weak typeof(self) weakSelf = self;
    picker.onPick = ^(UIView *picked) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !picked) return;
        // 选择器刚 dismiss，等下一轮主循环再弹 ActionSheet，避免 presentation 冲突。
        dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf _presentQuickAddSheetForView:picked host:host];
        });
    };

    UINavigationController *navigationController =
        [[UINavigationController alloc] initWithRootViewController:picker];
    navigationController.modalPresentationStyle = UIModalPresentationFormSheet;
    [host presentViewController:navigationController animated:YES completion:nil];
}

// 深度优先收集子视图（含 hidden / 透明 / 不可交互的），最多 6 层、300 个，
// 跳过 FlexPatch 自己的覆盖视图。
- (void)_collectChildViewsOfView:(UIView *)view
                           depth:(NSInteger)depth
                            into:(NSMutableArray *)items {
    if (depth > 6 || items.count >= 300) return;
    for (UIView *subview in view.subviews) {
        NSString *cls = NSStringFromClass([subview class]);
        if ([cls hasPrefix:@"FLEX"] || [cls hasPrefix:@"FLEXing"] || [cls hasPrefix:@"FlexPatch"]) {
            continue;
        }
        FLEXingChildViewItem *item = [FLEXingChildViewItem new];
        item.view = subview;
        item.depth = depth;
        [items addObject:item];
        [self _collectChildViewsOfView:subview depth:depth + 1 into:items];
    }
}

- (void)_commitQuickRule:(FLEXingRule *)rule sourceView:(UIView *)view host:(UIViewController *)host {
    if (!rule) return;
    rule.enabled = YES;

    if (rule.name.length == 0) {
        NSString *actionName = @"隐藏";
        switch (rule.action) {
            case FLEXingRuleActionAlphaZero: actionName = @"透明"; break;
            case FLEXingRuleActionDisableInteraction: actionName = @"禁用交互"; break;
            case FLEXingRuleActionRemoveFromSuperview: actionName = @"移除"; break;
            default: break;
        }
        rule.name = [NSString stringWithFormat:@"%@ %@", actionName, rule.className ?: @""];
    }

    // 精确作用域的规则在名字里标注，列表里能和「全部同类」区分开。
    if (rule.layer == FLEXingRuleLayerL2 && rule.preciseTargeting &&
        ![rule.name containsString:@"仅此处"]) {
        rule.name = [rule.name stringByAppendingString:@"（仅此处）"];
    }

    // 同目标（bundle + 去重键）已存在时复用 UUID，避免重复规则。
    for (FLEXingRule *existing in [[FLEXingRuleStore sharedStore] localRulesForBundle:rule.bundleIdentifier]) {
        if ([[existing deduplicationKey] isEqualToString:[rule deduplicationKey]]) {
            rule.ruleUUID = existing.ruleUUID;
            break;
        }
    }

    NSError *error = nil;
    if (![[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&error]) {
        [self _showAlert:(error.localizedDescription ?: @"规则保存失败") host:host];
        return;
    }

    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
    if (view) {
        [[FLEXingViewEngine sharedEngine] applyDeferredRulesToView:view];
    }

    [self _showAlert:[NSString stringWithFormat:@"已添加：%@\n其它同类视图会在重新出现时生效。", rule.name ?: @"规则"]
                host:host];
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

- (void)_showAlert:(NSString *)msg host:(UIViewController *)host {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"FlexPatch" message:msg
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [host presentViewController:alert animated:YES completion:nil];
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

    // 同级同类索引（仅诊断/展示，匹配时不用它，避免列表复用导致错位）
    NSInteger sameClassIndex = 0;
    if (view.superview) {
        NSString *viewClass = NSStringFromClass([view class]);
        for (UIView *sibling in view.superview.subviews) {
            if (sibling == view) break;
            if ([NSStringFromClass([sibling class]) isEqualToString:viewClass]) sameClassIndex++;
        }
    }
    rule.sameClassIndex = sameClassIndex;

    // 选中元素生成的规则默认只作用于这个位置：className 单独匹配会命中外层
    // 同类视图，把整层 UI 一起隐藏掉。
    rule.preciseTargeting = YES;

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
    // 值类型跟随方法真实签名，而不是一律 void：用户改成「覆盖返回值」时
    // 直接得到 BOOL/整数等正确的输入形式与默认值。
    rule.valueType     = FLEXingRuleValueTypeForTypeEncoding(typeEncoding);
    rule.value         = FLEXingRuleDefaultValueForValueType(rule.valueType);
    rule.name          = [NSString stringWithFormat:@"%@ %@", isClassMethod ? @"+" : @"-", selector];

    // 阶段1：自动检查签名是否支持
    NSString *unsupported = [FLEXingUnitEngine unsupportedReasonForTypeEncoding:typeEncoding];
    if (unsupported) {
        rule.installStatus = [NSString stringWithFormat:@"⚠ %@", unsupported];
    }
    // abiValidated 默认 YES：typeEncoding 来自运行时 method_getTypeEncoding，签名可靠。
    // 与 Manager 快速新建页一致，避免新建规则因未验证而不生效。
    rule.abiValidated = YES;
    return rule;
}

// ─── FlexPatch 批量添加：从 FLEX 元素详情页选中的条目生成规则草稿列表 ─────────

+ (void)batchAddRuleDrafts:(NSArray<NSDictionary *> *)drafts
        fromViewController:(UIViewController *)host {
    if (drafts.count == 0 || !host) return;

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    FLEXingRuleBridge *bridge = [FLEXingRuleBridge sharedBridge];

    NSMutableArray<FLEXingRule *> *rules = [NSMutableArray array];
    for (NSDictionary *draft in drafts) {
        NSUInteger kind = [draft[@"kind"] unsignedIntegerValue];
        NSString *className = draft[@"className"] ?: @"";
        NSString *name = draft[@"name"] ?: @"";
        if (className.length == 0 || name.length == 0) continue;

        FLEXingRule *rule = nil;
        // FLEXMetadataKindMethods = 4, FLEXMetadataKindClassMethods = 5
        if (kind == 4 || kind == 5) {
            // L1 方法 Hook：name 是方法描述，尝试从中解析出实际 selector
            // FLEXMethod.description 格式通常是 "-methodName:" 或 "+methodName:"
            NSString *sel = name;
            BOOL isClass = kind == 5;
            if ([sel hasPrefix:@"-"] || [sel hasPrefix:@"+"]) {
                isClass = [sel hasPrefix:@"+"];
                sel = [sel substringFromIndex:1];
                // 去除开头空格
                while ([sel hasPrefix:@" "]) sel = [sel substringFromIndex:1];
            }
            rule = [bridge draftL1RuleFromClass:className
                                       selector:sel
                                  isClassMethod:isClass
                                   typeEncoding:draft[@"typeEncoding"] ?: @""
                                       bundleID:bundleID];
        } else {
            // L2 属性/Ivar/Shortcuts：生成元素规则，默认 hidden
            rule = [FLEXingRule newLocalRuleForBundle:bundleID];
            rule.layer     = FLEXingRuleLayerL2;
            rule.className = className;
            rule.selector  = name;
            rule.action    = FLEXingRuleActionHidden;
            rule.name      = [NSString stringWithFormat:@"隐藏 %@.%@", className, name];
        }
        if (rule) [rules addObject:rule];
    }

    if (rules.count == 0) return;

    // 推入 FLEXingImportPreviewViewController（若存在），否则直接保存并提示
    Class previewClass = NSClassFromString(@"FLEXingImportPreviewViewController");
    SEL initSel = NSSelectorFromString(@"initWithRules:sourceName:skippedCount:");
    if (previewClass && [previewClass instancesRespondToSelector:initSel]) {
        id preview = ((id(*)(id,SEL,NSArray *,NSString *,NSUInteger))
            [[previewClass alloc] methodForSelector:initSel])(
                [previewClass alloc], initSel, rules, @"FLEX 元素批量选取", 0);
        [host.navigationController pushViewController:preview animated:YES];
        return;
    }

    // 兜底：直接保存并弹窗提示
    NSUInteger saved = 0;
    for (FLEXingRule *rule in rules) {
        if ([[FLEXingRuleStore sharedStore] saveLocalRule:rule error:nil]) saved++;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"已添加到规则"
                         message:[NSString stringWithFormat:@"成功添加 %lu 条规则，重启目标 App 后生效。", (unsigned long)saved]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [host presentViewController:alert animated:YES completion:nil];
}

@end
