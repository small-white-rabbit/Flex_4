//
//  FLEXingAdProbeEngine.m
//  FlexPatch — 广告反事实探针 · 状态机
//

#import "FLEXingAdProbeEngine.h"
#import "FLEXingAdProbeJournal.h"
#import "FLEXingAdProbeOracle.h"
#import "FLEXingAppRelauncher.h"
#import "FLEXingLaunchAdTerminator.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingViewEngine.h"
#import "FLEXingRuleStore.h"
#import "FLEXingRuleModel.h"
#import "FLEXingAdCaseStore.h"
#import "FLEXingAdSDKPresets.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingLaunchLifecycleAnalyzer.h"
#import "FLEXingSmartReport.h"
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingAppConfig.h"
#import <objc/runtime.h>
#import <objc/message.h>

// 观测窗：与 LAT 的冷启动 watcher（0.3~9.9 秒）同口径，避免"我们停得太早"。
static const NSTimeInterval kFLEXingAdProbeObserveWindow = 9.5;
// 热干预生效等待：不同 SDK 收尾延迟差异明显，600ms 不够（实测常见 0.8~1.2s）。
static const NSTimeInterval kFLEXingAdProbeHotSettle = 1.2;
static const NSInteger kFLEXingAdProbeMaxColdSteps = 3;

typedef NS_ENUM(NSInteger, FLEXingAdProbeHotMode) {
    FLEXingAdProbeHotModeNone = 0,
    FLEXingAdProbeHotModeRunning,
};

#pragma mark - 步骤构造与文案

static NSString *FLEXingAdProbeKindName(NSInteger kind) {
    switch (kind) {
        case FLEXingAdProbeKindFinishCountdown: return @"倒计时归零";
        case FLEXingAdProbeKindActivateSkipControl: return @"点跳过控件";
        case FLEXingAdProbeKindBoolFlip: return @"bool 置 NO";
        case FLEXingAdProbeKindSkipInsertion: return @"跳过插入点";
        case FLEXingAdProbeKindReturnNil: return @"请求返回 nil";
        case FLEXingAdProbeKindSkipMethod: return @"跳过方法";
        default: return @"?";
    }
}

static NSDictionary<NSString *, id> *FLEXingAdProbeHotStep(NSInteger kind, NSString *detail) {
    return @{
        @"kind": @(kind),
        @"hot": @YES,
        @"title": FLEXingAdProbeKindName(kind),
        @"detail": detail ?: @"",
    };
}

static BOOL FLEXingAdProbeSelectorContains(NSString *selector, NSArray<NSString *> *any) {
    NSString *lower = selector.lowercaseString ?: @"";
    for (NSString *token in any) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

#pragma mark - 光标 / 控件查找

/// 广告区内文案像「跳过 / 关闭」的可交互控件。面积上限 6%：跳过按钮一定很小，
/// 超过 6% 的多半是"点击广告详情"或整块广告本身——自动点它会跳去 App Store。
static UIControl *FLEXingAdProbeFindSkipControl(UIView *anchor) {
    if (!anchor) return nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:anchor];
    CGFloat anchorArea = anchor.bounds.size.width * anchor.bounds.size.height;
    NSUInteger visited = 0;
    NSArray<NSString *> *keywords = @[@"跳过", @"跳過", @"关闭", @"關閉", @"skip", @"close", @"×", @"✕", @"x"];
    while (stack.count > 0 && visited < 800) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        visited++;
        if ([view isKindOfClass:UIControl.class]) {
            UIControl *control = (UIControl *)view;
            if (control.enabled && control.userInteractionEnabled && control.window) {
                CGFloat area = control.bounds.size.width * control.bounds.size.height;
                BOOL smallEnough = (anchorArea <= 0) || (area <= anchorArea * 0.06);
                NSString *text = @"";
                if ([control isKindOfClass:UILabel.class]) text = ((UILabel *)control).text ?: @"";
                if (text.length == 0) text = control.accessibilityLabel ?: @"";
                if (text.length == 0 && [control isKindOfClass:UIButton.class]) {
                    text = [((UIButton *)control) titleForState:UIControlStateNormal] ?: @"";
                }
                // 按钮常常是容器，文案在子 UILabel 上：再往下找一层文字。
                if (text.length == 0) {
                    for (UIView *sub in control.subviews) {
                        if ([sub isKindOfClass:UILabel.class]) {
                            text = ((UILabel *)sub).text ?: @"";
                            if (text.length > 0) break;
                        }
                    }
                }
                NSString *lower = text.lowercaseString ?: @"";
                BOOL matched = (lower.length > 0);
                if (matched) {
                    matched = NO;
                    for (NSString *kw in keywords) {
                        if ([lower containsString:kw]) { matched = YES; break; }
                    }
                }
                BOOL decoy = FLEXingAdProbeSelectorContains(lower, @[@"详情", @"了解更多", @"下载", @"安装", @"查看"]);
                if (smallEnough && matched && !decoy) return control;
            }
        }
        for (UIView *sub in view.subviews) [stack addObject:sub];
    }
    return nil;
}

#pragma mark - 引擎

/// 私有方法必须在这里显式声明：ObjC 对「先调用后定义」的私有方法会按 id 返回值
/// 做隐式推断，返回 BOOL 的方法被当成对象指针读会得到错误结果。CR 编译期 -w 把
/// 警告压掉了，运行期照样出错——所以不靠警告，靠声明。
@interface FLEXingAdProbeEngine ()
- (void)_disarmAll;
- (FLEXingRule *)_ruleForStep:(NSDictionary<NSString *, id> *)step;
- (BOOL)_installArmedStep:(NSInteger)index;
- (NSArray<NSDictionary<NSString *, id> *> *)_discoverColdStepsForBundle:(NSString *)bundleID;
- (void)_startBaselineWatch;
- (void)_baselineTickWithStart:(NSDate *)start;
- (void)_handleVerdict:(FLEXingAdProbeVerdict)verdict detail:(NSString *)detail;
- (void)_handleBaselineVerdict:(FLEXingAdProbeVerdict)verdict detail:(NSString *)detail;
- (void)_retryBaselineOrGiveUp:(NSString *)reason;
- (void)_handleProbeVerdict:(FLEXingAdProbeVerdict)verdict detail:(NSString *)detail;
- (void)_handleConfirmArmVerdict:(FLEXingAdProbeVerdict)verdict detail:(NSString *)detail;
- (void)_handleConfirmOffVerdict:(FLEXingAdProbeVerdict)verdict detail:(NSString *)detail;
- (void)_finishWithoutConfirm:(NSInteger)index;
- (void)_advanceOrGiveUpWithReason:(NSString *)reason;
- (BOOL)_spendAndRelaunch;
- (void)_runHotProbes;
- (CGFloat)_areaPercentOfAnchor:(UIView *)anchor;
- (void)_appendStepToJournal:(NSDictionary<NSString *, id> *)step;
- (void)_runHotStepAtIndex:(NSInteger)index anchor:(UIView *)anchor;
- (BOOL)_applyBoolFlips:(UIView *)anchor;
- (void)_revertBoolFlips;
- (void)_goColdWithReason:(NSString *)reason;
- (void)_promoteStep:(NSDictionary<NSString *, id> *)step partial:(BOOL)partial detail:(NSString *)detail;
@end

@implementation FLEXingAdProbeEngine {
    NSString *_bundleID;
    BOOL _running;
    BOOL _hotRunning;
    NSMutableDictionary<NSString *, FLEXingRule *> *_armedRules;
    /// 热探测 bool 置反的原始值（key → NSNumber），用于回滚。
    NSMutableDictionary<NSString *, NSNumber *> *_hotOriginals;
    NSMutableArray<NSString *> *_hotLog;
    FLEXingAdPresenceState _hotInitialPresence;
    /// 本次观测开始时台账所处的阶段：观测窗结束时若阶段已经变了（热探测推进了流程），
    /// 这份迟到的结论必须丢掉，否则会拿基线轮的结论去跑探测轮的分支。
    NSInteger _observationStage;
    BOOL _hotStarted;
    /// 热候选在 steps 里的起始下标（冷候选可能已经排在前面，不能写死 0）。
    NSInteger _hotBaseIndex;
}

+ (instancetype)sharedEngine {
    static FLEXingAdProbeEngine *engine = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ engine = [FLEXingAdProbeEngine new]; });
    return engine;
}

- (instancetype)init {
    if ((self = [super init])) {
        _armedRules = [NSMutableDictionary dictionary];
        _hotOriginals = [NSMutableDictionary dictionary];
        _hotLog = [NSMutableArray array];
    }
    return self;
}

#pragma mark - 公开状态

- (BOOL)isRunning {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    if (!journal.bundleIDMatches) return NO;
    FLEXingAdProbeStage stage = journal.stage;
    return stage != FLEXingAdProbeStageIdle
        && stage != FLEXingAdProbeStageDone
        && stage != FLEXingAdProbeStageSuspended;
}

- (NSString *)statusText {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSMutableString *text = [NSMutableString stringWithString:[journal statusText]];
    if ([FLEXingAdProbeOracle intentObservable] == NO) {
        [text appendString:@"\n⚠️ 意图不可观测：此时判不出「屏蔽成功」与「本来没广告」"];
    }
    return text;
}

- (NSDictionary<NSString *, id> *)snapshot {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSMutableDictionary *snap = [[journal summary] mutableCopy];
    snap[@"status"] = [self statusText];
    snap[@"intent"] = [FLEXingAdProbeOracle intentText];
    snap[@"presence"] = [FLEXingAdProbeOracle presenceText];
    snap[@"relauncher"] = [FLEXingAppRelauncher diagnostics];
    snap[@"running"] = @([self isRunning]);
    snap[@"observation"] = @{
        @"intent": [FLEXingAdProbeOracle intentSummary],
        @"contentVisible": @([FLEXingAdProbeOracle appContentVisible]),
        @"anchor": NSStringFromClass([FLEXingAdProbeOracle adAnchor].class) ?: @"",
    };
    return snap;
}

- (NSString *)reportText {
    NSMutableString *out = [NSMutableString stringWithString:[[FLEXingAdProbeJournal sharedJournal] reportText]];
    [out appendFormat:@"\n意图：%@\n", [FLEXingAdProbeOracle intentText]];
    [out appendFormat:@"在场：%@\n", [FLEXingAdProbeOracle presenceText]];
    [out appendFormat:@"主界面可见：%@\n", [FLEXingAdProbeOracle appContentVisible] ? @"是" : @"否"];
    [out appendFormat:@"重启链路：%@\n", [FLEXingAppRelauncher diagnostics]];
    if (_hotLog.count > 0) {
        [out appendString:@"\n热探测记录：\n"];
        for (NSString *line in _hotLog) [out appendFormat:@"  %@\n", line];
    }
    return out;
}

#pragma mark - 开始 / 停止 / 重置

- (BOOL)startForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return NO;
    if (!FLEXingIsBundleAdmittedForPatches(bundleID)) return NO;
    if ([self isRunning]) return NO;

    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    [journal reloadFromDisk];
    if (journal.isSuspended) return NO;

    [journal resetForBundle:bundleID];
    [journal startNewRound];
    // 基线轮必须"不装任何干预"：这是后面所有"没有广告＝成功"的前提。
    [journal setArmIndex:-1];
    [journal setStage:FLEXingAdProbeStageBaseline];
    [journal save];

    _bundleID = [bundleID copy];
    _running = YES;
    [_hotLog removeAllObjects];
    FLEXingTraceLaunch(@"adprobe.start", bundleID);
    return YES;
}

- (void)stop {
    [self _disarmAll];
    [[FLEXingAdProbeOracle sharedOracle] cancel];
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    [journal setArmIndex:-1];
    [journal setStage:FLEXingAdProbeStageIdle];
    [journal save];
    _running = NO;
    _hotRunning = NO;
    FLEXingTraceLaunch(@"adprobe.stop", _bundleID ?: @"");
}

- (void)resetJournal {
    [self _disarmAll];
    [[FLEXingAdProbeOracle sharedOracle] cancel];
    [[FLEXingAdProbeJournal sharedJournal] resetForBundle:_bundleID ?: NSBundle.mainBundle.bundleIdentifier];
    _running = NO;
    _hotRunning = NO;
    [_hotLog removeAllObjects];
}

- (BOOL)relaunchNow {
    NSString *bundleID = _bundleID ?: NSBundle.mainBundle.bundleIdentifier ?: @"";
    if (![FLEXingAppRelauncher canRelaunchBundle:bundleID]) return NO;
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    // 关键：这是「我们主动重启」，不是崩溃。先收掉 pending，否则下次冷启动会读到
    // 「pending 还开着」→ 崩溃闸把这条干预误判成 Crashed 并永久拉黑。
    [journal markLaunchStable];
    [journal save];
    return [FLEXingAppRelauncher relaunchBundle:bundleID afterDelay:0.6];
}

#pragma mark - 冷通道武装 / 解除

- (void)_disarmAll {
    if (_armedRules.count == 0) return;
    NSArray<FLEXingRule *> *rules = _armedRules.allValues;
    for (FLEXingRule *rule in rules) {
        if (rule.layer == FLEXingRuleLayerL1) {
            BOOL needsReboot = NO;
            [[FLEXingUnitEngine sharedEngine] uninstallRule:rule needsReboot:&needsReboot];
        } else {
            [[FLEXingViewEngine sharedEngine] unregisterDeferredRule:rule];
        }
    }
    [_armedRules removeAllObjects];
}

/// 把一条冷候选变成真正的 L1/L2 规则（不落盘，只用于本轮测试）。
- (FLEXingRule *)_ruleForStep:(NSDictionary<NSString *, id> *)step {
    NSString *bundleID = _bundleID ?: NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSInteger kind = [step[@"kind"] integerValue];
    NSString *cls = step[@"cls"];
    NSString *sel = step[@"sel"];
    if (cls.length == 0) return nil;

    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:bundleID];
    rule.className = cls;
    rule.name = [NSString stringWithFormat:@"探针·%@", FLEXingAdProbeKindName(kind)];
    rule.note = step[@"detail"];
    rule.source = FLEXingRuleSourceLocal;
    rule.enabled = YES;
    rule.adType = FLEXingAdTypeLaunch;
    rule.strategyRank = FLEXingAdStrategyRankS2;
    rule.detectionConfidence = 90;
    rule.executionSafety = FLEXingAdExecutionSafetyPass;

    if (kind == FLEXingAdProbeKindFinishCountdown || kind == FLEXingAdProbeKindActivateSkipControl) {
        rule.layer = FLEXingRuleLayerL2;
        rule.action = (kind == FLEXingAdProbeKindFinishCountdown)
            ? FLEXingRuleActionFinishCountdown : FLEXingRuleActionActivateControl;
        rule.installPhase = FLEXingRuleInstallPhaseOnViewAppear;
        rule.scope = FLEXingRuleScopePersistent;
        return rule;
    }

    // 以下都是 L1：必须有 selector + typeEncoding + abiValidated，否则校验会直接拒绝。
    rule.layer = FLEXingRuleLayerL1;
    rule.selector = sel;
    rule.isClassMethod = [step[@"isClass"] boolValue];
    rule.installPhase = FLEXingRuleInstallPhaseOnClassLoad;
    rule.scope = FLEXingRuleScopePersistent;
    if (sel.length == 0) return nil;

    Class lookup = NSClassFromString(cls);
    if (!lookup) return nil;
    Class target = rule.isClassMethod ? object_getClass(lookup) : lookup;
    Method method = NULL;
    unsigned int count = 0;
    Method *list = class_copyMethodList(target, &count);
    SEL want = NSSelectorFromString(sel);
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(list[i]) == want) { method = list[i]; break; }
    }
    if (list) free(list);
    if (!method) return nil;
    const char *encoding = method_getTypeEncoding(method);
    if (!encoding) return nil;
    rule.typeEncoding = [NSString stringWithUTF8String:encoding];
    rule.abiValidated = YES;

    switch (kind) {
        case FLEXingAdProbeKindBoolFlip:
            rule.action = FLEXingRuleActionSetArgument;
            rule.valueType = FLEXingRuleValueTypeBoolean;
            rule.value = @"NO";
            rule.argumentIndex = 1;
            break;
        case FLEXingAdProbeKindReturnNil:
            if (rule.typeEncoding.length == 0 || [rule.typeEncoding characterAtIndex:0] != '@') return nil;
            rule.action = FLEXingRuleActionReturnValue;
            rule.valueType = FLEXingRuleValueTypeNull;
            rule.value = @"";
            break;
        case FLEXingAdProbeKindSkipInsertion:
        case FLEXingAdProbeKindSkipMethod:
        default:
            rule.action = FLEXingRuleActionSkip;
            rule.valueType = FLEXingRuleValueTypeVoid;
            break;
    }
    return rule;
}

- (BOOL)_installArmedStep:(NSInteger)index {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSArray *steps = journal.steps;
    if (index < 0 || (NSUInteger)index >= steps.count) return NO;
    NSDictionary *step = steps[(NSUInteger)index];
    FLEXingRule *rule = [self _ruleForStep:step];
    if (!rule) {
        FLEXingTraceLaunch(@"adprobe.arm.norule", [NSString stringWithFormat:@"#%ld", (long)index]);
        return NO;
    }
    NSString *error = [rule validationError];
    if (error.length > 0) {
        FLEXingTraceLaunch(@"adprobe.arm.invalid", error);
        return NO;
    }
    if (rule.layer == FLEXingRuleLayerL1) {
        FLEXingUnitInstallResult result = [[FLEXingUnitEngine sharedEngine] installRule:rule];
        if (result != FLEXingUnitInstallResultSuccess && result != FLEXingUnitInstallResultAlreadyInstalled) {
            FLEXingTraceLaunch(@"adprobe.arm.failed", [NSString stringWithFormat:@"#%ld result=%ld", (long)index, (long)result]);
            return NO;
        }
    } else {
        [[FLEXingViewEngine sharedEngine] registerDeferredRule:rule];
    }
    _armedRules[rule.ruleUUID] = rule;
    FLEXingTraceLaunch(@"adprobe.arm.ok", [NSString stringWithFormat:@"#%ld %@", (long)index, rule.name ?: @""]);
    return YES;
}

#pragma mark - 冷候选发现

/// 冷候选来源：已识别 SDK 的类表，按 selector 语义词归三类。
/// 只对「已集成且置信度≥中」的 SDK 类做，且只读方法表（class_copyMethodList），
/// 不调用 class_getInstanceMethod —— 后台/构造期那样做会触发 +initialize 抢跑。
- (NSArray<NSDictionary<NSString *, id> *> *)_discoverColdStepsForBundle:(NSString *)bundleID {
    NSMutableArray *steps = [NSMutableArray array];

    // 先取「启动广告链路」根点：自研 / 独立开屏库（如雪球 XHLaunchAd）不在 SDK 指纹表里，
    // 旧版冷候选只看已知 SDK，导致这类 App 的自动验证永远试不到关键开关（setupLaunchAd）。
    // 链路候选已按家族去重 + 根点语义排序，最多 3 条，与冷通道预算一致。
    // 广告还在屏上时把它的类 / 宿主 VC 作为种子，优先命中同一个开屏族。
    NSMutableArray<NSString *> *chainSeeds = [NSMutableArray array];
    UIView *chainAnchor = [FLEXingAdProbeOracle adAnchor];
    if (chainAnchor) {
        NSString *anchorClass = NSStringFromClass(chainAnchor.class);
        if (anchorClass.length > 0) [chainSeeds addObject:anchorClass];
        NSString *controlClass =
            [FLEXingLaunchLifecycleAnalyzer controlObjectClassNameForView:chainAnchor];
        if (controlClass.length > 0) [chainSeeds addObject:controlClass];
    }
    NSArray<FLEXingAdControlSuggestion *> *chain =
        [FLEXingAdControlHeuristics launchChainSuggestionsWithSeedClasses:chainSeeds
                                                                   limit:kFLEXingAdProbeMaxColdSteps];
    for (FLEXingAdControlSuggestion *s in chain) {
        if (steps.count >= (NSUInteger)kFLEXingAdProbeMaxColdSteps) break;
        if (s.className.length == 0 || s.selector.length == 0) continue;
        NSInteger kind = -1;
        if (s.action == FLEXingRuleActionSkip) {
            kind = FLEXingAdProbeKindSkipMethod;
        } else if (s.action == FLEXingRuleActionReturnValue &&
                   s.valueType == FLEXingRuleValueTypeNull) {
            kind = FLEXingAdProbeKindReturnNil;
        } else if (s.action == FLEXingRuleActionSetArgument &&
                   s.valueType == FLEXingRuleValueTypeBoolean) {
            kind = FLEXingAdProbeKindBoolFlip;
        }
        if (kind < 0) continue;
        [steps addObject:@{
            @"kind": @(kind),
            @"hot": @NO,
            @"title": [NSString stringWithFormat:@"%@·%@", FLEXingAdProbeKindName(kind), s.className],
            @"detail": [NSString stringWithFormat:@"%@ %@%@（启动链路根点）",
                        s.className, s.isClassMethod ? @"+" : @"-", s.selector],
            @"cls": s.className,
            @"sel": s.selector,
            @"isClass": @(s.isClassMethod),
        }];
    }

    NSArray<FLEXingSDKPresence *> *presences = [FLEXingAdSDKPresets detectPresencesForBundle:bundleID];
    NSMutableArray<NSString *> *showClasses = [NSMutableArray array];
    NSMutableArray<NSString *> *loadClasses = [NSMutableArray array];
    NSMutableArray<NSString *> *setterClasses = [NSMutableArray array];

    for (FLEXingSDKPresence *presence in presences) {
        if (!presence.isIntegrated) continue;
        if (presence.confidence < FLEXingSDKConfidenceMedium) continue;
        for (NSString *className in presence.matchedClasses) {
            if (className.length == 0) continue;
            if ([className hasPrefix:@"+"]) continue;
            Class cls = NSClassFromString(className);
            if (!cls) continue;
            unsigned int count = 0;
            Method *list = class_copyMethodList(cls, &count);
            if (!list) continue;
            NSString *chosenShow = nil, *chosenLoad = nil, *chosenSetter = nil;
            for (unsigned int i = 0; i < count; i++) {
                NSString *sel = NSStringFromSelector(method_getName(list[i])) ?: @"";
                if (sel.length == 0 || [sel hasPrefix:@"."]) continue;
                if ([sel hasPrefix:@"set"] && [sel hasSuffix:@":"] &&
                    FLEXingAdProbeSelectorContains(sel, @[@"skip", @"close", @"autoclose"])) {
                    if (!chosenSetter) chosenSetter = sel;
                    continue;
                }
                BOOL isAd = FLEXingAdProbeSelectorContains(sel, @[@"ad", @"splash", @"interstitial", @"launch"]);
                if (!isAd) continue;
                if (FLEXingAdProbeSelectorContains(sel, @[@"show", @"present", @"display", @"play", @"start"])) {
                    char ret = method_getTypeEncoding(list[i]) ? method_getTypeEncoding(list[i])[0] : '\0';
                    if (!chosenShow && (ret == 'v' || ret == 'B' || ret == 'c')) chosenShow = sel;
                } else if (FLEXingAdProbeSelectorContains(sel, @[@"load", @"request", @"preload", @"fetch", @"prepare"])) {
                    char ret = method_getTypeEncoding(list[i]) ? method_getTypeEncoding(list[i])[0] : '\0';
                    if (!chosenLoad && ret == '@') chosenLoad = sel;
                }
            }
            free(list);
            if (chosenShow && showClasses.count < 2) [showClasses addObject:[NSString stringWithFormat:@"%@|%@", className, chosenShow]];
            if (chosenLoad && loadClasses.count < 2) [loadClasses addObject:[NSString stringWithFormat:@"%@|%@", className, chosenLoad]];
            if (chosenSetter && setterClasses.count < 2) [setterClasses addObject:[NSString stringWithFormat:@"%@|%@", className, chosenSetter]];
        }
    }

    void (^append)(NSString *, NSInteger, NSString *) = ^(NSString *pair, NSInteger kind, NSString *why) {
        if (steps.count >= kFLEXingAdProbeMaxColdSteps) return;
        NSArray *parts = [pair componentsSeparatedByString:@"|"];
        if (parts.count != 2) return;
        NSString *cls = parts[0], *sel = parts[1];
        for (NSDictionary *existing in steps) {
            if ([existing[@"cls"] isEqual:cls] && [existing[@"sel"] isEqual:sel]) return;
        }
        [steps addObject:@{
            @"kind": @(kind),
            @"hot": @NO,
            @"title": [NSString stringWithFormat:@"%@·%@", FLEXingAdProbeKindName(kind), cls],
            @"detail": [NSString stringWithFormat:@"%@ -%@（%@）", cls, sel, why],
            @"cls": cls,
            @"sel": sel,
            @"isClass": @NO,
        }];
    };
    // 顺序＝先验顺序：能拦住"展示"的优先，其次"别拉数据"，最后"setter 恒 NO"。
    for (NSString *pair in showClasses) append(pair, FLEXingAdProbeKindSkipInsertion, @"展示入口，跳过并返回 0");
    for (NSString *pair in loadClasses) append(pair, FLEXingAdProbeKindReturnNil, @"请求入口，返回 nil");
    for (NSString *pair in setterClasses) append(pair, FLEXingAdProbeKindBoolFlip, @"可跳过开关恒 NO");
    return steps;
}

#pragma mark - 冷启动入口

- (void)noteLaunchForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return;
    if (!NSThread.isMainThread) {
        __weak FLEXingAdProbeEngine *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf noteLaunchForBundle:bundleID]; });
        return;
    }
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    [journal reloadFromDisk];
    if (!journal.bundleIDMatches || ![journal bundleIDIs:bundleID]) return;
    if (![self isRunning]) {
        // 没在跑也要把崩溃闸结算掉，否则上一次的 pending 会一直挂着。
        if (journal.lastLaunchHung) [journal save];
        return;
    }
    if (!FLEXingIsBundleAdmittedForPatches(bundleID)) return;

    _bundleID = [bundleID copy];
    _running = YES;

    if (journal.lastLaunchHung) {
        // 上次武装后没活到观察终点 → 该步骤永久黑名单，本轮直接放弃。
        NSDictionary *step = [journal armedStep];
        if (step) {
            [journal noteStepResultAtIndex:journal.armIndex
                                     state:FLEXingAdProbeStepStateCrashed
                                      note:@"上次启动未活到观察终点"];
            [journal blacklistStep:step reason:@"崩溃"];
        }
        [journal setArmIndex:-1];
        [journal setStage:FLEXingAdProbeStageDone];
        [journal noteGiveup];
        [journal save];
        FLEXingTraceLaunch(@"adprobe.crashfuse", bundleID);
        return;
    }

    NSInteger arm = journal.armIndex;
    if (arm >= 0) {
        [self _disarmAll];
        BOOL ok = [self _installArmedStep:arm];
        // 类可能还没被 dyld 加载：0.6 秒后再补一次（幂等安装）。
        if (!ok) {
            __weak FLEXingAdProbeEngine *weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [weakSelf _installArmedStep:arm]; });
        }
    }
    [journal markLaunchPending];
    _observationStage = (NSInteger)journal.stage;
    _hotStarted = NO;
    // 基线轮：广告一出现就立刻做热探测（热探测必须趁广告还在屏上才有意义）。
    // 主观测窗照常跑，它的结论用来兜「一直没有广告 = 无供给」。
    if (journal.stage == FLEXingAdProbeStageBaseline) {
        [self _startBaselineWatch];
    }

    __weak FLEXingAdProbeEngine *weakSelf = self;
    [[FLEXingAdProbeOracle sharedOracle]
        beginObservationWithDuration:kFLEXingAdProbeObserveWindow
                          completion:^(FLEXingAdProbeVerdict verdict, NSString *detail) {
        FLEXingAdProbeEngine *strongSelf = weakSelf;
        [strongSelf _handleVerdict:verdict detail:detail];
    }];
}

#pragma mark - 判定分流

/// 基线轮的"广告一出现就动手"观察器：热通道必须趁广告在屏上跑，
/// 等到 9.5 秒观测窗结束，广告早就自己收尾了，热通道就没得试。
- (void)_startBaselineWatch {
    NSDate *start = [NSDate date];
    [self _baselineTickWithStart:start];
}

- (void)_baselineTickWithStart:(NSDate *)start {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    if (journal.stage != FLEXingAdProbeStageBaseline || _hotStarted) return;

    FLEXingAdPresenceState state = [FLEXingAdProbeOracle presenceState];
    if (state != FLEXingAdPresenceStateAbsent) {
        _hotStarted = YES;
        [journal setBaselinePresent:YES];
        [journal save];
        FLEXingTraceLaunch(@"adprobe.baseline.present",
            [NSString stringWithFormat:@"%@", [FLEXingAdProbeOracle presenceText]]);
        [self _runHotProbes];
        return;
    }
    if (-[start timeIntervalSinceNow] >= kFLEXingAdProbeObserveWindow) return;

    __weak FLEXingAdProbeEngine *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf _baselineTickWithStart:start];
    });
}

- (void)_handleVerdict:(FLEXingAdProbeVerdict)verdict detail:(NSString *)detail {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    [journal markLaunchStable];

    // 迟到的结论：观测窗期间热探测已经把阶段推进了，这份不再适用。
    if ((NSInteger)journal.stage != _observationStage) {
        FLEXingTraceLaunch(@"adprobe.verdict.stale",
            [NSString stringWithFormat:@"expect=%ld now=%ld verdict=%ld",
             (long)_observationStage, (long)journal.stage, (long)verdict]);
        return;
    }

    FLEXingAdProbeStage stage = journal.stage;
    FLEXingTraceLaunch(@"adprobe.verdict",
        [NSString stringWithFormat:@"stage=%ld verdict=%ld %@", (long)stage, (long)verdict, detail ?: @""]);

    switch (stage) {
        case FLEXingAdProbeStageBaseline:
            [self _handleBaselineVerdict:verdict detail:detail];
            break;
        case FLEXingAdProbeStageProbe:
            [self _handleProbeVerdict:verdict detail:detail];
            break;
        case FLEXingAdProbeStageConfirmArm:
            [self _handleConfirmArmVerdict:verdict detail:detail];
            break;
        case FLEXingAdProbeStageConfirmOff:
            [self _handleConfirmOffVerdict:verdict detail:detail];
            break;
        default:
            break;
    }
}

/// 基线轮：唯一目的是确认「这个 App 这次本来真的会出开屏广告」。
/// 只有确认过，后面「没有广告」才能算干预生效。
- (void)_handleBaselineVerdict:(FLEXingAdProbeVerdict)verdict detail:(NSString *)detail {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    if (verdict == FLEXingAdProbeVerdictFailed) {
        // 广告出现了 —— 基线成立。趁这个实例还在屏上，先把热通道试完，
        // 因为热通道的失败是免费的（不消耗重启）。
        [journal setBaselinePresent:YES];
        [journal save];
        FLEXingTraceLaunch(@"adprobe.baseline.present", detail ?: @"");
        [self _runHotProbes];
        return;
    }
    if (verdict == FLEXingAdProbeVerdictSucceeded) {
        // 没装任何干预却「成功」→ 说明这次本来就没广告，不是我们的功劳。
        [journal noteNoSupply];
        [journal save];
        [self _retryBaselineOrGiveUp:@"基线轮没有广告（不是干预的效果）"];
        return;
    }
    [journal noteNoSupply];
    [journal save];
    [self _retryBaselineOrGiveUp:detail ?: @"基线轮无法判定"];
}

- (void)_retryBaselineOrGiveUp:(NSString *)reason {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    if (journal.isSuspended) {
        [journal save];
        FLEXingTraceLaunch(@"adprobe.suspended", reason);
        return;
    }
    if ([self _spendAndRelaunch]) return;
    // 预算用完还没确认基线：本轮结束，明确写成「未确认」，不猜。
    [journal setStage:FLEXingAdProbeStageDone];
    [journal noteGiveup];
    [journal save];
    FLEXingTraceLaunch(@"adprobe.giveup.nobaseline", reason);
}

/// 探测轮：装第 cursor 条干预后看结果。
- (void)_handleProbeVerdict:(FLEXingAdProbeVerdict)verdict detail:(NSString *)detail {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSInteger index = journal.armIndex;

    if (verdict == FLEXingAdProbeVerdictSucceeded) {
        [journal noteStepResultAtIndex:index state:FLEXingAdProbeStepStateSucceeded note:detail];
        [journal setStage:FLEXingAdProbeStageConfirmArm];  // 保持武装，再跑一次确认可复现
        [journal save];
        if (![self _spendAndRelaunch]) [self _finishWithoutConfirm:index];
        return;
    }
    if (verdict == FLEXingAdProbeVerdictFailed) {
        [journal noteStepResultAtIndex:index state:FLEXingAdProbeStepStateFailed note:detail];
        [journal noteSupply];
        [self _advanceOrGiveUpWithReason:detail];
        return;
    }
    [journal noteNoSupply];
    [journal save];
    if (journal.isSuspended) {
        FLEXingTraceLaunch(@"adprobe.suspended", detail ?: @"");
        return;
    }
    // 无供给：同一条干预再试一次，别把「这次没广告」算成「它没用」。
    if (![self _spendAndRelaunch]) {
        [journal setStage:FLEXingAdProbeStageDone];
        [journal noteGiveup];
        [journal save];
    }
}

- (void)_handleConfirmArmVerdict:(FLEXingAdProbeVerdict)verdict detail:(NSString *)detail {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSInteger index = journal.armIndex;
    if (verdict == FLEXingAdProbeVerdictSucceeded) {
        // 装两次都成功 → 可复现。下一步关掉它，看广告是否回来（必要性）。
        [journal setStage:FLEXingAdProbeStageConfirmOff];
        [journal setArmIndex:-1];
        [journal save];
        [self _disarmAll];
        if (![self _spendAndRelaunch]) [self _finishWithoutConfirm:index];
        return;
    }
    // 装了一次成功、第二次又出来 → 上次是偶然（缓存/预加载/限频）。
    [journal noteStepResultAtIndex:index state:FLEXingAdProbeStepStateFailed
                              note:[NSString stringWithFormat:@"复现失败：%@", detail ?: @""]];
    [journal setStage:FLEXingAdProbeStageProbe];
    [self _advanceOrGiveUpWithReason:detail];
}

- (void)_handleConfirmOffVerdict:(FLEXingAdProbeVerdict)verdict detail:(NSString *)detail {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSInteger index = journal.cursor;
    NSArray *steps = journal.steps;
    if ((NSUInteger)index >= steps.count) {
        [journal setStage:FLEXingAdProbeStageDone];
        [journal save];
        return;
    }
    NSDictionary *step = steps[(NSUInteger)index];
    if (verdict == FLEXingAdProbeVerdictFailed) {
        // 关掉干预后广告回来了 → 必要性成立，这才是真正的 verified。
        [journal noteVerified];
        [journal setStage:FLEXingAdProbeStageDone];
        [journal save];
        [self _promoteStep:step partial:NO detail:detail];
        FLEXingTraceLaunch(@"adprobe.verified", step[@"title"] ?: @"");
        return;
    }
    if (verdict == FLEXingAdProbeVerdictSucceeded) {
        // 关掉了也还是没有广告 → 无法证明必要性（可能频次已耗），只能算 Partial。
        [journal setStage:FLEXingAdProbeStageDone];
        [journal save];
        [self _promoteStep:step partial:YES detail:detail];
        FLEXingTraceLaunch(@"adprobe.partial", step[@"title"] ?: @"");
        return;
    }
    [journal noteNoSupply];
    [journal save];
    if (journal.isSuspended) return;
    if (![self _spendAndRelaunch]) {
        [journal setStage:FLEXingAdProbeStageDone];
        [journal save];
        [self _promoteStep:step partial:YES detail:detail];
    }
}

/// 一次成功但没预算做确认：不写 verified 规则，只把它记成 Partial 案例。
- (void)_finishWithoutConfirm:(NSInteger)index {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSArray *steps = journal.steps;
    NSDictionary *step = (index >= 0 && (NSUInteger)index < steps.count) ? steps[(NSUInteger)index] : nil;
    [journal setStage:FLEXingAdProbeStageDone];
    [journal save];
    if (step) [self _promoteStep:step partial:YES detail:@"预算用尽，未做必要性确认"];
}

- (void)_advanceOrGiveUpWithReason:(NSString *)reason {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSInteger next = journal.cursor + 1;
    NSArray *steps = journal.steps;
    [journal setStage:FLEXingAdProbeStageProbe];
    if ((NSUInteger)next < steps.count) {
        [journal setCursor:next];
        [journal setArmIndex:next];
        [journal save];
        [self _disarmAll];
        if ([self _spendAndRelaunch]) return;
    }
    [journal setArmIndex:-1];
    [journal setStage:FLEXingAdProbeStageDone];
    [journal noteGiveup];
    [journal save];
    FLEXingTraceLaunch(@"adprobe.giveup", reason ?: @"");
}

- (BOOL)_spendAndRelaunch {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSString *bundleID = _bundleID ?: NSBundle.mainBundle.bundleIdentifier ?: @"";
    // 先确认重启链路可用再扣预算：否则预算被扣光却一步也没推进，本轮直接废掉。
    if (![FLEXingAppRelauncher canRelaunchBundle:bundleID]) {
        FLEXingTraceLaunch(@"adprobe.norelaunch", [FLEXingAppRelauncher diagnostics].description ?: @"");
        return NO;
    }
    if (![journal canSpendColdLaunch]) {
        FLEXingTraceLaunch(@"adprobe.budget", [journal statusText]);
        return NO;
    }
    [journal spendColdLaunch];
    [journal save];
    return [self relaunchNow];
}

#pragma mark - 热通道

- (void)_runHotProbes {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    UIView *anchor = [FLEXingAdProbeOracle adAnchor];
    if (!anchor) {
        [_hotLog addObject:@"没有可用锚点，跳过热通道"];
        [self _goColdWithReason:@"无锚点"];
        return;
    }
    _hotRunning = YES;
    _hotInitialPresence = [FLEXingAdProbeOracle presenceState];
    NSString *cls = NSStringFromClass(anchor.class) ?: @"";
    [_hotLog addObject:[NSString stringWithFormat:@"锚点 %@ 面积占比 %.0f%%",
                        cls, [self _areaPercentOfAnchor:anchor]]];

    // 重跑热探测前先清掉上一次追加的热候选，避免同一轮里索引错位。
    NSMutableArray *kept = [NSMutableArray array];
    for (NSDictionary *step in [journal steps]) {
        if ([step[@"hot"] boolValue]) continue;
        [kept addObject:step];
    }
    [journal setSteps:kept];
    _hotBaseIndex = (NSInteger)kept.count;

    NSMutableArray<NSDictionary *> *steps = [NSMutableArray array];
    [steps addObject:FLEXingAdProbeHotStep(FLEXingAdProbeKindFinishCountdown, @"FinishSplash(S2→S1)")];
    [steps addObject:FLEXingAdProbeHotStep(FLEXingAdProbeKindActivateSkipControl, @"点文案匹配的跳过控件")];
    [steps addObject:FLEXingAdProbeHotStep(FLEXingAdProbeKindBoolFlip, @"skipEnabled/closable 等置 NO")];
    for (NSDictionary *step in steps) {
        NSMutableDictionary *mutable = [step mutableCopy];
        mutable[@"cls"] = cls;
        [self _appendStepToJournal:mutable];
    }
    [self _runHotStepAtIndex:_hotBaseIndex anchor:anchor];
}

- (CGFloat)_areaPercentOfAnchor:(UIView *)anchor {
    UIWindow *window = anchor.window;
    if (!window) return 0;
    CGRect rect = [anchor convertRect:anchor.bounds toView:window];
    CGFloat winArea = window.bounds.size.width * window.bounds.size.height;
    if (winArea <= 1) return 0;
    return (rect.size.width * rect.size.height) / winArea * 100.0;
}

- (void)_appendStepToJournal:(NSDictionary *)step {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSMutableArray *steps = [[journal steps] mutableCopy];
    [steps addObject:step];
    [journal setSteps:steps];
}

- (void)_runHotStepAtIndex:(NSInteger)index anchor:(UIView *)anchor {
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSArray *steps = journal.steps;
    if ((NSUInteger)index >= steps.count) {
        [self _goColdWithReason:@"热通道全败"];
        return;
    }
    NSDictionary *step = steps[(NSUInteger)index];
    NSInteger kind = [step[@"kind"] integerValue];
    BOOL applied = NO;

    if (kind == FLEXingAdProbeKindFinishCountdown) {
        NSString *layer = nil;
        applied = FLEXingLaunchAdTerminatorFinishSplash(anchor, &layer);
        [_hotLog addObject:[NSString stringWithFormat:@"倒计时归零 → %@", layer ?: @"未发起"]];
    } else if (kind == FLEXingAdProbeKindActivateSkipControl) {
        UIControl *control = FLEXingAdProbeFindSkipControl(anchor);
        if (control) {
            [control sendActionsForControlEvents:UIControlEventTouchUpInside];
            applied = YES;
            [_hotLog addObject:[NSString stringWithFormat:@"点跳过 → %@", NSStringFromClass(control.class)]];
        } else {
            [_hotLog addObject:@"点跳过 → 没找到合格控件（面积≤6% 且文案匹配）"];
        }
    } else if (kind == FLEXingAdProbeKindBoolFlip) {
        applied = [self _applyBoolFlips:anchor];
    }

    if (!applied) {
        // 没执行成功不算失败证据，但要留痕；直接换下一个。
        [_hotLog addObject:[NSString stringWithFormat:@"%@ → 未能执行", FLEXingAdProbeKindName(kind)]];
        [self _runHotStepAtIndex:index + 1 anchor:anchor];
        return;
    }

    __weak FLEXingAdProbeEngine *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kFLEXingAdProbeHotSettle * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FLEXingAdProbeEngine *strongSelf = weakSelf;
        FLEXingAdPresenceState state = [FLEXingAdProbeOracle presenceState];
        BOOL contentVisible = [FLEXingAdProbeOracle appContentVisible];
        if (state == FLEXingAdPresenceStateAbsent && contentVisible) {
            [journal noteStepResultAtIndex:index state:FLEXingAdProbeStepStateSucceeded
                                      note:@"同实例内广告结束且主界面可见"];
            [_hotLog addObject:[NSString stringWithFormat:@"%@ → 成功", FLEXingAdProbeKindName(kind)]];
            [journal setCursor:index];
            [journal setStage:FLEXingAdProbeStageDone];
            [journal noteVerified];
            [journal save];
            [strongSelf _promoteStep:step partial:NO detail:@"同实例热探测成功（因果最强）"];
            strongSelf->_hotRunning = NO;
            return;
        }
        [_hotLog addObject:[NSString stringWithFormat:@"%@ → 失败（%@）",
                            FLEXingAdProbeKindName(kind), [FLEXingAdProbeOracle presenceText]]];
        [journal noteStepResultAtIndex:index state:FLEXingAdProbeStepStateFailed
                                  note:[FLEXingAdProbeOracle presenceText]];
        // 先回滚 bool，再试下一个：失败是免费的，别为它花一次重启。
        [strongSelf _revertBoolFlips];
        [strongSelf _runHotStepAtIndex:index + 1 anchor:anchor];
    });
}

- (BOOL)_applyBoolFlips:(UIView *)anchor {
    NSArray<NSString *> *keys = @[@"skipEnabled", @"canSkip", @"skippable", @"closable", @"canClose",
                                  @"autoClose", @"enableSkip", @"skipButtonHidden", @"showCloseButton",
                                  @"closeEnabled", @"allowSkip"];
    NSMutableArray<UIView *> *targets = [NSMutableArray arrayWithObject:anchor];
    if (anchor.superview) [targets addObject:anchor.superview];
    BOOL applied = NO;
    for (UIView *target in targets) {
        for (NSString *key in keys) {
            if ([_hotOriginals objectForKey:key]) continue;
            @try {
                id value = [target valueForKey:key];
                if (!value) continue;
                _hotOriginals[key] = @([value boolValue]);
                [target setValue:@NO forKey:key];
                applied = YES;
                [_hotLog addObject:[NSString stringWithFormat:@"%@.%@ = NO", NSStringFromClass(target.class), key]];
            } @catch (__unused NSException *e) {}
        }
    }
    return applied;
}

- (void)_revertBoolFlips {
    UIView *anchor = [FLEXingAdProbeOracle adAnchor];
    NSMutableArray<UIView *> *targets = [NSMutableArray array];
    if (anchor) [targets addObject:anchor];
    if (anchor.superview) [targets addObject:anchor.superview];
    for (UIView *target in targets) {
        for (NSString *key in _hotOriginals.allKeys) {
            @try { [target setValue:_hotOriginals[key] forKey:key]; }
            @catch (__unused NSException *e) {}
        }
    }
    [_hotOriginals removeAllObjects];
}

- (void)_goColdWithReason:(NSString *)reason {
    _hotRunning = NO;
    FLEXingAdProbeJournal *journal = [FLEXingAdProbeJournal sharedJournal];
    NSArray<NSDictionary *> *cold = [self _discoverColdStepsForBundle:_bundleID ?: @""];
    if (cold.count == 0) {
        [journal setStage:FLEXingAdProbeStageDone];
        [journal noteGiveup];
        [journal save];
        FLEXingTraceLaunch(@"adprobe.nocold", reason ?: @"");
        return;
    }
    NSMutableArray *steps = [[journal steps] mutableCopy];
    [steps addObjectsFromArray:cold];
    [journal setSteps:steps];
    // 冷候选从「热候选条数」这一位开始。
    NSInteger first = (NSInteger)(steps.count - cold.count);
    [journal setCursor:first];
    [journal setArmIndex:first];
    [journal setStage:FLEXingAdProbeStageProbe];
    [journal save];
    [self _disarmAll];
    if (![self _spendAndRelaunch]) {
        [journal setStage:FLEXingAdProbeStageDone];
        [journal noteGiveup];
        [journal save];
    }
}

#pragma mark - 晋升（结论 → 规则 + 案例）

- (void)_promoteStep:(NSDictionary *)step partial:(BOOL)partial detail:(NSString *)detail {
    NSString *bundleID = _bundleID ?: NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSString *cls = step[@"cls"];
    NSMutableString *failure = [NSMutableString string];

    // 晋升前的硬闸门：类名不像广告就绝不落类级规则。
    // 反例：锚点常常是铺满全屏的通用容器（纯 UIView / 业务容器），把它写成 className
    // 会得到「所有 UIView 都被 FinishCountdown / 隐藏」——一次验证换来整 App 崩坏。
    BOOL classSafe = (cls.length > 0)
        && (FLEXingLaunchAdTerminatorClassLooksLaunch(cls)
            || [FLEXingAdSDKPresets sdkNameForClassName:cls].length > 0);
    FLEXingRule *rule = nil;
    if (!classSafe) {
        [failure appendFormat:@"锚点类 %@ 不像广告，只保留结论、不落类级规则", cls ?: @"?"];
    } else {
        rule = [self _ruleForStep:step];
        if (!rule) {
            [failure appendString:@"无法构造规则（缺 selector / typeEncoding 或类未加载）"];
        } else {
            NSString *error = [rule validationError];
            if (error.length > 0) {
                [failure appendFormat:@"规则校验失败：%@", error];
                rule = nil;
            }
        }
    }

    if (rule) {
        rule.verificationResult = partial ? FLEXingAdVerificationResultPartial : FLEXingAdVerificationResultPass;
        rule.pinned = YES;
        rule.note = [NSString stringWithFormat:@"反事实验证：%@（%@）", detail ?: @"", partial ? @"未做必要性确认" : @"已验证"];
        if (rule.layer == FLEXingRuleLayerL1) {
            [[FLEXingUnitEngine sharedEngine] installRule:rule];
        } else {
            [[FLEXingViewEngine sharedEngine] registerDeferredRule:rule];
        }
        NSError *saveError = nil;
        if (![[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&saveError]) {
            [failure appendFormat:@"规则保存失败：%@", saveError.localizedDescription ?: @"?"];
        }
        FLEXingTraceLaunch(@"adprobe.promote",
            [NSString stringWithFormat:@"%@ layer=%ld action=%ld partial=%d",
             rule.name ?: @"", (long)rule.layer, (long)rule.action, partial]);
    }

    FLEXingAdCase *adCase = [FLEXingAdCase newCaseForBundle:bundleID];
    adCase.adType = FLEXingAdTypeLaunch;
    adCase.viewClassName = step[@"cls"];
    adCase.strategyRank = FLEXingAdStrategyRankS2;
    adCase.strategySelector = step[@"sel"];
    adCase.strategyRuleUUID = rule.ruleUUID;
    adCase.strategyAction = rule.action;
    adCase.detectionConfidence = partial ? 70 : 95;
    adCase.executionSafety = partial ? FLEXingAdExecutionSafetyConditional : FLEXingAdExecutionSafetyPass;
    adCase.verificationResult = partial ? FLEXingAdVerificationResultPartial : FLEXingAdVerificationResultPass;
    adCase.failureReason = failure.length > 0 ? failure : nil;
    adCase.iosVersion = UIDevice.currentDevice.systemVersion;
    adCase.appVersion = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    adCase.lastVerifiedAt = [NSDate date].timeIntervalSince1970;
    NSError *caseError = nil;
    [[FLEXingAdCaseStore sharedStore] saveCase:adCase error:&caseError];
}

@end

#pragma mark - 冷启动入口（C）

void FLEXingAdProbeNoteLaunch(NSString *bundleID) {
    [[FLEXingAdProbeEngine sharedEngine] noteLaunchForBundle:bundleID];
}
