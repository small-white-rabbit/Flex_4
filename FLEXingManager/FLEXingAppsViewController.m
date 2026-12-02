//
//  FLEXingAppsViewController.m
//  FLEXingManager
//

#import "FLEXingAppsViewController.h"
#import "FLEXingAppSettingsViewController.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/sysctl.h>

static NSString * const FLEXingShowSystemAppsKey = @"FLEXingPrefsShowSystemApps";

static NSString * const FLEXingApplicationsKey = @"Applications";
static NSString * const FLEXingEnabledKey = @"Enabled";
static NSString * const FLEXingAutoShowKey = @"AutoShow";
static NSString * const FLEXingAdjustmentsKey = @"Adjustments";
static NSString * const FLEXingUpdatedKey = @"Updated";
static NSString * const FLEXingAutoShowMigrationKey = @"AutoShowMigrationV2";

/// 开关自带 bundleIdentifier。用 row 当 tag 的写法在搜索/排序后会指向错误的行。
@interface FLEXingAppSwitch : UISwitch
@property (nonatomic, copy) NSString *bundleIdentifier;
@end

@implementation FLEXingAppSwitch
@end

@interface FLEXingAppsViewController () <UISearchResultsUpdating, UISearchBarDelegate>

@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, strong) UISwitch *systemSwitch;

@property (nonatomic, copy) NSString *query;
@property (nonatomic, assign) BOOL showSystemApps;
@property (nonatomic, assign) BOOL enabledOnlyMode;
@property (nonatomic, copy) NSArray<FLEXingAppInfo *> *allApplications;
@property (nonatomic, copy) NSArray<FLEXingAppInfo *> *visibleApplications;
@property (nonatomic, copy) NSSet<NSString *> *bundlesWithRules;
@property (nonatomic, strong) NSSet<NSString *> *runningBundleIdentifiers;

// 主线程内存快照，避免每次过滤都对磁盘做数百次同步读取。
@property (nonatomic, copy) NSDictionary *preferencesSnapshot;
@property (nonatomic, strong) dispatch_queue_t preferencesQueue;
@property (nonatomic, assign) NSUInteger scanGeneration;
@property (nonatomic, assign) NSUInteger reorderGeneration;
@property (nonatomic, assign) BOOL hasShownRestartNotice;

@end

@implementation FLEXingAppsViewController

- (instancetype)init {
    return [self initWithStyle:UITableViewStyleInsetGrouped];
}

- (instancetype)initWithStyle:(UITableViewStyle)style {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _query = @"";
        _showSystemApps = [NSUserDefaults.standardUserDefaults boolForKey:FLEXingShowSystemAppsKey];
        _allApplications = @[];
        _visibleApplications = @[];
        _preferencesSnapshot = @{};
        _preferencesQueue = dispatch_queue_create("com.roothide.flexpatch.apps", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"应用加载";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"搜索应用或 Bundle ID";
    self.searchController.searchBar.delegate = self;
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 每次出现都重新读盘：从应用详情页返回时，Enable/AutoShow 可能已被修改。
    [self loadPreferences];
}

- (void)loadPreferences {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.preferencesQueue, ^{
        // 目标 App 内通过 FLEX 新建的规则先拉回共享列表：这样“有规则但关了 FLEX”
        // 的应用仍会出现在已选择列表里，不会被误认为已取消选择。
        if ([FLEXingRuleStore importRulesFromApplicationContainers] == 0) {
            [[FLEXingRuleStore sharedStore] reloadFromDisk];
        }
        NSDictionary *snapshot = FLEXingLoadPreferences();
        NSDictionary *migrated = [FLEXingAppsViewController migratedPreferences:snapshot];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.preferencesSnapshot = migrated ?: @{};
            if (migrated && ![migrated isEqualToDictionary:snapshot]) {
                [strongSelf persistPreferences];
            }
            [strongSelf reloadApplications];
        });
    });
}

#pragma mark - Preference snapshot

/// 旧版设置页把首次勾选写成 AutoShow = NO，导致 FLEX 加载但不显示。
/// 升级时把「已启用但 AutoShow=NO」的条目统一抬成 YES，只做一次。
+ (NSDictionary *)migratedPreferences:(NSDictionary *)preferences {
    NSDictionary *source = preferences ?: @{};
    if ([source[FLEXingAutoShowMigrationKey] isKindOfClass:NSNumber.class]) {
        return source;
    }

    NSMutableDictionary *result = [source mutableCopy];
    NSDictionary *saved = source[FLEXingApplicationsKey];
    NSMutableDictionary *applications = [saved isKindOfClass:NSDictionary.class]
        ? [saved mutableCopy] : [NSMutableDictionary dictionary];

    for (NSString *bundleIdentifier in applications.allKeys) {
        NSDictionary *existing = applications[bundleIdentifier];
        if (![existing isKindOfClass:NSDictionary.class]) continue;

        NSNumber *enabled = existing[FLEXingEnabledKey];
        NSNumber *autoShow = existing[FLEXingAutoShowKey];
        BOOL wasEnabled = [enabled respondsToSelector:@selector(boolValue)] && enabled.boolValue;
        BOOL wasHidden = [autoShow respondsToSelector:@selector(boolValue)] && !autoShow.boolValue;
        if (wasEnabled && wasHidden) {
            NSMutableDictionary *settings = [existing mutableCopy];
            settings[FLEXingAutoShowKey] = @YES;
            applications[bundleIdentifier] = settings;
        }
    }

    result[FLEXingApplicationsKey] = applications;
    result[FLEXingAutoShowMigrationKey] = @YES;
    return result;
}

- (NSDictionary *)settingsForBundle:(NSString *)bundleIdentifier {
    NSDictionary *applications = self.preferencesSnapshot[FLEXingApplicationsKey];
    if (![applications isKindOfClass:NSDictionary.class]) return @{};
    NSDictionary *settings = applications[bundleIdentifier];
    return [settings isKindOfClass:NSDictionary.class] ? settings : @{};
}

- (BOOL)isBundleEnabled:(NSString *)bundleIdentifier {
    NSNumber *enabled = [self settingsForBundle:bundleIdentifier][FLEXingEnabledKey];
    return [enabled respondsToSelector:@selector(boolValue)] ? enabled.boolValue : NO;
}

- (BOOL)shouldAutoShowBundle:(NSString *)bundleIdentifier {
    NSNumber *autoShow = [self settingsForBundle:bundleIdentifier][FLEXingAutoShowKey];
    return [autoShow respondsToSelector:@selector(boolValue)] ? autoShow.boolValue : YES;
}

- (NSUInteger)enabledApplicationCount {
    NSUInteger count = 0;
    for (FLEXingAppInfo *application in self.allApplications) {
        if ([self isBundleEnabled:application.bundleIdentifier]) count += 1;
    }
    return count;
}

/// 只修改 Enabled/AutoShow/Updated，保留 PatchesEnabled、HookEngine 等 FlexPatch 配置。
- (void)writeSnapshotForBundle:(NSString *)bundleIdentifier
                       enabled:(BOOL)enabled
                      autoShow:(BOOL)autoShow {
    NSMutableDictionary *preferences = [self.preferencesSnapshot mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy] ?: [NSMutableDictionary dictionary];

    id existingSettings = applications[bundleIdentifier];
    NSMutableDictionary *settings = [existingSettings isKindOfClass:NSDictionary.class]
        ? [existingSettings mutableCopy] : [NSMutableDictionary dictionary];
    settings[FLEXingEnabledKey] = @(enabled);
    settings[FLEXingAutoShowKey] = @(autoShow);
    if (!settings[FLEXingAdjustmentsKey]) settings[FLEXingAdjustmentsKey] = @"";
    settings[FLEXingUpdatedKey] = @([[NSDate date] timeIntervalSince1970]);
    applications[bundleIdentifier] = settings;
    preferences[FLEXingApplicationsKey] = applications;
    self.preferencesSnapshot = preferences;
}

- (void)persistPreferences {
    NSDictionary *snapshot = [self.preferencesSnapshot copy] ?: @{};
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.preferencesQueue, ^{
        NSString *path = FLEXingPreferencesPath();
        NSString *directory = [path stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];

        BOOL saved = [snapshot writeToFile:path atomically:YES];
        if (saved) {
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
                                                 NULL, NULL, true);
        } else {
            NSLog(@"[FlexPatch] 保存偏好失败: %@", path);
        }

        NSDictionary *fresh = FLEXingLoadPreferences();
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.preferencesSnapshot = fresh.count ? fresh : snapshot;
            if (!saved) [strongSelf showSaveFailureNotice];
        });
    });
}

#pragma mark - Data

- (void)removeBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return;

    NSMutableDictionary *preferences = [self.preferencesSnapshot mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    [applications removeObjectForKey:bundleIdentifier];
    preferences[FLEXingApplicationsKey] = applications;
    self.preferencesSnapshot = preferences;

    NSMutableArray<FLEXingAppInfo *> *remaining = [NSMutableArray array];
    for (FLEXingAppInfo *application in self.allApplications) {
        if (![application.bundleIdentifier isEqualToString:bundleIdentifier]) {
            [remaining addObject:application];
        }
    }
    self.allApplications = remaining;

    [self applyFilter];
    [self persistPreferences];
}

/// 把 PatchesEnabled 写进内存快照，统一由 persistPreferences 落盘，
/// 避免「直接写盘 + 快照回写」两条路径互相覆盖。
- (void)writeSnapshotPatches:(BOOL)enabled forBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return;
    NSMutableDictionary *preferences = [self.preferencesSnapshot mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy] ?: [NSMutableDictionary dictionary];

    id existingSettings = applications[bundleIdentifier];
    NSMutableDictionary *settings = [existingSettings isKindOfClass:NSDictionary.class]
        ? [existingSettings mutableCopy] : [NSMutableDictionary dictionary];
    settings[@"PatchesEnabled"] = @(enabled);
    applications[bundleIdentifier] = settings;
    preferences[FLEXingApplicationsKey] = applications;
    self.preferencesSnapshot = preferences;
}

- (void)setEnabled:(BOOL)enabled forBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return;

    BOOL hasRules = [self.bundlesWithRules containsObject:bundleIdentifier];
    if (hasRules) {
        // 有规则时，列表开关只控制「去广告 / Hook 规则」；FLEX 面板保持原状态。
        // 这样关闭开关 = 停用补丁，而不是把 FLEX 和补丁一起关掉。
        [self writeSnapshotPatches:enabled forBundleIdentifier:bundleIdentifier];
        [self persistPreferences];
        [self applyFilter];
        return;
    }

    BOOL autoShow = [self settingsForBundle:bundleIdentifier].count > 0
        ? [self shouldAutoShowBundle:bundleIdentifier] : YES;
    [self writeSnapshotForBundle:bundleIdentifier enabled:enabled autoShow:autoShow];
    // 没有规则的应用：开启时一并打开补丁（让之后新建的规则可直接生效），
    // 关闭时补丁也关闭。
    [self writeSnapshotPatches:enabled forBundleIdentifier:bundleIdentifier];
    [self persistPreferences];

    if (enabled) [self maybeShowRestartNotice];
}

+ (NSArray<FLEXingAppInfo *> *)collectApplicationsWithPreferences:(NSDictionary *)preferences {
    NSMutableArray<FLEXingAppInfo *> *applications =
        [NSMutableArray arrayWithArray:[FLEXingAppEnumerator installedApplications] ?: @[]];

    NSDictionary *saved = preferences[FLEXingApplicationsKey];
    if ([saved isKindOfClass:NSDictionary.class]) {
        NSMutableSet<NSString *> *known = [NSMutableSet set];
        for (FLEXingAppInfo *application in applications) {
            if (application.bundleIdentifier.length) [known addObject:application.bundleIdentifier];
        }

        for (NSString *bundleIdentifier in saved) {
            if (![bundleIdentifier isKindOfClass:NSString.class] || bundleIdentifier.length == 0) continue;
            if ([known containsObject:bundleIdentifier]) continue;

            FLEXingAppInfo *application = [FLEXingAppInfo new];
            application.displayName = bundleIdentifier;
            application.bundleIdentifier = bundleIdentifier;
            application.systemApplication = [bundleIdentifier hasPrefix:@"com.apple."];
            application.userAdded = YES;
            [applications addObject:application];
        }
    }

    return applications;
}

- (void)reloadApplications {
    NSUInteger generation = ++self.scanGeneration;
    NSDictionary *preferences = [self.preferencesSnapshot copy] ?: @{};
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<FLEXingAppInfo *> *applications = [FLEXingAppsViewController collectApplicationsWithPreferences:preferences];
        NSSet<NSString *> *running = [FLEXingAppsViewController runningBundleIdentifiersFromApplications:applications];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || generation != strongSelf.scanGeneration) return;
            strongSelf.allApplications = applications;
            strongSelf.runningBundleIdentifiers = running;
            [strongSelf applyFilter];
        });
    });
}

+ (NSSet<NSString *> *)runningBundleIdentifiersFromApplications:(NSArray<FLEXingAppInfo *> *)applications {
    NSMutableSet<NSString *> *runningExecutables = [NSMutableSet set];

    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return [NSSet set];

    struct kinfo_proc *processes = malloc(size);
    if (!processes) return [NSSet set];

    if (sysctl(mib, 4, processes, &size, NULL, 0) == 0) {
        NSUInteger processCount = size / sizeof(struct kinfo_proc);
        for (NSUInteger index = 0; index < processCount; index++) {
            NSString *processName = [NSString stringWithUTF8String:processes[index].kp_proc.p_comm];
            if (processName.length > 0) [runningExecutables addObject:processName];
        }
    }
    free(processes);

    NSMutableSet<NSString *> *running = [NSMutableSet set];
    for (FLEXingAppInfo *application in applications) {
        NSString *bundleIdentifier = application.bundleIdentifier;
        NSString *executable = application.executableName;
        if (bundleIdentifier.length == 0 || executable.length == 0) continue;

        for (NSString *runningExecutable in runningExecutables) {
            BOOL exactMatch = [runningExecutable isEqualToString:executable];
            BOOL truncatedProcessMatch = runningExecutable.length >= 15 && [executable hasPrefix:runningExecutable];
            BOOL truncatedExecutableMatch = executable.length >= 15 && [runningExecutable hasPrefix:executable];
            if (exactMatch || truncatedProcessMatch || truncatedExecutableMatch) {
                [running addObject:bundleIdentifier];
                break;
            }
        }
    }
    return running;
}

- (void)applyFilter {
    NSString *needle = [self.query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;

    // 有规则的应用即使关闭了 FLEX 也保留在「已选择」列表里：补丁与 FLEX UI 相互独立，
    // 取消 FLEX 不应让整个应用从选择列表消失、连带看不到它的规则。
    NSMutableSet<NSString *> *bundlesWithRules = [NSMutableSet set];
    for (FLEXingRule *rule in [[FLEXingRuleStore sharedStore] allLocalRules]) {
        if (rule.bundleIdentifier.length > 0) [bundlesWithRules addObject:rule.bundleIdentifier];
    }
    self.bundlesWithRules = bundlesWithRules;

    NSMutableArray<FLEXingAppInfo *> *filtered = [NSMutableArray arrayWithCapacity:self.allApplications.count];
    for (FLEXingAppInfo *application in self.allApplications) {
        BOOL enabled = [self isBundleEnabled:application.bundleIdentifier];
        BOOL hasRules = [bundlesWithRules containsObject:application.bundleIdentifier ?: @""];

        if (!self.showSystemApps && application.isSystemApplication && !enabled && !hasRules) continue;
        if (self.enabledOnlyMode && !enabled && !hasRules) continue;

        if (needle.length > 0) {
            NSString *haystack = [NSString stringWithFormat:@"%@ %@",
                                  application.displayName ?: @"", application.bundleIdentifier ?: @""].lowercaseString;
            if (![haystack containsString:needle]) continue;
        }

        [filtered addObject:application];
    }

    NSMutableDictionary<NSString *, NSNumber *> *enabledByIdentifier = [NSMutableDictionary dictionaryWithCapacity:filtered.count];
    NSMutableDictionary<NSString *, NSNumber *> *updatedByIdentifier = [NSMutableDictionary dictionaryWithCapacity:filtered.count];
    for (FLEXingAppInfo *application in filtered) {
        NSString *identifier = application.bundleIdentifier ?: @"";
        NSDictionary *settings = [self settingsForBundle:identifier];
        NSNumber *enabled = settings[FLEXingEnabledKey];
        NSNumber *updated = settings[FLEXingUpdatedKey];
        BOOL isEnabled = [enabled respondsToSelector:@selector(boolValue)] ? enabled.boolValue : NO;
        // 排序按“已选择”而不是“已启用 FLEX”：有规则的应用同样算已选择。
        enabledByIdentifier[identifier] = @(isEnabled || [bundlesWithRules containsObject:identifier]);
        updatedByIdentifier[identifier] = @([updated respondsToSelector:@selector(doubleValue)] ? updated.doubleValue : 0.0);
    }

    self.visibleApplications = [filtered sortedArrayUsingComparator:^NSComparisonResult(FLEXingAppInfo *left, FLEXingAppInfo *right) {
        NSString *leftID = left.bundleIdentifier ?: @"";
        NSString *rightID = right.bundleIdentifier ?: @"";
        BOOL leftEnabled = [enabledByIdentifier[leftID] boolValue];
        BOOL rightEnabled = [enabledByIdentifier[rightID] boolValue];
        if (leftEnabled != rightEnabled) return leftEnabled ? NSOrderedAscending : NSOrderedDescending;

        double leftUpdated = [updatedByIdentifier[leftID] doubleValue];
        double rightUpdated = [updatedByIdentifier[rightID] doubleValue];
        if (leftUpdated != rightUpdated) return leftUpdated > rightUpdated ? NSOrderedAscending : NSOrderedDescending;

        return [(left.displayName ?: leftID) caseInsensitiveCompare:(right.displayName ?: rightID)];
    }];

    [self.tableView reloadData];
}

- (void)updateQuery:(NSString *)query {
    NSString *next = query ?: @"";
    if ([self.query isEqualToString:next]) return;
    self.query = next;
    [self applyFilter];
}

- (void)refreshSummaryRow {
    if (self.tableView.numberOfSections < 1 || [self.tableView numberOfRowsInSection:0] < 1) return;
    [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:0 inSection:0]]
                          withRowAnimation:UITableViewRowAnimationNone];
}

- (void)scheduleReorder {
    NSUInteger generation = ++self.reorderGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf.reorderGeneration) return;
        [strongSelf applyFilter];
    });
}

#pragma mark - Actions

- (void)systemSwitchChanged:(UISwitch *)sender {
    self.showSystemApps = sender.isOn;
    [NSUserDefaults.standardUserDefaults setBool:sender.isOn forKey:FLEXingShowSystemAppsKey];
    [self applyFilter];
}

- (void)appSwitchChanged:(FLEXingAppSwitch *)sender {
    if (sender.bundleIdentifier.length == 0) return;
    [self setEnabled:sender.isOn forBundleIdentifier:sender.bundleIdentifier];
    [self refreshSummaryRow];
    [self scheduleReorder];
}

- (void)promptForBundleIdentifier {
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
        NSString *bundleIdentifier = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (bundleIdentifier.length == 0) return;

        [self setEnabled:YES forBundleIdentifier:bundleIdentifier];

        FLEXingAppInfo *application = [FLEXingAppInfo new];
        application.displayName = bundleIdentifier;
        application.bundleIdentifier = bundleIdentifier;
        application.systemApplication = [bundleIdentifier hasPrefix:@"com.apple."];
        application.userAdded = YES;

        NSMutableArray<FLEXingAppInfo *> *applications = [self.allApplications mutableCopy];
        __block BOOL exists = NO;
        [applications enumerateObjectsUsingBlock:^(FLEXingAppInfo *existing, NSUInteger index, BOOL *stop) {
            if ([existing.bundleIdentifier isEqualToString:bundleIdentifier]) {
                exists = YES;
                *stop = YES;
            }
        }];
        if (!exists) {
            [applications addObject:application];
            self.allApplications = applications;
        }
        [self applyFilter];
        [self maybeShowRestartNotice];
    }]];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmDisableAll {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"关闭所有应用的 FLEX"
                                                                   message:@"FLEX 面板将停止在所有应用中加载；各应用的补丁仍按「去广告 / Hook 规则」开关生效。"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    [alert addAction:[UIAlertAction actionWithTitle:@"全部关闭" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSMutableDictionary *preferences = [self.preferencesSnapshot mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
        NSSet<NSString *> *hasRules = self.bundlesWithRules;
        for (NSString *bundleIdentifier in applications.allKeys) {
            id existingSettings = applications[bundleIdentifier];
            NSMutableDictionary *settings = [existingSettings isKindOfClass:NSDictionary.class]
                ? [existingSettings mutableCopy] : [NSMutableDictionary dictionary];
            settings[FLEXingEnabledKey] = @NO;
            // 关闭 FLEX 后，有规则的 App 保持补丁开启，让规则继续生效。
            settings[@"PatchesEnabled"] = @([hasRules containsObject:bundleIdentifier]);
            applications[bundleIdentifier] = settings;
        }
        preferences[FLEXingApplicationsKey] = applications;
        self.preferencesSnapshot = preferences;
        [self applyFilter];
        [self persistPreferences];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    alert.popoverPresentationController.sourceView = self.view;
    alert.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)maybeShowRestartNotice {
    if (self.hasShownRestartNotice) return;
    self.hasShownRestartNotice = YES;

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.view.window) return;

        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"需要重启应用"
                                                                       message:@"请从后台上划彻底退出目标应用，再重新打开，设置才会生效。仅切回前台不会重新加载 FLEX。\n\n重新打开后 FLEX 工具栏会自动显示；若未显示，可三指长按屏幕约 0.5 秒呼出。"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
        [strongSelf presentViewController:alert animated:YES completion:nil];
    });
}

- (void)showSaveFailureNotice {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"保存失败"
                                                                   message:@"无法写入偏好文件，设置不会生效。请确认越狱环境的偏好目录可写后重试。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - UISearchResultsUpdating / UISearchBarDelegate

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [self updateQuery:searchController.searchBar.text];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self updateQuery:searchText];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    [self updateQuery:@""];
    [searchBar resignFirstResponder];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 4 : (NSInteger)self.visibleApplications.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"应用选择";
    return self.enabledOnlyMode ? @"已选择应用" : @"选择应用";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != 0) {
        if (self.visibleApplications.count > 0) return nil;
        if (self.enabledOnlyMode) return @"当前没有已选择的应用。";
        return @"没有匹配的应用。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) return [self infoCellForRow:indexPath.row];

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ApplicationCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"ApplicationCell"];
    }

    FLEXingAppInfo *application = self.visibleApplications[(NSUInteger)indexPath.row];
    BOOL running = [self.runningBundleIdentifiers containsObject:application.bundleIdentifier];
    BOOL enabled = [self isBundleEnabled:application.bundleIdentifier];
    BOOL autoShow = [self shouldAutoShowBundle:application.bundleIdentifier];
    BOOL hasRules = [self.bundlesWithRules containsObject:application.bundleIdentifier ?: @""];
    BOOL patches = FLEXingIsPatchesEnabled(application.bundleIdentifier);

    cell.textLabel.text = application.displayName;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.numberOfLines = 1;

    // 开关语义：有规则时跟随「去广告 / Hook 规则」，没规则时才是 FLEX 选择开关。
    // 这样关掉 FLEX 面板不会让补丁一起失效。
    NSString *stateText;
    if (hasRules) {
        stateText = patches ? @" · 补丁已开启" : @" · 补丁已关闭";
        if (enabled) stateText = [stateText stringByAppendingString:@" · FLEX 开启"];
    } else {
        stateText = enabled
            ? (autoShow ? @" · FLEX 已启用" : @" · FLEX 已启用（不自动显示）")
            : @"";
    }
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%@%@", application.bundleIdentifier,
                                 running ? @" · 运行中" : @"",
                                 stateText];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = UITableViewCellAccessoryNone;

    FLEXingAppSwitch *toggle = [[FLEXingAppSwitch alloc] init];
    toggle.bundleIdentifier = application.bundleIdentifier;
    toggle.on = hasRules ? patches : enabled;
    [toggle addTarget:self action:@selector(appSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;

    return cell;
}

- (UITableViewCell *)infoCellForRow:(NSInteger)row {
    UITableViewCell *cell = [self.tableView dequeueReusableCellWithIdentifier:@"InfoCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"InfoCell"];
    }

    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;

    if (row == 0) {
        NSUInteger enabled = [self enabledApplicationCount];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (self.enabledOnlyMode) {
            cell.textLabel.text = @"返回全部应用";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"仅显示已启用的 %lu 个应用",
                                         (unsigned long)enabled];
        } else {
            cell.textLabel.text = @"已启用应用";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"共 %lu 个 · 已启用 %lu 个",
                                         (unsigned long)self.allApplications.count, (unsigned long)enabled];
        }
        return cell;
    }

    if (row == 1) {
        cell.textLabel.text = @"显示系统应用";
        if (!self.systemSwitch) {
            self.systemSwitch = [[UISwitch alloc] init];
            [self.systemSwitch addTarget:self action:@selector(systemSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        }
        self.systemSwitch.on = self.showSystemApps;
        cell.accessoryView = self.systemSwitch;
        return cell;
    }

    if (row == 2) {
        cell.textLabel.text = @"添加应用";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    cell.textLabel.text = @"全部关闭";
    cell.textLabel.textColor = UIColor.systemRedColor;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

#pragma mark - UITableViewDelegate

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            self.enabledOnlyMode = !self.enabledOnlyMode;
            [self applyFilter];
        } else if (indexPath.row == 2) {
            [self promptForBundleIdentifier];
        } else if (indexPath.row == 3) {
            [self confirmDisableAll];
        }
        return;
    }

    if (indexPath.row >= (NSInteger)self.visibleApplications.count) return;
    FLEXingAppInfo *application = self.visibleApplications[(NSUInteger)indexPath.row];
    BOOL running = [self.runningBundleIdentifiers containsObject:application.bundleIdentifier];

    NSDictionary *info = @{
        @"name": application.displayName ?: application.bundleIdentifier ?: @"App",
        @"bundleIdentifier": application.bundleIdentifier ?: @"",
        @"path": @"",
        @"executable": application.executableName ?: @""
    };
    FLEXingAppSettingsViewController *settings =
        [[FLEXingAppSettingsViewController alloc] initWithApplicationInfo:info running:running];
    [self.navigationController pushViewController:settings animated:YES];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != 1 || indexPath.row >= (NSInteger)self.visibleApplications.count) return NO;
    return self.visibleApplications[(NSUInteger)indexPath.row].userAdded;
}

- (NSString *)tableView:(UITableView *)tableView titleForDeleteConfirmationButtonForRowAtIndexPath:(NSIndexPath *)indexPath {
    return @"删除";
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete || indexPath.section != 1) return;
    if (indexPath.row >= (NSInteger)self.visibleApplications.count) return;
    FLEXingAppInfo *application = self.visibleApplications[(NSUInteger)indexPath.row];
    [self removeBundleIdentifier:application.bundleIdentifier];
}

@end
