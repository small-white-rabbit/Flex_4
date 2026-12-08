//
//  FLEXingRuleInstaller.m
//  FlexPatch
//

#import "FLEXingRuleInstaller.h"
#import <UIKit/UIKit.h>
#import "FLEXingRuleStore.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingViewEngine.h"
#import "FLEXingPlaceholderHealer.h"
#import "FLEXingPageSlotHealer.h"
#import "FLEXingFeedAdHider.h"
#import "FLEXingFeedAdDataFilter.h"
#import "FLEXingPullPosterGuard.h"
#import "FLEXingLaunchGuard.h"
#import "FLEXingLazyLoadController.h"
#import "FLEXingNetworkAdBlocker.h"
#import "FLEXingHitReporter.h"
#import "FLEXingGlobalAdScoutController.h"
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

// ─── 冷启动「备用跳过」有界观察器 ────────────────────────────────────────────
// 用户显式开启 AdSkipFallbackEnabled 后才启动。只在进程启动后的 10 秒内每 0.3 秒
// 做一次有界扫描，并按 AdSkip 1.3.1 的做法在 10 秒窗口内武装UILabel/UIButton/
// 可疑视图入窗事件钩子（窗口结束即解除），命中一次即永久停止；命中后由探索页
// 触发链走合成触摸 / 关闭方法 / WKWebView JS / Vision OCR / IOKit HID 系统级点击。
// 不做常驻轮询、不改视图层状态，误触与性能风险都锁在启动窗口里。
// watcher 启动时刻（单调时钟），文件级 static 供 33 个延迟 block 共用。
static NSTimeInterval gFLEXingLaunchSkipWatcherMark = 0;
static void FLEXingStartLaunchSkipWatcher(NSString *bundleID) {
    if (bundleID.length == 0) return;
    BOOL enabled = FLEXingIsAdSkipFallbackEnabledForBundle(bundleID);
    // 无论是否启动都落一条 trace：过去无从区分「开关没读到」与「扫描没跑」，
    // 现在诊断页能直接看到这两个 App 有没有被判定为开启。
    FLEXingTraceLaunch(enabled ? @"adskip.config.enabled" : @"adskip.config.disabled",
        [NSString stringWithFormat:@"%@ processElapsed=%.2f", bundleID,
         FLEXingProcessElapsedSinceLaunch()]);
    if (!enabled) return;

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 33 次 dispatch_after 从 watcher 启动时刻起排程 0.3~9.9 秒，这里再记一次
        // 单调时钟基准做兜底门禁：主线程卡顿导致任务延后时自动停，但不再依赖进程加载时机。
        gFLEXingLaunchSkipWatcherMark = FLEXingProcessElapsedSinceLaunch();
        // 除定时扫描外，同时武装 AdSkip 式事件钩子：UILabel/UIButton 文字一设置、
        // 可疑视图一入窗就即时拦截，补上 0.3 秒扫描抓不到的短命跳过按钮。
        FLEXingScoutArmLaunchSkipHooks();
        FLEXingTraceLaunch(@"adskip.watcher.start",
            [NSString stringWithFormat:@"%@ processElapsed=%.2f", bundleID,
             gFLEXingLaunchSkipWatcherMark]);
        // 位置记忆抢跑比首个 0.3 秒轮次更早试一次：部分 App 的开屏广告窗口在
        // 0.15 秒左右就挂出来了。没有广告上下文时函数直接返回，不消耗 2 次上限。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (FLEXingScoutLaunchSkipDidFire()) return;
            FLEXingScoutTryLearnedSkipTap();
        });
        for (NSInteger pass = 1; pass <= 33; pass++) {
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(pass * 0.3 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                if (pass == 33) {
                    // 窗口最后一轮：先复核 pending（广告常在窗口末端才撤掉），
                    // 否则最后一次触发永远等不到确认，坐标也就不会落盘。
                    FLEXingScoutFlushLaunchSkipPending();
                    FLEXingScoutDisarmLaunchSkipHooks();
                }
                if (FLEXingScoutLaunchSkipDidFire()) {
                    // 提前确认成功会让第 33 轮的 Disarm 永远不执行；这里补一次，
                    // 保证 5 个 UIKit 高频 hook 的 IMP 在窗口结束前被还原。
                    FLEXingScoutDisarmLaunchSkipHooks();
                    return;
                }
                // 用 watcher 启动时的单调时钟基准。此前误用 systemUptime（设备开机
                // 时长），开机超过 10 秒后恒 >10，导致 33 次扫描全部在扫描前 return、
                // 功能完全空转——这是连续五轮「没用」的真正根因。
                if (FLEXingProcessElapsedSinceLaunch() - gFLEXingLaunchSkipWatcherMark > 10.5) {
                    FLEXingScoutFlushLaunchSkipPending();
                    FLEXingScoutDisarmLaunchSkipHooks();
                    return;
                }
                // 位置记忆抢跑：已学过跳过坐标的 App，在广告刚出现时先按记忆点一次。
                // 只作加速、不停止 watcher；打偏时下一轮 validate 返回 NO 后识别继续兜底，
                // 识别确认成功会自动校准坐标。函数内自带 3 秒窗口 + 2 次上限 + 误触校验。
                BOOL learnedFired = FLEXingScoutTryLearnedSkipTap();
                // TrySkip 返回 YES 只代表「pending 已确认成功 / 换满通道可收尾」；
                // 本轮刚发起的触发返回 NO，由下一轮开头的 FLEXingScoutValidatePendingSkip
                // 复核广告是否真的消失，不再「打偏一次即永久停」。
                // 抢跑已登记 pending 时本轮不再叠加识别，避免同一帧重复点击。
                if (!learnedFired && FLEXingScoutTrySkipVisibleLaunchAd()) {
                    FLEXingScoutMarkLaunchSkipFired();
                    FLEXingScoutDisarmLaunchSkipHooks();
                    FLEXingTraceLaunch(@"adskip.watcher.stop", bundleID);
                }
            });
        }
    });
}

// ─── FLEXingRuleInstaller ─────────────────────────────────────────────────────

@interface FLEXingRuleInstaller ()
@property (nonatomic) BOOL installed;
@property (nonatomic, copy, nullable) NSString *currentBundleID;
// 批次 2 新增：installPhase=onViewAppear 的规则在"顶层窗口尚未出现"前排队，
// 等 UIWindowDidBecomeVisibleNotification 触发后再统一补装。
@property (nonatomic, strong) NSMutableArray<FLEXingRule *> *onViewAppearQueue;
@property (nonatomic) BOOL hasSeenFirstWindowVisible;
/// 防止重复注册 UIWindowDidBecomeVisibleNotification（原实现引用了未声明属性）。
@property (nonatomic) BOOL windowVisibleObserverRegistered;
/// 热重载去抖：每次请求自增，串行队列执行前比对，只有最新一次真正执行。
@property (nonatomic) NSUInteger reloadGeneration;
- (void)_applyNetworkAdBlockRules:(NSArray<FLEXingRule *> *)rules;
- (void)_performReloadRules;
- (void)_registerWindowVisibleListenerIfNeeded;
- (void)_flushOnViewAppearQueue;
- (void)_flushOnViewAppearQueueIfWindowAlreadyVisible;
- (void)_windowDidBecomeVisible:(NSNotification *)note;
- (void)_disableLaunchOnlyRulesForBundle:(NSString *)bundleID fromRules:(NSArray<FLEXingRule *> *)rules;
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
    dispatch_once(&t, ^{
        inst = [FLEXingRuleInstaller new];
        inst.onViewAppearQueue = [NSMutableArray array];
    });
    return inst;
}

// ─── 构造期安装（§5.1 时序） ──────────────────────────────────────────────────

- (void)installForCurrentBundle {
    if (self.installed) return;
    self.installed = YES;

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    self.currentBundleID = bundleID;
    FLEXingTraceLaunch(@"install.begin", bundleID);

    // 冷启动备用跳过：真正与规则安装解耦。必须放在 PatchesEnabled 门禁之前，
    // 否则用户只为某 App 打开「备用跳过」而关掉规则时，watcher 永远不会被启动。
    // 内部 dispatch_once，ctor 里两个调用点重复触发也不会重复武装。
    FLEXingStartLaunchSkipWatcher(bundleID);

    // ── 序 1：补丁开关判断（与 FLEX UI 启用状态无关）─────────────────────────
    // 取消勾选「启用 FLEX」只关闭调试面板，该 App 的规则仍要安装生效。
    if (!FLEXingIsPatchesEnabled(bundleID)) {
        NSLog(@"[FlexPatch] %@ 未启用补丁规则，跳过规则安装（FLEX UI 不受影响）", bundleID);
        // 清掉上一次运行遗留的命中统计，避免管理 App 显示过期数据。
        [FLEXingHitReporter stop];
        // 运行中打开「去广告 / Hook 规则」开关后仍能热重载。
        [[FLEXingFeedAdHider sharedHider] stop];
        [[FLEXingFeedAdDataFilter sharedFilter] stop];
        [[FLEXingPageSlotHealer sharedHealer] stop];
        [self _registerDarwinListener];
        return;
    }

    // 列表占位自愈（F6）：只有在「去广告规则开着」之后才启动。
    // 规则负责把广告藏起来，自愈负责把藏起来之后那块空白在尺寸层收掉
    // （table 自适应行高走 contentView，collection/IGListKit 走 self-sizing，
    // 两者尺寸来源不同，所以不能只靠 F5 压 contentView）。
    // 刻意放在 PatchesEnabled 门禁之后：没有规则时「整行空白」多半是 App 自己的
    // 空状态占位，不该由自愈去猜测和收掉。内部自带开关与幂等保护。
    [[FLEXingPlaceholderHealer sharedHealer] startForBundle:bundleID];

    // 整页广告页跳过（1.7.26）：F6 只能收「一行」的高度；UC 小说这类把广告
    // 做成翻页器里独占一「页」的结构，页槽位由 pageDataSource 决定，
    // 视图层 hidden / 归零 / F6 都改变不了页数，去掉广告必然整页空白。
    // 这里在页数据链上把整页广告 VC 沿原链跳过去，不改 contentOffset。
    // 与 F6 同一门禁（去广告规则开着才启用），内部另有 App / 全局开关。
    [[FLEXingPageSlotHealer sharedHealer] startForBundle:bundleID];

    // 信息流广告兜底隐藏：把「cell 内的广告视图」直接 hidden，行高回收交给 F6
    // （隐藏后整行不可见 → 尺寸层归零 → 内容回来自动还原）。与规则解耦：
    // 规则锚点只覆盖采样到的那一种广告样式类，这里按「广告类族」整族覆盖，
    // 解决「同一广告位换素材后偶尔又冒出来」的问题。
    [[FLEXingFeedAdHider sharedHider] startForBundle:bundleID];

    // 数据层过滤：直接把「列表数据出口」返回数组里的广告条目剔掉，列表根本不会
    // 为它建行 —— 不给 F6 留收行高的活，也不会有隐藏后又复用的时序问题。
    // 与视图层互补：视图层管不带广告语义、或数据层没覆盖到的样式。
    [[FLEXingFeedAdDataFilter sharedFilter] startForBundle:bundleID];

    // 下拉海报广告拦截：虎扑推荐页下拉越过阈值会弹全屏海报广告（HCPullPosterADV2ViewController），
    // 广告自带「摇一摇」跳转，摇一下就跳去别的 App。刷新本身要保留，广告要拦掉。
    // 与 F6 同一处启动：都在 PatchesEnabled 门禁之后，关掉补丁就不拦。
    [[FLEXingPullPosterGuard sharedGuard] startForBundle:bundleID];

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
    FLEXingTraceLaunch(@"install.rules.loaded",
        [NSString stringWithFormat:@"count=%lu", (unsigned long)snapshot.rules.count]);

    // ── 序 3+4：按 HookEngine 策略过滤并分拣规则 ─────────────────────────────
    FLEXingHookEngine engine = FLEXingGetHookEngine(bundleID);
    NSLog(@"[FlexPatch] HookEngine 策略：%@", FLEXingHookEngineName(engine));

    NSMutableArray<FLEXingRule *> *l1Rules   = [NSMutableArray array];
    NSMutableArray<FLEXingRule *> *l2l3Rules = [NSMutableArray array];
    NSMutableArray<FLEXingRule *> *adHostRules = [NSMutableArray array];
    // 批次 2 新增：installPhase=onViewAppear 且顶层窗口尚未出现过的规则排队，
    // 不在 constructor 期装；进程刚启动时 hasSeenFirstWindowVisible 必为 NO。
    NSMutableArray<FLEXingRule *> *onViewAppearRules = [NSMutableArray array];

    for (FLEXingRule *r in snapshot.rules) {
        // 域名拦截与网页 DOM CSS 隐藏都不针对具体类/方法，
        // 且两者互不触发，统一交给 NetworkAdBlocker 分别开开关。
        if (r.action == FLEXingRuleActionBlockAdHosts ||
            r.action == FLEXingRuleActionHideWebAd) {
            [adHostRules addObject:r];
            continue;
        }
        if ([r.installPhase isEqualToString:FLEXingRuleInstallPhaseOnViewAppear] &&
            !self.hasSeenFirstWindowVisible) {
            [onViewAppearRules addObject:r];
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

    FLEXingTraceLaunch(@"install.l1.begin",
        [NSString stringWithFormat:@"count=%lu", (unsigned long)l1Rules.count]);
    NSDictionary *l1Results = [[FLEXingUnitEngine sharedEngine] installRules:l1Rules];
    FLEXingTraceLaunch(@"install.l1.done", @"ok");
    FLEXingTraceLaunch(@"install.network.begin",
        [NSString stringWithFormat:@"count=%lu", (unsigned long)adHostRules.count]);
    [self _applyNetworkAdBlockRules:adHostRules];
    FLEXingTraceLaunch(@"install.network.done", @"ok");
    [FLEXingHitReporter startForBundle:bundleID];
    NSInteger l1Success = 0, l1Failed = 0;
    for (NSNumber *res in l1Results.allValues) {
        if (res.integerValue == FLEXingUnitInstallResultSuccess) l1Success++;
        else l1Failed++;
    }
    NSLog(@"[FlexPatch] L1 安装完成：%ld 成功，%ld 失败/待重扫", (long)l1Success, (long)l1Failed);

    if (onViewAppearRules.count > 0) {
        @synchronized (self) {
            [self.onViewAppearQueue addObjectsFromArray:onViewAppearRules];
        }
        [self _registerWindowVisibleListenerIfNeeded];
        NSLog(@"[FlexPatch] %lu 条 onViewAppear 规则已排队，等待顶层窗口出现",
              (unsigned long)onViewAppearRules.count);
    }

    // ── 序 5+6：L2/L3 注册（视图出现时触发，不阻塞构造期） ──────────────────
    FLEXingTraceLaunch(@"install.view.begin",
        [NSString stringWithFormat:@"count=%lu", (unsigned long)l2l3Rules.count]);
    FLEXingViewEngine *viewEngine = [FLEXingViewEngine sharedEngine];
    for (FLEXingRule *r in l2l3Rules) {
        [viewEngine registerDeferredRule:r];
    }
    FLEXingTraceLaunch(@"install.view.done", @"ok");
    NSLog(@"[FlexPatch] L2/L3 已注册 %lu 条延迟规则", (unsigned long)l2l3Rules.count);

    // ── 注册 Darwin 通知（热重载） ──────────────────────────────────────────────
    [self _registerDarwinListener];

    // ── 注册 dyld image 通知（类延迟加载重扫） ──────────────────────────────────
    [self _registerDyldListener];

    // ── 启动 FLEX UI 延迟加载（由 ExplorerEnabled 和 ExplorerLoadTrigger 控制）──
    [[FLEXingLazyLoadController sharedController] startForBundle:bundleID];

    // ── 稳定点：2 秒后标记（此时大部分 SDK 已初始化） ────────────────────────────
    FLEXingTraceLaunch(@"install.done", @"constructor install finished");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [guard markStableForBundle:bundleID];
        [self _disableLaunchOnlyRulesForBundle:bundleID fromRules:snapshot.rules];
        NSLog(@"[FlexPatch] 稳定点已标记：%@", bundleID);
        FLEXingTraceLaunch(@"install.stable", bundleID);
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
        [[FLEXingFeedAdHider sharedHider] stop];
        [[FLEXingFeedAdDataFilter sharedFilter] stop];
        [[FLEXingPageSlotHealer sharedHealer] stop];
        [FLEXingHitReporter stop];
        // 补丁开关关闭后，排队的 onViewAppear 规则也不能在后续窗口出现时被补装。
        @synchronized (self) {
            [self.onViewAppearQueue removeAllObjects];
        }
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
    NSMutableArray<FLEXingRule *> *onViewAppearRules = [NSMutableArray array];

    for (FLEXingRule *r in snapshot.rules) {
        // 域名拦截与网页 DOM CSS 隐藏都不针对具体类/方法，
        // 且两者互不触发，统一交给 NetworkAdBlocker 分别开开关。
        if (r.action == FLEXingRuleActionBlockAdHosts ||
            r.action == FLEXingRuleActionHideWebAd) {
            [adHostRules addObject:r];
            continue;
        }
        // 热重载时同样要遵守 installPhase=onViewAppear：顶层窗口尚未出现就排队，
        // 否则运行中新增的这类规则会被立即安装，违背“等窗口出现后再装”的语义。
        if ([r.installPhase isEqualToString:FLEXingRuleInstallPhaseOnViewAppear] &&
            !self.hasSeenFirstWindowVisible) {
            [onViewAppearRules addObject:r];
            continue;
        }
        // 批次 2 新增：scope=launchOnly 的规则一旦过了稳定点就不该再生效——
        // 冷启动路径靠 installForCurrentBundle 2 秒后的清理定时器；这里补上
        // 热重载路径：用户在稳定点之后新增/恢复的 launchOnly 规则，直接不安装，
        // 不需要先装再等下一次清理。
        if ([r.scope isEqualToString:FLEXingRuleScopeLaunchOnly] &&
            [[FLEXingLaunchGuard sharedGuard] isStableForBundle:bundleID]) {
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
    [[FLEXingFeedAdHider sharedHider] startForBundle:bundleID];
    [[FLEXingFeedAdDataFilter sharedFilter] startForBundle:bundleID];
    // 规则热重载时把整页广告页跳过一并恢复（内部幂等，已装钩子只补扫一次）。
    [[FLEXingPageSlotHealer sharedHealer] startForBundle:bundleID];
    [self _applyNetworkAdBlockRules:adHostRules];
    [FLEXingHitReporter startForBundle:bundleID];

    FLEXingViewEngine *viewEngine = [FLEXingViewEngine sharedEngine];
    [viewEngine unregisterAllDeferredRules];
    [viewEngine uninstallAllPersistentRules];
    for (FLEXingRule *r in l2l3Rules) {
        [viewEngine registerDeferredRule:r];
    }

    // 队列以最新快照为准：被删除/禁用的 onViewAppear 规则不能继续留在队列里。
    @synchronized (self) {
        [self.onViewAppearQueue removeAllObjects];
        [self.onViewAppearQueue addObjectsFromArray:onViewAppearRules];
    }
    if (onViewAppearRules.count > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _registerWindowVisibleListenerIfNeeded];
        });
        NSLog(@"[FlexPatch] 热重载：%lu 条 onViewAppear 规则已排队",
              (unsigned long)onViewAppearRules.count);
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
    // 只卸运行态，不清用户配置：下次 reloadRules 会按 plist 恢复。
    [FLEXingNetworkAdBlocker setCustomBlockedHosts:@[] enabled:NO];
    [FLEXingNetworkAdBlocker setWebAdSelectors:@[]];
    [[FLEXingFeedAdHider sharedHider] stop];
    [[FLEXingFeedAdDataFilter sharedFilter] stop];
    [[FLEXingPageSlotHealer sharedHealer] stop];
    [FLEXingHitReporter stop];
    NSLog(@"[FlexPatch] 已卸载全部规则");
}

// ─── 网页广告隐藏（WKWebView DOM CSS）──────────────────────────────────────────

- (void)_applyNetworkAdBlockRules:(NSArray<FLEXingRule *> *)rules {
    // 域名拦截（BlockAdHosts / 自定义名单）已下线：只收集 HideWebAd 的 CSS 选择器，
    // 并强制关闭网络层拦截，避免删除设置页后旧名单仍在后台生效。
    NSMutableArray<NSString *> *selectors = [NSMutableArray array];

    for (FLEXingRule *rule in rules) {
        if (!rule.enabled) continue;
        if (rule.action != FLEXingRuleActionHideWebAd) continue;
        if (rule.adFilterKeys.length == 0) continue;
        NSArray<NSString *> *parts = [rule.adFilterKeys componentsSeparatedByString:@","];
        for (NSString *part in parts) {
            NSString *item = [part stringByTrimmingCharactersInSet:
                              [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (item.length == 0) continue;
            [selectors addObject:item];
        }
    }

    FLEXingTraceLaunch(@"install.network.selectors",
        [NSString stringWithFormat:@"selectors=%lu", (unsigned long)selectors.count]);
    [FLEXingNetworkAdBlocker setWebAdSelectors:selectors];
    // 网络层域名拦截彻底关闭，恢复 App 原始网络行为。
    [FLEXingNetworkAdBlocker setEnabled:NO hostKeywords:nil];
    [FLEXingNetworkAdBlocker setCustomBlockedHosts:@[] enabled:NO];
    FLEXingTraceLaunch(@"install.network.flags.done", @"ok");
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

// ─── 批次 2：installPhase=onViewAppear 补装队列 ───────────────────────────
// UIWindowDidBecomeVisibleNotification 是 UIKit 的公开通知（UIWindow.h），
// 不需要新增任何 Hook，刻意不碰 Tweak.xm，与批次 1 的约束保持一致。

- (void)_registerWindowVisibleListenerIfNeeded {
    if (self.windowVisibleObserverRegistered) return;
    self.windowVisibleObserverRegistered = YES;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_windowDidBecomeVisible:)
                                                 name:UIWindowDidBecomeVisibleNotification
                                               object:nil];
    // 热重载/晚安装场景：进程启动时可能没有任何 onViewAppear 规则，监听器没注册过，
    // 而窗口早已显示、不会再发 UIWindowDidBecomeVisibleNotification。此时必须
    // 直接补装，否则新加的 onViewAppear 规则永远不生效。
    if ([NSThread isMainThread]) {
        [self _flushOnViewAppearQueueIfWindowAlreadyVisible];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _flushOnViewAppearQueueIfWindowAlreadyVisible];
        });
    }
}

- (void)_flushOnViewAppearQueueIfWindowAlreadyVisible {
    BOOL hasVisibleWindow = NO;
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        if (!window.hidden && window.alpha > 0.01) {
            hasVisibleWindow = YES;
            break;
        }
    }
    if (!hasVisibleWindow) return;
    self.hasSeenFirstWindowVisible = YES;
    [self _flushOnViewAppearQueue];
}

- (void)_windowDidBecomeVisible:(NSNotification *)note {
    self.hasSeenFirstWindowVisible = YES;
    [self _flushOnViewAppearQueue];
}

- (void)_flushOnViewAppearQueue {
    if (self.currentBundleID && !FLEXingIsPatchesEnabled(self.currentBundleID)) {
        @synchronized (self) {
            [self.onViewAppearQueue removeAllObjects];
        }
        return;
    }
    NSArray<FLEXingRule *> *pending;
    @synchronized (self) {
        pending = [self.onViewAppearQueue copy];
        [self.onViewAppearQueue removeAllObjects];
        // scope=launchOnly 且已经过稳定点的规则不应在窗口出现后补装。
        NSMutableArray<FLEXingRule *> *filtered = [NSMutableArray arrayWithCapacity:pending.count];
        BOOL stable = [[FLEXingLaunchGuard sharedGuard]
                       isStableForBundle:self.currentBundleID ?: @""];
        for (FLEXingRule *r in pending) {
            if (stable && [r.scope isEqualToString:FLEXingRuleScopeLaunchOnly]) continue;
            [filtered addObject:r];
        }
        pending = filtered;
    }
    if (pending.count == 0) return;

    NSMutableArray<FLEXingRule *> *l1 = [NSMutableArray array];
    NSMutableArray<FLEXingRule *> *l2l3 = [NSMutableArray array];
    for (FLEXingRule *r in pending) {
        if (r.layer == FLEXingRuleLayerL1) [l1 addObject:r];
        else [l2l3 addObject:r];
    }

    [[FLEXingUnitEngine sharedEngine] installRules:l1];
    FLEXingViewEngine *viewEngine = [FLEXingViewEngine sharedEngine];
    for (FLEXingRule *r in l2l3) {
        [viewEngine registerDeferredRule:r];
    }
    [self applyRulesToVisibleViewTree];
    NSLog(@"[FlexPatch] 顶层窗口已出现，补装 %lu 条 onViewAppear 规则", (unsigned long)pending.count);
}

// ─── 批次 2：scope=launchOnly 稳定点清理（冷启动路径） ────────────────────
// 只处理构造期已知的 snapshot.rules；L2/L3 已经应用到具体视图上的改动本身
// 不会被撤销（撤销需要持有该视图引用并调用 revertRule:forView:，这里没有
// 这个上下文）——已知限制，记录在批次进度文档里，留给后续接通 revertRule: UI
// 入口时一并处理。

- (void)_disableLaunchOnlyRulesForBundle:(NSString *)bundleID fromRules:(NSArray<FLEXingRule *> *)rules {
    NSUInteger disabledCount = 0;
    for (FLEXingRule *r in rules) {
        if (![r.scope isEqualToString:FLEXingRuleScopeLaunchOnly]) continue;
        if (r.layer == FLEXingRuleLayerL1) {
            BOOL needsReboot = NO;
            if ([[FLEXingUnitEngine sharedEngine] uninstallRule:r needsReboot:&needsReboot]) {
                disabledCount++;
            }
        } else {
            [[FLEXingViewEngine sharedEngine] unregisterDeferredRule:r];
            disabledCount++;
        }
    }
    if (disabledCount > 0) {
        NSLog(@"[FlexPatch] 稳定点已到达，已停用 %lu 条 launchOnly 规则（%@；"
              @"已应用到具体视图的 L2/L3 改动本身不会被撤销，见已知限制）",
              (unsigned long)disabledCount, bundleID);
    }

    // 排队中的 launchOnly 规则（onViewAppear 且窗口尚未出现）也要一并移除，
    // 否则窗口稍后出现时会被补装，绕过稳定点清理。
    @synchronized (self) {
        [self.onViewAppearQueue filterUsingPredicate:[NSPredicate predicateWithBlock:
            ^BOOL(id evaluatedObject, NSDictionary<NSString *, id> *bindings) {
                FLEXingRule *rule = (FLEXingRule *)evaluatedObject;
                return ![rule.scope isEqualToString:FLEXingRuleScopeLaunchOnly];
            }]];
    }
}

@end
