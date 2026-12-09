//
//  FLEXingAdEvidenceModel.m
//  FlexPatch — 全局广告探索 · 多维证据模型（批次 4b，2026-12-07）
//

#import "FLEXingAdEvidenceModel.h"
#import "FLEXingElementScorer.h"
#import "FLEXingElementPriors.h"
#import "FLEXingAdSDKPresets.h"
#import <objc/runtime.h>
#import <math.h>

CGFloat const FLEXingAdScoreThresholdSuspect   = 30.0;
CGFloat const FLEXingAdScoreThresholdKeyPoint  = 60.0;
CGFloat const FLEXingAdScoreThresholdRecommend = 80.0;

NSString * const FLEXingElementScoreDimensionComposition           = @"composition";
NSString * const FLEXingElementScoreDimensionWindowLevel           = @"windowLevel";
NSString * const FLEXingElementScoreDimensionSubtreeShape          = @"subtreeShape";
NSString * const FLEXingElementScoreDimensionSiblingRecurrence     = @"siblingRecurrence";
NSString * const FLEXingElementScoreDimensionNavigationPersistence = @"navigationPersistence";
NSString * const FLEXingElementScoreDimensionLifecycleTiming       = @"lifecycleTiming";
NSString * const FLEXingElementScoreDimensionCrossPageRecurrence   = @"crossPageRecurrence";
NSString * const FLEXingElementScoreDimensionSDKFingerprint        = @"sdkFingerprint";

#pragma mark - 观察窗硬预算

static const NSInteger kFLEXingObservationMaxTickCount     = 120;
static const NSInteger kFLEXingObservationMaxDepth         = 8;
static const NSInteger kFLEXingObservationMaxTextNodes     = 120;
static const NSTimeInterval kFLEXingObservationMaxDuration = 60.0;
static const NSTimeInterval kFLEXingObservationMinInterval = 0.25;

#pragma mark - FLEXingAdClassFingerprints

@implementation FLEXingAdClassFingerprints

/// 从 FLEXingGlobalAdScoutController.m 的 FLEXingScoutAdClassTokens 原样迁入。
/// 保持小写子串口径与顺序不变，探索侧已改为反向调用本表（唯一真源）。
+ (NSArray<NSString *> *)_scoutTokens {
    static NSArray<NSString *> *list;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        list = @[@"launchad", @"launch_ad", @"adsplash", @"ad_splash", @"splashad",
                 @"adview", @"adcontainer", @"advert", @"shakead", @"shake_ad",
                 @"shakeview", @"yaoyao", @"yao_yao", @"adlogo", @"adtag", @"adflag",
                 @"popad", @"adpop", @"insertad", @"screenad", @"feedad",
                 @"fullscreenad", @"interstitialad", @"rewardedad", @"halfdl",
                 @"expressfeed", @"nativeexpress", @"unifiednative", @"templatead",
                 @"gdt", @"udk", @"buad", @"csj", @"pag", @"mtg", @"ksad",
                 @"baidumobad", @"abu", @"atad", @"windmill", @"sigmob", @"tanx",
                 @"admob", @"applovin", @"unityads", @"vungle", @"ironsource",
                 @"mintegral", @"bytedancead", @"qqad", @"bunative", @"busplash",
                 @"buinterstitial", @"buexpress", @"bufullscreen", @"burewarded",
                 @"ksinterstitial", @"pangolin"];
    });
    return list;
}

/// Priors 来源不是纯子串表，而是 CamelCase 分词 + ad 前后缀的判定函数。
/// 这里只登记它额外覆盖的「整词」token，供合并查询做补集，不改变 Priors 自身算法。
+ (NSArray<NSString *> *)_priorsTokens {
    static NSArray<NSString *> *list;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        list = @[@"advertisement", @"advertising", @"ads", @"ad", @"banner",
                 @"interstitial", @"splash", @"rewardedvideo", @"nativead",
                 @"promotion", @"sponsor", @"popup", @"modalad"];
    });
    return list;
}

+ (NSArray<NSString *> *)tokensForSource:(FLEXingAdClassFingerprintSource)source {
    // 按来源掩码缓存：探索侧每个候选类都会查一次词表，不能每次重建数组。
    static NSMutableDictionary<NSNumber *, NSArray<NSString *> *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    NSNumber *cacheKey = @(source);
    @synchronized (cache) {
        NSArray<NSString *> *cached = cache[cacheKey];
        if (cached) return cached;
    }

    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    if (source & FLEXingAdClassFingerprintSourcePriors) [tokens addObjectsFromArray:[self _priorsTokens]];
    if (source & FLEXingAdClassFingerprintSourceScout)  [tokens addObjectsFromArray:[self _scoutTokens]];
    if (source & FLEXingAdClassFingerprintSourceSDK) {
        // SDK 前缀只由 FLEXingAdSDKPresets 的运行时分组识别；不从第三方 selector
        // 规则反向生成类名词表，避免把可执行规则和识别指纹混为一谈。
    }
    NSArray<NSString *> *result = [tokens copy];
    @synchronized (cache) { cache[cacheKey] = result; }
    return result;
}

+ (BOOL)className:(NSString *)name matchesSources:(FLEXingAdClassFingerprintSource)sources {
    if (name.length == 0) return NO;
    NSString *lower = name.lowercaseString;

    if ((sources & FLEXingAdClassFingerprintSourceSDK) &&
        [FLEXingAdSDKPresets sdkNameForClassName:name].length > 0) return YES;
    if ((sources & FLEXingAdClassFingerprintSourcePriors) &&
        [FLEXingElementPriors isSuspiciousClassName:name]) return YES;

    NSArray<NSString *> *tokens = [self tokensForSource:sources];
    for (NSString *token in tokens) {
        if (token.length == 0) continue;
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

+ (NSString *)sourceNameForClassName:(NSString *)name {
    if (name.length == 0) return nil;
    if ([FLEXingAdSDKPresets sdkNameForClassName:name].length > 0) return @"SDK";
    if ([FLEXingElementPriors isSuspiciousClassName:name]) return @"Priors";
    if ([self className:name matchesSources:FLEXingAdClassFingerprintSourceScout]) return @"Scout";
    return nil;
}

+ (NSString *)sdkNameForClassName:(NSString *)name {
    return [FLEXingAdSDKPresets sdkNameForClassName:name ?: @""];
}

+ (NSUInteger)registeredTokenCount {
    return [self tokensForSource:FLEXingAdClassFingerprintSourceAll].count;
}

@end

#pragma mark - FLEXingAdTemplateComposition

@interface FLEXingAdTemplateComposition ()
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSArray<NSString *> *subviewTypeNames;
@property (nonatomic) BOOL requiresTopRightClose;
@property (nonatomic) BOOL requiresBadgeText;
@property (nonatomic) BOOL requiresCountdown;
@property (nonatomic) BOOL requiresSingleWebView;
@property (nonatomic) BOOL requiresBareImageSlot;
@property (nonatomic) NSInteger evidenceLevel;
@end

@implementation FLEXingAdTemplateComposition

+ (FLEXingAdTemplateComposition *)_templateNamed:(NSString *)name
                                           types:(NSArray<NSString *> *)types
                                            level:(NSInteger)level {
    FLEXingAdTemplateComposition *t = [FLEXingAdTemplateComposition new];
    t.name = name;
    t.subviewTypeNames = types;
    t.evidenceLevel = level;
    return t;
}

+ (NSArray<FLEXingAdTemplateComposition *> *)builtinTemplates {
    static NSArray<FLEXingAdTemplateComposition *> *templates;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        FLEXingAdTemplateComposition *t1 =
            [self _templateNamed:@"大图 + 广告角标"
                           types:@[@"UIImageView", @"UILabel"] level:1];
        t1.requiresBadgeText = YES;

        FLEXingAdTemplateComposition *t2 =
            [self _templateNamed:@"倒计时 + 右上角关闭"
                           types:@[@"UILabel", @"UIButton", @"UIImageView"] level:1];
        t2.requiresCountdown = YES;
        t2.requiresTopRightClose = YES;

        FLEXingAdTemplateComposition *t3 =
            [self _templateNamed:@"单 WebView 占满容器"
                           types:@[@"WKWebView"] level:2];
        t3.requiresSingleWebView = YES;

        FLEXingAdTemplateComposition *t4 =
            [self _templateNamed:@"纯图片标准广告位"
                           types:@[] level:2];
        t4.requiresBareImageSlot = YES;

        templates = @[t1, t2, t3, t4];
    });
    return templates;
}

@end

#pragma mark - FLEXingAdStandardSizeTable

@implementation FLEXingAdStandardSizeTable

+ (NSArray<NSValue *> *)standardSizesForScreenSize:(CGSize)screenSize {
    CGFloat w = MAX(1.0, screenSize.width);
    CGFloat h = MAX(1.0, screenSize.height);
    return @[
        [NSValue valueWithCGSize:CGSizeMake(320, 50)],
        [NSValue valueWithCGSize:CGSizeMake(300, 250)],
        [NSValue valueWithCGSize:CGSizeMake(320, 480)],
        [NSValue valueWithCGSize:CGSizeMake(w, 50)],
        [NSValue valueWithCGSize:CGSizeMake(w, h)],
        [NSValue valueWithCGSize:CGSizeMake(w, h * 0.5)],
    ];
}

+ (BOOL)isStandardAdSlotForSize:(CGSize)size
                      tolerance:(CGFloat)tolerance
                    screenSize:(CGSize)screenSize {
    if (size.width <= 0 || size.height <= 0) return NO;
    CGFloat t = tolerance > 0 ? tolerance : 4.0;
    for (NSValue *value in [self standardSizesForScreenSize:screenSize]) {
        CGSize standard = value.CGSizeValue;
        if (fabs(size.width - standard.width) <= t &&
            fabs(size.height - standard.height) <= t) return YES;
        // 横竖屏 / 不同机型点数缩放：允许宽高同时按比例换算后命中。
        if (standard.width > 0 && fabs(size.width / standard.width - size.height / standard.height) < 0.03 &&
            fabs(size.width - standard.width) <= t * 2.0) return YES;
    }
    return NO;
}

+ (BOOL)isSystemUIHeight:(CGFloat)height {
    if (height <= 0) return NO;
    CGFloat candidates[] = {20, 24, 44, 47, 49, 50, 59, 64, 74, 83, 88, 91, 98};
    for (NSUInteger i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        if (fabs(height - candidates[i]) <= 4.0) return YES;
    }
    return NO;
}

@end

#pragma mark - FLEXingAdOutcomeHistoryRecord / Summary

@implementation FLEXingAdOutcomeHistoryRecord

+ (instancetype)recordFromDictionary:(NSDictionary *)dictionary {
    if (![dictionary isKindOfClass:NSDictionary.class]) return nil;
    FLEXingAdOutcomeHistoryRecord *record = [FLEXingAdOutcomeHistoryRecord new];
    record.deduplicationKey = [dictionary[@"deduplicationKey"] isKindOfClass:NSString.class]
        ? dictionary[@"deduplicationKey"] : @"";
    record.bundleIdentifier = [dictionary[@"bundleIdentifier"] isKindOfClass:NSString.class]
        ? dictionary[@"bundleIdentifier"] : @"";
    NSNumber *event = dictionary[@"eventType"];
    record.eventType = [event isKindOfClass:NSNumber.class]
        ? (FLEXingAdOutcomeEventType)event.integerValue : FLEXingAdOutcomeEventConfirmAd;
    NSNumber *ts = dictionary[@"timestamp"];
    record.timestamp = [ts isKindOfClass:NSNumber.class] ? ts.doubleValue : 0;
    if (record.deduplicationKey.length == 0) return nil;
    if (record.eventType != FLEXingAdOutcomeEventConfirmAd &&
        record.eventType != FLEXingAdOutcomeEventConfirmFalsePositive) return nil;
    if (record.eventType == FLEXingAdOutcomeEventConfirmFalsePositive &&
        [dictionary[@"schemaVersion"] integerValue] < 2) return nil;
    return record;
}

- (NSDictionary *)dictionaryValue {
    return @{
        @"schemaVersion": @2,
        @"deduplicationKey": self.deduplicationKey ?: @"",
        @"bundleIdentifier": self.bundleIdentifier ?: @"",
        @"eventType": @(self.eventType),
        @"timestamp": @(self.timestamp > 0 ? self.timestamp : [NSDate.date timeIntervalSince1970]),
    };
}

@end

@implementation FLEXingAdOutcomeSummary

- (NSString *)summaryText {
    if (!self.hasEnoughSamples) {
        return [NSString stringWithFormat:@"采纳率样本不足（确认 %ld / 误判 %ld，需 ≥2 次才计分）",
                (long)self.confirmCount, (long)self.rejectCount];
    }
    return [NSString stringWithFormat:@"历史采纳率 %.0f%%（确认 %ld / 误判 %ld）",
            self.acceptanceRate * 100, (long)self.confirmCount, (long)self.rejectCount];
}

@end

#pragma mark - 指纹与观察窗

/// 相对位置档位：按视图中心在窗口中的相对位置分 top / middle / bottom，
/// 小尺寸贴边视图单独记为 edge（悬浮球 / 右上关闭位）。
static NSString *FLEXingAdPositionBucket(CGRect rectInWindow, CGSize windowSize) {
    if (windowSize.width <= 0 || windowSize.height <= 0) return @"unknown";
    CGFloat cx = CGRectGetMidX(rectInWindow) / windowSize.width;
    CGFloat cy = CGRectGetMidY(rectInWindow) / windowSize.height;
    BOOL small = CGRectGetWidth(rectInWindow) < windowSize.width * 0.25 &&
                 CGRectGetHeight(rectInWindow) < windowSize.height * 0.15;
    if (small && (cx < 0.18 || cx > 0.82 || cy < 0.12 || cy > 0.88)) return @"edge";
    if (cy < 0.28) return @"top";
    if (cy > 0.72) return @"bottom";
    return @"middle";
}

static NSString *FLEXingAdSizeBucket(CGSize size) {
    CGFloat area = size.width * size.height;
    if (area <= 0) return @"zero";
    if (area < 4000) return @"xs";
    if (area < 40000) return @"s";
    if (area < 160000) return @"m";
    return @"l";
}

NSString *FLEXingAdFingerprintForView(UIView *view, UIWindow *window) {
    if (!view) return @"";
    NSString *className = NSStringFromClass(view.class) ?: @"UIView";
    UIWindow *host = window ?: view.window;
    CGSize windowSize = host ? host.bounds.size : UIScreen.mainScreen.bounds.size;
    CGRect rect = host ? [view convertRect:view.bounds toView:host] : view.frame;
    return [NSString stringWithFormat:@"%@|%@|%@", className,
            FLEXingAdPositionBucket(rect, windowSize),
            FLEXingAdSizeBucket(rect.size)];
}

static NSString *FLEXingAdHostVCClassName(UIView *view) {
    UIResponder *responder = view.nextResponder;
    NSInteger depth = 0;
    while (responder && depth < 12) {
        if ([responder isKindOfClass:UIViewController.class]) {
            return NSStringFromClass(((UIViewController *)responder).class) ?: @"";
        }
        responder = responder.nextResponder;
        depth++;
    }
    return @"";
}

/// 从「数字 + 秒单位」文本里抽出倒计时数字；非倒计时格式返回 nil。
/// 只认「数字+秒单位」或 mm:ss，禁用「含数字且含 s」的宽松判断（见项目铁律）。
static NSNumber *FLEXingAdCountdownNumberInText(NSString *text) {
    if (text.length == 0 || text.length > 40) return nil;
    static NSRegularExpression *regex;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:
                 @"(?:^|[^0-9])([0-9]{1,3})\\s*(?:s|S|sec|秒|′|')(?:[^a-zA-Z]|$)|(?:^|\\s)([0-9]{1,2}):([0-9]{2})(?:$|\\s)"
                                                          options:0 error:nil];
    });
    NSTextCheckingResult *match = [regex firstMatchInString:text options:0
                                                      range:NSMakeRange(0, text.length)];
    if (!match) return nil;
    NSRange first = [match rangeAtIndex:1];
    if (first.location != NSNotFound) {
        return @([[text substringWithRange:first] integerValue]);
    }
    NSRange minutes = [match rangeAtIndex:2];
    NSRange seconds = [match rangeAtIndex:3];
    if (minutes.location != NSNotFound && seconds.location != NSNotFound) {
        NSInteger m = [[text substringWithRange:minutes] integerValue];
        NSInteger s = [[text substringWithRange:seconds] integerValue];
        return @(m * 60 + s);
    }
    return nil;
}

static NSString *FLEXingAdVisibleTextOfView(UIView *view) {
    @try {
        if ([view isKindOfClass:UILabel.class]) return ((UILabel *)view).text ?: @"";
        if ([view isKindOfClass:UIButton.class]) {
            return ((UIButton *)view).titleLabel.text ?: view.accessibilityLabel ?: @"";
        }
        if ([view isKindOfClass:UITextField.class]) return ((UITextField *)view).text ?: @"";
        return view.accessibilityLabel ?: @"";
    } @catch (__unused NSException *exception) {
        return @"";
    }
}

@interface FLEXingNavigationObservationSession ()
@property (nonatomic) NSTimeInterval startedAt;
@property (nonatomic) NSTimeInterval duration;
@property (nonatomic) BOOL active;
@property (nonatomic) BOOL completed;
@property (nonatomic) NSInteger sampleCount;
@property (nonatomic, copy) void (^tickBlock)(FLEXingNavigationObservationSession *);
@property (nonatomic, copy) void (^completionBlock)(FLEXingNavigationObservationSession *);
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *hostPagesByFingerprint;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *countdownByFingerprint;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *disappearCounts;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *reappearCounts;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *autoDisappearFlags;
@property (nonatomic, strong) NSMutableSet<NSString *> *lastRoundFingerprints;
@property (nonatomic, strong) NSMutableSet<NSString *> *allHostPages;
- (void)_scheduleNextTickAfter:(NSTimeInterval)step;
@end

@implementation FLEXingNavigationObservationSession

- (instancetype)initWithDuration:(NSTimeInterval)duration {
    self = [super init];
    if (self) {
        _duration = MIN(MAX(5.0, duration), kFLEXingObservationMaxDuration);
        _hostPagesByFingerprint = [NSMutableDictionary dictionary];
        _countdownByFingerprint = [NSMutableDictionary dictionary];
        _disappearCounts = [NSMutableDictionary dictionary];
        _reappearCounts = [NSMutableDictionary dictionary];
        _autoDisappearFlags = [NSMutableDictionary dictionary];
        _lastRoundFingerprints = [NSMutableSet set];
        _allHostPages = [NSMutableSet set];
    }
    return self;
}

- (NSInteger)observedFingerprintCount {
    return (NSInteger)self.hostPagesByFingerprint.count;
}

- (void)startWithSampleInterval:(NSTimeInterval)interval
                           tick:(void (^)(FLEXingNavigationObservationSession *))tick
                     completion:(void (^)(FLEXingNavigationObservationSession *))completion {
    if (self.active || self.completed) return;
    self.active = YES;
    self.completed = NO;
    self.startedAt = [NSDate date].timeIntervalSince1970;
    self.sampleCount = 0;
    self.tickBlock = [tick copy];
    self.completionBlock = [completion copy];
    NSTimeInterval step = MAX(kFLEXingObservationMinInterval, MIN(interval, 5.0));
    [self _scheduleNextTickAfter:step];
}

/// 用 dispatch_after 链而不是 NSTimer：链随 stop 立即断掉，不注册到 runloop，
/// 也不存在 CADisplayLink 式的高频刷新；单轮工作受 maxViews / 深度 / 文本预算三重约束。
- (void)_scheduleNextTickAfter:(NSTimeInterval)step {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(step * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.active) return;
        self.sampleCount++;
        NSInteger scanned = [self observeWindows:UIApplication.sharedApplication.windows maxViews:400];
        (void)scanned;
        if (self.tickBlock) self.tickBlock(self);

        NSTimeInterval elapsed = [NSDate date].timeIntervalSince1970 - self.startedAt;
        BOOL outOfTime = elapsed >= self.duration;
        BOOL outOfBudget = self.sampleCount >= kFLEXingObservationMaxTickCount;
        if (outOfTime || outOfBudget) {
            [self stop];
            return;
        }
        [self _scheduleNextTickAfter:step];
    });
}

- (void)stop {
    if (!self.active) return;
    self.active = NO;
    self.completed = YES;
    void (^completion)(FLEXingNavigationObservationSession *) = self.completionBlock;
    self.completionBlock = nil;
    self.tickBlock = nil;
    if (completion) completion(self);
}

- (NSInteger)observeWindows:(NSArray<UIWindow *> *)windows maxViews:(NSInteger)maxViews {
    NSInteger limit = maxViews > 0 ? MIN(maxViews, 400) : 400;
    NSInteger visited = 0;
    NSInteger textNodes = 0;
    NSMutableSet<NSString *> *thisRound = [NSMutableSet set];

    for (UIWindow *window in windows) {
        if (visited >= limit) break;
        NSString *windowClass = NSStringFromClass(window.class);
        if ([windowClass hasPrefix:@"FLEX"] || [windowClass hasPrefix:@"FLEXing"]) continue;

        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:window];
        NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
        while (stack.count > 0 && visited < limit) {
            UIView *view = stack.lastObject;
            [stack removeLastObject];
            NSInteger depth = depths.lastObject.integerValue;
            [depths removeLastObject];
            visited++;

            @try {
                NSString *className = NSStringFromClass(view.class) ?: @"";
                if ([className hasPrefix:@"FLEX"] || [className hasPrefix:@"FLEXing"] ||
                    [className hasPrefix:@"FlexPatch"]) continue;

                NSString *fingerprint = FLEXingAdFingerprintForView(view, window);
                if (fingerprint.length > 0) {
                    [thisRound addObject:fingerprint];
                    NSString *hostVC = FLEXingAdHostVCClassName(view);
                    NSMutableSet<NSString *> *hosts = self.hostPagesByFingerprint[fingerprint];
                    if (!hosts) {
                        hosts = [NSMutableSet set];
                        self.hostPagesByFingerprint[fingerprint] = hosts;
                    }
                    if (hostVC.length > 0) {
                        [hosts addObject:hostVC];
                        [self.allHostPages addObject:hostVC];
                    }
                    if (textNodes < kFLEXingObservationMaxTextNodes) {
                        NSString *text = FLEXingAdVisibleTextOfView(view);
                        textNodes++;
                        NSNumber *number = FLEXingAdCountdownNumberInText(text);
                        if (number) {
                            NSMutableArray<NSNumber *> *series = self.countdownByFingerprint[fingerprint];
                            if (!series) {
                                series = [NSMutableArray array];
                                self.countdownByFingerprint[fingerprint] = series;
                            }
                            if (series.count == 0 || series.lastObject.integerValue != number.integerValue) {
                                [series addObject:number];
                                if (series.count > 20) [series removeObjectAtIndex:0];
                            }
                        }
                    }
                }

                if (depth >= kFLEXingObservationMaxDepth) continue;
                for (UIView *sub in view.subviews) {
                    [stack addObject:sub];
                    [depths addObject:@(depth + 1)];
                }
            } @catch (__unused NSException *exception) {
                continue;
            }
        }
    }

    // 生灭事件：上一轮有、本轮无 = 消失；本轮重新出现且此前消失过 = 广告位重载。
    NSMutableSet<NSString *> *disappeared = [self.lastRoundFingerprints mutableCopy];
    [disappeared minusSet:thisRound];
    for (NSString *fp in disappeared) {
        NSInteger count = self.disappearCounts[fp].integerValue + 1;
        self.disappearCounts[fp] = @(count);
        // 无交互自动消失的弱近似：连续出现 ≥2 轮后在短时窗口内消失。
        // 无法从视图树反推用户是否点击，只作为 D8 的辅助信号，不单独定档。
        if (self.sampleCount <= 12) self.autoDisappearFlags[fp] = @YES;
    }
    NSMutableSet<NSString *> *appeared = [thisRound mutableCopy];
    [appeared minusSet:self.lastRoundFingerprints];
    for (NSString *fp in appeared) {
        if (self.disappearCounts[fp].integerValue > 0) {
            self.reappearCounts[fp] = @(self.reappearCounts[fp].integerValue + 1);
        }
    }
    self.lastRoundFingerprints = thisRound;
    return visited;
}

- (NSInteger)hostPageCountForFingerprint:(NSString *)fingerprint {
    if (fingerprint.length == 0) return 0;
    return (NSInteger)self.hostPagesByFingerprint[fingerprint].count;
}

- (BOOL)hasIndependentHostPagesForFingerprint:(NSString *)fingerprint {
    NSSet<NSString *> *names = [self hostPageClassesForFingerprint:fingerprint];
    if (names.count < 2) return NO;
    NSArray<NSString *> *classes = names.allObjects;
    for (NSUInteger i = 0; i < classes.count; i++) {
        Class a = NSClassFromString(classes[i]);
        if (!a) continue;
        for (NSUInteger j = i + 1; j < classes.count; j++) {
            Class b = NSClassFromString(classes[j]);
            if (!b) continue;
            BOOL aIsB = NO, bIsA = NO;
            for (Class cursor = a; cursor; cursor = class_getSuperclass(cursor)) { if (cursor == b) { aIsB = YES; break; } }
            for (Class cursor = b; cursor; cursor = class_getSuperclass(cursor)) { if (cursor == a) { bIsA = YES; break; } }
            if (!aIsB && !bIsA) return YES;
        }
    }
    return NO;
}

- (NSSet<NSString *> *)hostPageClassesForFingerprint:(NSString *)fingerprint {
    if (fingerprint.length == 0) return [NSSet set];
    return [self.hostPagesByFingerprint[fingerprint] copy] ?: [NSSet set];
}

- (BOOL)didDisappearAndReappearForFingerprint:(NSString *)fingerprint {
    if (fingerprint.length == 0) return NO;
    return self.disappearCounts[fingerprint].integerValue > 0 &&
           self.reappearCounts[fingerprint].integerValue > 0;
}

- (BOOL)didCountdownDecreaseForFingerprint:(NSString *)fingerprint {
    NSArray<NSNumber *> *series = self.countdownByFingerprint[fingerprint ?: @""];
    if (series.count < 2) return NO;
    for (NSInteger i = 1; i < (NSInteger)series.count; i++) {
        if (series[i].integerValue < series[i - 1].integerValue &&
            series[i - 1].integerValue - series[i].integerValue <= 3) return YES;
    }
    return NO;
}

- (BOOL)didAutoDisappearForFingerprint:(NSString *)fingerprint {
    return self.autoDisappearFlags[fingerprint ?: @""] != nil;
}

- (NSInteger)observedHostPageCount {
    return (NSInteger)self.allHostPages.count;
}

- (NSArray<NSString *> *)observedFingerprints {
    return self.hostPagesByFingerprint.allKeys ?: @[];
}

- (NSString *)summaryText {
    NSInteger multiPage = 0, timing = 0, navigation = 0;
    for (NSString *fp in self.hostPagesByFingerprint.allKeys) {
        if ([self hasIndependentHostPagesForFingerprint:fp]) multiPage++;
        if ([self didCountdownDecreaseForFingerprint:fp] ||
            [self didAutoDisappearForFingerprint:fp]) timing++;
        if ([self didDisappearAndReappearForFingerprint:fp]) navigation++;
    }
    return [NSString stringWithFormat:
            @"深度扫描 %ld 轮 / %.0fs · 覆盖 %ld 个宿主页面 · %ld 种视图指纹\n"
            @"跨页面复现 %ld · 页面切换重载 %ld · 倒计时递减/自动消失 %ld",
            (long)self.sampleCount, [NSDate date].timeIntervalSince1970 - self.startedAt,
            (long)[self observedHostPageCount], (long)self.hostPagesByFingerprint.count,
            (long)multiPage, (long)navigation, (long)timing];
}

@end

#pragma mark - FLEXingAdDimensionEvidence（§4.1 组权重合成器）

@implementation FLEXingAdDimensionEvidence

+ (NSArray<NSString *> *)allDimensionKeys {
    static NSArray<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[
            FLEXingElementScoreDimensionClass,                    // D1
            FLEXingElementScoreDimensionComposition,              // D2
            FLEXingElementScoreDimensionArea,                     // D3
            FLEXingElementScoreDimensionWindowLevel,              // D4
            FLEXingElementScoreDimensionSubtreeShape,             // D5
            FLEXingElementScoreDimensionSiblingRecurrence,        // D6
            FLEXingElementScoreDimensionNavigationPersistence,    // D7
            FLEXingElementScoreDimensionLifecycleTiming,          // D8
            FLEXingElementScoreDimensionCrossPageRecurrence,      // D9
            FLEXingElementScoreDimensionText,                     // D10
            FLEXingElementScoreDimensionSDKFingerprint,           // D11
            FLEXingElementScoreDimensionInteraction,              // D12
            FLEXingElementScoreDimensionHistory,                  // D13
        ];
    });
    return keys;
}

+ (NSString *)displayNameForDimension:(NSString *)key {
    static NSDictionary<NSString *, NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @{
            FLEXingElementScoreDimensionClass: @"D1 类名与祖先签名",
            FLEXingElementScoreDimensionComposition: @"D2 内部元素配方",
            FLEXingElementScoreDimensionArea: @"D3 标准广告位尺寸",
            FLEXingElementScoreDimensionWindowLevel: @"D4 窗口/呈现层级",
            FLEXingElementScoreDimensionSubtreeShape: @"D5 子树形态",
            FLEXingElementScoreDimensionSiblingRecurrence: @"D6 兄弟与重复实例",
            FLEXingElementScoreDimensionNavigationPersistence: @"D7 页面切换反应",
            FLEXingElementScoreDimensionLifecycleTiming: @"D8 生命周期时序",
            FLEXingElementScoreDimensionCrossPageRecurrence: @"D9 跨页面复现",
            FLEXingElementScoreDimensionText: @"D10 文本关键词",
            FLEXingElementScoreDimensionSDKFingerprint: @"D11 SDK/类指纹",
            FLEXingElementScoreDimensionInteraction: @"D12 交互目标",
            FLEXingElementScoreDimensionHistory: @"D13 历史采纳率",
        };
    });
    return names[key] ?: key;
}

/// 组内按「已采集维度」的小计 / 权重小计归一化；未采集维度不参与、不计 0 分。
static CGFloat FLEXingAdGroupScore(NSDictionary<NSString *, NSNumber *> *values,
                                   NSArray<NSString *> *keys,
                                   NSArray<NSNumber *> *weights,
                                   NSString *overlapExcludedKey,
                                   NSDictionary<NSString *, NSNumber *> *weightOverrides) {
    CGFloat sum = 0, weightSum = 0;
    for (NSUInteger i = 0; i < keys.count; i++) {
        NSString *key = keys[i];
        if ([key isEqualToString:overlapExcludedKey]) continue;
        NSNumber *value = values[key];
        if (!value) continue;
        CGFloat weight = weights[i].doubleValue;
        NSNumber *override = weightOverrides[key];
        if (override) weight = override.doubleValue;
        CGFloat v = MIN(1.0, MAX(0.0, value.doubleValue));
        sum += weight * v;
        weightSum += weight;
    }
    if (weightSum <= 0) return 0.5;   // 整组未采集 → 中性，不放大也不压低
    return sum / weightSum;
}

- (NSDictionary<NSString *, NSNumber *> *)effectiveGroupWeights {
    NSArray<NSString *> *behaviorKeys = @[
        FLEXingElementScoreDimensionNavigationPersistence,
        FLEXingElementScoreDimensionLifecycleTiming,
        FLEXingElementScoreDimensionCrossPageRecurrence,
    ];
    BOOL hasBehavior = NO;
    for (NSString *key in behaviorKeys) {
        if (self.values[key]) { hasBehavior = YES; break; }
    }
    if (hasBehavior) {
        return @{ @"structure": @0.35, @"behavior": @0.30, @"semantic": @0.20,
                  @"interaction": @0.08, @"history": @0.07 };
    }
    // §4.3 全组未采集：0.30 按 0.35:0.20:0.08:0.07 的比例重分配并归一到 1.0。
    CGFloat base = 0.35 + 0.20 + 0.08 + 0.07;
    return @{ @"structure": @(0.35 / base), @"behavior": @0.0,
              @"semantic": @(0.20 / base), @"interaction": @(0.08 / base),
              @"history": @(0.07 / base) };
}

- (CGFloat)synthesizedScore {
    NSDictionary<NSString *, NSNumber *> *values = self.values ?: @{};
    NSMutableDictionary<NSString *, NSNumber *> *adjusted = [values mutableCopy];

    // §4.4：D2 的单 WebView 配方在无语义/SDK 旁证时降权 50%。
    if (self.webViewWithoutSemantic && adjusted[FLEXingElementScoreDimensionComposition]) {
        CGFloat v = adjusted[FLEXingElementScoreDimensionComposition].doubleValue;
        adjusted[FLEXingElementScoreDimensionComposition] = @(MAX(0.5, v * 0.5));
    }
    // §4.4：D1/D11 同源时互斥取高，较低的维度从语义组剔除，避免重复加权。
    NSString *overlapExcluded = nil;
    if (self.classSDKOverlap) {
        CGFloat d1 = adjusted[FLEXingElementScoreDimensionClass].doubleValue;
        CGFloat d11 = adjusted[FLEXingElementScoreDimensionSDKFingerprint].doubleValue;
        adjusted[FLEXingElementScoreDimensionClass] = @(MAX(d1, d11));
        overlapExcluded = FLEXingElementScoreDimensionSDKFingerprint;
    }

    NSArray<NSString *> *structureKeys = @[
        FLEXingElementScoreDimensionClass,
        FLEXingElementScoreDimensionComposition,
        FLEXingElementScoreDimensionArea,
        FLEXingElementScoreDimensionWindowLevel,
        FLEXingElementScoreDimensionSubtreeShape,
        FLEXingElementScoreDimensionSiblingRecurrence,
    ];
    NSArray<NSNumber *> *structureWeights = @[@0.22, @0.20, @0.18, @0.20, @0.15, @0.05];

    NSArray<NSString *> *behaviorKeys = @[
        FLEXingElementScoreDimensionNavigationPersistence,
        FLEXingElementScoreDimensionLifecycleTiming,
        FLEXingElementScoreDimensionCrossPageRecurrence,
    ];
    NSMutableArray<NSNumber *> *behaviorWeights = [@[@0.40, @0.30, @0.30] mutableCopy];
    NSMutableDictionary<NSString *, NSNumber *> *overrides = [NSMutableDictionary dictionary];
    if (self.soloSiblingAndCrossPage) {
        // D6 独一份 + D9 跨页面复现：D9 上浮到 0.33，D8 等比例扣到 0.27。
        overrides[FLEXingElementScoreDimensionCrossPageRecurrence] = @0.33;
        overrides[FLEXingElementScoreDimensionLifecycleTiming] = @0.27;
        behaviorWeights = [@[@0.40, @0.27, @0.33] mutableCopy];
    }

    NSArray<NSString *> *semanticKeys = @[
        FLEXingElementScoreDimensionText,
        FLEXingElementScoreDimensionSDKFingerprint,
    ];
    NSArray<NSNumber *> *semanticWeights = @[@0.55, @0.45];

    CGFloat structureScore = FLEXingAdGroupScore(adjusted, structureKeys, structureWeights, nil, nil);
    CGFloat semanticScore = FLEXingAdGroupScore(adjusted, semanticKeys, semanticWeights, overlapExcluded, nil);
    CGFloat interactionScore = adjusted[FLEXingElementScoreDimensionInteraction]
        ? MIN(1.0, MAX(0.0, adjusted[FLEXingElementScoreDimensionInteraction].doubleValue)) : 0.5;
    CGFloat historyScore = adjusted[FLEXingElementScoreDimensionHistory]
        ? MIN(1.0, MAX(0.0, adjusted[FLEXingElementScoreDimensionHistory].doubleValue)) : 0.5;

    BOOL hasBehavior = NO;
    for (NSString *key in behaviorKeys) {
        if (adjusted[key]) { hasBehavior = YES; break; }
    }
    CGFloat behaviorScore = hasBehavior
        ? FLEXingAdGroupScore(adjusted, behaviorKeys, behaviorWeights, nil, overrides) : 0.5;

    NSDictionary<NSString *, NSNumber *> *weights = [self effectiveGroupWeights];
    CGFloat total = structureScore * weights[@"structure"].doubleValue
                  + behaviorScore * weights[@"behavior"].doubleValue
                  + semanticScore * weights[@"semantic"].doubleValue
                  + interactionScore * weights[@"interaction"].doubleValue
                  + historyScore * weights[@"history"].doubleValue;
    total *= 100.0;
    total = MAX(0.0, MIN(100.0, total));

    // §4.2 / §3.14：D14 硬闸门不参与加权求和，只钳制总分。
    if (self.protectionLevel == FLEXingAdProtectionLevelProtected) {
        total = MIN(total, 15.0);
    } else if (self.protectionLevel == FLEXingAdProtectionLevelBusinessPositive &&
               !self.sdkClassOrIntegrationEvidence) {
        total = MIN(total, 40.0);
    }
    return total;
}

- (NSArray<NSString *> *)synthesisReasons {
    NSMutableArray<NSString *> *reasons = [NSMutableArray array];
    NSDictionary<NSString *, NSNumber *> *weights = [self effectiveGroupWeights];
    if (weights[@"behavior"].doubleValue == 0) {
        [reasons addObject:@"未采集到页面切换行为证据：行为组 0.30 权重已按比例重分配给结构/语义/交互/历史组（本维度不计分）"];
    } else {
        NSInteger collected = 0;
        for (NSString *key in @[FLEXingElementScoreDimensionNavigationPersistence,
                                FLEXingElementScoreDimensionLifecycleTiming,
                                FLEXingElementScoreDimensionCrossPageRecurrence]) {
            if (self.values[key]) collected++;
        }
        [reasons addObject:[NSString stringWithFormat:
                @"行为证据已采集 %ld/3 维，组内按已采集维度归一化，未采集维度不计 0 分",
                (long)collected]];
    }
    if (self.classSDKOverlap) [reasons addObject:@"D1 与 D11 命中同源 SDK 类名，互斥取高，未重复计分"];
    if (self.webViewWithoutSemantic) [reasons addObject:@"单 WebView 配方无语义/SDK 旁证，该条证据按 §4.4 降权 50%"];
    if (self.soloSiblingAndCrossPage) [reasons addObject:@"页面内独一份 + 跨页面复现复合信号：D9 组内权重上浮 10 个百分点"];
    if (self.protectionLevel == FLEXingAdProtectionLevelProtected) {
        [reasons addObject:@"D14 保护名单硬闸门：总分钳制 ≤15"];
    } else if (self.protectionLevel == FLEXingAdProtectionLevelBusinessPositive) {
        [reasons addObject:self.sdkClassOrIntegrationEvidence
            ? @"D14 业务正向词命中，但当前类 / 祖先链存在 SDK 类指纹 → 豁免业务正向钳制"
            : @"D14 业务正向词硬闸门：总分钳制 ≤40"];
    }
    return reasons;
}

@end
