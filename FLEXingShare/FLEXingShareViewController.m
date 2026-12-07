//
//  FLEXingShareViewController.m
//  FLEXingShare
//

#import "FLEXingShareViewController.h"
#import "../Shared/FLEXingShareInbox.h"

@interface FLEXingShareViewController ()

@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *saveButton;
@property (nonatomic, strong) UIButton *cancelButton;
@property (nonatomic, strong) NSArray<NSItemProvider *> *providers;
@property (nonatomic, assign) BOOL saving;

@end

@implementation FLEXingShareViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.providers = [self collectProviders];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = @"分享到 FLEXing";
    titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    titleLabel.textColor = UIColor.labelColor;
    titleLabel.textAlignment = NSTextAlignmentCenter;
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *detailLabel = [[UILabel alloc] init];
    detailLabel.text = @"内容先存进分享收件箱，不会自动导入。打开 FLEXing → 「导入导出」→「分享收件箱」即可逐条预览导入。";
    detailLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    detailLabel.textColor = UIColor.secondaryLabelColor;
    detailLabel.numberOfLines = 0;
    detailLabel.textAlignment = NSTextAlignmentCenter;
    detailLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *listLabel = [[UILabel alloc] init];
    listLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    listLabel.textColor = UIColor.labelColor;
    listLabel.numberOfLines = 0;
    listLabel.translatesAutoresizingMaskIntoConstraints = NO;
    listLabel.backgroundColor = UIColor.secondarySystemBackgroundColor;
    listLabel.layer.cornerRadius = 12.0;
    listLabel.clipsToBounds = YES;
    listLabel.textAlignment = NSTextAlignmentLeft;

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.statusLabel.textColor = UIColor.secondaryLabelColor;
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;

    self.saveButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.saveButton setTitle:@"保存到收件箱" forState:UIControlStateNormal];
    self.saveButton.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    self.saveButton.backgroundColor = UIColor.systemBlueColor;
    [self.saveButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    self.saveButton.layer.cornerRadius = 12.0;
    self.saveButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.saveButton addTarget:self action:@selector(saveTapped) forControlEvents:UIControlEventTouchUpInside];

    self.cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.cancelButton setTitle:@"取消" forState:UIControlStateNormal];
    self.cancelButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    self.cancelButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.cancelButton addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        titleLabel, detailLabel, listLabel, self.statusLabel, self.saveButton, self.cancelButton
    ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:22.0 afterView:listLabel];
    [self.view addSubview:stack];

    CGFloat margin = 24.0;
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:-20.0],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:margin],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-margin],

        [listLabel.heightAnchor constraintGreaterThanOrEqualToConstant:64.0],
        [self.saveButton.heightAnchor constraintEqualToConstant:48.0],
        [self.cancelButton.heightAnchor constraintEqualToConstant:40.0],
    ]];

    // 内边距：label 里的文字需要留白。
    listLabel.text = [NSString stringWithFormat:@"\n%@\n", [self providerSummaryText]];
}

- (NSArray<NSItemProvider *> *)collectProviders {
    NSMutableArray<NSItemProvider *> *providers = [NSMutableArray array];
    for (NSExtensionItem *item in self.extensionContext.inputItems) {
        for (NSItemProvider *provider in item.attachments) {
            if (provider) [providers addObject:provider];
        }
    }
    return providers;
}

- (NSString *)providerSummaryText {
    if (self.providers.count == 0) {
        return @"没有收到可保存的内容。";
    }

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"共 %lu 项：", (unsigned long)self.providers.count]];
    NSUInteger index = 1;
    for (NSItemProvider *provider in self.providers) {
        NSString *name = provider.suggestedName;
        if (name.length == 0) {
            name = [provider hasItemConformingToTypeIdentifier:@"public.file-url"] ? @"文件" : @"内容";
        }
        [lines addObject:[NSString stringWithFormat:@"%lu. %@", (unsigned long)index++, name]];
        if (index > 8) {
            [lines addObject:@"…"];
            break;
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

#pragma mark - 保存

- (void)saveTapped {
    if (self.saving) return;

    if (self.providers.count == 0) {
        self.statusLabel.textColor = UIColor.systemRedColor;
        self.statusLabel.text = @"没有可保存的内容。";
        return;
    }

    self.saving = YES;
    self.saveButton.enabled = NO;
    self.cancelButton.enabled = NO;
    self.saveButton.alpha = 0.5;
    self.statusLabel.textColor = UIColor.secondaryLabelColor;
    self.statusLabel.text = @"正在保存…";

    [self processProviderAtIndex:0 saved:0 errors:[NSMutableArray array]];
}

- (void)processProviderAtIndex:(NSUInteger)index
                         saved:(NSUInteger)saved
                        errors:(NSMutableArray<NSString *> *)errors {
    if (index >= self.providers.count) {
        [self finishWithSaved:saved errors:errors];
        return;
    }

    NSItemProvider *provider = self.providers[index];
    __weak typeof(self) weakSelf = self;
    [self saveProvider:provider completion:^(BOOL ok, NSString *message) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSUInteger nextSaved = saved + (ok ? 1 : 0);
        if (!ok && message.length > 0) [errors addObject:message];
        [strongSelf processProviderAtIndex:index + 1 saved:nextSaved errors:errors];
    }];
}

- (void)saveProvider:(NSItemProvider *)provider
          completion:(void (^)(BOOL ok, NSString *message))completion {
    NSArray<NSString *> *fileTypes = @[@"public.file-url", @"public.image", @"public.movie", @"public.data"];
    for (NSString *type in fileTypes) {
        if (![provider hasItemConformingToTypeIdentifier:type]) continue;

        [provider loadFileRepresentationForTypeIdentifier:type
                                       completionHandler:^(NSURL *url, NSError *error) {
            NSError *storeError = nil;
            // 必须在回调内同步复制：loadFileRepresentation 给的是临时文件，
            // 回调返回后系统就会删掉它。
            BOOL ok = (url != nil) && FLEXingShareInboxStoreItemAtURL(url, &storeError);
            NSString *message = ok ? nil
                                   : (storeError.localizedDescription ?: error.localizedDescription ?: @"写入收件箱失败");
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(ok, message);
            });
        }];
        return;
    }

    if ([provider hasItemConformingToTypeIdentifier:@"public.plain-text"]) {
        [provider loadItemForTypeIdentifier:@"public.plain-text" options:nil
                          completionHandler:^(id<NSSecureCoding> item, NSError *error) {
            // 协议限定的 id 发不了 isKindOfClass:（NSSecureCoding 不含 NSObject 协议），
            // 先转成裸 id 再判定；block 参数类型必须保持原样，否则与系统声明不兼容。
            id rawItem = (id)item;
            NSString *text = [rawItem isKindOfClass:NSString.class] ? (NSString *)rawItem : nil;
            NSError *storeError = nil;
            BOOL ok = (text.length > 0) && FLEXingShareInboxStoreText(text, provider.suggestedName, &storeError);
            NSString *message = ok ? nil
                                   : (storeError.localizedDescription ?: error.localizedDescription ?: @"写入文本失败");
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(ok, message);
            });
        }];
        return;
    }

    if ([provider hasItemConformingToTypeIdentifier:@"public.url"]) {
        [provider loadItemForTypeIdentifier:@"public.url" options:nil
                          completionHandler:^(id<NSSecureCoding> item, NSError *error) {
            id rawItem = (id)item;
            NSString *string = nil;
            if ([rawItem isKindOfClass:NSURL.class]) {
                string = [(NSURL *)rawItem absoluteString];
            } else if ([rawItem isKindOfClass:NSString.class]) {
                string = (NSString *)rawItem;
            }
            NSError *storeError = nil;
            BOOL ok = (string.length > 0) && FLEXingShareInboxStoreText(string, @"分享链接.txt", &storeError);
            NSString *message = ok ? nil
                                   : (storeError.localizedDescription ?: error.localizedDescription ?: @"写入链接失败");
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(ok, message);
            });
        }];
        return;
    }

    completion(NO, [NSString stringWithFormat:@"不支持的内容类型：%@",
                    provider.registeredTypeIdentifiers.firstObject ?: @"未知"]);
}

- (void)finishWithSaved:(NSUInteger)saved errors:(NSArray<NSString *> *)errors {
    self.saving = NO;

    if (saved == 0) {
        self.saveButton.enabled = YES;
        self.saveButton.alpha = 1.0;
        self.cancelButton.enabled = YES;
        self.statusLabel.textColor = UIColor.systemRedColor;
        self.statusLabel.text = errors.count > 0
            ? [NSString stringWithFormat:@"保存失败：%@", [errors componentsJoinedByString:@"；"]]
            : @"保存失败：没有可写入的内容。";
        return;
    }

    self.statusLabel.textColor = UIColor.systemGreenColor;
    self.statusLabel.text = [NSString stringWithFormat:
        @"已保存 %lu 项。打开 FLEXing → 「导入导出」→「分享收件箱」导入。",
        (unsigned long)saved];

    // 留一点时间让用户看到结果，再收起扩展。
    [self performSelector:@selector(completeRequest) withObject:nil afterDelay:1.1];
}

- (void)completeRequest {
    [self.extensionContext completeRequestReturningItems:@[] completionHandler:nil];
}

- (void)cancelTapped {
    NSError *error = [NSError errorWithDomain:@"FLEXingShare"
                                         code:0
                                     userInfo:@{NSLocalizedDescriptionKey: @"用户取消分享"}];
    [self.extensionContext cancelRequestWithError:error];
}

@end
