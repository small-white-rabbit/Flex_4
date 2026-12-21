//
//  FLEXingInjectionDiagnosticsViewController.m
//  FLEXingManager
//
//  2.3.61：只改读侧——解析各 App 容器里的启动 trace，按「每次冷启动一条结果」展示；
//    写入侧在旧 launch.summary 之外追加机器可读的 launch.result 行，读取优先 launch.result，
//    没有时回退解析旧 launch.summary 中文长句。
//  2.3.64/2.3.65：列表行改为单行排版——时间（精确到秒）· App · 状态 · 成功数/总数 同一排，
//    如「14:05:32 高德地图 注入成功 3/3」；状态与计数用不同颜色区分；
//    点开看 L1/L2-L3 分项数字 + 本次启动的步骤时间线。
//

#import "FLEXingInjectionDiagnosticsViewController.h"
#import "FLEXingDesignSystem.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingNoticePanel.h"
#import <UIKit/UIKit.h>

static NSString * const FLEXingDiagCategorySuccess = @"success";
static NSString * const FLEXingDiagCategorySkipped = @"skipped";
static NSString * const FLEXingDiagCategoryInterrupted = @"interrupted";

#pragma mark - 时间与格式

static NSDateFormatter *FLEXingDiagTraceDateFormatter(void) {
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [NSDateFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"MM-dd HH:mm:ss.SSS";
    });
    return formatter;
}

/// trace 的时间只有「月-日 时:分:秒.毫秒」（没有年份）。补上当前年份：
/// 补完后若比现在晚超过一天（跨年时读到 12-31 的旧记录），回退一年。
static NSDate *FLEXingDiagParseTraceDate(NSString *timeText) {
    if (timeText.length == 0) return nil;
    NSDate *raw = [FLEXingDiagTraceDateFormatter() dateFromString:timeText];
    if (!raw) return nil;
    NSCalendar *calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    calendar.timeZone = [NSTimeZone localTimeZone];
    NSDateComponents *nowYear = [calendar components:NSCalendarUnitYear fromDate:[NSDate date]];
    NSDateComponents *parts = [calendar components:(NSCalendarUnitMonth | NSCalendarUnitDay |
                                                    NSCalendarUnitHour | NSCalendarUnitMinute |
                                                    NSCalendarUnitSecond)
                                         fromDate:raw];
    parts.year = nowYear.year;
    parts.timeZone = [NSTimeZone localTimeZone];
    NSDate *fixed = [calendar dateFromComponents:parts];
    if (!fixed) return raw;
    if ([fixed timeIntervalSinceNow] > 24 * 60 * 60) {
        parts.year = nowYear.year - 1;
        NSDate *previousYear = [calendar dateFromComponents:parts];
        if (previousYear) fixed = previousYear;
    }
    return fixed;
}

/// 2.3.64：列表时间精确到秒（HH:mm:ss），trace 本身带毫秒但列表只展示到秒。
static NSString *FLEXingDiagClockLabel(NSDate *date) {
    if (![date isKindOfClass:NSDate.class]) return @"--:--:--";
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"HH:mm:ss";
    return [formatter stringFromDate:date] ?: @"--:--:--";
}

static NSString *FLEXingDiagDayTitle(NSDate *date) {
    if (![date isKindOfClass:NSDate.class]) return @"未知时间";
    NSCalendar *calendar = [NSCalendar currentCalendar];
    if ([calendar isDateInToday:date]) return @"今天";
    if ([calendar isDateInYesterday:date]) return @"昨天";
    NSDateComponents *nowYear = [calendar components:NSCalendarUnitYear fromDate:[NSDate date]];
    NSDateComponents *dateYear = [calendar components:NSCalendarUnitYear fromDate:date];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = (nowYear.year == dateYear.year) ? @"MM-dd" : @"yyyy-MM-dd";
    return [formatter stringFromDate:date] ?: @"更早";
}

static NSString *FLEXingDiagAppNameForBundle(NSString *bundleIdentifier) {
    static NSMutableDictionary<NSString *, NSString *> *cache = nil;
    static NSObject *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
        lock = [NSObject new];
    });
    if (bundleIdentifier.length == 0) return @"未知 App";
    @synchronized (lock) {
        NSString *cached = cache[bundleIdentifier];
        if (cached.length) return cached;
    }
    NSString *name = bundleIdentifier;
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (proxyClass) {
        SEL proxySelector = NSSelectorFromString(@"applicationProxyForIdentifier:");
        if ([proxyClass respondsToSelector:proxySelector]) {
            id proxy = [proxyClass performSelector:proxySelector withObject:bundleIdentifier];
            SEL nameSelector = NSSelectorFromString(@"localizedName");
            if ([proxy respondsToSelector:nameSelector]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                id value = [proxy performSelector:nameSelector];
#pragma clang diagnostic pop
                if ([value isKindOfClass:NSString.class] && [value length] > 0) name = value;
            }
        }
    }
    @synchronized (lock) {
        cache[bundleIdentifier] = name;
    }
    return name;
}

#pragma mark - trace 行解析

/// 行格式：MM-dd HH:mm:ss.SSS | pid=xxx | bundle=xxx | proc=xxx | event | detail（detail 可能含 " | "）
static NSDictionary *FLEXingDiagParseTraceLine(NSString *line) {
    if (line.length == 0) return nil;
    NSRange firstSeparator = [line rangeOfString:@" | "];
    if (firstSeparator.location == NSNotFound) return nil;
    NSArray<NSString *> *parts = [line componentsSeparatedByString:@" | "];
    if (parts.count < 5) return nil;
    NSString *timeText = parts[0];
    NSDate *date = FLEXingDiagParseTraceDate(timeText);
    if (!date) return nil;   // 过滤 "--- path ---" 等非 trace 行

    NSString *pid = @"", *bundle = @"", *proc = @"";
    for (NSUInteger i = 1; i < 4 && i < parts.count; i++) {
        NSString *segment = parts[i];
        if ([segment hasPrefix:@"pid="]) pid = [segment substringFromIndex:4];
        else if ([segment hasPrefix:@"bundle="]) bundle = [segment substringFromIndex:7];
        else if ([segment hasPrefix:@"proc="]) proc = [segment substringFromIndex:5];
    }
    NSString *event = parts[4];
    NSString *detail = parts.count > 5
        ? [[parts subarrayWithRange:NSMakeRange(5, parts.count - 5)] componentsJoinedByString:@" | "]
        : @"";
    return @{
        @"time": timeText,
        @"date": date,
        @"pid": pid,
        @"bundle": bundle,
        @"proc": proc,
        @"event": event ?: @"",
        @"detail": detail ?: @"",
    };
}

static NSString *FLEXingDiagExtractToken(NSString *detail, NSString *prefix) {
    if (detail.length == 0 || prefix.length == 0) return nil;
    NSArray<NSString *> *tokens = [detail componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    for (NSString *token in tokens) {
        if ([token hasPrefix:prefix]) {
            NSString *value = [token substringFromIndex:prefix.length];
            if (value.length) return value;
        }
    }
    return nil;
}

static NSDictionary<NSString *, NSString *> *FLEXingDiagParseKeyValues(NSString *detail) {
    NSMutableDictionary<NSString *, NSString *> *values = [NSMutableDictionary dictionary];
    NSArray<NSString *> *tokens = [detail componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    for (NSString *token in tokens) {
        NSRange equals = [token rangeOfString:@"="];
        if (equals.location == NSNotFound || equals.location == 0) continue;
        values[[token substringToIndex:equals.location]] = [token substringFromIndex:equals.location + 1];
    }
    return values;
}

static NSInteger FLEXingDiagFirstInteger(NSString *text, NSString *pattern) {
    if (text.length == 0 || pattern.length == 0) return 0;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    NSTextCheckingResult *match = [regex firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (!match || match.numberOfRanges < 2) return 0;
    NSRange range = [match rangeAtIndex:1];
    if (range.location == NSNotFound) return 0;
    return [[text substringWithRange:range] integerValue];
}

#pragma mark - 会话归组、结论判定

static NSMutableDictionary *FLEXingDiagNewSession(NSDictionary *row, NSString *launchID) {
    NSMutableDictionary *session = [@{
        @"bundle": row[@"bundle"] ?: @"",
        @"pid": row[@"pid"] ?: @"",
        @"proc": row[@"proc"] ?: @"",
        @"date": row[@"date"] ?: [NSDate date],
        @"time": row[@"time"] ?: @"",
        @"events": [NSMutableArray array],
        @"summary": @"",
    } mutableCopy];
    if (launchID.length) session[@"launchID"] = launchID;
    return session;
}

/// 把各文件文本段解析成启动会话数组（按文件顺序配对；旧日志没有 launch= 时按 ctor.reached 顺序）。
static NSArray<NSDictionary *> *FLEXingDiagBuildSessions(NSArray<NSString *> *snippets) {
    NSMutableArray<NSMutableDictionary *> *all = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableDictionary *> *byLaunchKey = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *seenFiles = [NSMutableSet set];
    NSMutableSet<NSString *> *seenLines = [NSMutableSet set];

    for (NSString *snippet in snippets) {
        if (![snippet isKindOfClass:NSString.class]) continue;
        NSArray<NSString *> *lines = [snippet componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        if (lines.count == 0) continue;
        NSString *header = lines.firstObject ?: @"";
        if ([header hasPrefix:@"--- "]) {
            if ([seenFiles containsObject:header]) continue;   // 多候选路径指向同一容器：整段跳过
            [seenFiles addObject:header];
        }

        NSMutableDictionary *current = nil;   // 当前 ctor.reached 建立的会话（每个文件独立重置）
        NSMutableDictionary *orphanSummary = nil;   // 裁剪丢了 ctor.reached 时，紧邻的 summary 先成条；同 App 的 launch.result 到达后并入它
        for (NSString *line in lines) {
            NSDictionary *row = FLEXingDiagParseTraceLine(line);
            if (!row) continue;
            NSString *event = row[@"event"] ?: @"";
            NSString *detail = row[@"detail"] ?: @"";
            // 2.3.63：裁剪标记行不是启动步骤，也不归属任何一次启动会话
            if ([event isEqualToString:@"trace.trimmed"]) continue;
            NSString *lineKey = [NSString stringWithFormat:@"%@|%@|%@|%@|%@",
                                 row[@"bundle"] ?: @"", row[@"time"] ?: @"", row[@"pid"] ?: @"", event, detail];
            if ([seenLines containsObject:lineKey]) continue;   // 同一行被重复读到
            [seenLines addObject:lineKey];

            NSString *launchID = FLEXingDiagExtractToken(detail, @"launch=");
            NSString *launchKey = launchID.length
                ? [NSString stringWithFormat:@"%@|%@", row[@"bundle"] ?: @"", launchID]
                : nil;
            NSMutableDictionary *session = nil;

            if ([event isEqualToString:@"ctor.reached"]) {
                orphanSummary = nil;
                if (launchKey && byLaunchKey[launchKey]) {
                    session = byLaunchKey[launchKey];
                    session[@"date"] = row[@"date"] ?: session[@"date"];
                    session[@"time"] = row[@"time"] ?: @"";
                    if ([session[@"pid"] length] == 0) session[@"pid"] = row[@"pid"] ?: @"";
                    if ([session[@"proc"] length] == 0) session[@"proc"] = row[@"proc"] ?: @"";
                } else {
                    session = FLEXingDiagNewSession(row, launchID);
                    if (launchKey) byLaunchKey[launchKey] = session;
                    [all addObject:session];
                }
                current = session;
            } else if (launchKey) {
                session = byLaunchKey[launchKey];
                if (!session && [event isEqualToString:@"launch.result"] && orphanSummary &&
                    [orphanSummary[@"bundle"] isEqualToString:(row[@"bundle"] ?: @"")] &&
                    [orphanSummary[@"pid"] isEqualToString:(row[@"pid"] ?: @"")]) {
                    // 同一次启动：裁剪后只剩 summary + result，用 result 的启动标识补全这一条
                    session = orphanSummary;
                    session[@"launchID"] = launchID;
                    byLaunchKey[launchKey] = session;
                    orphanSummary = nil;
                }
                if (!session) {
                    // 裁剪丢掉了本次 ctor.reached，但 launch.result / summary 带启动标识：仍恢复为一条记录
                    session = FLEXingDiagNewSession(row, launchID);
                    session[@"partial"] = @YES;
                    byLaunchKey[launchKey] = session;
                    [all addObject:session];
                }
            } else {
                BOOL sameBundle = current &&
                    ([current[@"bundle"] length] == 0 || [current[@"bundle"] isEqualToString:row[@"bundle"]]);
                if (sameBundle) {
                    session = current;
                } else if ([event isEqualToString:@"launch.summary"] || [event isEqualToString:@"launch.result"]) {
                    // 旧日志被裁剪丢了 ctor.reached：孤儿 summary/result 单独成条，不丢记录
                    session = FLEXingDiagNewSession(row, nil);
                    session[@"partial"] = @YES;
                    [all addObject:session];
                    if ([event isEqualToString:@"launch.summary"]) orphanSummary = session;
                }
            }
            if (!session) continue;

            if (![session[@"launchID"] length] && launchID.length) session[@"launchID"] = launchID;
            NSMutableArray *events = session[@"events"];
            if (events.count < 400) {
                [events addObject:@{
                    @"time": row[@"time"] ?: @"",
                    @"date": row[@"date"] ?: [NSDate date],
                    @"event": event,
                    @"detail": detail,
                }];
            }
            if ([event isEqualToString:@"launch.summary"]) {
                session[@"summary"] = detail;
            } else if ([event isEqualToString:@"launch.result"]) {
                session[@"result"] = FLEXingDiagParseKeyValues(detail);
            }
        }
    }

    // 去重：同一启动标识只保留一条；无标识的旧日志按内容指纹去重
    NSMutableArray<NSDictionary *> *unique = [NSMutableArray array];
    NSMutableSet<NSString *> *dedupKeys = [NSMutableSet set];
    for (NSDictionary *session in all) {
        NSString *dedupKey = nil;
        if ([session[@"launchID"] length]) {
            dedupKey = [NSString stringWithFormat:@"id:%@|%@", session[@"bundle"] ?: @"", session[@"launchID"]];
        } else {
            dedupKey = [NSString stringWithFormat:@"k:%@|%@|%@|%@",
                        session[@"bundle"] ?: @"", session[@"time"] ?: @"",
                        session[@"summary"] ?: @"", session[@"result"] ?: @""];
        }
        if ([dedupKeys containsObject:dedupKey]) continue;
        [dedupKeys addObject:dedupKey];
        [unique addObject:session];
    }
    return unique;
}

static void FLEXingDiagClassifySession(NSMutableDictionary *session) {
    NSDictionary *result = [session[@"result"] isKindOfClass:NSDictionary.class] ? session[@"result"] : nil;
    NSString *summary = [session[@"summary"] isKindOfClass:NSString.class] ? session[@"summary"] : @"";
    NSString *status = nil;
    NSInteger rules = 0, l1Ok = 0, l1Fail = 0, l2l3 = 0;
    BOOL adskip = NO;

    if (result.count > 0) {
        status = result[@"status"];
        rules = [result[@"rules"] integerValue];
        l1Ok = [result[@"l1_ok"] integerValue];
        l1Fail = [result[@"l1_fail"] integerValue];
        l2l3 = [result[@"l2l3"] integerValue];
        adskip = [result[@"adskip"] integerValue] != 0;
    }

    BOOL fromLegacySummary = NO;
    if (status.length == 0) {
        // 旧日志回退：按 launch.summary 中文文案判定
        fromLegacySummary = YES;
        if ([summary hasPrefix:@"注入成功"]) {
            if ([summary containsString:@"仅启用开屏备用跳过"] || [summary containsString:@"仅备用跳过"]) {
                status = @"adskip";
                adskip = YES;
            } else {
                status = @"ok";
            }
        } else if ([summary hasPrefix:@"已暂停"]) {
            status = @"safemode";
        } else if ([summary hasPrefix:@"已跳过"]) {
            if ([summary containsString:@"管理 App 自身"]) status = @"manager";
            else if ([summary containsString:@"非 UI 进程"]) status = @"non_ui";
            else if ([summary containsString:@"未在「应用加载」"]) status = @"unauthorized";
            else if ([summary containsString:@"未启用 FLEX"]) status = @"not_enabled";
            else status = @"skipped";
        } else if (summary.length == 0) {
            status = @"interrupted";
        } else {
            status = @"skipped";
        }
    }

    if (fromLegacySummary && [status isEqualToString:@"ok"] && ![summary containsString:@"暂无启用规则"]) {
        rules = FLEXingDiagFirstInteger(summary, @"(\\d+)\\s*条规则");
        l1Ok = FLEXingDiagFirstInteger(summary, @"L1\\s*成功\\s*(\\d+)");
        l1Fail = FLEXingDiagFirstInteger(summary, @"未装上\\s*(\\d+)");
        l2l3 = FLEXingDiagFirstInteger(summary, @"L2-L3\\s*注册\\s*(\\d+)");
    }

    NSString *category = FLEXingDiagCategorySkipped;
    NSString *headline = @"已跳过";
    if ([status isEqualToString:@"ok"]) {
        category = FLEXingDiagCategorySuccess;
        if (rules > 0) {
            headline = [NSString stringWithFormat:@"注入成功 · 规则 %ld 条", (long)rules];
            if (l1Fail > 0) headline = [headline stringByAppendingFormat:@"（%ld 条未装上）", (long)l1Fail];
        } else {
            headline = @"注入成功 · 暂无启用规则";
        }
    } else if ([status isEqualToString:@"adskip"]) {
        category = FLEXingDiagCategorySuccess;
        headline = rules > 0
            ? [NSString stringWithFormat:@"注入成功 · 仅开屏备用跳过 · 规则 %ld 条", (long)rules]
            : @"注入成功 · 仅开屏备用跳过";
    } else if ([status isEqualToString:@"interrupted"]) {
        category = FLEXingDiagCategoryInterrupted;
        headline = @"注入中断 · 未给出结论";
    } else if ([status isEqualToString:@"unauthorized"]) {
        headline = @"已跳过 · 未授权（去广告 / Hook 规则）";
    } else if ([status isEqualToString:@"safemode"]) {
        headline = @"已暂停 · 安全模式";
    } else if ([status isEqualToString:@"not_enabled"]) {
        headline = @"已跳过 · 未启用";
    } else if ([status isEqualToString:@"non_ui"]) {
        headline = @"已跳过 · 非 UI 进程";
    } else if ([status isEqualToString:@"manager"]) {
        headline = @"已跳过 · 管理 App 自身";
    }

    session[@"status"] = status.length ? status : @"unknown";
    session[@"category"] = category;
    session[@"headline"] = headline;
    session[@"rules"] = @(rules);
    session[@"l1Ok"] = @(l1Ok);
    session[@"l1Fail"] = @(l1Fail);
    session[@"l2l3"] = @(l2l3);
    session[@"adskip"] = @(adskip ? 1 : 0);
}

/// 解析 + 判定 + 补 App 名，并按时间全局倒序（跨 App 不再按容器路径顺序）。
static NSArray<NSDictionary *> *FLEXingDiagFinalizeSessions(NSArray<NSDictionary *> *rawSessions) {
    NSMutableArray<NSMutableDictionary *> *sessions = [NSMutableArray array];
    for (NSDictionary *raw in rawSessions) {
        NSMutableDictionary *session = [raw mutableCopy];
        FLEXingDiagClassifySession(session);
        NSString *bundle = session[@"bundle"] ?: @"";
        NSString *appName = FLEXingDiagAppNameForBundle(bundle);
        if (([appName isEqualToString:bundle] || appName.length == 0) &&
            [session[@"proc"] isKindOfClass:NSString.class] && [session[@"proc"] length] > 0 &&
            ![session[@"proc"] isEqualToString:@"(none)"]) {
            appName = session[@"proc"];
        }
        session[@"appName"] = appName.length ? appName : @"未知 App";
        [sessions addObject:session];
    }
    [sessions sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSDate *dateA = [a[@"date"] isKindOfClass:NSDate.class] ? a[@"date"] : [NSDate distantPast];
        NSDate *dateB = [b[@"date"] isKindOfClass:NSDate.class] ? b[@"date"] : [NSDate distantPast];
        NSComparisonResult result = [dateB compare:dateA];   // 新的在前
        if (result != NSOrderedSame) return result;
        return [(NSString *)a[@"bundle"] compare:(NSString *)b[@"bundle"]];
    }];
    return sessions;
}

static NSString *FLEXingDiagDetailTextForSession(NSDictionary *session) {
    NSMutableString *out = [NSMutableString string];
    NSString *bundle = session[@"bundle"] ?: @"";
    NSString *appName = session[@"appName"] ?: bundle;
    NSDate *date = session[@"date"];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *fullTime = [date isKindOfClass:NSDate.class] ? [formatter stringFromDate:date] : @"未知时间";
    NSString *timeText = session[@"time"] ?: @"";

    [out appendFormat:@"时间：%@（trace 记录 %@）\n", fullTime, timeText.length ? timeText : @"—"];
    [out appendFormat:@"App：%@（%@）\n", appName, bundle.length ? bundle : @"未知 bundle"];
    [out appendFormat:@"进程：%@（pid=%@）\n", session[@"proc"] ?: @"—", session[@"pid"] ?: @"—"];
    [out appendFormat:@"结论：%@\n", session[@"headline"] ?: @""];

    NSInteger rules = [session[@"rules"] integerValue];
    NSInteger l1Ok = [session[@"l1Ok"] integerValue];
    NSInteger l1Fail = [session[@"l1Fail"] integerValue];
    NSInteger l2l3 = [session[@"l2l3"] integerValue];
    if (rules > 0 || l1Ok > 0 || l1Fail > 0 || l2l3 > 0) {
        [out appendFormat:@"规则：启用 %ld 条 · L1 成功 %ld · L1 未装上 %ld · L2-L3 注册 %ld\n",
            (long)rules, (long)l1Ok, (long)l1Fail, (long)l2l3];
    } else if ([session[@"status"] isEqualToString:@"ok"]) {
        [out appendString:@"规则：启用 0 条（暂无启用规则，保存规则后会热重载）\n"];
    }
    if ([session[@"adskip"] integerValue] != 0) {
        [out appendString:@"开屏处理：仅备用跳过（未加载规则）\n"];
    }
    if ([session[@"partial"] boolValue]) {
        [out appendString:@"注意：本次 trace 曾被裁剪，部分步骤可能缺失。\n"];
    }

    [out appendString:@"\n── 本次启动步骤 ──\n"];
    NSArray<NSDictionary *> *events = [session[@"events"] isKindOfClass:NSArray.class] ? session[@"events"] : @[];
    NSDictionary *firstEvent = events.firstObject;
    NSDate *firstDate = [firstEvent[@"date"] isKindOfClass:NSDate.class] ? firstEvent[@"date"] : date;
    for (NSDictionary *event in events) {
        NSDate *eventDate = event[@"date"];
        NSTimeInterval offset = ([firstDate isKindOfClass:NSDate.class] && [eventDate isKindOfClass:NSDate.class])
            ? [eventDate timeIntervalSinceDate:firstDate] : 0;
        NSString *detail = event[@"detail"] ?: @"";
        [out appendFormat:@"%+8.3fs  %@", offset, event[@"event"] ?: @""];
        if (detail.length) [out appendFormat:@"  %@", detail];
        [out appendString:@"\n"];
    }
    if (events.count == 0) {
        [out appendString:@"（无步骤记录：trace 可能已被裁剪或清空）\n"];
    }
    return out;
}

#pragma mark - 详情页（单次启动 / 排查信息）

@interface FLEXingLaunchDetailViewController : UIViewController
- (instancetype)initWithSession:(NSDictionary *)session;
@end

@implementation FLEXingLaunchDetailViewController {
    NSDictionary *_session;
    UITextView *_textView;
}

- (instancetype)initWithSession:(NSDictionary *)session {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _session = [session copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = _session[@"appName"] ?: @"启动详情";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"复制" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(copyDetail)];

    UITextView *textView = [[UITextView alloc] initWithFrame:CGRectZero];
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    textView.editable = NO;
    textView.selectable = YES;
    textView.alwaysBounceVertical = YES;
    textView.font = [UIFont fontWithName:@"Menlo" size:11] ?: [UIFont systemFontOfSize:11];
    textView.backgroundColor = UIColor.systemBackgroundColor;
    textView.textColor = UIColor.labelColor;
    textView.textContainerInset = UIEdgeInsetsMake(12, 12, 24, 12);
    textView.text = FLEXingDiagDetailTextForSession(_session);
    [self.view addSubview:textView];
    _textView = textView;

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [textView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
}

- (void)copyDetail {
    UIPasteboard.generalPasteboard.string = _textView.text ?: @"";
    FLEXingShowNotice(@"已复制", @"本次启动的结论与步骤已复制到剪贴板。");
}

@end

@interface FLEXingDiagnosticsInfoViewController : UIViewController
@end

@implementation FLEXingDiagnosticsInfoViewController {
    UITextView *_textView;
    BOOL _loading;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"排查信息";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"复制" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(copyInfo)];

    UITextView *textView = [[UITextView alloc] initWithFrame:CGRectZero];
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    textView.editable = NO;
    textView.selectable = YES;
    textView.alwaysBounceVertical = YES;
    textView.font = [UIFont fontWithName:@"Menlo" size:10] ?: [UIFont systemFontOfSize:10];
    textView.backgroundColor = UIColor.systemBackgroundColor;
    textView.textColor = UIColor.labelColor;
    textView.textContainerInset = UIEdgeInsetsMake(12, 12, 24, 12);
    textView.text = @"正在读取原始日志与路径自检…";
    [self.view addSubview:textView];
    _textView = textView;

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [textView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self loadInfo];
}

- (void)loadInfo {
    if (_loading) return;
    _loading = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *report = FLEXingLaunchTraceWriteTestReport() ?: @"（自检不可用）";
        NSArray<NSString *> *snippets = FLEXingLaunchTraceFileSnippets();
        NSInteger sessionCount = (NSInteger)FLEXingDiagFinalizeSessions(FLEXingDiagBuildSessions(snippets)).count;

        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSCharacterSet *newlines = [NSCharacterSet newlineCharacterSet];
        NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
        unsigned long long totalSize = 0;
        for (NSString *snippet in snippets) {
            if (![snippet isKindOfClass:NSString.class]) continue;
            NSString *path = @"(未知路径)";
            NSString *body = snippet;
            NSRange headerEnd = [snippet rangeOfString:@" ---\n"];
            if ([snippet hasPrefix:@"--- "] && headerEnd.location != NSNotFound) {
                path = [snippet substringWithRange:NSMakeRange(4, headerEnd.location - 4)];
                body = [snippet substringFromIndex:NSMaxRange(headerEnd)];
            }
            NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil];
            unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
            totalSize += size;
            NSDate *modified = [attributes[NSFileModificationDate] isKindOfClass:NSDate.class]
                ? attributes[NSFileModificationDate] : [NSDate distantPast];
            [files addObject:@{
                @"path": path,
                @"body": body ?: @"",
                @"size": @(size),
                @"modified": modified,
            }];
        }
        [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [b[@"modified"] compare:a[@"modified"]];
        }];

        NSDateFormatter *formatter = [NSDateFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";

        NSMutableString *out = [NSMutableString string];
        [out appendFormat:@"刷新时间：%@\n", [formatter stringFromDate:[NSDate date]]];

        [out appendString:@"\n【一、概览】\n"];
        [out appendFormat:@"启动记录（识别出的启动会话）：%ld 条\n", (long)sessionCount];
        [out appendFormat:@"trace 文件：%lu 个 · 合计 %.1f KB（每文件只读末尾 64KB 用于解析）\n",
         (unsigned long)files.count, (double)totalSize / 1024.0];
        [out appendString:@"启动 trace 恒开，无需开关；单文件超 400 行或 256KB 自动裁剪并保留最近 300 行，且只保留最近 7 天的启动记录。\n"];

        [out appendString:@"\n【二、路径自检】\n"];
        [out appendString:report];

        [out appendString:@"\n【三、trace 文件（按修改时间倒序）】\n"];
        if (files.count == 0) {
            [out appendString:@"（没有任何 trace 文件：目标 App 冷启动过才会产生）\n"];
        } else {
            for (NSDictionary *file in files) {
                [out appendFormat:@"· %@ · %.1f KB\n  %@\n",
                 [formatter stringFromDate:file[@"modified"]],
                 [file[@"size"] doubleValue] / 1024.0,
                 file[@"path"]];
            }
        }

        // 原始日志只展示最近 3 个文件的末尾 30 行：避免整屏倾泻，完整内容仍在各文件里。
        [out appendString:@"\n【四、原始日志（最近 3 个文件 · 每个末尾 30 行）】\n"];
        if (files.count == 0) {
            [out appendString:@"（无）\n"];
        }
        NSUInteger shown = 0;
        for (NSDictionary *file in files) {
            if (shown >= 3) break;
            NSArray<NSString *> *lines = [file[@"body"] componentsSeparatedByCharactersInSet:newlines];
            NSMutableArray<NSString *> *nonEmpty = [NSMutableArray array];
            for (NSString *line in lines) {
                if (line.length) [nonEmpty addObject:line];
            }
            if (nonEmpty.count == 0) continue;
            NSInteger take = (NSInteger)MIN((NSUInteger)30, nonEmpty.count);
            [out appendFormat:@"--- %@（末尾 %ld 行）---\n", file[@"path"], (long)take];
            for (NSInteger i = (NSInteger)nonEmpty.count - take; i < (NSInteger)nonEmpty.count; i++) {
                [out appendFormat:@"%@\n", nonEmpty[(NSUInteger)i]];
            }
            shown++;
        }
        if (files.count > 3) {
            [out appendFormat:@"\n（其余 %lu 个文件省略，完整日志见对应路径）\n", (unsigned long)(files.count - 3)];
        }
        [out appendFormat:@"\n【日志位置】\n共享路径：%@\n/tmp/com.github.devnoname120.flexing.launchtrace.log\n各 App 容器：Library/Preferences/com.github.devnoname120.flexing.launchtrace.log（兜底 tmp/）\n",
            FLEXingLaunchTracePath() ?: @"(未知)"];

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_loading = NO;
            strongSelf->_textView.text = out;
        });
    });
}

- (void)copyInfo {
    UIPasteboard.generalPasteboard.string = _textView.text ?: @"";
    FLEXingShowNotice(@"已复制", @"排查信息已复制到剪贴板。");
}

@end

#pragma mark - 启动结果行（时间到秒 · App · 状态 · 成功数/总数 同一排）

/// 2.3.65：单行排版再优化——
///   [14:05:32]  [高德地图]  [注入成功 3/3]        ›
/// · 时间等宽数字 13pt 次要色，固定不压缩；
/// · App 名 16pt 半粗体，压缩阻力高于状态：宁可截断状态尾部，也不让 App 名消失；
/// · 状态 14pt：成功绿 / 中断橙 / 跳过灰；规则进度压成「成功数/总数」——
///   成功数加粗着色（全部装上为绿、有未装上为橙），"/总数" 用次要色弱化；
/// · 不用 stack view 拉伸：按 leading 链 + 固定 8pt 间距紧挨排布，尾部留弹性空白，
///   不会再出现 App 名与状态被拉开、状态跑到右侧或忽左忽右缩进不一致。
@interface FLEXingDiagSessionCell : UITableViewCell
- (void)configureWithSession:(NSDictionary *)session;
@end

@implementation FLEXingDiagSessionCell {
    UILabel *_timeLabel;
    UILabel *_appLabel;
    UILabel *_statusLabel;
}

+ (UIFont *)diagScaledFontOfSize:(CGFloat)size weight:(UIFontWeight)weight {
    return [[UIFontMetrics defaultMetrics]
        scaledFontForFont:[UIFont systemFontOfSize:size weight:weight]];
}

+ (UILabel *)diagLabelWithFont:(UIFont *)font {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = font;
    label.numberOfLines = 1;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    return label;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    _timeLabel = [self.class diagLabelWithFont:[UIFont monospacedDigitSystemFontOfSize:13
                                                                              weight:UIFontWeightMedium]];
    _timeLabel.textColor = UIColor.secondaryLabelColor;
    [_timeLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_timeLabel setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                 forAxis:UILayoutConstraintAxisHorizontal];

    _appLabel = [self.class diagLabelWithFont:[self.class diagScaledFontOfSize:16 weight:UIFontWeightSemibold]];
    _appLabel.textColor = UIColor.labelColor;
    _appLabel.adjustsFontForContentSizeCategory = YES;
    // 2.3.65：App 名压缩阻力高于状态（751 > 750）——空间再紧也先截断状态尾部，保住 App 名。
    [_appLabel setContentHuggingPriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
    [_appLabel setContentCompressionResistancePriority:(UILayoutPriorityDefaultHigh + 1)
                                                forAxis:UILayoutConstraintAxisHorizontal];

    _statusLabel = [self.class diagLabelWithFont:[self.class diagScaledFontOfSize:14 weight:UIFontWeightMedium]];
    _statusLabel.textColor = UIColor.secondaryLabelColor;
    _statusLabel.adjustsFontForContentSizeCategory = YES;
    [_statusLabel setContentHuggingPriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
    [_statusLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh
                                                   forAxis:UILayoutConstraintAxisHorizontal];

    [self.contentView addSubview:_timeLabel];
    [self.contentView addSubview:_appLabel];
    [self.contentView addSubview:_statusLabel];

    UILayoutGuide *margins = self.contentView.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        // 三列按 leading 链紧挨（固定 8pt 间距），尾部只给上限，多余宽度留在行尾。
        [_timeLabel.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [_appLabel.leadingAnchor constraintEqualToAnchor:_timeLabel.trailingAnchor constant:8],
        [_statusLabel.leadingAnchor constraintEqualToAnchor:_appLabel.trailingAnchor constant:8],
        [_statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:margins.trailingAnchor],
        // 基线对齐（13 / 16 / 14pt 混排更齐），App 名上下定行高（13pt + 13pt，最低约 45pt）。
        [_timeLabel.lastBaselineAnchor constraintEqualToAnchor:_appLabel.lastBaselineAnchor],
        [_statusLabel.lastBaselineAnchor constraintEqualToAnchor:_appLabel.lastBaselineAnchor],
        [_appLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:13],
        [_appLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-13],
    ]];
    return self;
}

- (void)configureWithSession:(NSDictionary *)session {
    _timeLabel.text = FLEXingDiagClockLabel(session[@"date"]);
    _appLabel.text = session[@"appName"] ?: @"未知 App";

    NSString *status = session[@"status"] ?: @"";
    NSInteger rules = MAX((NSInteger)0, [session[@"rules"] integerValue]);
    NSInteger l1Fail = MAX((NSInteger)0, [session[@"l1Fail"] integerValue]);
    NSInteger success = rules > l1Fail ? rules - l1Fail : 0;
    BOOL partial = (l1Fail > 0 && rules > 0);

    UIFont *statusFont = [self.class diagScaledFontOfSize:14 weight:UIFontWeightMedium];
    UIFont *countFont = [self.class diagScaledFontOfSize:14 weight:UIFontWeightSemibold];
    UIColor *green = UIColor.systemGreenColor;
    UIColor *orange = UIColor.systemOrangeColor;
    UIColor *secondary = UIColor.secondaryLabelColor;
    UIColor *tertiary = UIColor.tertiaryLabelColor;

    NSString *stateText = @"已跳过";
    UIColor *stateColor = secondary;
    BOOL coloredState = NO;
    NSString *tailText = nil;       // 次要说明（无计数时）
    NSString *countSuccess = nil;   // 成功数（加粗着色）
    NSString *countTotal = nil;     // "/总数"（次要色）
    UIColor *countColor = green;

    if ([status isEqualToString:@"ok"]) {
        stateText = @"注入成功";
        stateColor = green;
        coloredState = YES;
        if (rules > 0) {
            countSuccess = [NSString stringWithFormat:@"%ld", (long)success];
            countTotal = [NSString stringWithFormat:@"/%ld", (long)rules];
            countColor = partial ? orange : green;
        } else {
            tailText = @"暂无规则";
        }
    } else if ([status isEqualToString:@"adskip"]) {
        stateText = @"备用跳过";
        stateColor = green;
        coloredState = YES;
        if (rules > 0) {
            countSuccess = [NSString stringWithFormat:@"%ld", (long)success];
            countTotal = [NSString stringWithFormat:@"/%ld", (long)rules];
            countColor = partial ? orange : green;
        } else {
            tailText = @"未加载规则";
        }
    } else if ([status isEqualToString:@"interrupted"]) {
        stateText = @"注入中断";
        stateColor = orange;
        coloredState = YES;
        tailText = @"未给出结论";
    } else if ([status isEqualToString:@"unauthorized"]) {
        tailText = @"未授权";
    } else if ([status isEqualToString:@"safemode"]) {
        stateText = @"已暂停";
        tailText = @"安全模式";
    } else if ([status isEqualToString:@"not_enabled"]) {
        tailText = @"未启用";
    } else if ([status isEqualToString:@"non_ui"]) {
        tailText = @"非 UI 进程";
    } else if ([status isEqualToString:@"manager"]) {
        tailText = @"管理 App 自身";
    }

    NSMutableAttributedString *text = [[NSMutableAttributedString alloc]
        initWithString:stateText
            attributes:@{NSFontAttributeName: statusFont, NSForegroundColorAttributeName: stateColor}];
    if (countSuccess.length) {
        [text appendAttributedString:[[NSAttributedString alloc]
            initWithString:[NSString stringWithFormat:@" %@", countSuccess]
                attributes:@{NSFontAttributeName: countFont, NSForegroundColorAttributeName: countColor}]];
        [text appendAttributedString:[[NSAttributedString alloc]
            initWithString:countTotal ?: @""
                attributes:@{NSFontAttributeName: statusFont, NSForegroundColorAttributeName: secondary}]];
    } else if (tailText.length) {
        [text appendAttributedString:[[NSAttributedString alloc]
            initWithString:[NSString stringWithFormat:@" %@", tailText]
                attributes:@{NSFontAttributeName: statusFont,
                             NSForegroundColorAttributeName: coloredState ? secondary : tertiary}]];
    }
    _statusLabel.attributedText = text;

    self.accessibilityLabel = [NSString stringWithFormat:@"%@，%@，%@",
                               _timeLabel.text ?: @"", _appLabel.text ?: @"",
                               session[@"headline"] ?: @""];
    self.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    self.selectionStyle = UITableViewCellSelectionStyleDefault;
}

@end

#pragma mark - 注入诊断页

@interface FLEXingInjectionDiagnosticsViewController () <UITableViewDataSource, UITableViewDelegate>
@end

@implementation FLEXingInjectionDiagnosticsViewController {
    UITableView *_tableView;
    UILabel *_summaryLabel;
    UIButton *_skippedToggleButton;
    BOOL _loading;
    BOOL _showSkipped;
    NSArray<NSDictionary *> *_sessions;
    NSArray<NSDictionary *> *_sections;
    NSUInteger _skippedCount;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"注入诊断";
    self.view.backgroundColor = FLEXingDSColorBackground();

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithTitle:@"清空" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(clearTraceConfirmed)],
        [[UIBarButtonItem alloc] initWithTitle:@"复制" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(copyVisibleList)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                      target:self action:@selector(reloadData)],
    ];

    UIView *header = [[UIView alloc] initWithFrame:CGRectZero];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:header];

    _summaryLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _summaryLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _summaryLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    _summaryLabel.adjustsFontForContentSizeCategory = YES;
    _summaryLabel.numberOfLines = 2;
    _summaryLabel.textColor = UIColor.labelColor;
    _summaryLabel.text = @"正在读取启动记录…";
    [header addSubview:_summaryLabel];

    _skippedToggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _skippedToggleButton.translatesAutoresizingMaskIntoConstraints = NO;
    _skippedToggleButton.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _skippedToggleButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [_skippedToggleButton addTarget:self action:@selector(toggleSkipped) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:_skippedToggleButton];

    _tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    _tableView.translatesAutoresizingMaskIntoConstraints = NO;
    _tableView.dataSource = self;
    _tableView.delegate = self;
    _tableView.rowHeight = UITableViewAutomaticDimension;
    _tableView.estimatedRowHeight = 48;
    _tableView.backgroundColor = FLEXingDSColorBackground();
    [self.view addSubview:_tableView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [header.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_summaryLabel.topAnchor constraintEqualToAnchor:header.topAnchor constant:10],
        [_summaryLabel.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:20],
        [_summaryLabel.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-20],
        [_skippedToggleButton.topAnchor constraintEqualToAnchor:_summaryLabel.bottomAnchor constant:2],
        [_skippedToggleButton.leadingAnchor constraintEqualToAnchor:_summaryLabel.leadingAnchor],
        [_skippedToggleButton.trailingAnchor constraintLessThanOrEqualToAnchor:header.trailingAnchor constant:-20],
        [_skippedToggleButton.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-6],
        [_tableView.topAnchor constraintEqualToAnchor:header.bottomAnchor],
        [_tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    [self reloadData];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 从目标 App 切回来时自动刷新，不必每次手点。
    if (!_loading && _sessions) [self reloadData];
}

- (void)reloadData {
    if (_loading) return;
    _loading = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSString *> *snippets = FLEXingLaunchTraceFileSnippets();
        NSArray<NSDictionary *> *raw = FLEXingDiagBuildSessions(snippets);
        NSArray<NSDictionary *> *sessions = FLEXingDiagFinalizeSessions(raw);
        // 与写入侧保留策略一致：页面只展示最近 7 天的记录（旧文件未触发裁剪时也不显示）。
        NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-7 * 24 * 60 * 60];
        NSMutableArray<NSDictionary *> *recent = [NSMutableArray array];
        for (NSDictionary *session in sessions) {
            id date = session[@"date"];
            if (![date isKindOfClass:NSDate.class] || [(NSDate *)date timeIntervalSinceDate:cutoff] >= 0) {
                [recent addObject:session];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_loading = NO;
            strongSelf->_sessions = recent;
            [strongSelf rebuildSections];
            [strongSelf->_tableView reloadData];
        });
    });
}

- (void)rebuildSections {
    NSCalendar *calendar = [NSCalendar currentCalendar];
    NSInteger successToday = 0, skippedToday = 0, interruptedToday = 0;
    NSUInteger skippedTotal = 0;
    for (NSDictionary *session in _sessions) {
        NSDate *date = session[@"date"];
        BOOL isToday = [date isKindOfClass:NSDate.class] && [calendar isDateInToday:date];
        NSString *category = session[@"category"];
        if ([category isEqualToString:FLEXingDiagCategorySuccess]) {
            if (isToday) successToday++;
        } else if ([category isEqualToString:FLEXingDiagCategoryInterrupted]) {
            if (isToday) interruptedToday++;
        } else {
            if (isToday) skippedToday++;
            skippedTotal++;
        }
    }
    _skippedCount = skippedTotal;

    if ((successToday + skippedToday + interruptedToday) > 0) {
        _summaryLabel.text = [NSString stringWithFormat:@"今日：注入成功 %ld · 跳过 %ld · 中断 %ld",
                              (long)successToday, (long)skippedToday, (long)interruptedToday];
    } else {
        _summaryLabel.text = @"今日：暂无启动记录";
    }

    if (skippedTotal > 0) {
        [_skippedToggleButton setTitle:(_showSkipped
            ? [NSString stringWithFormat:@"隐藏已跳过（%lu）", (unsigned long)skippedTotal]
            : [NSString stringWithFormat:@"显示已跳过（%lu）", (unsigned long)skippedTotal])
                              forState:UIControlStateNormal];
        _skippedToggleButton.enabled = YES;
    } else {
        [_skippedToggleButton setTitle:@"暂无已跳过的启动记录" forState:UIControlStateNormal];
        _skippedToggleButton.enabled = NO;
    }

    NSMutableArray<NSDictionary *> *sections = [NSMutableArray array];
    NSMutableDictionary *currentSection = nil;
    for (NSDictionary *session in _sessions) {
        BOOL isSkipped = [session[@"category"] isEqualToString:FLEXingDiagCategorySkipped];
        if (isSkipped && !_showSkipped) continue;
        NSString *dayTitle = FLEXingDiagDayTitle(session[@"date"]);
        if (!currentSection || ![currentSection[@"title"] isEqualToString:dayTitle]) {
            currentSection = [@{
                @"title": dayTitle,
                @"sessions": [NSMutableArray array],
            } mutableCopy];
            [sections addObject:currentSection];
        }
        [currentSection[@"sessions"] addObject:session];
    }
    _sections = sections;
}

- (void)toggleSkipped {
    if (_skippedCount == 0) return;
    _showSkipped = !_showSkipped;
    [self rebuildSections];
    [_tableView reloadData];
}

- (BOOL)showingPlaceholder {
    return _sections.count == 0;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return [self showingPlaceholder] ? 2 : (NSInteger)_sections.count + 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSInteger troubleshootSection = [self numberOfSectionsInTableView:tableView] - 1;
    if (section == troubleshootSection) return @"排查";
    if ([self showingPlaceholder]) return @"启动结果";
    if (section < 0 || (NSUInteger)section >= _sections.count) return nil;
    return _sections[(NSUInteger)section][@"title"];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSInteger troubleshootSection = [self numberOfSectionsInTableView:tableView] - 1;
    if (section == troubleshootSection) return 1;
    if ([self showingPlaceholder]) return 1;
    if (section < 0 || (NSUInteger)section >= _sections.count) return 0;
    NSArray *rows = _sections[(NSUInteger)section][@"sessions"];
    return (NSInteger)rows.count;
}

- (UITableViewCell *)dequeueCellInTableView:(UITableView *)tableView {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"DiagnosticsCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                     reuseIdentifier:@"DiagnosticsCell"];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.numberOfLines = 1;
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    cell.textLabel.text = nil;
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.lineBreakMode = NSLineBreakByWordWrapping;
    cell.detailTextLabel.text = nil;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [self dequeueCellInTableView:tableView];
    NSInteger troubleshootSection = [self numberOfSectionsInTableView:tableView] - 1;

    if (indexPath.section == troubleshootSection) {
        cell.textLabel.text = @"原始日志 / 写入路径自检";
        cell.textLabel.textColor = UIColor.systemBlueColor;
        cell.detailTextLabel.text = @"概览、路径自检、trace 文件清单与最近原始日志";
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    if ([self showingPlaceholder]) {
        cell.textLabel.text = @"暂无启动记录";
        cell.detailTextLabel.text = @"启动 trace 恒开，无需开关。彻底退出目标 App 后重新打开，再回本页刷新；并确认目标 App 已在「应用加载」里授权。页面底部「排查」可看各容器是否有 trace 文件与写入路径自检。";
        cell.detailTextLabel.numberOfLines = 0;
        return cell;
    }

    NSArray<NSDictionary *> *rows = _sections[(NSUInteger)indexPath.section][@"sessions"];
    if (indexPath.row >= (NSInteger)rows.count) return cell;
    NSDictionary *session = rows[(NSUInteger)indexPath.row];
    FLEXingDiagSessionCell *sessionCell = [tableView dequeueReusableCellWithIdentifier:@"DiagnosticsSessionCell"];
    if (!sessionCell) {
        sessionCell = [[FLEXingDiagSessionCell alloc] initWithStyle:UITableViewCellStyleDefault
                                                    reuseIdentifier:@"DiagnosticsSessionCell"];
    }
    [sessionCell configureWithSession:session];
    return sessionCell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSInteger troubleshootSection = [self numberOfSectionsInTableView:tableView] - 1;
    if (indexPath.section == troubleshootSection) {
        [self.navigationController pushViewController:[[FLEXingDiagnosticsInfoViewController alloc] init]
                                             animated:YES];
        return;
    }
    if ([self showingPlaceholder]) return;
    if (indexPath.section < 0 || (NSUInteger)indexPath.section >= _sections.count) return;
    NSArray<NSDictionary *> *rows = _sections[(NSUInteger)indexPath.section][@"sessions"];
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)rows.count) return;
    NSDictionary *session = rows[(NSUInteger)indexPath.row];
    FLEXingLaunchDetailViewController *detail =
        [[FLEXingLaunchDetailViewController alloc] initWithSession:session];
    [self.navigationController pushViewController:detail animated:YES];
}

- (void)copyVisibleList {
    NSMutableString *text = [NSMutableString stringWithString:@"注入诊断（启动结果）\n"];
    if (_summaryLabel.text.length) [text appendFormat:@"%@\n", _summaryLabel.text];
    if (_sections.count == 0) {
        [text appendString:@"（暂无可见启动记录）\n"];
    }
    for (NSDictionary *section in _sections) {
        [text appendFormat:@"\n%@\n", section[@"title"]];
        for (NSDictionary *session in section[@"sessions"]) {
            [text appendFormat:@"  %@  %@  %@\n",
             FLEXingDiagClockLabel(session[@"date"]), session[@"appName"] ?: @"未知 App",
             session[@"headline"] ?: @""];
        }
    }
    UIPasteboard.generalPasteboard.string = text;
    FLEXingShowNotice(@"已复制", @"当前启动结果列表已复制到剪贴板。");
}

- (void)clearTraceConfirmed {
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"清空启动 trace？",
                       @"会删除所有 App 容器与共享目录里的启动 trace 日志；规则、偏好与已学位置不受影响。清空后请彻底退出目标 App、重新打开，再回本页刷新。",
                       @"清空", @"取消", YES, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            FLEXingClearLaunchTrace();
            dispatch_async(dispatch_get_main_queue(), ^{
                FLEXingShowNotice(@"已清空", @"请从后台彻底退出目标 App，重新打开后回到本页刷新。");
                [strongSelf reloadData];
            });
        });
    });
}

@end
