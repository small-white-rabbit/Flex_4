//
//  FLEXingRuleInstaller.m
//  FlexPatch
//

#import "FLEXingRuleInstaller.h"
#import "FLEXingRuleStore.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingViewEngine.h"
#import "FLEXingLaunchGuard.h"
#import "FLEXingLazyLoadController.h"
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
@end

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

    // ── 序 1：白名单判断 ───────────────────────────────────────────────────────
    if (!FLEXingIsBundleEnabled(bundleID)) {
        NSLog(@"[FlexPatch] %@ 未在白名单中，跳过规则安装", bundleID);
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

    for (FLEXingRule *r in snapshot.rules) {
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
    NSString *bundleID = self.currentBundleID;
    if (!bundleID) return;

    NSLog(@"[FlexPatch] 收到规则变更通知，热重载…");

    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    FLEXingRuleSnapshot *snapshot = [[FLEXingRuleStore sharedStore] mergedSnapshotForBundle:bundleID];

    // 简单策略：卸载全部 L1，重新安装（增量优化留阶段2）
    [[FLEXingUnitEngine sharedEngine] uninstallAllRules];

    NSMutableArray<FLEXingRule *> *l1Rules = [NSMutableArray array];
    for (FLEXingRule *r in snapshot.rules) {
        if (r.layer == FLEXingRuleLayerL1) [l1Rules addObject:r];
    }
    [[FLEXingUnitEngine sharedEngine] installRules:l1Rules];
    NSLog(@"[FlexPatch] 热重载完成：%lu 条 L1 规则", (unsigned long)l1Rules.count);
}

// ─── 全部卸载 ─────────────────────────────────────────────────────────────────

- (void)uninstallAll {
    [[FLEXingUnitEngine sharedEngine] uninstallAllRules];
    NSLog(@"[FlexPatch] 已卸载全部规则");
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

// ─── 独立编译单元构造函数（不改 Tweak.xm） ───────────────────────────────────

__attribute__((constructor))
static void FLEXingPatchConstructor(void) {
    // 在 main() 之前执行，早于广告 SDK 初始化
    // 使用 dispatch_async 到主队列，确保 NSBundle.mainBundle 已就绪
    dispatch_async(dispatch_get_main_queue(), ^{
        [[FLEXingRuleInstaller sharedInstaller] installForCurrentBundle];
    });
}
