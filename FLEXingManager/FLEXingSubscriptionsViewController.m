//
//  FLEXingSubscriptionsViewController.m
//  FLEXingManager
//

#import "FLEXingSubscriptionsViewController.h"
#import "FLEXingImportPreviewViewController.h"
#import "FLEXingRuleExportViewController.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Patches/FLEXingSubscriptionManager.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"
#import "../Shared/FLEXingShareInbox.h"
#import "../Shared/FLEXingNetBroker.h"
#import "../Shared/FLEXingNavigationController.h"

/// 把 App 名转成可安全用于文件名的片段：去掉路径分隔符与非法字符，保留中文。
/// 全部导出不使用它，文件名保持 FLEXingRules-日期.json 不变。
static NSString *FLEXingExportFileSlug(NSString *appName, NSString *bundleID) {
    NSString *raw = appName.length > 0 ? appName : (bundleID.length > 0 ? bundleID : @"App");
    NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\r\n\t "];
    NSString *slug = [[raw componentsSeparatedByCharactersInSet:invalid] componentsJoinedByString:@"-"];
    while ([slug containsString:@"--"]) {
        slug = [slug stringByReplacingOccurrencesOfString:@"--" withString:@"-"];
    }
    slug = [slug stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"-."]];
    if (slug.length > 40) slug = [slug substringToIndex:40];
    return slug.length > 0 ? slug : @"App";
}

static NSString *FLEXingSubscriptionIntervalText(NSTimeInterval interval) {
    if (interval <= 0) return @"已关闭";
    if (interval < 3600) return [NSString stringWithFormat:@"每 %ld 分钟", (long)MAX(1.0, interval / 60.0)];
    if (interval < 86400) return [NSString stringWithFormat:@"每 %ld 小时", (long)MAX(1.0, interval / 3600.0)];
    return [NSString stringWithFormat:@"每 %ld 天", (long)MAX(1.0, interval / 86400.0)];
}

/// 实时心跳检测的接收标记（SpringBoard 侧每 5 秒广播一次 Darwin 通知）。
static BOOL FLEXingSubscriptionHeartbeatReceived = NO;

static void FLEXingSubscriptionHeartbeatCallback(CFNotificationCenterRef center,
                                                 void *observer,
                                                 CFNotificationName name,
                                                 const void *object,
                                                 CFDictionaryRef userInfo) {
    FLEXingSubscriptionHeartbeatReceived = YES;
}

@interface FLEXingSubscriptionSwitch : UISwitch
@property (nonatomic, copy) NSString *subscriptionUUID;
@end

@implementation FLEXingSubscriptionSwitch
@end

@interface FLEXingSubscriptionsViewController () <UIDocumentPickerDelegate>

@property (nonatomic, copy) NSArray<FLEXingSubscription *> *subscriptions;
/// 订阅规则全局统计（生效 / 被本地覆盖 / 订阅间重复 / 停用）。
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *subscribedRuleStats;
/// subscriptionUUID → { total, effective, shadowed }。
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *subscriptionStats;
/// 正在拉取的订阅源 UUID（用于列表内显示「正在更新…」，不阻塞界面）。
@property (nonatomic, strong) NSMutableSet<NSString *> *fetchingSubscriptionUUIDs;
/// 「刷新全部订阅源」是否在运行。
@property (nonatomic) BOOL refreshingAll;

- (void)openShareInboxTapped;
- (void)importShareInboxItemAtPath:(NSString *)path;

@end

@implementation FLEXingSubscriptionsViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"导入导出";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                             target:self
                             action:@selector(addSubscriptionTapped)];

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];

    self.fetchingSubscriptionUUIDs = [NSMutableSet set];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadData];
}

- (void)pullToRefresh {
    [self reloadData];
    [self.refreshControl endRefreshing];
}

- (void)reloadData {
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    [store reloadFromDisk];
    self.subscriptions = [[FLEXingSubscriptionManager sharedManager] allSubscriptions] ?: @[];
    self.subscribedRuleStats = [store subscribedRuleStats];
    self.subscriptionStats = [store subscribedRuleStatsBySubscription];
    [self.tableView reloadData];
}

#pragma mark - Overview

- (void)refreshAllTapped {
    if (self.refreshingAll) return;
    if (self.subscriptions.count == 0) {
        [self showAlert:@"没有订阅源" message:@"先点击右上角 + 添加一个 HTTPS 规则源。"];
        return;
    }

    self.refreshingAll = YES;
    [self.tableView reloadData];

    __weak typeof(self) weakSelf = self;
    [[FLEXingSubscriptionManager sharedManager] fetchAllEnabledWithCompletion:^(NSInteger total, NSInteger failed) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf.fetchingSubscriptionUUIDs removeAllObjects];
        strongSelf.refreshingAll = NO;
        [strongSelf reloadData];
        NSString *message = [NSString stringWithFormat:@"本次拉取到 %ld 条规则%@。",
                             (long)total,
                             failed > 0 ? [NSString stringWithFormat:@"，%ld 个订阅源失败", (long)failed] : @""];
        [strongSelf showAlert:@"订阅刷新完成" message:message];
    }];
}

- (void)presentAutoRefreshIntervalOptions {
    NSTimeInterval current = [FLEXingSubscriptionManager autoRefreshInterval];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"自动刷新间隔"
                         message:@"App 回到前台时，距上次更新超过该间隔的订阅源会自动拉取。"
                  preferredStyle:UIAlertControllerStyleActionSheet];

    NSArray<NSNumber *> *intervals = @[@(0), @(6 * 3600), @(12 * 3600), @(24 * 3600), @(7 * 24 * 3600)];
    NSArray<NSString *> *titles = @[@"关闭自动刷新", @"每 6 小时", @"每 12 小时", @"每 24 小时（默认）", @"每 7 天"];
    __weak typeof(self) weakSelf = self;
    [intervals enumerateObjectsUsingBlock:^(NSNumber *value, NSUInteger index, BOOL *stop) {
        NSString *title = titles[index];
        if (fabs(value.doubleValue - current) < 1.0) {
            title = [title stringByAppendingString:@" ✓"];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [FLEXingSubscriptionManager setAutoRefreshInterval:value.doubleValue];
            [weakSelf reloadData];
        }]];
    }];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = self.view.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)presentNetworkBrokerDiagnostics {
    NSDictionary *info = FLEXingNetBrokerDiagnostics();
    NSDictionary *status = [info[@"serverStatus"] isKindOfClass:NSDictionary.class]
        ? info[@"serverStatus"] : @{};

    NSString *serverLine;
    if ([info[@"serverSeen"] boolValue]) {
        NSNumber *age = [status[@"age"] isKindOfClass:NSNumber.class] ? status[@"age"] : @0;
        NSString *pid = [status[@"pid"] isKindOfClass:NSNumber.class] ? [status[@"pid"] stringValue] : @"?";
        serverLine = [NSString stringWithFormat:@"已就绪（pid %@，心跳 %ld 秒前）",
                      pid, (long)MAX(0, age.doubleValue)];
    } else {
        serverLine = @"未检测到。通常是越狱没有把插件注入 SpringBoard，请注销或重启设备后再试。";
    }

    NSArray *directories = [info[@"directories"] isKindOfClass:NSArray.class]
        ? info[@"directories"] : @[];
    NSString *writable = [info[@"writableDirectory"] isKindOfClass:NSString.class]
        ? info[@"writableDirectory"] : @"";

    NSString *baseMessage = [NSString stringWithFormat:
        @"SpringBoard 代发：%@\n\n本 App 写入目录：%@\n\n候选目录：\n%@",
        serverLine,
        writable.length > 0 ? writable : @"（全部不可写）",
        [directories componentsJoinedByString:@"\n"]];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"网络代理诊断"
                                                                   message:baseMessage
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"检测实时心跳"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf listenForBrokerHeartbeat];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)listenForBrokerHeartbeat {
    FLEXingSubscriptionHeartbeatReceived = NO;
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(center, NULL, FLEXingSubscriptionHeartbeatCallback,
                                    (__bridge CFStringRef)FLEXingNetBrokerHeartbeatNotification,
                                    NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CFNotificationCenterRemoveObserver(center, NULL,
                                           (__bridge CFStringRef)FLEXingNetBrokerHeartbeatNotification,
                                           NULL);
        BOOL received = FLEXingSubscriptionHeartbeatReceived;
        [weakSelf showAlert:(received ? @"SpringBoard 已加载插件" : @"未收到实时心跳")
                    message:(received
                        ? @"插件正在 SpringBoard 中运行。如果仍没有 server.status.json，说明是共享目录写入被沙盒拒绝，请把该结果告诉我。"
                        : @"6 秒内没有收到插件心跳，说明插件没有在 SpringBoard 里运行（注入或过滤器问题），与网络无关。")];
    });
}

#pragma mark - Subscriptions

- (void)addSubscriptionTapped {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"添加订阅源"
                         message:@"请输入 HTTPS 规则源 URL 和显示名称。支持 GitHub Blob / Raw 链接，会自动转换为原始文件地址。"
                  preferredStyle:UIAlertControllerStyleAlert];

    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"https://example.com/rules.json";
        textField.keyboardType = UIKeyboardTypeURL;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"订阅源名称（可选）";
    }];

    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        NSString *url = [alert.textFields[0].text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *name = [alert.textFields[1].text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (![url hasPrefix:@"https://"]) {
            [strongSelf showAlert:@"URL 无效" message:@"订阅源必须使用 HTTPS。"];
            return;
        }
        if (name.length == 0) name = url.lastPathComponent;

        FLEXingSubscription *subscription = [FLEXingSubscription subscriptionWithName:name url:url];
        [[FLEXingSubscriptionManager sharedManager] addSubscription:subscription];
        [strongSelf.fetchingSubscriptionUUIDs addObject:subscription.subscriptionUUID];
        [strongSelf reloadData];

        [[FLEXingSubscriptionManager sharedManager] fetchSubscription:subscription
                                                           completion:^(NSInteger count, NSError *error) {
            __strong typeof(weakSelf) innerSelf = weakSelf;
            [innerSelf.fetchingSubscriptionUUIDs removeObject:subscription.subscriptionUUID];
            [innerSelf reloadData];
            if (error) {
                [innerSelf showAlert:@"拉取失败" message:error.localizedDescription];
            }
        }];
    }]];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)refreshSubscription:(FLEXingSubscription *)subscription {
    if ([self.fetchingSubscriptionUUIDs containsObject:subscription.subscriptionUUID]) return;
    [self.fetchingSubscriptionUUIDs addObject:subscription.subscriptionUUID];
    [self.tableView reloadData];

    __weak typeof(self) weakSelf = self;
    [[FLEXingSubscriptionManager sharedManager] fetchSubscription:subscription
                                                       completion:^(NSInteger count, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf.fetchingSubscriptionUUIDs removeObject:subscription.subscriptionUUID];
        [strongSelf reloadData];
        if (error) [strongSelf showAlert:@"拉取失败" message:error.localizedDescription];
    }];
}

- (void)deleteSubscription:(FLEXingSubscription *)subscription {
    [[FLEXingSubscriptionManager sharedManager] removeSubscriptionWithUUID:subscription.subscriptionUUID];
    [self reloadData];
}

- (void)toggleSubscription:(FLEXingSubscriptionSwitch *)sender {
    for (FLEXingSubscription *subscription in self.subscriptions) {
        if (![subscription.subscriptionUUID isEqualToString:sender.subscriptionUUID]) continue;
        FLEXingSubscription *updated = [subscription copy];
        updated.enabled = sender.isOn;
        [[FLEXingSubscriptionManager sharedManager] updateSubscription:updated];
        break;
    }
    // 停用订阅源会让它的规则全部变成「未生效」，统计与列表需要同步刷新。
    [self reloadData];
}

#pragma mark - Import / Export

- (void)importFromPasteboardTapped {
    NSString *text = UIPasteboard.generalPasteboard.string;
    if (text.length == 0) {
        [self showAlert:@"剪贴板为空" message:@"先复制规则 JSON（数组或 {\"rules\": [...]}）再试。"];
        return;
    }
    [self importJSONData:[text dataUsingEncoding:NSUTF8StringEncoding] sourceName:@"剪贴板"];
}

- (void)importFromFileTapped {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.json", @"public.text", @"public.data"]
                       inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;

    BOOL accessing = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (accessing) [url stopAccessingSecurityScopedResource];

    if (!data) {
        [self showAlert:@"读取失败" message:@"无法读取所选文件。"];
        return;
    }
    [self importJSONData:data sourceName:url.lastPathComponent ?: @"文件"];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    // 用户取消，无需提示。
}

- (void)importJSONData:(NSData *)data sourceName:(NSString *)sourceName {
    NSError *error = nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if (!json) {
        // 不是 JSON 时尝试按 Flex3 patches.plist 解析（同一个导入入口）。
        NSUInteger flex3Skipped = 0;
        NSArray<FLEXingRule *> *flex3Rules =
            [FLEXingRuleStore rulesFromFlex3PlistData:data skipped:&flex3Skipped];
        if (flex3Rules.count > 0) {
            FLEXingImportPreviewViewController *preview =
                [[FLEXingImportPreviewViewController alloc] initWithRules:flex3Rules
                                                               sourceName:@"Flex3 补丁"
                                                             skippedCount:flex3Skipped];
            [self.navigationController pushViewController:preview animated:YES];
            return;
        }
        [self showAlert:@"解析失败"
                 message:@"内容既不是规则 JSON，也不是 Flex3 patches.plist。"];
        return;
    }

    NSArray *rawRules = nil;
    if ([json isKindOfClass:NSArray.class]) {
        rawRules = json;
    } else if ([json isKindOfClass:NSDictionary.class] && [json[@"rules"] isKindOfClass:NSArray.class]) {
        rawRules = json[@"rules"];
    } else if ([json isKindOfClass:NSDictionary.class]) {
        rawRules = @[json];
    }

    if (!rawRules) {
        [self showAlert:@"格式不支持" message:@"需要规则数组、单个规则对象，或 {\"rules\": [...]}。"];
        return;
    }

    NSMutableArray<FLEXingRule *> *imported = [NSMutableArray array];
    NSUInteger skipped = 0;
    for (id item in rawRules) {
        if (![item isKindOfClass:NSDictionary.class]) {
            skipped++;
            continue;
        }
        FLEXingRule *rule = [FLEXingRule fromDictionary:item];
        if (!rule || rule.bundleIdentifier.length == 0) {
            skipped++;
            continue;
        }
        rule.source = FLEXingRuleSourceLocal;
        rule.subscriptionUUID = nil;
        [imported addObject:rule];
    }

    if (imported.count == 0) {
        [self showAlert:@"没有可导入的规则"
                 message:[NSString stringWithFormat:@"%@ 中没有包含 bundleIdentifier 的规则（跳过 %lu 条）。",
                          sourceName, (unsigned long)skipped]];
        return;
    }

    // 先进入预览页逐条确认，再由预览页统一合并写入，避免导入即覆盖。
    FLEXingImportPreviewViewController *preview =
        [[FLEXingImportPreviewViewController alloc] initWithRules:imported
                                                       sourceName:sourceName
                                                     skippedCount:skipped];
    [self.navigationController pushViewController:preview animated:YES];
}

/// 把给定规则序列化为 JSON（顶层数组，结构与导入端完全一致）；空数组返回 nil。
- (NSData *)exportJSONDataForRules:(NSArray<FLEXingRule *> *)rules error:(NSError **)outError {
    if (rules.count == 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"FLEXingRuleExport"
                                           code:1
                                       userInfo:@{NSLocalizedDescriptionKey: @"所选范围内没有可导出的本地规则。"}];
        }
        return nil;
    }

    NSMutableArray *dictionaries = [NSMutableArray arrayWithCapacity:rules.count];
    for (FLEXingRule *rule in rules) {
        [dictionaries addObject:[rule toDictionary]];
    }

    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dictionaries
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&error];
    if (!data && outError) *outError = error;
    return data;
}

/// 点击「导出本地规则」：先弹出范围选择页。
/// 默认「全部本地规则」；切到「仅指定 App」并点选一个 App 后，只导出该 App 的规则。
- (void)exportRulesAsFile {
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    NSArray<FLEXingRule *> *rules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
    if (rules.count == 0) {
        [self showAlert:@"没有规则" message:@"当前没有可导出的本地规则。"];
        return;
    }

    FLEXingRuleExportViewController *picker =
        [[FLEXingRuleExportViewController alloc] initWithLocalRules:rules];
    __weak typeof(self) weakSelf = self;
    picker.onExport = ^(NSString * _Nullable bundleID, NSString * _Nullable appName, NSInteger count) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        // 先收起选择页，再由本页调起分享面板，避免从正在 dismiss 的控制器上 present。
        [strongSelf dismissViewControllerAnimated:YES completion:^{
            [strongSelf exportRulesWithBundleID:bundleID appName:appName];
        }];
    };

    UINavigationController *navigation =
        [[FLEXingNavigationController alloc] initWithRootViewController:picker];
    navigation.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:navigation animated:YES completion:nil];
}

/// bundleID == nil 表示导出全部（空串是「未知应用」分组，仍属于指定范围）。
/// 重新读磁盘取最新规则，按范围过滤后生成 JSON 文件并调起系统分享。
- (void)exportRulesWithBundleID:(nullable NSString *)bundleID appName:(nullable NSString *)appName {
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    NSArray<FLEXingRule *> *allRules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
    NSArray<FLEXingRule *> *rules = allRules;
    if (bundleID) {
        NSMutableArray<FLEXingRule *> *filtered = [NSMutableArray array];
        for (FLEXingRule *rule in allRules) {
            if ([(rule.bundleIdentifier ?: @"") isEqualToString:bundleID]) [filtered addObject:rule];
        }
        rules = filtered; // 保持原有顺序，导出的 JSON 可原样再导入
    }

    NSError *error = nil;
    NSData *data = [self exportJSONDataForRules:rules error:&error];
    if (!data) {
        [self showAlert:@"导出失败" message:error.localizedDescription ?: @"序列化失败。"];
        return;
    }

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyyMMdd-HHmm";
    NSString *stamp = [formatter stringFromDate:[NSDate date]];
    NSString *fileName = (bundleID != nil)
        ? [NSString stringWithFormat:@"FLEXingRules-%@-%@.json",
           FLEXingExportFileSlug(appName, bundleID), stamp]
        : [NSString stringWithFormat:@"FLEXingRules-%@.json", stamp];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:fileName];

    if (![data writeToFile:path atomically:YES]) {
        [self showAlert:@"导出失败" message:@"无法写入临时文件。"];
        return;
    }

    NSURL *fileURL = [NSURL fileURLWithPath:path];
    // 统一走分享出口：系统面板（微信 / QQ / AirDrop）+「存储到文件」+ 取消，
    // 系统面板那一层（尤其「更多」）在本机上不稳，所以必须留一条不经过它的通道。
    FLEXingPresentShareMenu(self, self.view, @[fileURL], nil, @"导出本地规则", ^{
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    });
}

- (void)copyRulesToPasteboard {
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    NSArray<FLEXingRule *> *rules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
    if (rules.count == 0) {
        [self showAlert:@"没有规则" message:@"当前没有可导出的本地规则。"];
        return;
    }
    NSError *error = nil;
    NSData *data = [self exportJSONDataForRules:rules error:&error];
    if (!data) {
        [self showAlert:@"导出失败" message:error.localizedDescription ?: @"序列化失败。"];
        return;
    }
    UIPasteboard.generalPasteboard.string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    [self showAlert:@"已复制到剪贴板"
             message:[NSString stringWithFormat:@"已导出 %lu 条本地规则，可粘贴保存或分享。",
                      (unsigned long)rules.count]];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"概览";
        case 1: return @"订阅源";
        case 2: return @"导入与导出";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 1) {
        return @"订阅源必须是 HTTPS。列表顺序就是合并优先级：越靠上越高，冲突时取第一条，其余灰显；本地规则始终高于全部订阅。点订阅源可调整优先级，优先级改动在目标 App 下次启动时生效。App 回到前台时会按上方「自动刷新间隔」自动更新过期订阅。";
    }
    if (section == 2) {
        return @"导入会先进入预览页，可逐条勾选后再写入；同 UUID 或同目标规则自动合并去重，并保留本地的启停与置顶状态。导出默认包含全部本地规则，也可只导出指定 App 的规则；导出后可选「系统分享面板」或「存储到文件」，系统面板点「更多」若在本机闪退，请改用「存储到文件」。其它 App 分享进来的内容会先落在「分享收件箱」。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 4;
    if (section == 1) return self.subscriptions.count > 0 ? (NSInteger)self.subscriptions.count : 1;
    if (section == 2) return 5;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"SubscriptionCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"SubscriptionCell"];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;
    cell.textLabel.numberOfLines = 1;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            NSArray<FLEXingRule *> *localRules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
            NSArray<FLEXingRule *> *subscribedRules = [[FLEXingRuleStore sharedStore] allSubscribedRules] ?: @[];
            NSDictionary<NSString *, NSNumber *> *stats = self.subscribedRuleStats ?: @{};
            NSInteger stopped = [stats[@"sourceDisabled"] integerValue] + [stats[@"ruleDisabled"] integerValue];
            cell.textLabel.text = @"规则统计";
            cell.detailTextLabel.text = [NSString stringWithFormat:
                @"本地 %lu 条 · 订阅 %lu 条\n订阅生效 %ld · 被本地覆盖 %ld · 订阅间重复 %ld · 停用 %ld",
                (unsigned long)localRules.count,
                (unsigned long)subscribedRules.count,
                (long)[stats[@"effective"] integerValue],
                (long)[stats[@"shadowedByLocal"] integerValue],
                (long)[stats[@"shadowedByDuplicate"] integerValue],
                (long)stopped];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"刷新全部订阅源";
            cell.textLabel.textColor = self.refreshingAll ? UIColor.secondaryLabelColor : UIColor.systemBlueColor;
            cell.detailTextLabel.text = self.refreshingAll ? @"正在更新…" : @"逐个拉取已启用的订阅源";
        } else if (indexPath.row == 2) {
            cell.textLabel.text = @"自动刷新间隔";
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · App 回到前台时触发",
                                         FLEXingSubscriptionIntervalText([FLEXingSubscriptionManager autoRefreshInterval])];
        } else {
            cell.textLabel.text = @"网络代理诊断";
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.detailTextLabel.text = @"检查 SpringBoard 代发是否就绪";
        }
        return cell;
    }

    if (indexPath.section == 1) {
        if (self.subscriptions.count == 0) {
            cell.textLabel.text = @"暂无订阅源";
            cell.detailTextLabel.text = @"点击右上角 + 添加 HTTPS 规则源";
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }

        FLEXingSubscription *subscription = self.subscriptions[(NSUInteger)indexPath.row];
        cell.textLabel.text = subscription.name;

        BOOL fetching = [self.fetchingSubscriptionUUIDs containsObject:subscription.subscriptionUUID];
        NSString *fetchState = fetching
            ? @"正在更新…"
            : (subscription.lastFetchedAt.length > 0
                ? [NSString stringWithFormat:@"更新于 %@", subscription.lastFetchedAt]
                : @"未拉取");
        NSString *errorPart = (!fetching && subscription.lastError.length > 0)
            ? [NSString stringWithFormat:@" · ⚠ %@", subscription.lastError] : @"";
        NSDictionary<NSString *, NSNumber *> *subStats =
            self.subscriptionStats[subscription.subscriptionUUID ?: @""];
        NSString *effectPart = subStats
            ? [NSString stringWithFormat:@" · 生效 %ld/%ld",
               (long)[subStats[@"effective"] integerValue],
               (long)[subStats[@"total"] integerValue]]
            : @"";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %ld 条规则%@ · %@%@",
                                     subscription.urlString, (long)subscription.ruleCount,
                                     effectPart, fetchState, errorPart];
        cell.detailTextLabel.textColor = (!fetching && subscription.lastError.length > 0)
            ? UIColor.systemRedColor : UIColor.secondaryLabelColor;

        FLEXingSubscriptionSwitch *toggle = [[FLEXingSubscriptionSwitch alloc] init];
        toggle.subscriptionUUID = subscription.subscriptionUUID;
        toggle.on = subscription.enabled;
        [toggle addTarget:self action:@selector(toggleSubscription:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }

    cell.detailTextLabel.text = nil;
    cell.textLabel.textColor = UIColor.systemBlueColor;
    if (indexPath.row == 0) {
        cell.textLabel.text = @"从剪贴板导入规则";
        cell.detailTextLabel.text = @"支持规则 JSON，也支持 Flex3 patches.plist 文本";
    } else if (indexPath.row == 1) {
        cell.textLabel.text = @"从文件导入规则";
        cell.detailTextLabel.text = @"选择 .json / .plist 规则文件";
    } else if (indexPath.row == 2) {
        cell.textLabel.text = @"导出本地规则（文件）";
        cell.detailTextLabel.text = @"默认导出全部，也可只导出指定 App 的规则";
    } else if (indexPath.row == 3) {
        cell.textLabel.text = @"复制规则 JSON 到剪贴板";
        cell.detailTextLabel.text = @"复制全部本地规则，适合直接粘贴到聊天或文本编辑";
    } else {
        NSUInteger inboxCount = FLEXingShareInboxItemCount();
        cell.textLabel.text = inboxCount > 0
            ? [NSString stringWithFormat:@"分享收件箱（%lu 个文件）", (unsigned long)inboxCount]
            : @"分享收件箱";
        cell.detailTextLabel.text = inboxCount > 0
            ? @"点开选择文件，逐条预览后导入"
            : @"其它 App 里「分享 → 更多 → 分享到 FLEXing」的内容会出现在这里";
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0) {
        if (indexPath.row == 1) [self refreshAllTapped];
        else if (indexPath.row == 2) [self presentAutoRefreshIntervalOptions];
        else if (indexPath.row == 3) [self presentNetworkBrokerDiagnostics];
        return;
    }

    if (indexPath.section == 1) {
        if (self.subscriptions.count == 0) return;
        FLEXingSubscription *subscription = self.subscriptions[(NSUInteger)indexPath.row];
        [self presentSubscriptionActions:subscription];
        return;
    }

    if (indexPath.row == 0) [self importFromPasteboardTapped];
    else if (indexPath.row == 1) [self importFromFileTapped];
    else if (indexPath.row == 2) [self exportRulesAsFile];
    else if (indexPath.row == 3) [self copyRulesToPasteboard];
    else [self openShareInboxTapped];
}

#pragma mark - 分享收件箱（分享扩展写入）

- (void)openShareInboxTapped {
    NSArray<NSDictionary *> *items = FLEXingShareInboxItems();
    if (items.count == 0) {
        FLEXingShowNotice(@"分享收件箱是空的",
                          @"在相册 / 文件 / 其它 App 里点「分享」→「更多」→「分享到 FLEXing」，"
                          @"内容就会存到这里，再从这里逐条导入。");
        return;
    }

    NSString *title = [NSString stringWithFormat:@"分享收件箱（%lu 个文件）", (unsigned long)items.count];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title
                                                                   message:@"选择要导入的文件"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    NSUInteger limit = MIN(items.count, 8);
    for (NSUInteger index = 0; index < limit; index++) {
        NSDictionary *item = items[index];
        NSString *name = item[@"name"] ?: @"";
        long long size = [item[@"size"] longLongValue];
        NSString *sizeText = [NSByteCountFormatter stringFromByteCount:size
                                                            countStyle:NSByteCountFormatterCountStyleFile];
        NSString *rowTitle = [NSString stringWithFormat:@"%@ · %@", name, sizeText];
        [sheet addAction:[UIAlertAction actionWithTitle:rowTitle
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [self importShareInboxItemAtPath:item[@"path"]];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"清除全部收件箱"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        FLEXingShowConfirm(@"清除分享收件箱",
                           @"收件箱里的文件会全部删除，已导入的规则不受影响。",
                           @"清除", @"取消", YES, ^{
            NSUInteger removed = FLEXingShareInboxClearAll();
            [self reloadData];
            FLEXingShowNotice(@"已清除", [NSString stringWithFormat:@"删除了 %lu 个文件。", (unsigned long)removed]);
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)importShareInboxItemAtPath:(NSString *)path {
    if (path.length == 0) return;

    NSString *extension = path.pathExtension.lowercaseString;
    BOOL importable = [extension isEqualToString:@"json"]
                   || [extension isEqualToString:@"plist"]
                   || [extension isEqualToString:@"txt"];
    if (!importable) {
        FLEXingShowNotice(@"文件已保存",
                          [NSString stringWithFormat:@"这里只导入 .json / .plist 规则文件和 .txt 文本。\n\n文件位置：\n%@", path]);
        return;
    }

    // 复用文件导入同一条链路：读 → 解析（JSON / Flex3 plist）→ 预览页勾选写入。
    [self documentPicker:nil didPickDocumentsAtURLs:@[[NSURL fileURLWithPath:path]]];
}

- (void)moveSubscription:(FLEXingSubscription *)subscription offset:(NSInteger)offset {
    BOOL moved = [[FLEXingSubscriptionManager sharedManager]
        moveSubscriptionWithUUID:subscription.subscriptionUUID byOffset:offset];
    [self reloadData];
    if (!moved) return;
    [self showAlert:@"优先级已调整"
             message:@"列表越靠上优先级越高。冲突规则会在目标 App 下次启动时按新顺序合并，其余规则不受影响。"];
}

- (void)presentSubscriptionActions:(FLEXingSubscription *)subscription {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:subscription.name
                         message:subscription.urlString
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"刷新" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf refreshSubscription:subscription];
    }]];

    NSUInteger index = NSNotFound;
    for (NSUInteger i = 0; i < self.subscriptions.count; i++) {
        if ([self.subscriptions[i].subscriptionUUID isEqualToString:subscription.subscriptionUUID]) {
            index = i;
            break;
        }
    }
    if (index != NSNotFound && index > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"提高优先级（上移）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [weakSelf moveSubscription:subscription offset:-1];
        }]];
    }
    if (index != NSNotFound && index + 1 < self.subscriptions.count) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"降低优先级（下移）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [weakSelf moveSubscription:subscription offset:1];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"删除订阅源" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [weakSelf deleteSubscription:subscription];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != 1 || self.subscriptions.count == 0) return nil;

    FLEXingSubscription *subscription = self.subscriptions[(NSUInteger)indexPath.row];

    UIContextualAction *deleteAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        [self deleteSubscription:subscription];
        completionHandler(YES);
    }];

    UIContextualAction *refreshAction = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:@"刷新"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        [self refreshSubscription:subscription];
        completionHandler(YES);
    }];
    refreshAction.backgroundColor = UIColor.systemBlueColor;

    return [UISwipeActionsConfiguration configurationWithActions:@[deleteAction, refreshAction]];
}

#pragma mark - Utilities

- (void)showAlert:(NSString *)title message:(NSString *)message {
    FLEXingShowNotice(title, message);
}

@end
