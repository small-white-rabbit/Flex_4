//
//  FLEXingSettingsViewController.m
//  FLEXingManager
//

#import "FLEXingSettingsViewController.h"
#import "FLEXingUsageViewController.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import <UIKit/UIKit.h>
#import "../Patches/FLEXingRuleStore.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/stat.h>

static NSString * const FLEXingGitHubRepository = @"small-white-rabbit/Flex_4";

#pragma mark - 注入诊断页
// roothide 的 App 级「tweak 注入」开关可以单独关闭某个 App 的注入：此时注入器
// 根本不加载 tweak（不崩溃、不报错、没有任何日志），改插件侧配置无效。
// 这里直接读 %ctor 写下的 append-only 启动追踪日志，用来区分
// 「tweak 根本没进进程」和「进来了但在某一步 return」。

@interface FLEXingInjectionDiagnosticsViewController : UIViewController
@end

@implementation FLEXingInjectionDiagnosticsViewController {
    UITextView *_textView;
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
               @"如果目标 App 刚刚冷启动过却仍没有记录，说明 tweak 根本没进入该进程。\n"
               @"最常见原因：roothide 里对该 App 关闭了 tweak 注入（勾选了禁用 / 排除），"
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
    hint.text = @"先「清空」→ 从后台彻底退出目标 App → 重新打开 → 回本页刷新。若目标 App 没有任何记录，表示 tweak 根本没进进程：先检查 roothide 是否对该 App 关闭了 tweak 注入（与 FLEX 逻辑无关）。";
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
    NSString *raw = FLEXingLaunchTraceContents();
    NSMutableString *text = [NSMutableString string];
    [text appendString:@"=== 判定方法 ===\n"];
    [text appendString:@"ctor.reached  = tweak 已被注入器加载进进程（这是最关键的一条）\n"];
    [text appendString:@"skip.*        = %ctor 主动退出，后面写明原因\n"];
    [text appendString:@"ctor.done     = 走完 %ctor，initialized=YES 才算 FLEX 可用\n"];
    [text appendString:@"\n=== 按 App 汇总 ===\n"];
    [text appendString:[FLEXingInjectionDiagnosticsViewController summaryForRawTrace:raw]];
    [text appendString:@"\n=== 原始日志 ===\n"];
    [text appendString:raw.length ? raw : @"（日志文件为空或不可读）\n"];
    [text appendFormat:@"\n=== 日志位置 ===\n%@\n", FLEXingLaunchTracePath()];
    [text appendString:@"/tmp/com.github.devnoname120.flexing.launchtrace.log\n"];
    _textView.text = text;
}

- (void)copyTrace {
    UIPasteboard.generalPasteboard.string = _textView.text ?: @"";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已复制"
                                                                  message:@"诊断内容已复制到剪贴板，可直接粘贴发出来排查。"
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)clearTrace {
    FLEXingClearLaunchTrace();
    [self reloadTrace];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已清空"
                                                                  message:@"现在请从后台彻底退出目标 App，重新打开后回到本页刷新。"
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - 路径诊断页
// 没有 Xcode/Console 时的替代方案：
//   · 本页展示 manager 自己的路径解析结果；
//   · 并读取各目标 App 容器里注入侧写下的 diag.txt，还原「FLEX 菜单保存到了哪」。
// 页面提供「复制全文」，方便直接贴出来排查。

@interface FLEXingDiagnosticsViewController : UIViewController
@end

@implementation FLEXingDiagnosticsViewController {
    UITextView *_textView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"路径诊断";
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                      target:self action:@selector(reloadReport)],
        [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"trash"]
                                        style:UIBarButtonItemStylePlain
                                       target:self action:@selector(promptClearDiagnostics)],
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

- (NSString *)buildReport {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];

    [lines addObject:@"########## 本 App（FLEXingManager） ##########"];
    [lines addObject:[FLEXingRuleStore diagnosticReport]];

    // 写测试：确认 manager 到底能把共享文件写在哪条路径。
    [lines addObject:@""];
    [lines addObject:@"########## 共享路径写测试 ##########"];
    [lines addObject:[FLEXingRuleStore writeTestReport]];

    // 容器里的规则文件逐个读取 + 解析：区分「读不到」和「解析不出」。
    [lines addObject:@""];
    NSArray<NSDictionary<NSString *, id> *> *probes = [FLEXingRuleStore probeContainerRuleFiles];
    [lines addObject:[NSString stringWithFormat:@"########## 容器规则文件自检（%lu 份） ##########",
                      (unsigned long)probes.count]];
    if (probes.count == 0) {
        [lines addObject:@"没有找到任何容器规则文件。"];
    } else {
        for (NSDictionary *probe in probes) {
            [lines addObject:@""];
            [lines addObject:[NSString stringWithFormat:@"--- %@ ---", probe[@"path"]]];
            [lines addObject:[NSString stringWithFormat:@"大小：%@ bytes", probe[@"bytes"] ?: @"?"]];
            if (probe[@"stat"]) {
                [lines addObject:[NSString stringWithFormat:@"属性：%@", probe[@"stat"]]];
            }
            if (probe[@"error"]) {
                [lines addObject:[NSString stringWithFormat:@"错误：%@", probe[@"error"]]];
            }
            if (probe[@"total"]) {
                [lines addObject:[NSString stringWithFormat:@"JSON 条数：%@ · 成功解析：%@",
                                  probe[@"total"], probe[@"parsed"] ?: @"0"]];
            }
            if (probe[@"snippet"]) {
                [lines addObject:@"文件开头："];
                [lines addObject:probe[@"snippet"]];
            }
        }
    }

    // 实际执行一次导入，显示导入结果（会顺带修正内存状态）。
    [lines addObject:@""];
    NSDictionary<NSString *, id> *importReport = [FLEXingRuleStore importRulesFromApplicationContainersDetailed];
    [lines addObject:@"########## 导入执行结果 ##########"];
    [lines addObject:[NSString stringWithFormat:@"检查容器：%@ 个", importReport[@"containers"] ?: @"0"]];
    [lines addObject:[NSString stringWithFormat:@"找到规则文件：%@ 份", importReport[@"files"] ?: @"0"]];
    [lines addObject:[NSString stringWithFormat:@"导入规则：%@ 条", importReport[@"imported"] ?: @"0"]];
    [lines addObject:[NSString stringWithFormat:@"写入共享文件：%@", importReport[@"persisted"] ?: @"未写（无新增）"]];
    NSArray<NSString *> *readFailures = importReport[@"readFailures"];
    if ([readFailures isKindOfClass:NSArray.class] && readFailures.count > 0) {
        [lines addObject:@""];
        [lines addObject:[NSString stringWithFormat:@"读取失败：%@ 份（升级 tweak 后在目标 App 里再保存一次规则即可修复）",
                          @(readFailures.count)]];
        for (NSString *failure in readFailures) {
            [lines addObject:failure];
        }
    }
    [lines addObject:[NSString stringWithFormat:@"导入后内存规则数：%lu 条",
                      (unsigned long)[[FLEXingRuleStore sharedStore] allLocalRules].count]];

    NSArray<NSDictionary<NSString *, id> *> *containerDiagnostics =
        [FLEXingRuleStore collectContainerDiagnostics];

    [lines addObject:@""];
    [lines addObject:[NSString stringWithFormat:@"########## 目标 App 容器诊断（找到 %lu 份） ##########",
                      (unsigned long)containerDiagnostics.count]];

    if (containerDiagnostics.count == 0) {
        [lines addObject:@"未找到 com.roothide.flexpatch.diag.txt。"];
        [lines addObject:@"说明：这份文件由注入侧在保存规则时写入；若上面的自检已找到规则文件，"];
        [lines addObject:@"则目标 App 内的 FLEXing tweak 可能还是旧版本（需重新安装 deb 并重启 App）。"];
    } else {
        for (NSDictionary *item in containerDiagnostics) {
            [lines addObject:@""];
            [lines addObject:[NSString stringWithFormat:@"--- %@ ---", item[@"path"]]];
            [lines addObject:[NSString stringWithFormat:@"修改时间：%@", item[@"modified"]]];
            [lines addObject:item[@"content"] ?: @""];
        }
    }

    return [lines componentsJoinedByString:@"\n"];
}

- (void)reloadReport {
    _textView.text = [self buildReport];
}

- (void)promptClearDiagnostics {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"清理诊断文件"
                         message:@"诊断文件会持续追加。可以只清理，也可以清理后重建一份当前路径报告。"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    [sheet addAction:[UIAlertAction actionWithTitle:@"清理全部诊断文件"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        NSUInteger removed = [FLEXingRuleStore clearAllDiagnosticFiles];
        [self reloadReport];
        [self showClearResult:[NSString stringWithFormat:@"已删除 %lu 份诊断文件。", (unsigned long)removed]];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"清理并重建当前报告"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [FLEXingRuleStore rebuildDiagnosticFile];
        [self reloadReport];
        [self showClearResult:@"已清理旧文件，并生成一份新的路径报告。"];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.count > 1
        ? self.navigationItem.rightBarButtonItems[1]
        : self.navigationItem.rightBarButtonItem;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showClearResult:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"完成"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)shareReport {
    UIActivityViewController *activity =
        [[UIActivityViewController alloc] initWithActivityItems:@[_textView.text ?: @""]
                                         applicationActivities:nil];
    activity.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.firstObject;
    [self presentViewController:activity animated:YES completion:nil];
}

@end

#pragma mark - 自定义域名拦截页

// 与注入侧共用 FLEXingAppConfig 的 plist 字段；这里只管理用户显式填写的名单，
// 不碰规则 schema，也不会被任何探测自动写入。
@interface FLEXingCustomDomainViewController : UITableViewController
@property (nonatomic, strong) UISwitch *enableSwitch;
@end

@implementation FLEXingCustomDomainViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) self.title = @"自定义域名拦截";
    return self;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

- (void)enableSwitchChanged:(UISwitch *)sender {
    FLEXingSaveCustomDomainBlockEnabled(sender.isOn);
    [self.tableView reloadData];
}

- (void)addHost {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加域名"
        message:@"只接受纯域名，如 ulogs.umeng.com。名单对所有已注入 App 生效。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"ulogs.umeng.com";
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.keyboardType = UIKeyboardTypeURL;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *host = FLEXingNormalizeBlockedHost(alert.textFields.firstObject.text ?: @"");
        if (!host) {
            UIAlertController *bad = [UIAlertController alertControllerWithTitle:@"格式不对"
                message:@"请输入形如 example.com 的纯域名，不要带 http:// 或路径。"
                preferredStyle:UIAlertControllerStyleAlert];
            [bad addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:bad animated:YES completion:nil];
            return;
        }
        NSMutableArray *hosts = [FLEXingCustomBlockedHosts() mutableCopy];
        if (![hosts containsObject:host]) [hosts addObject:host];
        FLEXingSaveCustomBlockedHosts(hosts);
        [self.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                             target:self action:@selector(addHost)];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"默认关闭。开启后，名单里的域名会在已注入 App 的 NSURLSession / NSURLConnection / UIWebView 请求层被拦截；WKWebView 子资源走独立网络进程，覆盖不到，需要 DNS 层拦截。";
    }
    return @"名单需手动添加，不会自动收集；只拦 NSURLSession / NSURLConnection / UIWebView 请求，WKWebView 子资源覆盖不到。";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    NSUInteger count = FLEXingCustomBlockedHosts().count;
    return count > 0 ? count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"CustomDomainCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"CustomDomainCell"];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    if (indexPath.section == 0) {
        cell.textLabel.text = @"启用自定义域名拦截";
        cell.detailTextLabel.text = @"需显式打开；名单为空时不注册拦截";
        if (!self.enableSwitch) {
            self.enableSwitch = [[UISwitch alloc] init];
            [self.enableSwitch addTarget:self
                                  action:@selector(enableSwitchChanged:)
                        forControlEvents:UIControlEventValueChanged];
        }
        self.enableSwitch.on = FLEXingIsCustomDomainBlockEnabled();
        cell.accessoryView = self.enableSwitch;
        return cell;
    }

    NSArray<NSString *> *hosts = FLEXingCustomBlockedHosts();
    if (hosts.count == 0) {
        cell.textLabel.text = @"名单为空，点右上角 ＋ 添加";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        return cell;
    }
    cell.textLabel.text = hosts[indexPath.row];
    cell.textLabel.textColor = UIColor.labelColor;
    return cell;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 1 && FLEXingCustomBlockedHosts().count > 0;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete) return;
    NSMutableArray *hosts = [FLEXingCustomBlockedHosts() mutableCopy];
    if (indexPath.row >= hosts.count) return;
    [hosts removeObjectAtIndex:indexPath.row];
    FLEXingSaveCustomBlockedHosts(hosts);
    [self.tableView reloadData];
}

@end

#pragma mark - 设置页

@interface FLEXingSettingsViewController ()
@property (nonatomic, strong) UISwitch *systemAppsSwitch;
@property (nonatomic, strong) UISwitch *adSkipFallbackSwitch;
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
    // 与测试台同一套同步路径：先导入目标 App 沙盒里的规则，再回读磁盘。
    if ([FLEXingRuleStore importRulesFromApplicationContainers] == 0) {
        [[FLEXingRuleStore sharedStore] reloadFromDisk];
    }
    [self.tableView reloadData];
}

#pragma mark - Helpers

- (void)showAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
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

- (void)importFromApplications {
    NSDictionary *report = [FLEXingRuleStore importRulesFromApplicationContainersDetailed];
    NSUInteger containers = [report[@"containers"] unsignedIntegerValue];
    NSUInteger files = [report[@"files"] unsignedIntegerValue];
    NSUInteger imported = [report[@"imported"] unsignedIntegerValue];

    NSString *message = [NSString stringWithFormat:@"检查 %lu 个应用容器，找到 %lu 份规则文件，导入 %lu 条。",
                         (unsigned long)containers, (unsigned long)files, (unsigned long)imported];
    NSArray<NSString *> *readFailures = report[@"readFailures"];
    if ([readFailures isKindOfClass:NSArray.class] && readFailures.count > 0) {
        message = [message stringByAppendingFormat:@"\n\n%@ 份规则文件读取失败（权限）：\n%@",
                   @(readFailures.count), [readFailures componentsJoinedByString:@"\n"]];
        message = [message stringByAppendingString:@"\n\n请升级目标 App 内的 tweak 并在其中重新保存一次规则，再回到这里导入。"];
    } else if (imported == 0) {
        message = [message stringByAppendingString:@"\n\n若为 0：请先在目标 App 内的 FLEX 菜单里新建一条规则，再回到这里重试。"];
    }
    [self showAlert:@"导入结果" message:message];
    [self.tableView reloadData];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"默认规则";
        case 1: return @"应用列表";
        case 2: return @"数据与诊断";
        case 3: return @"关于";
        default: return nil;
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 4;
        case 1: return 3;
        case 2: return 6;
        case 3: return 3;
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
            cell.detailTextLabel.text = @"默认关：识别即隐藏（更快）；开：先试跳过控件再隐藏（慢一层）";
            cell.detailTextLabel.numberOfLines = 2;
            if (!self.adSkipFallbackSwitch) {
                self.adSkipFallbackSwitch = [[UISwitch alloc] init];
                [self.adSkipFallbackSwitch addTarget:self
                                              action:@selector(adSkipFallbackSwitchChanged:)
                                    forControlEvents:UIControlEventValueChanged];
            }
            self.adSkipFallbackSwitch.on = FLEXingGetAdSkipFallbackEnabled();
            cell.accessoryView = self.adSkipFallbackSwitch;
        } else {
            cell.textLabel.text = @"自定义域名拦截";
            NSUInteger count = FLEXingCustomBlockedHosts().count;
            cell.detailTextLabel.text = count > 0
                ? [NSString stringWithFormat:@"%lu 个域名 · %@",
                    (unsigned long)count,
                    FLEXingIsCustomDomainBlockEnabled() ? @"已启用" : @"未启用"]
                : @"手动添加域名";
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        }
        return cell;
    }

    if (indexPath.section == 1) {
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

    if (indexPath.section == 2) {
        switch (indexPath.row) {
            case 0: {
                NSUInteger localCount = [[FLEXingRuleStore sharedStore] allLocalRules].count;
                NSUInteger subscribedCount = [[FLEXingRuleStore sharedStore] allSubscribedRules].count;
                cell.textLabel.text = @"规则数量";
                cell.detailTextLabel.text = [NSString stringWithFormat:@"本地 %lu 条 · 订阅 %lu 条",
                                             (unsigned long)localCount, (unsigned long)subscribedCount];
                break;
            }
            case 1:
                cell.textLabel.text = @"从目标 App 导入";
                cell.detailTextLabel.text = @"扫描目标 App 沙盒，同步其新建规则";
                cell.textLabel.textColor = UIColor.systemBlueColor;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 2:
                cell.textLabel.text = @"路径诊断";
                cell.detailTextLabel.text = @"查看规则实际落盘位置";
                cell.textLabel.textColor = UIColor.systemBlueColor;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 3:
                cell.textLabel.text = @"本地规则文件";
                cell.detailTextLabel.text = [FLEXingRuleStore localRulesPath];
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 4:
                cell.textLabel.text = @"偏好设置文件";
                cell.detailTextLabel.text = FLEXingPreferencesPath();
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 5:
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
        if (indexPath.row == 3) {
            [self.navigationController pushViewController:
                [[FLEXingCustomDomainViewController alloc] init] animated:YES];
        }
        return;
    }

    if (indexPath.section == 1) {
        if (indexPath.row == 1) [self promptToAddApplication];
        else if (indexPath.row == 2) [self confirmDisableAllApplications];
        return;
    }

    if (indexPath.section == 2) {
        if (indexPath.row == 1) [self importFromApplications];
        else if (indexPath.row == 2) {
            [self.navigationController pushViewController:[[FLEXingDiagnosticsViewController alloc] init]
                                                 animated:YES];
        }
        else if (indexPath.row == 3) [self copyPath:[FLEXingRuleStore localRulesPath]];
        else if (indexPath.row == 4) [self copyPath:FLEXingPreferencesPath()];
        else if (indexPath.row == 5) {
            [self.navigationController pushViewController:[[FLEXingInjectionDiagnosticsViewController alloc] init]
                                                 animated:YES];
        }
        return;
    }

    if (indexPath.section == 3) {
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
