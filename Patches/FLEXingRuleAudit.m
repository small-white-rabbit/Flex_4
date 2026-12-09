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
    return [entry[@"blank"] integerValue] > 0 || [entry[@"ineffective"] integerValue] > 0;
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
    NSMutableDictionary *entry = FLEXingAuditEntries()[uuid];
    if (!entry) {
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
            // 影响面：这条规则到底命中了多少个不同的类。
            // 批量加的功能不明规则最常见的特征就是「一装上去影响十几个类」。
            @"classes": [NSMutableArray array],
            @"classCount": @0,
        } mutableCopy];
        FLEXingAuditEntries()[uuid] = entry;
    }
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
        entry[@"lastVerdict"] = key;
        entry[@"lastAt"] = @([NSDate date].timeIntervalSince1970);
        entry[@"lastRowHeight"] = @(rowFound ? rowHeight : 0);
        entry[@"lastFrame"] = NSStringFromCGRect(frame);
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
        if (!gAuditFlushScheduled) {
            gAuditFlushScheduled = YES;
            needFlush = YES;
        }
    }
    [FLEXingAuditLock() unlock];

    if (!needFlush) return;
    // 合并写盘：连续命中只落一次，且不在主线程做 IO。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [FLEXingAuditLock() lock];
        gAuditFlushScheduled = NO;
        [FLEXingAuditLock() unlock];
        [self writeSnapshotForBundle:FLEXingAuditCurrentBundleID()];
    });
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
    if (![entry isKindOfClass:[NSDictionary class]]) return @"尚未采样";

    NSInteger samples = [entry[@"samples"] integerValue];
    if (samples <= 0) {
        NSInteger hits = [entry[@"hits"] integerValue];
        return hits > 0 ? [NSString stringWithFormat:@"命中 %ld 次 · 尚未采样", (long)hits]
                        : @"尚未命中";
    }
    return [NSString stringWithFormat:@"有效 %ld · 空白 %ld · 无效 %ld",
            (long)[entry[FLEXingRuleAuditVerdictKeyEffective] integerValue],
            (long)[entry[FLEXingRuleAuditVerdictKeyBlank] integerValue],
            (long)[entry[FLEXingRuleAuditVerdictKeyIneffective] integerValue]];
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

+ (NSString *)detailTextForRule:(FLEXingRule *)rule
                          entry:(NSDictionary *)entry
                       hitCount:(NSInteger)hitCount {
    NSMutableString *text = [NSMutableString string];

    if (rule) {
        [text appendFormat:@"规则：%@\n", rule.name.length > 0 ? rule.name : (rule.deduplicationKey ?: @"—")];
        [text appendFormat:@"动作：%@（%@）\n", FLEXingRuleActionDisplayName(rule.action),
                          FLEXingRuleLayerShortName(rule.layer)];
        if (rule.className.length > 0) [text appendFormat:@"类：%@\n", rule.className];
        if (rule.selector.length > 0) {
            [text appendFormat:@"方法：%@%@\n", rule.isClassMethod ? @"+" : @"-", rule.selector];
        }
        [text appendFormat:@"状态：%@\n", FLEXingRuleInstallStatusDisplayText(rule.installStatus, rule.enabled)];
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
    }

    if ([entry isKindOfClass:[NSDictionary class]]) {
        [text appendFormat:@"\n─── 检查结果 ───\n"];
        [text appendFormat:@"%@\n", [self summaryLineForEntry:entry]];
        [text appendFormat:@"命中 %ld 次 · 采样 %ld 次\n",
                             (long)MAX(hitCount, [entry[@"hits"] integerValue]),
                             (long)[entry[@"samples"] integerValue]];
        NSString *lastVerdict = entry[@"lastVerdict"];
        if ([lastVerdict isKindOfClass:[NSString class]] && lastVerdict.length > 0) {
            [text appendFormat:@"最近判定：%@\n", FLEXingRuleAuditVerdictDisplayName(lastVerdict)];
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
        } else if ([entry[@"samples"] integerValue] == 0) {
            [text appendString:@"\n还没采到样：可能规则还没作用到视图，"
                              @"也可能这个动作本来就不改变可见性（方法层 / 禁交互 / 倒计时）。\n"];
        }
    } else {
        [text appendFormat:@"\n─── 检查结果 ───\n尚未采样。"];
        if (hitCount > 0) {
            [text appendString:@"命中过，但这个动作不产生「看得见/看不见」的结果（方法层调用、"
                              @"禁交互、倒计时等），所以没有效果数据。"];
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
- (void)reloadAll;
- (void)reloadSingleApp;
- (void)reloadCrossApp;
- (NSDictionary *)displayEntryForUUID:(NSString *)uuid fallback:(NSDictionary *)fallback;
- (NSInteger)rankForEntry:(NSDictionary *)entry;
- (void)decorateBadge:(UITableViewCell *)cell entry:(NSDictionary *)entry;
- (NSString *)overviewText;
- (void)shareTapped:(id)sender;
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
    self.navigationItem.rightBarButtonItem = share;

    [self reloadAll];
}

- (void)reloadAll {
    if (self.showingAllApps) {
        [self reloadCrossApp];
    } else {
        [self reloadSingleApp];
    }
    [self.tableView reloadData];
    [self.refreshControl endRefreshing];
}

- (void)reloadSingleApp {
    NSString *bundleID = self.bundleIdentifier ?: FLEXingAuditCurrentBundleID();
    // 规则来源用合并快照（本地 + 订阅），与执行期看到的是同一份。
    FLEXingRuleSnapshot *snapshot =
        [[FLEXingRuleStore sharedStore] mergedSnapshotForBundle:bundleID];
    self.rules = snapshot.rules ?: @[];
    self.entries = [FLEXingRuleAudit snapshotForBundle:bundleID] ?: @{};
    self.hitCounts = [FLEXingHitStats loadStatsForBundle:bundleID] ?: @{};

    NSDictionary *entries = self.entries;
    self.sortedRules = [self.rules sortedArrayUsingComparator:^NSComparisonResult(FLEXingRule *a, FLEXingRule *b) {
        NSInteger ra = [self rankForEntry:entries[a.ruleUUID ?: @""]];
        NSInteger rb = [self rankForEntry:entries[b.ruleUUID ?: @""]];
        if (ra != rb) return ra < rb ? NSOrderedAscending : NSOrderedDescending;
        return [(a.name ?: a.className ?: @"") compare:(b.name ?: b.className ?: @"")];
    }];
}

- (void)reloadCrossApp {
    NSDictionary<NSString *, NSDictionary<NSString *, NSDictionary *> *> *all =
        [FLEXingRuleAudit allSnapshots];
    NSDictionary<NSString *, NSDictionary<NSString *, NSDictionary<NSString *, id> *> *> *allHits =
        [FLEXingHitStats loadAllStats] ?: @{};
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    NSArray<NSString *> *bundles = [all.allKeys sortedArrayUsingSelector:@selector(compare:)];

    for (NSString *bundleID in bundles) {
        NSDictionary *entries = all[bundleID];
        NSDictionary *hits = allHits[bundleID];
        for (NSString *uuid in entries) {
            // 命中数优先用跨层统计（方法层规则只有那份数据）。
            NSMutableDictionary *entry = [entries[uuid] mutableCopy];
            NSInteger hitCount = [hits[uuid][@"count"] integerValue];
            if (hitCount > [entry[@"hits"] integerValue]) entry[@"hits"] = @(hitCount);
            [rows addObject:@{ @"bundle": bundleID, @"uuid": uuid, @"entry": entry }];
        }
    }
    // 问题优先，其次样本多的在前。
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger pa = FLEXingRuleAuditEntryHasProblem(a[@"entry"]) ? 0 : 1;
        NSInteger pb = FLEXingRuleAuditEntryHasProblem(b[@"entry"]) ? 0 : 1;
        if (pa != pb) return pa < pb ? NSOrderedAscending : NSOrderedDescending;
        NSInteger sa = [a[@"entry"][@"samples"] integerValue];
        NSInteger sb = [b[@"entry"][@"samples"] integerValue];
        if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"bundle"] compare:b[@"bundle"]];
    }];
    self.crossAppRows = rows;
    self.entries = @{};
    self.hitCounts = @{};
    self.rules = @[];
    self.sortedRules = @[];
}

#pragma mark - 组合展示

/// 命中数优先取跨层统计（L1 方法规则只有那份数据），audit 自己的 hits 只作后备。
- (NSDictionary *)displayEntryForUUID:(NSString *)uuid fallback:(NSDictionary *)fallback {
    NSDictionary *hit = uuid.length > 0 ? self.hitCounts[uuid] : nil;
    if (![hit isKindOfClass:[NSDictionary class]]) return fallback;

    NSInteger hitCount = [hit[@"count"] integerValue];
    if (![fallback isKindOfClass:[NSDictionary class]]) {
        if (hitCount <= 0) return nil;
        return @{ @"hits": @(hitCount), @"samples": @0, @"lastVerdict": @"" };
    }
    if (hitCount <= [fallback[@"hits"] integerValue]) return fallback;

    NSMutableDictionary *copy = [fallback mutableCopy];
    copy[@"hits"] = @(hitCount);
    return copy;
}

- (NSInteger)rankForEntry:(NSDictionary *)entry {
    if (![entry isKindOfClass:[NSDictionary class]]) return 2;
    if ([entry[FLEXingRuleAuditVerdictKeyIneffective] integerValue] > 0) return 0;
    if ([entry[FLEXingRuleAuditVerdictKeyBlank] integerValue] > 0) return 1;
    if ([entry[@"samples"] integerValue] == 0) return 2;
    return 3;
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.showingAllApps ? 1 : 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (self.showingAllApps) return @"全部 App 的检查记录";
    return section == 0 ? @"概览" : @"规则（问题优先）";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (self.showingAllApps || section != 1) return nil;
    return @"有效 = 命中后真的消失且没留空白；空白 = 消失了但行还占着高度（该行只能靠数据层或占位自愈）；"
            @"无效 = 命中后仍看得见。检查只观察、不改动视图。";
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
        FLEXingRuleAction rowAction = (FLEXingRuleAction)[entry[@"action"] integerValue];
        NSString *rowDetail = [NSString stringWithFormat:@"%@ · %@ · %@%@",
                               row[@"bundle"], FLEXingRuleActionDisplayName(rowAction),
                               [FLEXingRuleAudit summaryLineForEntry:entry],
                               FLEXingRuleActionIsSuperseded(rowAction) ? @" · ⚠ 旧动作" : @""];
        cell.detailTextLabel.text = rowDetail;
        [self decorateBadge:cell entry:entry];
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
    [detail appendFormat:@"%@ · %@", FLEXingRuleActionDisplayName(rule.action),
                          [FLEXingRuleAudit summaryLineForEntry:entry]];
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
    cell.detailTextLabel.text = detail;
    [self decorateBadge:cell entry:entry];
    return cell;
}

- (void)decorateBadge:(UITableViewCell *)cell entry:(NSDictionary *)entry {
    NSString *verdict = [entry isKindOfClass:[NSDictionary class]] ? entry[@"lastVerdict"] : nil;
    NSString *text = FLEXingRuleAuditVerdictDisplayName(verdict);
    UIColor *color = FLEXingUISecondaryTextColor();

    if (FLEXingRuleAuditEntryShouldRetire(entry)) {
        text = @"待复查";
        color = FLEXingUIDestructiveColor();
    } else if (FLEXingRuleAuditEntryHasProblem(entry)) {
        if ([entry[FLEXingRuleAuditVerdictKeyIneffective] integerValue] > 0) {
            text = [entry[FLEXingRuleAuditVerdictKeyBlank] integerValue] > 0 ? @"无效/空白" : @"无效";
            color = FLEXingUIDestructiveColor();
        } else {
            text = @"空白";
            color = FLEXingUIWarningColor();
        }
    } else if ([entry[@"samples"] integerValue] > 0) {
        color = FLEXingUISuccessColor();
    }

    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    label.textColor = color;
    [label sizeToFit];
    cell.accessoryView = label;
}

- (NSString *)overviewText {
    NSInteger total = self.rules.count;
    NSInteger sampled = 0, effective = 0, blank = 0, ineffective = 0, superseded = 0;
    for (FLEXingRule *rule in self.rules) {
        if (FLEXingRuleActionIsSuperseded(rule.action)) superseded++;
        NSDictionary *entry = [self displayEntryForUUID:rule.ruleUUID fallback:self.entries[rule.ruleUUID ?: @""]];
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        if ([entry[@"samples"] integerValue] > 0) sampled++;
        effective   += [entry[FLEXingRuleAuditVerdictKeyEffective] integerValue];
        blank       += [entry[FLEXingRuleAuditVerdictKeyBlank] integerValue];
        ineffective += [entry[FLEXingRuleAuditVerdictKeyIneffective] integerValue];
    }

    NSString *supersededNote = superseded > 0
        ? [NSString stringWithFormat:@"⚠ %ld 条用了 F6 接管后已无必要的旧动作（标记「⚠ 旧动作」），点开看取舍建议。\n",
                                     (long)superseded]
        : @"";
    if (sampled == 0) {
        return [NSString stringWithFormat:@"规则 %ld 条 · 还没有可核查的命中。\n在目标 App 里滑动/切换页面，"
                                          @"让规则真的作用到视图上，再回来看这里。\n%@",
                (long)total, supersededNote];
    }
    NSMutableString *overview = [NSMutableString stringWithFormat:
        @"规则 %ld 条 · 已核查 %ld 条\n有效 %ld · 空白 %ld · 无效 %ld\n",
        (long)total, (long)sampled, (long)effective, (long)blank, (long)ineffective];
    [overview appendString:supersededNote];
    [overview appendString:@"点一行看这条规则具体做了什么。"];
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
