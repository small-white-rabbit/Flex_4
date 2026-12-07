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
#import "Patches/FLEXingRuleInstaller.h"
#import "Patches/FLEXingRuleBridge.h"
#import "Patches/FLEXingLazyLoadController.h"
#import "Patches/FLEXingLaunchGuard.h"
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

// 递归遍历已存在的视图树，补上 didMoveToSuperview hook 覆盖不到的早期视图。
static void FLEXingApplyDeferredRulesToViewTree(UIView *view) {
    if (!flexpatchRulesActive || !view) return;
    [[FLEXingViewEngine sharedEngine] applyDeferredRulesToView:view];
    for (UIView *subview in view.subviews) {
        FLEXingApplyDeferredRulesToViewTree(subview);
    }
}

static id (*FLXGetManager)();
static SEL (*FLXRevealSEL)();
static Class (*FLXWindowClass)();

typedef void (^FLEXingGlobalsRowAction)(__kindof UITableViewController *host);

inline BOOL isFLEXingManagerProcess() {
    return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.github.devnoname120.flexing.manager"];
}

// FLEX4BetaAppInjectionPathFixMarker
// FLEX4BetaAutoFlexOptionAMarker
// AutoFLEX-style runtime guard: allow the framework filter to reach UIKit apps,
// then stop immediately unless the process looks like a foreground app bundle.
static BOOL FLEX4BetaPathIsAppExtension(NSString *path) {
    return path.length > 0 && ([path containsString:@".appex/"] || [path hasSuffix:@".appex"] || [path containsString:@"/PlugIns/"]);
}

static BOOL FLEX4BetaPathLooksLikeAppBundle(NSString *path) {
    if (path.length == 0 || FLEX4BetaPathIsAppExtension(path)) {
        return NO;
    }

    if ([path hasSuffix:@".app"] || [path containsString:@".app/"]) {
        return YES;
    }

    NSArray<NSString *> *appContainerFragments = @[
        @"/Bundle/Application/",
        @"/Containers/Bundle/Application/",
        @"/var/containers/Bundle/Application/",
        @"/private/var/containers/Bundle/Application/",
        @"/var/mobile/Containers/Bundle/Application/",
        @"/private/var/mobile/Containers/Bundle/Application/"
    ];

    for (NSString *fragment in appContainerFragments) {
        if ([path containsString:fragment]) {
            return YES;
        }
    }

    return NO;
}

static BOOL FLEX4BetaBundleIdentifierLooksUnsafe(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) {
        return YES;
    }

    NSArray<NSString *> *unsafePrefixes = @[
        @"com.apple.WebKit.",
        @"com.apple.runningboard",
        @"com.apple.backboard",
        @"com.apple.frontboard.systemappservices",
        @"com.apple.mobileactivationd",
        @"com.apple.mobileassetd",
        @"com.apple.networkextension",
        @"com.apple.security",
        @"com.apple.xpc.",
        // 系统分享面板 / 分享服务 / 文档服务：它们会承载「更多」活动列表，
        // 被注入后一旦加载 FLEX 或写共享偏好，就是「点更多直接闪退」的现场。
        @"com.apple.share",
        @"com.apple.ShareSheet",
        @"com.apple.UIKit.activityviewservice",
        @"com.apple.UIKit.ActivityViewService",
        @"com.apple.FileProvider",
        @"com.apple.DocumentManager",
        @"com.apple.MobileSMS.MessagesViewService"
    ];

    for (NSString *prefix in unsafePrefixes) {
        if ([bundleIdentifier hasPrefix:prefix]) {
            return YES;
        }
    }

    return NO;
}

// 分享扩展 / 分享面板宿主 / XPC 服务进程判定：只用 Foundation 的路径与 bundle id，
// 不读共享偏好、不碰 jbroot。命中后 %ctor 立刻 return —— 这类进程是系统自己的
// UI 服务，注入侧任何动作（加载 FLEX、装钩子、写共享 plist）都可能让它崩，
// 用户看到的现象就是「分享面板点『更多』闪退」。
static BOOL FLEX4BetaIsShareServiceProcess(void) {
    NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
    NSString *executablePath = NSProcessInfo.processInfo.arguments.firstObject ?: @"";

    if (FLEX4BetaPathIsAppExtension(bundlePath) || FLEX4BetaPathIsAppExtension(executablePath)) {
        return YES;
    }
    if ([bundlePath containsString:@".xpc"] || [executablePath containsString:@".xpc"]) {
        return YES;
    }

    NSString *bundleIdentifier = NSBundle.mainBundle.bundleIdentifier ?: @"";
    if (FLEX4BetaBundleIdentifierLooksUnsafe(bundleIdentifier)) {
        return YES;
    }

    NSArray<NSString *> *servicePrefixes = @[
        @"com.apple.share",
        @"com.apple.ShareSheet",
        @"com.apple.UIKit.activityviewservice",
        @"com.apple.UIKit.ActivityViewService",
        @"com.apple.FileProvider",
        @"com.apple.DocumentManager",
        @"com.apple.MobileSMS.MessagesViewService"
    ];
    for (NSString *prefix in servicePrefixes) {
        if ([bundleIdentifier hasPrefix:prefix]) {
            return YES;
        }
    }

    return NO;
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
    // Settings -> FLEX 4 Beta. The function name is kept because the build-time
    // patch scripts anchor on the call sites in %ctor.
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

static BOOL FLEXingSaveCurrentAppSettings(BOOL enabled, BOOL autoShow, NSString *note) {
    NSString *bundleIdentifier = FLEXingCurrentBundleIdentifier();
    BOOL saved = FLEXingSaveSettingsForBundle(bundleIdentifier, enabled, autoShow, note ?: FLEXingAdjustmentsForBundle(bundleIdentifier));
    currentBundleAllowsFLEX = enabled;
    currentBundleShouldAutoShow = autoShow;
    return saved;
}

@interface FLEXingBrowserItem : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *section;
@property (nonatomic, copy) NSString *kind;
@property (nonatomic, copy) NSString *searchText;
+ (instancetype)itemWithTitle:(NSString *)title subtitle:(NSString *)subtitle section:(NSString *)section kind:(NSString *)kind;
@end

@implementation FLEXingBrowserItem
+ (instancetype)itemWithTitle:(NSString *)title subtitle:(NSString *)subtitle section:(NSString *)section kind:(NSString *)kind {
    FLEXingBrowserItem *item = [FLEXingBrowserItem new];
    item.title = title ?: @"";
    item.subtitle = subtitle ?: @"";
    item.section = section ?: @"";
    item.kind = kind ?: @"";
    item.searchText = [NSString stringWithFormat:@"%@ %@ %@ %@", item.title ?: @"", item.subtitle ?: @"", item.section ?: @"", item.kind ?: @""].lowercaseString;
    return item;
}
@end

@interface FLEXingBrowserViewController : UITableViewController <UISearchBarDelegate>
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) NSArray<FLEXingBrowserItem *> *allItems;
@property (nonatomic, strong) NSArray<FLEXingBrowserItem *> *filteredItems;
@property (nonatomic, strong) NSArray<FLEXingBrowserItem *> *asyncGlobalItems;
@property (nonatomic, copy) NSString *query;
@property (nonatomic, assign) NSUInteger asyncSearchGeneration;
@end

@implementation FLEXingBrowserViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = @"FLEX 4 Beta";
        self.query = @"";
        self.asyncGlobalItems = @[];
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
    self.searchBar.placeholder = @"Search class, library, setting...";
    self.tableView.tableHeaderView = self.searchBar;

    // FLEXingFastVisualGlobalSearchPatchMarker: use subtitle cells like FLEX native panels.
    [self reloadItems];
}

- (void)reloadItems {
    NSMutableArray<FLEXingBrowserItem *> *items = [NSMutableArray array];
    NSString *bundleIdentifier = FLEXingCurrentBundleIdentifier();
    BOOL enabled = FLEXingIsBundleEnabled(bundleIdentifier);
    BOOL autoShow = FLEXingShouldAutoShowBundle(bundleIdentifier);
    BOOL globalAutoShow = FLEX4BetaGlobalAutoShowEnabled();
    NSString *adjustments = FLEXingAdjustmentsForBundle(bundleIdentifier);

    [items addObject:[FLEXingBrowserItem itemWithTitle:FLEXingDisplayNameForCurrentProcess() subtitle:bundleIdentifier.length ? bundleIdentifier : @"No bundle identifier" section:@"Current App" kind:@"info"]];
    [items addObject:[FLEXingBrowserItem itemWithTitle:(enabled ? @"Enabled: On" : @"Enabled: Off") subtitle:@"Tap to toggle FLEX for this app on next launch" section:@"Settings" kind:@"toggleEnabled"]];
    [items addObject:[FLEXingBrowserItem itemWithTitle:(autoShow ? @"Auto Show: On" : @"Auto Show: Off") subtitle:@"Tap to toggle automatic opening on next launch" section:@"Settings" kind:@"toggleAutoShow"]];
    [items addObject:[FLEXingBrowserItem itemWithTitle:@"Saved Adjustments" subtitle:(adjustments.length ? adjustments : @"None. Tap to edit saved text for this app.") section:@"Settings" kind:@"editAdjustments"]];

    NSArray *flex4OverriddenKeys = [NSUserDefaults.standardUserDefaults arrayForKey:@"FLEX4BetaOverriddenUserDefaultsKeys"] ?: @[];
    NSString *overrideSubtitle = flex4OverriddenKeys.count == 0
        ? @"No overridden values"
        : [NSString stringWithFormat:@"%lu overridden value%@. Tap to inspect/edit.", (unsigned long)flex4OverriddenKeys.count, flex4OverriddenKeys.count == 1 ? @"" : @"s"];
    [items addObject:[FLEXingBrowserItem itemWithTitle:@"Overrides" subtitle:overrideSubtitle section:@"FLEX 4 Beta" kind:@"overridesBucket"]];

    [items addObject:[FLEXingBrowserItem itemWithTitle:(globalAutoShow ? @"Default Auto Show: On" : @"Default Auto Show: Off") subtitle:@"Controls automatic opening for apps without a saved per-app Auto Show setting" section:@"FLEX 4 Beta" kind:@"toggleGlobalAutoShow"]];

    uint32_t imageCount = _dyld_image_count();
    for (uint32_t index = 0; index < imageCount; index++) {
        const char *imageName = _dyld_get_image_name(index);
        if (!imageName) {
            continue;
        }
        NSString *path = [NSString stringWithUTF8String:imageName];
        NSString *name = path.lastPathComponent.stringByDeletingPathExtension;
        if (name.length == 0) {
            name = path.lastPathComponent;
        }
        [items addObject:[FLEXingBrowserItem itemWithTitle:name subtitle:path section:@"Libraries" kind:@"library"]];
    }

    int classCount = objc_getClassList(NULL, 0);
    if (classCount > 0) {
        Class *classes = (Class *)calloc((NSUInteger)classCount, sizeof(Class));
        int actualCount = objc_getClassList(classes, classCount);
        NSMutableArray<NSString *> *classNames = [NSMutableArray arrayWithCapacity:(NSUInteger)actualCount];
        for (int index = 0; index < actualCount; index++) {
            const char *name = class_getName(classes[index]);
            if (name) {
                [classNames addObject:[NSString stringWithUTF8String:name]];
            }
        }
        free(classes);

        [classNames sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
        for (NSString *className in classNames) {
            [items addObject:[FLEXingBrowserItem itemWithTitle:className subtitle:@"Obj-C Class" section:@"Obj-C Classes" kind:@"class"]];
        }
    }

    self.allItems = items;
    [self applyFilter];
}

- (void)applyFilter {
    NSString *trimmed = [self.query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        self.filteredItems = self.allItems;
    } else {
        NSString *lower = trimmed.lowercaseString;
        NSMutableArray<FLEXingBrowserItem *> *matches = [NSMutableArray array];
        NSUInteger displayLimit = 400;

        for (FLEXingBrowserItem *item in self.allItems) {
            if ([(item.searchText ?: @"") containsString:lower]) {
                [matches addObject:item];
                if (matches.count >= displayLimit) { break; }
            }
        }

        if (matches.count < displayLimit) {
            for (FLEXingBrowserItem *item in self.asyncGlobalItems ?: @[]) {
                if ([(item.searchText ?: @"") containsString:lower]) {
                    [matches addObject:item];
                    if (matches.count >= displayLimit) { break; }
                }
            }
        }

        self.filteredItems = matches;
    }
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    NSMutableOrderedSet<NSString *> *sections = [NSMutableOrderedSet orderedSet];
    for (FLEXingBrowserItem *item in self.filteredItems) {
        [sections addObject:item.section ?: @""];
    }
    return sections.count;
}

- (NSString *)sectionTitleAtIndex:(NSInteger)sectionIndex {
    NSMutableOrderedSet<NSString *> *sections = [NSMutableOrderedSet orderedSet];
    for (FLEXingBrowserItem *item in self.filteredItems) {
        [sections addObject:item.section ?: @""];
    }
    if (sectionIndex < 0 || sectionIndex >= (NSInteger)sections.count) {
        return @"";
    }
    return sections[(NSUInteger)sectionIndex];
}

- (NSArray<FLEXingBrowserItem *> *)itemsForSection:(NSInteger)sectionIndex {
    NSString *section = [self sectionTitleAtIndex:sectionIndex];
    NSMutableArray<FLEXingBrowserItem *> *items = [NSMutableArray array];
    for (FLEXingBrowserItem *item in self.filteredItems) {
        if ([item.section isEqualToString:section]) {
            [items addObject:item];
        }
    }
    return items;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self itemsForSection:section].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return [self sectionTitleAtIndex:section];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"FLEXingCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"FLEXingCell"];
    }

    FLEXingBrowserItem *item = [self itemsForSection:indexPath.section][(NSUInteger)indexPath.row];

    cell.textLabel.text = item.title;
    cell.detailTextLabel.text = item.subtitle;
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.numberOfLines = 2;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;

    // FLEX4BetaImmediateDefaultsPatchMarker: highlight values changed directly from FLEX 4 Beta.
    if ([item.kind isEqualToString:@"userDefault"]) {
        NSString *key = nil;
        NSRange firstSpace = [item.title rangeOfString:@" "];
        if (firstSpace.location != NSNotFound && firstSpace.location + 1 < item.title.length) {
            key = [item.title substringFromIndex:firstSpace.location + 1];
        }

        NSArray *overriddenKeys = [NSUserDefaults.standardUserDefaults arrayForKey:@"FLEX4BetaOverriddenUserDefaultsKeys"] ?: @[];
        if (key.length > 0 && [overriddenKeys containsObject:key]) {
            cell.textLabel.textColor = UIColor.systemOrangeColor;
            cell.detailTextLabel.textColor = UIColor.systemOrangeColor;
        }
    }
    cell.accessoryType = ([item.kind isEqualToString:@"toggleEnabled"] || [item.kind isEqualToString:@"toggleAutoShow"] || [item.kind isEqualToString:@"toggleGlobalAutoShow"] || [item.kind isEqualToString:@"editAdjustments"] || [item.kind isEqualToString:@"overridesBucket"]) ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;

    BOOL runtimeRow = [item.kind isEqualToString:@"method"] || [item.kind isEqualToString:@"classMethod"] || [item.kind isEqualToString:@"property"] || [item.kind isEqualToString:@"ivar"] || [item.kind isEqualToString:@"userDefault"];
    if (runtimeRow) {
        cell.textLabel.font = [UIFont monospacedSystemFontOfSize:13.0 weight:UIFontWeightRegular];
        cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightRegular];
    } else {
        cell.textLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
    }

    return cell;
}


- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    FLEXingBrowserItem *item = [self itemsForSection:indexPath.section][(NSUInteger)indexPath.row];
    NSString *bundleIdentifier = FLEXingCurrentBundleIdentifier();
    BOOL enabled = FLEXingIsBundleEnabled(bundleIdentifier);
    BOOL autoShow = FLEXingShouldAutoShowBundle(bundleIdentifier);
    NSString *adjustments = FLEXingAdjustmentsForBundle(bundleIdentifier);

    if ([item.kind isEqualToString:@"toggleGlobalAutoShow"]) {
        BOOL nextGlobalAutoShow = !FLEX4BetaGlobalAutoShowEnabled();
        FLEX4BetaSaveGlobalAutoShowEnabled(nextGlobalAutoShow);
        [self reloadItems];
        return;
    }

    if ([item.kind isEqualToString:@"overridesBucket"]) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSMutableArray *overriddenKeys = [[defaults arrayForKey:@"FLEX4BetaOverriddenUserDefaultsKeys"] mutableCopy] ?: [NSMutableArray array];
        NSMutableDictionary *originalValues = [[defaults dictionaryForKey:@"FLEX4BetaOriginalUserDefaultsValues"] mutableCopy] ?: [NSMutableDictionary dictionary];

        if (overriddenKeys.count == 0) {
            UIAlertController *empty = [UIAlertController alertControllerWithTitle:@"Overrides" message:@"No overridden values yet." preferredStyle:UIAlertControllerStyleAlert];
            [empty addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:empty animated:YES completion:nil];
            return;
        }

        NSString *(^displayValue)(id) = ^NSString *(id value) {
            if (!value || value == (id)kCFNull) { return @"<not set>"; }
            if ([value isKindOfClass:NSNumber.class]) { return [value boolValue] ? @"1" : @"0"; }
            if ([value isKindOfClass:NSString.class]) { return (NSString *)value; }
            return [NSString stringWithFormat:@"%@", value];
        };

        void (^persistOverrideState)(void) = ^{
            [defaults setObject:overriddenKeys forKey:@"FLEX4BetaOverriddenUserDefaultsKeys"];
            [defaults setObject:originalValues forKey:@"FLEX4BetaOriginalUserDefaultsValues"];
            [defaults synchronize];
            [self reloadItems];
        };

        void (^resetKey)(NSString *) = ^(NSString *keyToReset) {
            if (keyToReset.length == 0) { return; }
            id originalValue = originalValues[keyToReset];
            if (originalValue) {
                [defaults setObject:originalValue forKey:keyToReset];
            } else {
                [defaults removeObjectForKey:keyToReset];
            }
            [overriddenKeys removeObject:keyToReset];
            [originalValues removeObjectForKey:keyToReset];
            persistOverrideState();
        };

        void (^setBoolOverride)(NSString *, BOOL) = ^(NSString *keyToSet, BOOL boolValue) {
            if (keyToSet.length == 0) { return; }
            if (![overriddenKeys containsObject:keyToSet]) {
                id originalValue = [defaults objectForKey:keyToSet];
                if (originalValue) { originalValues[keyToSet] = originalValue; }
                [overriddenKeys addObject:keyToSet];
            }
            [defaults setBool:boolValue forKey:keyToSet];
            persistOverrideState();
        };

        void (^showDetailForKey)(NSString *) = ^(NSString *keyToInspect) {
            id originalValue = originalValues[keyToInspect];
            id overrideValue = [defaults objectForKey:keyToInspect];
            NSString *message = [NSString stringWithFormat:@"Original: %@\nOverride: %@", displayValue(originalValue), displayValue(overrideValue)];
            UIAlertController *detail = [UIAlertController alertControllerWithTitle:keyToInspect message:message preferredStyle:UIAlertControllerStyleActionSheet];

            [detail addAction:[UIAlertAction actionWithTitle:@"Set True" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
                setBoolOverride(keyToInspect, YES);
            }]];
            [detail addAction:[UIAlertAction actionWithTitle:@"Set False" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
                setBoolOverride(keyToInspect, NO);
            }]];
            [detail addAction:[UIAlertAction actionWithTitle:@"Reset to Original" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
                resetKey(keyToInspect);
            }]];
            [detail addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
            detail.popoverPresentationController.sourceView = self.view;
            detail.popoverPresentationController.sourceRect = self.view.bounds;
            [self presentViewController:detail animated:YES completion:nil];
        };

        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Overrides" message:@"Select an override to inspect, change, or reset." preferredStyle:UIAlertControllerStyleActionSheet];

        NSUInteger visibleLimit = MIN((NSUInteger)overriddenKeys.count, (NSUInteger)24);
        for (NSUInteger index = 0; index < visibleLimit; index++) {
            NSString *keyToInspect = overriddenKeys[index];
            id originalValue = originalValues[keyToInspect];
            id overrideValue = [defaults objectForKey:keyToInspect];
            NSString *summary = [NSString stringWithFormat:@"%@  %@ → %@", keyToInspect, displayValue(originalValue), displayValue(overrideValue)];
            [sheet addAction:[UIAlertAction actionWithTitle:summary style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
                showDetailForKey(keyToInspect);
            }]];
        }

        if (overriddenKeys.count > visibleLimit) {
            [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"%lu more hidden. Use search to find the key.", (unsigned long)(overriddenKeys.count - visibleLimit)] style:UIAlertActionStyleDefault handler:nil]];
        }

        [sheet addAction:[UIAlertAction actionWithTitle:@"Reset All Overrides" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
            for (NSString *keyToReset in [overriddenKeys copy]) {
                id originalValue = originalValues[keyToReset];
                if (originalValue) {
                    [defaults setObject:originalValue forKey:keyToReset];
                } else {
                    [defaults removeObjectForKey:keyToReset];
                }
            }
            [defaults removeObjectForKey:@"FLEX4BetaOverriddenUserDefaultsKeys"];
            [defaults removeObjectForKey:@"FLEX4BetaOriginalUserDefaultsValues"];
            [defaults synchronize];
            [self reloadItems];
        }]];

        [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = self.view.bounds;
        [self presentViewController:sheet animated:YES completion:nil];
        return;
    }

    if ([item.kind isEqualToString:@"toggleEnabled"]) {
        BOOL nextEnabled = !enabled;
        FLEXingSaveCurrentAppSettings(nextEnabled, autoShow, adjustments);
        [self reloadItems];
        return;
    }

    if ([item.kind isEqualToString:@"toggleAutoShow"]) {
        BOOL nextAutoShow = !autoShow;
        FLEXingSaveCurrentAppSettings(enabled, nextAutoShow, adjustments);
        [self reloadItems];
        return;
    }

    if ([item.kind isEqualToString:@"editAdjustments"]) {
        UIAlertController *editor = [UIAlertController alertControllerWithTitle:@"Saved Adjustments" message:@"Stored for this app. Execution support can use this field later." preferredStyle:UIAlertControllerStyleAlert];
        [editor addTextFieldWithConfigurationHandler:^(UITextField *textField) {
            textField.placeholder = @"Adjustment text";
            textField.text = adjustments ?: @"";
        }];
        [editor addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [editor addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(UIAlertAction *saveAction) {
            NSString *text = editor.textFields.firstObject.text ?: @"";
            FLEXingSaveCurrentAppSettings(enabled, autoShow, text);
            [self reloadItems];
        }]];
        [self presentViewController:editor animated:YES completion:nil];
        return;
    }

    // Tap BOOL NSUserDefaults rows to toggle immediately, persist, and mark as overridden.
    if ([item.kind isEqualToString:@"userDefault"] && [item.title hasPrefix:@"BOOL "]) {
        NSString *key = [item.title substringFromIndex:5];
        if (key.length > 0) {
            NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
            NSMutableArray *overriddenKeys = [[defaults arrayForKey:@"FLEX4BetaOverriddenUserDefaultsKeys"] mutableCopy] ?: [NSMutableArray array];
            NSMutableDictionary *originalValues = [[defaults dictionaryForKey:@"FLEX4BetaOriginalUserDefaultsValues"] mutableCopy] ?: [NSMutableDictionary dictionary];

            if (![overriddenKeys containsObject:key]) {
                id originalValue = [defaults objectForKey:key];
                if (originalValue) {
                    originalValues[key] = originalValue;
                }
                [overriddenKeys addObject:key];
            }

            BOOL nextValue = ![defaults boolForKey:key];
            [defaults setBool:nextValue forKey:key];
            [defaults setObject:overriddenKeys forKey:@"FLEX4BetaOverriddenUserDefaultsKeys"];
            [defaults setObject:originalValues forKey:@"FLEX4BetaOriginalUserDefaultsValues"];
            [defaults synchronize];

            item.subtitle = nextValue ? @"1" : @"0";
            [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        }
        return;
    }
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.query = searchText ?: @"";
    self.asyncSearchGeneration++;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(flexingRunDeferredGlobalSearch) object:nil];

    NSString *trimmed = [self.query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length < 2) {
        self.asyncGlobalItems = @[];
    } else {
        [self performSelector:@selector(flexingRunDeferredGlobalSearch) withObject:nil afterDelay:0.25];
    }

    [self applyFilter];
}

- (void)flexingRunDeferredGlobalSearch {
    NSString *trimmed = [self.query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length < 2) {
        self.asyncGlobalItems = @[];
        [self applyFilter];
        return;
    }

    NSUInteger generation = self.asyncSearchGeneration;
    NSString *lower = trimmed.lowercaseString;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSMutableArray<FLEXingBrowserItem *> *matches = [NSMutableArray array];
            NSUInteger limit = 350;

            void (^addIfMatch)(NSString *, NSString *, NSString *, NSString *) = ^(NSString *title, NSString *subtitle, NSString *section, NSString *kind) {
                if (matches.count >= limit) { return; }
                NSString *searchText = [NSString stringWithFormat:@"%@ %@ %@ %@", title ?: @"", subtitle ?: @"", section ?: @"", kind ?: @""].lowercaseString;
                if ([searchText containsString:lower]) {
                    [matches addObject:[FLEXingBrowserItem itemWithTitle:title subtitle:subtitle section:section kind:kind]];
                }
            };

            NSDictionary *defaults = NSUserDefaults.standardUserDefaults.dictionaryRepresentation;
            for (NSString *key in [defaults.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)]) {
                if (matches.count >= limit) { break; }
                id value = defaults[key];
                NSString *displayType = value ? NSStringFromClass([value class]).uppercaseString : @"NIL";
                if ([value isKindOfClass:NSNumber.class]) {
                    const char *objCType = [(NSNumber *)value objCType];
                    NSString *type = objCType ? [NSString stringWithUTF8String:objCType] : @"";
                    displayType = ([type containsString:@"B"] || [type containsString:@"c"]) ? @"BOOL" : @"NUMBER";
                } else if ([value isKindOfClass:NSString.class]) {
                    displayType = @"STRING";
                } else if ([value isKindOfClass:NSArray.class]) {
                    displayType = @"ARRAY";
                } else if ([value isKindOfClass:NSDictionary.class]) {
                    displayType = @"DICTIONARY";
                }
                NSString *valueString = value ? [value description] : @"nil";
                if (valueString.length > 120) { valueString = [[valueString substringToIndex:120] stringByAppendingString:@"…"]; }
                addIfMatch([NSString stringWithFormat:@"%@ %@", displayType, key], valueString, @"Values / NSUserDefaults", @"userDefault");
            }

            int classCount = objc_getClassList(NULL, 0);
            if (classCount > 0 && matches.count < limit) {
                Class *classes = (Class *)calloc((NSUInteger)classCount, sizeof(Class));
                int actualCount = objc_getClassList(classes, classCount);
                for (int classIndex = 0; classIndex < actualCount && matches.count < limit; classIndex++) {
                    Class cls = classes[classIndex];
                    const char *classNameC = class_getName(cls);
                    if (!classNameC) { continue; }
                    NSString *className = [NSString stringWithUTF8String:classNameC];

                    unsigned int propertyCount = 0;
                    objc_property_t *properties = class_copyPropertyList(cls, &propertyCount);
                    for (unsigned int i = 0; i < propertyCount && matches.count < limit; i++) {
                        const char *propertyName = property_getName(properties[i]);
                        const char *attributes = property_getAttributes(properties[i]);
                        if (!propertyName) { continue; }
                        NSString *name = [NSString stringWithUTF8String:propertyName];
                        NSString *attrs = attributes ? [NSString stringWithUTF8String:attributes] : @"";
                        addIfMatch(name, attrs.length ? [NSString stringWithFormat:@"%@ • %@", className, attrs] : className, @"Properties", @"property");
                    }
                    if (properties) { free(properties); }

                    unsigned int ivarCount = 0;
                    Ivar *ivars = class_copyIvarList(cls, &ivarCount);
                    for (unsigned int i = 0; i < ivarCount && matches.count < limit; i++) {
                        const char *ivarName = ivar_getName(ivars[i]);
                        const char *ivarType = ivar_getTypeEncoding(ivars[i]);
                        if (!ivarName) { continue; }
                        NSString *name = [NSString stringWithUTF8String:ivarName];
                        NSString *encoding = ivarType ? [NSString stringWithUTF8String:ivarType] : @"";
                        addIfMatch(name, encoding.length ? [NSString stringWithFormat:@"%@ • %@", className, encoding] : className, @"Ivars", @"ivar");
                    }
                    if (ivars) { free(ivars); }

                    unsigned int methodCount = 0;
                    Method *methods = class_copyMethodList(cls, &methodCount);
                    for (unsigned int i = 0; i < methodCount && matches.count < limit; i++) {
                        SEL selector = method_getName(methods[i]);
                        if (!selector) { continue; }
                        const char *typeEncoding = method_getTypeEncoding(methods[i]);
                        NSString *selectorName = NSStringFromSelector(selector);
                        NSString *encoding = typeEncoding ? [NSString stringWithUTF8String:typeEncoding] : @"";
                        addIfMatch([NSString stringWithFormat:@"- %@", selectorName], encoding.length ? [NSString stringWithFormat:@"%@ • %@", className, encoding] : className, @"Obj-C Methods", @"method");
                    }
                    if (methods) { free(methods); }

                    Class metaClass = object_getClass(cls);
                    unsigned int classMethodCount = 0;
                    Method *classMethods = class_copyMethodList(metaClass, &classMethodCount);
                    for (unsigned int i = 0; i < classMethodCount && matches.count < limit; i++) {
                        SEL selector = method_getName(classMethods[i]);
                        if (!selector) { continue; }
                        const char *typeEncoding = method_getTypeEncoding(classMethods[i]);
                        NSString *selectorName = NSStringFromSelector(selector);
                        NSString *encoding = typeEncoding ? [NSString stringWithUTF8String:typeEncoding] : @"";
                        addIfMatch([NSString stringWithFormat:@"+ %@", selectorName], encoding.length ? [NSString stringWithFormat:@"%@ • %@", className, encoding] : className, @"Class Methods", @"classMethod");
                    }
                    if (classMethods) { free(classMethods); }
                }
                free(classes);
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation != self.asyncSearchGeneration) { return; }
                self.asyncGlobalItems = matches;
                [self applyFilter];
            });
        }
    });
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

@end

// FLEX4BetaForceOpenAppsPatchMarker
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
    FLEX4BetaSetForceOpenBundle(bundle, next);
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

// FLEX4BetaForceOpenLogsPatchMarker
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

static void FLEXingOpenPanelMenu(__kindof UITableViewController *host) {
    FLEXingBrowserViewController *browser = [[FLEXingBrowserViewController alloc] init];
    if (host.navigationController) {
        [host.navigationController pushViewController:browser animated:YES];
    } else {
        UINavigationController *navigationController = [[UINavigationController alloc] initWithRootViewController:browser];
        [(UIViewController *)host presentViewController:navigationController animated:YES completion:nil];
    }
}

// ─── FlexPatch 新模块启动（集中在此，%ctor 只调用一次，不影响 py 脚本锚点）────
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
    flexpatchRulesActive = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            FLEXingApplyDeferredRulesToViewTree(window);
        }
    });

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
    // FlexPatch 新版：FLEX 面板入口已由 FLEXingRuleBridge 统一注册（见 FLEXingBootstrapNewModules）。
    // 保留此函数供 py 构建脚本锚点使用，不再重复注册旧的 FLEXingBrowserViewController 入口。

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
    HBLogInfo(@"FLEXing: Registered FLEX 4 Beta, Force Open Apps, and Force Open Logs panel rows.");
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

    BOOL needsGesture = ![windowsWithGestures containsObject:self];
    BOOL isFLEXWindow = FLXWindowClass && [self isKindOfClass:FLXWindowClass()];
    BOOL isStatusBar  = [self isKindOfClass:[UIStatusBarWindow class]];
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

    if (needsGesture && !isFLEXWindow && !isStatusBar && manager && show) {
        [windowsWithGestures addObject:self];

        // Add 3-finger long-press gesture for apps without a status bar
        UILongPressGestureRecognizer *tap = [[UILongPressGestureRecognizer alloc] initWithTarget:manager action:show];
        tap.minimumPressDuration = .5;
        tap.numberOfTouchesRequired = 3;

        [self addGestureRecognizer:tap];
    }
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
    if (!isFLEXingManagerProcess() && [present isKindOfClass:%c(FLEXNavigationController)]) {
        // Enable half height sheet
        if ([self respondsToSelector:@selector(_presentsAtStandardHalfHeight)]) {
            self._presentsAtStandardHalfHeight = YES;
        } else {
            self._detents = @[[%c(_UISheetDetent) _mediumDetent], [%c(_UISheetDetent) _largeDetent]];
        }
        // Start fullscreen, 0 for half height
        self._indexOfCurrentDetent = 1;
        // Don't expand unless dragged up
        self._prefersScrollingExpandsToLargerDetentWhenScrolledToEdge = NO;
        // Don't dim first detent
        self._indexOfLastUndimmedDetent = 1;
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

%ctor {
    currentBundleIdentifier = NSBundle.mainBundle.bundleIdentifier ?: @"";

    // FLEX4BetaEarlyConstructorLogPatchMarker
    BOOL FLEX4BetaEarlyForceOpenSelected = FLEX4BetaIsForceOpenBundle(currentBundleIdentifier);
    if (FLEX4BetaEarlyForceOpenSelected) {
        NSString *earlyExecutable = NSProcessInfo.processInfo.arguments.firstObject ?: @"";
        NSString *earlyProcessName = NSProcessInfo.processInfo.processName ?: @"";
        NSString *earlyBundlePath = NSBundle.mainBundle.bundlePath ?: @"";
        NSString *earlyMainBundlePath = NSBundle.mainBundle.executablePath ?: @"";
        NSString *earlyDetail = [NSString stringWithFormat:@"constructor reached before guards. process=%@ executable=%@ bundlePath=%@ mainExecutable=%@", earlyProcessName, earlyExecutable, earlyBundlePath, earlyMainBundlePath];
        FLEX4BetaAppendForceOpenLaunchLog(currentBundleIdentifier, FLEXingDisplayNameForCurrentProcess(), @"Constructor Reached", earlyDetail);
    }

    // FLEX4BetaShareServiceGuardMarker
    // 分享扩展 / 分享面板宿主 / 系统 XPC 服务：立刻退出，不写 trace、不读共享偏好、
    // 不 dlopen libFLEX。Logos 的 %hook 在 %ctor 之前就装上了，但所有钩子都有
    // initialized / flexpatchRulesActive 门禁，这里先行返回即可保证进程内完全惰性。
    if (FLEX4BetaIsShareServiceProcess()) {
        return;
    }

    FLEXingTraceLaunch(@"ctor.reached",
        [NSString stringWithFormat:@"exec=%@ bundlePath=%@ mainExec=%@",
            NSProcessInfo.processInfo.arguments.firstObject ?: @"",
            NSBundle.mainBundle.bundlePath ?: @"",
            NSBundle.mainBundle.executablePath ?: @""]);

    if (isFLEXingManagerProcess()) {
        FLEXingTraceLaunch(@"skip.manager", @"FLEXingManager process; tweak intentionally inactive.");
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

    // 补丁（规则）与 FLEX UI 解耦：取消勾选「启用 FLEX」只关闭调试面板，
    // 只要「去广告 / Hook 规则」开着，该 App 的规则仍要安装并生效。
    BOOL currentBundleAllowsPatches =
        springBoardProcess || currentBundleForceOpen || FLEXingIsPatchesEnabled(currentBundleIdentifier);
    // 「启动广告备用跳过」是独立开关：用户可能只为某 App 打开它而关掉 FLEX UI
    // 与规则。此时下面这道门禁会直接 return，installer 根本不被调用，而 watcher
    // 位于 installForCurrentBundle 最开头——错过启动窗口等于功能完全不运行。
    BOOL currentBundleAllowsAdSkipFallback =
        FLEXingIsAdSkipFallbackEnabledForBundle(currentBundleIdentifier);

    FLEXingTraceLaunch(@"settings",
        [NSString stringWithFormat:@"prefs=%@ exists=%@ enabled=%@ patches=%@ forceOpen=%@ autoShow=%@ adSkipFallback=%@",
            FLEXingPreferencesPath(),
            [[NSFileManager defaultManager] fileExistsAtPath:FLEXingPreferencesPath()] ? @"YES" : @"NO",
            FLEXingIsBundleEnabled(currentBundleIdentifier) ? @"YES" : @"NO",
            FLEXingIsPatchesEnabled(currentBundleIdentifier) ? @"YES" : @"NO",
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

    if (handle || flexAlreadyLoaded()) {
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

            windowsWithGestures = [NSHashTable weakObjectsHashTable];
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
        flexpatchRulesActive = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            for (UIWindow *window in UIApplication.sharedApplication.windows) {
                FLEXingApplyDeferredRulesToViewTree(window);
            }
        });
        HBLogInfo(@"[FlexPatch] 未启用 FLEX UI，已按补丁开关安装规则（%@）", currentBundleIdentifier);
    }
}

%ctor {
#if TARGET_OS_SIMULATOR
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!isFLEXingManagerProcess() && initialized && manager && show) {
            [manager performSelector:show];
        }
    });
#endif
}

// ─── L2/L3 元素规则：视图进入父视图时匹配 class 并应用 ────────────────────────
// 之前 FLEXingViewEngine 只把 L2/L3 规则登记为 deferredRules，却没有触发点，
// 导致「隐藏元素 / 透明 / 移除交互」这类规则永远不生效。这里在 UIView 的
// didMoveToSuperview 上做一次廉价匹配（仅在目标 App 且存在规则时执行）。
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

// FLEX 窗口内每一个新入窗的视图都过一次轻量归一：只处理 UILabel / UITextField /
// UITextView / UIButton 自身（O(1)，不递归），把宿主 App 通过 UIAppearance 塞进来的
// 自定义字体换成同字号系统字体、把透明文字色换成统一主文字色。宿主 App 自己的
// 窗口一律直接 return，不改动任何东西。表格滚动时复用的新 cell 也会在这里被覆盖。
- (void)didMoveToWindow {
    %orig;

    // 热路径守卫：FLEX UI 还没载入时直接返回，不给宿主 App 的视图入窗
    // 增加任何额外开销（这个 hook 会作用在所有被注入的进程里）。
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
static void FLEXingInstallExplorerQuickAddHook(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class explorerClass = objc_getClass("FLEXExplorerViewController");
        if (!explorerClass) {
            HBLogInfo(@"[FlexPatch] FLEXExplorerViewController 未找到，跳过快捷添加按钮");
            return;
        }

        Method setter = class_getInstanceMethod(explorerClass, @selector(setSelectedView:));
        if (setter) {
            FLEXingOrigSetSelectedView = method_getImplementation(setter);
            method_setImplementation(setter, (IMP)FLEXingSetSelectedViewHook);
        }

        Method tapHandler = class_getInstanceMethod(explorerClass, NSSelectorFromString(@"handleSelectionTap:"));
        if (tapHandler) {
            FLEXingOrigHandleSelectionTap = method_getImplementation(tapHandler);
            method_setImplementation(tapHandler, (IMP)FLEXingHandleSelectionTapHook);
        }

        HBLogInfo(@"[FlexPatch] 已挂载 FLEX 视图选择器快捷添加按钮");
    });
}


