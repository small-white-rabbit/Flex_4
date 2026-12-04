//
//  FLEXingRuleInstaller.m
//  FlexPatch
//

#import "FLEXingRuleInstaller.h"
#import <UIKit/UIKit.h>
#import "FLEXingRuleStore.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingViewEngine.h"
#import "FLEXingLaunchGuard.h"
#import "FLEXingLazyLoadController.h"
#import "FLEXingNetworkAdBlocker.h"
#import "FLEXingHitReporter.h"
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingAppConfig.h"
#import <mach-o/dyld.h>

#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>

// ─── dyld image 通知（用于类延迟加载重扫） ────────────────────────────────────

static void _flexpatch_image_added(const struct mach_header *mh, intptr_t slide) {
    // 在后台队列触发重扫，不阻塞 dyld 回调
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [[FLEXingUnitEngine sharedEngine] rescanPendingRules];
    });
}

// ─── FLEXingRuleInstaller ─────────────────────────────────────────────────────

@interface FLEXingRuleInstaller ()
@property (nonatomic) BOOL installed;
@property (nonatomic, copy, nullable) NSString *currentBundleID;
/// 热重载去抖：每次请求自增，串行队列执行前比对，只有最新一次真正执行。
@property (nonatomic) NSUInteger reloadGeneration;
- (void)_applyNetworkAdBlockRules:(NSArray<FLEXingRule *> *)rules;
- (void)_performReloadRules;
@end

// 规则热重载专用串行队列：卸载/重装全部 hook 是重活，绝不能放在主线程。
static dispatch_queue_t FLEXingRuleReloadQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.roothide.flexpatch.rule-reload", DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(queue, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    });
    return queue;
}

@implementation FLEXingRuleInstaller

+ (instancetype)sharedInstaller {
    static FLEXingRuleInstaller *inst;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ inst = [FLEXingRuleInstaller new]; });
    return inst;
}

// ─── 构造期安装（§5.1 时序） ──────────────────────────────────────────────────

- (void)installForCurrentBundle {
    if (self.installed) return;
    self.installed = YES;

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    self.currentBundleID = bundleID;

    // ── 序 1：补丁开关判断（与 FLEX UI 启用状态无关）─────────────────────────
    // 取消勾选「启用 FLEX」只关闭调试面板，该 App 的规则仍要安装生效。
    if (!FLEXingIsPatchesEnabled(bundleID)) {
        NSLog(@"[FlexPatch] %@ 未启用补丁规则，跳过规则安装（FLEX UI 不受影响）", bundleID);
        // 清掉上一次运行遗留的命中统计，避免管理 App 显示过期数据。
        [FLEXingHitReporter stop];
        // 运行中打开「去广告 / Hook 规则」开关后仍能热重载。
        [self _registerDarwinListener];
        return;
    }

    // ── 启动守卫检查 ───────────────────────────────────────────────────────────
    FLEXingLaunchGuard *guard = [FLEXingLaunchGuard sharedGuard];
    FLEXingLaunchGuardState guardState = [guard checkStateForBundle:bundleID];

    if (guardState == FLEXingLaunchGuardStateSafeMode) {
        NSLog(@"[FlexPatch] 安全模式：已暂停 %@ 的全部规则（可在 FlexPatch 设置中恢复）", bundleID);
        return;
    }

    // ── 序 2：规则快照 ─────────────────────────────────────────────────────────
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    FLEXingRuleSnapshot *snapshot = [[FLEXingRuleStore sharedStore] mergedSnapshotForBundle:bundleID];

    if (snapshot.rules.count == 0) {
        NSLog(@"[FlexPatch] %@ 无可用规则", bundleID);
        // 仍要注册 Darwin 通知，方便运行中添加规则后热重载
        [self _registerDarwinListener];
        [self _registerDyldListener];
        // 无规则时仍需启动延迟加载（用户可能只需要 FLEX UI，不需要去广告规则）
        [[FLEXingLazyLoadController sharedController] startForBundle:bundleID];
        // 标记稳定（无规则不会崩溃）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [guard markStableForBundle:bundleID];
        });
        return;
    }

    NSLog(@"[FlexPatch] 开始为 %@ 安装 %lu 条规则", bundleID, (unsigned long)snapshot.rules.count);

    // ── 序 3+4：按 HookEngine 策略过滤并分拣规则 ─────────────────────────────
    FLEXingHookEngine engine = FLEXingGetHookEngine(bundleID);
    NSLog(@"[FlexPatch] HookEngine 策略：%@", FLEXingHookEngineName(engine));

    NSMutableArray<FLEXingRule *> *l1Rules   = [NSMutableArray array];
    NSMutableArray<FLEXingRule *> *l2l3Rules = [NSMutableArray array];
    NSMutableArray<FLEXingRule *> *adHostRules = [NSMutableArray array];

    for (FLEXingRule *r in snapshot.rules) {
        // 网络层域名拦截不针对具体类/方法，单独交给 NetworkAdBlocker。
        if (r.action == FLEXingRuleActionBlockAdHosts) {
            [adHostRules addObject:r];
            continue;
        }
        switch (engine) {
            case FLEXingHookEngineFlex3:
                // 方式一：仅 L1
                if (r.layer == FLEXingRuleLayerL1) [l1Rules addObject:r];
                break;
            case FLEXingHookEngineViewOnly:
                // 方式二：仅 L2/L3
                if (r.layer == FLEXingRuleLayerL2 || r.layer == FLEXingRuleLayerL3)
                    [l2l3Rules addObject:r];
                break;
            case FLEXingHookEngineAll:
            default:
                // 全部（默认）
                if (r.layer == FLEXingRuleLayerL1) [l1Rules addObject:r];
                else [l2l3Rules addObject:r];
                break;
        }
    }

    NSDictionary *l1Results = [[FLEXingUnitEngine sharedEngine] installRules:l1Rules];
    [self _applyNetworkAdBlockRules:adHostRules];
    [FLEXingHitReporter startForBundle:bundleID];
    NSInteger l1Success = 0, l1Failed = 0;
    for (NSNumber *res in l1Results.allValues) {
        if (res.integerValue == FLEXingUnitInstallResultSuccess) l1Success++;
        else l1Failed++;
    }
    NSLog(@"[FlexPatch] L1 安装完成：%ld 成功，%ld 失败/待重扫", (long)l1Success, (long)l1Failed);

    // ── 序 5+6：L2/L3 注册（视图出现时触发，不阻塞构造期） ─────────────────────
    FLEXingViewEngine *viewEngine = [FLEXingViewEngine sharedEngine];
    for (FLEXingRule *r in l2l3Rules) {
        [viewEngine registerDeferredRule:r];
    }
    NSLog(@"[FlexPatch] L2/L3 已注册 %lu 条延迟规则", (unsigned long)l2l3Rules.count);

    // ── 注册 Darwin 通知（热重载） ──────────────────────────────────────────────
    [self _registerDarwinListener];

    // ── 注册 dyld image 通知（类延迟加载重扫） ──────────────────────────────────
    [self _registerDyldListener];

    // ── 启动 FLEX UI 延迟加载（由 ExplorerEnabled 和 ExplorerLoadTrigger 控制）──
    [[FLEXingLazyLoadController sharedController] startForBundle:bundleID];

    // ── 稳定点：2 秒后标记（此时大部分 SDK 已初始化） ────────────────────────────
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [guard markStableForBundle:bundleID];
        NSLog(@"[FlexPatch] 稳定点已标记：%@", bundleID);
    });
}

// ─── 热重载 ───────────────────────────────────────────────────────────────────

- (void)reloadRules {
    if (!self.currentBundleID) return;

    // 保存一条规则会同时触发「容器镜像 + 共享文件」多次 Darwin 通知，
    // 若每次都同步卸载/重装全部 hook，主线程会被明显拖住（表现为弹窗前后卡死）。
    // 这里只登记一次请求，短时间内的重复通知自动合并，真正的重活在后台串行队列执行。
    NSUInteger generation;
    @synchronized (self) {
        generation = ++self.reloadGeneration;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   FLEXingRuleReloadQueue(), ^{
        @synchronized (self) {
            if (generation != self.reloadGeneration) return; // 有更新的请求，留给它执行
        }
        [self _performReloadRules];
    });
}

- (void)_performReloadRules {
    NSString *bundleID = self.currentBundleID;
    if (!bundleID) return;

    // 运行中关掉「去广告 / Hook 规则」时立即卸载，而不是等下次启动。
    if (!FLEXingIsPatchesEnabled(bundleID)) {
        [[FLEXingUnitEngine sharedEngine] uninstallAllRules];
        [[FLEXingViewEngine sharedEngine] unregisterAllDeferredRules];
        [[FLEXingViewEngine sharedEngine] uninstallAllPersistentRules];
        [FLEXingNetworkAdBlocker setEnabled:NO hostKeywords:nil];
        [FLEXingHitReporter stop];
        NSLog(@"[FlexPatch] %@ 补丁开关已关闭，已卸载全部规则", bundleID);
        return;
    }

    NSLog(@"[FlexPatch] 收到规则变更通知，热重载…");

    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    FLEXingRuleSnapshot *snapshot = [[FLEXingRuleStore sharedStore] mergedSnapshotForBundle:bundleID];

    // 卸载全部 L1，重新按 HookEngine 策略安装（与 installForCurrentBundle 保持一致）
    [[FLEXingUnitEngine sharedEngine] uninstallAllRules];

    FLEXingHookEngine engine = FLEXingGetHookEngine(bundleID);
    NSMutableArray<FLEXingRule *> *l1Rules   = [NSMutableArray array];
    NSMutableArray<FLEXingRule *> *l2l3Rules = [NSMutableArray array];
    NSMutableArray<FLEXingRule *> *adHostRules = [NSMutableArray array];

    for (FLEXingRule *r in snapshot.rules) {
        // 网络层域名拦截不针对具体类/方法，单独交给 NetworkAdBlocker。
        if (r.action == FLEXingRuleActionBlockAdHosts) {
            [adHostRules addObject:r];
            continue;
        }
        switch (engine) {
            case FLEXingHookEngineFlex3:
                if (r.layer == FLEXingRuleLayerL1) [l1Rules addObject:r];
                break;
            case FLEXingHookEngineViewOnly:
                if (r.layer == FLEXingRuleLayerL2 || r.layer == FLEXingRuleLayerL3)
                    [l2l3Rules addObject:r];
                break;
            case FLEXingHookEngineAll:
            default:
                if (r.layer == FLEXingRuleLayerL1) [l1Rules addObject:r];
                else [l2l3Rules addObject:r];
                break;
        }
    }

    [[FLEXingUnitEngine sharedEngine] installRules:l1Rules];
    [self _applyNetworkAdBlockRules:adHostRules];
    [FLEXingHitReporter startForBundle:bundleID];

    FLEXingViewEngine *viewEngine = [FLEXingViewEngine sharedEngine];
    [viewEngine unregisterAllDeferredRules];
    [viewEngine uninstallAllPersistentRules];
    for (FLEXingRule *r in l2l3Rules) {
        [viewEngine registerDeferredRule:r];
    }

    NSLog(@"[FlexPatch] 热重载完成：%lu L1 + %lu L2/L3（HookEngine=%@）",
          (unsigned long)l1Rules.count, (unsigned long)l2l3Rules.count,
          FLEXingHookEngineName(engine));

    // 已经显示在屏幕上的视图不会再触发 didMoveToSuperview，必须主动重扫一遍，
    // 否则新加的“隐藏/透明/禁用交互”规则要等视图重新出现才生效。
    [self applyRulesToVisibleViewTree];

    // 让 FLEX 菜单里的规则列表同步刷新：规则可能来自独立 App 的编辑或启停。
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:FLEXingRuleStoreDidReloadNotification object:nil];
    });
}

- (void)applyRulesToVisibleViewTree {
    dispatch_async(dispatch_get_main_queue(), ^{
        FLEXingViewEngine *viewEngine = [FLEXingViewEngine sharedEngine];
        if (!viewEngine.hasDeferredRules) {
            return;
        }
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            [self applyRulesInViewTree:window];
        }
    });
}

- (void)applyRulesInViewTree:(UIView *)view {
    if (!view) {
        return;
    }
    [[FLEXingViewEngine sharedEngine] applyDeferredRulesToView:view];
    for (UIView *subview in view.subviews) {
        [self applyRulesInViewTree:subview];
    }
}

// ─── 全部卸载 ─────────────────────────────────────────────────────────────────

- (void)uninstallAll {
    [[FLEXingUnitEngine sharedEngine] uninstallAllRules];
    [[FLEXingViewEngine sharedEngine] unregisterAllDeferredRules];
    [[FLEXingViewEngine sharedEngine] uninstallAllPersistentRules];
    [FLEXingNetworkAdBlocker setEnabled:NO hostKeywords:nil];
    [FLEXingHitReporter stop];
    NSLog(@"[FlexPatch] 已卸载全部规则");
}

// ─── 网络层广告域名拦截 ───────────────────────────────────────────────────────

- (void)_applyNetworkAdBlockRules:(NSArray<FLEXingRule *> *)rules {
    BOOL enabled = NO;
    NSMutableArray<NSString *> *keywords = [NSMutableArray array];

    for (FLEXingRule *rule in rules) {
        if (!rule.enabled) continue;
        enabled = YES;
        if (rule.adFilterKeys.length == 0) continue;
        for (NSString *part in [rule.adFilterKeys componentsSeparatedByString:@","]) {
            NSString *keyword = [part stringByTrimmingCharactersInSet:
                                 [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (keyword.length > 0) [keywords addObject:keyword];
        }
    }

    // 没有启用项时关闭拦截，恢复 App 原始网络行为。
    [FLEXingNetworkAdBlocker setEnabled:enabled
                           hostKeywords:keywords.count > 0 ? keywords : nil];
}

// ─── Darwin 通知注册 ──────────────────────────────────────────────────────────

- (void)_registerDarwinListener {
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self,
        _flexpatch_rules_changed,
        (__bridge CFStringRef)FLEXingRulesChangedNotification,
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );
    // 偏好设置变更（含「去广告 / Hook 规则」开关）也要重新评估：
    // 运行中打开开关就安装，关闭就卸载，不必等目标 App 重启。
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self,
        _flexpatch_rules_changed,
        (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );
}

static void _flexpatch_rules_changed(CFNotificationCenterRef center, void *observer,
                                     CFStringRef name, const void *object,
                                     CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [[FLEXingRuleInstaller sharedInstaller] reloadRules];
    });
}

// ─── dyld image 通知注册 ──────────────────────────────────────────────────────

- (void)_registerDyldListener {
    _dyld_register_func_for_add_image(_flexpatch_image_added);
}

@end
