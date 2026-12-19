//
//  FLEXingDataViewController.m
//  FLEXingManager
//

#import "FLEXingDataViewController.h"
#import "FLEXingDesignSystem.h"
#import "FLEXingImportPreviewViewController.h"
#import "FLEXingRuleExportViewController.h"
#import "FLEXingRuleExporter.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"
#import "../Shared/FLEXingShareInbox.h"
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

@interface FLEXingDataViewController () <UIDocumentPickerDelegate>
- (void)openShareInboxTapped;
- (void)importShareInboxItemAtPath:(NSString *)path;
@end

@implementation FLEXingDataViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"导入导出";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    // 副标题允许两行：默认 44pt 行高会把第二行裁掉并压到下一行上。
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64.0;

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];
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
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    [self.tableView reloadData];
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

/// 「用 FLEXing 打开」：系统把文件送进本 App（通常是容器的 Documents/Inbox），
/// 读取后直接复用文件导入的解析 → 预览链路。
- (void)importExternalFileAtURL:(NSURL *)url {
    if (!url.isFileURL) return;

    BOOL accessing = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (accessing) [url stopAccessingSecurityScopedResource];

    if (!data) {
        [self showAlert:@"读取失败"
                 message:[NSString stringWithFormat:@"无法读取「%@」。", url.lastPathComponent ?: @"文件"]];
        return;
    }
    [self reloadData];
    [self importJSONData:data sourceName:url.lastPathComponent ?: @"文件"];
}

- (void)importJSONData:(NSData *)data sourceName:(NSString *)sourceName {
    // 导出文件可能是 gzip（.json.gz）：按魔数自动识别并解压；不是 gzip 原样返回。
    NSError *gunzipError = nil;
    NSData *payload = FLEXingGunzipIfNeeded(data, &gunzipError);
    if (!payload) {
        [self showAlert:@"解压失败" message:gunzipError.localizedDescription ?: @"压缩文件损坏。"];
        return;
    }
    data = payload;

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

/// 把给定规则序列化为导出用 JSON（顶层数组，紧凑字段 + 不缩进，与导入端完全一致）；空数组返回 nil。
- (NSData *)exportJSONDataForRules:(NSArray<FLEXingRule *> *)rules error:(NSError **)outError {
    return FLEXingRuleExportJSONData(rules, outError);
}

/// 点击「导出本地规则」：先弹出范围选择页。
/// 默认「全部本地规则」；切到「仅指定 App」后可勾选一个或多个 App，只导出所选范围。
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
    picker.onExport = ^(NSArray<NSString *> * _Nullable bundleIDs,
                        NSString * _Nullable appName,
                        NSInteger count,
                        BOOL gzipCompressed) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        // 先收起选择页，再由本页调起分享面板，避免从正在 dismiss 的控制器上 present。
        [strongSelf dismissViewControllerAnimated:YES completion:^{
            [strongSelf exportRulesWithBundleIDs:bundleIDs
                                          appName:appName
                                   gzipCompressed:gzipCompressed];
        }];
    };

    UINavigationController *navigation =
        [[FLEXingNavigationController alloc] initWithRootViewController:picker];
    navigation.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:navigation animated:YES completion:nil];
}

/// bundleIDs == nil 表示导出全部（空串是「未知应用」分组，仍属于指定范围）。
/// 重新读磁盘取最新规则，按范围过滤后生成 JSON 文件并调起系统分享。
/// gzipCompressed = YES 时输出 .json.gz（导入端按魔数自动解压）。
- (void)exportRulesWithBundleIDs:(nullable NSArray<NSString *> *)bundleIDs
                         appName:(nullable NSString *)appName
                  gzipCompressed:(BOOL)gzipCompressed {
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    NSArray<FLEXingRule *> *allRules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
    NSArray<FLEXingRule *> *rules = allRules;
    if (bundleIDs) {
        NSSet<NSString *> *wanted = [NSSet setWithArray:bundleIDs];
        NSMutableArray<FLEXingRule *> *filtered = [NSMutableArray array];
        for (FLEXingRule *rule in allRules) {
            if ([wanted containsObject:(rule.bundleIdentifier ?: @"")]) [filtered addObject:rule];
        }
        rules = filtered; // 保持原有顺序，导出的 JSON 可原样再导入
        if (rules.count == 0) {
            [self showAlert:@"没有可导出的规则" message:@"所选 App 当前没有本地规则。"];
            return;
        }
    }

    NSError *error = nil;
    NSData *data = [self exportJSONDataForRules:rules error:&error];
    if (!data) {
        [self showAlert:@"导出失败" message:error.localizedDescription ?: @"序列化失败。"];
        return;
    }
    NSString *fileExtension = @"json";
    if (gzipCompressed) {
        NSData *compressed = FLEXingGzipCompress(data);
        if (!compressed) {
            [self showAlert:@"导出失败" message:@"gzip 压缩失败，请关闭压缩后重试。"];
            return;
        }
        data = compressed;
        fileExtension = @"json.gz";
    }

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyyMMdd-HHmm";
    NSString *stamp = [formatter stringFromDate:[NSDate date]];
    NSString *fileName;
    if (!bundleIDs) {
        fileName = [NSString stringWithFormat:@"FLEXingRules-%@.%@", stamp, fileExtension];
    } else if (bundleIDs.count == 1) {
        fileName = [NSString stringWithFormat:@"FLEXingRules-%@-%@.%@",
                    FLEXingExportFileSlug(appName, bundleIDs.firstObject), stamp, fileExtension];
    } else {
        fileName = [NSString stringWithFormat:@"FLEXingRules-%lu个应用-%@.%@",
                    (unsigned long)bundleIDs.count, stamp, fileExtension];
    }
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

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @"导入与导出";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"导入会先进入预览页，可逐条勾选后再写入；同 UUID 或同目标规则自动合并去重，并保留本地的启停与置顶状态。导出默认包含全部本地规则，也可多选指定 App 只导出它们的规则；导出为紧凑 JSON（省掉默认字段，导入端自动补齐，与原规则读回一致），也可在导出页开启 gzip 压缩（.json.gz，体积约 1/10，导入时自动解压）。导出后可选「系统分享面板」或「存储到文件」，系统面板点「更多」若在本机闪退，请改用「存储到文件」。其它 App 分享进来的内容会先落在「分享收件箱」。";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return 5;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"DataCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"DataCell"];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.textColor = UIColor.systemBlueColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.text = nil;

    if (indexPath.row == 0) {
        cell.textLabel.text = @"从剪贴板导入规则";
        cell.detailTextLabel.text = @"支持规则 JSON，也支持 Flex3 patches.plist 文本";
    } else if (indexPath.row == 1) {
        cell.textLabel.text = @"从文件导入规则";
        cell.detailTextLabel.text = @"选择 .json / .json.gz / .plist 规则文件";
    } else if (indexPath.row == 2) {
        cell.textLabel.text = @"导出本地规则（文件）";
        cell.detailTextLabel.text = @"默认导出全部，也可多选指定 App；可选 gzip 压缩";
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
                   || [extension isEqualToString:@"gz"]
                   || [extension isEqualToString:@"plist"]
                   || [extension isEqualToString:@"txt"];
    if (!importable) {
        FLEXingShowNotice(@"文件已保存",
                          [NSString stringWithFormat:@"这里只导入 .json / .json.gz / .plist 规则文件和 .txt 文本。\n\n文件位置：\n%@", path]);
        return;
    }

    // 复用文件导入同一条链路：读 → 解析（JSON / Flex3 plist）→ 预览页勾选写入。
    [self documentPicker:nil didPickDocumentsAtURLs:@[[NSURL fileURLWithPath:path]]];
}

#pragma mark - Utilities

- (void)showAlert:(NSString *)title message:(NSString *)message {
    FLEXingShowNotice(title, message);
}

@end
