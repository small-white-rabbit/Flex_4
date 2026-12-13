//
//  FLEXingAdProbeOracle.m
//  FlexPatch — 广告反事实探针 · 判定器
//

#import "FLEXingAdProbeOracle.h"
#import "FLEXingLaunchAdTerminator.h"
#import "FLEXingAdSDKPresets.h"
#import "Shared/FLEXingConfig.h"

static const NSTimeInterval kFLEXingAdProbeSampleInterval = 0.4;
static const NSTimeInterval kFLEXingAdProbeMaxDuration = 10.0;

#pragma mark - 窗口与视图遍历

static BOOL FLEXingAdProbeSkipWindow(UIWindow *window) {
    if (!window) return YES;
    if (window.isHidden) return YES;
    if (window.alpha < 0.05) return YES;
    NSString *cls = NSStringFromClass(window.class) ?: @"";
    if ([cls hasPrefix:@"FLEX"]) return YES;
    if ([cls containsString:@"TextEffects"]) return YES;
    if ([cls containsString:@"Alert"]) return YES;
    if ([cls containsString:@"Keyboard"]) return YES;
    if ([cls containsString:@"StatusBar"]) return YES;
    return NO;
}

static BOOL FLEXingAdProbeClassLooksAd(NSString *className) {
    if (className.length == 0) return NO;
    if (FLEXingLaunchAdTerminatorClassLooksLaunch(className)) return YES;
    if ([FLEXingAdSDKPresets sdkNameForClassName:className].length > 0) return YES;
    return NO;
}

/// 视图链上是否有任何一个 hidden / alpha≈0。UIKit 只看自己那一层的 hidden，
/// 父层藏了子层照样 hidden=NO，判定可见性必须走链。
static BOOL FLEXingAdProbeEffectivelyVisible(UIView *view) {
    if (!view || view.window == nil) return NO;
    for (UIView *v = view; v; v = v.superview) {
        if (v.hidden) return NO;
        if (v.alpha < 0.05) return NO;
    }
    return YES;
}

static CGFloat FLEXingAdProbeAreaRatio(UIView *view, UIWindow *window) {
    if (!view || !window) return 0;
    CGRect rect = [view convertRect:view.bounds toView:window];
    CGFloat winArea = window.bounds.size.width * window.bounds.size.height;
    if (winArea <= 1) return 0;
    CGFloat w = MAX(0, rect.size.width), h = MAX(0, rect.size.height);
    return (w * h) / winArea;
}

@interface FLEXingAdProbeCandidate : NSObject
@property (nonatomic, strong) UIView *view;
@property (nonatomic) CGFloat areaRatio;
@property (nonatomic, copy) NSString *className;
@end
@implementation FLEXingAdProbeCandidate
@end

static void FLEXingAdProbeCollectViews(UIView *view,
                                       UIWindow *window,
                                       UIView *contentRoot,
                                       NSMutableArray<FLEXingAdProbeCandidate *> *out,
                                       NSUInteger depth,
                                       NSUInteger *visited) {
    if (!view || !window || out.count >= 24) return;
    if (depth > 10) return;
    if (++(*visited) > 4000) return;

    NSString *cls = NSStringFromClass(view.class) ?: @"";
    BOOL looksAd = FLEXingAdProbeClassLooksAd(cls);
    CGFloat ratio = FLEXingAdProbeAreaRatio(view, window);

    // 主内容根视图本身绝不当广告：它是「进了首页」的标志物，不是广告载体。
    BOOL isContentRoot = (view == contentRoot);
    BOOL qualifies = looksAd ? (ratio >= 0.25) : (ratio >= 0.85 && !isContentRoot);
    if (qualifies) {
        FLEXingAdProbeCandidate *c = [FLEXingAdProbeCandidate new];
        c.view = view;
        c.areaRatio = ratio;
        c.className = cls;
        [out addObject:c];
    }

    for (UIView *sub in view.subviews) {
        FLEXingAdProbeCollectViews(sub, window, contentRoot, out, depth + 1, visited);
    }
}

static NSArray<FLEXingAdProbeCandidate *> *FLEXingAdProbeAllCandidates(UIWindow **outMainWindow) {
    NSMutableArray<FLEXingAdProbeCandidate *> *all = [NSMutableArray array];
    UIWindow *keyWindow = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) { keyWindow = w; break; }
            }
            if (keyWindow) break;
        }
    }
    if (!keyWindow) keyWindow = UIApplication.sharedApplication.keyWindow;

    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        if (FLEXingAdProbeSkipWindow(window)) continue;
        UIView *contentRoot = window.rootViewController.view;
        NSUInteger visited = 0;
        FLEXingAdProbeCollectViews(window, window, contentRoot, all, 0, &visited);
    }
    if (outMainWindow) *outMainWindow = keyWindow;
    [all sortUsingComparator:^NSComparisonResult(FLEXingAdProbeCandidate *a, FLEXingAdProbeCandidate *b) {
        if (a.areaRatio > b.areaRatio) return NSOrderedAscending;
        if (a.areaRatio < b.areaRatio) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    return all;
}

#pragma mark - Oracle

@interface FLEXingAdProbeOracle ()
/// 显式声明：BOOL 返回值的方法若靠隐式推断会被当成 id，读数必然错。
+ (BOOL)_hasIntentFromSummary:(NSDictionary<NSString *, id> *)summary;
- (void)_tickWithToken:(NSInteger)token
                 start:(NSDate *)start
                window:(NSTimeInterval)window
             lastState:(FLEXingAdPresenceState)lastState;
- (void)_finishWithToken:(NSInteger)token elapsed:(NSTimeInterval)elapsed;
@end

@implementation FLEXingAdProbeOracle {
    NSInteger _token;
    NSTimeInterval _firstAdAt;
    BOOL _everPresent;
    BOOL _everIntent;
    void (^_completion)(FLEXingAdProbeVerdict, NSString *);
}

+ (instancetype)sharedOracle {
    static FLEXingAdProbeOracle *oracle = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ oracle = [FLEXingAdProbeOracle new]; });
    return oracle;
}

#pragma mark 在场

+ (NSArray<UIView *> *)adCandidates {
    NSArray<FLEXingAdProbeCandidate *> *candidates = FLEXingAdProbeAllCandidates(NULL);
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    for (FLEXingAdProbeCandidate *c in candidates) {
        if (c.view) [views addObject:c.view];
    }
    return views;
}

+ (UIView *)adAnchor {
    NSArray<UIView *> *views = [self adCandidates];
    return views.firstObject;
}

+ (FLEXingAdPresenceState)presenceState {
    NSArray<FLEXingAdProbeCandidate *> *candidates = FLEXingAdProbeAllCandidates(NULL);
    BOOL sawHiddenByRule = NO;
    for (FLEXingAdProbeCandidate *c in candidates) {
        if (FLEXingAdProbeEffectivelyVisible(c.view)) {
            return FLEXingAdPresenceStatePresent;
        }
        if (FLEXingLaunchAdTerminatorViewHiddenByRule(c.view)) {
            sawHiddenByRule = YES;
        }
    }
    if (sawHiddenByRule) return FLEXingAdPresenceStateHiddenByRule;
    return FLEXingAdPresenceStateAbsent;
}

+ (BOOL)appContentVisible {
    UIWindow *keyWindow = nil;
    NSArray<FLEXingAdProbeCandidate *> *candidates = FLEXingAdProbeAllCandidates(&keyWindow);
    if (!keyWindow) return NO;
    // 广告铺满时没有"主界面可见"可言。
    for (FLEXingAdProbeCandidate *c in candidates) {
        if (c.areaRatio >= 0.85 && FLEXingAdProbeEffectivelyVisible(c.view)) return NO;
    }
    UIView *root = keyWindow.rootViewController.view;
    if (!root || root.window != keyWindow) return NO;
    if (!FLEXingAdProbeEffectivelyVisible(root)) return NO;
    if (root.bounds.size.width < 100 || root.bounds.size.height < 100) return NO;
    // 根视图下必须真的有内容在渲染，避免「根视图在、内容全空」被当成进了首页。
    for (UIView *sub in root.subviews) {
        if (!FLEXingAdProbeEffectivelyVisible(sub)) continue;
        if (sub.bounds.size.width * sub.bounds.size.height < 400) continue;
        return YES;
    }
    return root.subviews.count == 0 ? NO : YES;
}

#pragma mark 意图

+ (NSDictionary<NSString *, id> *)intentSummary {
    NSDictionary *lat = FLEXingLaunchAdTerminatorDiagnostics();
    NSInteger s0Installed = [lat[@"s0Installed"] integerValue];
    NSInteger strongInstalled = [lat[@"strongInstalled"] integerValue];
    NSInteger intercepts = [lat[@"s0Intercepts"] integerValue];
    NSInteger failCallbacks = [lat[@"failCallbacks"] integerValue];
    NSInteger dismissBlocks = [lat[@"dismissBlocks"] integerValue];
    NSInteger timerFires = [lat[@"timerFires"] integerValue];
    NSInteger timersCaptured = [lat[@"timersCaptured"] integerValue];

    BOOL latArmed = (s0Installed + strongInstalled) > 0;
    BOOL latIntent = (intercepts + failCallbacks + dismissBlocks + timerFires) > 0;
    NSInteger hierarchyHits = (NSInteger)[self adCandidates].count;
    BOOL hierarchyIntent = hierarchyHits > 0;

    NSString *channel = @"none";
    if (latIntent && hierarchyIntent) channel = @"both";
    else if (latIntent) channel = @"lat";
    else if (hierarchyIntent) channel = @"hierarchy";

    return @{
        @"channel": channel,
        @"observable": @(latArmed || hierarchyIntent || latIntent),
        @"latArmed": @(latArmed),
        @"s0Installed": @(s0Installed),
        @"strongInstalled": @(strongInstalled),
        @"s0Intercepts": @(intercepts),
        @"failCallbacks": @(failCallbacks),
        @"dismissBlocks": @(dismissBlocks),
        @"timersCaptured": @(timersCaptured),
        @"timerFires": @(timerFires),
        @"hierarchyHits": @(hierarchyHits),
    };
}

+ (BOOL)_hasIntentFromSummary:(NSDictionary *)summary {
    NSInteger intercepts = [summary[@"s0Intercepts"] integerValue];
    NSInteger failCallbacks = [summary[@"failCallbacks"] integerValue];
    NSInteger dismissBlocks = [summary[@"dismissBlocks"] integerValue];
    NSInteger timerFires = [summary[@"timerFires"] integerValue];
    NSInteger hierarchyHits = [summary[@"hierarchyHits"] integerValue];
    return (intercepts + failCallbacks + dismissBlocks + timerFires + hierarchyHits) > 0;
}

+ (BOOL)intentObservable {
    return [[self intentSummary][@"observable"] boolValue];
}

+ (NSString *)intentText {
    NSDictionary *summary = [self intentSummary];
    if (![summary[@"observable"] boolValue]) {
        return @"意图不可观测（开屏处理未武装，窗口树里也没有广告载体）";
    }
    return [NSString stringWithFormat:@"意图=%@ · S0拦截 %@ · 定时器fire %@ · dismiss %@ · 窗口命中 %@",
            summary[@"channel"], summary[@"s0Intercepts"], summary[@"timerFires"],
            summary[@"dismissBlocks"], summary[@"hierarchyHits"]];
}

+ (NSString *)presenceText {
    switch ([self presenceState]) {
        case FLEXingAdPresenceStatePresent: return @"广告在屏（未结束）";
        case FLEXingAdPresenceStateHiddenByRule: return @"广告被规则藏掉但未结束";
        case FLEXingAdPresenceStateAbsent: return @"屏上无广告载体";
        default: return @"未知";
    }
}

#pragma mark 观测循环

- (void)cancel {
    _token++;
    _completion = nil;
}

- (void)beginObservationWithDuration:(NSTimeInterval)duration
                          completion:(void (^)(FLEXingAdProbeVerdict, NSString *))completion {
    [self cancel];
    _completion = [completion copy];
    _token++;
    NSInteger token = _token;
    _firstAdAt = 0;
    _everPresent = NO;
    _everIntent = [FLEXingAdProbeOracle _hasIntentFromSummary:[FLEXingAdProbeOracle intentSummary]];

    NSTimeInterval window = MIN(MAX(duration, 2.0), kFLEXingAdProbeMaxDuration);
    NSDate *start = [NSDate date];
    [self _tickWithToken:token start:start window:window lastState:FLEXingAdPresenceStateUnknown];
}

- (void)_tickWithToken:(NSInteger)token
                 start:(NSDate *)start
                window:(NSTimeInterval)window
             lastState:(FLEXingAdPresenceState)lastState {
    if (token != _token) return;

    NSTimeInterval elapsed = -[start timeIntervalSinceNow];
    FLEXingAdPresenceState state = [FLEXingAdProbeOracle presenceState];
    if (state == FLEXingAdPresenceStatePresent || state == FLEXingAdPresenceStateHiddenByRule) {
        if (_firstAdAt <= 0) _firstAdAt = elapsed;
        _everPresent = YES;
    }
    if (!_everIntent) {
        _everIntent = [FLEXingAdProbeOracle _hasIntentFromSummary:[FLEXingAdProbeOracle intentSummary]];
    }

    if (elapsed < window) {
        __weak FLEXingAdProbeOracle *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kFLEXingAdProbeSampleInterval * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            FLEXingAdProbeOracle *strongSelf = weakSelf;
            [strongSelf _tickWithToken:token start:start window:window lastState:state];
        });
        return;
    }

    [self _finishWithToken:token elapsed:elapsed];
}

- (void)_finishWithToken:(NSInteger)token elapsed:(NSTimeInterval)elapsed {
    if (token != _token) return;
    void (^completion)(FLEXingAdProbeVerdict, NSString *) = _completion;
    _completion = nil;
    if (!completion) return;

    NSDictionary *summary = [FLEXingAdProbeOracle intentSummary];
    BOOL observable = [summary[@"observable"] boolValue];
    BOOL contentVisible = [FLEXingAdProbeOracle appContentVisible];
    FLEXingAdPresenceState finalState = [FLEXingAdProbeOracle presenceState];

    FLEXingAdProbeVerdict verdict = FLEXingAdProbeVerdictInconclusive;
    NSString *detail = nil;

    if (_everPresent) {
        NSString *how = (_firstAdAt > 0)
            ? [NSString stringWithFormat:@"%.1fs 出现广告", _firstAdAt]
            : @"广告在屏";
        NSString *stateText = (finalState == FLEXingAdPresenceStatePresent)
            ? @"结束时仍在屏"
            : @"结束时已不在屏（但出现过，不算干预成功）";
        verdict = FLEXingAdProbeVerdictFailed;
        detail = [NSString stringWithFormat:@"%@，%@", how, stateText];
    } else if (!observable) {
        verdict = FLEXingAdProbeVerdictInconclusive;
        detail = @"没有广告意图可观测：无法区分「屏蔽成功」与「本来就没广告」，本轮不计成功";
    } else if (!_everIntent) {
        verdict = FLEXingAdProbeVerdictInconclusive;
        detail = @"观测窗内没有任何广告意图：判定无供给，不计成功";
    } else if (!contentVisible) {
        verdict = FLEXingAdProbeVerdictInconclusive;
        detail = [NSString stringWithFormat:@"广告未出现，但主界面也没出来（%.1fs 观测窗），疑似卡在开屏流程", elapsed];
    } else {
        verdict = FLEXingAdProbeVerdictSucceeded;
        detail = [NSString stringWithFormat:@"有广告意图、%.1fs 内未出现广告、主界面已可见", elapsed];
    }
    completion(verdict, detail ?: @"");
}

@end
