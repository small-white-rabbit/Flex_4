//
//  FLEXingAppsViewController.m
//  FLEXingManager
//

#import "FLEXingAppsViewController.h"
#import "FLEXingAppSettingsViewController.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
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

- (void)setEnabled:(BOOL)enabled forBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return;

    BOOL autoShow = [self settingsForBundle:bundleIdentifier].count > 0
        ? [self shouldAutoShowBundle:bundleIdentifier] : YES;
    [self writeSnapshotForBundle:bundleIdentifier enabled:enabled autoShow:autoShow];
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

    NSMutableArray<FLEXingAppInfo *> *filtered = [NSMutableArray arrayWithCapacity:self.allApplications.count];
    for (FLEXingAppInfo *application in self.allApplications) {
        BOOL enabled = [self isBundleEnabled:application.bundleIdentifier];

        if (!self.showSystemApps && application.isSystemApplication && !enabled) continue;
        if (self.enabledOnlyMode && !enabled) continue;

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
        enabledByIdentifier[identifier] = @([enabled respondsToSelector:@selector(boolValue)] ? enabled.boolValue : NO);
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
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"关闭所有应用"
                                                                   message:@"FLEX 将停止在所有应用中加载，直到你重新勾选为止。"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    [alert addAction:[UIAlertAction actionWithTitle:@"全部关闭" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSMutableDictionary *preferences = [self.preferencesSnapshot mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
        for (NSString *bundleIdentifier in applications.allKeys) {
            id existingSettings = applications[bundleIdentifier];
    NSMutableDictionary *settings = [existingSettings isKindOfClass:NSDictionary.class]
        ? [existingSettings mutableCopy] : [NSMutableDictionary dictionary];
            settings[FLEXingEnabledKey] = @NO;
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
    if (section == 0) return @"应用加载白名单";
    return self.enabledOnlyMode ? @"已启用应用" : @"选择应用";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"仅在你勾选的应用中加载 FLEX。勾选后请从后台上划彻底退出目标应用并重新打开，仅切回前台不会生效。";
    }
    if (self.enabledOnlyMode) {
        if (self.visibleApplications.count == 0) {
            return self.query.length > 0
                ? @"搜索词没有匹配到任何已启用的应用。"
                : @"当前没有已启用的应用。点顶部「返回全部应用」去勾选。";
        }
        return @"这里只列出已启用的应用，直接关闭开关即可取消。";
    }
    if (self.visibleApplications.count == 0) {
        return @"没有匹配的应用。可点「添加应用」直接输入 Bundle ID。";
    }
    return @"已启用与最近操作的应用自动排在最前。点应用可配置启动方式与 FlexPatch 规则；左滑可删除手动添加的条目。";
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

    cell.textLabel.text = application.displayName;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%@%@", application.bundleIdentifier,
                                 running ? @" · 运行中" : @"",
                                 enabled ? (autoShow ? @" · 已启用" : @" · 已启用（不自动显示）") : @""];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = UITableViewCellAccessoryNone;

    FLEXingAppSwitch *toggle = [[FLEXingAppSwitch alloc] init];
    toggle.bundleIdentifier = application.bundleIdentifier;
    toggle.on = enabled;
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
            cell.detailTextLabel.text = [NSString stringWithFormat:@"共 %lu 个应用 · 已启用 %lu 个 · 点开可快速取消",
                                         (unsigned long)self.allApplications.count, (unsigned long)enabled];
        }
        return cell;
    }

    if (row == 1) {
        cell.textLabel.text = @"显示系统应用";
        cell.detailTextLabel.text = @"包含 SpringBoard 与系统内置应用";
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
        cell.detailTextLabel.text = @"手动输入 Bundle ID";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    cell.textLabel.text = @"全部关闭";
    cell.detailTextLabel.text = @"在所有应用中停用 FLEX";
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
