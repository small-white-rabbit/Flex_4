//
//  Tweak.m
//  FLEXing
//
//  Created by Tanner Bennett on 2016-07-11
//  Copyright © 2016 Tanner Bennett. All rights reserved.
//

#import "Interfaces.h"
#import <UIKit/UIKit.h>
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingAppConfig.h"
#import "Shared/FLEXingUIStyle.h"
#import "Shared/FLEXingNoticePanel.h"
#import "Shared/FLEXingProcessIdentity.h"
#import "Patches/FLEXingRuleInstaller.h"
#import "Patches/FLEXingRuleBridge.h"
#import "Patches/FLEXingRuleStore.h"
#import "Patches/FLEXingLaunchGuard.h"
#import "Patches/FLEXingLazyLoadController.h"
#import "Patches/FLEXingViewEngine.h"
#import <rootless.h>
#import <HBLog.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>

#if TARGET_OS_SIMULATOR
#import <UIKit/UIFunctions.h>
#define realPath(path) [UISystemRootDirectory() stringByAppendingPathComponent:path]
#else
#define realPath(path) path
#endif

BOOL initialized = NO;
id manager = nil;
SEL show = nil;
BOOL didAutoShowExplorer = NO;
NSString *currentBundleIdentifier = nil;
BOOL currentBundleAllowsFLEX = NO;
BOOL currentBundleShouldAutoShow = NO;

static NSHashTable *windowsWithGestures = nil;
static BOOL flexingPanelEntryRegistered = NO;
// 只有目标 App 的新模块启动完成后才在 UIView 热路径上做 L2/L3 规则匹配，
// 避免对未启用 FLEX 的进程产生任何额外开销。
static BOOL flexpatchRulesActive = NO;

/// 规则在本进程「真的会生效」吗？三条件缺一不可：允许装补丁、没进安全模式、
/// 库里确实有启用中的规则。
/// 之前这条判断在各处被简化成「走到这里就 = YES」（bootstrap 里直接赋值 YES），
/// 于是零规则 / 安全模式的进程也把 UIView didMoveToSuperview 的钩子点亮，
/// 每秒还在视图树上做全量补扫 —— 与「开关关着还在跑」是同一类越界。
static BOOL FLEXingRulesShouldBeActiveForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return NO;
    if (!FLEXingIsBundleAdmittedForPatches(bundleID)) return NO;
    if ([[FLEXingLaunchGuard sharedGuard] shouldSkipAllRulesForBundle:bundleID]) return NO;
    return [[FLEXingRuleStore sharedStore] hasEnabledRulesForBundle:bundleID];
}

// 递归遍历已存在的视图树，补上 didMoveToSuperview hook 覆盖不到的早期视图。
static void FLEXingApplyDeferredRulesToViewTree(UIView *view) {
    if (!flexpatchRulesActive || !view) return;
    [[FLEXingViewEngine sharedEngine] applyDeferredRulesToView:view];
    for (UIView *subview in view.subviews) {
        FLEXingApplyDeferredRulesToViewTree(subview);
    }
}

/// 供 installer 在热重载 / 卸载后调用（声明见 FLEXingRuleInstaller.h，weak）。
/// 规则是运行中加进来的时候，注入入口早已跑完，标志还停在「没有规则」的 NO，
/// 必须由这里翻回来，否则新加的 L2/L3 规则要等下次冷启动才生效。
static void FLEXingInstallRuleViewHooksOnce(void);

void FLEXingSetPatchRulesActive(BOOL active) {
    flexpatchRulesActive = active;
    if (!active) return;
    // 1.7.31：运行中才授权的进程（%ctor 走的是 skip.disabled / 仅备用跳过分支）在构造期
    // 没装 UIView 钩子；这里补装，否则 L2/L3 热路径永远不触发（幂等，只装一次）。
    FLEXingInstallRuleViewHooksOnce();
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            FLEXingApplyDeferredRulesToViewTree(window);
        }
    });
}

static id (*FLXGetManager)();
static SEL (*FLXRevealSEL)();
// 1.7.31：不再是文件级 static —— FLEXingLazyLoadController 运行中延迟载入 FLEX 时要填它，
// 否则延迟路径下 FLEX 窗口识别不到自己（安全窗口标记 / 手势排除都失效）。
// 1.7.34（多 App 主线程 SIGBUS 修复）：非 static 让它能跨编译单元 extern，但也会被导出进动态
// 符号表。%ctor 的 flexAlreadyLoaded 分支与 LazyLoad 的 alreadyLoaded 分支都用
// dlsym(RTLD_DEFAULT, "FLXWindowClass")（handle==NULL 时等价），会在全局符号表先命中本 dylib
// 的这个「变量」（数据对象），把变量地址当函数指针，调用即跳到数据页 → KERN_PROTECTION_FAILURE。
// 加 visibility("hidden")：保留同 dylib 内跨编译单元链接，但不导出，dlsym 只会命中 libFLEX 真函数。
Class (*FLXWindowClass)(void) __attribute__((visibility("hidden"))) = NULL;

typedef void (^FLEXingGlobalsRowAction)(__kindof UITableViewController *host);

inline BOOL isFLEXingManagerProcess() {
    return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.github.devnoname120.flexing.manager"];
}

// FLEX4BetaAppInjectionPathFixMarker
// FLEX4BetaAutoFlexOptionAMarker
// AutoFLEX-style runtime guard: allow the framework filter to reach UIKit apps,
// then stop immediately unless the process looks like a foreground app bundle.
//
// 1.7.31：三个判定函数的实现统一收口到 Shared/FLEXingProcessIdentity.h（F3-2）——
// 以前这里与 FLEXingNetworkAdBlocker 各有一份「扩展 / 服务进程」判据，一份多认
// /Extensions/、一份多认 bundle id 黑名单。函数名保留：构建期
// flex4-autoflex-option-a.py 按调用点做锚点匹配。
static BOOL FLEX4BetaPathIsAppExtension(NSString *path) {
    return FLEXingProcessPathIsAppExtension(path);
}

static BOOL FLEX4BetaPathLooksLikeAppBundle(NSString *path) {
    return FLEXingProcessPathLooksLikeAppBundle(path);
}

static BOOL FLEX4BetaBundleIdentifierLooksUnsafe(NSString *bundleIdentifier) {
    return FLEXingProcessBundleIdentifierLooksUnsafe(bundleIdentifier);
}

// 分享扩展 / 分享面板宿主 / XPC 服务 / 远程视图宿主 / FLEXingManager 自身：只用
// Foundation 的路径与 bundle id，不读共享偏好、不碰 jbroot。命中后 %ctor 立刻 return
// —— 这类进程是系统自己的 UI 服务，注入侧任何动作（加载 FLEX、装钩子、写共享
// plist、落 trace）都可能让它崩，用户看到的现象就是「分享面板点『更多』闪退」。
// 它必须是 %ctor 的第一行（F1-3），早于任何 Force Open 日志 / trace / 偏好读取。
static BOOL FLEX4BetaIsShareServiceProcess(void) {
    return FLEXingProcessIsServiceOrExtension();
}

inline bool isLikelyUIProcess() {
    NSString *executablePath = NSProcessInfo.processInfo.arguments.firstObject ?: @"";
    NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
    NSString *executableName = NSProcessInfo.processInfo.processName ?: @"";
    NSString *bundleIdentifier = NSBundle.mainBundle.bundleIdentifier ?: @"";
    HBLogInfo(@"FLEXing: executablePath: %@ bundlePath: %@ bundleIdentifier: %@ processName: %@", executablePath, bundlePath, bundleIdentifier, executableName);

    if ([bundleIdentifier isEqualToString:@"com.apple.springboard"] || [executablePath hasSuffix:@"CoreServices/SpringBoard.app/SpringBoard"]) {
        return YES;
    }

    if (FLEX4BetaBundleIdentifierLooksUnsafe(bundleIdentifier)) {
        return NO;
    }

    if (FLEX4BetaPathIsAppExtension(executablePath) || FLEX4BetaPathIsAppExtension(bundlePath)) {
        return NO;
    }

#if TARGET_OS_SIMULATOR
    if ([executablePath containsString:@"/data/Containers/Bundle/Application"] || [bundlePath containsString:@"/data/Containers/Bundle/Application"]) {
        return YES;
    }
#endif

    if (FLEX4BetaPathLooksLikeAppBundle(executablePath) || FLEX4BetaPathLooksLikeAppBundle(bundlePath)) {
        return YES;
    }

    // Last safe fallback for unusual app launchers: require a bundle id and UIApplication runtime.
    // This helps app-like processes whose paths are normalized differently, but keeps daemons out.
    Class applicationClass = NSClassFromString(@"UIApplication");
    if (applicationClass && bundleIdentifier.length > 0 && ![bundleIdentifier hasPrefix:@"com.apple."]) {
        return YES;
    }

    return NO;
}

inline bool isSnapchatApp() {
    return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.toyopagroup.picaboo"];
}

inline BOOL flexAlreadyLoaded() {
    return NSClassFromString(@"FLEXExplorerToolbar") != nil || NSClassFromString(@"FLEXExplorerViewController") != nil;
}

inline BOOL isSpringBoardProcess() {
    // SpringBoard used to bypass the per-app allowlist so the status-bar entry
    // point always worked. With the allowlist in place it obeys the same rule as
    // every other process: FLEX loads only when SpringBoard is selected in
    // Settings -> FLEX 4 Beta. 保留函数名：构建期 flex4-autoflex-option-a.py
    // 的 %ctor 补丁按这些调用点做锚点匹配。
    return NO;
}

inline void enableNetworkMonitoringIfPossible() {
    if (!manager || !FLEXingNetworkMonitoringEnabled()) {
        return;
    }

    // FLEX exposes this as the setter for the `networkDebuggingEnabled` property
    // (from FLEXManager+Networking), but keep a fallback for older/variant builds.
    SEL selectors[] = {
        @selector(setNetworkDebuggingEnabled:),
        NSSelectorFromString(@"enableNetworkDebugging")
    };

    for (NSUInteger i = 0; i < sizeof(selectors) / sizeof(SEL); i++) {
        SEL selector = selectors[i];
        if ([manager respondsToSelector:selector]) {
            if (selector == @selector(setNetworkDebuggingEnabled:)) {
                ((void (*)(id, SEL, BOOL))[manager methodForSelector:selector])(manager, selector, YES);
            } else {
                ((void (*)(id, SEL))[manager methodForSelector:selector])(manager, selector);
            }
            HBLogInfo(@"FLEXing: Enabled network monitoring via %@", NSStringFromSelector(selector));
            break;
        }
    }
}

static NSString *FLEXingDisplayNameForCurrentProcess(void) {
    NSString *displayName = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (displayName.length == 0) {
        displayName = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"];
    }
    if (displayName.length == 0) {
        displayName = currentBundleIdentifier ?: @"Current App";
    }
    return displayName;
}

static NSString *FLEXingCurrentBundleIdentifier(void) {
    return currentBundleIdentifier.length ? currentBundleIdentifier : (NSBundle.mainBundle.bundleIdentifier ?: @"");
}

static id FLEX4BetaPerformNoArg(id target, NSString *selectorName) {
    SEL selector = NSSelectorFromString(selectorName);
    if (!target || ![target respondsToSelector:selector]) {
        return nil;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    return [target performSelector:selector];
#pragma clang diagnostic pop
}

@interface FLEX4BetaForceOpenAppsViewController : UITableViewController <UISearchBarDelegate>
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) NSArray<NSDictionary *> *allApps;
@property (nonatomic, strong) NSArray<NSDictionary *> *filteredApps;
@property (nonatomic, copy) NSString *query;
@end

@implementation FLEX4BetaForceOpenAppsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = @"Force Open Apps";
        self.query = @"";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.searchBar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 56.0)];
    self.searchBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.searchBar.delegate = self;
    self.searchBar.placeholder = @"Search apps or bundle IDs";
    self.tableView.tableHeaderView = self.searchBar;

    self.allApps = [self loadInstalledApps];
    [self applyFilter];
}

- (NSArray<NSDictionary *> *)loadInstalledApps {
    NSMutableArray<NSDictionary *> *apps = [NSMutableArray array];
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    id workspace = FLEX4BetaPerformNoArg(workspaceClass, @"defaultWorkspace");
    NSArray *applications = FLEX4BetaPerformNoArg(workspace, @"allApplications");

    for (id application in applications) {
        NSString *bundleIdentifier = FLEX4BetaPerformNoArg(application, @"applicationIdentifier");
        if (![bundleIdentifier isKindOfClass:NSString.class] || bundleIdentifier.length == 0) {
            bundleIdentifier = FLEX4BetaPerformNoArg(application, @"bundleIdentifier");
        }
        if (![bundleIdentifier isKindOfClass:NSString.class] || bundleIdentifier.length == 0) {
            continue;
        }

        NSString *name = FLEX4BetaPerformNoArg(application, @"localizedName");
        if (![name isKindOfClass:NSString.class] || name.length == 0) {
            name = FLEX4BetaPerformNoArg(application, @"itemName");
        }
        if (![name isKindOfClass:NSString.class] || name.length == 0) {
            name = bundleIdentifier;
        }

        NSURL *bundleURL = FLEX4BetaPerformNoArg(application, @"bundleURL");
        NSString *bundlePath = [bundleURL respondsToSelector:@selector(path)] ? bundleURL.path : @"";
        if ([bundlePath containsString:@".appex"] || [bundlePath containsString:@"/PlugIns/"]) {
            continue;
        }

        [apps addObject:@{
            @"name": name,
            @"bundle": bundleIdentifier,
            @"path": bundlePath ?: @""
        }];
    }

    if (apps.count == 0 && FLEXingCurrentBundleIdentifier().length > 0) {
        [apps addObject:@{
            @"name": FLEXingDisplayNameForCurrentProcess(),
            @"bundle": FLEXingCurrentBundleIdentifier(),
            @"path": NSBundle.mainBundle.bundlePath ?: @""
        }];
    }

    NSSortDescriptor *sort = [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES selector:@selector(localizedCaseInsensitiveCompare:)];
    return [apps sortedArrayUsingDescriptors:@[sort]];
}

- (void)applyFilter {
    NSString *trimmed = [self.query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        self.filteredApps = self.allApps;
    } else {
        NSString *lower = trimmed.lowercaseString;
        NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
        for (NSDictionary *app in self.allApps) {
            NSString *name = [app[@"name"] isKindOfClass:NSString.class] ? app[@"name"] : @"";
            NSString *bundle = [app[@"bundle"] isKindOfClass:NSString.class] ? app[@"bundle"] : @"";
            NSString *haystack = [NSString stringWithFormat:@"%@ %@", name, bundle].lowercaseString;
            if ([haystack containsString:lower]) {
                [matches addObject:app];
            }
        }
        self.filteredApps = matches;
    }
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.filteredApps.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSArray *forceOpen = FLEX4BetaForceOpenBundleIdentifiers();
    return [NSString stringWithFormat:@"Apps - %lu force open", (unsigned long)forceOpen.count];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"Checked apps will open FLEX automatically when that app launches. This is for apps where gestures are blocked or unreliable.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"FLEX4BetaForceOpenAppCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"FLEX4BetaForceOpenAppCell"];
    }

    NSDictionary *app = self.filteredApps[(NSUInteger)indexPath.row];
    NSString *name = [app[@"name"] isKindOfClass:NSString.class] ? app[@"name"] : @"";
    NSString *bundle = [app[@"bundle"] isKindOfClass:NSString.class] ? app[@"bundle"] : @"";
    BOOL forceOpen = FLEX4BetaIsForceOpenBundle(bundle);

    cell.textLabel.text = name.length ? name : bundle;
    cell.detailTextLabel.text = forceOpen ? [NSString stringWithFormat:@"%@ • Force Open On", bundle] : bundle;
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.numberOfLines = 2;
    cell.accessoryType = forceOpen ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.textLabel.textColor = forceOpen ? UIColor.systemOrangeColor : UIColor.labelColor;
    cell.detailTextLabel.textColor = forceOpen ? UIColor.systemOrangeColor : UIColor.secondaryLabelColor;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *app = self.filteredApps[(NSUInteger)indexPath.row];
    NSString *bundle = [app[@"bundle"] isKindOfClass:NSString.class] ? app[@"bundle"] : @"";
    if (bundle.length == 0) {
        return;
    }

    BOOL next = !FLEX4BetaIsForceOpenBundle(bundle);
    // 1.7.31：Force Open 列表在共享偏好里，沙盒 App 进程写不进去。以前写失败被静默
    // 吞掉，用户点了没有任何反馈；现在失败就明确提示去 Manager 里设置。
    if (!FLEX4BetaSetForceOpenBundle(bundle, next)) {
        FLEXingShowNotice(@"无法保存 Force Open",
                          @"当前进程没有共享偏好的写权限（沙盒 App）。请在 FLEXingManager 的「应用加载」里为该 App 打开「启用 FLEX」。");
        return;
    }
    [self.tableView reloadData];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.query = searchText ?: @"";
    [self applyFilter];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

@end

static void FLEX4BetaLogForceOpenLaunch(NSString *event, NSString *detail) {
    NSString *bundleIdentifier = FLEXingCurrentBundleIdentifier();
    if (!FLEX4BetaIsForceOpenBundle(bundleIdentifier)) {
        return;
    }

    NSString *appName = FLEXingDisplayNameForCurrentProcess();
    NSString *message = [NSString stringWithFormat:@"%@: %@", event ?: @"Log", detail ?: @""];
    HBLogInfo(@"FLEX 4 Beta Force Open: %@ %@", bundleIdentifier, message);
    FLEX4BetaAppendForceOpenLaunchLog(bundleIdentifier, appName, event ?: @"Log", detail ?: @"");
}

@interface FLEX4BetaForceOpenLogsViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *logs;
@end

@implementation FLEX4BetaForceOpenLogsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = @"Force Open Logs";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Clear" style:UIBarButtonItemStylePlain target:self action:@selector(clearLogs)];
    [self reloadLogs];
}

- (void)reloadLogs {
    self.logs = FLEX4BetaForceOpenLaunchLogs();
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)self.logs.count, 1);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return [NSString stringWithFormat:@"Launch Diagnostics - %lu", (unsigned long)self.logs.count];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"Logs are written only when a selected Force Open app is actually reached by the tweak. If a selected app never appears here, injection did not reach that app or the process never loaded the tweak.";
}

- (NSString *)stringForLog:(NSDictionary *)entry key:(NSString *)key fallback:(NSString *)fallback {
    id value = entry[key];
    return [value isKindOfClass:NSString.class] && [(NSString *)value length] ? value : fallback;
}

- (NSString *)timeStringForLog:(NSDictionary *)entry {
    NSNumber *time = entry[@"Time"];
    if (![time respondsToSelector:@selector(doubleValue)]) {
        return @"No timestamp";
    }
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:time.doubleValue];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateStyle = NSDateFormatterShortStyle;
    formatter.timeStyle = NSDateFormatterMediumStyle;
    return [formatter stringFromDate:date];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"FLEX4BetaForceOpenLogCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"FLEX4BetaForceOpenLogCell"];
    }

    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.numberOfLines = 4;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;

    if (self.logs.count == 0) {
        cell.textLabel.text = @"No Force Open logs yet";
        cell.detailTextLabel.text = @"Launch one of the apps selected in Force Open Apps. If it still never logs here, the tweak is not being injected into that app.";
        return cell;
    }

    NSDictionary *entry = self.logs[(NSUInteger)indexPath.row];
    NSString *event = [self stringForLog:entry key:@"Event" fallback:@"Log"];
    NSString *app = [self stringForLog:entry key:@"App" fallback:@"Unknown App"];
    NSString *bundle = [self stringForLog:entry key:@"Bundle" fallback:@"No bundle"];
    NSString *detail = [self stringForLog:entry key:@"Detail" fallback:@""];
    NSString *time = [self timeStringForLog:entry];

    cell.textLabel.text = [NSString stringWithFormat:@"%@ - %@", event, app];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@\n%@\n%@", bundle, time, detail];
    if ([event.lowercaseString containsString:@"blocked"] || [event.lowercaseString containsString:@"failed"]) {
        cell.textLabel.textColor = UIColor.systemRedColor;
        cell.detailTextLabel.textColor = UIColor.systemOrangeColor;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.logs.count == 0 || indexPath.row >= (NSInteger)self.logs.count) {
        return;
    }

    NSDictionary *entry = self.logs[(NSUInteger)indexPath.row];
    NSString *event = [self stringForLog:entry key:@"Event" fallback:@"Log"];
    NSString *app = [self stringForLog:entry key:@"App" fallback:@"Unknown App"];
    NSString *bundle = [self stringForLog:entry key:@"Bundle" fallback:@"No bundle"];
    NSString *detail = [self stringForLog:entry key:@"Detail" fallback:@""];
    NSString *time = [self timeStringForLog:entry];
    NSString *message = [NSString stringWithFormat:@"App: %@\nBundle: %@\nTime: %@\n\n%@", app, bundle, time, detail];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:event message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)clearLogs {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear Force Open Logs" message:@"Remove all recorded launch diagnostics?" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Clear" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        FLEX4BetaClearForceOpenLaunchLogs();
        [self reloadLogs];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

static void FLEX4BetaOpenForceOpenLogsMenu(__kindof UITableViewController *host) {
    FLEX4BetaForceOpenLogsViewController *logs = [[FLEX4BetaForceOpenLogsViewController alloc] init];
    if (host.navigationController) {
        [host.navigationController pushViewController:logs animated:YES];
    } else {
        UINavigationController *navigationController = [[UINavigationController alloc] initWithRootViewController:logs];
        [(UIViewController *)host presentViewController:navigationController animated:YES completion:nil];
    }
}

static void FLEX4BetaOpenForceOpenAppsMenu(__kindof UITableViewController *host) {
    FLEX4BetaForceOpenAppsViewController *forceOpenApps = [[FLEX4BetaForceOpenAppsViewController alloc] init];
    if (host.navigationController) {
        [host.navigationController pushViewController:forceOpenApps animated:YES];
    } else {
        UINavigationController *navigationController = [[UINavigationController alloc] initWithRootViewController:forceOpenApps];
        [(UIViewController *)host presentViewController:navigationController animated:YES completion:nil];
    }
}

// ─── FlexPatch 新模块启动（集中在此，%ctor 只调用一次）────────────────────────
static void FLEXingInstallExplorerQuickAddHook(void);

static void FLEXingBootstrapNewModules(NSString *bundleID, id flexManager) {
    // 1. 启动守卫检查 + 规则安装（installForCurrentBundle 内部处理守卫、安装、markStable）
    [[FLEXingRuleInstaller sharedInstaller] installForCurrentBundle];

    // 2. 注册 FLEX 面板"FlexPatch 规则"入口
    [[FLEXingRuleBridge sharedBridge] registerFLEXEntryIfNeeded:flexManager];

    // 3. LazyLoadController 已在 installForCurrentBundle 内部调用，此处保留作备用路径
    //    （如果 PatchesEnabled=NO 但 ExplorerEnabled=YES，installForCurrentBundle 会跳过
    //     规则安装但仍需启动 FLEX UI 加载）
    [[FLEXingLazyLoadController sharedController] startForBundle:bundleID];

    // 4. 允许 UIView 在进入父视图时匹配 L2/L3 规则（元素隐藏/透明/回收）
    //    1.7.30：不再无条件点亮 —— 零规则 / 安全模式 / 未授权时钩子和补扫都是纯开销，
    //    而且会让「本进程在跑规则」这个判断与真实情况不符（后续按它做的决策全歪）。
    flexpatchRulesActive = FLEXingRulesShouldBeActiveForBundle(bundleID);
    if (flexpatchRulesActive) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            for (UIWindow *window in UIApplication.sharedApplication.windows) {
                FLEXingApplyDeferredRulesToViewTree(window);
            }
        });
    }

    // 5. FLEX 视图选择器：选中元素后显示「＋ 添加到规则」
    //    必须在 libFLEX 载入之后安装，Logos 的 %hook 此时才找得到 FLEX 的类。
    FLEXingInstallExplorerQuickAddHook();

    // 6. 独立 App 发起的「在目标 App 中选取元素」：自动打开 FLEX 选取器
    if (FLEXingConsumeElementPickRequestForBundle(bundleID)) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (flexManager && show) {
                [flexManager performSelector:show];
                HBLogInfo(@"[FlexPatch] 已按选取请求自动打开 FLEX");
            }
        });
    }

    HBLogInfo(@"[FlexPatch] ✓ 新模块启动完成（%@）", bundleID);
}

static void FLEXingRegisterPanelEntryIfPossible(void) {
    if (flexingPanelEntryRegistered || !manager) {
        return;
    }
    // 通用面板入口由 FLEXingRuleBridge 统一注册；这里只补 Force Open 两个调试行。
    SEL registerSelector = NSSelectorFromString(@"registerGlobalEntryWithName:action:");
    if (![manager respondsToSelector:registerSelector]) {
        HBLogInfo(@"FLEXing: FLEX manager does not support panel entry registration.");
        return;
    }

    FLEXingGlobalsRowAction forceOpenAction = ^(__kindof UITableViewController *host) {
        FLEX4BetaOpenForceOpenAppsMenu(host);
    };
    ((void (*)(id, SEL, NSString *, FLEXingGlobalsRowAction))[manager methodForSelector:registerSelector])(manager, registerSelector, @"Force Open Apps", forceOpenAction);

    FLEXingGlobalsRowAction forceOpenLogsAction = ^(__kindof UITableViewController *host) {
        FLEX4BetaOpenForceOpenLogsMenu(host);
    };
    ((void (*)(id, SEL, NSString *, FLEXingGlobalsRowAction))[manager methodForSelector:registerSelector])(manager, registerSelector, @"Force Open Logs", forceOpenLogsAction);

    flexingPanelEntryRegistered = YES;
    HBLogInfo(@"FLEXing: Registered Force Open Apps / Force Open Logs panel rows.");
}


// FLEX4Beta in-process FLEX manager fallback
static BOOL FLEX4BetaResolveInProcessFLEXManagerIfPossible(void) {
    if (manager && show) {
        return YES;
    }

    Class flexManagerClass = NSClassFromString(@"FLEXManager");
    if (!flexManagerClass || ![flexManagerClass respondsToSelector:@selector(sharedManager)]) {
        HBLogInfo(@"FLEX4Beta: In-process FLEXManager class not available.");
        return NO;
    }

    id candidate = [flexManagerClass performSelector:@selector(sharedManager)];
    if (!candidate) {
        HBLogInfo(@"FLEX4Beta: In-process FLEXManager sharedManager returned nil.");
        return NO;
    }

    SEL candidateShow = @selector(showExplorer);
    if (![candidate respondsToSelector:candidateShow]) {
        HBLogInfo(@"FLEX4Beta: In-process FLEXManager does not respond to showExplorer.");
        return NO;
    }

    manager = candidate;
    show = candidateShow;
    HBLogInfo(@"FLEX4Beta: Resolved in-process FLEXManager fallback using FLEXtest-style linked FLEX.");
    return YES;
}

static void FLEX4BetaShowExplorerFromAppActiveIfNeeded(void) {
    if (didAutoShowExplorer || isSpringBoardProcess() || !currentBundleAllowsFLEX || !currentBundleShouldAutoShow || !manager || !show) {
        return;
    }

    didAutoShowExplorer = YES;
    HBLogInfo(@"FLEX4Beta: UIApplicationDidBecomeActive auto show for %@", currentBundleIdentifier ?: @"");
    [manager performSelector:show];
}

// ─── 1.7.31：Logos 钩子分组（审查 F1-2）────────────────────────────────────────
// 未分组的 %hook 由 Logos 在用户 %ctor 之前自动 %init，等于装进**每一个**被注入的
// UIKit 进程（SpringBoard、设置/信息等系统 App、分享面板宿主）。现在全部进组，
// 由 %ctor 在准入门禁之后显式 %init：
//   · FLEXingUI   —— FLEX 面板相关（窗口手势、状态栏入口、sheet 半高、FLEX 窗口外观归一）；
//   · FLEXingRules—— L2/L3 元素规则的 didMoveToSuperview 热路径，运行中授权时按需补装。
// 每组只能 %init 一次（重复 %init 会让 %orig 链指向自己的钩子 → 无限递归），
// 统一经 FLEXingInstall*HooksOnce 安装。
static void FLEXingInstallFLEXUIHooksOnce(void);

// 已经是 key 的窗口不会再触发 becomeKeyWindow：FLEX 在运行中才延迟载入时，
// 入口手势要在这里补挂到现有窗口上（主线程）。
static NSHashTable<UIWindow *> *FLEXingWindowsWithGestures(void) {
    if (!windowsWithGestures) {
        windowsWithGestures = [NSHashTable weakObjectsHashTable];
    }
    return windowsWithGestures;
}

static void FLEXingAttachEntryGestureToWindowIfNeeded(UIWindow *window) {
    if (!initialized || !manager || !show || !window) return;
    BOOL isFLEXWindow = FLXWindowClass && [window isKindOfClass:FLXWindowClass()];
    if (isFLEXWindow || [window isKindOfClass:[UIStatusBarWindow class]]) return;
    if ([FLEXingWindowsWithGestures() containsObject:window]) return;
    [FLEXingWindowsWithGestures() addObject:window];

    // Add 3-finger long-press gesture for apps without a status bar
    UILongPressGestureRecognizer *tap = [[UILongPressGestureRecognizer alloc] initWithTarget:manager action:show];
    tap.minimumPressDuration = .5;
    tap.numberOfTouchesRequired = 3;
    [window addGestureRecognizer:tap];
}

/// 供 FLEXingLazyLoadController 在延迟载入 FLEX 之后调用（主线程）：
/// 补装 FLEX UI 钩子，并把入口手势挂到已经存在的窗口上。
/// 1.7.33（CI 链接修复）：FLEXingLazyLoadController.m（C 链接）以裸 extern 引用本函数，
/// 这里定义在 .xm（C++ 链接），必须 extern "C" 才能匹配，否则 C 侧报 Undefined symbol。
extern "C" void FLEXingFLEXUIDidBecomeAvailable(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ FLEXingFLEXUIDidBecomeAvailable(); });
        return;
    }
    FLEXingInstallFLEXUIHooksOnce();
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        FLEXingAttachEntryGestureToWindowIfNeeded(window);
    }
}

%group FLEXingUI
%hook UIWindow
- (BOOL)_shouldCreateContextAsSecure {
    if (isFLEXingManagerProcess()) {
        return %orig;
    }
    return (initialized && FLXWindowClass && [self isKindOfClass:FLXWindowClass()]) ? YES : %orig;
}

- (void)becomeKeyWindow {
    %orig;

    if (isFLEXingManagerProcess() || !initialized) {
        return;
    }

    BOOL isFLEXWindow = FLXWindowClass && [self isKindOfClass:FLXWindowClass()];
    BOOL shouldAutoShow = !didAutoShowExplorer && !isSpringBoardProcess() && currentBundleAllowsFLEX && currentBundleShouldAutoShow;

    if (shouldAutoShow && !isFLEXWindow && manager && show) {
        didAutoShowExplorer = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            [manager performSelector:show];
        });
    }

    // FLEX 是注入进宿主 App 的，宿主进程里 [[UILabel appearance] setFont:] /
    // tintColor / 导航栏 appearance 会一并作用在 FLEX 面板上，导致文字变成宿主
    // App 的字体、甚至整块透明。面板窗口成为 key 时统一一次整棵视图树，之后
    // 新建的视图由 UIView.didMoveToWindow 的兜底逐点补齐。
    if (isFLEXWindow) {
        dispatch_async(dispatch_get_main_queue(), ^{
            FLEXingApplyUniformAppearanceToFLEXWindow(self);
        });
    }

    FLEXingAttachEntryGestureToWindowIfNeeded(self);
}
%end

%hook UIStatusBarWindow
- (id)initWithFrame:(CGRect)frame {
    self = %orig;
    
    if (!isFLEXingManagerProcess() && initialized && manager && show) {
        // Add long-press gesture to status bar
        [self addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:manager action:show]];
    }
    
    return self;
}
%end

%hook _UISheetPresentationController
- (id)initWithPresentedViewController:(id)present presentingViewController:(id)presenter {
    self = %orig;
    // 1.7.31（审查 F2-6）：检查的是 getter、发的是 setter，且兜底数组在类缺失时会是 @[nil]
    // （直接抛异常）。这些私有 selector / 类随 iOS 版本会消失，而 FLEX 每次以 sheet 弹出
    // 都会走这里 —— 整段包 @try，每个 setter 单独 respondsToSelector，类取不到就跳过。
    if (!isFLEXingManagerProcess() && initialized && [present isKindOfClass:%c(FLEXNavigationController)]) {
        @try {
            // Enable half height sheet
            if ([self respondsToSelector:@selector(_setPresentsAtStandardHalfHeight:)]) {
                [self _setPresentsAtStandardHalfHeight:YES];
            } else {
                Class detentClass = %c(_UISheetDetent);
                if (detentClass && [self respondsToSelector:@selector(_setDetents:)]) {
                    id medium = [(id)detentClass _mediumDetent];
                    id large = [(id)detentClass _largeDetent];
                    if (medium && large) {
                        [self _setDetents:@[medium, large]];
                    }
                }
            }
            // Start fullscreen, 0 for half height
            if ([self respondsToSelector:@selector(_setIndexOfCurrentDetent:)]) {
                [self _setIndexOfCurrentDetent:1];
            }
            // Don't expand unless dragged up
            if ([self respondsToSelector:@selector(_setPrefersScrollingExpandsToLargerDetentWhenScrolledToEdge:)]) {
                [self _setPrefersScrollingExpandsToLargerDetentWhenScrolledToEdge:NO];
            }
            // Don't dim first detent
            if ([self respondsToSelector:@selector(_setIndexOfLastUndimmedDetent:)]) {
                [self _setIndexOfLastUndimmedDetent:1];
            }
        } @catch (__unused NSException *exception) {
            // 私有 API 与当前系统版本不匹配：放弃半高 sheet 配置，FLEX 仍以默认样式弹出。
        }
    }
    
    return self;
}
%end

%hook FLEXManager
%new(@@:@)
+ (NSString *)dlopen:(NSString *)path {
    if (!dlopen(path.UTF8String, RTLD_NOW)) {
        return @(dlerror());
    }
    
    return @"OK";
}
%end

// FLEX 窗口内每一个新入窗的视图都过一次轻量归一：只处理 UILabel / UITextField /
// UITextView / UIButton 自身（O(1)，不递归），把宿主 App 通过 UIAppearance 塞进来的
// 自定义字体换成同字号系统字体、把透明文字色换成统一主文字色。宿主 App 自己的
// 窗口一律直接 return，不改动任何东西。表格滚动时复用的新 cell 也会在这里被覆盖。
%hook UIView
- (void)didMoveToWindow {
    %orig;

    // 热路径守卫：FLEX UI 还没载入时直接返回，不给宿主 App 的视图入窗
    // 增加任何额外开销。
    if (!initialized) return;

    // 再判断窗口是不是 FLEX 自己的：只做 class_getName 前缀比较，零字符串分配；
    // 管理 App 自己的窗口（类名不以 FLEX 开头）同样在这里被挡掉。
    UIWindow *window = self.window;
    if (!FLEXingIsFLEXWindow(window)) return;
    if (isFLEXingManagerProcess()) return;

    if ([self isKindOfClass:[UINavigationBar class]]) {
        FLEXingStyleNavigationBar((UINavigationBar *)self);
    } else if ([self isKindOfClass:[UIToolbar class]]) {
        FLEXingStyleToolbarView((UIToolbar *)self);
    }
    FLEXingNormalizeTextView(self);
}
%end
%end // FLEXingUI

// ─── L2/L3 元素规则：视图进入父视图时匹配 class 并应用 ────────────────────────
// 之前 FLEXingViewEngine 只把 L2/L3 规则登记为 deferredRules，却没有触发点，
// 导致「隐藏元素 / 透明 / 移除交互」这类规则永远不生效。这里在 UIView 的
// didMoveToSuperview 上做一次廉价匹配（仅在目标 App 且存在规则时执行）。
%group FLEXingRules
%hook UIView
- (void)didMoveToSuperview {
    %orig;

    if (!flexpatchRulesActive || self.superview == nil) {
        return;
    }
    FLEXingViewEngine *engine = [FLEXingViewEngine sharedEngine];
    if (!engine.hasDeferredRules) {
        return;
    }
    [engine applyDeferredRulesToView:self];
}
%end
%end // FLEXingRules

// 两组钩子的唯一安装入口（幂等）。%ctor 在准入门禁之后调用；运行中才授权 / 才载入
// FLEX 的进程由 FLEXingSetPatchRulesActive / FLEXingLazyLoadController 补调。
static void FLEXingInstallFLEXUIHooksOnce(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    %init(FLEXingUI);
}

static void FLEXingInstallRuleViewHooksOnce(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    %init(FLEXingRules);
}

%ctor {
    currentBundleIdentifier = NSBundle.mainBundle.bundleIdentifier ?: @"";

    // ─── 第一道闸（1.7.31，审查 F1-3）：分享扩展 / 分享面板宿主 / 系统 XPC 服务 /
    // 远程视图宿主 / FLEXingManager 自身 —— 立刻退出，不写 trace、不读共享偏好、
    // 不写 Force Open 日志、不 dlopen libFLEX。
    // 它必须排在所有事情之前：以前 Force Open 的「Constructor Reached」日志先于它执行，
    // 而那是对共享 plist 的 read-modify-write —— 与「注入进程绝不写共享 plist」相悖。
    // Logos 钩子现在全在 %group 里、由本 %ctor 在准入门禁之后才 %init，
    // 这里先行返回即保证进程内零钩子、零 IO。
    if (FLEX4BetaIsShareServiceProcess()) {
        return;
    }

    BOOL FLEX4BetaEarlyForceOpenSelected = FLEX4BetaIsForceOpenBundle(currentBundleIdentifier);
    if (FLEX4BetaEarlyForceOpenSelected) {
        NSString *earlyExecutable = NSProcessInfo.processInfo.arguments.firstObject ?: @"";
        NSString *earlyProcessName = NSProcessInfo.processInfo.processName ?: @"";
        NSString *earlyBundlePath = NSBundle.mainBundle.bundlePath ?: @"";
        NSString *earlyMainBundlePath = NSBundle.mainBundle.executablePath ?: @"";
        NSString *earlyDetail = [NSString stringWithFormat:@"constructor reached before guards. process=%@ executable=%@ bundlePath=%@ mainExecutable=%@", earlyProcessName, earlyExecutable, earlyBundlePath, earlyMainBundlePath];
        FLEX4BetaAppendForceOpenLaunchLog(currentBundleIdentifier, FLEXingDisplayNameForCurrentProcess(), @"Constructor Reached", earlyDetail);
    }

    FLEXingTraceLaunch(@"ctor.reached",
        [NSString stringWithFormat:@"exec=%@ bundlePath=%@ mainExec=%@",
            NSProcessInfo.processInfo.arguments.firstObject ?: @"",
            NSBundle.mainBundle.bundlePath ?: @"",
            NSBundle.mainBundle.executablePath ?: @""]);

    // Manager 的 bundle id 已在 FLEXingProcessBundleIdentifierLooksUnsafe 里（上面已早退），
    // 这里保留一道兜底：救援控制台必须零注入副作用。
    if (isFLEXingManagerProcess()) {
        HBLogInfo(@"FLEXing: Skipping manager app process.");
        return;
    }

    BOOL likelyUIProcess = isLikelyUIProcess();
    BOOL currentBundleForceOpen = FLEX4BetaIsForceOpenBundle(currentBundleIdentifier);
    FLEXingTraceLaunch(@"guard.process",
        [NSString stringWithFormat:@"likelyUI=%@ forceOpen=%@ bundle=%@",
            likelyUIProcess ? @"YES" : @"NO", currentBundleForceOpen ? @"YES" : @"NO", currentBundleIdentifier]);
    if (!likelyUIProcess && !currentBundleForceOpen) {
        FLEXingTraceLaunch(@"skip.non-ui", @"isLikelyUIProcess() returned NO and Force Open is off.");
        HBLogInfo(@"FLEXing: Skipping non-app process %@.", currentBundleIdentifier.length ? currentBundleIdentifier : NSProcessInfo.processInfo.processName);
        return;
    }
    if (!likelyUIProcess && currentBundleForceOpen) {
        FLEX4BetaLogForceOpenLaunch(@"Runtime Guard Override", @"Force Open is enabled, so FLEX 4 Beta will continue past the normal app-process guard.");
    }

    BOOL springBoardProcess = isSpringBoardProcess();
    if (currentBundleForceOpen) {
        NSString *detail = [NSString stringWithFormat:@"Process reached. executable=%@ bundlePath=%@", NSProcessInfo.processInfo.arguments.firstObject ?: @"", NSBundle.mainBundle.bundlePath ?: @""];
        FLEX4BetaLogForceOpenLaunch(@"Process Reached", detail);
    }
    currentBundleAllowsFLEX = springBoardProcess || currentBundleForceOpen || FLEXingIsBundleEnabled(currentBundleIdentifier);
    currentBundleShouldAutoShow = currentBundleForceOpen || FLEXingShouldAutoShowBundle(currentBundleIdentifier);
    if (currentBundleForceOpen) {
        FLEX4BetaLogForceOpenLaunch(@"Settings Loaded", [NSString stringWithFormat:@"allows=%@ autoShow=%@", currentBundleAllowsFLEX ? @"YES" : @"NO", currentBundleShouldAutoShow ? @"YES" : @"NO"]);
    }

    // 1.7.28：补丁准入从「默认 YES」改成「必须显式授权」。
    // FLEXingIsPatchesEnabled 对 Applications 里没有条目的 bundle 返回 YES，
    // 会让每个被注入的 UIKit 进程都跑完整规则安装链（后台全类表扫描、
    // hook、通知监听），哪怕用户从没在「应用加载」里勾选过它、也没有规则。
    // 现在未登记 = 未授权，下面的 skip.disabled 分支会让 %ctor 直接 return，
    // 连 libFLEX 都不 dlopen。ForceOpen / SpringBoard / 备用跳过仍按原样放行。
    // 1.7.30：Force Open 只负责「把 FLEX 面板压进这个 App」，不再顺带授予补丁准入。
    // 否则在 Force Open 列表里点过一次的 App 会永久准入 —— 用户把规则开关关掉也
    // 照样注入运行（中国移动就是这样在零规则状态下跑起了占位自愈）。Force Open
    // 会写入 Enabled=YES，所以「Force Open 过、没动过开关」的 App 仍会被准入。
    BOOL currentBundleAllowsPatches =
        springBoardProcess ||
        FLEXingIsBundleAdmittedForPatches(currentBundleIdentifier);
    // 「启动广告备用跳过」是独立开关：用户可能只为某 App 打开它而关掉 FLEX UI
    // 与规则。此时下面这道门禁会直接 return，installer 根本不被调用，而 watcher
    // 位于 installForCurrentBundle 最开头——错过启动窗口等于功能完全不运行。
    BOOL currentBundleAllowsAdSkipFallback =
        FLEXingIsAdSkipFallbackEnabledForBundle(currentBundleIdentifier);

    FLEXingTraceLaunch(@"settings",
        [NSString stringWithFormat:@"prefs=%@ exists=%@ enabled=%@ patches=%@ admitted=%@ admitReason=%@ forceOpen=%@ autoShow=%@ adSkipFallback=%@",
            FLEXingPreferencesPath(),
            [[NSFileManager defaultManager] fileExistsAtPath:FLEXingPreferencesPath()] ? @"YES" : @"NO",
            FLEXingIsBundleEnabled(currentBundleIdentifier) ? @"YES" : @"NO",
            FLEXingIsPatchesEnabled(currentBundleIdentifier) ? @"YES" : @"NO",
            FLEXingIsBundleAdmittedForPatches(currentBundleIdentifier) ? @"YES" : @"NO",
            FLEXingPatchesAdmissionReason(currentBundleIdentifier),
            currentBundleForceOpen ? @"YES" : @"NO",
            FLEXingShouldAutoShowBundle(currentBundleIdentifier) ? @"YES" : @"NO",
            currentBundleAllowsAdSkipFallback ? @"YES" : @"NO"]);
    if (!currentBundleAllowsFLEX && !currentBundleAllowsPatches) {
        if (currentBundleAllowsAdSkipFallback) {
            // 只开备用跳过：不加载 FLEX UI、不装规则、不改 flexpatchRulesActive，
            // 仅在进程最早期同步调一次 installer，把 watcher + 事件钩子武装起来。
            FLEXingTraceLaunch(@"adskip.ctor.only",
                [NSString stringWithFormat:@"%@ processElapsed=%.2f",
                 currentBundleIdentifier, FLEXingProcessElapsedSinceLaunch()]);
            [[FLEXingRuleInstaller sharedInstaller] installForCurrentBundle];
            return;
        }
        FLEXingTraceLaunch(@"skip.disabled", @"Neither FLEX UI nor patches are enabled for this bundle.");
        HBLogInfo(@"FLEXing: Disabled for %@. Enable FLEX or patches for this app and restart it.", currentBundleIdentifier);
        return;
    }

    // ─── 准入已过：此时才装 Logos 钩子（F1-2）──────────────────────────────────
    // FLEX UI 组覆盖窗口手势 / 状态栏入口 / sheet / FLEX 窗口外观（含 FLEXingLazyLoadController
    // 运行中延迟载入 FLEX 的路径 —— 那条路径只会从下面或 installForCurrentBundle 启动）；
    // 规则组覆盖 L2/L3 热路径（运行中才生效时由 FLEXingSetPatchRulesActive 兜底补装）。
    FLEXingInstallFLEXUIHooksOnce();
    FLEXingInstallRuleViewHooksOnce();

#if TARGET_OS_SIMULATOR
    NSString *standardPath = realPath(@"/Library/MobileSubstrate/DynamicLibraries/libFLEX.dylib");
    NSString *reflexPath =   realPath(@"/Library/MobileSubstrate/DynamicLibraries/libreflex.dylib");
#else
    NSString *standardPath = ROOT_PATH_NS(@"/Library/MobileSubstrate/DynamicLibraries/libFLEX.dylib");
    NSString *reflexPath =   ROOT_PATH_NS(@"/Library/MobileSubstrate/DynamicLibraries/libreflex.dylib");
#endif
    NSFileManager *disk = NSFileManager.defaultManager;
    NSString *libflex = nil;
    NSString *libreflex = nil;
    void *handle = nil;

    if ([disk fileExistsAtPath:standardPath]) {
        libflex = standardPath;
        if ([disk fileExistsAtPath:reflexPath]) {
            libreflex = reflexPath;
        }
    } else {
        // Check if libFLEX resides in the same folder as me
        NSString *executablePath = NSProcessInfo.processInfo.arguments[0];
        NSString *whereIam = executablePath.stringByDeletingLastPathComponent;
        NSString *possibleFlexPath = [whereIam stringByAppendingPathComponent:@"Frameworks/libFLEX.dylib"];
        NSString *possibleReflexPath = [whereIam stringByAppendingPathComponent:@"Frameworks/libreflex.dylib"];
        if ([disk fileExistsAtPath:possibleFlexPath]) {
            libflex = possibleFlexPath;
            if ([disk fileExistsAtPath:possibleReflexPath]) {
                libreflex = possibleReflexPath;
            }
        } else {
            if (currentBundleForceOpen) {
                NSString *detail = [NSString stringWithFormat:@"libFLEX.dylib was not found. checked=%@ appFrameworks=%@", standardPath ?: @"", possibleFlexPath ?: @""];
                FLEX4BetaLogForceOpenLaunch(@"Blocked - Missing libFLEX", detail);
            }
        }
    }

    FLEXingTraceLaunch(libflex ? @"libflex.found" : @"skip.no-libflex",
        [NSString stringWithFormat:@"standard=%@ exists=%@ chosen=%@ reflex=%@",
            standardPath,
            [[NSFileManager defaultManager] fileExistsAtPath:standardPath] ? @"YES" : @"NO",
            libflex ?: @"(none)", libreflex ?: @"(none)"]);
    if (libflex) {
        // Hey Snapchat / Snap Inc devs,
        // This is so users don't get their accounts locked.
        BOOL snapchatApp = isSnapchatApp();
        if (currentBundleForceOpen && !likelyUIProcess) {
            NSString *detail = [NSString stringWithFormat:@"Runtime guard rejected this process. executable=%@ bundlePath=%@", NSProcessInfo.processInfo.arguments.firstObject ?: @"", NSBundle.mainBundle.bundlePath ?: @""];
            FLEX4BetaLogForceOpenLaunch(@"Blocked - Runtime Guard", detail);
        }
        if (currentBundleForceOpen && snapchatApp) {
            FLEX4BetaLogForceOpenLaunch(@"Blocked - Protected App", @"Snapchat protection prevented FLEX from loading.");
        }

        if (likelyUIProcess && !snapchatApp && currentBundleAllowsFLEX) {
            handle = dlopen(libflex.UTF8String, RTLD_LAZY);
            if (!handle && currentBundleForceOpen) {
                const char *loadError = dlerror();
                NSString *detail = [NSString stringWithFormat:@"dlopen failed for %@: %s", libflex ?: @"", loadError ?: "unknown"];
                FLEX4BetaLogForceOpenLaunch(@"Blocked - dlopen Failed", detail);
            }
            
            if (libreflex) {
                dlopen(libreflex.UTF8String, RTLD_NOW);
            }

            FLEXingTraceLaunch(handle ? @"libflex.dlopen.ok" : @"libflex.dlopen.failed",
                [NSString stringWithFormat:@"path=%@ handle=%@", libflex ?: @"", handle ? @"OK" : @"NULL"]);
            HBLogInfo(@"FLEXing: Initialized for %@", currentBundleIdentifier);
            if (currentBundleForceOpen && handle) {
                FLEX4BetaLogForceOpenLaunch(@"Loaded libFLEX", [NSString stringWithFormat:@"Loaded %@", libflex ?: @""]);
            }

            NSString *savedAdjustments = FLEXingAdjustmentsForBundle(currentBundleIdentifier);
            if (savedAdjustments.length > 0) {
                HBLogInfo(@"FLEXing: Saved adjustments for %@: %@", currentBundleIdentifier, savedAdjustments);
            }
        }
    }

    // 1.7.31（审查 F1-8）：FLEX 被别的 tweak 预先加载过时，也要尊重本 App 的「启用 FLEX」
    // 开关 —— 否则用户只开了补丁、关了 FLEX UI 的 App 照样初始化 manager、注册手势、开网络监控。
    if ((handle || flexAlreadyLoaded()) && currentBundleAllowsFLEX) {
        // FLEXing.dylib itself does not hard-link against libFLEX.dylib,
        // instead libFLEX.dylib provides getters for the relevant class
        // objects so that it can be updated independently of THIS tweak.
            FLXGetManager = (id(*)())dlsym(handle, "FLXGetManager");
            FLXRevealSEL = (SEL(*)())dlsym(handle, "FLXRevealSEL");
            FLXWindowClass = (Class(*)())dlsym(handle, "FLXWindowClass");

            FLEXingTraceLaunch(@"flex.symbols",
            [NSString stringWithFormat:@"getManager=%@ revealSEL=%@ windowClass=%@",
                FLXGetManager ? @"OK" : @"NULL", FLXRevealSEL ? @"OK" : @"NULL", FLXWindowClass ? @"OK" : @"NULL"]);
        if (FLXGetManager && FLXRevealSEL) {
            manager = FLXGetManager();
            show = FLXRevealSEL();
            enableNetworkMonitoringIfPossible();
            FLEXingRegisterPanelEntryIfPossible();

            FLEXingWindowsWithGestures();
            initialized = YES;
            if (currentBundleForceOpen) {
                FLEX4BetaLogForceOpenLaunch(@"Initialized", @"FLEX manager and reveal selector resolved.");
            }

            if (currentBundleForceOpen && !didAutoShowExplorer && !isSpringBoardProcess()) {
                didAutoShowExplorer = YES;
                FLEX4BetaLogForceOpenLaunch(@"Scheduled Open", @"Will call FLEX show selector after app launch delay.");
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (manager && show) {
                        FLEX4BetaLogForceOpenLaunch(@"Show Attempt", @"Calling FLEX show selector now.");
                        [manager performSelector:show];
                    } else {
                        FLEX4BetaLogForceOpenLaunch(@"Blocked - Missing Manager", @"FLEX manager or show selector was nil at delayed open time.");
                    }
                });
            }

            // FlexPatch：启动新模块（规则安装、FLEX入口注册、延迟加载、启动守卫）
            FLEXingBootstrapNewModules(currentBundleIdentifier, manager);
        }
    }

    FLEXingTraceLaunch(@"ctor.done",
        [NSString stringWithFormat:@"initialized=%@ manager=%@ show=%@ flexImage=%@",
            initialized ? @"YES" : @"NO", manager ? @"OK" : @"nil", show ? @"OK" : @"nil",
            (handle || flexAlreadyLoaded()) ? @"YES" : @"NO"]);

    // 未勾选「启用 FLEX」时不会 dlopen libFLEX（initialized 保持 NO），但只要
    // 「去广告 / Hook 规则」开着，规则仍要安装生效：走一条不依赖 FLEX 的规则路径。
    if (!initialized && currentBundleAllowsPatches) {
        [[FLEXingRuleInstaller sharedInstaller] installForCurrentBundle];
        // 同上：装载结果决定热路径要不要开，而不是「走到这里就开」。
        flexpatchRulesActive = FLEXingRulesShouldBeActiveForBundle(currentBundleIdentifier);
        if (flexpatchRulesActive) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                for (UIWindow *window in UIApplication.sharedApplication.windows) {
                    FLEXingApplyDeferredRulesToViewTree(window);
                }
            });
        }
        HBLogInfo(@"[FlexPatch] 未启用 FLEX UI，已按补丁开关安装规则（%@）", currentBundleIdentifier);
    }

#if TARGET_OS_SIMULATOR
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!isFLEXingManagerProcess() && initialized && manager && show) {
            [manager performSelector:show];
        }
    });
#endif
}

// ─── FLEX 视图选择器：选中元素后一键添加规则 ─────────────────────────────────
// FLEX 是在运行时 dlopen 进来的，Logos 的 %hook 在 tweak 加载时找不到
// FLEXExplorerViewController，所以这里在 FLEX 载入之后用 runtime 动态挂 hook。
// 只做前置声明 + KVC，避免与 FLEX 自己的类声明冲突。
@class FLEXExplorerViewController;

// 类名以 FLEXing 开头，会被 FLEX 的 skippedViewPredicate 排除，不会被当成可选元素。
@interface FLEXingQuickAddButton : UIButton
@end

@implementation FLEXingQuickAddButton
@end

static const void *FLEXingQuickAddButtonKey = &FLEXingQuickAddButtonKey;

static UIView *FLEXingExplorerSelectedView(id explorer) {
    @try {
        id value = [explorer valueForKey:@"selectedView"];
        return [value isKindOfClass:[UIView class]] ? value : nil;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static void FLEXingLayoutQuickAddButton(UIView *hostView, UIButton *button) {
    if (!hostView || !button || button.hidden) {
        return;
    }
    CGFloat width = MAX([button sizeThatFits:CGSizeMake(CGFLOAT_MAX, 32.0)].width + 24.0, 112.0);
    CGFloat top = hostView.safeAreaInsets.top + 10.0;
    button.frame = CGRectMake(CGRectGetWidth(hostView.bounds) - width - 12.0, top, width, 32.0);
}

static void FLEXingRefreshQuickAddButton(id explorer) {
    UIViewController *host = (UIViewController *)explorer;
    UIView *hostView = [host view];
    if (!hostView) {
        return;
    }

    UIButton *button = objc_getAssociatedObject(explorer, FLEXingQuickAddButtonKey);
    if (!FLEXingExplorerSelectedView(explorer)) {
        button.hidden = YES;
        return;
    }

    if (!button) {
        button = [FLEXingQuickAddButton buttonWithType:UIButtonTypeSystem];
        button.backgroundColor = [UIColor colorWithRed:0.0 green:0.48 blue:1.0 alpha:0.92];
        [button setTitle:@"＋ 添加到规则" forState:UIControlStateNormal];
        [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        button.layer.cornerRadius = 16.0;
        button.clipsToBounds = YES;
        // 不自己接收点击：FLEX 的选中手势挂在 explorer.view 上，按钮接管会与手势
        // 抢触摸。这里只做“视觉按钮”，点击由 handleSelectionTap: 的 hook 判断坐标处理。
        button.userInteractionEnabled = NO;
        // 旋转/尺寸变化时保持右上角，无需再 hook 布局方法。
        button.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
        objc_setAssociatedObject(explorer, FLEXingQuickAddButtonKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [hostView addSubview:button];
    }

    button.hidden = NO;
    [hostView bringSubviewToFront:button];
    FLEXingLayoutQuickAddButton(hostView, button);
}

static IMP FLEXingOrigSetSelectedView = NULL;
static IMP FLEXingOrigHandleSelectionTap = NULL;

static void FLEXingSetSelectedViewHook(id self, SEL _cmd, id selectedView) {
    if (FLEXingOrigSetSelectedView) {
        ((void (*)(id, SEL, id))FLEXingOrigSetSelectedView)(self, _cmd, selectedView);
    }
    FLEXingRefreshQuickAddButton(self);
}

// 点击落在「＋ 添加到规则」上时，用当前选中元素直接弹快捷菜单，
// 不再把这次点击当成“选择元素”。
static void FLEXingHandleSelectionTapHook(id self, SEL _cmd, UITapGestureRecognizer *tapGR) {
    UIViewController *host = (UIViewController *)self;
    UIButton *button = objc_getAssociatedObject(self, FLEXingQuickAddButtonKey);

    if (tapGR.state == UIGestureRecognizerStateRecognized) {
        CGPoint point = [tapGR locationInView:[host view]];
        BOOL onQuickAddButton = (button && !button.hidden && CGRectContainsPoint(button.frame, point));
        if (!onQuickAddButton) {
            // 记录用户点选视图的屏幕位置：WKCompositingView 以下的广告是 DOM，
            // 后续「探测网页广告」靠这个坐标做 elementFromPoint 才能命中真实广告元素。
            CGPoint screenPoint = [[host view] convertPoint:point toView:nil];
            if (screenPoint.x >= 0 && screenPoint.y >= 0) {
                [FLEXingRuleBridge sharedBridge].lastSelectionScreenPoint = screenPoint;
            }
        } else {
            UIView *selectedView = FLEXingExplorerSelectedView(self);
            if (selectedView) {
                [[FLEXingRuleBridge sharedBridge] presentQuickAddForView:selectedView host:host];
            }
            return;
        }
    }

    if (FLEXingOrigHandleSelectionTap) {
        ((void (*)(id, SEL, id))FLEXingOrigHandleSelectionTap)(self, _cmd, tapGR);
    }
}

// 必须在 libFLEX.dylib 载入之后调用（见 FLEXingBootstrapNewModules）。

/// 给 cls **自身**装实例方法钩子，绝不改到父类（1.7.31，审查 F2-8）。
/// class_getInstanceMethod 可能返回父类上的 Method：FLEX 升级后若
/// FLEXExplorerViewController 不再自己实现这个选择器，直接 setImplementation 会改到
/// 父类（UIViewController 一级），波及全 App。所以先 class_addMethod：
///   · 成功 = 本类原本没有自己的实现 → 新增零波及，原实现取父类链上的（没有则 NULL，钩子里跳过）；
///   · 失败 = 本类已有实现 → 此时拿到的 Method 一定属于本类，替换即安全。
static BOOL FLEXingReplaceOwnInstanceMethod(Class cls, SEL sel, IMP hook, const char *typeEncoding, IMP *outOrig) {
    if (!cls || !sel || !hook) return NO;
    if (class_addMethod(cls, sel, hook, typeEncoding)) {
        Class superclass = class_getSuperclass(cls);
        Method inherited = superclass ? class_getInstanceMethod(superclass, sel) : NULL;
        if (outOrig) *outOrig = inherited ? method_getImplementation(inherited) : NULL;
        return YES;
    }
    Method own = class_getInstanceMethod(cls, sel);
    if (!own) return NO;
    if (outOrig) *outOrig = method_getImplementation(own);
    method_setImplementation(own, hook);
    return YES;
}

static void FLEXingInstallExplorerQuickAddHook(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class explorerClass = objc_getClass("FLEXExplorerViewController");
        if (!explorerClass) {
            HBLogInfo(@"[FlexPatch] FLEXExplorerViewController 未找到，跳过快捷添加按钮");
            return;
        }

        FLEXingReplaceOwnInstanceMethod(explorerClass, @selector(setSelectedView:),
                                        (IMP)FLEXingSetSelectedViewHook, "v@:@",
                                        &FLEXingOrigSetSelectedView);
        FLEXingReplaceOwnInstanceMethod(explorerClass, NSSelectorFromString(@"handleSelectionTap:"),
                                        (IMP)FLEXingHandleSelectionTapHook, "v@:@",
                                        &FLEXingOrigHandleSelectionTap);

        HBLogInfo(@"[FlexPatch] 已挂载 FLEX 视图选择器快捷添加按钮");
    });
}


