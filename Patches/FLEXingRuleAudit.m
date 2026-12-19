//
//  FLEXingRuleAudit.m
//  FlexPatch — 「规则检查」
//
//  一条规则的寿命是：匹配到视图 → 执行动作 → 用户以为广告没了。
//  第三步没人验证过，而它恰恰是最容易出问题的一步：
//    · hidden 只影响绘制，行高仍由 delegate / layout 决定 → 广告没了、空白还在；
//    · 列表复用会把视图重新显示出来（PersistentHidden 靠钩子硬顶，其它动作靠不住）；
//    · removeFromSuperview 之后布局重算可能又插回去。
//  这里做的是最朴素的一件事：过一会儿再看它一眼。
//

#import "FLEXingRuleAudit.h"
#import "FLEXingAppConfig.h"
#import "FLEXingRuleStore.h"
#import "FLEXingHitStats.h"
#import "FLEXingAdMemory.h"
#import "FLEXingUIStyle.h"
#import "FLEXingShareCenter.h"
#import "FLEXingNoticePanel.h"
#import <sys/stat.h>
#import <stdlib.h>

NSString * const FLEXingRuleAuditFileName = @"com.roothide.flexpatch.ruleaudit.json";

NSString * const FLEXingRuleAuditVerdictKeyEffective   = @"effective";
NSString * const FLEXingRuleAuditVerdictKeyBlank       = @"blank";
NSString * const FLEXingRuleAuditVerdictKeyIneffective = @"ineffective";
NSString * const FLEXingRuleAuditVerdictKeyOffscreen   = @"offscreen";

/// 一条规则最多核查多少次。超过后按 1/8 抽样：长跑的 App 不会把主线程耗在观察上，
/// 但偶发的复用回归仍然有机会被抓到。
static const NSInteger kAuditMaxSamplesPerRule = 40;
static const uint32_t  kAuditSparseSampleDenominator = 8;

/// 首查延迟：动作（hidden / alpha / remove）都在下一帧生效，0.6s 足够，
/// 又不至于等到视图已经被滚走。
static const double kAuditFirstLookDelay = 0.6;
/// 复查延迟：占位自愈的扫描间隔 1.8s，留出一个周期给它收行。
static const double kAuditSecondLookDelay = 2.4;

/// 「留有高度」的门槛：低于这个值肉眼已经看不到（1px 分隔线级别）。
static const CGFloat kAuditBlankRowHeight = 24.0;
/// 「尺寸已经归零」的门槛。
static const CGFloat kAuditCollapsedHeight = 4.0;

static NSMutableDictionary<NSString *, NSMutableDictionary *> *gAuditEntries; // uuid → entry
static NSMutableDictionary<NSString *, NSNumber *> *gAuditSampleCounts;        // uuid → 已核查次数
static NSLock *gAuditLock;
static BOOL gAuditFlushScheduled;

static NSString *FLEXingAuditCurrentBundleID(void) {
    static NSString *bundleID;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bundleID = [NSBundle.mainBundle.bundleIdentifier copy] ?: @"";
    });
    return bundleID;
}

static NSMutableDictionary<NSString *, NSMutableDictionary *> *FLEXingAuditEntries(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gAuditEntries = [NSMutableDictionary dictionary]; });
    return gAuditEntries;
}

static NSMutableDictionary<NSString *, NSNumber *> *FLEXingAuditSampleCounts(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gAuditSampleCounts = [NSMutableDictionary dictionary]; });
    return gAuditSampleCounts;
}

static NSLock *FLEXingAuditLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

/// 合并写盘：连续命中只落一次，且不在主线程做 IO。
static void FLEXingAuditScheduleFlush(void) {
    BOOL needFlush = NO;
    [FLEXingAuditLock() lock];
    if (!gAuditFlushScheduled) {
        gAuditFlushScheduled = YES;
        needFlush = YES;
    }
    [FLEXingAuditLock() unlock];
    if (!needFlush) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [FLEXingAuditLock() lock];
        gAuditFlushScheduled = NO;
        [FLEXingAuditLock() unlock];
        [FLEXingRuleAudit writeSnapshotForBundle:FLEXingAuditCurrentBundleID()];
    });
}

static NSString *FLEXingAuditKeyForVerdict(FLEXingRuleAuditVerdict verdict) {
    switch (verdict) {
        case FLEXingRuleAuditVerdictEffective:   return FLEXingRuleAuditVerdictKeyEffective;
        case FLEXingRuleAuditVerdictBlank:       return FLEXingRuleAuditVerdictKeyBlank;
        case FLEXingRuleAuditVerdictIneffective: return FLEXingRuleAuditVerdictKeyIneffective;
        case FLEXingRuleAuditVerdictOffscreen:   return FLEXingRuleAuditVerdictKeyOffscreen;
        case FLEXingRuleAuditVerdictSkip:
        default:                                 return nil;
    }
}

NSString *FLEXingRuleAuditVerdictDisplayName(NSString *verdictKey) {
    if ([verdictKey isEqual:FLEXingRuleAuditVerdictKeyEffective])   return @"有效";
    if ([verdictKey isEqual:FLEXingRuleAuditVerdictKeyBlank])       return @"空白";
    if ([verdictKey isEqual:FLEXingRuleAuditVerdictKeyIneffective]) return @"无效";
    if ([verdictKey isEqual:FLEXingRuleAuditVerdictKeyOffscreen])   return @"未判定";
    return @"未采样";
}

BOOL FLEXingRuleAuditEntryHasProblem(NSDictionary *entry) {
    if (![entry isKindOfClass:[NSDictionary class]]) return NO;
    if ([entry[@"blank"] integerValue] > 0 || [entry[@"ineffective"] integerValue] > 0) return YES;
    return FLEXingRuleAuditMethodVerdict(entry) == FLEXingMethodEffectVerdictSuspectIneffective;
}

BOOL FLEXingRuleAuditStatusIsInstalled(NSString *status) {
    if (![status isKindOfClass:[NSString class]]) return NO;
    return [status isEqualToString:@"installed"] || [status isEqualToString:@"installedForward"];
}

BOOL FLEXingRuleAuditStatusIsWaiting(NSString *status) {
    if (![status isKindOfClass:[NSString class]]) return NO;
    return [status isEqualToString:@"queued"] || [status isEqualToString:@"classNotFound"] ||
           [status isEqualToString:@"needsReboot"] || [status isEqualToString:@"unvalidated"];
}

BOOL FLEXingRuleAuditStatusIsFailure(NSString *status) {
    if (![status isKindOfClass:[NSString class]] || status.length == 0) return NO;
    if (FLEXingRuleAuditStatusIsInstalled(status) || FLEXingRuleAuditStatusIsWaiting(status)) return NO;
    if ([status isEqualToString:@"disabled"] || [status isEqualToString:@"pending"]) return NO;
    return YES;
}

FLEXingRuleInstallOutcome FLEXingRuleAuditInstallOutcomeForStatus(NSString *status) {
    if (![status isKindOfClass:[NSString class]] || status.length == 0)
        return FLEXingRuleInstallOutcomeUnknown;
    if (FLEXingRuleAuditStatusIsInstalled(status)) return FLEXingRuleInstallOutcomeInstalled;
    if ([status isEqualToString:@"pending"]) return FLEXingRuleInstallOutcomePending;
    if (FLEXingRuleAuditStatusIsWaiting(status)) return FLEXingRuleInstallOutcomeWaiting;
    if ([status isEqualToString:@"disabled"]) return FLEXingRuleInstallOutcomeUnknown;
    if (FLEXingRuleAuditStatusIsFailure(status)) return FLEXingRuleInstallOutcomeFailed;
    return FLEXingRuleInstallOutcomeUnknown;
}

NSSet<NSString *> *FLEXingRuleDuplicateExtraUUIDs(NSArray<FLEXingRule *> *rules) {
    NSMutableDictionary<NSString *, NSMutableArray<FLEXingRule *> *> *groups = [NSMutableDictionary dictionary];
    for (FLEXingRule *rule in rules ?: @[]) {
        if (!rule.enabled || rule.layer != FLEXingRuleLayerL1) continue;
        if (rule.ruleUUID.length == 0) continue;
        NSString *key = [NSString stringWithFormat:@"%d|%@|%@",
                         rule.isClassMethod ? 1 : 0,
                         rule.className ?: @"", rule.selector ?: @""];
        NSMutableArray<FLEXingRule *> *group = groups[key];
        if (!group) {
            group = [NSMutableArray array];
            groups[key] = group;
        }
        [group addObject:rule];
    }
    NSMutableSet<NSString *> *extras = [NSMutableSet set];
    for (NSArray<FLEXingRule *> *group in groups.allValues) {
        if (group.count <= 1) continue;
        FLEXingRule *keeper = group.firstObject;
        for (FLEXingRule *rule in group) {
            if (FLEXingRuleAuditStatusIsInstalled(rule.installStatus)) { keeper = rule; break; }
        }
        for (FLEXingRule *rule in group) {
            if (rule != keeper) [extras addObject:rule.ruleUUID];
        }
    }
    return [extras copy];
}

/// 注入状态短词：规则检查列表第二行与徽标都用它，避免只看到「未判定」却不知道
/// 规则到底有没有被装进目标 App。
NSString *FLEXingRuleAuditInstallStatusShortText(NSString *status, BOOL enabled) {
    if (!enabled || [status isEqualToString:@"disabled"]) return @"已禁用";
    if (status.length == 0) return @"未上报";
    if ([status isEqualToString:@"installed"])        return @"已安装";
    if ([status isEqualToString:@"installedForward"]) return @"已安装·兼容";
    if ([status isEqualToString:@"queued"])           return @"待安装";
    if ([status isEqualToString:@"pending"])          return @"已装载·待触发";
    if ([status isEqualToString:@"classNotFound"])    return @"类未加载";
    if ([status isEqualToString:@"methodNotFound"])   return @"方法不存在";
    if ([status isEqualToString:@"hookFailed"])       return @"Hook失败";
    if ([status isEqualToString:@"signatureMismatch"]) return @"签名不符";
    if ([status isEqualToString:@"unsupportedSignature"]) return @"签名不支持";
    if ([status isEqualToString:@"needsReboot"])      return @"需重启";
    if ([status isEqualToString:@"unvalidated"])      return @"未校验";
    if ([status hasPrefix:@"域拦截已下线"])            return @"已下线";
    if ([status hasPrefix:@"未填写"])                  return @"未填参数";
    if ([status hasPrefix:@"不支持"])                  return @"不支持";
    if ([status hasPrefix:@"已自动停用"])              return @"已自动停用";
    return @"未装上";
}

BOOL FLEXingRuleAuditEntryShouldRetire(NSDictionary *entry) {
    if (![entry isKindOfClass:[NSDictionary class]]) return NO;
    // 连续 2 个 App 版本都有无效样本，直接建议停用。
    if ([entry[@"badRuns"] integerValue] >= 2) return YES;
    // 单版本内样本足够、且无效次数压过有效次数，也建议复查。
    NSInteger samples = [entry[@"samples"] integerValue];
    NSInteger ineffective = [entry[@"ineffective"] integerValue];
    NSInteger effective = [entry[@"effective"] integerValue];
    return samples >= 5 && ineffective >= 3 && ineffective > effective;
}

BOOL FLEXingRuleAuditRuleShouldAutoClean(FLEXingRule *rule, NSDictionary *entry) {
    if (!rule || !rule.enabled) return NO;
    // 兼容第一：弃用的旧动作只标「⚠ 旧动作」由用户自己取舍，不纳入自动清理。
    if (FLEXingRuleActionIsSuperseded(rule.action)) return NO;
    if (![entry isKindOfClass:[NSDictionary class]]) return NO;
    if (FLEXingRuleAuditEntryShouldRetire(entry)) return YES;
    if (FLEXingRuleAuditMethodVerdict(entry) == FLEXingMethodEffectVerdictSuspectIneffective) return YES;
    NSInteger samples = [entry[@"samples"] integerValue];
    NSInteger ineffective = [entry[@"ineffective"] integerValue];
    NSInteger effective = [entry[@"effective"] integerValue];
    return samples >= 3 && ineffective >= 2 && ineffective > effective;
}

NSString *FLEXingRuleAuditAutoCleanReason(NSDictionary *entry) {
    if (![entry isKindOfClass:[NSDictionary class]]) return @"";
    if (FLEXingRuleAuditEntryShouldRetire(entry)) {
        NSInteger badRuns = [entry[@"badRuns"] integerValue];
        if (badRuns >= 2) return [NSString stringWithFormat:@"连续 %ld 个版本无效", (long)badRuns];
        return @"无效占多数，建议停用";
    }
    if (FLEXingRuleAuditMethodVerdict(entry) == FLEXingMethodEffectVerdictSuspectIneffective) {
        return @"方法层疑似无效";
    }
    NSInteger samples = [entry[@"samples"] integerValue];
    NSInteger ineffective = [entry[@"ineffective"] integerValue];
    NSInteger effective = [entry[@"effective"] integerValue];
    if (samples >= 3 && ineffective >= 2 && ineffective > effective) {
        return [NSString stringWithFormat:@"视图层无效 %ld/%ld", (long)ineffective, (long)samples];
    }
    return @"";
}

/// 当前 App 版本：用于把「持续无效」按版本计数，避免同一次运行里重复累加。
static NSString *FLEXingAuditAppVersion(void) {
    NSString *v = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
    return v.length > 0 ? v : @"0";
}

/// 类名里是否带广告语义。只用于页面上的「这条藏的可能是正文」提示，
/// 所以宁可漏报也不误报：不用 FLEXingAdControlHeuristics 的完整词表
/// （它含 recommend 一类弱词），只认 SDK 前缀 + AD 整词 + 类族记忆。
static BOOL FLEXingAuditClassNameLooksLikeAd(NSString *bundleID, NSString *className) {
    if (className.length == 0) return YES; // 没信息时不提示
    if (FLEXingAdMemoryIsKnownAdClass(bundleID, className)) return YES;

    NSString *lower = className.lowercaseString;
    static NSArray<NSString *> *hints;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        hints = @[@"hcad", @"advert", @"adsdk", @"nativead", @"feedad", @"splashad",
                  @"launchad", @"bannerad", @"rewarded", @"interstitial", @"adview",
                  @"adcell", @"adslot", @"adcontainer", @"admanager",
                  @"gdt", @"buad", @"csj", @"pangle", @"noahad", @"sigmob",
                  @"mintegral", @"applovin", @"unityads", @"vungle", @"ironsource"];
    });
    for (NSString *hint in hints) {
        if ([lower containsString:hint]) return YES;
    }

    // 驼峰「Ad」整词：Ad 后面必须是大写字母或词尾（排除 Adapter / Address）。
    NSUInteger length = className.length;
    for (NSUInteger i = 0; i + 1 < length; i++) {
        unichar c = [className characterAtIndex:i];
        if (c != 'A') continue;
        unichar next = [className characterAtIndex:i + 1];
        if (next != 'd') continue;
        if (i + 2 >= length) return YES;
        unichar after = [className characterAtIndex:i + 2];
        if (after >= 'A' && after <= 'Z') return YES;
    }
    return NO;
}

/// 只有追求「用户看不见」的动作才核查。禁交互 / 倒计时 / 触发按钮这几类
/// 生效与否和可见性无关，硬判会制造假问题。
static BOOL FLEXingAuditActionObservable(FLEXingRuleAction action) {
    switch (action) {
        case FLEXingRuleActionHidden:
        case FLEXingRuleActionPersistentHidden:
        case FLEXingRuleActionAlphaZero:
        case FLEXingRuleActionRemoveFromSuperview:
        case FLEXingRuleActionCollapseAdCell:
        case FLEXingRuleActionReclaimConstraints:
        case FLEXingRuleActionReclaimFrame:
        case FLEXingRuleActionReclaimRowHeight:
            return YES;
        default:
            return NO;
    }
}

// ─── 观察期判定（全部在主线程、只读） ────────────────────────────────────────

/// 沿父链找列表宿主，返回它的高度。UITable/UICollection 复用单元的尺寸由布局决定，
/// 视图自己 hidden 完全不影响它 —— 这正是「空白」的来源。
/// **从 view 自身开始找**：「隐藏 XXCell」是最常见的一类规则（威锋的空白占位就是
/// hidden 打在 NewsFeedAdCell 上），若从 superview 找就会漏掉宿主行，把 241pt
/// 的空白误报成「有效」—— 检查工具反而会替问题背书。
static CGFloat FLEXingAuditHostRowHeight(UIView *view, BOOL *found) {
    if (found) *found = NO;
    UIView *cursor = view;
    NSInteger guard = 0;
    while (cursor && guard++ < 14) {
        if ([cursor isKindOfClass:[UICollectionReusableView class]] ||
            [cursor isKindOfClass:[UITableViewCell class]]) {
            if (found) *found = YES;
            return CGRectGetHeight(cursor.bounds);
        }
        cursor = cursor.superview;
    }
    return 0;
}

/// 视图当前所在的「逻辑条目」（类名 + indexPath）。
/// 列表 cell 会在 0.6~3 秒内被复用成完全不同的内容；那时再回看同一个 UIView，
/// 检查的已经不是那次命中了。命中时记下条目，复查时若条目变了就按「未判定」
/// 处理，绝不硬判「无效」—— 否则信息流里几乎每条规则都会被误报成白加了。
static NSString *FLEXingAuditRowIdentity(UIView *view) {
    UIView *cursor = view;
    NSInteger guard = 0;
    while (cursor && guard++ < 16) {
        BOOL collectionCell = [cursor isKindOfClass:[UICollectionViewCell class]];
        BOOL tableCell = [cursor isKindOfClass:[UITableViewCell class]];
        if (collectionCell || tableCell) {
            UIView *owner = cursor.superview;
            NSInteger ownerGuard = 0;
            while (owner && ownerGuard++ < 8) {
                if (collectionCell && [owner isKindOfClass:[UICollectionView class]]) break;
                if (tableCell && [owner isKindOfClass:[UITableView class]]) break;
                owner = owner.superview;
            }
            NSIndexPath *indexPath = nil;
            if (collectionCell && [owner isKindOfClass:[UICollectionView class]]) {
                indexPath = [(UICollectionView *)owner indexPathForCell:(UICollectionViewCell *)cursor];
            } else if (tableCell && [owner isKindOfClass:[UITableView class]]) {
                indexPath = [(UITableView *)owner indexPathForCell:(UITableViewCell *)cursor];
            }
            if (!indexPath) return @"";
            return [NSString stringWithFormat:@"%@#%ld-%ld",
                    NSStringFromClass(cursor.class),
                    (long)indexPath.section,
                    (long)(collectionCell ? indexPath.item : indexPath.row)];
        }
        cursor = cursor.superview;
    }
    return @"";
}

/// 用户此刻是否还看得见它：自己在窗口里、整条父链都没有 hidden/零透明、有面积。
static BOOL FLEXingAuditViewOnScreen(UIView *view) {
    if (!view || view.window == nil || view.superview == nil) return NO;

    UIView *cursor = view;
    NSInteger guard = 0;
    while (cursor && guard++ < 32) {
        if (cursor.hidden) return NO;
        if (cursor.alpha <= 0.01) return NO;
        cursor = cursor.superview;
    }
    CGRect bounds = view.bounds;
    if (bounds.size.width < 1.0 || bounds.size.height < 1.0) return NO;
    return YES;
}

/// 「整页广告位」结构判据：UC 小说 / 漫画 / 图集把广告做成翻页器里独占的一页，
/// 而不是列表里的一行。页槽位由 pageDataSource 决定，视图层 hidden 收不掉它；
/// F6 只接管 cell 行高，对页也无效。若把这种情况判成 effective，
/// 检查工具就成了「去掉广告却整页空白」的背书者。
/// 三重收敛：多页横向翻页器 + 命中的是铺满整页的广告类视图 + 视图在该页内。
/// 纯几何 / 父链判定，不读私有 ivar、不枚举全类表。
static BOOL FLEXingAuditViewInFullPageAdSlot(UIView *view) {
    if (!view) return NO;
    CGRect screen = UIScreen.mainScreen.bounds;
    CGFloat screenW = CGRectGetWidth(screen), screenH = CGRectGetHeight(screen);
    if (screenW <= 0 || screenH <= 0) return NO;

    UIView *cursor = view.superview;
    UIScrollView *pager = nil;
    NSInteger guard = 0;
    while (cursor && guard++ < 12) {
        if ([cursor isKindOfClass:UIScrollView.class] &&
            ![cursor isKindOfClass:UITableView.class] &&
            ![cursor isKindOfClass:UICollectionView.class]) {
            CGFloat w = CGRectGetWidth(cursor.bounds), h = CGRectGetHeight(cursor.bounds);
            if (w >= screenW * 0.8 && h >= screenH * 0.5) { pager = (UIScrollView *)cursor; break; }
        }
        cursor = cursor.superview;
    }
    if (!pager) return NO;

    CGFloat pw = CGRectGetWidth(pager.bounds), ph = CGRectGetHeight(pager.bounds);
    NSMutableArray<UIView *> *pages = [NSMutableArray array];
    NSMutableSet<NSString *> *pageXs = [NSMutableSet set];
    for (UIView *sub in pager.subviews) {
        CGFloat w = CGRectGetWidth(sub.bounds), h = CGRectGetHeight(sub.bounds);
        if (w < pw * 0.8 || w > pw * 1.2 || h < ph * 0.7 || h > ph * 1.25) continue;
        [pages addObject:sub];
        [pageXs addObject:[NSString stringWithFormat:@"%.0f", CGRectGetMinX(sub.frame)]];
    }
    // 至少两个不同位置的等宽页容器：排除整屏单页 / 照片浏览器（1.7.20 的教训）。
    if (pages.count < 2 || pageXs.count < 2) return NO;

    UIView *hostPage = nil;
    for (UIView *page in pages) {
        UIView *p = view;
        NSInteger g = 0;
        while (p && g++ < 12) {
            if (p == page) { hostPage = page; break; }
            p = p.superview;
        }
        if (hostPage) break;
    }
    if (!hostPage) return NO;

    CGRect b = view.bounds;
    CGFloat hostW = CGRectGetWidth(hostPage.bounds), hostH = CGRectGetHeight(hostPage.bounds);
    if (hostW <= 0 || hostH <= 0) return NO;
    // 1.7.26：规则把整页广告视图压成 0 高 / hidden 后，原来「高度铺满半页」的
    // 门槛会让判据自己失效 —— 规则检查反过来把「去掉广告却整页空白」判成
    // effective，给空白背书。放宽为「宽度仍占整页」+（铺满 或 隐藏后被归零）。
    BOOL wideEnough = (CGRectGetWidth(b) >= hostW * 0.6);
    BOOL fullHeight = (CGRectGetHeight(b) >= hostH * 0.5);
    BOOL zeroedAfterHide = (CGRectGetHeight(b) <= 1.0) && (view.hidden || view.alpha <= 0.01);
    if (!wideEnough || !(fullHeight || zeroedAfterHide)) return NO;
    // 用本文件自带的窄口径判据（SDK 前缀 + Ad 整词，不含 recommend 弱词），
    // 不引 FLEXingAdControlHeuristics.m —— 它没进 Manager 编译目标，
    // 规则检查却是 tweak / Manager 共用文件，跨文件调用会链接失败。
    NSString *name = NSStringFromClass(view.class);
    if (name.length == 0) return NO;
    return FLEXingAuditClassNameLooksLikeAd(nil, name);
}

static FLEXingRuleAuditVerdict FLEXingAuditVerdictForAction(FLEXingRuleAction action,
                                                            UIView *view,
                                                            CGFloat *outRowHeight,
                                                            BOOL *outRowFound) {
    BOOL rowFound = NO;
    CGFloat rowHeight = FLEXingAuditHostRowHeight(view, &rowFound);
    if (outRowHeight) *outRowHeight = rowHeight;
    if (outRowFound) *outRowFound = rowFound;

    switch (action) {
        case FLEXingRuleActionHidden:
        case FLEXingRuleActionPersistentHidden:
        case FLEXingRuleActionAlphaZero: {
            if (FLEXingAuditViewOnScreen(view)) return FLEXingRuleAuditVerdictIneffective;
            // 藏住了。但如果宿主行还在占高，用户看到的是空白 —— 这条规则只完成了一半。
            // 整页广告位更彻底：页槽位仍在，F6 也收不掉，只能记成结构性留白。
            if (FLEXingAuditViewInFullPageAdSlot(view)) return FLEXingRuleAuditVerdictBlank;
            if (rowFound && rowHeight >= kAuditBlankRowHeight) return FLEXingRuleAuditVerdictBlank;
            return FLEXingRuleAuditVerdictEffective;
        }
        case FLEXingRuleActionRemoveFromSuperview: {
            if (FLEXingAuditViewOnScreen(view)) return FLEXingRuleAuditVerdictIneffective;
            // 真的已从视图树摘掉：即使它自己就是 cell（HostRowHeight 现在含自身），
            // 也该判「有效」，不能因为 bounds 还没归零就误报成「留了空白」。
            if (view.superview == nil) return FLEXingRuleAuditVerdictEffective;
            if (rowFound && rowHeight >= kAuditBlankRowHeight) return FLEXingRuleAuditVerdictBlank;
            return FLEXingRuleAuditVerdictIneffective;
        }
        case FLEXingRuleActionCollapseAdCell:
        case FLEXingRuleActionReclaimConstraints:
        case FLEXingRuleActionReclaimFrame:
        case FLEXingRuleActionReclaimRowHeight: {
            CGFloat height = rowFound ? rowHeight : CGRectGetHeight(view.bounds);
            return height <= kAuditCollapsedHeight ? FLEXingRuleAuditVerdictEffective
                                                   : FLEXingRuleAuditVerdictIneffective;
        }
        default:
            return FLEXingRuleAuditVerdictSkip;
    }
}

// ─── 方法层（L1）效果证据 ─────────────────────────────────────────────────────
// 方法层规则经常没有「某个 UIView 不见了」这种可见性样本（它改的是数据源 / 返回值 /
// 插入点）。这里用三类证据回答「它到底有没有起作用」：
//   1) 直接效果：钩子实际过滤/拦截/清扫了多少广告数据、结束方法是否真的被调用；
//   2) 返回值对照：对 0 参数 BOOL 纯谓词（is/has/should…）抽样调一次原实现，
//      比较「原返回值」与「规则改写值」是否不同 —— 不同才证明规则改变了行为；
//   3) 屏幕旁证：命中后 0.6~2.4s 扫描窗口里还有没有可见的广告语义视图。
// 证据只做统计，不修改任何视图 / 返回值。

static NSMutableDictionary *FLEXingAuditEnsureEntryLocked(NSString *uuid,
                                                          NSInteger action,
                                                          NSInteger layer,
                                                          NSString *className,
                                                          NSString *name,
                                                          NSString *selector) {
    NSMutableDictionary *entry = FLEXingAuditEntries()[uuid];
    if (entry) return entry;
    entry = [@{
        @"action": @(action),
        @"className": className ?: @"",
        @"name": name ?: @"",
        @"selector": selector ?: @"",
        @"hits": @0,
        @"samples": @0,
        @"effective": @0,
        @"blank": @0,
        @"ineffective": @0,
        @"offscreen": @0,
        @"lastAt": @0,
        @"lastVerdict": @"",
        @"lastRowHeight": @0,
        @"lastFrame": @"",
        @"lastClass": className ?: @"",
        @"classes": [NSMutableArray array],
        @"classCount": @0,
    } mutableCopy];
    if (layer > 0) entry[@"layer"] = @(layer);
    FLEXingAuditEntries()[uuid] = entry;
    return entry;
}

static NSInteger FLEXingAuditMethodNumber(NSDictionary *entry, NSString *key) {
    if (![entry isKindOfClass:[NSDictionary class]]) return 0;
    id value = entry[key];
    return [value isKindOfClass:[NSNumber class]] ? [value integerValue] : 0;
}

BOOL FLEXingRuleAuditEntryIsMethodRule(NSDictionary *entry) {
    if (![entry isKindOfClass:[NSDictionary class]]) return NO;
    id layer = entry[@"layer"];
    if ([layer isKindOfClass:[NSNumber class]]) {
        return [layer integerValue] == FLEXingRuleLayerL1;
    }
    id action = entry[@"action"];
    if ([action isKindOfClass:[NSNumber class]]) {
        return FLEXingRuleCategoryForAction((FLEXingRuleAction)[action integerValue]) ==
               FLEXingRuleCategoryMethod;
    }
    return NO;
}

FLEXingMethodEffectVerdict FLEXingRuleAuditMethodVerdict(NSDictionary *entry) {
    if (![entry isKindOfClass:[NSDictionary class]]) return FLEXingMethodEffectVerdictNone;
    if (!FLEXingRuleAuditEntryIsMethodRule(entry)) return FLEXingMethodEffectVerdictNone;

    NSInteger filtered = FLEXingAuditMethodNumber(entry, @"methodFiltered");
    NSInteger blocked  = FLEXingAuditMethodNumber(entry, @"methodBlocked");
    NSInteger cleaned  = FLEXingAuditMethodNumber(entry, @"methodCleaned");
    NSInteger finished = FLEXingAuditMethodNumber(entry, @"methodFinished");
    NSInteger changed  = FLEXingAuditMethodNumber(entry, @"methodProbeChanged");
    NSInteger same     = FLEXingAuditMethodNumber(entry, @"methodProbeSame");
    NSInteger noEffect = FLEXingAuditMethodNumber(entry, @"methodNoEffect");
    NSInteger clean    = FLEXingAuditMethodNumber(entry, @"methodScreenClean");
    NSInteger dirty    = FLEXingAuditMethodNumber(entry, @"methodScreenDirty");
    NSInteger hits     = FLEXingAuditMethodNumber(entry, @"hits");
    NSInteger action   = FLEXingAuditMethodNumber(entry, @"action");

    // 直接证据优先：只要出现过一次真实效果，就按有效算，不再被零效果样本翻案。
    if (filtered + blocked + cleaned + finished + changed > 0) {
        return FLEXingMethodEffectVerdictEffective;
    }
    // 反证：返回值对照全是「和原实现一样」——规则没有改变行为。
    if (same >= 3 && changed == 0) return FLEXingMethodEffectVerdictSuspectIneffective;
    // 反证：数据层动作命中多次却从没过滤到任何广告条目。
    if (noEffect >= 3 && filtered == 0) return FLEXingMethodEffectVerdictSuspectIneffective;
    // 反证：清扫动作布局命中多次却一个广告子视图都没扫到。
    if (action == FLEXingRuleActionAutoCleanAdSubviews && hits >= 3 && cleaned == 0) {
        return FLEXingMethodEffectVerdictSuspectIneffective;
    }
    // 反证：命中后多次屏幕观察仍见广告类视图（多数仍是脏的）。
    if (dirty >= 2 && dirty > clean) return FLEXingMethodEffectVerdictSuspectIneffective;
    // 旁证：屏幕观察干净次数多于仍见次数。
    if (clean > dirty) return FLEXingMethodEffectVerdictProbableEffective;
    return FLEXingMethodEffectVerdictNone;
}

static NSString *FLEXingAuditProbeBoolText(NSInteger value) {
    return value != 0 ? @"YES" : @"NO";
}

static NSString *FLEXingAuditProbeArrowText(NSDictionary *entry) {
    NSInteger orig = FLEXingAuditMethodNumber(entry, @"methodProbeOrig");
    NSInteger rule = FLEXingAuditMethodNumber(entry, @"methodProbeRule");
    return [NSString stringWithFormat:@"原 %@ → 规则 %@",
            FLEXingAuditProbeBoolText(orig), FLEXingAuditProbeBoolText(rule)];
}

NSString *FLEXingRuleAuditMethodEvidenceText(NSDictionary *entry) {
    if (!FLEXingRuleAuditEntryIsMethodRule(entry)) return @"";

    NSInteger hits = FLEXingAuditMethodNumber(entry, @"hits");
    NSInteger filtered = FLEXingAuditMethodNumber(entry, @"methodFiltered");
    NSInteger blocked  = FLEXingAuditMethodNumber(entry, @"methodBlocked");
    NSInteger cleaned  = FLEXingAuditMethodNumber(entry, @"methodCleaned");
    NSInteger finished = FLEXingAuditMethodNumber(entry, @"methodFinished");
    NSInteger missing  = FLEXingAuditMethodNumber(entry, @"methodFinishMissing");
    NSInteger changed  = FLEXingAuditMethodNumber(entry, @"methodProbeChanged");
    NSInteger same     = FLEXingAuditMethodNumber(entry, @"methodProbeSame");
    NSInteger noEffect = FLEXingAuditMethodNumber(entry, @"methodNoEffect");
    NSInteger clean    = FLEXingAuditMethodNumber(entry, @"methodScreenClean");
    NSInteger dirty    = FLEXingAuditMethodNumber(entry, @"methodScreenDirty");
    NSInteger action   = FLEXingAuditMethodNumber(entry, @"action");
    FLEXingMethodEffectVerdict verdict = FLEXingRuleAuditMethodVerdict(entry);

    NSMutableArray<NSString *> *facts = [NSMutableArray array];
    if (filtered > 0) [facts addObject:[NSString stringWithFormat:@"过滤 %ld 条广告数据", (long)filtered]];
    if (blocked > 0) [facts addObject:[NSString stringWithFormat:@"拦截 %ld 次广告插入", (long)blocked]];
    if (cleaned > 0) [facts addObject:[NSString stringWithFormat:@"清扫 %ld 个广告子视图", (long)cleaned]];
    if (finished > 0) [facts addObject:[NSString stringWithFormat:@"触发结束方法 %ld 次", (long)finished]];
    if (missing > 0) [facts addObject:[NSString stringWithFormat:@"%ld 次宿主无结束方法", (long)missing]];
    if (changed + same > 0) {
        [facts addObject:[NSString stringWithFormat:@"返回值改写 %ld/%ld 次（%@）",
                          (long)changed, (long)(changed + same), FLEXingAuditProbeArrowText(entry)]];
    }
    if (clean + dirty > 0) {
        NSString *detail = [NSString stringWithFormat:@"屏幕旁证：未见广告 %ld · 仍见 %ld",
                            (long)clean, (long)dirty];
        NSString *adClass = entry[@"methodScreenClass"];
        if (dirty > 0 && [adClass isKindOfClass:[NSString class]] && adClass.length > 0) {
            detail = [detail stringByAppendingFormat:@"（%@）", adClass];
        }
        [facts addObject:detail];
    }
    NSString *factText = [facts componentsJoinedByString:@"；"];

    switch (verdict) {
        case FLEXingMethodEffectVerdictEffective:
            return factText.length > 0 ? [NSString stringWithFormat:@"有效：%@", factText] : @"有效";
        case FLEXingMethodEffectVerdictProbableEffective:
            return factText.length > 0 ? [NSString stringWithFormat:@"疑似有效（旁证）：%@", factText]
                                       : @"疑似有效（旁证）";
        case FLEXingMethodEffectVerdictSuspectIneffective: {
            NSString *reason = @"疑似无效";
            if (changed == 0 && same >= 3) {
                reason = [NSString stringWithFormat:@"疑似无效：与原实现对照 %ld 次返回值都相同，规则没有改变行为",
                          (long)same];
            } else if (filtered + blocked + cleaned + finished + changed == 0 && noEffect >= 3) {
                reason = [NSString stringWithFormat:@"疑似无效：命中 %ld 次但没过滤掉任何广告条目（过滤条件没匹配上）",
                          (long)noEffect];
            } else if (action == FLEXingRuleActionAutoCleanAdSubviews && cleaned == 0 && hits >= 3) {
                reason = [NSString stringWithFormat:@"疑似无效：布局命中 %ld 次但未清扫到广告类子视图",
                          (long)hits];
            } else if (dirty >= 2 && dirty > clean) {
                NSString *adClass = entry[@"methodScreenClass"];
                reason = [NSString stringWithFormat:@"疑似无效：命中后屏幕观察仍见广告类视图（%ld 次仍见 / %ld 次未见%@）",
                          (long)dirty, (long)clean,
                          ([adClass isKindOfClass:[NSString class]] && adClass.length > 0)
                              ? [NSString stringWithFormat:@"，如 %@", adClass] : @""];
            }
            return factText.length > 0 ? [NSString stringWithFormat:@"%@；%@", reason, factText] : reason;
        }
        case FLEXingMethodEffectVerdictNone:
        default:
            if (hits > 0) return [NSString stringWithFormat:@"命中 %ld 次 · 无效果证据", (long)hits];
            return @"尚未命中";
    }
}

/// 注入侧上报方法层效果事件：只更新统计字段，不改视图。
void FLEXingRuleAuditNoteMethodEvent(NSString *uuid, NSDictionary *meta, NSString *event,
                                     NSInteger amount, double origValue, double ruleValue) {
    if (![uuid isKindOfClass:[NSString class]] || uuid.length == 0) return;
    if (![event isKindOfClass:[NSString class]] || event.length == 0) return;
    if (![meta isKindOfClass:[NSDictionary class]]) return;

    NSInteger delta = amount > 0 ? amount : 1;
    [FLEXingAuditLock() lock];
    NSMutableDictionary *entry = FLEXingAuditEnsureEntryLocked(
        uuid, [meta[@"action"] integerValue], MAX([meta[@"layer"] integerValue], (NSInteger)1),
        meta[@"className"], meta[@"name"], meta[@"selector"]);
    NSString *className = meta[@"className"];
    if ([className isKindOfClass:[NSString class]] && className.length > 0) {
        entry[@"lastClass"] = className;
        NSMutableArray *classes = entry[@"classes"];
        if ([classes isKindOfClass:[NSMutableArray class]] && ![classes containsObject:className]) {
            if (classes.count < 8) [classes addObject:className];
            entry[@"classCount"] = @([entry[@"classCount"] integerValue] + 1);
        }
    }
    entry[@"lastAt"] = @([NSDate date].timeIntervalSince1970);

    if ([event isEqualToString:@"filtered"]) {
        entry[@"methodFiltered"] = @(FLEXingAuditMethodNumber(entry, @"methodFiltered") + delta);
    } else if ([event isEqualToString:@"blocked"]) {
        entry[@"methodBlocked"] = @(FLEXingAuditMethodNumber(entry, @"methodBlocked") + delta);
    } else if ([event isEqualToString:@"cleaned"]) {
        entry[@"methodCleaned"] = @(FLEXingAuditMethodNumber(entry, @"methodCleaned") + delta);
    } else if ([event isEqualToString:@"finished"]) {
        entry[@"methodFinished"] = @(FLEXingAuditMethodNumber(entry, @"methodFinished") + delta);
    } else if ([event isEqualToString:@"finishMissing"]) {
        entry[@"methodFinishMissing"] = @(FLEXingAuditMethodNumber(entry, @"methodFinishMissing") + delta);
    } else if ([event isEqualToString:@"noEffect"]) {
        entry[@"methodNoEffect"] = @(FLEXingAuditMethodNumber(entry, @"methodNoEffect") + delta);
    } else if ([event isEqualToString:@"probeChanged"]) {
        entry[@"methodProbeChanged"] = @(FLEXingAuditMethodNumber(entry, @"methodProbeChanged") + delta);
        entry[@"methodProbeOrig"] = @(origValue);
        entry[@"methodProbeRule"] = @(ruleValue);
    } else if ([event isEqualToString:@"probeSame"]) {
        entry[@"methodProbeSame"] = @(FLEXingAuditMethodNumber(entry, @"methodProbeSame") + delta);
        entry[@"methodProbeOrig"] = @(origValue);
        entry[@"methodProbeRule"] = @(ruleValue);
    }
    [FLEXingAuditLock() unlock];

    FLEXingAuditScheduleFlush();
}

// ─── 屏幕旁证扫描（主线程、只读） ──────────────────────────────────────────────

static int32_t gFLEXingMethodScreenProbeInFlight = 0;

static BOOL FLEXingAuditAcquireScreenProbeSlot(void) {
    // 同一时刻最多 4 个屏幕观察在途，避免启动瞬间几十条规则同时扫窗口。
    int32_t n = __sync_fetch_and_add(&gFLEXingMethodScreenProbeInFlight, 1);
    if (n >= 4) {
        __sync_fetch_and_sub(&gFLEXingMethodScreenProbeInFlight, 1);
        return NO;
    }
    return YES;
}

static void FLEXingAuditReleaseScreenProbeSlot(void) {
    __sync_fetch_and_sub(&gFLEXingMethodScreenProbeInFlight, 1);
}

/// 扫描时排除系统类 / FLEX 自身类：它们不是广告视图，也不该被误判。
static BOOL FLEXingAuditScreenClassExcluded(NSString *name) {
    if (name.length == 0) return YES;
    static NSArray<NSString *> *prefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[@"UI", @"_UI", @"WK", @"NS", @"FLEXing", @"FlexPatch", @"FLEX", @"FHS"];
    });
    for (NSString *prefix in prefixes) {
        if ([name hasPrefix:prefix]) return YES;
    }
    return NO;
}

static NSString *FLEXingAuditFirstVisibleAdLikeSubtree(UIView *view, UIView *window,
                                                        NSString *bundleID, NSInteger depth,
                                                        NSInteger *budget) {
    if (!view || !window || depth > 14 || !budget || *budget <= 0) return @"";
    (*budget)--;
    NSString *name = NSStringFromClass(view.class) ?: @"";
    if (!FLEXingAuditScreenClassExcluded(name) &&
        FLEXingAuditClassNameLooksLikeAd(bundleID, name) &&
        FLEXingAuditViewOnScreen(view)) {
        CGRect inWindow = [view convertRect:view.bounds toView:window];
        CGRect visible = CGRectIntersection(inWindow, window.bounds);
        if (!CGRectIsNull(visible) && !CGRectIsEmpty(visible) &&
            CGRectGetWidth(visible) >= 12.0 && CGRectGetHeight(visible) >= 12.0) {
            return name;
        }
    }
    for (UIView *subview in view.subviews) {
        if (*budget <= 0) break;
        NSString *hit = FLEXingAuditFirstVisibleAdLikeSubtree(subview, window, bundleID,
                                                              depth + 1, budget);
        if (hit.length > 0) return hit;
    }
    return @"";
}

/// 当前屏幕上第一个可见的广告语义视图类名；没有返回空串；还没有可观察的窗口返回 nil
/// （窗口没就绪时不能把「没扫到广告」记成干净样本）。只在主线程调用。
static NSString *FLEXingAuditFirstVisibleAdLikeClass(void) {
    if (![NSThread isMainThread]) return nil;
    NSArray<UIWindow *> *windows = UIApplication.sharedApplication.windows;
    if (windows.count == 0) return nil;
    NSString *bundleID = FLEXingAuditCurrentBundleID();
    BOOL hasObservableWindow = NO;
    for (UIWindow *window in windows) {
        if (![window isKindOfClass:[UIWindow class]]) continue;
        if (window.hidden || window.alpha <= 0.01) continue;
        CGRect bounds = window.bounds;
        if (bounds.size.width < 40.0 || bounds.size.height < 40.0) continue;
        // 跳过 FLEX 自己的面板窗口，避免把插件界面里的视图当成广告。
        NSString *windowClass = NSStringFromClass(window.class) ?: @"";
        NSString *rootClass = NSStringFromClass(window.rootViewController.class) ?: @"";
        if ([windowClass hasPrefix:@"FLEX"] || [windowClass hasPrefix:@"FlexPatch"] ||
            [rootClass hasPrefix:@"FLEXing"] || [rootClass hasPrefix:@"FLEX"]) continue;
        hasObservableWindow = YES;

        NSInteger budget = 700;
        NSString *hit = FLEXingAuditFirstVisibleAdLikeSubtree(window, window, bundleID, 0, &budget);
        if (hit.length > 0) return hit;
    }
    return hasObservableWindow ? @"" : nil;
}

static void FLEXingAuditRecordMethodScreenResult(NSString *uuid, NSDictionary *meta,
                                                 NSString *visibleAdClass) {
    NSString *uuidCopy = [uuid isKindOfClass:[NSString class]] ? uuid : @"";
    if (uuidCopy.length == 0 || ![meta isKindOfClass:[NSDictionary class]]) return;
    BOOL dirty = ([visibleAdClass isKindOfClass:[NSString class]] && visibleAdClass.length > 0);

    [FLEXingAuditLock() lock];
    NSMutableDictionary *entry = FLEXingAuditEnsureEntryLocked(
        uuidCopy, [meta[@"action"] integerValue], MAX([meta[@"layer"] integerValue], (NSInteger)1),
        meta[@"className"], meta[@"name"], meta[@"selector"]);
    NSString *key = dirty ? @"methodScreenDirty" : @"methodScreenClean";
    entry[key] = @(FLEXingAuditMethodNumber(entry, key) + 1);
    if (dirty) entry[@"methodScreenClass"] = visibleAdClass;
    entry[@"lastAt"] = @([NSDate date].timeIntervalSince1970);
    [FLEXingAuditLock() unlock];

    FLEXingAuditScheduleFlush();
}

void FLEXingRuleAuditScheduleMethodScreenProbe(NSString *uuid, NSDictionary *meta) {
    if (![uuid isKindOfClass:[NSString class]] || uuid.length == 0) return;
    if (![meta isKindOfClass:[NSDictionary class]]) return;
    if (!FLEXingAuditAcquireScreenProbeSlot()) return;

    NSString *uuidCopy = [uuid copy];
    NSDictionary *metaCopy = [meta copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAuditFirstLookDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSString *visible = FLEXingAuditFirstVisibleAdLikeClass();
        if (!visible) {
            // 窗口还没就绪 / 已不可观察：不计样本，免得把「界面还没出来」误算成没有广告。
            FLEXingAuditReleaseScreenProbeSlot();
            return;
        }
        if (visible.length == 0) {
            FLEXingAuditRecordMethodScreenResult(uuidCopy, metaCopy, @"");
            FLEXingAuditReleaseScreenProbeSlot();
            return;
        }
        // 仍有广告类视图在屏上：给结束流程 / 收起留一个周期再看一眼。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(kAuditSecondLookDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSString *again = FLEXingAuditFirstVisibleAdLikeClass();
            // 复查时窗口已消失同样算干净（结束流程把窗口关了），nil 归为空串。
            FLEXingAuditRecordMethodScreenResult(uuidCopy, metaCopy, again ?: @"");
            FLEXingAuditReleaseScreenProbeSlot();
        });
    });
}

// ─── 记录 ────────────────────────────────────────────────────────────────────

@interface FLEXingRuleAudit ()
- (void)_bumpHitForUUID:(NSString *)uuid
                 action:(FLEXingRuleAction)action
              className:(NSString *)className
                   name:(NSString *)name
               selector:(NSString *)selector;
- (BOOL)_shouldSampleUUID:(NSString *)uuid;
+ (void)_recordVerdict:(FLEXingRuleAuditVerdict)verdict
               forUUID:(NSString *)uuid
                 frame:(CGRect)frame
             rowHeight:(CGFloat)rowHeight
              rowFound:(BOOL)rowFound;
@end

@implementation FLEXingRuleAudit

+ (instancetype)sharedAudit {
    static FLEXingRuleAudit *audit;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ audit = [FLEXingRuleAudit new]; });
    return audit;
}

- (void)auditRule:(FLEXingRule *)rule appliedToView:(UIView *)view {
    if (!rule || !view) return;
    // 头文件承诺「非主线程自动转主线程登记」：bounds / superview /
    // indexPathForCell 都是主线程专属，这里必须真的兑现。
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self auditRule:rule appliedToView:view];
        });
        return;
    }

    NSString *uuid = rule.ruleUUID;
    if (uuid.length == 0) return;

    FLEXingRuleAction action = rule.action;
    NSString *className = NSStringFromClass(view.class) ?: @"";
    NSString *name = rule.name;
    NSString *selector = rule.selector;

    // 命中先记上（动作不核查的也记，列表里能看到「跑过」）。
    [self _bumpHitForUUID:uuid
                   action:action
                className:className
                     name:name
                 selector:selector];

    if (!FLEXingAuditActionObservable(action)) return;
    if (![self _shouldSampleUUID:uuid]) return;

    // 命中时所处的逻辑条目。cell 复用后同一个 UIView 展示的是另一条内容，
    // 那时「又看得见了」并不等于「规则被覆盖」，不能据此硬判无效。
    NSString *initialIdentity = FLEXingAuditRowIdentity(view);
    __weak UIView *weakView = view;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAuditFirstLookDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIView *strongView = weakView;
        if (!strongView) {
            [[self class] _recordVerdict:FLEXingRuleAuditVerdictOffscreen
                                 forUUID:uuid
                                   frame:CGRectZero
                               rowHeight:0
                                rowFound:NO];
            return;
        }
        // 条目已经换了：这次命中无法坐实，按「未判定」记，别污染统计。
        if (initialIdentity.length > 0 &&
            ![initialIdentity isEqualToString:FLEXingAuditRowIdentity(strongView)]) {
            [[self class] _recordVerdict:FLEXingRuleAuditVerdictOffscreen
                                 forUUID:uuid
                                   frame:CGRectZero
                               rowHeight:0
                                rowFound:NO];
            return;
        }

        CGFloat rowHeight = 0;
        BOOL rowFound = NO;
        FLEXingRuleAuditVerdict verdict =
            FLEXingAuditVerdictForAction(action, strongView, &rowHeight, &rowFound);
        if (verdict == FLEXingRuleAuditVerdictSkip) return;

        if (verdict == FLEXingRuleAuditVerdictEffective ||
            verdict == FLEXingRuleAuditVerdictOffscreen) {
            [[self class] _recordVerdict:verdict
                                 forUUID:uuid
                                   frame:strongView.frame
                               rowHeight:rowHeight
                                rowFound:rowFound];
            return;
        }

        // 空白 / 无效：占位自愈可能还在路上，给它一个周期再下结论。
        NSString *firstKey = FLEXingAuditKeyForVerdict(verdict);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAuditSecondLookDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIView *again = weakView;
            if (!again) {
                // 复查前滚走了：首查的结论无法坐实，按「未判定」记，别污染统计。
                [[self class] _recordVerdict:FLEXingRuleAuditVerdictOffscreen
                                     forUUID:uuid
                                       frame:CGRectZero
                                   rowHeight:0
                                    rowFound:NO];
                return;
            }
            if (initialIdentity.length > 0 &&
                ![initialIdentity isEqualToString:FLEXingAuditRowIdentity(again)]) {
                [[self class] _recordVerdict:FLEXingRuleAuditVerdictOffscreen
                                     forUUID:uuid
                                       frame:CGRectZero
                                   rowHeight:0
                                    rowFound:NO];
                return;
            }

            CGFloat rowHeight2 = 0;
            BOOL rowFound2 = NO;
            FLEXingRuleAuditVerdict second =
                FLEXingAuditVerdictForAction(action, again, &rowHeight2, &rowFound2);
            if (second == FLEXingRuleAuditVerdictSkip) {
                second = FLEXingRuleAuditVerdictOffscreen;
            }
            NSLog(@"[FlexPatch] 规则检查 %@：首查 %@ → 复查 %@（行高 %.1f）",
                  [uuid substringToIndex:MIN(uuid.length, 8)],
                  firstKey ?: @"?",
                  FLEXingRuleAuditVerdictDisplayName(FLEXingAuditKeyForVerdict(second)),
                  rowHeight2);
            [[self class] _recordVerdict:second
                                 forUUID:uuid
                                   frame:again.frame
                               rowHeight:rowHeight2
                                rowFound:rowFound2];
        });
    });
}

- (void)_bumpHitForUUID:(NSString *)uuid
                 action:(FLEXingRuleAction)action
              className:(NSString *)className
                   name:(NSString *)name
               selector:(NSString *)selector {
    if (uuid.length == 0) return;

    [FLEXingAuditLock() lock];
    // 影响面：这条规则到底命中了多少个不同的类。
    // 批量加的功能不明规则最常见的特征就是「一装上去影响十几个类」。
    NSMutableDictionary *entry = FLEXingAuditEnsureEntryLocked(uuid, action, 0, className, name, selector);
    entry[@"hits"] = @([entry[@"hits"] integerValue] + 1);
    entry[@"lastAt"] = @([NSDate date].timeIntervalSince1970);
    if (className.length > 0) {
        entry[@"lastClass"] = className;
        NSMutableArray *classes = entry[@"classes"];
        if ([classes isKindOfClass:[NSMutableArray class]] && ![classes containsObject:className]) {
            if (classes.count < 8) [classes addObject:className];
            entry[@"classCount"] = @([entry[@"classCount"] integerValue] + 1);
        }
    }
    [FLEXingAuditLock() unlock];
}

- (BOOL)_shouldSampleUUID:(NSString *)uuid {
    if (uuid.length == 0) return NO;

    [FLEXingAuditLock() lock];
    NSInteger count = [FLEXingAuditSampleCounts()[uuid] integerValue];
    BOOL allowed = YES;
    if (count >= kAuditMaxSamplesPerRule) {
        allowed = (arc4random_uniform(kAuditSparseSampleDenominator) == 0);
    }
    if (allowed) FLEXingAuditSampleCounts()[uuid] = @(count + 1);
    [FLEXingAuditLock() unlock];
    return allowed;
}

+ (void)_recordVerdict:(FLEXingRuleAuditVerdict)verdict
               forUUID:(NSString *)uuid
                 frame:(CGRect)frame
             rowHeight:(CGFloat)rowHeight
              rowFound:(BOOL)rowFound {
    NSString *key = FLEXingAuditKeyForVerdict(verdict);
    if (uuid.length == 0 || key.length == 0) return;

    [FLEXingAuditLock() lock];
    NSMutableDictionary *entry = FLEXingAuditEntries()[uuid];
    BOOL needFlush = NO;
    if (entry) {
        entry[@"samples"] = @([entry[@"samples"] integerValue] + 1);
        entry[key] = @([entry[key] integerValue] + 1);
        entry[@"lastAt"] = @([NSDate date].timeIntervalSince1970);
        // 「未判定」只说明这次采样时视图滚走 / 被复用，不能覆盖之前已经拿到的
        // 有效 / 空白 / 无效结论 —— 否则一条稳定生效的规则会因最后一次滑动
        // 把徽标翻成「未判定」，用户看到满屏「未判定」找不到真正起作用的规则。
        if (verdict != FLEXingRuleAuditVerdictOffscreen) {
            entry[@"lastVerdict"] = key;
            entry[@"lastRowHeight"] = @(rowFound ? rowHeight : 0);
            entry[@"lastFrame"] = NSStringFromCGRect(frame);
        }
        // 按 App 版本累计「无效」：同一版本只记一次，换版本仍在无效才继续累加；
        // 出现有效样本立即清零（说明规则在当前版本已经修好了）。
        if (verdict == FLEXingRuleAuditVerdictIneffective) {
            NSString *ver = FLEXingAuditAppVersion();
            if (![entry[@"badVersion"] isEqual:ver]) {
                entry[@"badRuns"] = @([entry[@"badRuns"] integerValue] + 1);
                entry[@"badVersion"] = ver;
            }
        } else if (verdict == FLEXingRuleAuditVerdictEffective) {
            entry[@"badRuns"] = @0;
            entry[@"badVersion"] = @"";
        }
        needFlush = YES;
    }
    [FLEXingAuditLock() unlock];

    if (needFlush) FLEXingAuditScheduleFlush();
}

// ─── 快照 / 落盘 ─────────────────────────────────────────────────────────────

/// 同一规则两份记录时取样本更多的；样本相同取更近的。不做计数相加 ——
/// 两份可能来自不同容器镜像，相加会把一次命中算两次。
static void FLEXingAuditMergeEntry(NSMutableDictionary *merged,
                                   NSString *uuid,
                                   NSDictionary *entry) {
    if (uuid.length == 0 || ![entry isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *existing = merged[uuid];
    if (!existing) { merged[uuid] = entry; return; }

    NSInteger newSamples = [entry[@"samples"] integerValue];
    NSInteger oldSamples = [existing[@"samples"] integerValue];
    if (newSamples > oldSamples) { merged[uuid] = entry; return; }
    if (newSamples < oldSamples) return;

    double newLast = [entry[@"lastAt"] doubleValue];
    double oldLast = [existing[@"lastAt"] doubleValue];
    if (newLast >= oldLast) merged[uuid] = entry;
}

+ (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)snapshotForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return @{};

    NSMutableDictionary *merged = [NSMutableDictionary dictionary];

    // 1) 容器落盘（注入进程只看得到自己；管理 App 扫到全部）。
    //    同一 rule 在多份镜像里时取样本更多的。
    for (NSString *path in FLEXingAppContainerPreferencePaths(FLEXingRuleAuditFileName)) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) continue;
        NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![payload isKindOfClass:[NSDictionary class]]) continue;
        if (![payload[@"bundleIdentifier"] isEqual:bundleID]) continue;

        NSDictionary *rules = payload[@"rules"];
        if (![rules isKindOfClass:[NSDictionary class]]) continue;
        for (NSString *uuid in rules) {
            FLEXingAuditMergeEntry(merged, uuid, rules[uuid]);
        }
    }

    // 2) 本进程内存最后覆盖：本轮运行才是用户此刻看到的东西，
    //    上一轮跑出来的大样本不能盖住它（否则「刚滑完还是旧结果」）。
    BOOL isCurrentProcess = [bundleID isEqualToString:FLEXingAuditCurrentBundleID()];
    if (isCurrentProcess) {
        [FLEXingAuditLock() lock];
        for (NSString *uuid in FLEXingAuditEntries()) {
            merged[uuid] = [FLEXingAuditEntries()[uuid] copy];
        }
        [FLEXingAuditLock() unlock];
    }
    return merged;
}

+ (NSDictionary<NSString *, NSDictionary<NSString *, NSDictionary<NSString *, id> *> *> *)allSnapshots {
    NSMutableDictionary<NSString *, NSMutableDictionary *> *result = [NSMutableDictionary dictionary];

    void (^absorb)(NSString *, NSDictionary *) = ^(NSString *bundleID, NSDictionary *rules) {
        if (bundleID.length == 0 || ![rules isKindOfClass:[NSDictionary class]]) return;
        NSMutableDictionary *bucket = result[bundleID];
        if (!bucket) { bucket = [NSMutableDictionary dictionary]; result[bundleID] = bucket; }
        for (NSString *uuid in rules) {
            FLEXingAuditMergeEntry(bucket, uuid, rules[uuid]);
        }
    };

    for (NSString *path in FLEXingAppContainerPreferencePaths(FLEXingRuleAuditFileName)) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) continue;
        NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![payload isKindOfClass:[NSDictionary class]]) continue;
        absorb(payload[@"bundleIdentifier"], payload[@"rules"]);
    }

    // 本进程内存仍然是最后覆盖（同 snapshotForBundle:）。
    NSString *currentBundleID = FLEXingAuditCurrentBundleID();
    if (currentBundleID.length > 0) {
        [FLEXingAuditLock() lock];
        NSMutableDictionary *local = [NSMutableDictionary dictionary];
        for (NSString *uuid in FLEXingAuditEntries()) {
            local[uuid] = [FLEXingAuditEntries()[uuid] copy];
        }
        [FLEXingAuditLock() unlock];

        NSMutableDictionary *bucket = result[currentBundleID];
        if (!bucket) { bucket = [NSMutableDictionary dictionary]; result[currentBundleID] = bucket; }
        for (NSString *uuid in local) {
            bucket[uuid] = local[uuid];
        }
    }
    return result;
}

+ (BOOL)writeSnapshotForBundle:(NSString *)bundleID {
    NSString *bid = bundleID.length > 0 ? bundleID : FLEXingAuditCurrentBundleID();
    if (bid.length == 0) return NO;
    // 只有本进程才有资格写自己的容器：别的 App 的记录不属于我们。
    if (![bid isEqualToString:FLEXingAuditCurrentBundleID()]) return NO;

    // 写的是「本轮运行」的画像，不合并磁盘旧数据 —— 否则上一轮的大样本
    // 会把本轮刚采到的小样本挤掉，页面永远显示上一次的结果。
    NSMutableDictionary *rules = [NSMutableDictionary dictionary];
    [FLEXingAuditLock() lock];
    for (NSString *uuid in FLEXingAuditEntries()) {
        rules[uuid] = [FLEXingAuditEntries()[uuid] copy];
    }
    [FLEXingAuditLock() unlock];
    if (rules.count == 0) return NO;

    NSDictionary *payload = @{
        @"bundleIdentifier": bid,
        @"updatedAt": @([NSDate date].timeIntervalSince1970),
        @"rules": rules,
    };
    NSData *data = nil;
    // 顶层一定可序列化，但条目来自运行时字典，保险起见仍然兜住异常。
    @try {
        data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    } @catch (__unused NSException *exception) {
        data = nil;
    }
    if (!data) return NO;

    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                             NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return NO;
    NSString *directory = [library stringByAppendingPathComponent:@"Preferences"];
    NSString *path = [directory stringByAppendingPathComponent:FLEXingRuleAuditFileName];

    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    BOOL ok = [data writeToFile:path atomically:YES];
    if (ok) chmod(path.fileSystemRepresentation, 0666);
    return ok;
}

+ (NSString *)summaryLineForEntry:(NSDictionary *)entry {
    if (![entry isKindOfClass:[NSDictionary class]]) return @"未上报命中/装载状态";

    // 方法层规则用自己的效果证据说话：命中只证明钩子跑过，要看它实际改了什么。
    if (FLEXingRuleAuditEntryIsMethodRule(entry)) {
        NSString *methodLine = FLEXingRuleAuditMethodEvidenceText(entry);
        if (methodLine.length > 0) return methodLine;
    }

    NSInteger samples = [entry[@"samples"] integerValue];
    NSInteger hits = [entry[@"hits"] integerValue];
    if (samples <= 0) {
        if (hits > 0) return [NSString stringWithFormat:@"命中 %ld 次 · 未采样可见性", (long)hits];
        NSString *status = entry[@"status"];
        if ([status isKindOfClass:[NSString class]] && status.length > 0) return @"尚未命中";
        return @"尚未命中";
    }
    NSInteger effective = [entry[FLEXingRuleAuditVerdictKeyEffective] integerValue];
    NSInteger blank = [entry[FLEXingRuleAuditVerdictKeyBlank] integerValue];
    NSInteger ineffective = [entry[FLEXingRuleAuditVerdictKeyIneffective] integerValue];
    NSInteger offscreen = [entry[FLEXingRuleAuditVerdictKeyOffscreen] integerValue];
    NSMutableString *line = [NSMutableString stringWithFormat:
        @"命中 %ld 次 · 有效 %ld · 空白 %ld · 无效 %ld",
        (long)MAX(hits, samples), (long)effective, (long)blank, (long)ineffective];
    if (offscreen > 0) [line appendFormat:@" · 未判定 %ld", (long)offscreen];
    return line;
}

+ (NSDictionary<NSString *, id> *)diagnosticsForBundle:(NSString *)bundleID {
    NSDictionary *snapshot = [self snapshotForBundle:bundleID];
    NSMutableArray *problems = [NSMutableArray array];
    NSInteger total = 0, sampled = 0, effective = 0, blank = 0, ineffective = 0;
    NSMutableArray<NSDictionary *> *superseded = [NSMutableArray array];

    for (NSString *uuid in snapshot) {
        NSDictionary *entry = snapshot[uuid];
        total++;
        FLEXingRuleAction act = (FLEXingRuleAction)[entry[@"action"] integerValue];
        if (FLEXingRuleActionIsSuperseded(act) && superseded.count < 40) {
            NSString *advice = FLEXingRuleActionAdvisory(act);
            [superseded addObject:@{
                @"ruleUUID": uuid,
                @"className": entry[@"lastClass"] ?: entry[@"className"] ?: @"",
                @"action": @(act),
                @"advisory": advice ?: @"",
            }];
        }
        if ([entry[@"samples"] integerValue] > 0) sampled++;
        effective   += [entry[FLEXingRuleAuditVerdictKeyEffective] integerValue];
        blank       += [entry[FLEXingRuleAuditVerdictKeyBlank] integerValue];
        ineffective += [entry[FLEXingRuleAuditVerdictKeyIneffective] integerValue];

        if (FLEXingRuleAuditEntryHasProblem(entry) && problems.count < 40) {
            [problems addObject:@{
                @"ruleUUID": uuid,
                @"className": entry[@"lastClass"] ?: entry[@"className"] ?: @"",
                @"action": @([entry[@"action"] integerValue]),
                @"summary": [self summaryLineForEntry:entry],
                @"lastVerdict": entry[@"lastVerdict"] ?: @"",
                @"lastRowHeight": entry[@"lastRowHeight"] ?: @0,
                @"lastFrame": entry[@"lastFrame"] ?: @"",
                @"badRuns": entry[@"badRuns"] ?: @0,
                @"shouldRetire": @(FLEXingRuleAuditEntryShouldRetire(entry)),
            }];
        }
    }
    return @{
        @"rules": @(total),
        @"sampled": @(sampled),
        @"effective": @(effective),
        @"blank": @(blank),
        @"ineffective": @(ineffective),
        @"problems": problems,
        @"retireCandidates": @([[problems filteredArrayUsingPredicate:
            [NSPredicate predicateWithBlock:^BOOL(id evaluatedObject, NSDictionary *bindings) {
                (void)bindings;
                return [evaluatedObject[@"shouldRetire"] boolValue];
            }]] count]),
        @"supersededActionCount": @(superseded.count),
        @"supersededActions": [superseded copy],
        @"reading": @"blank = 视图藏住了但行还占高（交给 F6 占位自愈或数据层）；整页广告位（翻页器独占一页）同样记 blank，但属结构性留白、F6 不处理，需数据层剔除该页或跳过空白页；ineffective = 命中后仍看得见；"
                    "supersededActions = F6 接管后已无必要 / 已下线的旧动作，建议停用但不会自动改规则。",
    };
}

+ (void)resetForBundle:(NSString *)bundleID {
    NSString *bid = bundleID.length > 0 ? bundleID : FLEXingAuditCurrentBundleID();
    if (bid.length == 0) return;

    if ([bid isEqualToString:FLEXingAuditCurrentBundleID()]) {
        [FLEXingAuditLock() lock];
        [FLEXingAuditEntries() removeAllObjects];
        [FLEXingAuditSampleCounts() removeAllObjects];
        [FLEXingAuditLock() unlock];
    }

    // 管理 App 里 bundleID 指向别的 App：要删的是那个 App 容器里的文件。
    // 旧实现只删 NSHomeDirectory() 下自己容器的那一份，用户点「清除」后
    // 目标 App 的记录其实纹丝不动，下次打开还是旧结论。
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in FLEXingAppContainerPreferencePaths(FLEXingRuleAuditFileName)) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) continue;
        NSDictionary *payload = nil;
        @try {
            payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        } @catch (__unused NSException *e) { }
        if (![payload isKindOfClass:[NSDictionary class]]) continue;
        NSString *owner = payload[@"bundleIdentifier"];
        if (![owner isKindOfClass:[NSString class]] || ![owner isEqualToString:bid]) continue;
        [fm removeItemAtPath:path error:nil];
    }

    // 落盘文件损坏、解析不出 bundleIdentifier 时，本进程那一份也要能清掉。
    if ([bid isEqualToString:FLEXingAuditCurrentBundleID()]) {
        NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                                 NSUserDomainMask, YES) firstObject];
        if (library.length == 0) return;
        NSString *path = [[library stringByAppendingPathComponent:@"Preferences"]
                          stringByAppendingPathComponent:FLEXingRuleAuditFileName];
        [fm removeItemAtPath:path error:nil];
    }
}

static NSUInteger FLEXingAuditRewriteRecordsForBundle(NSString *bundleID,
                                                      BOOL (^shouldRemove)(NSString *uuid)) {
    if (bundleID.length == 0 || !shouldRemove) return 0;
    NSMutableSet<NSString *> *removed = [NSMutableSet set];

    if ([bundleID isEqualToString:FLEXingAuditCurrentBundleID()]) {
        [FLEXingAuditLock() lock];
        NSArray<NSString *> *keys = [FLEXingAuditEntries().allKeys copy];
        for (NSString *uuid in keys) {
            if (!shouldRemove(uuid)) continue;
            [FLEXingAuditEntries() removeObjectForKey:uuid];
            [FLEXingAuditSampleCounts() removeObjectForKey:uuid];
            [removed addObject:uuid];
        }
        [FLEXingAuditLock() unlock];
        if (removed.count > 0) FLEXingAuditScheduleFlush();
    }

    for (NSString *path in FLEXingAppContainerPreferencePaths(FLEXingRuleAuditFileName)) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data.length) continue;
        NSDictionary *payload = nil;
        @try {
            payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        } @catch (__unused NSException *exception) {
            payload = nil;
        }
        if (![payload isKindOfClass:[NSDictionary class]]) continue;
        if (![payload[@"bundleIdentifier"] isEqualToString:bundleID]) continue;
        NSDictionary *rules = payload[@"rules"];
        if (![rules isKindOfClass:[NSDictionary class]]) continue;

        NSMutableDictionary *kept = [NSMutableDictionary dictionary];
        BOOL changed = NO;
        for (NSString *uuid in rules) {
            id entry = rules[uuid];
            if (shouldRemove(uuid)) {
                [removed addObject:uuid];
                changed = YES;
            } else if (entry) {
                kept[uuid] = entry;
            }
        }
        if (!changed) continue;

        NSMutableDictionary *updated = [payload mutableCopy];
        updated[@"rules"] = [kept copy];
        updated[@"updatedAt"] = @([[NSDate date] timeIntervalSince1970]);
        NSData *out = nil;
        @try {
            out = [NSJSONSerialization dataWithJSONObject:updated options:0 error:nil];
        } @catch (__unused NSException *exception) {
            out = nil;
        }
        if (out && [out writeToFile:path atomically:YES]) {
            chmod(path.fileSystemRepresentation, 0666);
        }
    }
    return removed.count;
}

+ (NSUInteger)removeRecordsForUUIDs:(NSArray<NSString *> *)uuids forBundle:(NSString *)bundleID {
    NSSet<NSString *> *targets = [NSSet setWithArray:(uuids ?: @[])];
    if (targets.count == 0 || bundleID.length == 0) return 0;
    return FLEXingAuditRewriteRecordsForBundle(bundleID, ^BOOL(NSString *uuid) {
        return [targets containsObject:uuid];
    });
}

+ (NSUInteger)pruneRecordsNotInUUIDs:(NSSet<NSString *> *)validUUIDs forBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return 0;
    NSSet<NSString *> *valid = validUUIDs ?: [NSSet set];
    return FLEXingAuditRewriteRecordsForBundle(bundleID, ^BOOL(NSString *uuid) {
        return ![valid containsObject:uuid];
    });
}

+ (NSString *)detailTextForRule:(FLEXingRule *)rule
                          entry:(NSDictionary *)entry
                       hitCount:(NSInteger)hitCount {
    NSMutableString *text = [NSMutableString string];

    if (rule) {
        [text appendFormat:@"规则：%@\n", rule.name.length > 0 ? rule.name : (rule.deduplicationKey ?: @"—")];
        [text appendFormat:@"规则开关：%@ · 动作：%@（%@）\n",
                          rule.enabled ? @"启用" : @"已禁用",
                          FLEXingRuleActionDisplayName(rule.action),
                          FLEXingRuleLayerShortName(rule.layer)];
        if (rule.className.length > 0) [text appendFormat:@"类：%@\n", rule.className];
        if (rule.selector.length > 0) {
            [text appendFormat:@"方法：%@%@\n", rule.isClassMethod ? @"+" : @"-", rule.selector];
        }
        NSString *runtimeStatus = [entry isKindOfClass:[NSDictionary class]] ? entry[@"status"] : nil;
        if (![runtimeStatus isKindOfClass:[NSString class]] || runtimeStatus.length == 0) {
            runtimeStatus = rule.installStatus;
        }
        if (runtimeStatus.length > 0) {
            NSString *statusDetail = FLEXingRuleAuditStatusIsInstalled(runtimeStatus)
                ? @""
                : [NSString stringWithFormat:@"（%@）",
                   FLEXingRuleInstallStatusDisplayText(runtimeStatus, rule.enabled)];
            [text appendFormat:@"注入状态：%@%@\n",
                FLEXingRuleAuditInstallStatusShortText(runtimeStatus, rule.enabled),
                statusDetail];
        } else if (hitCount > 0) {
            [text appendString:@"注入状态：已命中（目标 App 已上报命中，但未携带装载状态）\n"];
        } else {
            [text appendString:@"注入状态：未上报（目标 App 本次未运行 / 未注入，或规则尚未装载）\n"];
        }
        [text appendFormat:@"UUID：%@\n", rule.ruleUUID ?: @"—"];
        NSString *advisory = FLEXingRuleActionAdvisory(rule.action);
        if (advisory.length > 0) {
            [text appendFormat:@"\n─── 动作取舍 ───\n%@\n", advisory];
            if (FLEXingRuleActionIsSuperseded(rule.action)) {
                [text appendString:@"这个动作只保留兼容旧规则，插件不会自动停用或修改它。\n"];
            }
        }
    } else {
        [text appendString:@"（规则已不在本地列表中，只剩检查记录）\n"];
        if ([entry isKindOfClass:[NSDictionary class]]) {
            NSString *status = entry[@"status"];
            if ([status isKindOfClass:[NSString class]] && status.length > 0) {
                [text appendFormat:@"注入状态：%@\n",
                    FLEXingRuleAuditInstallStatusShortText(status, YES)];
            } else if (hitCount > 0) {
                [text appendString:@"注入状态：已命中（目标 App 已上报命中，但未携带装载状态）\n"];
            } else {
                [text appendString:@"注入状态：未上报（目标 App 本次未运行 / 未注入）\n"];
            }
        }
    }

    if ([entry isKindOfClass:[NSDictionary class]]) {
        [text appendFormat:@"\n─── 检查结果 ───\n"];
        [text appendFormat:@"%@\n", [self summaryLineForEntry:entry]];
        [text appendFormat:@"命中 %ld 次 · 采样 %ld 次\n",
                             (long)MAX(hitCount, [entry[@"hits"] integerValue]),
                             (long)[entry[@"samples"] integerValue]];
        BOOL methodRule = FLEXingRuleAuditEntryIsMethodRule(entry);
        if (methodRule) {
            FLEXingMethodEffectVerdict mv = FLEXingRuleAuditMethodVerdict(entry);
            NSString *verdictText = @"无效果证据（仅命中 / 尚未命中）";
            if (mv == FLEXingMethodEffectVerdictEffective) verdictText = @"有效（直接效果证据）";
            else if (mv == FLEXingMethodEffectVerdictProbableEffective) verdictText = @"疑似有效（仅屏幕旁证）";
            else if (mv == FLEXingMethodEffectVerdictSuspectIneffective) verdictText = @"疑似无效（有反证）";
            [text appendFormat:@"\n─── 方法层效果证据 ───\n判定：%@\n", verdictText];

            NSInteger mFiltered = FLEXingAuditMethodNumber(entry, @"methodFiltered");
            NSInteger mBlocked  = FLEXingAuditMethodNumber(entry, @"methodBlocked");
            NSInteger mCleaned  = FLEXingAuditMethodNumber(entry, @"methodCleaned");
            NSInteger mFinished = FLEXingAuditMethodNumber(entry, @"methodFinished");
            NSInteger mMissing  = FLEXingAuditMethodNumber(entry, @"methodFinishMissing");
            NSInteger mChanged  = FLEXingAuditMethodNumber(entry, @"methodProbeChanged");
            NSInteger mSame     = FLEXingAuditMethodNumber(entry, @"methodProbeSame");
            NSInteger mNoEffect = FLEXingAuditMethodNumber(entry, @"methodNoEffect");
            NSInteger mClean    = FLEXingAuditMethodNumber(entry, @"methodScreenClean");
            NSInteger mDirty    = FLEXingAuditMethodNumber(entry, @"methodScreenDirty");
            NSString *mAdClass  = [entry[@"methodScreenClass"] isKindOfClass:[NSString class]]
                                  ? entry[@"methodScreenClass"] : nil;

            if (mFiltered > 0) [text appendFormat:@"· 数据层过滤：累计移除 %ld 条广告条目\n", (long)mFiltered];
            if (mBlocked > 0)  [text appendFormat:@"· 广告插入拦截：累计拦截 %ld 次广告条目插入\n", (long)mBlocked];
            if (mCleaned > 0)  [text appendFormat:@"· 子视图清扫：累计隐藏 %ld 个广告类子视图\n", (long)mCleaned];
            if (mFinished + mMissing > 0) {
                [text appendFormat:@"· 结束流程：成功调用结束方法 %ld 次 · 宿主无结束方法 %ld 次\n",
                    (long)mFinished, (long)mMissing];
            }
            if (mChanged + mSame > 0) {
                [text appendFormat:@"· 返回值对照：改写 %ld 次 · 与原实现相同 %ld 次（最近一次：%@）\n",
                    (long)mChanged, (long)mSame, FLEXingAuditProbeArrowText(entry)];
            }
            if (mClean + mDirty > 0) {
                [text appendFormat:@"· 屏幕旁证：未见广告类视图 %ld 次 · 仍见 %ld 次%@\n",
                    (long)mClean, (long)mDirty,
                    (mDirty > 0 && mAdClass.length > 0) ? [NSString stringWithFormat:@"（最近仍见：%@）", mAdClass] : @""];
            }
            if (mNoEffect > 0) {
                [text appendFormat:@"· 空转样本：命中但本次没过滤掉任何广告条目 %ld 次\n", (long)mNoEffect];
            }
            [text appendString:@"说明：命中只证明钩子执行过，不等于有效。\n"
                              @"· 有效 = 过滤 / 拦截 / 清扫到广告数据、结束方法调用成功，或返回值与原实现对照不同；\n"
                              @"· 疑似有效 = 只有屏幕旁证（命中后 0.6~2.4s 扫描窗口未见可见的广告语义视图，可能受其它广告位影响）；\n"
                              @"· 疑似无效 = 返回值对照与原实现全相同 / 数据层动作命中却零效果 / 命中后屏幕仍见广告类视图；\n"
                              @"· 无效果证据 = 钩子跑过，但还没触发任何可观测效果（继续刷新 / 滚动页面让规则有机会作用到广告数据）。\n"];
        }
        NSInteger samples = [entry[@"samples"] integerValue];
        NSInteger effective = [entry[FLEXingRuleAuditVerdictKeyEffective] integerValue];
        NSInteger blank = [entry[FLEXingRuleAuditVerdictKeyBlank] integerValue];
        NSInteger ineffective = [entry[FLEXingRuleAuditVerdictKeyIneffective] integerValue];
        NSInteger offscreen = [entry[FLEXingRuleAuditVerdictKeyOffscreen] integerValue];
        NSString *lastVerdict = entry[@"lastVerdict"];
        if ([lastVerdict isKindOfClass:[NSString class]] && lastVerdict.length > 0 &&
            ![lastVerdict isEqual:FLEXingRuleAuditVerdictKeyOffscreen]) {
            [text appendFormat:@"最近判定：%@\n", FLEXingRuleAuditVerdictDisplayName(lastVerdict)];
        } else if (samples > 0 && effective == 0 && blank == 0 && ineffective == 0) {
            [text appendFormat:@"最近采样：未判定（%ld 次样本均因视图滚走 / Cell 复用无法坐实）\n",
                (long)offscreen];
        }
        double rowHeight = [entry[@"lastRowHeight"] doubleValue];
        if (rowHeight > 0) [text appendFormat:@"最近行高：%.1f\n", rowHeight];
        NSString *frame = entry[@"lastFrame"];
        if ([frame isKindOfClass:[NSString class]] && frame.length > 0 &&
            ![frame isEqualToString:NSStringFromCGRect(CGRectZero)]) {
            [text appendFormat:@"最近 frame：%@\n", frame];
        }
        NSString *lastClass = entry[@"lastClass"];
        if ([lastClass isKindOfClass:[NSString class]] && lastClass.length > 0) {
            [text appendFormat:@"最近命中类：%@\n", lastClass];
        }
        NSInteger classCount = [entry[@"classCount"] integerValue];
        if (classCount > 0) {
            NSArray *classes = entry[@"classes"];
            NSString *list = [classes isKindOfClass:[NSArray class]] ? [classes componentsJoinedByString:@", "] : @"";
            [text appendFormat:@"影响类数：%ld%@\n", (long)classCount,
                                list.length > 0 ? [NSString stringWithFormat:@"（例：%@%@）",
                                                   list, classCount > (NSInteger)classes.count ? @" …" : @""]
                                                : @""];
        }

        if (FLEXingRuleAuditEntryHasProblem(entry)) {
            [text appendString:@"\n这条为什么算有问题：\n"];
            if ([entry[FLEXingRuleAuditVerdictKeyBlank] integerValue] > 0) {
                [text appendString:@"· 空白：视图藏住了，但列表行仍占高度。这一行应由 F6 占位自愈在尺寸层收掉；"
                                  @"若 F6 没生效，看识别诊断的 exitCalls / protectedBy，或在数据层剔掉这一条。\n"
                                  @"· 若命中的是「整页广告位」（广告独占翻页器一页，如 UC 小说插页），"
                                  @"页槽位由 pageDataSource 决定、F6 只收 cell 行高，加隐藏/归零规则都不会让空白页消失；"
                                  @"把广告视图压成 0 高也一样（1.7.26 已能识别这种被归零的覆盖视图）。"
                                  @"看分析包 fullPageAdSlots；插件不提供通用的整页跳过能力，"
                                  @"没有通用解法：要么针对该 App 做定向数据层剔除，要么停用隐藏规则让广告正常显示；"
                                  @"FilterAdItems 挂在 pageDataSource 上是空转（它返回单个对象，不是数组）。\n"];
            }
            if ([entry[FLEXingRuleAuditVerdictKeyIneffective] integerValue] > 0) {
                [text appendString:@"· 无效：命中后仍然看得见（多半被列表复用重新显示，"
                                  @"或同一视图上有更强的规则/代码把它改回来）。\n"];
            }
            if (FLEXingRuleAuditMethodVerdict(entry) == FLEXingMethodEffectVerdictSuspectIneffective) {
                [text appendString:@"· 方法层疑似无效（有反证）：看上方「方法层效果证据」——"
                                  @"返回值与原实现对照全相同 / 数据层动作命中却零效果 / 命中后屏幕仍见广告类视图。"
                                  @"常见原因是规则改的字段不在广告控制链的关键点上（例如只改广告标识 getter 不会让广告条目消失），"
                                  @"应改在数据源过滤、插入点拦截或页面结束流程上；本页只做提示，不会自动停用规则。\n"];
            }
        } else if (samples == 0) {
            if (MAX(hitCount, [entry[@"hits"] integerValue]) > 0) {
                FLEXingRuleAction act = rule ? rule.action : (FLEXingRuleAction)[entry[@"action"] integerValue];
                if (methodRule) {
                    [text appendString:@"\n命中只说明钩子被调用过，不等于规则有效：上面「方法层效果证据」还没有拿到直接或旁证效果。"
                                      @"继续刷新 / 滚动页面，让规则有实际过滤、拦截、清扫、返回值对照或屏幕观察的机会；"
                                      @"若长期只有命中，多半是规则改的字段不在广告控制链的关键点上。\n"];
                } else if (FLEXingAuditActionObservable(act)) {
                    [text appendString:@"\n已命中但还没采到可见性样本：动作已经作用到目标视图，"
                                      @"只是这次没轮到回看（可能很快被滚动/复用）。\n"];
                } else {
                    [text appendString:@"\n已命中：这个动作本来就不追求「看得见/看不见」"
                                      @"（禁交互 / 倒计时 / 网页层等），命中说明钩子已经执行过，"
                                      @"无需可见性采样。\n"];
                }
            } else {
                [text appendString:@"\n尚未命中：规则没有作用到任何目标（可能对应界面还没出现，"
                                  @"或规则未装上 / 已被 App 更新改掉）。看上方注入状态判断。\n"];
            }
        } else if (effective == 0 && blank == 0 && ineffective == 0 && offscreen > 0) {
            [text appendString:@"\n已命中，但可见性样本都记为「未判定」：命中后视图很快被滚动出屏或"
                              @"Cell 被复用，无法坐实效果 —— 这不代表规则无效，命中数已经证明它作用到了目标。\n"];
        }
    } else {
        [text appendFormat:@"\n─── 检查结果 ───\n尚未采样。"];
        if (hitCount > 0) {
            if (rule && FLEXingRuleCategoryForAction(rule.action) == FLEXingRuleCategoryMethod) {
                [text appendString:@"命中过，但还没有拿到方法层效果证据（规则检查会统计过滤 / 拦截 / 清扫 / "
                                  @"返回值对照 / 屏幕旁证结果）。"];
            } else {
                [text appendString:@"命中过，但这个动作不产生「看得见/看不见」的结果（禁交互、"
                                  @"倒计时等），所以没有效果数据。"];
            }
        } else {
            [text appendString:@"这条规则还没作用到任何东西。"];
        }
        [text appendString:@"\n"];
    }
    return text;
}
@end

#pragma mark - 详情页

@interface FLEXingRuleAuditDetailViewController : UIViewController
@property (nonatomic, copy) NSString *detailText;
- (instancetype)initWithText:(NSString *)text;
@end

@implementation FLEXingRuleAuditDetailViewController

- (instancetype)initWithText:(NSString *)text {
    self = [super initWithNibName:nil bundle:nil];
    if (self) { _detailText = [text copy]; }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"检查详情";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    FLEXingApplyUniformAppearance(self);

    UITextView *textView = [[UITextView alloc] initWithFrame:CGRectZero];
    textView.editable = NO;
    textView.alwaysBounceVertical = YES;
    textView.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    textView.textContainerInset = UIEdgeInsetsMake(16, 14, 24, 14);
    textView.text = self.detailText;
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:textView];
    [NSLayoutConstraint activateConstraints:@[
        [textView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    UIBarButtonItem *copy = [[UIBarButtonItem alloc] initWithTitle:@"复制"
                                                            style:UIBarButtonItemStylePlain
                                                           target:self
                                                           action:@selector(copyTapped:)];
    FLEXingStyleBarButtonItem(copy, nil);
    self.navigationItem.rightBarButtonItem = copy;
}

- (void)copyTapped:(id)sender {
    FLEXingCopyTextToPasteboard(self.detailText);
    FLEXingShowNotice(@"已复制到剪贴板", nil);
}

@end

#pragma mark - 页面

@interface FLEXingRuleAuditViewController ()
@property (nonatomic, copy, nullable) NSString *bundleIdentifier;   // nil = 全部 App
@property (nonatomic, copy) NSArray<FLEXingRule *> *rules;
@property (nonatomic, copy) NSArray<FLEXingRule *> *sortedRules;
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary *> *entries;
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary *> *hitCounts;
/// 全部 App 模式：@[ @{@"bundle": ..., @"uuid": ..., @"entry": ...} ]
@property (nonatomic, copy) NSArray<NSDictionary *> *crossAppRows;
@property (nonatomic, assign) BOOL showingAllApps;
@property (nonatomic, strong) UIBarButtonItem *cleanupItem;
- (void)reloadAll;
- (void)reloadSingleApp;
- (void)reloadCrossApp;
- (NSDictionary *)displayEntryForUUID:(NSString *)uuid fallback:(NSDictionary *)fallback;
- (NSInteger)rankForEntry:(NSDictionary *)entry;
- (NSInteger)rankForRule:(FLEXingRule *)rule entry:(NSDictionary *)entry;
- (void)decorateBadge:(UITableViewCell *)cell entry:(NSDictionary *)entry enabled:(BOOL)enabled;
- (NSString *)overviewText;
- (void)shareTapped:(id)sender;
- (NSArray<NSDictionary *> *)autoCleanupCandidates;
- (void)rebuildCleanupMenu;
- (void)promptAutoCleanup;
- (void)promptCleanOrphanRecords;
- (void)promptClearRecords;
- (void)applyCleanupCandidates:(NSArray<NSDictionary *> *)candidates deleteRules:(BOOL)deleteRules;
@end

@implementation FLEXingRuleAuditViewController

- (instancetype)initForCurrentBundle {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _bundleIdentifier = [FLEXingAuditCurrentBundleID() copy];
        _showingAllApps = NO;
    }
    return self;
}

- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _bundleIdentifier = [bundleIdentifier copy];
        _showingAllApps = (bundleIdentifier.length == 0);
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.showingAllApps ? @"全部 App 的规则检查" : @"FlexPatch — 规则检查";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    FLEXingApplyUniformAppearance(self);

    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;

    UIRefreshControl *refresh = [UIRefreshControl new];
    [refresh addTarget:self action:@selector(reloadAll) forControlEvents:UIControlEventValueChanged];
    self.refreshControl = refresh;

    UIBarButtonItem *share = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                                                                          target:self
                                                                          action:@selector(shareTapped:)];
    FLEXingStyleBarButtonItem(share, nil);

    self.cleanupItem = [[UIBarButtonItem alloc] initWithTitle:@"清理" style:UIBarButtonItemStylePlain
                                                        target:nil action:nil];
    FLEXingStyleBarButtonItem(self.cleanupItem, nil);
    self.navigationItem.rightBarButtonItems = @[share, self.cleanupItem];

    [self reloadAll];
}

- (void)reloadAll {
    if (self.showingAllApps) {
        [self reloadCrossApp];
    } else {
        [self reloadSingleApp];
    }
    [self rebuildCleanupMenu];
    [self.tableView reloadData];
    [self.refreshControl endRefreshing];
}

- (void)reloadSingleApp {
    NSString *bundleID = self.bundleIdentifier ?: FLEXingAuditCurrentBundleID();
    // 规则来源用展示列表（含已禁用）：已禁用规则也要能看到注入状态与历史效果，
    // 否则用户找不到「为什么这条没生效」。
    self.rules = [[FLEXingRuleStore sharedStore] displayRulesForBundle:bundleID] ?: @[];
    self.entries = [FLEXingRuleAudit snapshotForBundle:bundleID] ?: @{};
    self.hitCounts = [FLEXingHitStats loadStatsForBundle:bundleID] ?: @{};

    NSDictionary *entries = self.entries;
    NSDictionary *hits = self.hitCounts;
    self.sortedRules = [self.rules sortedArrayUsingComparator:^NSComparisonResult(FLEXingRule *a, FLEXingRule *b) {
        NSString *ua = a.ruleUUID ?: @"";
        NSString *ub = b.ruleUUID ?: @"";
        NSDictionary *ea = [self displayEntryForUUID:ua fallback:entries[ua]];
        NSDictionary *eb = [self displayEntryForUUID:ub fallback:entries[ub]];
        NSInteger ra = [self rankForRule:a entry:ea ?: hits[ua]];
        NSInteger rb = [self rankForRule:b entry:eb ?: hits[ub]];
        if (ra != rb) return ra < rb ? NSOrderedAscending : NSOrderedDescending;
        NSInteger ha = [ea[@"hits"] integerValue];
        NSInteger hb = [eb[@"hits"] integerValue];
        if (ha != hb) return ha > hb ? NSOrderedAscending : NSOrderedDescending;
        return [(a.name ?: a.className ?: @"") compare:(b.name ?: b.className ?: @"")];
    }];
}

- (void)reloadCrossApp {
    NSDictionary<NSString *, NSDictionary<NSString *, NSDictionary *> *> *all =
        [FLEXingRuleAudit allSnapshots] ?: @{};
    NSDictionary<NSString *, NSDictionary<NSString *, NSDictionary<NSString *, id> *> *> *allHits =
        [FLEXingHitStats loadAllStats] ?: @{};
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, FLEXingRule *> *> *rulesByBundle =
        [NSMutableDictionary dictionary];
    for (FLEXingRule *rule in [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[]) {
        NSString *bundleID = rule.bundleIdentifier;
        if (bundleID.length == 0 || rule.ruleUUID.length == 0) continue;
        NSMutableDictionary *bucket = rulesByBundle[bundleID];
        if (!bucket) { bucket = [NSMutableDictionary dictionary]; rulesByBundle[bundleID] = bucket; }
        bucket[rule.ruleUUID] = rule;
    }

    // 三份数据取并集：规则库（含从未命中/未装上的规则）、审计结果（视图层观察）、
    // 命中统计（L1 方法规则只有这一份）。旧实现只遍历审计结果，L1 方法规则和
    // 从未被采样的规则在「全部 App」页根本不会出现。
    NSMutableSet<NSString *> *bundleSet = [NSMutableSet set];
    [bundleSet addObjectsFromArray:all.allKeys];
    [bundleSet addObjectsFromArray:allHits.allKeys];
    [bundleSet addObjectsFromArray:rulesByBundle.allKeys];
    NSArray<NSString *> *bundles = [bundleSet.allObjects sortedArrayUsingSelector:@selector(compare:)];

    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    for (NSString *bundleID in bundles) {
        NSDictionary *entries = all[bundleID] ?: @{};
        NSDictionary *hits = allHits[bundleID] ?: @{};
        NSDictionary<NSString *, FLEXingRule *> *rules = rulesByBundle[bundleID] ?: @{};
        NSMutableSet<NSString *> *uuidSet = [NSMutableSet set];
        [uuidSet addObjectsFromArray:entries.allKeys];
        [uuidSet addObjectsFromArray:hits.allKeys];
        [uuidSet addObjectsFromArray:rules.allKeys];
        for (NSString *uuid in uuidSet) {
            NSDictionary *entry = entries[uuid];
            NSDictionary *hit = hits[uuid];
            FLEXingRule *rule = rules[uuid];
            NSMutableDictionary *merged = [NSMutableDictionary dictionary];
            if ([entry isKindOfClass:[NSDictionary class]]) [merged addEntriesFromDictionary:entry];
            if ([hit isKindOfClass:[NSDictionary class]]) {
                NSInteger hitCount = [hit[@"count"] integerValue];
                if (hitCount > [merged[@"hits"] integerValue]) merged[@"hits"] = @(hitCount);
                NSString *status = hit[@"status"];
                if ([status isKindOfClass:[NSString class]] && status.length > 0) merged[@"status"] = status;
                if ([hit[@"statusOnly"] boolValue]) merged[@"statusOnly"] = @YES;
                double last = [hit[@"last"] doubleValue];
                if (last > 0 && [merged[@"lastAt"] doubleValue] == 0) merged[@"lastAt"] = @(last);
                if (hit[@"action"] && !merged[@"action"]) merged[@"action"] = hit[@"action"];
                if (hit[@"layer"] && !merged[@"layer"]) merged[@"layer"] = hit[@"layer"];
            }
            if (rule) {
                if (![merged[@"name"] isKindOfClass:[NSString class]] || [merged[@"name"] length] == 0) {
                    merged[@"name"] = rule.name ?: @"";
                }
                merged[@"action"] = @(rule.action);
                merged[@"layer"] = @(rule.layer);
                merged[@"enabled"] = @(rule.enabled);
                if ([merged[@"className"] length] == 0 && rule.className.length > 0) {
                    merged[@"className"] = rule.className;
                }
            } else if (![merged[@"enabled"] isKindOfClass:[NSNumber class]]) {
                merged[@"enabled"] = @YES;
            }
            if (merged.count == 0) continue;
            [rows addObject:@{ @"bundle": bundleID, @"uuid": uuid, @"entry": [merged copy],
                               @"rule": rule ?: [NSNull null] }];
        }
    }
    // 问题优先，其次有效 / 已命中，再按命中数倒序。
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger ra = [self rankForEntry:a[@"entry"]];
        NSInteger rb = [self rankForEntry:b[@"entry"]];
        if (ra != rb) return ra < rb ? NSOrderedAscending : NSOrderedDescending;
        NSInteger ha = [a[@"entry"][@"hits"] integerValue];
        NSInteger hb = [b[@"entry"][@"hits"] integerValue];
        if (ha != hb) return ha > hb ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult bc = [a[@"bundle"] compare:b[@"bundle"]];
        if (bc != NSOrderedSame) return bc;
        return [a[@"entry"][@"name"] ?: @"" compare:b[@"entry"][@"name"] ?: @""];
    }];
    self.crossAppRows = rows;
    self.entries = @{};
    self.hitCounts = @{};
    self.rules = @[];
    self.sortedRules = @[];
}

#pragma mark - 组合展示

/// 合并审计结果（视图层观察）与命中统计（跨层 count / last / status / statusOnly）。
/// 旧实现只在 hitCount 更大时替换，status 字段经常被丢掉。
- (NSDictionary *)displayEntryForUUID:(NSString *)uuid fallback:(NSDictionary *)fallback {
    NSDictionary *hit = uuid.length > 0 ? self.hitCounts[uuid] : nil;
    BOOL hasFallback = [fallback isKindOfClass:[NSDictionary class]];
    BOOL hasHit = [hit isKindOfClass:[NSDictionary class]];
    if (!hasFallback && !hasHit) return nil;

    NSMutableDictionary *copy = hasFallback ? [fallback mutableCopy] : [NSMutableDictionary dictionary];
    if (hasHit) {
        NSInteger hitCount = [hit[@"count"] integerValue];
        if (hitCount > [copy[@"hits"] integerValue]) copy[@"hits"] = @(hitCount);
        NSString *status = hit[@"status"];
        if ([status isKindOfClass:[NSString class]] && status.length > 0) copy[@"status"] = status;
        if ([hit[@"statusOnly"] boolValue]) copy[@"statusOnly"] = @YES;
        double last = [hit[@"last"] doubleValue];
        if (last > 0) copy[@"lastAt"] = @(MAX([copy[@"lastAt"] doubleValue], last));
        if (hit[@"action"] && !copy[@"action"]) copy[@"action"] = hit[@"action"];
        if (hit[@"layer"] && !copy[@"layer"]) copy[@"layer"] = hit[@"layer"];
    }
    if (!hasFallback && [copy[@"hits"] integerValue] <= 0 &&
        ![copy[@"status"] isKindOfClass:[NSString class]]) {
        return nil;
    }
    if (![copy[@"samples"] isKindOfClass:[NSNumber class]]) copy[@"samples"] = @0;
    return [copy copy];
}

/// 安装/注入状态在排序里的权重：问题(0/1) → 有效/疑似有效(2) → 仅命中(3) → 未装上(4)
/// → 等待(5) → 已装载未命中/未上报(6)。让「真正起作用的规则」集中在列表上方。
- (NSInteger)rankForEntry:(NSDictionary *)entry {
    if (![entry isKindOfClass:[NSDictionary class]]) return 6;
    NSInteger samples = [entry[@"samples"] integerValue];
    NSInteger hits = [entry[@"hits"] integerValue];
    FLEXingMethodEffectVerdict methodVerdict = FLEXingRuleAuditMethodVerdict(entry);
    if (FLEXingRuleAuditEntryHasProblem(entry)) {
        if ([entry[FLEXingRuleAuditVerdictKeyIneffective] integerValue] > 0 ||
            methodVerdict == FLEXingMethodEffectVerdictSuspectIneffective) return 0;
        return 1;
    }
    if ([entry[FLEXingRuleAuditVerdictKeyEffective] integerValue] > 0 ||
        methodVerdict == FLEXingMethodEffectVerdictEffective ||
        methodVerdict == FLEXingMethodEffectVerdictProbableEffective) return 2;
    if (hits > 0 || samples > 0) return 3;
    NSString *status = entry[@"status"];
    if (FLEXingRuleAuditStatusIsFailure(status)) return 4;
    if (FLEXingRuleAuditStatusIsWaiting(status)) return 5;
    return 6;
}

- (NSInteger)rankForRule:(FLEXingRule *)rule entry:(NSDictionary *)entry {
    if (rule && !rule.enabled) return 7;
    return [self rankForEntry:entry];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.showingAllApps ? 1 : 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (self.showingAllApps) return @"全部 App 的检查记录";
    return section == 0 ? @"概览" : @"规则（问题优先 → 有效/已命中 → 未装上）";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (self.showingAllApps) {
        return section == 0
            ? @"注入状态来自各 App 容器 hits.json：已安装 / 已装载·待触发 / 待安装 / 类未加载 / 未装上；"
              @"未上报 = 该 App 本次未运行、tweak 未注入或规则未装载。"
              @"方法层规则按效果证据显示：有效 / 疑似有效 / 疑似无效 / 仅命中（命中只证明钩子跑过，不等于有效）。"
            : nil;
    }
    if (section != 1) return nil;
    return @"注入=规则在目标 App 里的装载状态（来自各容器 hits.json 的 status）。"
            @"视图层：有效 = 命中后真的消失且没留空白；空白 = 消失了但行还占高度；无效 = 命中后仍看得见。"
            @"方法层：有效 = 过滤/拦截/清扫到广告数据、结束方法调用成功或返回值与原实现对照不同；"
            @"疑似有效 = 仅屏幕旁证未见广告类视图；疑似无效 = 返回值对照全同 / 命中却零效果 / 命中后屏幕仍见广告类视图；"
            @"仅命中 = 钩子跑过但尚无效果证据。检查只观察、不改动视图。";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.showingAllApps) return self.crossAppRows.count;
    if (section == 0) return 1;
    return self.sortedRules.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString * const kCellID = @"AuditCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:kCellID];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.font = [UIFont systemFontOfSize:15];
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;

    if (self.showingAllApps) {
        NSDictionary *row = self.crossAppRows[indexPath.row];
        NSDictionary *entry = row[@"entry"];
        NSString *name = [entry[@"name"] isKindOfClass:[NSString class]] ? entry[@"name"] : nil;
        NSString *classA = [entry[@"lastClass"] isKindOfClass:[NSString class]] ? entry[@"lastClass"] : nil;
        NSString *classB = [entry[@"className"] isKindOfClass:[NSString class]] ? entry[@"className"] : nil;
        cell.textLabel.text = (name.length > 0 ? name : (classA.length > 0 ? classA
                              : (classB.length > 0 ? classB : @"—")));
        BOOL enabled = [entry[@"enabled"] isKindOfClass:[NSNumber class]]
            ? [entry[@"enabled"] boolValue] : YES;
        FLEXingRuleAction rowAction = (FLEXingRuleAction)[entry[@"action"] integerValue];
        NSString *statusShort = FLEXingRuleAuditInstallStatusShortText(entry[@"status"], enabled);
        NSString *rowDetail = [NSString stringWithFormat:@"%@ · %@ · %@ · %@%@",
                               row[@"bundle"], statusShort,
                               FLEXingRuleActionDisplayName(rowAction),
                               [FLEXingRuleAudit summaryLineForEntry:entry],
                               FLEXingRuleActionIsSuperseded(rowAction) ? @" · ⚠ 旧动作" : @""];
        cell.textLabel.textColor = enabled ? UIColor.labelColor : UIColor.tertiaryLabelColor;
        cell.detailTextLabel.text = rowDetail;
        [self decorateBadge:cell entry:entry enabled:enabled];
        return cell;
    }

    if (indexPath.section == 0) {
        cell.textLabel.text = @"本次运行";
        cell.textLabel.font = FLEXingUIHeadlineFont();
        cell.detailTextLabel.text = [self overviewText];
        cell.detailTextLabel.numberOfLines = 0;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }

    FLEXingRule *rule = self.sortedRules[indexPath.row];
    NSDictionary *entry = [self displayEntryForUUID:rule.ruleUUID fallback:self.entries[rule.ruleUUID ?: @""]];
    NSString *title = rule.name.length > 0 ? rule.name
                     : (rule.className.length > 0 ? rule.className : rule.deduplicationKey);
    cell.textLabel.text = title ?: @"—";

    NSMutableString *detail = [NSMutableString string];
    NSString *statusShort = FLEXingRuleAuditInstallStatusShortText(entry[@"status"], rule.enabled);
    [detail appendFormat:@"%@ · 注入:%@ · %@", FLEXingRuleActionDisplayName(rule.action),
                          statusShort, [FLEXingRuleAudit summaryLineForEntry:entry]];
    NSInteger classCount = [entry[@"classCount"] integerValue];
    if (classCount > 3) {
        [detail appendFormat:@" · 影响 %ld 个类", (long)classCount];
    }
    NSString *auditedClass = entry[@"lastClass"] ?: rule.className;
    if (auditedClass.length > 0 &&
        !FLEXingAuditClassNameLooksLikeAd(self.bundleIdentifier ?: @"", auditedClass)) {
        [detail appendString:@" · 类名不含广告语义"];
    }
    if (FLEXingRuleActionIsSuperseded(rule.action)) [detail appendString:@" · ⚠ 旧动作"];
    if (FLEXingRuleAuditEntryShouldRetire(entry)) [detail appendString:@" · 建议停用"];
    cell.textLabel.textColor = rule.enabled ? UIColor.labelColor : UIColor.tertiaryLabelColor;
    cell.detailTextLabel.text = detail;
    [self decorateBadge:cell entry:entry enabled:rule.enabled];
    return cell;
}

- (void)decorateBadge:(UITableViewCell *)cell entry:(NSDictionary *)entry enabled:(BOOL)enabled {
    NSString *status = [entry isKindOfClass:[NSDictionary class]] ? entry[@"status"] : nil;
    NSInteger samples = [entry[@"samples"] integerValue];
    NSInteger hits = [entry[@"hits"] integerValue];
    NSInteger effective = [entry[FLEXingRuleAuditVerdictKeyEffective] integerValue];
    FLEXingMethodEffectVerdict methodVerdict = FLEXingRuleAuditMethodVerdict(entry);
    BOOL methodRule = FLEXingRuleAuditEntryIsMethodRule(entry);
    NSString *text = nil;
    UIColor *color = FLEXingUISecondaryTextColor();

    if (!enabled || [status isEqual:@"disabled"]) {
        text = @"已禁用";
    } else if (FLEXingRuleAuditEntryShouldRetire(entry)) {
        text = @"待复查";
        color = FLEXingUIDestructiveColor();
    } else if (FLEXingRuleAuditEntryHasProblem(entry)) {
        if (methodVerdict == FLEXingMethodEffectVerdictSuspectIneffective) {
            text = @"疑似无效";
            color = FLEXingUIDestructiveColor();
        } else if ([entry[FLEXingRuleAuditVerdictKeyIneffective] integerValue] > 0) {
            text = [entry[FLEXingRuleAuditVerdictKeyBlank] integerValue] > 0 ? @"无效/空白" : @"无效";
            color = FLEXingUIDestructiveColor();
        } else {
            text = @"空白";
            color = FLEXingUIWarningColor();
        }
    } else if (effective > 0 || methodVerdict == FLEXingMethodEffectVerdictEffective) {
        text = @"有效";
        color = FLEXingUISuccessColor();
    } else if (methodVerdict == FLEXingMethodEffectVerdictProbableEffective) {
        text = @"疑似有效";
        color = FLEXingUIWarningColor();
    } else if (hits > 0 || samples > 0) {
        // 方法层规则：命中只证明钩子跑过，没有效果证据时不再标绿「已命中」误导成生效。
        text = methodRule ? @"仅命中" : @"已命中";
        color = methodRule ? FLEXingUISecondaryTextColor() : FLEXingUISuccessColor();
    } else if (FLEXingRuleAuditStatusIsFailure(status)) {
        text = FLEXingRuleAuditInstallStatusShortText(status, enabled);
        color = FLEXingUIDestructiveColor();
    } else if (FLEXingRuleAuditStatusIsWaiting(status)) {
        text = FLEXingRuleAuditInstallStatusShortText(status, enabled);
        color = FLEXingUIWarningColor();
    } else if (FLEXingRuleAuditStatusIsInstalled(status) ||
               [status isEqualToString:@"pending"]) {
        text = @"未命中";
    } else {
        text = @"未上报";
    }

    UILabel *label = [[UILabel alloc] init];
    label.text = text ?: @"未上报";
    label.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    label.textColor = color;
    [label sizeToFit];
    cell.accessoryView = label;
}

- (NSString *)overviewText {
    NSInteger total = self.rules.count;
    NSInteger installed = 0, waiting = 0, failed = 0, unreported = 0, disabled = 0;
    NSInteger effectiveRules = 0, probableRules = 0, problemRules = 0, hitRules = 0, noHitRules = 0, superseded = 0;
    for (FLEXingRule *rule in self.rules) {
        if (FLEXingRuleActionIsSuperseded(rule.action)) superseded++;
        NSDictionary *entry = [self displayEntryForUUID:rule.ruleUUID fallback:self.entries[rule.ruleUUID ?: @""]];
        NSString *status = [entry isKindOfClass:[NSDictionary class]] ? entry[@"status"] : nil;
        if (!rule.enabled || [status isEqual:@"disabled"]) {
            disabled++;
        } else if (FLEXingRuleAuditStatusIsInstalled(status) || [status isEqual:@"pending"]) {
            installed++;
        } else if (FLEXingRuleAuditStatusIsWaiting(status)) {
            waiting++;
        } else if (FLEXingRuleAuditStatusIsFailure(status)) {
            failed++;
        } else if ([entry[@"hits"] integerValue] > 0) {
            installed++;   // 有命中但旧版未带 status：视为已装载
        } else {
            unreported++;
        }

        if (![entry isKindOfClass:[NSDictionary class]]) { noHitRules++; continue; }
        BOOL problem = FLEXingRuleAuditEntryHasProblem(entry);
        FLEXingMethodEffectVerdict mv = FLEXingRuleAuditMethodVerdict(entry);
        BOOL effective = [entry[FLEXingRuleAuditVerdictKeyEffective] integerValue] > 0 ||
                         mv == FLEXingMethodEffectVerdictEffective;
        BOOL probable = (mv == FLEXingMethodEffectVerdictProbableEffective);
        NSInteger hits = [entry[@"hits"] integerValue];
        if (problem) problemRules++;
        else if (effective) effectiveRules++;
        else if (probable) probableRules++;
        else if (hits > 0 || [entry[@"samples"] integerValue] > 0) hitRules++;
        else noHitRules++;
    }

    NSString *supersededNote = superseded > 0
        ? [NSString stringWithFormat:@"⚠ %ld 条用了 F6 接管后已无必要的旧动作（标记「⚠ 旧动作」），点开看取舍建议。\n",
                                     (long)superseded]
        : @"";
    NSMutableString *overview = [NSMutableString stringWithFormat:
        @"规则 %ld 条 · 注入状态：已安装 %ld · 待安装/待加载 %ld · 未装上 %ld · 未上报 %ld%@\n",
        (long)total, (long)installed, (long)waiting, (long)failed, (long)unreported,
        disabled > 0 ? [NSString stringWithFormat:@" · 已禁用 %ld", (long)disabled] : @""];
    [overview appendFormat:@"效果：有效 %ld · 疑似有效 %ld · 疑似无效/空白 %ld · 仅命中 %ld · 未命中 %ld\n",
        (long)effectiveRules, (long)probableRules, (long)problemRules, (long)hitRules, (long)noHitRules];
    if (total == 0) {
        return @"当前 App 还没有规则。\n";
    }
    if (effectiveRules == 0 && probableRules == 0 && hitRules == 0 && problemRules == 0) {
        [overview appendString:@"还没有任何命中记录。在目标 App 里滑动/切换页面让规则作用到目标，"
                           @"或先看上方「未装上 / 未上报」是不是规则还没装载。\n"];
    }
    [overview appendString:supersededNote];
    [overview appendString:@"方法层：有效 = 有直接效果证据（过滤/拦截/清扫广告数据、结束方法成功或返回值对照不同）；"
                       @"疑似有效 = 仅屏幕旁证；疑似无效 = 返回值对照全同 / 命中却零效果 / 命中后屏幕仍见广告类视图；"
                       @"仅命中 = 钩子跑过但还没拿到效果证据。点一行看详情。"];
    return overview;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 只在本 App 的规则列表里提供「一键停用」；全部 App 汇总视图不直接改别人的规则。
    if (self.showingAllApps || indexPath.section != 1) return nil;
    if (indexPath.row >= (NSInteger)self.sortedRules.count) return nil;
    FLEXingRule *rule = self.sortedRules[indexPath.row];
    if (!rule || !rule.enabled) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *disable = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                          title:@"停用"
                                                                        handler:^(UIContextualAction *action,
                                                                                  UIView *sourceView,
                                                                                  void (^completion)(BOOL)) {
        rule.enabled = NO;
        NSError *error = nil;
        BOOL ok = [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&error];
        if (ok) {
            [[FLEXingRuleStore sharedStore] reloadFromDisk];
            [weakSelf reloadAll];
        }
        completion(ok);
    }];
    disable.backgroundColor = [UIColor systemOrangeColor];
    return [UISwipeActionsConfiguration configurationWithActions:@[disable]];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    NSString *text = nil;
    if (self.showingAllApps) {
        NSDictionary *row = self.crossAppRows[indexPath.row];
        text = [FLEXingRuleAudit detailTextForRule:nil
                                            entry:row[@"entry"]
                                         hitCount:[row[@"entry"][@"hits"] integerValue]];
        text = [NSString stringWithFormat:@"App：%@\n\n%@", row[@"bundle"], text];
    } else if (indexPath.section == 1) {
        FLEXingRule *rule = self.sortedRules[indexPath.row];
        NSString *uuid = rule.ruleUUID ?: @"";
        NSDictionary *entry = [self displayEntryForUUID:uuid fallback:self.entries[uuid]];
        NSInteger hitCount = [self.hitCounts[uuid][@"count"] integerValue];
        text = [FLEXingRuleAudit detailTextForRule:rule entry:entry hitCount:hitCount];
    }
    if (text.length == 0) return;

    FLEXingRuleAuditDetailViewController *detail =
        [[FLEXingRuleAuditDetailViewController alloc] initWithText:text];
    [self.navigationController pushViewController:detail animated:YES];
}

#pragma mark - 自动清理

- (NSArray<NSDictionary *> *)autoCleanupCandidates {
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    if (self.showingAllApps) {
        for (NSDictionary *row in self.crossAppRows) {
            id ruleObj = row[@"rule"];
            if (![ruleObj isKindOfClass:[FLEXingRule class]]) continue;
            FLEXingRule *rule = (FLEXingRule *)ruleObj;
            NSDictionary *entry = [row[@"entry"] isKindOfClass:[NSDictionary class]] ? row[@"entry"] : @{};
            if (!FLEXingRuleAuditRuleShouldAutoClean(rule, entry)) continue;
            [candidates addObject:@{ @"rule": rule, @"entry": entry,
                                     @"bundle": [row[@"bundle"] isKindOfClass:[NSString class]] ? row[@"bundle"] : @"" }];
        }
    } else {
        for (FLEXingRule *rule in self.rules) {
            NSString *uuid = rule.ruleUUID ?: @"";
            NSDictionary *entry = [self displayEntryForUUID:uuid fallback:self.entries[uuid]] ?: @{};
            if (!FLEXingRuleAuditRuleShouldAutoClean(rule, entry)) continue;
            [candidates addObject:@{ @"rule": rule, @"entry": entry,
                                     @"bundle": rule.bundleIdentifier ?: @"" }];
        }
    }
    return candidates;
}

- (void)rebuildCleanupMenu {
    NSUInteger count = [self autoCleanupCandidates].count;
    __weak typeof(self) weakSelf = self;

    UIAction *clean = [UIAction actionWithTitle:[NSString stringWithFormat:@"自动清理无效规则（%lu）",
                                                 (unsigned long)count]
                                          image:nil identifier:nil
                                        handler:^(__unused UIAction *action) {
        [weakSelf promptAutoCleanup];
    }];
    UIAction *orphan = [UIAction actionWithTitle:@"清理已删除规则的残留记录"
                                           image:nil identifier:nil
                                         handler:^(__unused UIAction *action) {
        [weakSelf promptCleanOrphanRecords];
    }];
    UIAction *clear = [UIAction actionWithTitle:@"清空检查记录"
                                          image:nil identifier:nil
                                        handler:^(__unused UIAction *action) {
        [weakSelf promptClearRecords];
    }];
    clear.attributes = UIMenuElementAttributesDestructive;

    self.cleanupItem.menu = [UIMenu menuWithTitle:@"清理" children:@[clean, orphan, clear]];
}

- (void)promptAutoCleanup {
    NSArray<NSDictionary *> *candidates = [self autoCleanupCandidates];
    if (candidates.count == 0) {
        FLEXingShowNotice(@"没有可清理的规则",
                          @"当前没有「持续无效 / 疑似无效」的启用规则。空白类问题交给列表占位自愈，旧动作规则请自行取舍。");
        return;
    }

    NSMutableString *detail = [NSMutableString string];
    const NSUInteger kMaxShow = 8;
    NSUInteger shown = candidates.count > kMaxShow ? kMaxShow : candidates.count;
    for (NSUInteger i = 0; i < shown; i++) {
        NSDictionary *item = candidates[i];
        FLEXingRule *rule = item[@"rule"];
        NSString *name = rule.name.length > 0 ? rule.name
                       : (rule.className.length > 0 ? rule.className : (rule.ruleUUID ?: @"—"));
        NSString *reason = FLEXingRuleAuditAutoCleanReason(item[@"entry"]);
        [detail appendFormat:@"· %@ — %@\n", name, reason.length > 0 ? reason : @"检查无效"];
    }
    if (candidates.count > shown) {
        [detail appendFormat:@"… 其余 %lu 条\n", (unsigned long)(candidates.count - shown)];
    }

    __weak typeof(self) weakSelf = self;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"发现 %lu 条无效规则", (unsigned long)candidates.count]
                         message:detail
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"仅停用（推荐）" style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        [weakSelf applyCleanupCandidates:candidates deleteRules:NO];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除规则" style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *action) {
        [weakSelf applyCleanupCandidates:candidates deleteRules:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)applyCleanupCandidates:(NSArray<NSDictionary *> *)candidates deleteRules:(BOOL)deleteRules {
    if (candidates.count == 0) return;
    NSMutableArray<NSString *> *uuids = [NSMutableArray array];
    NSMutableSet<NSString *> *bundles = [NSMutableSet set];
    for (NSDictionary *item in candidates) {
        FLEXingRule *rule = item[@"rule"];
        if (rule.ruleUUID.length > 0 && ![uuids containsObject:rule.ruleUUID]) [uuids addObject:rule.ruleUUID];
        NSString *bundle = item[@"bundle"];
        if (bundle.length > 0) [bundles addObject:bundle];
    }
    if (uuids.count == 0) return;

    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    if (deleteRules) {
        NSError *error = nil;
        if (![store deleteLocalRulesWithUUIDs:uuids error:&error]) {
            FLEXingShowNotice(@"清理失败", error.localizedDescription ?: @"规则文件写入失败，未删除任何规则。");
            return;
        }
    } else {
        NSUInteger changed = [store applyEnabled:NO toRulesWithUUIDs:uuids];
        if (changed == 0) {
            FLEXingShowNotice(@"没有改动", @"这些规则已经处于停用状态。");
            [self reloadAll];
            return;
        }
        [store schedulePersistAfter:0.2 completion:^(BOOL success, NSError *error) {
            if (!success) {
                FLEXingShowNotice(@"保存失败", error.localizedDescription ?: @"停用状态未写入规则文件。");
            }
        }];
    }

    for (NSString *bundle in bundles) {
        [FLEXingRuleAudit removeRecordsForUUIDs:uuids forBundle:bundle];
        [FLEXingHitStats removeStatsForUUIDs:uuids forBundle:bundle];
    }
    [self reloadAll];
    FLEXingShowNotice(deleteRules ? @"已删除" : @"已停用",
                      [NSString stringWithFormat:@"已处理 %lu 条无效规则，对应检查记录一并移除。",
                       (unsigned long)uuids.count]);
}

- (void)promptCleanOrphanRecords {
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *validByBundle = [NSMutableDictionary dictionary];
    void (^ensure)(NSString *) = ^(NSString *bundle) {
        if (bundle.length == 0) return;
        if (!validByBundle[bundle]) validByBundle[bundle] = [NSMutableSet set];
    };

    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    if (self.showingAllApps) {
        for (NSDictionary *row in self.crossAppRows) {
            NSString *bundle = [row[@"bundle"] isKindOfClass:[NSString class]] ? row[@"bundle"] : @"";
            ensure(bundle);
        }
        for (FLEXingRule *rule in [store allLocalRules] ?: @[]) {
            if (rule.bundleIdentifier.length == 0) continue;
            ensure(rule.bundleIdentifier);
            if (rule.ruleUUID.length > 0) [validByBundle[rule.bundleIdentifier] addObject:rule.ruleUUID];
        }
    } else {
        NSString *bundle = self.bundleIdentifier ?: FLEXingAuditCurrentBundleID();
        ensure(bundle);
        for (FLEXingRule *rule in [store localRulesForBundle:bundle] ?: @[]) {
            if (rule.ruleUUID.length > 0) [validByBundle[bundle] addObject:rule.ruleUUID];
        }
    }

    NSUInteger removed = 0;
    for (NSString *bundle in validByBundle) {
        NSSet<NSString *> *valid = validByBundle[bundle];
        removed += [FLEXingRuleAudit pruneRecordsNotInUUIDs:valid forBundle:bundle];
        removed += [FLEXingHitStats pruneStatsNotInUUIDs:valid forBundle:bundle];
    }
    [self reloadAll];
    if (removed > 0) {
        FLEXingShowNotice(@"已清理失效记录",
                          [NSString stringWithFormat:@"移除了 %lu 条已删除规则留下的检查 / 命中记录。",
                           (unsigned long)removed]);
    } else {
        FLEXingShowNotice(@"没有失效记录", @"检查记录与当前规则库一致。");
    }
}

- (void)promptClearRecords {
    NSMutableSet<NSString *> *bundles = [NSMutableSet set];
    if (self.showingAllApps) {
        for (NSDictionary *row in self.crossAppRows) {
            id bundle = row[@"bundle"];
            if ([bundle isKindOfClass:[NSString class]] && [bundle length] > 0) [bundles addObject:bundle];
        }
    } else {
        NSString *bundle = self.bundleIdentifier ?: FLEXingAuditCurrentBundleID();
        if (bundle.length > 0) [bundles addObject:bundle];
    }
    if (bundles.count == 0) {
        FLEXingShowNotice(@"没有检查记录", @"当前没有可清空的规则检查数据。");
        return;
    }

    __weak typeof(self) weakSelf = self;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"清空检查记录"
                         message:[NSString stringWithFormat:@"将清除 %@ 的规则检查与命中记录，规则本身不受影响。",
                                  self.showingAllApps ? @"全部 App" : (self.bundleIdentifier ?: @"当前 App")]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"清空" style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *action) {
        for (NSString *bundle in bundles) {
            [FLEXingRuleAudit resetForBundle:bundle];
            [FLEXingHitStats pruneStatsNotInUUIDs:[NSSet set] forBundle:bundle];
        }
        [weakSelf reloadAll];
        FLEXingShowNotice(@"已清空", @"规则检查与命中记录已清除。");
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 分享

- (void)shareTapped:(id)sender {
    NSDictionary *report = self.showingAllApps
        ? @{ @"generator": @{ @"name": @"FlexPatch", @"kind": @"ruleAudit" },
             @"generatedAt": @([NSDate date].timeIntervalSince1970),
             @"apps": [FLEXingRuleAudit allSnapshots] }
        : @{ @"generator": @{ @"name": @"FlexPatch", @"kind": @"ruleAudit" },
             @"generatedAt": @([NSDate date].timeIntervalSince1970),
             @"bundleIdentifier": self.bundleIdentifier ?: @"",
             @"rules": [FLEXingRuleAudit snapshotForBundle:self.bundleIdentifier ?: @""] };

    NSString *json = @"";
    NSData *data = nil;
    @try {
        data = [NSJSONSerialization dataWithJSONObject:report
                                               options:NSJSONWritingPrettyPrinted
                                                 error:nil];
    } @catch (__unused NSException *exception) {
        data = nil;
    }
    if (data) json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";

    NSMutableArray *items = [NSMutableArray array];
    __block NSString *tempPath = nil;
    if (data.length > 0) {
        NSString *name = [NSString stringWithFormat:@"FlexPatch-RuleAudit-%@.json",
                          self.bundleIdentifier.length > 0 ? self.bundleIdentifier : @"all"];
        tempPath = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
        if ([data writeToFile:tempPath atomically:YES]) {
            [items addObject:[NSURL fileURLWithPath:tempPath]];
        }
    }

    NSString *pathToClean = tempPath;
    FLEXingPresentShareMenu(self, self.navigationItem.rightBarButtonItem.customView ?: self.view,
                            items, json, @"FlexPatch 规则检查", ^{
        if (pathToClean.length > 0) {
            [[NSFileManager defaultManager] removeItemAtPath:pathToClean error:nil];
        }
    });
}

@end
