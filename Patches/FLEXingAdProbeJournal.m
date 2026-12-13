//
//  FLEXingAdProbeJournal.m
//  FlexPatch — 广告反事实探针 · 跨进程台账
//

#import "FLEXingAdProbeJournal.h"
#import <UIKit/UIKit.h>

static NSString * const kFLEXingAdProbeStateFile = @"com.github.devnoname120.flexing.adprobe.plist";

// 预算：单轮 3 次、每小时 6 次、每天 20 次冷启动。
// 依据：开屏广告普遍有「每天 N 次」的服务端频次上限，刷过头会得不到广告实例，
// 于是每次「没有广告」都被误判成「干预成功」——这比不跑更糟。
static const NSInteger kFLEXingAdProbeMaxColdPerRound = 3;
static const NSInteger kFLEXingAdProbeMaxColdPerHour  = 6;
static const NSInteger kFLEXingAdProbeMaxColdPerDay   = 20;
// 连续两次连鼓励意图都没有 → 判定供给枯竭，挂起 24 小时。
static const NSInteger kFLEXingAdProbeMaxNoSupplyStreak = 2;
static const NSTimeInterval kFLEXingAdProbeSuspendDuration = 24.0 * 60.0 * 60.0;

static NSString *FLEXingAdProbeDayKey(NSTimeInterval ts) {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        fmt.dateFormat = @"yyyyMMdd";
    });
    return [fmt stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]];
}

static NSString *FLEXingAdProbeHourKey(NSTimeInterval ts) {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        fmt.dateFormat = @"yyyyMMddHH";
    });
    return [fmt stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]];
}

static NSString *FLEXingAdProbeStatePath(void) {
    NSString *library = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    if (library.length == 0) return nil;
    return [[library stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:kFLEXingAdProbeStateFile];
}

static NSInteger FLEXingAdProbeInt(id value) {
    return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0;
}

@implementation FLEXingAdProbeJournal {
    NSMutableDictionary<NSString *, id> *_s;
    /// 读盘时结算出来的「上次没活到终点」，不落盘以外的副作用。
    BOOL _lastLaunchHung;
}

+ (instancetype)sharedJournal {
    static FLEXingAdProbeJournal *journal = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ journal = [FLEXingAdProbeJournal new]; });
    return journal;
}

+ (NSString *)filePath {
    return FLEXingAdProbeStatePath() ?: @"";
}

- (instancetype)init {
    if ((self = [super init])) {
        _s = [NSMutableDictionary dictionary];
        [self reloadFromDisk];
    }
    return self;
}

#pragma mark - 存盘

- (void)reloadFromDisk {
    NSString *path = FLEXingAdProbeStatePath();
    NSDictionary *disk = path.length > 0 ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    _s = [disk isKindOfClass:NSDictionary.class] ? [disk mutableCopy] : [NSMutableDictionary dictionary];

    // 崩溃闸结算：上次写了 pending 却没到 stable = 上次没活到观察终点。
    BOOL pending = [_s[@"launchPending"] boolValue];
    BOOL stable  = [_s[@"launchStable"] boolValue];
    _lastLaunchHung = pending && !stable;
    if (_lastLaunchHung) {
        _s[@"lastHungAt"] = @([NSDate date].timeIntervalSince1970);
        NSInteger idx = FLEXingAdProbeInt(_s[@"armIndex"]);
        if (idx >= 0) {
            [self noteStepResultAtIndex:idx state:FLEXingAdProbeStepStateCrashed note:@"上次启动未到观察终点"];
        }
        // 记一次，但不要在这里重复累计：pending 只在下次武装时重写。
        _s[@"launchPending"] = @NO;
    }
}

- (BOOL)save {
    NSString *path = FLEXingAdProbeStatePath();
    if (path.length == 0) return NO;
    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    _s[@"updatedAt"] = @([NSDate date].timeIntervalSince1970);
    return [_s writeToFile:path atomically:YES];
}

- (void)resetForBundle:(NSString *)bundleID {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    _s = [@{
        @"bundleID": bundleID ?: @"",
        @"stage": @(FLEXingAdProbeStageIdle),
        @"cursor": @(0),
        @"armIndex": @(-1),
        @"steps": @[],
        @"results": @{},
        @"baselinePresent": @NO,
        @"baselineChecked": @NO,
        @"verified": @0,
        @"giveup": @0,
        @"launchesRound": @0,
        @"dayKey": FLEXingAdProbeDayKey(now),
        @"launchesDay": @0,
        @"hourKey": FLEXingAdProbeHourKey(now),
        @"launchesHour": @0,
        @"noSupplyStreak": @0,
        @"suspendedUntil": @0,
        @"blacklist": @[],
        @"launchPending": @NO,
        @"launchStable": @NO,
        @"createdAt": @(now),
    } mutableCopy];
    _lastLaunchHung = NO;
    [self save];
}

#pragma mark - 阶段 / 计划

- (NSString *)bundleID {
    NSString *value = _s[@"bundleID"];
    return [value isKindOfClass:NSString.class] ? value : @"";
}

- (BOOL)bundleIDMatches {
    return self.bundleID.length > 0;
}

- (BOOL)bundleIDIs:(NSString *)bundleID {
    if (bundleID.length == 0) return NO;
    return [self.bundleID isEqualToString:bundleID];
}

- (FLEXingAdProbeStage)stage {
    return (FLEXingAdProbeStage)FLEXingAdProbeInt(_s[@"stage"]);
}

- (void)setStage:(FLEXingAdProbeStage)stage {
    _s[@"stage"] = @(stage);
}

- (NSInteger)cursor {
    return FLEXingAdProbeInt(_s[@"cursor"]);
}

- (void)setCursor:(NSInteger)cursor {
    _s[@"cursor"] = @(MAX(0, cursor));
}

- (NSInteger)armIndex {
    // 缺省 -1：没有显式武装就是「不装任何干预」，绝不退化成「装第一条」。
    return _s[@"armIndex"] ? FLEXingAdProbeInt(_s[@"armIndex"]) : -1;
}

- (void)setArmIndex:(NSInteger)armIndex {
    _s[@"armIndex"] = @(armIndex);
}

- (void)startNewRound {
    _s[@"cursor"] = @0;
    _s[@"armIndex"] = @(-1);
    _s[@"stage"] = @(FLEXingAdProbeStageBaseline);
    _s[@"baselinePresent"] = @NO;
    _s[@"baselineChecked"] = @NO;
    _s[@"noSupplyStreak"] = @0;
    _s[@"suspendedUntil"] = @0;
    _s[@"launchesRound"] = @0;
    // 新一轮必须从空计划开始：热探测会把自己的候选追加进来，
    // 留着上一轮的 steps 会让索引整体错位。
    _s[@"steps"] = @[];
    _s[@"results"] = [@{} mutableCopy];
    _s[@"startedAt"] = @([NSDate date].timeIntervalSince1970);
}

- (NSArray<NSDictionary<NSString *, id> *> *)steps {
    NSArray *steps = _s[@"steps"];
    return [steps isKindOfClass:NSArray.class] ? steps : @[];
}

- (void)setSteps:(NSArray<NSDictionary<NSString *, id> *> *)steps {
    _s[@"steps"] = steps ?: @[];
}

- (NSDictionary<NSString *, id> *)armedStep {
    NSInteger idx = self.armIndex;
    NSArray *steps = self.steps;
    if (idx < 0 || (NSUInteger)idx >= steps.count) return nil;
    id step = steps[(NSUInteger)idx];
    return [step isKindOfClass:NSDictionary.class] ? step : nil;
}

#pragma mark - 基线

- (BOOL)baselinePresent { return [_s[@"baselinePresent"] boolValue]; }
- (BOOL)baselineChecked { return [_s[@"baselineChecked"] boolValue]; }
- (void)setBaselinePresent:(BOOL)present {
    _s[@"baselinePresent"] = @(present);
    _s[@"baselineChecked"] = @YES;
    _s[@"baselineAt"] = @([NSDate date].timeIntervalSince1970);
}

#pragma mark - 结果

- (void)noteStepResultAtIndex:(NSInteger)index
                        state:(FLEXingAdProbeStepState)state
                         note:(NSString *)note {
    if (index < 0) return;
    NSMutableDictionary *results = [_s[@"results"] isKindOfClass:NSDictionary.class]
        ? [_s[@"results"] mutableCopy] : [NSMutableDictionary dictionary];
    results[[NSString stringWithFormat:@"%ld", (long)index]] = @{
        @"state": @(state),
        @"note": note ?: @"",
        @"at": @([NSDate date].timeIntervalSince1970),
    };
    _s[@"results"] = results;
}

- (NSDictionary *)resultAtIndex:(NSInteger)index {
    if (index < 0) return nil;
    NSDictionary *results = _s[@"results"];
    if (![results isKindOfClass:NSDictionary.class]) return nil;
    id r = results[[NSString stringWithFormat:@"%ld", (long)index]];
    return [r isKindOfClass:NSDictionary.class] ? r : nil;
}

- (NSInteger)verifiedCount { return FLEXingAdProbeInt(_s[@"verified"]); }
- (NSInteger)giveupCount { return FLEXingAdProbeInt(_s[@"giveup"]); }
- (void)noteVerified { _s[@"verified"] = @(self.verifiedCount + 1); }
- (void)noteGiveup { _s[@"giveup"] = @(self.giveupCount + 1); }

#pragma mark - 预算

- (void)_rollBudgetIfNeeded {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSString *dayKey = FLEXingAdProbeDayKey(now);
    NSString *hourKey = FLEXingAdProbeHourKey(now);
    if (![dayKey isEqualToString:(NSString *)(_s[@"dayKey"] ?: @"")]) {
        _s[@"dayKey"] = dayKey;
        _s[@"launchesDay"] = @0;
    }
    if (![hourKey isEqualToString:(NSString *)(_s[@"hourKey"] ?: @"")]) {
        _s[@"hourKey"] = hourKey;
        _s[@"launchesHour"] = @0;
    }
}

- (NSInteger)launchesToday {
    [self _rollBudgetIfNeeded];
    return FLEXingAdProbeInt(_s[@"launchesDay"]);
}

- (NSInteger)launchesThisHour {
    [self _rollBudgetIfNeeded];
    return FLEXingAdProbeInt(_s[@"launchesHour"]);
}

- (NSInteger)launchesThisRound { return FLEXingAdProbeInt(_s[@"launchesRound"]); }

- (BOOL)canSpendColdLaunch {
    if (self.isSuspended) return NO;
    if (self.launchesThisRound >= kFLEXingAdProbeMaxColdPerRound) return NO;
    if (self.launchesThisHour >= kFLEXingAdProbeMaxColdPerHour) return NO;
    if (self.launchesToday >= kFLEXingAdProbeMaxColdPerDay) return NO;
    return YES;
}

- (void)spendColdLaunch {
    _s[@"launchesRound"] = @(self.launchesThisRound + 1);
    _s[@"launchesHour"] = @(self.launchesThisHour + 1);
    _s[@"launchesDay"]  = @(self.launchesToday + 1);
    _s[@"lastColdAt"] = @([NSDate date].timeIntervalSince1970);
}

#pragma mark - 供给

- (NSInteger)noSupplyStreak { return FLEXingAdProbeInt(_s[@"noSupplyStreak"]); }

- (void)noteNoSupply {
    _s[@"noSupplyStreak"] = @(self.noSupplyStreak + 1);
    if (self.noSupplyStreak >= kFLEXingAdProbeMaxNoSupplyStreak) {
        _s[@"suspendedUntil"] = @([NSDate date].timeIntervalSince1970 + kFLEXingAdProbeSuspendDuration);
        _s[@"stage"] = @(FLEXingAdProbeStageSuspended);
        _s[@"suspendedReason"] = @"连续多次没有广告意图，判定供给枯竭";
    }
}

- (void)noteSupply { _s[@"noSupplyStreak"] = @0; }

- (BOOL)isSuspended {
    NSTimeInterval until = [_s[@"suspendedUntil"] doubleValue];
    return until > [NSDate date].timeIntervalSince1970;
}

#pragma mark - 熔断

- (NSArray<NSString *> *)blacklist {
    NSArray *list = _s[@"blacklist"];
    return [list isKindOfClass:NSArray.class] ? list : @[];
}

- (NSString *)_signatureForStep:(NSDictionary *)step {
    return [NSString stringWithFormat:@"%@|%@|%@|%@",
            step[@"kind"] ?: @"", step[@"cls"] ?: @"", step[@"sel"] ?: @"", step[@"value"] ?: @""];
}

- (BOOL)isStepBlacklisted:(NSDictionary<NSString *, id> *)step {
    if (![step isKindOfClass:NSDictionary.class]) return NO;
    return [self.blacklist containsObject:[self _signatureForStep:step]];
}

- (void)blacklistStep:(NSDictionary<NSString *, id> *)step reason:(NSString *)reason {
    NSString *sig = [self _signatureForStep:step];
    if (sig.length == 0) return;
    NSMutableArray *list = [self.blacklist mutableCopy];
    if (![list containsObject:sig]) [list addObject:sig];
    _s[@"blacklist"] = list;
    _s[@"blacklistReason"] = reason ?: @"";
}

#pragma mark - 崩溃闸

- (void)markLaunchPending {
    _s[@"launchPending"] = @YES;
    _s[@"launchStable"] = @NO;
    _s[@"armedAt"] = @([NSDate date].timeIntervalSince1970);
    [self save];
}

- (void)markLaunchStable {
    _s[@"launchPending"] = @NO;
    _s[@"launchStable"] = @YES;
    [self save];
}

- (BOOL)lastLaunchHung { return _lastLaunchHung; }

#pragma mark - 文案

- (NSString *)statusText {
    NSArray<NSString *> *stageNames = @[@"空闲", @"基线确认", @"逐条试干预",
                                       @"复现确认", @"必要性确认", @"已完成", @"已挂起"];
    NSInteger idx = (NSInteger)self.stage;
    NSString *stage = (idx >= 0 && (NSUInteger)idx < stageNames.count) ? stageNames[(NSUInteger)idx] : @"?";
    NSArray<NSString *> *stateNames = @[@"待试", @"失败", @"成功", @"崩溃", @"脏"];
    NSInteger passed = 0, failed = 0;
    for (NSInteger i = 0; i < (NSInteger)self.steps.count; i++) {
        NSDictionary *r = [self resultAtIndex:i];
        NSInteger st = r ? FLEXingAdProbeInt(r[@"state"]) : 0;
        if (st == FLEXingAdProbeStepStateSucceeded) passed++;
        else if (st == FLEXingAdProbeStepStateFailed) failed++;
    }
    NSString *arm = self.armIndex >= 0
        ? [NSString stringWithFormat:@"#%ld", (long)self.armIndex]
        : @"无";
    (void)stateNames;
    return [NSString stringWithFormat:@"%@ · 游标 %ld/%lu · 本次装 %@ · 已证 %ld 已否 %ld · 冷启动 今日 %ld 本小时 %ld",
            stage, (long)self.cursor, (unsigned long)self.steps.count, arm,
            (long)passed, (long)failed,
            (long)self.launchesToday, (long)self.launchesThisHour];
}

- (NSDictionary<NSString *, id> *)summary {
    NSMutableArray *rows = [NSMutableArray array];
    NSArray<NSString *> *stateNames = @[@"待试", @"失败", @"成功", @"崩溃", @"脏"];
    for (NSInteger i = 0; i < (NSInteger)self.steps.count; i++) {
        NSDictionary *step = self.steps[(NSUInteger)i];
        NSDictionary *r = [self resultAtIndex:i];
        NSInteger st = r ? FLEXingAdProbeInt(r[@"state"]) : 0;
        NSString *state = (st >= 0 && (NSUInteger)st < stateNames.count) ? stateNames[(NSUInteger)st] : @"?";
        [rows addObject:@{
            @"index": @(i),
            @"title": step[@"title"] ?: @"",
            @"detail": step[@"detail"] ?: @"",
            @"state": state,
            @"note": r[@"note"] ?: @"",
            @"armed": @(self.armIndex == i),
        }];
    }
    return @{
        @"stage": @(self.stage),
        @"status": [self statusText],
        @"rows": rows,
        @"baselinePresent": @(self.baselinePresent),
        @"baselineChecked": @(self.baselineChecked),
        @"verified": @(self.verifiedCount),
        @"giveup": @(self.giveupCount),
        @"blacklist": self.blacklist,
        @"lastLaunchHung": @(_lastLaunchHung),
        @"launchesThisRound": @(self.launchesThisRound),
        @"launchesThisHour": @(self.launchesThisHour),
        @"launchesThisDay": @(self.launchesToday),
        @"noSupplyStreak": @(self.noSupplyStreak),
        @"suspended": @(self.isSuspended),
    };
}

- (NSString *)reportText {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"台账：%@\n", [FLEXingAdProbeJournal filePath]];
    [out appendFormat:@"bundle：%@\n", _s[@"bundleID"] ?: @"-"];
    [out appendFormat:@"状态：%@\n", [self statusText]];
    [out appendFormat:@"基线：%@（看到开屏＝%@）\n",
        self.baselineChecked ? @"已确认" : @"未确认",
        self.baselinePresent ? @"是" : @"否"];
    [out appendFormat:@"预算：单轮 %ld/3 · 本小时 %ld/6 · 今日 %ld/20\n",
        (long)self.launchesThisRound, (long)self.launchesThisHour, (long)self.launchesToday];
    [out appendFormat:@"供给：连续无意图 %ld 次%@\n", (long)self.noSupplyStreak,
        self.isSuspended ? @"（已挂起）" : @""];
    [out appendFormat:@"上限：已证 %ld · 已放弃 %ld\n\n候选：\n", (long)self.verifiedCount, (long)self.giveupCount];
    NSArray *rows = [self summary][@"rows"];
    for (NSDictionary *row in rows) {
        [out appendFormat:@"  [%@]%@ %@", row[@"state"],
            [row[@"armed"] boolValue] ? @"←本次" : @"      ", row[@"title"]];
        NSString *note = row[@"note"];
        if (note.length > 0) [out appendFormat:@"（%@）", note];
        [out appendString:@"\n"];
    }
    if (self.blacklist.count > 0) {
        [out appendString:@"\n黑名单：\n"];
        for (NSString *sig in self.blacklist) [out appendFormat:@"  %@\n", sig];
    }
    return out;
}

@end
