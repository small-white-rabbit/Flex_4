//
//  FLEXingAdDiagnostics.m
//  FlexPatch
//

#import "FLEXingAdDiagnostics.h"
#import "FLEXingFeedAdHider.h"
#import "FLEXingFeedAdDataFilter.h"
#import "FLEXingPlaceholderHealer.h"
#import "FLEXingAdMemory.h"
#import "FLEXingRuleAudit.h"
#import "FLEXingLaunchAdTerminator.h"
#import "FLEXingPageAdSlotTakeover.h"
#import "FLEXingHookRegistry.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingExternalAdLexicon.h"
#import "FLEXingUIStyle.h"
#import "FLEXingShareCenter.h"
#import <objc/runtime.h>

NSString * const FLEXingAdDiagnosticsKindUncategorizedAd = @"uncategorized-ad";
NSString * const FLEXingAdDiagnosticsKindViewHidden      = @"view-hidden";
NSString * const FLEXingAdDiagnosticsKindOutletMiss      = @"outlet-miss";

static const NSUInteger kAdDiagnosticsMaxEntries = 80;
static const NSUInteger kAdDiagnosticsMaxPerKind  = 24;

static NSMutableArray<NSMutableDictionary *> *gAdDiagEntries;
static NSMutableDictionary<NSString *, NSMutableDictionary *> *gAdDiagIndex;
static NSLock *gAdDiagLock;

static NSLock *FLEXingAdDiagnosticsLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSMutableArray<NSMutableDictionary *> *FLEXingAdDiagnosticsEntries(void) {
    static NSMutableArray *entries;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ entries = [NSMutableArray array]; });
    return entries;
}

static NSMutableDictionary<NSString *, NSMutableDictionary *> *FLEXingAdDiagnosticsIndex(void) {
    static NSMutableDictionary *index;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ index = [NSMutableDictionary dictionary]; });
    return index;
}

/// 各模块的 diagnostics 里偶尔会混进 NSSet / NSDate / IMP 之类不可序列化的值。
/// 整份报告要能落盘，所以逐个模块做一次 JSON 校验，坏掉的键直接丢（保留其余）。
static NSDictionary *FLEXingAdDiagnosticsJSONSafeDict(NSDictionary *dict) {
    if (![dict isKindOfClass:NSDictionary.class]) return @{};
    if ([NSJSONSerialization isValidJSONObject:dict]) return dict;

    NSMutableDictionary *safe = [NSMutableDictionary dictionary];
    for (NSString *key in dict) {
        id value = dict[key];
        if (!value) continue;
        if ([NSJSONSerialization isValidJSONObject:@[ value ]]) safe[key] = value;
    }
    safe[@"droppedKeys"] = @"含不可序列化的值，已剔除";
    return safe;
}

/// 视图类的「祖先链」摘要：只取类名，用来判断广告语义是不是落在基类上。
static NSArray<NSString *> *FLEXingAdDiagnosticsClassChain(Class cls, NSInteger limit) {
    NSMutableArray<NSString *> *chain = [NSMutableArray array];
    Class cursor = cls;
    NSInteger guard = 0;
    while (cursor && guard++ < limit) {
        NSString *name = NSStringFromClass(cursor);
        if (name.length == 0) break;
        [chain addObject:name];
        cursor = class_getSuperclass(cursor);
        if (cursor == [NSObject class]) break;
    }
    return chain;
}

@implementation FLEXingAdDiagnostics

+ (instancetype)sharedRecorder {
    static FLEXingAdDiagnostics *recorder;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ recorder = [FLEXingAdDiagnostics new]; });
    return recorder;
}

+ (void)noteKind:(NSString *)kind summary:(NSString *)summary
          detail:(NSDictionary<NSString *, id> *)detail {
    if (kind.length == 0) return;

    NSString *signature = [NSString stringWithFormat:@"%@|%@", kind, summary ?: @""];
    [FLEXingAdDiagnosticsLock() lock];
    NSMutableDictionary *existing = FLEXingAdDiagnosticsIndex()[signature];
    if (existing) {
        existing[@"count"] = @([existing[@"count"] unsignedIntegerValue] + 1);
        existing[@"lastAt"] = @([NSDate date].timeIntervalSince1970);
        [FLEXingAdDiagnosticsLock() unlock];
        return;
    }

    NSUInteger sameKind = 0;
    for (NSMutableDictionary *entry in FLEXingAdDiagnosticsEntries()) {
        if ([entry[@"kind"] isEqual:kind]) sameKind++;
    }
    if (sameKind < kAdDiagnosticsMaxPerKind &&
        FLEXingAdDiagnosticsEntries().count < kAdDiagnosticsMaxEntries) {
        NSMutableDictionary *entry = [@{
            @"kind": kind,
            @"summary": summary ?: @"",
            @"count": @1,
            @"firstAt": @([NSDate date].timeIntervalSince1970),
            @"lastAt": @([NSDate date].timeIntervalSince1970),
        } mutableCopy];
        if (detail.count > 0) entry[@"detail"] = detail;
        [FLEXingAdDiagnosticsEntries() addObject:entry];
        FLEXingAdDiagnosticsIndex()[signature] = entry;
    }
    [FLEXingAdDiagnosticsLock() unlock];
}

+ (void)noteClassOnce:(NSString *)kind
            className:(NSString *)className
                extra:(NSDictionary<NSString *, id> *)extra {
    if (kind.length == 0 || className.length == 0) return;
    // 隐藏动作每次命中都会调到这里；已记过的类不必再重建 6 层父类链、
    // 也不必再分配 detail 字典 —— noteKind 会负责累加 count / lastAt。
    NSString *signature = [NSString stringWithFormat:@"%@|%@", kind, className];
    [FLEXingAdDiagnosticsLock() lock];
    NSMutableDictionary *existing = FLEXingAdDiagnosticsIndex()[signature];
    if (existing) {
        existing[@"count"] = @([existing[@"count"] unsignedIntegerValue] + 1);
        existing[@"lastAt"] = @([NSDate date].timeIntervalSince1970);
    }
    [FLEXingAdDiagnosticsLock() unlock];
    if (existing) return;

    NSMutableDictionary *detail = [extra mutableCopy] ?: [NSMutableDictionary dictionary];
    detail[@"classChain"] = FLEXingAdDiagnosticsClassChain(NSClassFromString(className), 6);
    [self noteKind:kind summary:className detail:detail];
}

+ (NSDictionary<NSString *, id> *)reportForBundle:(NSString *)bundleIdentifier {
    NSString *bundleID = bundleIdentifier ?: @"";

    NSMutableArray *symptoms = [NSMutableArray array];
    [FLEXingAdDiagnosticsLock() lock];
    for (NSDictionary *entry in FLEXingAdDiagnosticsEntries()) {
        [symptoms addObject:[entry copy]];
    }
    [FLEXingAdDiagnosticsLock() unlock];

    NSDictionary *hider = FLEXingAdDiagnosticsJSONSafeDict(
        [[FLEXingFeedAdHider sharedHider] diagnostics]);
    NSDictionary *dataFilter = FLEXingAdDiagnosticsJSONSafeDict(
        [[FLEXingFeedAdDataFilter sharedFilter] diagnostics]);
    NSDictionary *healer = FLEXingAdDiagnosticsJSONSafeDict(
        [[FLEXingPlaceholderHealer sharedHealer] diagnostics]);

    NSMutableDictionary *report = [NSMutableDictionary dictionary];
    report[@"generator"] = @{
        @"name": @"FlexPatch",
        @"kind": @"adDiagnostics",
        @"format": @1,
    };
    report[@"generatedAt"] = @([NSDate date].timeIntervalSince1970);
    report[@"bundleIdentifier"] = bundleID;
    report[@"memory"] = @{
        @"summary": FLEXingAdMemorySummary(bundleID),
        @"confirmedClasses": FLEXingAdMemoryConfirmedClasses(bundleID),
        @"rejectedClasses": FLEXingAdMemoryRejectedClasses(bundleID),
        @"exportSelectors": FLEXingAdMemoryExportSelectors(bundleID),
        @"diagnostics": FLEXingAdMemoryDiagnostics(bundleID),
    };
    report[@"modules"] = @{
        @"feedAdHider": hider,
        @"feedAdDataFilter": dataFilter,
        @"placeholderHealer": healer,
        @"ruleAudit": FLEXingAdDiagnosticsJSONSafeDict(
            [FLEXingRuleAudit diagnosticsForBundle:bundleID]),
        // 2026-12-09 方案 §3~§5 / P2
        @"launchTerminator": FLEXingAdDiagnosticsJSONSafeDict(FLEXingLaunchAdTerminatorDiagnostics()),
        @"pageAdSlot": FLEXingAdDiagnosticsJSONSafeDict([[FLEXingPageAdSlotTakeover sharedTakeover] diagnostics]),
        @"filterKeyLearning": FLEXingAdDiagnosticsJSONSafeDict(FLEXingAdFilterKeyLearningSnapshot()),
        @"externalLexicon": FLEXingAdDiagnosticsJSONSafeDict(FLEXingExternalLexiconDiagnostics(bundleID)),
        // 审查建议 1：多模块 hook 仲裁链。conflictCount > 0 说明有两个模块踩了同一个 selector。
        @"hookRegistry": FLEXingAdDiagnosticsJSONSafeDict(FLEXingHookRegistryDiagnostics()),
    };
    report[@"symptoms"] = symptoms;
    report[@"reading"] = @[
        @"取消认：symptoms 里 kind=uncategorized-ad 是被隐藏、但类名不含广告语义的类 —— 换个 App 就是词表缺口的候选。",
        @"看漏没漏：modules.feedAdDataFilter.droppedTotal 为 0 而 hookCount > 0，说明出口接管了但一条没剔，广告可能走别的出口。",
        @"看空白：modules.placeholderHealer 里 lockedCellClasses 越多，说明这个 App 越依赖尺寸层坍陷。",
        @"看规则有效性：modules.ruleAudit.blank > 0 说明有规则只藏了视图、行还占高；ineffective > 0 说明命中后仍看得见。",
        @"整页广告位（广告独占翻页器一页，如 UC 小说插页）：隐藏 / 归零必然整页空白。看 modules.pageAdSlot —— pageSkips > 0 说明 UIPageViewController 已跳过广告页；collectionTakeovers > 0 说明分页列表的数据数组已证实身份并过滤；log 里 pageslot.cv.unproven 说明数组身份没证实（不猜），可改用 FilterAdItems 模板规则。不要再堆隐藏/归零规则。",
        @"开屏：modules.launchTerminator —— s0Installed 是预防层装上的钩子数，failCallbacks 是替 SDK 回调「无广告」的次数，timerFires / endCalls 是让倒计时走完 / 调结束方法的次数；downgrade 非空说明上次启动崩过、已自动降档。",
        @"FilterAdItems 学习：modules.filterKeyLearning 按条目类列出 active（参与剔除）/ shadow（影子期）/ poisoned（命中过宽已停用）的键。",
    ];
    return report;
}

+ (NSString *)reportPathForBundle:(NSString *)bundleIdentifier {
    NSArray<NSString *> *documents =
        NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *directory = documents.firstObject;
    if (directory.length == 0) return nil;

    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"yyyyMMdd-HHmm";
    });
    NSString *stamp = [formatter stringFromDate:[NSDate date]];
    NSString *name = [NSString stringWithFormat:@"FLEXingAdDiagnostics-%@-%@.json",
                      bundleIdentifier.length > 0 ? bundleIdentifier : @"app", stamp];
    return [directory stringByAppendingPathComponent:name];
}

+ (NSString *)writeReportForBundle:(NSString *)bundleIdentifier {
    NSDictionary *report = [self reportForBundle:bundleIdentifier];
    NSError *error = nil;
    NSData *data = nil;
    // JSONSerialization 遇到不可序列化的值会抛异常（不是返回 nil），必须兜住，
    // 否则「导出诊断」本身会把宿主 App 崩掉。
    @try {
        data = [NSJSONSerialization dataWithJSONObject:report
                                              options:NSJSONWritingPrettyPrinted
                                                error:&error];
    } @catch (NSException *exception) {
        NSLog(@"[FlexPatch] 识别诊断序列化异常：%@", exception.reason);
        data = nil;
    }
    if (!data) {
        NSLog(@"[FlexPatch] 识别诊断序列化失败：%@", error.localizedDescription);
        return nil;
    }
    NSString *path = [self reportPathForBundle:bundleIdentifier];
    if (path.length == 0) return nil;
    if (![data writeToFile:path atomically:YES]) {
        NSLog(@"[FlexPatch] 识别诊断写入失败：%@", path);
        return nil;
    }
    NSLog(@"[FlexPatch] 识别诊断已生成：%@（%lu 字节）", path, (unsigned long)data.length);
    return path;
}

@end

#pragma mark - 诊断页

@interface FLEXingAdDiagnosticsViewController ()
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, copy) NSString *reportPath;
@end

@implementation FLEXingAdDiagnosticsViewController

- (instancetype)initForCurrentBundle {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _bundleIdentifier = [NSBundle.mainBundle.bundleIdentifier copy] ?: @"";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"FlexPatch — 识别诊断";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    FLEXingApplyUniformAppearance(self);

    self.textView = [[UITextView alloc] initWithFrame:CGRectZero];
    self.textView.editable = NO;
    self.textView.alwaysBounceVertical = YES;
    self.textView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.textView.textContainerInset = UIEdgeInsetsMake(12, 12, 12, 12);
    self.textView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.textView];
    [NSLayoutConstraint activateConstraints:@[
        [self.textView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [self.textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.textView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    UIBarButtonItem *share = [[UIBarButtonItem alloc] initWithTitle:@"分享"
                                                               style:UIBarButtonItemStyleDone
                                                              target:self
                                                              action:@selector(shareTapped:)];
    FLEXingStyleBarButtonItem(share, nil);
    self.navigationItem.rightBarButtonItem = share;

    [self reloadReport];
}

- (void)reloadReport {
    NSDictionary *report = [FLEXingAdDiagnostics reportForBundle:self.bundleIdentifier];
    NSData *data = nil;
    @try {
        data = [NSJSONSerialization dataWithJSONObject:report
                                               options:NSJSONWritingPrettyPrinted
                                                 error:nil];
    } @catch (__unused NSException *exception) {
        data = nil;
    }
    NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
    self.reportPath = [FLEXingAdDiagnostics writeReportForBundle:self.bundleIdentifier];

    NSMutableString *head = [NSMutableString string];
    [head appendFormat:@"%@\n\n", FLEXingAdMemorySummary(self.bundleIdentifier)];
    [head appendFormat:@"%@\n\n", self.reportPath ?: @"（报告文件写入失败，只能分享文本）"];
    [head appendString:@"—— 以下为完整报告 ——\n\n"];
    [head appendString:json ?: @""];
    self.textView.text = head;
}

- (void)shareTapped:(id)sender {
    NSArray *items = nil;
    if (self.reportPath.length > 0) {
        items = @[[NSURL fileURLWithPath:self.reportPath]];
    }
    NSString *text = self.textView.text;
    FLEXingPresentShareMenu(self, self.navigationItem.rightBarButtonItem.customView ?: self.view,
                            items, text, @"FlexPatch 识别诊断", nil);
}

@end
