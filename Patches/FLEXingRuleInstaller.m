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
#import "FLEXingFeedAdHider.h"
#import "FLEXingFeedAdDataFilter.h"
#import "FLEXingPullPosterGuard.h"
#import "FLEXingLaunchGuard.h"
#import "FLEXingLazyLoadController.h"
#import "FLEXingNetworkAdBlocker.h"
#import "FLEXingHitReporter.h"
#import "FLEXingGlobalAdScoutController.h"
#import "FLEXingLaunchAdTerminator.h"
#import "FLEXingPageAdSlotTakeover.h"
#import "FLEXingAdConfigRewriter.h"
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingAppConfig.h"
#import <mach-o/dyld.h>

#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>

// ─── dyld image 通知（用于类延迟加载重扫） ────────────────────────────────────

static dispatch_queue_t FLEXingRuleReloadQueue(void);

static void _flexpatch_image_added(const struct mach_header *mh, intptr_t slide) {
    // 1.7.31（审查 F2-2）：注册 _dyld_register_func_for_add_image 的那一刻，dyld 会对
    // **已加载的每个 image** 立即同步回调一次（数百次），之后每加载一个 image 再回调一次。
    // 以前每次回调都往并发全局队列丢一个重扫，几百个重扫在启动瞬间并发跑、互相重建
    // pending 表。现在只做去抖：任意 0.3 秒窗口内的全部回调合并成一次重扫，落到热重载
    // 同一条串行队列上（与读盘阶段互斥，不会撞上热重载中间态）。
    static NSLock *scheduleLock = nil;
    static BOOL rescanScheduled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ scheduleLock = [NSLock new]; });

    [scheduleLock lock];
    BOOL schedule = !rescanScheduled;
    rescanScheduled = YES;
    [scheduleLock unlock];
    if (!schedule) return;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   FLEXingRuleReloadQueue(), ^{
        [scheduleLock lock];
        rescanScheduled = NO;
        [scheduleLock unlock];
        // 回调处于 dyld 内部锁内，绝不在回调线程上碰 ObjC 运行时；重扫只在有 pending 规则时才做事。
        [[FLEXingUnitEngine sharedEngine] rescanPendingRules];
    });
}

// ─── 冷启动「备用跳过」有界观察器 ────────────────────────────────────────────
// 用户显式开启 AdSkipFallbackEnabled 后才启动。只在进程启动后的 10 秒内每 0.3 秒
// 做一次有界扫描，并按受限事件观察方案在 10 秒窗口内武装UILabel/UIButton/
// 可疑视图入窗事件钩子（窗口结束即解除），命中一次即永久停止；命中后由探索页
// 触发链走合成触摸 / 关闭方法 / WKWebView JS / Vision OCR / IOKit HID 系统级点击。
// 不做常驻轮询、不改视图层状态，误触与性能风险都锁在启动窗口里。
// watcher 启动时刻（单调时钟），文件级 static 供 33 个延迟 block 共用。
static NSTimeInterval gFLEXingLaunchSkipWatcherMark = 0;
static void FLEXingStartLaunchSkipWatcher(NSString *bundleID) {
    if (bundleID.length == 0) return;
    // 备用跳过是独立的单 App 开关：只开它、关掉 FLEX 面板与去广告 / Hook 规则时
    // 也要工作（Tweak.xm 里为此专门保留了只走 installForCurrentBundle 的分支）。
    // 这里绝不能再叠加 FLEXingIsPatchesEnabled 门禁——首页总开关会写下
    // PatchesEnabled=NO，叠加后开关明明开着也会被直接拦死，表现就是「没任何效果」。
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
        // 除定时扫描外，同时武装 文字 / 入窗事件钩子：UILabel/UIButton 文字一设置、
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
        // 2.3.85：开屏常在启动后 0.2~0.8s 才挂出。记忆抢跑此前只挂在 0.12s 与 0.3s
        // 扫描网格上，窗口晚出现就会错过最近一拍、要等下一拍才点。这里在前 2 秒每
        // 0.06s 做一次「仅记忆抢跑」轻量脉冲（不扫描、不识别；无记忆或已有 pending
        // 时函数开头即返回），开屏一出现 60ms 内就能按记忆坐标点掉。
        for (NSInteger tick = 1; tick <= 31; tick++) {
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)((0.12 + tick * 0.06) * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                if (FLEXingScoutLaunchSkipDidFire()) return;
                FLEXingScoutTryLearnedSkipTap();
            });
        }
        // 2.3.81：基准 33 轮；10 秒后若已确认开屏仍在屏上（广告延迟出现 /
        // 倒计时很长 / 跳过按钮晚出），进入 1 秒一次的低频延长观察，硬上限 20 秒。
        // 2.3.82：启动耗时通常 <10 秒，首轮提前到 0.15s（比 0.3s 早一拍命中开屏），
        // 其余维持 0.3s 节奏；延长阶段仍为 1 秒一次低频。
        for (NSInteger pass = 1; pass <= 43; pass++) {
            double delay = (pass <= 33)
                ? (0.15 + (pass - 1) * 0.3)     // 0.15, 0.45, 0.75 ... 9.75s
                : (9.75 + (pass - 33) * 1.0);   // 10.75 ... 19.75s 低频延长
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                if (pass == 33) {
                    // 窗口基准轮：先复核 pending（广告常在窗口末端才撤掉），
                    // 否则最后一次触发永远等不到确认，坐标也就不会落盘。
                    FLEXingScoutFlushLaunchSkipPending();
                    if (!FLEXingScoutLaunchAdStillObservable()) {
                        FLEXingScoutDisarmLaunchSkipHooks();
                        FLEXingTraceLaunch(@"adskip.watcher.stop", bundleID);
                        return;
                    }
                    FLEXingTraceLaunch(@"adskip.watcher.extend",
                        [NSString stringWithFormat:@"%@ base=10.0 cap=20.0", bundleID]);
                    return;
                }
                if (FLEXingScoutLaunchSkipDidFire()) {
                    // 2.3.86：不再一成功就还原钩子。有些 App 同一次冷启动有多套开屏
                    // （先自家启动页 / 占位跳过，随后 SDK 开屏）；钩子保持武装直到
                    // 基准轮 / 硬上限统一 disarm，第二套开屏的「跳过」入窗时由
                    // TrySkipHookedViewNow 的 hook.rearm 分支严格校验后继续处理。
                    // 正常首页没有确认开屏容器，注入总闸会拒绝，不会乱点。
                    return;
                }
                // 用 watcher 启动时的单调时钟基准。此前误用 systemUptime（设备开机
                // 时长），开机超过 10 秒后恒 >10，导致 33 次扫描全部在扫描前 return、
                // 功能完全空转——这是连续五轮「没用」的真正根因。
                if (FLEXingProcessElapsedSinceLaunch() - gFLEXingLaunchSkipWatcherMark > 20.5) {
                    FLEXingScoutFlushLaunchSkipPending();
                    FLEXingScoutDisarmLaunchSkipHooks();
                    FLEXingTraceLaunch(@"adskip.watcher.stop", bundleID);
                    return;
                }
                if (pass > 33) {
                    // 延长观察期：广告已不在屏上（或只剩首页）就立即收尾，不再空转。
                    if (!FLEXingScoutLaunchAdStillObservable()) {
                        FLEXingScoutFlushLaunchSkipPending();
                        FLEXingScoutDisarmLaunchSkipHooks();
                        FLEXingTraceLaunch(@"adskip.watcher.stop", bundleID);
                        return;
                    }
                    if (FLEXingScoutTrySkipVisibleLaunchAd()) {
                        FLEXingScoutMarkLaunchSkipFired();
                        FLEXingScoutDisarmLaunchSkipHooks();
                        FLEXingTraceLaunch(@"adskip.watcher.stop", bundleID);
                        return;
                    }
                    // 硬上限最后一轮：先复核 pending 后必定收尾。
                    if (pass == 43) {
                        FLEXingScoutFlushLaunchSkipPending();
                        FLEXingScoutDisarmLaunchSkipHooks();
                        FLEXingTraceLaunch(@"adskip.watcher.stop", bundleID);
                    }
                    return;
                }
                // 位置记忆抢跑：已学过跳过坐标的 App，在广告刚出现时先按记忆点一次。
                // 只作加速、不停止 watcher；打偏时下一轮 validate 返回 NO 后识别继续兜底，
                // 识别确认成功会自动校准坐标。函数内自带 3 秒窗口 + 2 次上限 + 误触校验。
                BOOL learnedFired = FLEXingScoutTryLearnedSkipTap();
                // TrySkip 返回 YES 只代表「pending 已确认成功 / 换满通道可收尾」；
                // 本轮刚发起的触发返回 NO，由下一轮开头的 FLEXingScoutValidatePendingSkip
                // 复核广告是否真的消失，不再「打偏一次即永久停」。
                // 抢跑已登记 pending 时本轮不再叠加识别，避免同一帧重复点击；
                // 2.3.80：但必须单独复核 pending，否则抢跑这一击无人验证、
                // 坐标不落盘，下一次冷启动就没有记忆可用（表现为抢跑兜底失效）。
                if (learnedFired) FLEXingScoutValidateLaunchSkipPendingOnly();
                else if (FLEXingScoutTrySkipVisibleLaunchAd()) {
                    FLEXingScoutMarkLaunchSkipFired();
                    // 2.3.86：钩子保留到基准轮 / 硬上限，供多套开屏的后续一次重新武装。
                    FLEXingTraceLaunch(@"adskip.watcher.firstDone", bundleID);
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
- (void)_applyReloadedRulesOnMainWithBundleID:(NSString *)bundleID
                                       engine:(FLEXingHookEngine)engine
                                     l1Rules:(NSArray<FLEXingRule *> *)l1Rules
                                   l2l3Rules:(NSArray<FLEXingRule *> *)l2l3Rules
                                 adHostRules:(NSArray<FLEXingRule *> *)adHostRules
                             onViewAppearRules:(NSArray<FLEXingRule *> *)onViewAppearRules
                              totalRuleCount:(NSUInteger)totalRuleCount;
- (void)_teardownAllModulesOnMain;
- (void)_registerWindowVisibleListenerIfNeeded;
- (void)_flushOnViewAppearQueue;
- (void)_flushOnViewAppearQueueIfWindowAlreadyVisible;
- (void)_windowDidBecomeVisible:(NSNotification *)note;
- (void)_disableLaunchOnlyRulesForBundle:(NSString *)bundleID fromRules:(NSArray<FLEXingRule *> *)rules;
/// 启动期补装：重扫因「类延迟注册」而滞留的规则，并补扫已存在的视图树。
- (void)_rescanDelayedClassRules;
@end

// 规则热重载专用串行队列：读盘 / 合并快照 / 规则分拣是重活，放在这里；
// 真正「翻钩子」的阶段（卸载、重装、启停常驻模块）由 _applyReloadedRules 切回主线程
// 执行 —— 那些操作改的是主线程钩子每帧在读的映射表与 NSTimer，见 _teardownAllModules。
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

    // ── 序 1：总准入（1.7.28 显式授权）────────────────────────────────────
    // 这里必须用 FLEXingIsBundleAdmittedForPatches 而不是
    // FLEXingIsPatchesEnabled：后者对「从未在应用加载里登记过」的 App 默认 YES，
    // 会让所有注入进程都装 hook。未授权时只保留已武装的备用跳过 watcher，
    // 不装规则、不启后台扫描、不注册窗口监听；运行中授权后再靠热重载恢复。
    if (!FLEXingIsBundleAdmittedForPatches(bundleID)) {
        NSLog(@"[FlexPatch] %@ 未在「应用加载」里授权或已关闭规则，跳过全部规则安装", bundleID);
        // 2.3.61：只开「开屏处理（备用跳过）」、没开 FLEX / 补丁的 App 也会走到这里——
        // 上面的 watcher 已经武装，旧文案仍写「已跳过：未授权」会把实际在跑的备用跳过
        // 说成被跳过。这里单独判出来：注入成功，只是仅备用跳过、0 条规则。
        BOOL adskipOnly = FLEXingIsAdSkipFallbackEnabledForBundle(bundleID) &&
                          !FLEXingIsBundleEnabled(bundleID);
        if (adskipOnly) {
            FLEXingTraceLaunch(@"launch.summary", @"注入成功：仅启用开屏备用跳过（0 条规则）");
            FLEXingTraceLaunchResult(@"adskip", 0, 0, 0, 0, 1);
        } else {
            // 1.9.16：未授权是「保存规则后热重载没反应」最常见的原因 —— 规则根本没装。
            //         给一句清晰结论，诊断页一眼就能定位。
            FLEXingTraceLaunch(@"launch.summary",
                [NSString stringWithFormat:@"已跳过：未在「应用加载」里授权去广告 / Hook 规则（%@）", bundleID]);
            FLEXingTraceLaunchResult(@"unauthorized", 0, 0, 0, 0, 0);
        }
        // 与热重载的撤销分支共用同一份停机清单（含命中统计、海报拦截、自愈），
        // 以前这里只停两个模块，剩下几个要等到重启才自然消失。
        [self _teardownAllModules];
        // 运行中打开「去广告 / Hook 规则」开关后仍能热重载。
        [self _registerDarwinListener];
        return;
    }

    // ─── 1.7.30：门禁顺序 = 先「能不能跑」，再「要不要跑」，最后才启动模块 ────
    // 之前这三处启动（兜底隐藏 / 数据层过滤 / 海报拦截）排在启动守卫检查之前：
    // 安全模式的语义是「连续未到稳定点，暂停这个 App 的全部规则」，但代码在判定
    // 安全模式**之前**就已经把会改宿主视图与数据的模块武装完毕，然后 return。
    // 表现就是「进了安全模式，广告照旧被藏、列表照旧被删条目」—— 与准入绕过
    // 是同一类问题：门禁只做在某一条路径上，换一条路径就漏。
    // 现在安全模式先判、先退，模块一个都不启动。

    // ── 启动守卫检查 ───────────────────────────────────────────────────────────
    FLEXingLaunchGuard *guard = [FLEXingLaunchGuard sharedGuard];
    FLEXingLaunchGuardState guardState = [guard checkStateForBundle:bundleID];

    if (guardState == FLEXingLaunchGuardStateSafeMode) {
        NSLog(@"[FlexPatch] 安全模式：已暂停 %@ 的全部规则（可在 FlexPatch 设置中恢复）", bundleID);
        // 1.9.16：安全模式下规则全停，热重载也不会真正加载规则，诊断页明确标「已暂停」。
        FLEXingTraceLaunch(@"launch.summary",
            [NSString stringWithFormat:@"已暂停：安全模式（连续崩溃，已自动暂停 %@ 的全部规则）", bundleID]);
        FLEXingTraceLaunchResult(@"safemode", 0, 0, 0, 0, 0);
        // 幂等停机：安全模式必须在「什么都不改宿主」的状态下运行。
        [[FLEXingPlaceholderHealer sharedHealer] stop];
        [[FLEXingFeedAdHider sharedHider] stop];
        [[FLEXingFeedAdDataFilter sharedFilter] stop];
        [[FLEXingPullPosterGuard sharedGuard] stop];
        [FLEXingHitReporter stop];
        FLEXingLaunchAdTerminatorTeardown();
        [[FLEXingPageAdSlotTakeover sharedTakeover] stop];
        [self _registerDarwinListener];   // 用户退出安全模式后仍能热重载
        return;
    }

    // 1.7.31：网页广告透明钩子不再在 +load 里装（+load 早于一切门禁）。这里是准入门禁
    // 之后、安全模式判定之后的第一站：授权进程在 App 创建任何 WKWebView 之前把它们装好，
    // 零规则进程也不会漏（运行中新增网页规则时旧 WebView 靠它接管）。内部幂等、再判一次准入。
    [FLEXingNetworkAdBlocker armHooksIfAllowed];

    // 服务端广告配置键改写：红果这类「剧集中间插入广告 / 直播间 / 商品卡」由服务端
    // 配置开关控制，视图和数据条目上都没有广告标记。只改写用户导入情报里的已知
    // 广告配置键（置 0），不删除结构、不拦域名；无配置键的 App 自动跳过。
    FLEXingAdConfigRewriterStart();

    // 2026-12-09（方案 §3 S0 + §6 强力档）：开屏「让它结束」的预防层。跟随「开屏处理」
    // 开关（= AdSkipFallbackEnabled，外部情报库有记录的 App 默认开），只在准入 + 非安全模式
    // 之后装；按名字精确探测在场的开屏类，类型编码校验后装钩，崩溃自动降档。
    if (FLEXingIsAdSkipFallbackEnabledForBundle(bundleID)) {
        FLEXingLaunchAdTerminatorInstallForBundle(bundleID);
    }

    // 数据层过滤：直接把「列表数据出口」返回数组里的广告条目剔掉，列表根本不会
    // 为它建行 —— 不给 F6 留收行高的活，也不会有隐藏后又复用的时序问题。
    // 与视图层互补：视图层管不带广告语义、或数据层没覆盖到的样式。
    // 它「整条不建行」，不需要任何人回收高度，所以可以与规则解耦、先启动。
    [[FLEXingFeedAdDataFilter sharedFilter] startForBundle:bundleID];
    // 整页广告位接管（方案 §4）：与数据层同口径，只接管已检测到且能证明身份的翻页器。
    [[FLEXingPageAdSlotTakeover sharedTakeover] startForBundle:bundleID];

    // 下拉海报广告拦截：虎扑推荐页下拉越过阈值会弹全屏海报广告（HCPullPosterADV2ViewController），
    // 广告自带「摇一摇」跳转，摇一下就跳去别的 App。刷新本身要保留，广告要拦掉。
    // 它是「拦一次 present」，不留空白、不改布局，同样可以独立于规则。
    [[FLEXingPullPosterGuard sharedGuard] startForBundle:bundleID];

    // ── 序 2：规则快照 ─────────────────────────────────────────────────────────
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    FLEXingRuleSnapshot *snapshot = [[FLEXingRuleStore sharedStore] mergedSnapshotForBundle:bundleID];

    if (snapshot.rules.count == 0) {
        NSLog(@"[FlexPatch] %@ 无可用规则", bundleID);
        // 1.9.16：注入本身成功、热重载监听器已注册，只是该 App 暂无启用规则；
        //         运行中新增规则会热重载生效。诊断页要与「注入失败」区分开。
        FLEXingTraceLaunch(@"launch.summary",
            [NSString stringWithFormat:@"注入成功：%@ 暂无启用规则（保存规则后会热重载）", bundleID]);
        FLEXingTraceLaunchResult(@"ok", 0, 0, 0, 0, 0);
        // 1.7.30：没有规则时没有任何行该被自愈收掉。除了不启动，还要主动停掉
        // —— 运行中把规则删光时，之前启动的守护会把整个列表的空白行一直收下去。
        [[FLEXingPlaceholderHealer sharedHealer] stop];
        // 兜底隐藏必须与自愈同生共死：它只负责 hidden，被藏出来的高度只有 F6 会收。
        // 零规则时单独跑它 → 广告没了但位置还在，留一个永久空白洞。
        [[FLEXingFeedAdHider sharedHider] stop];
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

    // 列表占位自愈（F6）：到这一步才启动 —— 准入已通过、且确有启用规则。
    // 规则负责把广告藏起来，自愈负责把藏起来之后那块空白在尺寸层收掉
    // （table 自适应行高走 contentView，collection/IGListKit 走 self-sizing，
    // 两者尺寸来源不同，所以不能只靠 F5 压 contentView）。
    // 它靠「整行空白」猜广告位 —— 没有规则时，列表里被藏起来的广告根本不存在，
    // 猜到的全是 App 自己的骨架屏 / 懒加载占位；把这些行收成 0.01 之后，
    // 宿主的分页阈值与布局记账全部错位，再滚两下就崩（中国移动实测）。
    // 所以顺序必须是：先有规则 → 再有「被规则藏出来的空白」→ 才轮到自愈。
    [[FLEXingPlaceholderHealer sharedHealer] startForBundle:bundleID];

    // 信息流广告兜底隐藏：把「cell 内的广告视图」直接 hidden，行高回收交给 F6
    // （隐藏后整行不可见 → 尺寸层归零 → 内容回来自动还原）。与规则的锚点解耦：
    // 规则只覆盖采样到的那一种广告样式类，这里按「广告类族」整族覆盖，
    // 解决「同一广告位换素材后偶尔又冒出来」的问题 —— 但它与 F6 是强耦合的，
    // 必须在 F6 之后启动（模块内部还有一道同样的规则闸兜底）。
    [[FLEXingFeedAdHider sharedHider] startForBundle:bundleID];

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
    // 装载状态回写（借鉴 appfix 注入状态页）：登记规则对象，落盘时读它们当下的 installStatus。
    // 网页层规则（HideWebAd / BlockAdHosts）也登记：状态由 _applyNetworkAdBlockRules 写入。
    [FLEXingHitReporter trackInstalledRules:[l1Rules arrayByAddingObjectsFromArray:
        [l2l3Rules arrayByAddingObjectsFromArray:adHostRules]]
                                queuedRules:onViewAppearRules
                                    replace:YES];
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
    // 1.9.17：正常装完的主结论 —— 管理 App「注入诊断」页按 App 汇总时取这一条。
    // 带上装载明细：规则条数对但 L1 全失败 / L2-L3 为 0 时，一眼能看出不是「没注入」，
    // 而是「装了但没装上」，避免再猜是不是注入失败。
    FLEXingTraceLaunch(@"launch.summary",
        [NSString stringWithFormat:@"注入成功：%lu 条规则（L1 成功 %ld / 未装上 %ld，L2-L3 注册 %lu）",
            (unsigned long)snapshot.rules.count,
            (long)l1Success, (long)l1Failed,
            (unsigned long)l2l3Rules.count]);
    FLEXingTraceLaunchResult(@"ok", (NSInteger)snapshot.rules.count, (NSInteger)l1Success,
                             (NSInteger)l1Failed, (NSInteger)l2l3Rules.count, 0);
    FLEXingTraceLaunch(@"install.done", @"constructor install finished");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [guard markStableForBundle:bundleID];
        [self _disableLaunchOnlyRulesForBundle:bundleID fromRules:snapshot.rules];
        NSLog(@"[FlexPatch] 稳定点已标记：%@", bundleID);
        FLEXingTraceLaunch(@"install.stable", bundleID);
        // 1.9.18：首屏之后补一次「类延迟加载」重扫。
        [self _rescanDelayedClassRules];
    });

    // 1.9.18：再兜一次。App 自己 dlopen 的业务库 / Swift 延迟注册的类通常晚于首屏出现，
    // 而 dyld 的 image 回调只覆盖「新的 image」，覆盖不到「image 已加载、类稍后才注册」。
    // 这些规则启动时进 UnitEngine 的 pending 队列后就再没人扫 —— 现象就是
    // 「启动后规则全部无效，直到用户新增一条规则触发热重载（此时类已存在）才整体生效」。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self _rescanDelayedClassRules];
    });
}

/// 启动期的补装 + 补扫（幂等，可重复调用）。
/// - rescanPendingRules：把「启动时类还没注册」而进了 pending 的规则重新装一遍；
/// - applyRulesToVisibleViewTree：已经在屏幕上的视图不会再触发 didMoveToSuperview，
///   必须主动扫一遍，否则 L2/L3 规则要等视图重建才生效。
- (void)_rescanDelayedClassRules {
    [[FLEXingUnitEngine sharedEngine] rescanPendingRules];
    [self applyRulesToVisibleViewTree];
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

    // 运行中撤销授权（关闭规则开关 / 取消应用加载勾选）时立即卸载，
    // 而不是等下次启动。门禁与 installForCurrentBundle 保持一致。
    if (!FLEXingIsBundleAdmittedForPatches(bundleID)) {
        [self _teardownAllModules];
        NSLog(@"[FlexPatch] %@ 补丁开关已关闭，已卸载全部规则", bundleID);
        return;
    }

    // ─── 1.7.30：安全模式也要拦在热重载前面 ────────────────────────────────
    // 之前只有冷启动 installForCurrentBundle 判安全模式；运行中任何一次 Darwin
    // 通知（保存规则、改设置）都会走这条热重载路径，把规则整套重新装回去
    // —— 等于用户进安全模式后，随手改一条规则就又回到了「可能继续崩」的状态。
    // 这与准入绕过同理：门禁只做在一条路径上。
    if ([[FLEXingLaunchGuard sharedGuard] shouldSkipAllRulesForBundle:bundleID]) {
        [self _teardownAllModules];
        NSLog(@"[FlexPatch] %@ 处于安全模式，热重载已跳过并卸载全部规则", bundleID);
        return;
    }

    NSLog(@"[FlexPatch] 收到规则变更通知，热重载…");

    // ─── 后台串行队列：只做读盘与分拣 ───────────────────────────────────────
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    FLEXingRuleSnapshot *snapshot = [[FLEXingRuleStore sharedStore] mergedSnapshotForBundle:bundleID];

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
        // hasSeenFirstWindowVisible 只在主线程改写，分拣在后台读它；窗口一旦出现过
        // 就不会再变回 NO，最坏情况是本轮把规则排进队列、由主线程 flush 立即补装。
        BOOL windowAlreadyVisible = self.hasSeenFirstWindowVisible;
        if ([r.installPhase isEqualToString:FLEXingRuleInstallPhaseOnViewAppear] &&
            !windowAlreadyVisible) {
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

    // ─── 主线程：翻钩子 ─────────────────────────────────────────────────────
    // 1.7.31：这一段以前整段跑在后台串行队列上。卸载类级 layoutSubviews 钩子、清空
    // ViewEngine 两张映射表、还原 present 钩子、invalidate 主线程 RunLoop 的 NSTimer，
    // 与主线程钩子每帧无锁读表是同一份数据 —— 并发读写 NSMutableDictionary 可直接崩，
    // 「Collection was mutated while being enumerated」也是这里来的。翻钩子本身很便宜
    // （几十条规则 + 几次 method_setImplementation），重的只有上面的读盘，留在后台。
    // 串行队列 → 主队列都是 FIFO，多次热重载在主线程上仍按发起顺序逐个落地。
    dispatch_async(dispatch_get_main_queue(), ^{
        [self _applyReloadedRulesOnMainWithBundleID:bundleID
                                              engine:engine
                                            l1Rules:l1Rules
                                          l2l3Rules:l2l3Rules
                                        adHostRules:adHostRules
                                    onViewAppearRules:onViewAppearRules
                                     totalRuleCount:snapshot.rules.count];
    });
}

/// 热重载的「翻钩子」阶段。**只允许在主线程调用**（见 _performReloadRules）。
- (void)_applyReloadedRulesOnMainWithBundleID:(NSString *)bundleID
                                       engine:(FLEXingHookEngine)engine
                                     l1Rules:(NSArray<FLEXingRule *> *)l1Rules
                                   l2l3Rules:(NSArray<FLEXingRule *> *)l2l3Rules
                                 adHostRules:(NSArray<FLEXingRule *> *)adHostRules
                             onViewAppearRules:(NSArray<FLEXingRule *> *)onViewAppearRules
                              totalRuleCount:(NSUInteger)totalRuleCount {
    if (!bundleID) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _applyReloadedRulesOnMainWithBundleID:bundleID
                                                  engine:engine
                                                l1Rules:l1Rules
                                              l2l3Rules:l2l3Rules
                                            adHostRules:adHostRules
                                        onViewAppearRules:onViewAppearRules
                                         totalRuleCount:totalRuleCount];
        });
        return;
    }
    // 等待期间用户可能已经撤销授权 / 进入安全模式：落地前再判一次，与冷启动同口径。
    if (!FLEXingIsBundleAdmittedForPatches(bundleID) ||
        [[FLEXingLaunchGuard sharedGuard] shouldSkipAllRulesForBundle:bundleID]) {
        [self _teardownAllModulesOnMain];
        return;
    }

    // 卸载全部 L1，重新按 HookEngine 策略安装（与 installForCurrentBundle 保持一致）
    [[FLEXingUnitEngine sharedEngine] uninstallAllRules];

    // 1.7.28：运行中在「应用加载」里勾选授权后走的是热重载分支，这里要补齐
    // 冷启动 installForCurrentBundle 里的几个常驻模块，否则 F6 / 海报拦截
    // 要等下次冷启动才生效。这些模块内部都幂等。
    // 1.7.30：自愈与兜底隐藏额外要求「快照里确实还有启用的规则」—— 运行中把规则
    // 删空时必须立刻停掉并还原尺寸钩子，而不是继续猜空白行。兜底隐藏只负责 hidden、
    // 高度全靠 F6 回收，所以两者必须同时停，否则留下空白洞。
    if (totalRuleCount > 0) {
        [[FLEXingPlaceholderHealer sharedHealer] startForBundle:bundleID];
        [[FLEXingFeedAdHider sharedHider] startForBundle:bundleID];
    } else {
        [[FLEXingPlaceholderHealer sharedHealer] stop];
        [[FLEXingFeedAdHider sharedHider] stop];
    }
    // 运行中才授权的进程也要补装配置改写钩子（冷启动未准入时不会走到安装点）。
    FLEXingAdConfigRewriterStart();
    [[FLEXingPullPosterGuard sharedGuard] startForBundle:bundleID];
    [[FLEXingFeedAdDataFilter sharedFilter] startForBundle:bundleID];
    [[FLEXingPageAdSlotTakeover sharedTakeover] startForBundle:bundleID];
    if (FLEXingIsAdSkipFallbackEnabledForBundle(bundleID)) {
        FLEXingLaunchAdTerminatorInstallForBundle(bundleID);
    } else {
        FLEXingLaunchAdTerminatorTeardown();
    }
    [[FLEXingUnitEngine sharedEngine] installRules:l1Rules];
    [self _applyNetworkAdBlockRules:adHostRules];
    [FLEXingHitReporter trackInstalledRules:[(l1Rules ?: @[]) arrayByAddingObjectsFromArray:
        [(l2l3Rules ?: @[]) arrayByAddingObjectsFromArray:(adHostRules ?: @[])]]
                                queuedRules:onViewAppearRules
                                    replace:YES];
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
        [self _registerWindowVisibleListenerIfNeeded];
        NSLog(@"[FlexPatch] 热重载：%lu 条 onViewAppear 规则已排队",
              (unsigned long)onViewAppearRules.count);
    }

    NSLog(@"[FlexPatch] 热重载完成：%lu L1 + %lu L2/L3（HookEngine=%@）",
          (unsigned long)l1Rules.count, (unsigned long)l2l3Rules.count,
          FLEXingHookEngineName(engine));

    // 已经显示在屏幕上的视图不会再触发 didMoveToSuperview，必须主动重扫一遍，
    // 否则新加的“隐藏/透明/禁用交互”规则要等视图重新出现才生效。
    //
    // 1.7.30：先把「本进程规则生效中」的标志与真实情况对齐再扫。这个标志原来是
    // 在注入入口无条件置 YES 的，现在按「授权 + 非安全模式 + 确有规则」计算；
    // 不在这里跟着改，运行中新增规则后 UIView 热路径仍关着 → L2/L3 规则要等重启
    // 才生效（升级后最常见的“加了规则没反应”）。weak 声明：管理 App 不编译 Tweak.xm。
    BOOL rulesActive = FLEXingIsBundleAdmittedForPatches(bundleID) &&
                       totalRuleCount > 0 &&
                       ![[FLEXingLaunchGuard sharedGuard] shouldSkipAllRulesForBundle:bundleID];
    if (FLEXingSetPatchRulesActive) FLEXingSetPatchRulesActive(rulesActive);

    [self applyRulesToVisibleViewTree];

    // 让 FLEX 菜单里的规则列表同步刷新：规则可能来自独立 App 的编辑或启停。
    [[NSNotificationCenter defaultCenter]
        postNotificationName:FLEXingRuleStoreDidReloadNotification object:nil];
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

/// 把「会改宿主」的全部运行态模块停掉，并卸掉已装的规则。
/// 三条路径共用同一份清单：撤销授权 / 进入安全模式 / 用户手动全部卸载。
/// 之前每处各写一半 —— 撤销授权时忘了停海报拦截，进安全模式时根本没停过任何
/// 模块，零规则时忘了停兜底隐藏。清单只留一份，新增模块时只有一个地方要改。
///
/// 1.7.31：可以在任意线程调用，但**清单只在主线程执行**。以前热重载直接在后台
/// 串行队列上跑它：清 ViewEngine 映射表 / 还原 present 钩子与主线程钩子的无锁读表
/// 并发，`invalidate` 主线程 RunLoop 的 NSTimer 也不在安装线程上。各模块的 stop 自身
/// 也会兜底切主线程，这里是第一道闸。
- (void)_teardownAllModules {
    if ([NSThread isMainThread]) {
        [self _teardownAllModulesOnMain];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self _teardownAllModulesOnMain]; });
}

- (void)_teardownAllModulesOnMain {
    [[FLEXingUnitEngine sharedEngine] uninstallAllRules];
    [[FLEXingViewEngine sharedEngine] unregisterAllDeferredRules];
    [[FLEXingViewEngine sharedEngine] uninstallAllPersistentRules];
    [FLEXingNetworkAdBlocker setEnabled:NO hostKeywords:nil];
    [[FLEXingPlaceholderHealer sharedHealer] stop];
    [[FLEXingFeedAdHider sharedHider] stop];
    [[FLEXingFeedAdDataFilter sharedFilter] stop];
    [[FLEXingPullPosterGuard sharedGuard] stop];
    [FLEXingHitReporter stop];
    FLEXingLaunchAdTerminatorTeardown();
    [[FLEXingPageAdSlotTakeover sharedTakeover] stop];
    // 排队的 onViewAppear 规则也不能在后续窗口出现时被补装。
    @synchronized (self) {
        [self.onViewAppearQueue removeAllObjects];
    }
    // 卸载后必须把 UIView 热路径的规则匹配关掉，否则已注册规则的视图还会继续
    // 被 deferred engine 处理（规则已 unregister，但每帧仍要白跑一次匹配）。
    if (FLEXingSetPatchRulesActive) FLEXingSetPatchRulesActive(NO);
    // 最后一步还原视图外观：只清规则表 / 还原 IMP 不会撤销已经写在视图实例上的
    // hidden / alpha / 占位坍陷。不还原的话，关闭开关后当前屏幕上的广告仍然不可见，
    // 而新创建的视图正常 —— 表现为「有的 App 关了生效、有的不生效」。
    [FLEXingViewEngine restoreAllAppliedRuleEffects];
}

- (void)uninstallAll {
    [self _teardownAllModules];
    // 只卸运行态，不清用户配置：下次 reloadRules 会按 plist 恢复。
    [FLEXingNetworkAdBlocker setCustomBlockedHosts:@[] enabled:NO];
    [FLEXingNetworkAdBlocker setWebAdSelectors:@[]];
    NSLog(@"[FlexPatch] 已卸载全部规则");
}

// ─── 网页广告隐藏（WKWebView DOM CSS）──────────────────────────────────────────

- (void)_applyNetworkAdBlockRules:(NSArray<FLEXingRule *> *)rules {
    // 域名拦截（BlockAdHosts / 自定义名单）已下线：只收集 HideWebAd 的 CSS 选择器，
    // 并强制关闭网络层拦截，避免删除设置页后旧名单仍在后台生效。
    NSMutableArray<NSString *> *selectors = [NSMutableArray array];

    for (FLEXingRule *rule in rules) {
        if (!rule.enabled) continue;
        if (rule.action == FLEXingRuleActionBlockAdHosts) {
            rule.installStatus = @"域拦截已下线（仅兼容旧规则）";
            continue;
        }
        if (rule.action != FLEXingRuleActionHideWebAd) continue;
        if (rule.adFilterKeys.length == 0) {
            rule.installStatus = @"未填写 CSS 选择器";
            continue;
        }
        NSArray<NSString *> *parts = [rule.adFilterKeys componentsSeparatedByString:@","];
        for (NSString *part in parts) {
            NSString *item = [part stringByTrimmingCharactersInSet:
                              [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (item.length == 0) continue;
            [selectors addObject:item];
        }
        rule.installStatus = @"installed";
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
    if (self.currentBundleID && !FLEXingIsBundleAdmittedForPatches(self.currentBundleID)) {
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
    // 排队规则补装：从「等页面出现」转为正式登记（追加，不清空冷启动那批）
    [FLEXingHitReporter trackInstalledRules:[l1 arrayByAddingObjectsFromArray:l2l3]
                                queuedRules:nil
                                    replace:NO];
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
