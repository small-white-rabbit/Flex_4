//
//  FLEXingSettingsViewController.m
//  FLEXingManager
//

#import "FLEXingSettingsViewController.h"
#import "FLEXingUsageViewController.h"
#import "FLEXingAdMemoryCenterViewController.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"
#import <UIKit/UIKit.h>
#import "../Patches/FLEXingRuleStore.h"
#import "../Patches/FLEXingRuleAudit.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/stat.h>

static NSString * const FLEXingGitHubRepository = @"small-white-rabbit/Flex_4";

#pragma mark - 注入诊断页
// roothide 的 App 级「tweak 注入」开关可以单独关闭某个 App 的注入：此时注入器
// 根本不加载 tweak（不崩溃、不报错、没有任何日志），改插件侧配置无效。
// 这里直接读 %ctor 写下的 append-only 启动追踪日志，用来区分
// 「tweak 根本没进进程」和「进来了但在某一步 return」。

// bundleID → App 显示名（与首页同款：越狱 / roothide 环境下 LSApplicationProxy 可跨 App 查到
// localizedName）；查不到时回退 bundleID 本身，保证时间线总有可读标识。
static NSString *FLEXingDiagnosticsDisplayNameForBundle(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return @"";
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (proxyClass) {
        id proxy = [proxyClass performSelector:@selector(applicationProxyForIdentifier:)
                                    withObject:bundleIdentifier];
        SEL nameSelector = NSSelectorFromString(@"localizedName");
        if ([proxy respondsToSelector:nameSelector]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            NSString *name = [proxy performSelector:nameSelector];
#pragma clang diagnostic pop
            if ([name isKindOfClass:NSString.class] && name.length > 0) return name;
        }
    }
    return bundleIdentifier;
}

@interface FLEXingInjectionDiagnosticsViewController : UIViewController
- (NSString *)buildTraceText;
@end

@implementation FLEXingInjectionDiagnosticsViewController {
    UITextView *_textView;
    BOOL _loadingTrace;
}

+ (NSString *)summaryForRawTrace:(NSString *)raw {
    NSArray<NSString *> *lines = [raw componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *byBundle = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *order = [NSMutableArray array];

    for (NSString *line in lines) {
        NSRange marker = [line rangeOfString:@"bundle="];
        if (marker.location == NSNotFound) continue;
        NSString *rest = [line substringFromIndex:NSMaxRange(marker)];
        NSRange separator = [rest rangeOfString:@" | "];
        NSString *bundle = separator.location == NSNotFound ? rest : [rest substringToIndex:separator.location];
        if (bundle.length == 0) continue;
        if (!byBundle[bundle]) {
            byBundle[bundle] = [NSMutableArray array];
            [order addObject:bundle];
        }
        [byBundle[bundle] addObject:line];
    }

    if (order.count == 0) {
        return @"（暂无任何启动记录）\n"
               @"注意：先看上方「写入路径自检」。若各路径均为可写=NO，说明是 trace 落盘\n"
               @"失败（沙盒拒绝写共享目录），并不代表 tweak 没进进程。\n"
               @"若自检显示可写=YES 却仍无记录，才考虑注入器层被拒：\n"
               @"最常见原因是 roothide 里对该 App 关闭了 tweak 注入（勾选了禁用 / 排除），"
               @"请取消勾选后重新打开 App；其次才考虑反注入或 __RESTRICT。\n";
    }

    NSMutableString *out = [NSMutableString string];
    for (NSString *bundle in order) {
        NSArray<NSString *> *rows = byBundle[bundle];
        [out appendFormat:@"\n● %@（共 %lu 条，显示最近 12 条）\n", bundle, (unsigned long)rows.count];
        NSUInteger start = rows.count > 12 ? rows.count - 12 : 0;
        for (NSUInteger i = start; i < rows.count; i++) {
            [out appendFormat:@"  %@\n", rows[i]];
        }
    }
    return out;
}

/// 解析单行 trace。行格式（见 Shared/FLEXingConfig.m FLEXingTraceLaunch）：
///   时间 | pid=xxx | bundle=xxx | proc=xxx | event | detail
/// detail 可能本身含「 | 」，所以 event 取第 5 段、detail 取剩余段拼回。
+ (NSDictionary<NSString *, NSString *> *)_parseTraceLine:(NSString *)line {
    NSRange firstSep = [line rangeOfString:@" | "];
    if (firstSep.location == NSNotFound) return nil;
    NSString *time = [line substringToIndex:firstSep.location];

    NSString *bundle = @"";
    NSRange bMarker = [line rangeOfString:@"bundle="];
    if (bMarker.location != NSNotFound) {
        NSString *rest = [line substringFromIndex:NSMaxRange(bMarker)];
        NSRange sep = [rest rangeOfString:@" | "];
        bundle = sep.location == NSNotFound ? rest : [rest substringToIndex:sep.location];
    }

    NSString *event = @"", *detail = @"";
    NSArray<NSString *> *parts = [line componentsSeparatedByString:@" | "];
    if (parts.count >= 6) {
        event = parts[4];
        NSArray<NSString *> *detailParts = [parts subarrayWithRange:NSMakeRange(5, parts.count - 5)];
        detail = [detailParts componentsJoinedByString:@" | "];
    }
    return @{ @"time": time, @"bundle": bundle, @"event": event, @"detail": detail };
}

/// 「启动记录」时间线：以 ctor.reached 作为一次启动的起点，取该次启动内最后一条
/// launch.summary 作为结论；按时间倒序（最新在上）。结论用 emoji 标记：
///   ✅ 注入成功  ⏸️ 已跳过 / 已暂停  ⚠️ 注入中断（无结论，多半崩溃）
/// 没有 ctor.reached 的 App 根本不会出现在这里 —— 那意味着 tweak 没进进程，
/// 靠顶部说明提示用户去查 roothide。
+ (NSString *)launchRecordsForRawTrace:(NSString *)raw {
    NSArray<NSString *> *lines = [raw componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSMutableArray<NSMutableDictionary *> *sessions = [NSMutableArray array];
    NSMutableDictionary<NSString *, id> *current = nil;

    for (NSString *line in lines) {
        if (line.length == 0) continue;
        NSDictionary<NSString *, NSString *> *d = [self _parseTraceLine:line];
        if (!d) continue;
        NSString *event = d[@"event"];
        if ([event isEqualToString:@"ctor.reached"]) {
            current = [NSMutableDictionary dictionaryWithDictionary:@{
                @"time": d[@"time"] ?: @"",
                @"bundle": d[@"bundle"] ?: @"",
                @"summary": [NSNull null],
            }];
            [sessions addObject:current];
        } else if (current && [event isEqualToString:@"launch.summary"]) {
            // 只采纳同 bundle 的结论，避免上一条会话的尾巴串到下一条。
            NSString *cb = current[@"bundle"];
            if (cb.length == 0 || [cb isEqualToString:d[@"bundle"]]) {
                current[@"summary"] = d[@"detail"] ?: @"";
            }
        }
    }

    if (sessions.count == 0) return @"";

    NSMutableString *out = [NSMutableString string];
    [out appendString:@"✅=注入成功  ⏸️=已跳过 / 已暂停  ⚠️=注入中断（可能崩溃）。\n"];
    [out appendString:@"打开过但这里没有的 App = tweak 没进该进程（查 roothide 的 tweak 注入开关）。\n\n"];

    const NSUInteger kMaxShow = 30;
    NSUInteger shown = 0;
    // 旧版本曾把同一条日志写进多个可写路径，读取时被拼接成重复行；
    // 这里按「时间 + App + 结论」去重，避免时间线里同一次启动出现多遍。
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSInteger i = (NSInteger)sessions.count - 1; i >= 0 && shown < kMaxShow; i--) {
        NSDictionary *s = sessions[i];
        NSString *time = s[@"time"];
        NSString *bundle = s[@"bundle"];
        NSString *name = FLEXingDiagnosticsDisplayNameForBundle(bundle);
        id summaryObj = s[@"summary"];
        NSString *summary = [summaryObj isKindOfClass:NSString.class] ? summaryObj : nil;

        NSString *marker, *conclusion;
        if (summary.length == 0) {
            marker = @"⚠️";
            conclusion = @"注入中断：进程未走完启动流程（可能崩溃或被杀），翻到下方原始日志看最后停在哪一步";
        } else if ([summary hasPrefix:@"注入成功"]) {
            marker = @"✅";
            conclusion = summary;
        } else if ([summary hasPrefix:@"已跳过"] || [summary hasPrefix:@"已暂停"]) {
            marker = @"⏸️";
            conclusion = summary;
        } else {
            marker = @"⚠️";
            conclusion = summary;
        }

        NSString *appLabel = [name isEqualToString:bundle]
            ? bundle
            : [NSString stringWithFormat:@"%@（%@）", name, bundle];
        NSString *dedupKey = [NSString stringWithFormat:@"%@|%@|%@",
                              time, bundle, summary ?: @""];
        if ([seen containsObject:dedupKey]) continue;
        [seen addObject:dedupKey];
        shown++;
        [out appendFormat:@"%@ | %@ | %@ %@\n", time, appLabel, marker, conclusion];
    }
    if (sessions.count > kMaxShow) {
        [out appendFormat:@"\n… 共 %lu 次启动会话，仅显示最近 %lu 次；完整记录见下方「原始日志」。\n",
            (unsigned long)sessions.count, (unsigned long)kMaxShow];
    }
    return out;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"注入诊断";
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithTitle:@"清空" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(clearTrace)],
        [[UIBarButtonItem alloc] initWithTitle:@"复制" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(copyTrace)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                      target:self action:@selector(reloadTrace)]
    ];

    UILabel *hint = [[UILabel alloc] init];
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    hint.numberOfLines = 0;
    hint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    hint.textColor = UIColor.secondaryLabelColor;
    hint.text = @"用法：清空 → 从后台彻底退出目标 App → 重新打开 → 回本页刷新。第一屏「启动记录」就是结论：时间 | App | 注入结果。列表里没有的 App = tweak 没进该进程，去查 roothide 对该 App 的 tweak 注入开关。";
    [self.view addSubview:hint];

    UITextView *textView = [[UITextView alloc] initWithFrame:CGRectZero];
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    textView.editable = NO;
    textView.alwaysBounceVertical = YES;
    textView.font = [UIFont fontWithName:@"Menlo" size:10] ?: [UIFont systemFontOfSize:10];
    textView.backgroundColor = UIColor.systemBackgroundColor;
    textView.textColor = UIColor.labelColor;
    [self.view addSubview:textView];
    _textView = textView;

    [NSLayoutConstraint activateConstraints:@[
        [hint.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
        [hint.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [hint.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [textView.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:12],
        [textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];

    [self reloadTrace];
}

- (void)reloadTrace {
    if (_loadingTrace) return;
    _loadingTrace = YES;
    _textView.text = @"正在读取诊断信息…";

    // trace 可能多到几百 KB，读取、路径探针和文本拼装全部放后台，避免卡住转场。
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *text = [weakSelf buildTraceText];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_loadingTrace = NO;
            strongSelf->_textView.text = text;
        });
    });
}

/// 后台线程调用：只做文件读取和纯字符串拼装，不碰 UI。
- (NSString *)buildTraceText {
    NSString *raw = FLEXingLaunchTraceContents();
    NSMutableString *text = [NSMutableString string];

    // 1.9.17：结论必须第一屏可见。之前「启动记录」排在几十行路径自检之后，
    //         用户翻半天仍然只看到原始事件流，等于没有结论。
    NSString *launchRecords = [FLEXingInjectionDiagnosticsViewController launchRecordsForRawTrace:raw];
    [text appendString:@"═══ 启动记录（最新在上）═══\n"];
    [text appendString:@"时间 | App | 注入结果\n"];
    [text appendString:launchRecords.length
        ? launchRecords
        : @"（暂无任何启动记录：tweak 没有进过任何进程，或 trace 落盘失败。\n"
          @" 先看下方「写入路径自检」，再看 roothide 是否对目标 App 关闭了 tweak 注入。）\n"];

    [text appendString:@"\n─── 判定方法 ───\n"];
    [text appendString:@"ctor.reached  = tweak 已被注入器加载进进程（最关键的一条）\n"];
    [text appendString:@"skip.*        = %ctor 主动退出，后面写明原因\n"];
    [text appendString:@"launch.summary = 本次启动的最终结论（上面时间线取的就是它）\n"];

    [text appendString:@"\n─── 按 App 汇总（每个 App 最近 12 条原始事件）───\n"];
    [text appendString:[FLEXingInjectionDiagnosticsViewController summaryForRawTrace:raw]];

    [text appendString:@"\n─── 写入路径自检（管理 App 自身进程，仅排查落盘失败时看）───\n"];
    [text appendString:@"这里检测的是管理 App 自己的路径，不代表目标 App；探针不再写入 trace 文件。\n"];
    [text appendString:@"目标 App 的 trace 落在各自沙盒容器（Library/Preferences 或 tmp），本页通过 LSApplicationWorkspace 枚举容器读取。\n"];
    [text appendString:@"每条都「可写=NO」= trace 落盘失败，不代表 tweak 没注入；请连同 errno 一起复制。\n\n"];
    [text appendString:FLEXingLaunchTraceWriteTestReport() ?: @"（自检不可用）\n"];

    [text appendString:@"\n─── 原始日志 ───\n"];
    [text appendString:raw.length ? raw : @"（日志文件为空或不可读）\n"];
    [text appendFormat:@"\n─── 日志位置 ───\n%@\n", FLEXingLaunchTracePath()];
    [text appendString:@"/tmp/com.github.devnoname120.flexing.launchtrace.log\n"];
    [text appendString:@"各 App 容器：Library/Preferences/com.github.devnoname120.flexing.launchtrace.log（上一条为备选 tmp/）\n"];
    return text;
}

- (void)copyTrace {
    UIPasteboard.generalPasteboard.string = _textView.text ?: @"";
    FLEXingShowNotice(@"已复制", @"诊断内容已复制到剪贴板，可直接粘贴发出来排查。");
}

- (void)clearTrace {
    FLEXingClearLaunchTrace();
    [self reloadTrace];
    FLEXingShowNotice(@"已清空", @"现在请从后台彻底退出目标 App，重新打开后回到本页刷新。");
}

@end

#pragma mark - 命中条件自检（P3a）

// 纯模型层自检：不需要注入、不需要目标 App，直接验证「旧口径等价 / 比较方式 /
// 序列化往返与降级哨兵 / 校验文案」。同一份报告在命中条件自检里也能看到。

@interface FLEXingConditionSelfTestViewController : UIViewController
@end

@implementation FLEXingConditionSelfTestViewController {
    UITextView *_textView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"命中条件自检";
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                      target:self action:@selector(reloadReport)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
                                                      target:self action:@selector(shareReport)],
    ];

    _textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    _textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _textView.editable = NO;
    _textView.alwaysBounceVertical = YES;
    _textView.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightRegular];
    _textView.textContainerInset = UIEdgeInsetsMake(12, 12, 24, 12);
    [self.view addSubview:_textView];

    [self reloadReport];
}

- (void)reloadReport {
    _textView.text = FLEXingRuleConditionSelfTestReport();
}

- (void)shareReport {
    NSString *text = _textView.text ?: @"";
    if (text.length == 0) {
        FLEXingShowNotice(@"没有可分享的内容", @"报告还没生成，请先刷新。");
        return;
    }
    FLEXingPresentShareMenu(self, self.view, @[text], text, @"命中条件自检", nil);
}

@end

#pragma mark - 设置页

@interface FLEXingSettingsViewController ()
@property (nonatomic, strong) UISwitch *systemAppsSwitch;
@property (nonatomic, strong) UISwitch *adSkipFallbackSwitch;
@property (nonatomic, strong) UISwitch *placeholderHealSwitch;
@end

@implementation FLEXingSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"设置";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadData];
}

- (void)reloadData {
    // 容器规则导入已由 AppDelegate 的 Darwin 通知统一处理，这里只回读共享文件。
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    [self.tableView reloadData];
}

/// 长说明不再占用副标题，点击行时用弹窗完整展示。
- (void)showRowInfoWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Helpers

- (void)showAlert:(NSString *)title message:(NSString *)message {
    FLEXingShowNotice(title, message);
}

/// 下拉选择：选项收进 cell 右侧的菜单按钮，避免再跳一层页面。
- (UIButton *)dropdownButtonWithTitle:(NSString *)title actions:(NSArray<UIAction *> *)actions {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:[NSString stringWithFormat:@"%@ ▾", title] forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    if (@available(iOS 14.0, *)) {
        button.showsMenuAsPrimaryAction = YES;
        button.menu = [UIMenu menuWithChildren:actions];
    }
    [button sizeToFit];
    return button;
}

- (NSArray<UIAction *> *)hookEngineActions {
    FLEXingHookEngine current = FLEXingGetDefaultHookEngine();
    NSMutableArray<UIAction *> *actions = [NSMutableArray array];
    for (NSInteger index = 0; index <= 2; index++) {
        FLEXingHookEngine engine = (FLEXingHookEngine)index;
        UIAction *action = [UIAction actionWithTitle:FLEXingHookEngineName(engine)
                                               image:nil
                                          identifier:nil
                                             handler:^(UIAction *selected) {
            FLEXingSaveDefaultHookEngine(engine);
            [self.tableView reloadData];
        }];
        if (current == engine) action.state = UIMenuElementStateOn;
        [actions addObject:action];
    }
    return actions;
}

- (NSArray<UIAction *> *)loadTriggerActions {
    FLEXingExplorerLoadTrigger current = FLEXingGetDefaultExplorerLoadTrigger();
    NSArray<NSNumber *> *options = @[@(FLEXingExplorerLoadTriggerWindowReady),
                                     @(FLEXingExplorerLoadTriggerGesture)];
    NSMutableArray<UIAction *> *actions = [NSMutableArray array];
    for (NSNumber *key in options) {
        FLEXingExplorerLoadTrigger trigger = (FLEXingExplorerLoadTrigger)key.integerValue;
        UIAction *action = [UIAction actionWithTitle:FLEXingExplorerLoadTriggerName(trigger)
                                               image:nil
                                          identifier:nil
                                             handler:^(UIAction *selected) {
            FLEXingSaveDefaultExplorerLoadTrigger(trigger);
            [self.tableView reloadData];
        }];
        if (current == trigger) action.state = UIMenuElementStateOn;
        [actions addObject:action];
    }
    return actions;
}

- (void)copyPath:(NSString *)path {
    if (path.length == 0) return;
    UIPasteboard.generalPasteboard.string = path;
    [self showAlert:@"路径已复制" message:path];
}

- (void)systemAppsSwitchChanged:(UISwitch *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.isOn forKey:@"FLEXingPrefsShowSystemApps"];
}

- (void)adSkipFallbackSwitchChanged:(UISwitch *)sender {
    // 走共享 plist + Darwin 通知：目标 App 里的全局探索页下次读取即生效。
    FLEXingSaveAdSkipFallbackEnabled(sender.isOn);
}

- (void)placeholderHealSwitchChanged:(UISwitch *)sender {
    // 占位自愈：广告藏起来之后那块空白由尺寸层收掉（table 自适应行高 /
    // collection self-sizing / IGListKit 都覆盖）。默认开，可通过这里关闭。
    FLEXingSavePlaceholderHealEnabled(sender.isOn);
}

- (void)confirmClearLearnedPoints {
    NSUInteger count = FLEXingAdSkipLearnedPointCount();
    NSString *message = [NSString stringWithFormat:
        @"位置记忆 = 记忆抢跑 + 识别保底 + 成功自动校准：只有确认成功后才记录跳过按钮坐标，下次冷启动在广告刚出现时按记忆先点一次，识别通道仍全程兜底。\n\n当前记录了 %lu 个 App 的跳过按钮坐标。\n\n%@\n\n清除后旧坐标立即失效，下次冷启动重新走识别并自动记录新位置。若只是按钮位置小幅变动，其实不用清——每次识别成功都会自动校准。",
        (unsigned long)count, FLEXingAdSkipLearnedPointDiagnostics(nil)];
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"清除已学习的跳过位置", message, @"清除", @"取消", YES, ^{
        BOOL ok = FLEXingClearAllAdSkipLearnedPoints();
        [weakSelf.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:3 inSection:0]]
                                  withRowAnimation:UITableViewRowAnimationNone];
        FLEXingShowNotice(ok ? @"已清除" : @"清除失败",
                          ok ? @"已让全部旧坐标失效。请从后台彻底退出目标 App，重新冷启动后会自动重新识别并记录。"
                             : @"写入共享配置失败，请检查偏好设置目录权限后重试。");
    });
}

- (void)persistPreferences:(NSMutableDictionary *)preferences {
    NSString *path = FLEXingPreferencesPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    if ([preferences writeToFile:path atomically:YES]) {
        chmod(path.fileSystemRepresentation, 0666);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
                                             NULL, NULL, true);
    }
}

- (void)promptToAddApplication {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加应用"
                                                                   message:@"输入需要加载 FLEX 的应用 Bundle ID。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"com.example.app";
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.keyboardType = UIKeyboardTypeURL;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *bundleID = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (bundleID.length == 0) return;

        NSMutableDictionary *preferences = FLEXingLoadMutablePreferences()
            ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *applications = [preferences[@"Applications"] mutableCopy]
            ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *settings = [applications[bundleID] isKindOfClass:NSDictionary.class]
            ? [applications[bundleID] mutableCopy]
            : [NSMutableDictionary dictionary];
        settings[@"Enabled"] = @YES;
        settings[@"AutoShow"] = @YES;
        settings[@"PatchesEnabled"] = @YES;
        applications[bundleID] = settings;
        preferences[@"Applications"] = applications;
        [self persistPreferences:preferences];

        [self showAlert:@"已添加"
                 message:[NSString stringWithFormat:@"%@ 已加入应用列表。请从后台退出目标 App 再打开，FLEX 面板才会加载。", bundleID]];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmDisableAllApplications {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"关闭所有应用的 FLEX"
                         message:@"FLEX 面板将停止在所有应用中加载；各应用的补丁开关保持不变，已添加的规则仍按原开关生效。"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    [alert addAction:[UIAlertAction actionWithTitle:@"全部关闭" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSMutableDictionary *preferences = FLEXingLoadMutablePreferences()
            ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *applications = [preferences[@"Applications"] mutableCopy]
            ?: [NSMutableDictionary dictionary];
        for (NSString *bundleID in applications.allKeys) {
            id existing = applications[bundleID];
            NSMutableDictionary *settings = [existing isKindOfClass:NSDictionary.class]
                ? [existing mutableCopy] : [NSMutableDictionary dictionary];
            settings[@"Enabled"] = @NO;
            applications[bundleID] = settings;
        }
        preferences[@"Applications"] = applications;
        [self persistPreferences:preferences];
        [self showAlert:@"已全部关闭" message:@"所有应用的 FLEX 面板已关闭，补丁开关未改动。"];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    alert.popoverPresentationController.sourceView = self.view;
    alert.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 5; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"默认规则";
        case 1: return @"记忆";
        case 2: return @"应用列表";
        case 3: return @"数据与诊断";
        case 4: return @"关于";
        default: return nil;
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 5;   // 第 4 行：清除已学习的跳过位置；5：列表占位自愈
        case 1: return 1;
        case 2: return 3;
        case 3: return 5;   // 本地规则文件 / 偏好设置文件 / 规则检查 / 命中条件自检 / 注入诊断
        case 4: return 3;
        default: return 0;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"SettingsCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"SettingsCell"];
    }

    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.text = nil;
    cell.detailTextLabel.numberOfLines = 1;
    cell.detailTextLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    cell.textLabel.numberOfLines = 1;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Hook 引擎策略";
            cell.accessoryView = [self dropdownButtonWithTitle:FLEXingHookEngineShortName(FLEXingGetDefaultHookEngine())
                                                       actions:[self hookEngineActions]];
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"FLEX UI 加载时机";
            cell.accessoryView = [self dropdownButtonWithTitle:FLEXingExplorerLoadTriggerShortName(FLEXingGetDefaultExplorerLoadTrigger())
                                                       actions:[self loadTriggerActions]];
        } else if (indexPath.row == 2) {
            cell.textLabel.text = @"启动广告备用跳过";
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            if (!self.adSkipFallbackSwitch) {
                self.adSkipFallbackSwitch = [[UISwitch alloc] init];
                [self.adSkipFallbackSwitch addTarget:self
                                              action:@selector(adSkipFallbackSwitchChanged:)
                                    forControlEvents:UIControlEventValueChanged];
            }
            self.adSkipFallbackSwitch.on = FLEXingGetAdSkipFallbackEnabled();
            cell.accessoryView = self.adSkipFallbackSwitch;
        } else if (indexPath.row == 3) {
            cell.textLabel.text = @"清除已学习的跳过位置";
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 4) {
            cell.textLabel.text = @"列表占位自愈";
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            if (!self.placeholderHealSwitch) {
                self.placeholderHealSwitch = [[UISwitch alloc] init];
                [self.placeholderHealSwitch addTarget:self
                                               action:@selector(placeholderHealSwitchChanged:)
                                     forControlEvents:UIControlEventValueChanged];
            }
            self.placeholderHealSwitch.on = FLEXingGetPlaceholderHealEnabled();
            cell.accessoryView = self.placeholderHealSwitch;
        }
        return cell;
    }

    if (indexPath.section == 1) {
        cell.textLabel.text = @"广告类族记忆";
        cell.detailTextLabel.text = @"全局清扫 / 数据层确认的广告类自动记住，可查看与纠错";
        cell.textLabel.textColor = UIColor.systemBlueColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    if (indexPath.section == 2) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"显示系统应用";
            if (!self.systemAppsSwitch) {
                self.systemAppsSwitch = [[UISwitch alloc] init];
                [self.systemAppsSwitch addTarget:self
                                          action:@selector(systemAppsSwitchChanged:)
                                forControlEvents:UIControlEventValueChanged];
            }
            self.systemAppsSwitch.on = [NSUserDefaults.standardUserDefaults
                boolForKey:@"FLEXingPrefsShowSystemApps"];
            cell.accessoryView = self.systemAppsSwitch;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"添加应用";
            cell.detailTextLabel.text = @"输入 Bundle ID 手动添加";
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        } else {
            cell.textLabel.text = @"全部关闭";
            cell.detailTextLabel.text = @"关闭所有应用的 FLEX 面板，补丁开关保持不变";
            cell.textLabel.textColor = UIColor.systemRedColor;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        }
        return cell;
    }

    if (indexPath.section == 3) {
        switch (indexPath.row) {
            case 0:
                cell.textLabel.text = @"本地规则文件";
                cell.detailTextLabel.text = [FLEXingRuleStore localRulesPath];
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 1:
                cell.textLabel.text = @"偏好设置文件";
                cell.detailTextLabel.text = FLEXingPreferencesPath();
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 2:
                cell.textLabel.text = @"规则检查";
                cell.detailTextLabel.text = @"看每条规则的注入状态 + 命中效果 · 有效/已命中/空白/无效";
                cell.textLabel.textColor = UIColor.systemBlueColor;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 3:
                cell.textLabel.text = @"命中条件自检";
                cell.detailTextLabel.text = @"验证多条件读写的兼容性与比较方式 · 不需要注入";
                cell.textLabel.textColor = UIColor.systemBlueColor;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 4:
                cell.textLabel.text = @"注入诊断";
                cell.detailTextLabel.text = @"查看 tweak 是否进入目标 App、在哪一步退出";
                cell.textLabel.textColor = UIColor.systemBlueColor;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            default:
                break;
        }
        return cell;
    }

    if (indexPath.row == 0) {
        NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"未知";
        cell.textLabel.text = @"版本";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"FLEXing Manager %@ · FlexPatch", version];
    } else if (indexPath.row == 1) {
        cell.textLabel.text = @"GitHub 仓库";
        cell.detailTextLabel.text = FLEXingGitHubRepository;
        cell.textLabel.textColor = UIColor.systemBlueColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else {
        cell.textLabel.text = @"使用说明";
        cell.detailTextLabel.text = @"完整功能说明、操作步骤与常见问题";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0) {
        if (indexPath.row == 2) {
            [self showRowInfoWithTitle:@"启动广告备用跳过"
                               message:@"默认关闭。开启后，冷启动 10 秒内跳过文字 / 控件一出现就即时拦截，并有每 0.3 秒一次的兜底扫描；确认跳过后会记住按钮坐标，下次启动在广告刚出现时按记忆抢跑点击一次，识别通道仍全程兜底，成功后自动校准。\n\n该功能不落盘为常驻规则，单独开启也能工作。"];
        } else if (indexPath.row == 3) {
            [self confirmClearLearnedPoints];
        } else if (indexPath.row == 4) {
            [self showRowInfoWithTitle:@"列表占位自愈"
                               message:@"默认开启。广告被隐藏后剩下的空白行，会自动按「整行确实什么都看不到」识别并在尺寸层收掉（表格自适应行高 / 列表 self-sizing / IGListKit 都适用），内容一出现即自动还原。\n\n关闭后只隐藏广告本身，不再回收它占用的空白。"];
        }
        return;
    }

    if (indexPath.section == 1) {
        [self.navigationController pushViewController:[[FLEXingAdMemoryCenterViewController alloc] init]
                                             animated:YES];
        return;
    }

    if (indexPath.section == 2) {
        if (indexPath.row == 1) [self promptToAddApplication];
        else if (indexPath.row == 2) [self confirmDisableAllApplications];
        return;
    }

    if (indexPath.section == 3) {
        if (indexPath.row == 0) [self copyPath:[FLEXingRuleStore localRulesPath]];
        else if (indexPath.row == 1) [self copyPath:FLEXingPreferencesPath()];
        else if (indexPath.row == 2) {
            [self.navigationController pushViewController:
                [[FLEXingRuleAuditViewController alloc] initWithBundleIdentifier:nil]
                                             animated:YES];
        }
        else if (indexPath.row == 3) {
            [self.navigationController pushViewController:[[FLEXingConditionSelfTestViewController alloc] init]
                                                 animated:YES];
        }
        else if (indexPath.row == 4) {
            [self.navigationController pushViewController:[[FLEXingInjectionDiagnosticsViewController alloc] init]
                                                 animated:YES];
        }
        return;
    }

    if (indexPath.section == 4) {
        if (indexPath.row == 1) [self openGitHubRepository];
        else if (indexPath.row == 2) {
            [self.navigationController pushViewController:[[FLEXingUsageViewController alloc] init]
                                                 animated:YES];
        }
    }
}

#pragma mark - GitHub

- (void)openURLString:(NSString *)urlString {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
}

- (void)openGitHubRepository {
    [self openURLString:[NSString stringWithFormat:@"https://github.com/%@", FLEXingGitHubRepository]];
}

@end
