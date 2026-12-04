//
//  FLEXingHomeViewController.m
//  FLEXingManager
//

#import "FLEXingHomeViewController.h"
#import "FLEXingAppsViewController.h"
#import "FLEXingAppSettingsViewController.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Patches/FLEXingRuleStore.h"
#import <CoreFoundation/CoreFoundation.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <sys/stat.h>

static NSString * const FLEXingHomeCellIdentifier = @"FLEXingHomeCell";

// ─── 应用名 / 补丁开关 ─────────────────────────────────────────────────────────

static NSString *FLEXingHomeAppDisplayName(NSString *bundleIdentifier) {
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

    NSBundle *bundle = [NSBundle bundleWithIdentifier:bundleIdentifier];
    NSString *name = bundle.localizedInfoDictionary[@"CFBundleDisplayName"]
        ?: bundle.infoDictionary[@"CFBundleDisplayName"];
    return [name isKindOfClass:NSString.class] && name.length > 0 ? name : bundleIdentifier;
}

/// 写入目标 App 的「去广告 / Hook 规则」开关，并广播给注入侧。
static BOOL FLEXingHomeSetPatchesEnabled(NSString *bundleIdentifier, BOOL enabled) {
    if (bundleIdentifier.length == 0) return NO;

    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences()
        ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *applications = [preferences[@"Applications"] mutableCopy]
        ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *settings = [applications[bundleIdentifier] isKindOfClass:NSDictionary.class]
        ? [applications[bundleIdentifier] mutableCopy]
        : [NSMutableDictionary dictionary];
    settings[@"PatchesEnabled"] = @(enabled);
    applications[bundleIdentifier] = settings;
    preferences[@"Applications"] = applications;

    NSString *path = FLEXingPreferencesPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL saved = [preferences writeToFile:path atomically:YES];
    if (saved) {
        chmod(path.fileSystemRepresentation, 0666);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
                                             NULL, NULL, true);
    }
    return saved;
}

/// 从 .app 目录里的传统 PNG 图标文件读图；资源目录（Assets.car）型应用会读不到。
static UIImage *FLEXingIconFromBundlePath(NSString *bundlePath) {
    if (bundlePath.length == 0) return nil;

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    if ([info isKindOfClass:NSDictionary.class]) {
        NSDictionary *icons = info[@"CFBundleIcons"];
        if (![icons isKindOfClass:NSDictionary.class]) icons = info[@"CFBundleIcons~ipad"];
        if ([icons isKindOfClass:NSDictionary.class]) {
            NSDictionary *primary = icons[@"CFBundlePrimaryIcon"];
            if ([primary isKindOfClass:NSDictionary.class]) {
                NSArray *files = primary[@"CFBundleIconFiles"];
                if ([files isKindOfClass:NSArray.class]) [names addObjectsFromArray:files];
                NSString *iconName = primary[@"CFBundleIconName"];
                if ([iconName isKindOfClass:NSString.class]) [names addObject:iconName];
            }
        }
        NSString *legacy = info[@"CFBundleIconFile"];
        if ([legacy isKindOfClass:NSString.class] && legacy.length > 0) [names addObject:legacy];
    }
    [names addObjectsFromArray:@[@"AppIcon60x60", @"AppIcon76x76", @"Icon-60", @"Icon", @"AppIcon"]];

    NSFileManager *manager = [NSFileManager defaultManager];
    NSArray<NSString *> *suffixes = @[@"@3x.png", @"@2x.png", @".png"];
    for (NSString *name in names) {
        if (![name isKindOfClass:NSString.class] || name.length == 0) continue;
        NSString *base = name;
        if ([base.pathExtension.lowercaseString isEqualToString:@"png"]) {
            base = base.stringByDeletingPathExtension;
        }
        for (NSString *suffix in suffixes) {
            NSString *path = [bundlePath stringByAppendingPathComponent:[base stringByAppendingString:suffix]];
            if ([manager fileExistsAtPath:path]) {
                UIImage *image = [UIImage imageWithContentsOfFile:path];
                if (image) return image;
            }
        }
    }
    return nil;
}

/// 从 Assets.car 资源目录里按常见图标名取图（纯资源目录型 App 没有独立 PNG 文件）。
static UIImage *FLEXingIconFromBundleAssets(NSString *bundlePath) {
    if (bundlePath.length == 0) return nil;
    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
    if (!bundle) return nil;

    NSArray<NSString *> *candidates = @[
        @"AppIcon60x60", @"AppIcon76x76", @"AppIcon",
        @"AppIcon60x60@2x", @"AppIcon60x60@3x",
    ];
    for (NSString *name in candidates) {
        UIImage *image = [UIImage imageNamed:name
                                    inBundle:bundle
               compatibleWithTraitCollection:nil];
        if (image) return image;
    }
    return nil;
}

/// LSApplicationProxy 的 iconDataForVariant:，不依赖 App 自身进程能否读图标资源。
static UIImage *FLEXingIconFromProxyData(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (!proxyClass) return nil;
    id proxy = [proxyClass performSelector:@selector(applicationProxyForIdentifier:)
                                withObject:bundleIdentifier];
    if (!proxy) return nil;

    // iconDataForVariant: 0 通常是默认样式；部分系统还会有 1/2/3（深色/着色）。
    SEL variantSelector = NSSelectorFromString(@"iconDataForVariant:");
    if ([proxy respondsToSelector:variantSelector]) {
        typedef id (*IconDataFunction)(id, SEL, unsigned int);
        IconDataFunction function = (IconDataFunction)[proxy methodForSelector:variantSelector];
        for (unsigned int variant = 0; variant <= 3; variant++) {
            id result = function(proxy, variantSelector, variant);
            if ([result isKindOfClass:NSData.class] && ((NSData *)result).length > 0) {
                UIImage *image = [UIImage imageWithData:(NSData *)result];
                if (image) return image;
            }
        }
    }

    SEL optionsSelector = NSSelectorFromString(@"iconDataForVariant:withOptions:");
    if ([proxy respondsToSelector:optionsSelector]) {
        typedef id (*IconDataOptionsFunction)(id, SEL, unsigned int, id);
        IconDataOptionsFunction function = (IconDataOptionsFunction)[proxy methodForSelector:optionsSelector];
        for (unsigned int variant = 0; variant <= 3; variant++) {
            id result = function(proxy, optionsSelector, variant, nil);
            if ([result isKindOfClass:NSData.class] && ((NSData *)result).length > 0) {
                UIImage *image = [UIImage imageWithData:(NSData *)result];
                if (image) return image;
            }
        }
    }
    return nil;
}

/// 把图标缩到固定尺寸并切圆角，避免真图标撑满 cell 的 imageView 显得拥挤。
static UIImage *FLEXingRoundedIcon(UIImage *image, CGFloat side) {
    if (!image) return nil;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGRect rect = CGRectMake(0, 0, side, side);
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:side * 0.22];
        [path addClip];
        [image drawInRect:rect];
    }];
}

/// 图标实在取不到时，用应用名首字生成中性灰底占位图，避免出现突兀的蓝色色块。
static UIImage *FLEXingInitialIcon(NSString *name, CGFloat side) {
    NSString *initial = name.length > 0
        ? [[name substringToIndex:1] uppercaseString] : @"?";

    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGRect rect = CGRectMake(0, 0, side, side);
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                            cornerRadius:side * 0.22];
        [UIColor.tertiarySystemFillColor setFill];
        [path fill];

        NSDictionary<NSAttributedStringKey, id> *attributes = @{
            NSFontAttributeName: [UIFont systemFontOfSize:side * 0.42 weight:UIFontWeightSemibold],
            NSForegroundColorAttributeName: UIColor.secondaryLabelColor,
        };
        CGSize textSize = [initial sizeWithAttributes:attributes];
        [initial drawAtPoint:CGPointMake((side - textSize.width) / 2.0,
                                         (side - textSize.height) / 2.0)
              withAttributes:attributes];
    }];
}

/// SpringBoardServices 的图标接口，兼容资源目录型应用（Assets.car）。
static UIImage *FLEXingSpringBoardIcon(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;

    static void *handle = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
                        RTLD_LAZY);
    });
    if (!handle) return nil;

    typedef CFTypeRef (*IconFunction)(CFStringRef);
    IconFunction function = (IconFunction)dlsym(handle, "SBSCopyIconImagePNGDataForDisplayIdentifier");
    if (!function) return nil;

    CFTypeRef data = function((__bridge CFStringRef)bundleIdentifier);
    if (!data) return nil;
    if (CFGetTypeID(data) != CFDataGetTypeID()) {
        CFRelease(data);
        return nil;
    }
    NSData *pngData = (__bridge_transfer NSData *)data;
    return [UIImage imageWithData:pngData];
}

#pragma mark - 状态卡片

@interface FLEXingHomeStatusView : UIView
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *applicationValueLabel;
@property (nonatomic, strong) UILabel *ruleValueLabel;
@property (nonatomic, strong) UILabel *enabledValueLabel;
@property (nonatomic, strong) UILabel *subscriptionValueLabel;
+ (UILabel *)valueLabel;
+ (UIView *)tileWithValue:(UILabel *)valueLabel caption:(NSString *)caption;
- (void)updateWithApplicationCount:(NSUInteger)applicationCount
                         ruleCount:(NSUInteger)ruleCount
                  enabledRuleCount:(NSUInteger)enabledRuleCount
                   subscriptionCount:(NSUInteger)subscriptionCount;
@end

@implementation FLEXingHomeStatusView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;

        UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
        card.translatesAutoresizingMaskIntoConstraints = NO;
        card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        card.layer.cornerRadius = 14.0;
        [self addSubview:card];

        UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        titleLabel.text = @"运行状态";
        titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        titleLabel.textColor = UIColor.labelColor;
        [card addSubview:titleLabel];

        self.statusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
        self.statusLabel.text = @"● 配置已就绪";
        self.statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        self.statusLabel.textColor = UIColor.systemGreenColor;
        // 放在「运行状态」后面，和标题同一行垂直居中。
        [card addSubview:self.statusLabel];

        self.applicationValueLabel = [FLEXingHomeStatusView valueLabel];
        self.ruleValueLabel = [FLEXingHomeStatusView valueLabel];
        self.enabledValueLabel = [FLEXingHomeStatusView valueLabel];
        self.subscriptionValueLabel = [FLEXingHomeStatusView valueLabel];

        UIStackView *metrics = [[UIStackView alloc] initWithArrangedSubviews:@[
            [FLEXingHomeStatusView tileWithValue:self.applicationValueLabel caption:@"已启用 App"],
            [FLEXingHomeStatusView tileWithValue:self.ruleValueLabel caption:@"规则总数"],
            [FLEXingHomeStatusView tileWithValue:self.enabledValueLabel caption:@"已启用规则"],
            [FLEXingHomeStatusView tileWithValue:self.subscriptionValueLabel caption:@"订阅规则"],
        ]];
        metrics.translatesAutoresizingMaskIntoConstraints = NO;
        metrics.axis = UILayoutConstraintAxisHorizontal;
        metrics.distribution = UIStackViewDistributionFillEqually;
        metrics.alignment = UIStackViewAlignmentTop;
        metrics.spacing = 8.0;
        [card addSubview:metrics];

        [NSLayoutConstraint activateConstraints:@[
            [card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20.0],
            [card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-20.0],
            [card.topAnchor constraintEqualToAnchor:self.topAnchor constant:12.0],
            [card.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-8.0],

            [titleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],

            [self.statusLabel.leadingAnchor constraintEqualToAnchor:titleLabel.trailingAnchor constant:8.0],
            [self.statusLabel.centerYAnchor constraintEqualToAnchor:titleLabel.centerYAnchor],
            [self.statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:card.trailingAnchor constant:-16.0],

            [metrics.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [metrics.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
            [metrics.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:14.0],
            [metrics.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16.0],
        ]];

        [self updateWithApplicationCount:0 ruleCount:0 enabledRuleCount:0 subscriptionCount:0];
    }
    return self;
}

+ (UILabel *)valueLabel {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.font = [UIFont systemFontOfSize:26.0 weight:UIFontWeightSemibold];
    label.textColor = UIColor.labelColor;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.6;
    label.text = @"0";
    return label;
}

+ (UIView *)tileWithValue:(UILabel *)valueLabel caption:(NSString *)caption {
    UILabel *captionLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    captionLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    captionLabel.textColor = UIColor.secondaryLabelColor;
    captionLabel.text = caption;
    captionLabel.numberOfLines = 1;
    captionLabel.adjustsFontSizeToFitWidth = YES;
    captionLabel.minimumScaleFactor = 0.75;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[valueLabel, captionLabel]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentLeading;
    stack.spacing = 2.0;
    return stack;
}

- (void)updateWithApplicationCount:(NSUInteger)applicationCount
                         ruleCount:(NSUInteger)ruleCount
                  enabledRuleCount:(NSUInteger)enabledRuleCount
                 subscriptionCount:(NSUInteger)subscriptionCount {
    self.applicationValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)applicationCount];
    self.ruleValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)ruleCount];
    self.enabledValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)enabledRuleCount];
    self.subscriptionValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)subscriptionCount];
    self.statusLabel.text = applicationCount > 0 ? @"● 配置已就绪" : @"● 尚未启用任何应用";
    self.statusLabel.textColor = applicationCount > 0 ? UIColor.systemGreenColor : UIColor.systemOrangeColor;
}

@end

#pragma mark - 首页

@interface FLEXingHomeViewController ()
@property (nonatomic, strong) FLEXingHomeStatusView *statusView;
/// 已添加应用的 bundleID，按首次添加顺序。
@property (nonatomic, copy) NSArray<NSString *> *appBundleIdentifiers;
/// bundleID → 该应用下的规则数。
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *ruleCountsByBundle;
/// 应用图标缓存，避免每次刷新都重新取图。
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *iconCache;
/// bundleID → 已安装应用信息（用于图标路径和名称）。
@property (nonatomic, copy) NSDictionary<NSString *, FLEXingAppInfo *> *appInfoByBundle;
/// 应用信息扫描中标记，避免每次刷新重复派发后台任务。
@property (nonatomic, assign) BOOL loadingApplicationInfo;
@end

@implementation FLEXingHomeViewController

- (instancetype)init {
    return [self initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"首页";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.iconCache = [NSMutableDictionary dictionary];
    // 不注册 class：注册后 dequeue 出来的永远是 Default 样式，detailTextLabel 为 nil。

    // 固定高度的状态卡片直接作为表头，不参与行刷新，避免首屏出现重排闪烁。
    self.statusView = [[FLEXingHomeStatusView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 150)];
    self.tableView.tableHeaderView = self.statusView;

    [self refreshData];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(rulesDidSync:)
                                                 name:FLEXingManagerRulesDidSyncNotification
                                               object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshData];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIView *header = self.tableView.tableHeaderView;
    CGFloat width = self.tableView.bounds.size.width;
    if (header && header.frame.size.width != width) {
        CGRect frame = header.frame;
        frame.size.width = width;
        header.frame = frame;
        self.tableView.tableHeaderView = header;
    }
}

- (void)refreshData {
    // 已安装应用信息用于显示真实名称和图标；后台扫描，避免首屏被枚举阻塞。
    [self loadApplicationInfoIfNeeded];

    // 规则导入已由 AppDelegate 的 Darwin 通知统一处理，这里只重读共享文件，
    // 不再每次都扫描所有 App 容器（Tab 切换会频繁触发本方法）。
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    [store reloadFromDisk];

    NSArray<FLEXingRule *> *localRules = [store allLocalRules] ?: @[];

    // 按首次出现顺序收集应用，同时统计每个应用的规则数。
    NSMutableArray<NSString *> *orderedBundles = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *enabledCounts = [NSMutableDictionary dictionary];
    NSUInteger enabledRules = 0;

    for (FLEXingRule *rule in localRules) {
        NSString *bundleID = rule.bundleIdentifier ?: @"";
        if (bundleID.length == 0) continue;

        if (!counts[bundleID]) [orderedBundles addObject:bundleID];
        counts[bundleID] = @([counts[bundleID] integerValue] + 1);

        if (rule.enabled) {
            enabledRules += 1;
            enabledCounts[bundleID] = @([enabledCounts[bundleID] integerValue] + 1);
        }
    }

    // 「已启用 App」= 至少有一条启用规则、且该应用的补丁开关是打开的。
    NSUInteger enabledApplications = 0;
    for (NSString *bundleID in orderedBundles) {
        if ([enabledCounts[bundleID] integerValue] > 0 &&
            FLEXingIsPatchesEnabled(bundleID)) {
            enabledApplications += 1;
        }
    }

    self.appBundleIdentifiers = orderedBundles;
    self.ruleCountsByBundle = counts;

    NSArray<FLEXingRule *> *subscribedRules = [store allSubscribedRules] ?: @[];
    [self.statusView updateWithApplicationCount:enabledApplications
                                      ruleCount:localRules.count
                               enabledRuleCount:enabledRules
                              subscriptionCount:subscribedRules.count];
    [self.tableView reloadData];
}

- (void)loadApplicationInfoIfNeeded {
    if (self.appInfoByBundle || self.loadingApplicationInfo) return;

    self.loadingApplicationInfo = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSMutableDictionary<NSString *, FLEXingAppInfo *> *map = [NSMutableDictionary dictionary];
        for (FLEXingAppInfo *info in [FLEXingAppEnumerator installedApplications]) {
            if (info.bundleIdentifier.length > 0) map[info.bundleIdentifier] = info;
        }
        NSDictionary<NSString *, FLEXingAppInfo *> *applications = [map copy];

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.appInfoByBundle = applications;
            strongSelf.loadingApplicationInfo = NO;
            [strongSelf.tableView reloadData];
        });
    });
}

- (void)rulesDidSync:(NSNotification *)notification {
    [self refreshData];
}

#pragma mark - 跳转

- (void)pushViewController:(UIViewController *)viewController {
    [self.navigationController pushViewController:viewController animated:YES];
}

- (void)openApps {
    [self pushViewController:[[FLEXingAppsViewController alloc] init]];
}

/// 取真实应用图标：优先从 .app 目录读 PNG，再依次尝试系统私有接口和 SpringBoard。
- (UIImage *)appIconForBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return nil;
    UIImage *cached = self.iconCache[bundleIdentifier];
    if (cached) return cached;

    NSString *bundlePath = self.appInfoByBundle[bundleIdentifier].bundlePath;
    UIImage *icon = FLEXingIconFromBundlePath(bundlePath);
    if (!icon) icon = FLEXingIconFromBundleAssets(bundlePath);
    if (!icon) icon = FLEXingIconFromProxyData(bundleIdentifier);

    // UIKit 私有接口：老版本用 scale，新版本再尝试 format 变体（默认/深色/着色）。
    if (!icon) {
        SEL imageSelector = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:scale:");
        if ([UIImage respondsToSelector:imageSelector]) {
            typedef UIImage *(*IconFunction)(id, SEL, NSString *, CGFloat);
            icon = ((IconFunction)objc_msgSend)([UIImage class], imageSelector,
                                               bundleIdentifier, UIScreen.mainScreen.scale);
        }
    }

    if (!icon) {
        SEL formatSelector = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
        if ([UIImage respondsToSelector:formatSelector]) {
            typedef UIImage *(*IconFormatFunction)(id, SEL, NSString *, NSInteger, CGFloat);
            IconFormatFunction function = (IconFormatFunction)[UIImage methodForSelector:formatSelector];
            for (NSInteger format = 0; format <= 3 && !icon; format++) {
                icon = function([UIImage class], formatSelector,
                                bundleIdentifier, format, UIScreen.mainScreen.scale);
            }
        }
    }

    if (!icon) {
        Class proxyClass = NSClassFromString(@"LSApplicationProxy");
        if (proxyClass) {
            id proxy = [proxyClass performSelector:@selector(applicationProxyForIdentifier:)
                                        withObject:bundleIdentifier];
            SEL proxyIconSelector = NSSelectorFromString(@"iconForStyle:");
            if ([proxy respondsToSelector:proxyIconSelector]) {
                typedef id (*ProxyIconFunction)(id, SEL, NSInteger);
                id styleIcon = ((ProxyIconFunction)objc_msgSend)(proxy, proxyIconSelector, 0);
                if ([styleIcon isKindOfClass:UIImage.class]) icon = styleIcon;
            }
        }
    }

    if (!icon) icon = FLEXingSpringBoardIcon(bundleIdentifier);

    // 统一缩到 36pt，在 cell 的图标区域内居中显示，与右侧开关大小更协调。
    icon = FLEXingRoundedIcon(icon, 36.0);
    if (icon) self.iconCache[bundleIdentifier] = icon;
    return icon;
}

#pragma mark - 应用开关

- (void)appSwitchChanged:(UISwitch *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.appBundleIdentifiers.count) return;
    NSString *bundleID = self.appBundleIdentifiers[(NSUInteger)sender.tag];
    FLEXingHomeSetPatchesEnabled(bundleID, sender.isOn);
    [self refreshData];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)self.appBundleIdentifiers.count, 1);
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 固定行高比自动行高更稳定，也给图标和两行文字留出上下空间。
    return 60.0;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return nil;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tableView.bounds.size.width, 40)];
    header.backgroundColor = UIColor.clearColor;

    UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = @"已添加应用";
    titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    titleLabel.textColor = UIColor.secondaryLabelColor;
    [header addSubview:titleLabel];

    // 右上角「+」：没有应用时用醒目的蓝色，已有应用时降低存在感，避免抢视觉。
    BOOL hasApps = self.appBundleIdentifiers.count > 0;
    UIButton *addButton = [UIButton buttonWithType:UIButtonTypeSystem];
    addButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightMedium];
    [addButton setImage:[UIImage systemImageNamed:@"plus" withConfiguration:config]
               forState:UIControlStateNormal];
    addButton.tintColor = hasApps
        ? [UIColor.secondaryLabelColor colorWithAlphaComponent:0.45]
        : UIColor.systemBlueColor;
    addButton.accessibilityLabel = @"添加应用";
    [addButton addTarget:self action:@selector(openApps) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:addButton];

    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:20.0],
        [titleLabel.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],

        [addButton.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-20.0],
        [addButton.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [addButton.widthAnchor constraintEqualToConstant:32.0],
        [addButton.heightAnchor constraintEqualToConstant:32.0],
    ]];
    return header;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return 40.0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:FLEXingHomeCellIdentifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:FLEXingHomeCellIdentifier];
    }
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 1;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.accessoryType = UITableViewCellAccessoryNone;

    if (self.appBundleIdentifiers.count == 0) {
        cell.imageView.image = [UIImage systemImageNamed:@"app.badge.plus"];
        cell.imageView.tintColor = UIColor.tertiaryLabelColor;
        cell.textLabel.text = @"还没有添加应用";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = @"点右上角 + 选择应用，再到目标 App 里选取元素";
        return cell;
    }

    NSString *bundleID = self.appBundleIdentifiers[(NSUInteger)indexPath.row];
    NSInteger ruleCount = [self.ruleCountsByBundle[bundleID] integerValue];

    NSString *applicationName = self.appInfoByBundle[bundleID].displayName
        ?: FLEXingHomeAppDisplayName(bundleID);

    UIImage *appIcon = [self appIconForBundleIdentifier:bundleID];
    cell.imageView.image = appIcon ?: FLEXingInitialIcon(applicationName, 36.0);
    cell.imageView.tintColor = nil;
    // 30pt 图标在默认图标区域内居中，避免撑满行高。
    cell.imageView.contentMode = UIViewContentModeCenter;
    cell.textLabel.text = applicationName;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld 条规则 · %@",
                                 (long)ruleCount, bundleID];

    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = FLEXingIsPatchesEnabled(bundleID);
    toggle.tag = indexPath.row;
    [toggle addTarget:self action:@selector(appSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.appBundleIdentifiers.count == 0) {
        [self openApps];
        return;
    }
    if (indexPath.row >= (NSInteger)self.appBundleIdentifiers.count) return;

    NSString *bundleID = self.appBundleIdentifiers[(NSUInteger)indexPath.row];
    NSString *name = self.appInfoByBundle[bundleID].displayName
        ?: FLEXingHomeAppDisplayName(bundleID);
    NSDictionary *applicationInfo = @{
        @"name": name ?: bundleID,
        @"bundleIdentifier": bundleID,
    };
    FLEXingAppSettingsViewController *settings =
        [[FLEXingAppSettingsViewController alloc] initWithApplicationInfo:applicationInfo];
    [self.navigationController pushViewController:settings animated:YES];
}

@end
