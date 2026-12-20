//
//  FLEXingMethodPickerController.m
//  FlexPatch — 从运行时选取方法快速生成规则
//

#import "FLEXingMethodPickerController.h"
#import "../Shared/FLEXingPathSearch.h"
#import "../Shared/FLEXingUIStyle.h"
#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"
#import "FLEXingRuleStore.h"
#import "FLEXingRuleInstaller.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingTypeEncoding.h"
#import <objc/runtime.h>
#import <string.h>
#import <ctype.h>

// ─── 前向声明（方法列表页在本文件后段定义）────────────────────────────────────
@interface FLEXingMethodListController : UITableViewController
- (instancetype)initWithClass:(Class)cls bundleID:(NSString *)bundleID;
@property (nonatomic, copy, nullable) void (^onSaved)(FLEXingRule *rule);
@end

// ─── 方法条目模型（内部）──────────────────────────────────────────────────────

@interface _FLEXingMethodEntry : NSObject
@property (nonatomic, copy)   NSString *selectorName;
@property (nonatomic, copy)   NSString *typeEncoding;
@property (nonatomic)         BOOL      isClassMethod;
@property (nonatomic, weak)   Class     ownerClass;   // 仅用于展示，不持有
@end

@implementation _FLEXingMethodEntry
@end

// ─── 快速确认页（本文件后段定义）──────────────────────────────────────────────
@interface FLEXingRuleQuickConfirmController : UITableViewController
- (instancetype)initWithEntry:(_FLEXingMethodEntry *)entry bundleID:(NSString *)bundleID;
@property (nonatomic, copy, nullable) void (^onSaved)(FLEXingRule *rule);
@end

// ─── 搜索结果树模型 ──────────────────────────────────────────────────────────
// 一个类 = 一个分组；分组下面挂「类名层级 → 方法名层级」都命中的方法。
// 类名整串命中的类同样会把方法名里带关键词的方法挂到下面，默认按数量决定展开态。

@interface _FLEXingPickerGroup : NSObject
@property (nonatomic, copy)   NSString *className;
@property (nonatomic, strong) NSArray<_FLEXingMethodEntry *> *methods;
@property (nonatomic, assign) BOOL      expanded;
@end

@implementation _FLEXingPickerGroup
@end

/// 表格真正渲染的一行：类行（可展开）或缩进一级的方法行。
@interface _FLEXingPickerDisplayRow : NSObject
@property (nonatomic, assign) BOOL      isMethodRow;
@property (nonatomic, copy)   NSString *className;
@property (nonatomic, assign) NSInteger groupIndex;   // 类行对应的分组下标，-1 表示无分组
@property (nonatomic, assign) NSInteger methodCount;
@property (nonatomic, assign) BOOL      expanded;
@property (nonatomic, strong) _FLEXingMethodEntry *method;
@end

@implementation _FLEXingPickerDisplayRow
@end

/// 搜索范围：只搜类 / 类和方法一起搜 / 只搜方法。
typedef NS_ENUM(NSInteger, FLEXingPickerSearchMode) {
    FLEXingPickerSearchModeClass    = 0,   // 只显示类
    FLEXingPickerSearchModeCombined = 1,   // 类 + 方法（默认，保持旧行为）
    FLEXingPickerSearchModeMethod   = 2,   // 只显示方法
};

// 常见关键词（如 view）能命中几千个类，整棵树会长到几万行：限制展示规模。
static const NSUInteger kFLEXingPickerMaxGroups = 200;
static const NSUInteger kFLEXingPickerMaxMethodsPerClass = 40;
// 一个类下命中方法超过这个数量时默认折叠，避免常见词把首屏铺满。
static const NSUInteger kFLEXingPickerMaxAutoExpandMethods = 12;

/// 大小写不敏感的子串判断。纯 C 预筛：枚举几万个方法时不为每个方法创建 NSString。
static BOOL FLEXingPickerCStringContains(const char *haystack, const char *needle) {
    if (!haystack || !needle || needle[0] == '\0') return YES;
    size_t needleLength = strlen(needle);
    for (const char *p = haystack; *p != '\0'; p++) {
        size_t i = 0;
        while (i < needleLength && p[i] != '\0' &&
               tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            i++;
        }
        if (i == needleLength) return YES;
    }
    return NO;
}

/// 枚举一个类的实例方法 + 类方法，返回「类名 → 方法名」两级都命中的条目。
/// 调用方保证最后一个层级词只能落在方法名上（类名整串命中时不会走到这里），
/// 所以先按 lastToken 做 C 字符串预筛，再做完整的层级匹配。
static NSArray<_FLEXingMethodEntry *> *FLEXingPickerMatchingMethods(
    Class cls, NSString *className, NSArray<NSString *> *tokens, const char *lastToken) {
    NSMutableArray<_FLEXingMethodEntry *> *instances = [NSMutableArray array];
    NSMutableArray<_FLEXingMethodEntry *> *classMethods = [NSMutableArray array];

    for (NSInteger pass = 0; pass < 2; pass++) {
        BOOL wantClassMethods = (pass == 1);
        Class lookup = wantClassMethods ? object_getClass(cls) : cls;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(lookup, &count);
        if (!methods) continue;

        for (unsigned int i = 0; i < count; i++) {
            const char *selectorName = sel_getName(method_getName(methods[i]));
            if (!FLEXingPickerCStringContains(selectorName, lastToken)) continue;

            NSString *selector = [NSString stringWithUTF8String:selectorName];
            if (selector.length == 0) continue;
            if (![FLEXingPathSearch matchesTokens:tokens
                                           levels:@[className, selector]]) continue;

            _FLEXingMethodEntry *entry = [_FLEXingMethodEntry new];
            entry.selectorName  = selector;
            const char *encoding = method_getTypeEncoding(methods[i]);
            entry.typeEncoding  = encoding ? [NSString stringWithUTF8String:encoding] : @"";
            entry.isClassMethod = wantClassMethods;
            entry.ownerClass    = cls;
            [(wantClassMethods ? classMethods : instances) addObject:entry];
        }
        free(methods);
    }

    [instances sortUsingComparator:^NSComparisonResult(_FLEXingMethodEntry *a, _FLEXingMethodEntry *b) {
        return [a.selectorName compare:b.selectorName];
    }];
    [classMethods sortUsingComparator:^NSComparisonResult(_FLEXingMethodEntry *a, _FLEXingMethodEntry *b) {
        return [a.selectorName compare:b.selectorName];
    }];

    NSMutableArray<_FLEXingMethodEntry *> *all =
        [NSMutableArray arrayWithCapacity:instances.count + classMethods.count];
    [all addObjectsFromArray:instances];
    [all addObjectsFromArray:classMethods];
    if (all.count > kFLEXingPickerMaxMethodsPerClass) {
        return [all subarrayWithRange:NSMakeRange(0, kFLEXingPickerMaxMethodsPerClass)];
    }
    return all;
}

// ─── 方法 / 类行装饰（色点 + ✎ 已建 + ★ 关键开关） ─────────────────────────
// 借鉴 appfix：左侧圆点颜色 = 返回类型（绿 BOOL / 蓝 整数 / 青 小数 / 紫 对象 / 灰 void /
// 橙 指针 / 红 结构体），一眼就能在长列表里挑出 BOOL 开关；FLEX_4 额外叠加命名启发式，
// 命中 vip / pro / ad 等关键词的开关类方法换成星标，真正表达「可能是关键方法」。

static NSString * const kFLEXingPickerLegendText =
    @"★ 星标 = 名字像会员 / 广告开关（vip、pro、ad、splash…），优先看这些\n"
    @"✎ = 这个方法 / 类已经建过规则；方法列表右上角漏斗可只看某一类返回值";

// ─── 行排版（2026-12-13 布局优化） ──────────────────────────────────────────
// · 标题用等宽字体：selector / 类名里的冒号、大小写对齐，扫读更快；长名字中间截断，
//   保留开头（类前缀 / is/should）和结尾（参数段）这两段最有信息量的部分。
// · 副标题拆成「标签 → 类型 → 编码」三段并分别着色：★ 橙、✎ 蓝、⚠ 红，类型文字用色点同色，
//   原始 typeEncoding 退到三级灰的等宽小字；最多两行，不再把关键信息挤到行尾被截掉。

static void FLEXingPickerAppend(NSMutableAttributedString *s, NSString *text,
                                UIFont *font, UIColor *color) {
    if (text.length == 0) return;
    [s appendAttributedString:[[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName: font, NSForegroundColorAttributeName: color,
    }]];
}

/// 复用行先恢复默认排版，避免占位行继承上一行的等宽字体 / 富文本。
static void FLEXingPickerResetCellTypography(UITableViewCell *cell) {
    cell.imageView.image = nil;
    cell.textLabel.font = FLEXingUIBodyFont();
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    cell.detailTextLabel.attributedText = nil;
    cell.detailTextLabel.font = FLEXingUICaptionFont();
    cell.detailTextLabel.lineBreakMode = NSLineBreakByTruncatingTail;
}

/// 统一装饰一个方法行。builtCount = 已建规则条数。
static void FLEXingPickerDecorateMethodCell(UITableViewCell *cell,
                                            _FLEXingMethodEntry *entry,
                                            NSUInteger builtCount,
                                            BOOL showScopePrefix,
                                            NSString * _Nullable ownerClassName) {
    FLEXingReturnGroup group = [FLEXingTypeEncoding returnGroupForTypeEncoding:entry.typeEncoding];
    UIColor *groupColor = [FLEXingTypeEncoding colorForReturnGroup:group];
    NSString *keyHint = [FLEXingTypeEncoding keyMethodHintForSelector:entry.selectorName
                                                         typeEncoding:entry.typeEncoding];
    cell.imageView.image = keyHint ? [FLEXingTypeEncoding keyMethodDotImage]
                                   : [FLEXingTypeEncoding returnGroupDotImage];
    cell.imageView.tintColor = groupColor;

    // 标题：等宽、中间截断；关键开关加粗一档
    cell.textLabel.font = [UIFont monospacedSystemFontOfSize:14
                                                      weight:keyHint ? UIFontWeightSemibold : UIFontWeightRegular];
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    cell.textLabel.numberOfLines = 1;
    NSString *scope = showScopePrefix ? (entry.isClassMethod ? @"+ " : @"- ") : @"";
    cell.textLabel.text = [NSString stringWithFormat:@"%@%@%@",
                           builtCount > 0 ? @"✎ " : @"", scope, entry.selectorName ?: @""];

    NSString *readable = [FLEXingTypeEncoding readableDescriptionForTypeEncoding:entry.typeEncoding];
    NSString *unsupported = [FLEXingTypeEncoding unsupportedReasonForTypeEncoding:entry.typeEncoding];

    // 副标题：标签 → 类型（色点同色）→ 原始编码（三级灰等宽）
    UIFont *tagFont  = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    UIFont *typeFont = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    UIFont *monoFont = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    NSMutableAttributedString *detail = [NSMutableAttributedString new];
    // 方法模式没有类行做分组，直接在副标题最前面写类名，避免同名方法分不清归属。
    if (ownerClassName.length > 0) {
        FLEXingPickerAppend(detail, [ownerClassName stringByAppendingString:@"  "],
                            monoFont, UIColor.secondaryLabelColor);
    }
    if (keyHint) {
        FLEXingPickerAppend(detail, [NSString stringWithFormat:@"★ 疑似关键·%@  ", keyHint],
                            tagFont, UIColor.systemOrangeColor);
    }
    if (builtCount > 0) {
        FLEXingPickerAppend(detail, [NSString stringWithFormat:@"✎ 已建 %lu 条  ", (unsigned long)builtCount],
                            tagFont, UIColor.systemBlueColor);
    }
    if (unsupported) {
        // 转发引擎能接的签名用黄色「⚑」标出：装规则时自动改用兼容模式，无需任何开关。
        BOOL forwardable = [FLEXingTypeEncoding forwardUnsupportedReasonForTypeEncoding:entry.typeEncoding
                                                                                action:FLEXingRuleActionSkip] == nil;
        if (forwardable) {
            FLEXingPickerAppend(detail, @"⚑ 兼容模式安装（较慢）  ", tagFont, UIColor.systemYellowColor);
        } else {
            FLEXingPickerAppend(detail, @"⚠ 签名暂不支持  ", tagFont, UIColor.systemRedColor);
        }
    }
    FLEXingPickerAppend(detail, readable, typeFont,
                        unsupported ? UIColor.secondaryLabelColor : groupColor);
    FLEXingPickerAppend(detail, [NSString stringWithFormat:@"  %@", entry.typeEncoding ?: @""],
                        monoFont, UIColor.tertiaryLabelColor);
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    cell.detailTextLabel.attributedText = detail;

    if (unsupported) {
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
    } else if (builtCount > 0) {
        cell.textLabel.textColor = UIColor.systemBlueColor;
    } else {
        cell.textLabel.textColor = UIColor.labelColor;
    }
}

/// 统一装饰一个类行：已建规则的类加 ✎ + 蓝字，副标题写已建条数。
static void FLEXingPickerDecorateClassCell(UITableViewCell *cell,
                                           NSString *className,
                                           NSUInteger builtCount,
                                           NSString * _Nullable extraDetail) {
    cell.imageView.image = nil;
    cell.textLabel.font = [UIFont monospacedSystemFontOfSize:14
                                                      weight:builtCount > 0 ? UIFontWeightMedium : UIFontWeightRegular];
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    cell.textLabel.text = builtCount > 0 ? [@"✎ " stringByAppendingString:className ?: @""]
                                         : className;
    cell.textLabel.textColor = builtCount > 0 ? UIColor.systemBlueColor : UIColor.labelColor;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (builtCount > 0) [parts addObject:[NSString stringWithFormat:@"已建 %lu 条规则", (unsigned long)builtCount]];
    if (extraDetail.length > 0) [parts addObject:extraDetail];
    cell.detailTextLabel.attributedText = nil;
    cell.detailTextLabel.font = FLEXingUICaptionFont();
    cell.detailTextLabel.textColor = builtCount > 0 ? UIColor.systemBlueColor : UIColor.secondaryLabelColor;
    cell.detailTextLabel.text = parts.count > 0 ? [parts componentsJoinedByString:@" · "] : nil;
}

/// 列表底部图例：第一行用同色圆点直接画出 7 种返回类型，比纯文字说明好认。
static UIView *FLEXingPickerLegendFooter(CGFloat width) {
    UILabel *label = [[UILabel alloc] init];
    label.numberOfLines = 0;
    NSMutableParagraphStyle *para = [NSMutableParagraphStyle new];
    para.lineSpacing = 3;
    NSMutableAttributedString *text = [NSMutableAttributedString new];
    UIFont *font = FLEXingUICaptionFont();
    NSArray<NSNumber *> *groups = @[@(FLEXingReturnGroupBool), @(FLEXingReturnGroupInteger),
                                    @(FLEXingReturnGroupFloat), @(FLEXingReturnGroupObject),
                                    @(FLEXingReturnGroupVoid), @(FLEXingReturnGroupPointer),
                                    @(FLEXingReturnGroupStruct)];
    for (NSNumber *g in groups) {
        FLEXingPickerAppend(text, @"● ", font, [FLEXingTypeEncoding colorForReturnGroup:g.integerValue]);
        FLEXingPickerAppend(text, [NSString stringWithFormat:@"%@   ",
                                   [FLEXingTypeEncoding titleForReturnGroup:g.integerValue]],
                            font, UIColor.secondaryLabelColor);
    }
    FLEXingPickerAppend(text, [@"\n" stringByAppendingString:kFLEXingPickerLegendText],
                        font, UIColor.secondaryLabelColor);
    [text addAttribute:NSParagraphStyleAttributeName value:para range:NSMakeRange(0, text.length)];
    label.attributedText = text;
    CGFloat textWidth = MAX(width - 32, 100);
    CGSize size = [label sizeThatFits:CGSizeMake(textWidth, CGFLOAT_MAX)];
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, ceil(size.height) + 28)];
    // 顶部一条细分隔线，把图例和最后一行列表分开
    UIView *hairline = [[UIView alloc] initWithFrame:CGRectMake(16, 0, width - 32, 1.0 / UIScreen.mainScreen.scale)];
    hairline.backgroundColor = UIColor.separatorColor;
    hairline.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [container addSubview:hairline];
    label.frame = CGRectMake(16, 14, textWidth, ceil(size.height));
    [container addSubview:label];
    return container;
}

// ─── FLEXingMethodPickerController（类 / 方法搜索页）──────────────────────────

@interface FLEXingMethodPickerController () <UISearchResultsUpdating, UISearchBarDelegate>
@property (nonatomic, copy)   NSString *bundleID;
@property (nonatomic, strong) NSArray<NSString *> *allClasses;          // 全量，启动时一次性加载
@property (nonatomic, strong) NSArray<_FLEXingPickerGroup *> *groups;    // 有查询时的搜索树
@property (nonatomic, strong) NSArray<_FLEXingPickerDisplayRow *> *rows; // 扁平化后的展示行
@property (nonatomic, assign) BOOL treeMode;          // YES = 正在展示类 / 方法树
@property (nonatomic, assign) FLEXingPickerSearchMode searchMode; // 类 / 组合 / 方法
@property (nonatomic, assign) BOOL methodSearchAwaitingQuery; // 方法模式空查询：提示先输入关键词
@property (nonatomic, assign) BOOL searchPending;     // 后台搜索进行中
@property (nonatomic, assign) BOOL resultsTruncated;
@property (nonatomic, assign) NSUInteger searchGeneration;
@property (nonatomic, strong) dispatch_queue_t searchQueue;
@property (nonatomic, strong) UISearchController *searchController;
/// 搜索范围切换：放在 titleView，避免 UISearchBar scope 撑高导航栏后压住表格内容。
@property (nonatomic, strong) UISegmentedControl *scopeControl;
// 批量选择：正常态「取消 / 批量选择」，批量态「退出批量 / 添加选中（N）」
@property (nonatomic, strong) UIBarButtonItem *cancelItem;
@property (nonatomic, strong) UIBarButtonItem *batchItem;
@property (nonatomic, strong) UIBarButtonItem *exitBatchItem;
@property (nonatomic, strong) UIBarButtonItem *addSelectedItem;
// 已建规则索引：方法 key（FLEXingRuleMethodIndexKey）/ 类名 → 条数
@property (nonatomic, copy)   NSDictionary<NSString *, NSNumber *> *methodRuleCounts;
@property (nonatomic, copy)   NSDictionary<NSString *, NSNumber *> *classRuleCounts;
@end

@implementation FLEXingMethodPickerController

- (instancetype)initForBundle:(NSString *)bundleID {
    self = [super initWithStyle:UITableViewStylePlain];
    _bundleID = bundleID ?: @"";
    _searchQueue = dispatch_queue_create("com.flexing.methodPicker.search",
                                         DISPATCH_QUEUE_SERIAL);
    return self;
}

// ─── viewDidLoad ──────────────────────────────────────────────────────────────

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"选择类 / 方法";
    self.tableView.backgroundColor = UIColor.systemBackgroundColor;
    // 方法行副标题最多两行：交给自适应行高，避免固定 44pt 把第二行裁掉
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56;
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"ClassCell"];
    // 批量选择用 iOS 13+ 原生编辑多选（勾选框 + 两指拖选），不挂自定义手势。
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    self.tableView.allowsMultipleSelection = NO;

    // 取消按钮
    _cancelItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
        target:self action:@selector(_cancel)];
    self.navigationItem.leftBarButtonItem = _cancelItem;

    // 批量选择按钮（只有搜索结果里有可选方法时才可用）
    _batchItem = [[UIBarButtonItem alloc] initWithTitle:@"批量选择"
                                                 style:UIBarButtonItemStylePlain
                                                target:self
                                                action:@selector(_enterBatchMode)];
    _batchItem.enabled = NO;
    _exitBatchItem = [[UIBarButtonItem alloc] initWithTitle:@"退出批量"
                                                     style:UIBarButtonItemStylePlain
                                                    target:self
                                                    action:@selector(_exitBatchMode)];
    _addSelectedItem = [[UIBarButtonItem alloc] initWithTitle:@"添加选中"
                                                       style:UIBarButtonItemStyleDone
                                                      target:self
                                                     action:@selector(_commitBatchSelection)];
    _addSelectedItem.enabled = NO;
    self.navigationItem.rightBarButtonItem = _batchItem;

    // 搜索控制器
    _searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    _searchController.searchResultsUpdater = self;
    _searchController.obscuresBackgroundDuringPresentation = NO;
    // 搜索激活时保持导航栏可见，否则搜索框上移会盖住左侧「取消」按钮。
    _searchController.hidesNavigationBarDuringPresentation = NO;
    _searchController.searchBar.placeholder = @"类名 / 方法名搜索（空格分层）";
    _searchController.searchBar.delegate = self;
    self.navigationItem.searchController = _searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    // 搜索范围：类 / 组合 / 方法。默认「组合」保持旧行为（输入即同时搜类和方法）。
    // 不放在 searchBar.scopeButtonTitles：scope bar 会把导航栏撑高，表格首行容易被压住。
    _scopeControl = [[UISegmentedControl alloc] initWithItems:@[@"类", @"组合", @"方法"]];
    _scopeControl.selectedSegmentIndex = FLEXingPickerSearchModeCombined;
    _scopeControl.apportionsSegmentWidthsByContent = NO;
    [_scopeControl addTarget:self
                      action:@selector(_scopeChanged:)
            forControlEvents:UIControlEventValueChanged];
    _scopeControl.frame = CGRectMake(0, 0, 176, 32);
    self.navigationItem.titleView = _scopeControl;
    self.searchMode = FLEXingPickerSearchModeCombined;
    [self _syncSearchBarPlaceholder];

    // 异步加载类列表（objc_copyClassList 在大型 App 里有几千个类，放后台）
    [self _loadClassesAsync];
    [self _reloadRuleIndex];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 从下一级页面新建规则后返回：刷新「✎ 已建」标记
    [self _reloadRuleIndex];
    [self.tableView reloadData];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat width = self.tableView.bounds.size.width;
    if (width <= 0) return;
    UIView *footer = self.tableView.tableFooterView;
    // 只在宽度变化时重建，避免 tableFooterView 赋值触发的布局死循环
    if (footer && fabs(footer.bounds.size.width - width) < 0.5) return;
    self.tableView.tableFooterView = FLEXingPickerLegendFooter(width);
}

- (void)_reloadRuleIndex {
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    self.methodRuleCounts = [store methodRuleCountsForBundle:_bundleID];
    self.classRuleCounts  = [store classRuleCountsForBundle:_bundleID];
}

- (NSUInteger)_builtCountForEntry:(_FLEXingMethodEntry *)entry {
    NSString *className = entry.ownerClass ? [NSString stringWithUTF8String:class_getName(entry.ownerClass)] : @"";
    return [self.methodRuleCounts[FLEXingRuleMethodIndexKey(className, entry.selectorName, entry.isClassMethod)]
            unsignedIntegerValue];
}

- (void)_cancel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

// ─── 批量选择 ────────────────────────────────────────────────────────────────

- (void)_enterBatchMode {
    if (!self.treeMode || self.rows.count == 0 || self.tableView.editing) return;

    [self.tableView setEditing:YES animated:YES];
    self.navigationItem.leftBarButtonItem  = self.exitBatchItem;
    self.navigationItem.rightBarButtonItem = self.addSelectedItem;
    // 批量态需要显示「批量选择」标题，先把范围切换控件收起来。
    self.navigationItem.titleView = nil;
    self.title = @"批量选择";
    [self.tableView reloadData];
    [self _updateBatchState];
}

- (void)_exitBatchMode {
    if (!self.tableView.editing) return;

    [self.tableView setEditing:NO animated:YES];
    for (NSIndexPath *indexPath in [self.tableView.indexPathsForSelectedRows copy]) {
        [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
    }
    self.navigationItem.leftBarButtonItem  = self.cancelItem;
    self.navigationItem.rightBarButtonItem = self.batchItem;
    self.title = @"选择类 / 方法";
    self.navigationItem.titleView = self.scopeControl;
    [self.tableView reloadData];
    [self _updateBatchState];
}

- (void)_updateBatchState {
    NSUInteger selectedCount = self.tableView.indexPathsForSelectedRows.count;
    self.addSelectedItem.enabled = (selectedCount > 0);
    self.addSelectedItem.title = selectedCount > 0
        ? [NSString stringWithFormat:@"添加选中（%lu）", (unsigned long)selectedCount]
        : @"添加选中";
}

/// 取某行对应的方法条目：批量态只有方法行可选，类行 / 占位行返回 nil。
- (nullable _FLEXingMethodEntry *)_entryAtIndexPath:(NSIndexPath *)indexPath {
    if (!self.treeMode) return nil;
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.rows.count) return nil;
    _FLEXingPickerDisplayRow *row = self.rows[(NSUInteger)indexPath.row];
    return row.isMethodRow ? row.method : nil;
}

/// 与「快速确认」页保存的规则完全同构（skip 动作 + 默认值 + ABI 已标记）。
- (FLEXingRule *)_ruleForEntry:(_FLEXingMethodEntry *)entry {
    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:_bundleID];
    rule.className     = [NSString stringWithFormat:@"%s", class_getName(entry.ownerClass)];
    rule.selector      = entry.selectorName;
    rule.typeEncoding  = entry.typeEncoding;
    rule.isClassMethod = entry.isClassMethod;
    rule.action        = FLEXingRuleActionSkip;
    rule.valueType     = FLEXingRuleValueTypeForTypeEncoding(entry.typeEncoding);
    rule.value         = FLEXingRuleDefaultValueForValueType(rule.valueType);
    rule.abiValidated  = YES;
    rule.name          = [NSString stringWithFormat:@"%@.%@", rule.className, rule.selector];
    return rule;
}

- (void)_commitBatchSelection {
    NSArray<NSIndexPath *> *selectedRows = self.tableView.indexPathsForSelectedRows;
    if (selectedRows.count == 0) return;

    NSMutableArray<FLEXingRule *> *rules = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSUInteger skipped = 0;
    NSUInteger alreadyBuilt = 0;

    for (NSIndexPath *indexPath in [selectedRows sortedArrayUsingSelector:@selector(compare:)]) {
        _FLEXingMethodEntry *entry = [self _entryAtIndexPath:indexPath];
        if (!entry) continue;
        // 借鉴 appfix：本来就有规则的方法直接跳过，避免批量时重复建出一堆同目标规则。
        if ([self _builtCountForEntry:entry] > 0) {
            alreadyBuilt++;
            continue;
        }

        // 与快速确认页一致：ABI 敏感签名装不上，直接跳过，不产生「保存成功但装不上」的规则。
        FLEXingRuleValueType valueType = FLEXingRuleValueTypeForTypeEncoding(entry.typeEncoding);
        if (valueType == FLEXingRuleValueTypeCGRect &&
            !FLEXingRuleTypeEncodingIsCGRect(entry.typeEncoding)) {
            skipped++;
            continue;
        }
        if (valueType == FLEXingRuleValueTypeClass &&
            (entry.typeEncoding.length == 0 || entry.typeEncoding.UTF8String[0] != '#')) {
            skipped++;
            continue;
        }

        FLEXingRule *rule = [self _ruleForEntry:entry];
        NSString *key = [NSString stringWithFormat:@"%@|%@", rule.className, rule.selector];
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [rules addObject:rule];
    }

    if (rules.count == 0) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"没有可添加的方法"
            message:alreadyBuilt > 0
                ? [NSString stringWithFormat:@"所选方法里 %lu 个已经建过规则，其余签名暂不支持生成规则。",
                   (unsigned long)alreadyBuilt]
                : @"所选方法签名暂不支持生成规则。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    NSError *err = nil;
    // 批量合并落盘：一次写盘、一次通知，避免逐条保存触发多次热重载卡主线程。
    [[FLEXingRuleStore sharedStore] saveLocalRulesMerged:rules error:&err];
    if (err) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"保存失败"
            message:err.localizedDescription ?: @"未知错误"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

#if !FLEXING_MANAGER_APP
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
#endif

    if (self.onSaved) self.onSaved(rules.firstObject);

    UIViewController *presenter = self.presentingViewController;
    NSUInteger addedCount = rules.count;
    [self dismissViewControllerAnimated:YES completion:^{
        if ((skipped == 0 && alreadyBuilt == 0) || !presenter || presenter.presentedViewController ||
            presenter.view.window == nil) return;
        // 关闭后再提示跳过的条数，避免在转场中间态弹窗。
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        [lines addObject:[NSString stringWithFormat:@"已添加 %lu 条规则", (unsigned long)addedCount]];
        if (alreadyBuilt > 0) {
            [lines addObject:[NSString stringWithFormat:@"%lu 个方法本来就有规则，已跳过", (unsigned long)alreadyBuilt]];
        }
        if (skipped > 0) {
            [lines addObject:[NSString stringWithFormat:@"%lu 条签名不支持，已跳过", (unsigned long)skipped]];
        }
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"部分方法已跳过"
            message:[lines componentsJoinedByString:@"\n"]
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [presenter presentViewController:alert animated:YES completion:nil];
    }];
}

// ─── 类列表加载（后台线程枚举，主线程刷新）────────────────────────────────────

- (void)_loadClassesAsync {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        unsigned int count = 0;
        Class *classList = objc_copyClassList(&count);

        NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:count];
        for (unsigned int i = 0; i < count; i++) {
            const char *name = class_getName(classList[i]);
            if (name) {
                [names addObject:[NSString stringWithUTF8String:name]];
            }
        }
        free(classList);

        // 排序：按类名字母升序
        [names sortUsingSelector:@selector(compare:)];

        dispatch_async(dispatch_get_main_queue(), ^{
            self->_allClasses = [names copy];
            // 类列表是异步枚举的，期间用户可能已经输入了关键词；沿用当前关键词重新过滤，
            // 避免加载完成时把搜索结果覆盖成全量。
            [self updateSearchResultsForSearchController:self->_searchController];
        });
    });
}

// ─── UISearchResultsUpdating / UISearchBarDelegate ────────────────────────────

/// 占位文案跟随搜索范围，提示当前会搜什么。
- (void)_syncSearchBarPlaceholder {
    NSString *placeholder = @"类名 / 方法名搜索（空格分层）";
    if (self.searchMode == FLEXingPickerSearchModeClass) {
        placeholder = @"搜索类名";
    } else if (self.searchMode == FLEXingPickerSearchModeMethod) {
        placeholder = @"搜索方法名（空格分层）";
    }
    self.searchController.searchBar.placeholder = placeholder;
}

- (void)_scopeChanged:(UISegmentedControl *)sender {
    FLEXingPickerSearchMode mode = (FLEXingPickerSearchMode)sender.selectedSegmentIndex;
    if (mode == self.searchMode) return;
    self.searchMode = mode;
    [self _syncSearchBarPlaceholder];
    // 切换范围后旧选择可能落在不可选 / 已消失的行上，先退出批量态。
    if (self.tableView.editing) [self _exitBatchMode];
    [self updateSearchResultsForSearchController:self.searchController];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSArray<NSString *> *tokens = [FLEXingPathSearch tokensForQuery:sc.searchBar.text];

    // 每次输入都换一代：旧一代即使在后台跑完也会被丢弃，避免结果回跳。
    self.searchGeneration += 1;

    if (tokens.count == 0) {
        // 空查询：类 / 组合维持纯类名列表；方法模式无法枚举全量方法，只提示输入。
        if (self.tableView.editing) [self _exitBatchMode];
        self.groups = @[];
        self.rows = nil;
        self.searchPending = NO;
        self.resultsTruncated = NO;
        self.batchItem.enabled = NO;
        if (self.searchMode == FLEXingPickerSearchModeMethod) {
            self.treeMode = YES;
            self.methodSearchAwaitingQuery = YES;
        } else {
            self.treeMode = NO;
            self.methodSearchAwaitingQuery = NO;
        }
        [self.tableView reloadData];
        return;
    }

    self.treeMode = YES;
    self.methodSearchAwaitingQuery = NO;
    self.resultsTruncated = NO;
    self.searchPending = YES;

    NSArray<NSString *> *allClasses = self.allClasses;
    if (allClasses.count == 0) {
        // 类列表还没枚举完：只显示占位，加载完成后会带着关键词重新触发一次搜索。
        self.groups = @[];
        [self _rebuildRows];
        [self.tableView reloadData];
        return;
    }

    NSUInteger generation = self.searchGeneration;
    // 沿用上一轮结果先显示，避免每敲一个字都闪空表。
    [self _rebuildRows];
    [self.tableView reloadData];

    // 轻量去抖：连续输入时只让最后一次真正跑全量类 / 方法扫描。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                   self.searchQueue, ^{
        if (generation != self.searchGeneration) return;
        [self _performSearchWithTokens:tokens classes:allClasses generation:generation];
    });
}

/// 后台扫描。三种范围：
///   · 类：只按类名命中，不枚举方法；
///   · 组合：类名整串命中的类 + 方法名命中的类都生成分组，命中方法挂在类下面；
///   · 方法：枚举方法，最后一词必须落在方法名上，只保留有方法命中的类。
- (void)_performSearchWithTokens:(NSArray<NSString *> *)tokens
                        classes:(NSArray<NSString *> *)allClasses
                     generation:(NSUInteger)generation {
    NSString *lastToken = tokens.lastObject ?: @"";
    const char *lastTokenC = lastToken.UTF8String ?: "";
    FLEXingPickerSearchMode mode = self.searchMode;
    BOOL classOnly = (mode == FLEXingPickerSearchModeClass);

    NSMutableArray<_FLEXingPickerGroup *> *groups = [NSMutableArray array];
    BOOL truncated = NO;

    for (NSString *className in allClasses) {
        if (groups.count >= kFLEXingPickerMaxGroups) {
            truncated = YES;
            break;
        }

        BOOL nameMatched = [FLEXingPathSearch matchesTokens:tokens levels:@[className]];

        // 类模式：只输出类名命中的类，不碰方法列表。
        if (classOnly) {
            if (!nameMatched) continue;
            _FLEXingPickerGroup *group = [_FLEXingPickerGroup new];
            group.className = className;
            group.methods   = @[];
            group.expanded  = NO;
            [groups addObject:group];
            continue;
        }

        Class cls = objc_getClass(className.UTF8String);
        if (!nameMatched && !cls) continue;

        NSArray<_FLEXingMethodEntry *> *methods = @[];
        if (cls) {
            if (mode == FLEXingPickerSearchModeMethod) {
                // 方法模式：只看方法名，类名是否整串命中都继续搜。
                methods = FLEXingPickerMatchingMethods(cls, className, tokens, lastTokenC);
            } else if (nameMatched) {
                // 类名整串命中：额外挂上「方法名里带最后一个关键词」的方法，
                // 这样类名相同的类也能直接在树里选到方法。
                methods = FLEXingPickerMatchingMethods(cls, @"", @[lastToken], lastTokenC);
            } else {
                // 类名没整串命中：要求「类名 → 方法名」按层级依次命中。
                methods = FLEXingPickerMatchingMethods(cls, className, tokens, lastTokenC);
                if (methods.count == 0) continue;
            }
        }
        // 方法模式不显示空类行。
        if (mode == FLEXingPickerSearchModeMethod && methods.count == 0) continue;

        _FLEXingPickerGroup *group = [_FLEXingPickerGroup new];
        group.className = className;
        group.methods   = methods;
        // 命中方法太多时默认折叠，避免常见词一屏铺满；少量命中直接展开。
        group.expanded  = methods.count <= kFLEXingPickerMaxAutoExpandMethods;
        [groups addObject:group];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (generation != self.searchGeneration) return; // 已被更新的输入取代
        self.groups           = groups;
        self.resultsTruncated = truncated;
        self.searchPending    = NO;
        [self _rebuildRows];
        [self.tableView reloadData];
    });
}

/// 把「分组 + 展开状态」摊平成表格行。
/// 类模式只出类行；组合模式类行后跟展开的命中方法；方法模式只平铺方法行。
- (void)_rebuildRows {
    if (!self.treeMode) {
        self.rows = nil;
        return;
    }

    FLEXingPickerSearchMode mode = self.searchMode;
    BOOL methodOnly = (mode == FLEXingPickerSearchModeMethod);
    BOOL classOnly  = (mode == FLEXingPickerSearchModeClass);

    NSMutableArray<_FLEXingPickerDisplayRow *> *rows = [NSMutableArray array];
    BOOL hasMethodRow = NO;
    for (NSUInteger i = 0; i < self.groups.count; i++) {
        _FLEXingPickerGroup *group = self.groups[i];

        if (!methodOnly) {
            _FLEXingPickerDisplayRow *classRow = [_FLEXingPickerDisplayRow new];
            classRow.className   = group.className;
            classRow.groupIndex  = (NSInteger)i;
            classRow.methodCount = (NSInteger)group.methods.count;
            classRow.expanded    = group.expanded;
            [rows addObject:classRow];
        }

        if (classOnly || (!methodOnly && !group.expanded)) continue;
        for (_FLEXingMethodEntry *entry in group.methods) {
            _FLEXingPickerDisplayRow *methodRow = [_FLEXingPickerDisplayRow new];
            methodRow.isMethodRow = YES;
            methodRow.className   = group.className;
            methodRow.groupIndex  = (NSInteger)i;
            methodRow.method      = entry;
            [rows addObject:methodRow];
            hasMethodRow = YES;
        }
    }
    self.rows = rows;

    // 批量选择只在搜索结果里有方法行时可用（类模式没有可选方法）。
    if (!self.tableView.editing) {
        self.batchItem.enabled = hasMethodRow;
    } else {
        [self _updateBatchState];
    }
}

// ─── UITableViewDataSource / Delegate ────────────────────────────────────────

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    if (!self.treeMode) {
        return self.allClasses.count > 0 ? (NSInteger)self.allClasses.count : 1;
    }
    return self.rows.count > 0 ? (NSInteger)self.rows.count : 1;
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    if (self.treeMode && self.resultsTruncated) {
        return [NSString stringWithFormat:@"结果较多，仅显示前 %lu 个类；请输入更精确的关键词。",
                (unsigned long)kFLEXingPickerMaxGroups];
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    // 用 Subtitle 样式才能显示 typeEncoding 副标题
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"PickerCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"PickerCell"];
    }
    // 复用行可能残留上一行的箭头 / 自定义 accessory，先统一清干净。
    cell.accessoryType  = UITableViewCellAccessoryNone;
    cell.accessoryView  = nil;
    cell.indentationLevel = 0;
    cell.indentationWidth = 16;
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.numberOfLines = 1;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    FLEXingPickerResetCellTypography(cell);   // 复用行可能残留上一行的色点 / 等宽字体 / 富文本

    // ── 占位行 ───────────────────────────────────────────────────────────────
    if ((!self.treeMode && self.allClasses.count == 0) ||
        (self.treeMode && self.rows.count == 0)) {
        if (!self.treeMode) {
            cell.textLabel.text = @"正在加载类列表…";
        } else if (self.methodSearchAwaitingQuery) {
            cell.textLabel.text = @"输入关键词搜索方法";
        } else if (self.searchPending) {
            cell.textLabel.text = @"正在搜索类与方法…";
        } else {
            cell.textLabel.text = @"未找到匹配的类或方法";
        }
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = nil;
        return cell;
    }

    // ── 空查询：类名列表 ─────────────────────────────────────────────────────
    if (!self.treeMode) {
        NSString *name = self.allClasses[(NSUInteger)ip.row];
        FLEXingPickerDecorateClassCell(cell, name,
            [self.classRuleCounts[name] unsignedIntegerValue], nil);
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    // ── 搜索树 ───────────────────────────────────────────────────────────────
    _FLEXingPickerDisplayRow *row = self.rows[(NSUInteger)ip.row];

    if (row.isMethodRow) {
        _FLEXingMethodEntry *entry = row.method;
        // 方法模式没有类行分组，把类名写进副标题，避免同名方法分不清归属。
        BOOL methodOnly = (self.searchMode == FLEXingPickerSearchModeMethod);
        if (!methodOnly) cell.indentationLevel = 1;
        FLEXingPickerDecorateMethodCell(cell, entry, [self _builtCountForEntry:entry], YES,
                                        methodOnly ? row.className : nil);
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    NSUInteger classBuilt = [self.classRuleCounts[row.className] unsignedIntegerValue];
    if (row.methodCount > 0) {
        // 有匹配方法：点击行进入该类的完整方法列表；右侧 ▾ / ▸ 按钮单独负责
        // 展开 / 收起下方命中方法，避免「点类只是想看全部方法、结果把方法收起来了」。
        FLEXingPickerDecorateClassCell(cell, row.className, classBuilt,
            [NSString stringWithFormat:@"%ld 个匹配方法 · 点按进入全部方法", (long)row.methodCount]);
        UIButton *chevron = [UIButton buttonWithType:UIButtonTypeSystem];
        [chevron setTitle:(row.expanded ? @"▾" : @"▸") forState:UIControlStateNormal];
        chevron.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        chevron.tintColor = UIColor.secondaryLabelColor;
        chevron.frame = CGRectMake(0, 0, 44, 44);
        chevron.tag = row.groupIndex;
        [chevron addTarget:self action:@selector(_toggleGroupExpanded:)
          forControlEvents:UIControlEventTouchUpInside];
        cell.accessoryView = chevron;
    } else {
        FLEXingPickerDecorateClassCell(cell, row.className, classBuilt, nil);
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

// 批量态：只有方法行可勾选，类行 / 占位行不可选。
- (NSIndexPath *)tableView:(UITableView *)tv willSelectRowAtIndexPath:(NSIndexPath *)ip {
    if (!tv.editing) return ip;
    return [self _entryAtIndexPath:ip] ? ip : nil;
}

// iOS 13+ 两指拖选：本地已进入编辑多选态，直接放行并同步按钮文案。
- (BOOL)tableView:(UITableView *)tv
    shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)ip {
    return [self _entryAtIndexPath:ip] != nil;
}

- (void)tableView:(UITableView *)tv
    didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)ip {
    [self _updateBatchState];
}

- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)tv {
    [self _updateBatchState];
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    // 批量态不能 deselect，否则勾选会被自己立刻取消。
    if (tv.editing) {
        [self _updateBatchState];
        return;
    }
    [tv deselectRowAtIndexPath:ip animated:YES];

    // 空查询：老行为，进该类的完整方法列表。
    if (!self.treeMode) {
        if (self.allClasses.count == 0 ||
            ip.row >= (NSInteger)self.allClasses.count) return;
        [self _pushMethodListForClassName:self.allClasses[(NSUInteger)ip.row]];
        return;
    }

    if (self.rows.count == 0 || ip.row >= (NSInteger)self.rows.count) return;
    _FLEXingPickerDisplayRow *row = self.rows[(NSUInteger)ip.row];

    if (row.isMethodRow) {
        [self _confirmWithEntry:row.method];
        return;
    }

    // 类行：无论是否已有匹配方法，点按都进入该类的完整方法列表。
    // 下方命中方法的展开 / 收起由右侧 ▾ / ▸ 按钮负责（_toggleGroupExpanded:）。
    [self _pushMethodListForClassName:row.className];
}

/// 类行右侧 ▾ / ▸ 按钮：只切换下方命中方法的展开态，不跳页。
- (void)_toggleGroupExpanded:(UIButton *)sender {
    NSInteger groupIndex = sender.tag;
    if (groupIndex < 0 || groupIndex >= (NSInteger)self.groups.count) return;

    // 批量态下重建行会丢掉勾选：先按「类名 + 方法名 + 类/实例」记下已勾选方法，
    // 重建后重新定位选中，避免展开某个类时所有勾选被清空。
    NSMutableArray<NSString *> *selectedKeys = [NSMutableArray array];
    if (self.tableView.editing) {
        for (NSIndexPath *ip in self.tableView.indexPathsForSelectedRows) {
            _FLEXingMethodEntry *entry = [self _entryAtIndexPath:ip];
            if (!entry) continue;
            NSString *className = entry.ownerClass
                ? [NSString stringWithUTF8String:class_getName(entry.ownerClass)] : @"";
            [selectedKeys addObject:
                FLEXingRuleMethodIndexKey(className, entry.selectorName, entry.isClassMethod)];
        }
    }

    _FLEXingPickerGroup *group = self.groups[(NSUInteger)groupIndex];
    group.expanded = !group.expanded;
    [self _rebuildRows];
    [self.tableView reloadData];

    for (NSUInteger i = 0; i < self.rows.count; i++) {
        _FLEXingPickerDisplayRow *row = self.rows[i];
        if (!row.isMethodRow) continue;
        NSString *key = FLEXingRuleMethodIndexKey(row.method.ownerClass
                ? [NSString stringWithUTF8String:class_getName(row.method.ownerClass)] : @"",
                row.method.selectorName, row.method.isClassMethod);
        if (![selectedKeys containsObject:key]) continue;
        [self.tableView selectRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]
                                    animated:NO scrollPosition:UITableViewScrollPositionNone];
    }
    if (self.tableView.editing) [self _updateBatchState];
}

- (void)tableView:(UITableView *)tv didDeselectRowAtIndexPath:(NSIndexPath *)ip {
    if (tv.editing) [self _updateBatchState];
}

// ─── 跳转 ─────────────────────────────────────────────────────────────────────

- (void)_pushMethodListForClassName:(NSString *)className {
    Class cls = objc_getClass(className.UTF8String);
    if (!cls) return;

    FLEXingMethodListController *methodVC =
        [[FLEXingMethodListController alloc] initWithClass:cls bundleID:_bundleID];
    __weak typeof(self) weak = self;
    methodVC.onSaved = ^(FLEXingRule *rule) {
        if (weak.onSaved) weak.onSaved(rule);
        // 保存后只退回搜索列表（当前导航栈根页），不关闭整个选取弹窗：
        // 用户可以继续挑选其它方法，目标 App 的规则列表已在回调里刷新。
        [weak.navigationController popToRootViewControllerAnimated:YES];
    };
    [self.navigationController pushViewController:methodVC animated:YES];
}

/// 树里直接点方法：与「方法列表页」一致，不支持的签名先提示、允许继续。
- (void)_confirmWithEntry:(_FLEXingMethodEntry *)entry {
    if (!entry) return;

    NSString *unsupported = [FLEXingTypeEncoding unsupportedReasonForTypeEncoding:entry.typeEncoding];
    if (unsupported) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"阶段1不支持此签名"
            message:[NSString stringWithFormat:@"%@\n\n仍然可以创建规则，但安装时会提示不支持。", unsupported]
            preferredStyle:UIAlertControllerStyleAlert];
        __weak typeof(self) weak = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"仍然继续" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) { [weak _pushConfirmWithEntry:entry]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [self _pushConfirmWithEntry:entry];
}

- (void)_pushConfirmWithEntry:(_FLEXingMethodEntry *)entry {
    FLEXingRuleQuickConfirmController *confirm =
        [[FLEXingRuleQuickConfirmController alloc] initWithEntry:entry bundleID:_bundleID];
    __weak typeof(self) weak = self;
    confirm.onSaved = ^(FLEXingRule *rule) {
        if (weak.onSaved) weak.onSaved(rule);
        // 保存后只退回搜索列表，不关闭整个选取弹窗。
        [weak.navigationController popToRootViewControllerAnimated:YES];
    };
    [self.navigationController pushViewController:confirm animated:YES];
}

@end

// ─── FLEXingMethodListController（方法列表页）────────────────────────────────

@interface FLEXingMethodListController () <UISearchResultsUpdating, UIGestureRecognizerDelegate>
@property (nonatomic, assign) Class       targetClass;
@property (nonatomic, copy)   NSString   *bundleID;
@property (nonatomic, strong) NSArray<_FLEXingMethodEntry *> *allMethods;
@property (nonatomic, strong) NSArray<_FLEXingMethodEntry *> *filteredMethods;
@property (nonatomic, strong) UISearchController *searchController;
// 分段：0 = 实例方法，1 = 类方法
@property (nonatomic, strong) UISegmentedControl *segControl;
// 批量添加（多选模式）
@property (nonatomic, strong) UIBarButtonItem *selectButton;
@property (nonatomic, strong) UIBarButtonItem *doneButton;
@property (nonatomic, strong) UIBarButtonItem *addButton;
@property (nonatomic, assign) BOOL bridgeAvailable;
// 全选 / 两指拖选
/// 选择模式下的「全选 / 全不选」，放在导航栏左侧。
@property (nonatomic, strong) UIBarButtonItem *selectAllNavButton;
@property (nonatomic, assign) BOOL allSelected;
// 自定义多选：不依赖系统 editing 选择，单点/两指拖动都由自己的手势驱动。
@property (nonatomic, assign) BOOL selecting;
@property (nonatomic, strong) NSMutableSet<NSIndexPath *> *selectedIndexPaths;
@property (nonatomic, strong) UITapGestureRecognizer *selectionTapRecognizer;
@property (nonatomic, strong) UIPanGestureRecognizer *selectionPanRecognizer;
@property (nonatomic, assign) NSInteger lastDragRow;
@property (nonatomic, assign) BOOL dragSelectState;
// 借鉴 appfix：返回类型色点 + 漏斗筛选 + 已建规则标记
@property (nonatomic, copy)   NSDictionary<NSString *, NSNumber *> *methodRuleCounts;
/// -1 = 全部；否则为 FLEXingReturnGroup
@property (nonatomic, assign) NSInteger filterGroup;
@property (nonatomic, strong) UIBarButtonItem *filterItem;
- (void)_showBatchAlert:(NSString *)message;
@end

@implementation FLEXingMethodListController

- (instancetype)initWithClass:(Class)cls bundleID:(NSString *)bundleID {
    self = [super initWithStyle:UITableViewStylePlain];
    _targetClass = cls;
    _bundleID    = bundleID ?: @"";
    _filterGroup = -1;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = [NSString stringWithFormat:@"%s", class_getName(_targetClass)];
    self.tableView.backgroundColor = UIColor.systemBackgroundColor;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56;
    // 不用 registerClass，直接在 cellForRow 里创建 Subtitle 样式的 cell

    self.selectionTapRecognizer = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(_handleSelectionTap:)];
    self.selectionTapRecognizer.cancelsTouchesInView = NO;
    self.selectionTapRecognizer.delegate = self;
    self.selectionTapRecognizer.enabled = NO;
    // 挂在导航控制器视图上而不是 tableView：即使列表底部有浮层 / 空白带遮挡，
    // 单点也能落到手势上；坐标仍换算到 tableView，非行区域会返回 nil 自然忽略。
    UIView *tapHost = self.navigationController.view ?: self.tableView;
    [tapHost addGestureRecognizer:self.selectionTapRecognizer];

    // 两指拖动多选：自己按行区间补齐，避免快速拖动漏选。
    self.selectionPanRecognizer = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(_handleSelectionPan:)];
    self.selectionPanRecognizer.minimumNumberOfTouches = 2;
    self.selectionPanRecognizer.maximumNumberOfTouches = 2;
    self.selectionPanRecognizer.cancelsTouchesInView = NO;
    self.selectionPanRecognizer.delegate = self;
    self.selectionPanRecognizer.enabled = NO;
    [self.tableView addGestureRecognizer:self.selectionPanRecognizer];

    // 导航栏空间有限：固定宽度 + 短标题，避免 modal / 窄屏下标题视图被挤压导致整页变形。
    _segControl = [[UISegmentedControl alloc]
        initWithItems:@[@"实例 (-)", @"类 (+)"]];
    _segControl.selectedSegmentIndex = 0;
    [_segControl addTarget:self action:@selector(_segChanged)
        forControlEvents:UIControlEventValueChanged];
    _segControl.apportionsSegmentWidthsByContent = NO;
    // titleView 由导航栏按 frame 布局；这里直接给固定宽度，避免与导航栏自动布局冲突。
    _segControl.frame = CGRectMake(0, 0, 176, 32);
    self.navigationItem.titleView = _segControl;

    // 搜索
    _searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    _searchController.searchResultsUpdater = self;
    _searchController.obscuresBackgroundDuringPresentation = NO;
    // 搜索激活时保持导航栏可见，否则分段控件和右侧「选择」按钮会一起被盖掉。
    _searchController.hidesNavigationBarDuringPresentation = NO;
    _searchController.searchBar.placeholder = @"空格分层：类名 方法名";
    self.navigationItem.searchController = _searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = YES;
    self.definesPresentationContext = YES;

    // 批量添加：FLEXingRuleBridge 只在注入侧编译，用运行时查找避免 Manager 链接失败
    Class bridgeClass = NSClassFromString(@"FLEXingRuleBridge");
    self.bridgeAvailable = (bridgeClass != Nil);
    if (self.bridgeAvailable) {
        self.selectButton = [[UIBarButtonItem alloc]
            initWithTitle:@"选择" style:UIBarButtonItemStylePlain
                   target:self action:@selector(_enterSelectMode)];
    }
    // 漏斗：按返回类型只看某一类方法（菜单在 _refreshFilterMenu 里按当前计数重建）
    self.filterItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"line.3.horizontal.decrease.circle"]
                style:UIBarButtonItemStylePlain
               target:nil action:nil];
    self.filterItem.accessibilityLabel = @"按返回类型筛选";
    self.navigationItem.rightBarButtonItems = [self _normalRightBarItems];
    self.doneButton = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(_exitSelectMode)];
    self.addButton = [[UIBarButtonItem alloc]
        initWithTitle:@"添加所选" style:UIBarButtonItemStyleDone
                target:self action:@selector(_addSelected)];
    self.addButton.enabled = NO;

    // 全选 / 全不选（导航栏左侧，选择模式显示）
    self.selectAllNavButton = [[UIBarButtonItem alloc]
        initWithTitle:@"全选" style:UIBarButtonItemStylePlain
               target:self action:@selector(_toggleSelectAll)];

    // 「选择 / 全选 / 添加所选 / 完成」统一字体与颜色，不跟随宿主 App 的 appearance。
    // 选择模式下才会挂上 navigationItem，这里先把四个按钮逐个写死属性。
    FLEXingStyleBarButtonItem(self.selectButton, nil);
    FLEXingStyleBarButtonItem(self.doneButton, nil);
    FLEXingStyleBarButtonItem(self.addButton, nil);
    FLEXingStyleBarButtonItem(self.selectAllNavButton, nil);
    FLEXingStyleBarButtonItem(self.filterItem, nil);
    FLEXingApplyUniformAppearance(self);
    [self _reloadRuleIndex];
    [self _reloadMethods];
}

// ─── 色点 / 漏斗 / 已建标记 ──────────────────────────────────────────────────

- (NSArray<UIBarButtonItem *> *)_normalRightBarItems {
    NSMutableArray<UIBarButtonItem *> *items = [NSMutableArray array];
    // rightBarButtonItems 从右往左排：「选择」在最右，漏斗在它左边
    if (self.bridgeAvailable && self.selectButton) [items addObject:self.selectButton];
    if (self.filterItem) [items addObject:self.filterItem];
    return items;
}

- (void)_reloadRuleIndex {
    self.methodRuleCounts = [[FLEXingRuleStore sharedStore] methodRuleCountsForBundle:_bundleID];
}

- (NSUInteger)_builtCountForEntry:(_FLEXingMethodEntry *)entry {
    NSString *className = [NSString stringWithUTF8String:class_getName(_targetClass)];
    return [self.methodRuleCounts[FLEXingRuleMethodIndexKey(className, entry.selectorName, entry.isClassMethod)]
            unsignedIntegerValue];
}

/// 按当前段（实例 / 类）的全部方法统计各返回类型数量，重建漏斗菜单。
- (void)_refreshFilterMenu {
    NSInteger counts[16] = {0};
    for (_FLEXingMethodEntry *e in _allMethods) {
        NSInteger g = [FLEXingTypeEncoding returnGroupForTypeEncoding:e.typeEncoding];
        if (g >= 0 && g < FLEXingReturnGroupCount) counts[g]++;
    }

    __weak typeof(self) weak = self;
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray array];
    UIAction *all = [UIAction actionWithTitle:[NSString stringWithFormat:@"全部（%lu）", (unsigned long)_allMethods.count]
                                        image:nil identifier:nil
                                      handler:^(__kindof UIAction *action) {
        weak.filterGroup = -1;
        [weak _applyFilters];
    }];
    all.state = self.filterGroup < 0 ? UIMenuElementStateOn : UIMenuElementStateOff;
    [actions addObject:all];

    // 显示顺序：最常改的 BOOL / 整数 / 小数在前
    NSArray<NSNumber *> *order = @[@(FLEXingReturnGroupBool), @(FLEXingReturnGroupInteger),
                                   @(FLEXingReturnGroupFloat), @(FLEXingReturnGroupObject),
                                   @(FLEXingReturnGroupVoid), @(FLEXingReturnGroupPointer),
                                   @(FLEXingReturnGroupStruct), @(FLEXingReturnGroupUnknown)];
    UIImage *dot = [FLEXingTypeEncoding returnGroupDotImage];
    for (NSNumber *n in order) {
        NSInteger g = n.integerValue;
        if (counts[g] == 0) continue;
        UIImage *icon = [dot imageWithTintColor:[FLEXingTypeEncoding colorForReturnGroup:g]
                                  renderingMode:UIImageRenderingModeAlwaysOriginal];
        UIAction *action = [UIAction actionWithTitle:[NSString stringWithFormat:@"%@（%ld）",
                                                      [FLEXingTypeEncoding titleForReturnGroup:g], (long)counts[g]]
                                               image:icon identifier:nil
                                             handler:^(__kindof UIAction *a) {
            weak.filterGroup = g;
            [weak _applyFilters];
        }];
        action.state = self.filterGroup == g ? UIMenuElementStateOn : UIMenuElementStateOff;
        [actions addObject:action];
    }
    self.filterItem.menu = [UIMenu menuWithTitle:@"按返回类型筛选" children:actions];
    self.filterItem.image = [UIImage systemImageNamed:self.filterGroup < 0
        ? @"line.3.horizontal.decrease.circle" : @"line.3.horizontal.decrease.circle.fill"];
}

/// 搜索关键词 + 返回类型两道过滤；数据或条件变化后统一走这里。
- (void)_applyFilters {
    NSArray<NSString *> *tokens = [FLEXingPathSearch tokensForQuery:_searchController.searchBar.text];
    NSString *owner = NSStringFromClass(_targetClass) ?: @"";
    NSMutableArray<_FLEXingMethodEntry *> *filtered = [NSMutableArray array];
    for (_FLEXingMethodEntry *entry in _allMethods) {
        if (self.filterGroup >= 0 &&
            [FLEXingTypeEncoding returnGroupForTypeEncoding:entry.typeEncoding] != self.filterGroup) continue;
        // 一级类名 → 二级方法名：例如 "ad load" 命中 AdManager 里的 loadXxx。
        if (tokens.count > 0 &&
            ![FLEXingPathSearch matchesTokens:tokens levels:@[owner, entry.selectorName ?: @""]]) continue;
        [filtered addObject:entry];
    }
    _filteredMethods = filtered;
    // 过滤后行号变化，旧 indexPath 不再指向原方法，必须清空。
    [self.selectedIndexPaths removeAllObjects];
    self.allSelected = NO;
    self.selectAllNavButton.title = @"全选";
    [self _refreshFilterMenu];
    [self.tableView reloadData];
    if (self.selecting) [self _updateAddButton];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat width = self.tableView.bounds.size.width;
    if (width <= 0) return;
    UIView *footer = self.tableView.tableFooterView;
    if (footer && fabs(footer.bounds.size.width - width) < 0.5) return;
    self.tableView.tableFooterView = FLEXingPickerLegendFooter(width);
}

// 手势挂在 navigationController.view 上，离开页面时必须关掉，避免返回后
// 残留的手势继续响应（target 失效）或误触其他页面。
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.selectionTapRecognizer.enabled = self.selecting;
    self.selectionPanRecognizer.enabled = self.selecting;
    FLEXingApplyUniformAppearance(self);
    // 从确认页保存规则后返回：刷新「✎ 已建」标记
    [self _reloadRuleIndex];
    [self.tableView reloadData];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.selectionTapRecognizer.enabled = NO;
    self.selectionPanRecognizer.enabled = NO;
}

// ─── 批量多选模式 ─────────────────────────────────────────────────────────────

- (void)_enterSelectMode {
    // 完全自管选择：不进入系统 editing，避免模态/浮层里系统选择手势吞掉单点。
    self.selecting = YES;
    [self.selectedIndexPaths removeAllObjects];
    self.selectionTapRecognizer.enabled = YES;
    self.selectionPanRecognizer.enabled = YES;
    self.allSelected = NO;
    self.selectAllNavButton.title = @"全选";

    // 选择模式全部走导航栏：左侧全选，右侧完成 + 添加所选。
    // 不再使用底部自定义操作条，彻底避开 form sheet / 浮层裁剪导致点不到的问题。
    self.navigationItem.titleView = nil;
    self.title = @"选择方法";
    self.navigationItem.leftBarButtonItem = self.selectAllNavButton;
    self.navigationItem.rightBarButtonItems = @[self.doneButton, self.addButton];

    // 已创建的 cell 不会自动重算 accessoryType；这里重载一次让勾选态生效。
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.tableView reloadData];
    });
    [self _updateAddButton];
}

- (void)_exitSelectMode {
    self.selecting = NO;
    [self.selectedIndexPaths removeAllObjects];
    self.selectionTapRecognizer.enabled = NO;
    self.selectionPanRecognizer.enabled = NO;
    self.allSelected = NO;
    self.selectAllNavButton.title = @"全选";

    self.navigationItem.leftBarButtonItem = nil;
    self.navigationItem.rightBarButtonItems = [self _normalRightBarItems];
    self.navigationItem.titleView = self.segControl;
    self.title = NSStringFromClass(self.targetClass);
    [self.tableView reloadData];
}

- (NSMutableSet<NSIndexPath *> *)selectedIndexPaths {
    if (!_selectedIndexPaths) _selectedIndexPaths = [NSMutableSet set];
    return _selectedIndexPaths;
}

- (BOOL)_isRowSelectable:(NSIndexPath *)indexPath {
    return self.selecting && _filteredMethods.count > 0 &&
        indexPath.row >= 0 && indexPath.row < (NSInteger)_filteredMethods.count;
}

- (void)_setSelected:(BOOL)selected forIndexPath:(NSIndexPath *)indexPath {
    if (![self _isRowSelectable:indexPath]) return;
    if (selected) [self.selectedIndexPaths addObject:indexPath];
    else [self.selectedIndexPaths removeObject:indexPath];

    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];
    if (cell) {
        cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark
                                      : UITableViewCellAccessoryNone;
        _FLEXingMethodEntry *entry = _filteredMethods[(NSUInteger)indexPath.row];
        BOOL unsupported = [FLEXingTypeEncoding
            unsupportedReasonForTypeEncoding:entry.typeEncoding] != nil;
        if (selected || unsupported) {
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
        } else {
            cell.textLabel.textColor = [self _builtCountForEntry:entry] > 0
                ? UIColor.systemBlueColor : UIColor.labelColor;
        }
    }
}

- (void)_handleSelectionTap:(UITapGestureRecognizer *)gesture {
    if (!self.selecting) return;
    CGPoint point = [gesture locationInView:self.tableView];
    NSIndexPath *indexPath = [self.tableView indexPathForRowAtPoint:point];
    if (![self _isRowSelectable:indexPath]) return;

    BOOL selected = ![self.selectedIndexPaths containsObject:indexPath];
    [self _setSelected:selected forIndexPath:indexPath];
    [self _updateAddButton];
}

- (void)_handleSelectionPan:(UIPanGestureRecognizer *)gesture {
    if (!self.selecting) return;
    CGPoint point = [gesture locationInView:self.tableView];
    NSIndexPath *indexPath = [self.tableView indexPathForRowAtPoint:point];
    if (![self _isRowSelectable:indexPath]) return;

    if (gesture.state == UIGestureRecognizerStateBegan) {
        // 初始行的反向状态决定整段拖动是“选”还是“取消选”。
        self.dragSelectState = ![self.selectedIndexPaths containsObject:indexPath];
        self.lastDragRow = indexPath.row;
        [self _setSelected:self.dragSelectState forIndexPath:indexPath];
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        NSInteger from = MIN(self.lastDragRow, indexPath.row);
        NSInteger to = MAX(self.lastDragRow, indexPath.row);
        for (NSInteger row = from; row <= to; row++) {
            [self _setSelected:self.dragSelectState
                  forIndexPath:[NSIndexPath indexPathForRow:row inSection:0]];
        }
        self.lastDragRow = indexPath.row;
    }
    [self _updateAddButton];
}

// 单点手势挂在导航控制器视图上，能覆盖列表底部的浮层/空白带；但它同时也会
// 收到导航栏「全选 / 全不选」「添加所选」「完成」等按钮的触摸，并把这些触摸
// 按表格坐标换算成某一行，导致刚点完全选又少勾一个、或点了全不选仍残留勾选。
// 这里直接拒绝落在控件/导航栏/工具栏上的触摸，按钮的点击交还给 UIBarButtonItem。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer != self.selectionTapRecognizer) return YES;
    UIView *view = touch.view;
    while (view) {
        if ([view isKindOfClass:UIControl.class]) return NO;
        if ([view isKindOfClass:UINavigationBar.class]) return NO;
        if ([view isKindOfClass:UIToolbar.class]) return NO;
        view = view.superview;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (void)_toggleSelectAll {
    if (_filteredMethods.count == 0) {
        [self _showBatchAlert:@"当前没有可添加的方法。"];
        return;
    }
    // 直接按“已选数量是否覆盖全部行”决定，而不是依赖上一次的 allSelected 标记：
    // 手势/搜索可能让标记与实际选择短暂不同步，按实际数量判断才能保证
    // 点「全选」一定是全选、点「全不选」一定清空。
    BOOL selectAll = self.selectedIndexPaths.count < (NSUInteger)_filteredMethods.count;
    self.allSelected = selectAll;
    self.selectAllNavButton.title = selectAll ? @"全不选" : @"全选";

    [self.selectedIndexPaths removeAllObjects];
    if (selectAll) {
        NSInteger rows = (NSInteger)_filteredMethods.count;
        for (NSInteger row = 0; row < rows; row++) {
            [self.selectedIndexPaths addObject:
                [NSIndexPath indexPathForRow:row inSection:0]];
        }
    }
    [self.tableView reloadData];
    [self _updateAddButton];
}

// iOS 13+ 原生两指拖选：开始时进入现有多选模式，单指始终只负责滚动或点选。
- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    return self.bridgeAvailable && _filteredMethods.count > 0;
}

- (void)tableView:(UITableView *)tableView
didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if (!self.selecting) {
        [self _enterSelectMode];
    }
}

- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)tableView {
    [self _updateAddButton];
}

- (void)_updateAddButton {
    NSUInteger count = self.selectedIndexPaths.count;
    // 手动点选可能让「全选」状态失真，这里统一同步按钮文案。
    BOOL allSelected = _filteredMethods.count > 0 &&
        count == _filteredMethods.count;
    self.allSelected = allSelected;
    self.selectAllNavButton.title = allSelected ? @"全不选" : @"全选";
    self.addButton.enabled = count > 0;
    self.addButton.title = count > 0
        ? [NSString stringWithFormat:@"添加所选（%lu）", (unsigned long)count]
        : @"添加所选";
}

- (void)_addSelected {
    NSArray<NSIndexPath *> *selected = [[self.selectedIndexPaths allObjects]
        sortedArrayUsingComparator:^NSComparisonResult(NSIndexPath *a, NSIndexPath *b) {
            return [a compare:b];
        }];
    if (selected.count == 0) {
        [self _showBatchAlert:@"请先勾选要添加的方法。"];
        return;
    }

    NSString *className = [NSString stringWithFormat:@"%s", class_getName(_targetClass)];
    NSMutableArray<NSDictionary *> *drafts = [NSMutableArray arrayWithCapacity:selected.count];
    for (NSIndexPath *ip in selected) {
        if (ip.row < 0 || ip.row >= (NSInteger)_filteredMethods.count) continue;
        _FLEXingMethodEntry *e = _filteredMethods[(NSUInteger)ip.row];
        // kind: 4 = 实例方法(FLEXMetadataKindMethods)，5 = 类方法(FLEXMetadataKindClassMethods)
        [drafts addObject:@{
            @"kind":         @(e.isClassMethod ? 5 : 4),
            @"className":    className ?: @"",
            @"name":         e.selectorName ?: @"",
            @"typeEncoding": e.typeEncoding ?: @"",
        }];
    }
    if (drafts.count == 0) {
        [self _showBatchAlert:@"所选方法无法生成规则草稿。"];
        return;
    }

    // 动态调用 +[FLEXingRuleBridge batchAddRuleDrafts:fromViewController:]，
    // 避免在未链接该类的 Manager 目标里产生未定义符号。
    Class bridgeClass = NSClassFromString(@"FLEXingRuleBridge");
    SEL batchSel = NSSelectorFromString(@"batchAddRuleDrafts:fromViewController:");
    BOOL bridgeAvailable = (bridgeClass != Nil) && [bridgeClass respondsToSelector:batchSel];

    [self _exitSelectMode];

    if (!bridgeAvailable) {
        // 以前这里直接跳过，用户只会看到「点了没反应」。
        [self _showBatchAlert:@"当前运行环境不支持批量添加规则，请在目标 App 的 FLEX 面板中操作。"];
        return;
    }

    // 等退出选择态的界面更新完成后的下一轮主循环再调用桥接，避免过渡中
    // present 被系统丢弃，表现为点击「添加所选」没有任何反应。
    dispatch_async(dispatch_get_main_queue(), ^{
        ((void(*)(id, SEL, NSArray *, UIViewController *))
            [bridgeClass methodForSelector:batchSel])(bridgeClass, batchSel, drafts, self);
    });
}

- (void)_showBatchAlert:(NSString *)message {
    if (self.presentedViewController) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"批量添加"
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)_segChanged {
    // 切换段时退出多选（实例/类方法的选择互不相干）
    if (self.selecting) [self _exitSelectMode];
    // 切换段时清空搜索并重载
    _searchController.searchBar.text = @"";
    [self _reloadMethods];
}

// ─── 枚举方法 ─────────────────────────────────────────────────────────────────

- (void)_reloadMethods {
    BOOL wantClassMethods = (_segControl.selectedSegmentIndex == 1);
    // 类方法查元类
    Class lookupClass = wantClassMethods ? object_getClass(_targetClass) : _targetClass;

    unsigned int count = 0;
    Method *methods = class_copyMethodList(lookupClass, &count);

    NSMutableArray<_FLEXingMethodEntry *> *entries =
        [NSMutableArray arrayWithCapacity:count];

    for (unsigned int i = 0; i < count; i++) {
        Method m = methods[i];
        SEL sel  = method_getName(m);
        const char *enc = method_getTypeEncoding(m);

        _FLEXingMethodEntry *e = [_FLEXingMethodEntry new];
        e.selectorName  = NSStringFromSelector(sel);
        e.typeEncoding  = enc ? [NSString stringWithUTF8String:enc] : @"";
        e.isClassMethod = wantClassMethods;
        e.ownerClass    = _targetClass;
        [entries addObject:e];
    }
    free(methods);

    // 按方法名排序
    [entries sortUsingComparator:^NSComparisonResult(_FLEXingMethodEntry *a, _FLEXingMethodEntry *b) {
        return [a.selectorName compare:b.selectorName];
    }];

    _allMethods      = [entries copy];
    // 换段后上一段的类型筛选可能没有对应方法，回到「全部」避免空表。
    self.filterGroup = -1;
    // 数据换了，旧 indexPath 全部失效：_applyFilters 内会清空选择并刷新。
    [self _applyFilters];
}

// ─── UISearchResultsUpdating ──────────────────────────────────────────────────

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    // 关键词与返回类型筛选合并处理（见 _applyFilters）
    [self _applyFilters];
}

// ─── UITableViewDataSource / Delegate ────────────────────────────────────────

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return (NSInteger)_filteredMethods.count ?: 1;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    // 用 Subtitle 样式才能显示 detailTextLabel
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"MethodCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc]
            initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"MethodCell"];
    }
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.numberOfLines = 1;
    FLEXingPickerResetCellTypography(cell);   // 复用行可能残留上一行的色点 / 等宽字体 / 富文本

    if (_filteredMethods.count == 0) {
        cell.textLabel.text = self.filterGroup >= 0
            ? [NSString stringWithFormat:@"没有返回「%@」的方法",
               [FLEXingTypeEncoding titleForReturnGroup:self.filterGroup]]
            : @"无方法";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    _FLEXingMethodEntry *e = _filteredMethods[(NSUInteger)ip.row];
    // 色点（返回类型）+ ★ 关键开关 + ✎ 已建 + 可读签名，统一由装饰函数处理
    FLEXingPickerDecorateMethodCell(cell, e, [self _builtCountForEntry:e], NO, nil);
    NSString *unsupported = [FLEXingTypeEncoding unsupportedReasonForTypeEncoding:e.typeEncoding];
    // 选择态由 selectedIndexPaths 驱动；非选择态才显示右侧箭头。
    BOOL rowSelected = [self.selectedIndexPaths containsObject:ip];
    if (self.selecting) {
        cell.accessoryType = rowSelected ? UITableViewCellAccessoryCheckmark
                                         : UITableViewCellAccessoryNone;
        if (rowSelected && !unsupported) {
            cell.textLabel.textColor = UIColor.secondaryLabelColor;
        }
    } else {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    // 选择模式下由自定义手势负责勾选；这里只清掉系统高亮，避免误入确认页。
    if (self.selecting) {
        [tv deselectRowAtIndexPath:ip animated:NO];
        return;
    }
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (_filteredMethods.count == 0) return;

    _FLEXingMethodEntry *e = _filteredMethods[(NSUInteger)ip.row];

    // 阶段1不支持的签名：提示但允许进入（用户可仍然保存规则，installRule 会给出详细错误）
    NSString *unsupported = [FLEXingTypeEncoding unsupportedReasonForTypeEncoding:e.typeEncoding];
    if (unsupported) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"阶段1不支持此签名"
            message:[NSString stringWithFormat:@"%@\n\n仍然可以创建规则，但安装时会提示不支持。", unsupported]
            preferredStyle:UIAlertControllerStyleAlert];
        __weak typeof(self) weak = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"仍然继续" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) { [weak _pushConfirmWithEntry:e]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    [self _pushConfirmWithEntry:e];
}

- (void)_pushConfirmWithEntry:(_FLEXingMethodEntry *)e {
    FLEXingRuleQuickConfirmController *confirm =
        [[FLEXingRuleQuickConfirmController alloc] initWithEntry:e bundleID:_bundleID];
    confirm.onSaved = self.onSaved;
    [self.navigationController pushViewController:confirm animated:YES];
}

@end

// ─── FLEXingRuleQuickConfirmController（快速确认页）──────────────────────────

typedef NS_ENUM(NSInteger, _QCSection) {
    _QCSectionMethod  = 0,   // 只读：类名 / selector / typeEncoding / Hook 模板
    _QCSectionAction  = 1,   // action + 值类型 + 字面量 + abiValidated
    _QCSectionSave    = 2,   // 保存按钮
};

/// 按方法实际返回类型给出允许的值类型；不列出与 ABI 不符的选项。
static NSArray<NSNumber *> *FLEXingQCAllowedValueTypes(NSString *encoding) {
    char ret = encoding.UTF8String[0];
    if (ret == '#') {
        return @[@(FLEXingRuleValueTypeClass), @(FLEXingRuleValueTypeNull)];
    }
    if (FLEXingRuleTypeEncodingIsCGRect(encoding)) {
        return @[@(FLEXingRuleValueTypeCGRect)];
    }
    if (ret == '@') {
        return @[@(FLEXingRuleValueTypeObject), @(FLEXingRuleValueTypeString), @(FLEXingRuleValueTypeNull)];
    }
    if (ret == 'B' || ret == 'c' || ret == 'C') {
        return @[@(FLEXingRuleValueTypeBoolean), @(FLEXingRuleValueTypeInteger)];
    }
    if (ret == 'f' || ret == 'd') {
        return @[@(FLEXingRuleValueTypeFloating)];
    }
    if (ret == 'i' || ret == 'I' || ret == 's' || ret == 'S' ||
        ret == 'l' || ret == 'L' || ret == 'q' || ret == 'Q') {
        return @[@(FLEXingRuleValueTypeInteger), @(FLEXingRuleValueTypeBoolean)];
    }
    return @[@(FLEXingRuleValueTypeVoid)];
}

/// 把 Objective-C typeEncoding 切成类型 token（跳过数字偏移，结构体/带引号类名整段保留）。
static NSArray<NSString *> *FLEXingQCTypeTokens(NSString *encoding) {
    const char *s = encoding.UTF8String;
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    for (const char *p = s; *p != '\0'; ) {
        if (*p >= '0' && *p <= '9') { p++; continue; }
        char c = *p;
        NSUInteger len = 1;
        if (c == '{' || c == '(') {
            char open = c, close = (c == '{') ? '}' : ')';
            int depth = 0;
            const char *cursor = p;
            while (*cursor != '\0') {
                if (*cursor == open) depth++;
                if (*cursor == close) depth--;
                cursor++;
                if (depth == 0) break;
            }
            if (depth == 0) len = (NSUInteger)(cursor - p);
        } else if (c == '@' && p[1] == '"') {
            const char *end = strchr(p + 2, '"');
            if (end) len = (NSUInteger)(end - p + 2);
        }
        char buffer[256];
        NSUInteger copyLen = MIN(len, sizeof(buffer) - 1);
        memcpy(buffer, p, copyLen);
        buffer[copyLen] = '\0';
        [tokens addObject:[NSString stringWithUTF8String:buffer]];
        p += len;
    }
    return tokens;
}

/// 类型编码 → Logos 声明类型。未识别的类型退回 id，并 deliberately 不生成 %orig 返回值。
static NSString *FLEXingQCHookType(NSString *token) {
    char c = token.UTF8String[0];
    switch (c) {
        case 'v': return @"void";
        case '#': return @"Class";
        case 'B': case 'c': case 'C': return @"BOOL";
        case 'i': case 'I': case 's': case 'S': return @"int";
        case 'l': case 'L': return @"long";
        case 'q': case 'Q': return @"long long";
        case 'f': return @"float";
        case 'd': return @"double";
        case ':': return @"SEL";
        case '{': return FLEXingRuleTypeEncodingIsCGRect(token) ? @"CGRect" : @"id";
        default:  return @"id";
    }
}

@interface FLEXingRuleQuickConfirmController ()
@property (nonatomic, strong) _FLEXingMethodEntry *entry;
@property (nonatomic, copy)   NSString             *bundleID;
@property (nonatomic, strong) FLEXingRule          *draft;
@end

@implementation FLEXingRuleQuickConfirmController

- (instancetype)initWithEntry:(_FLEXingMethodEntry *)entry bundleID:(NSString *)bundleID {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    _entry    = entry;
    _bundleID = bundleID ?: @"";

    // 预填草稿
    _draft = [FLEXingRule newLocalRuleForBundle:_bundleID];
    _draft.className    = [NSString stringWithFormat:@"%s", class_getName(entry.ownerClass)];
    _draft.selector     = entry.selectorName;
    _draft.typeEncoding = entry.typeEncoding;
    _draft.isClassMethod = entry.isClassMethod;
    _draft.action       = FLEXingRuleActionSkip;
    _draft.valueType    = FLEXingRuleValueTypeForTypeEncoding(entry.typeEncoding);
    _draft.value        = FLEXingRuleDefaultValueForValueType(_draft.valueType);
    _draft.abiValidated = YES;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"快速确认";
    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
}

// ─── Sections / Rows ─────────────────────────────────────────────────────────

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 3; }

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    switch (s) {
        case _QCSectionMethod: return @"已选方法（只读）";
        case _QCSectionAction: return @"规则设置";
        case _QCSectionSave:   return nil;
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (s == _QCSectionAction) {
        return @"ABI已验证：表示你已在实机确认此方法签名与 typeEncoding 一致，安装时才允许激活规则。Class/CGRect 只在 ABI 已验证且返回类型精确匹配时才会安装。";
    }
    return nil;
}

- (BOOL)_showsValueRows {
    return _draft.action == FLEXingRuleActionReturnValue;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    switch (s) {
        case _QCSectionMethod: return 4; // className, selector, typeEncoding, Hook 模板
        case _QCSectionAction: return [self _showsValueRows] ? 4 : 2; // action, [valueType, value,] abiValidated
        case _QCSectionSave:   return 1; // 保存
        default: return 0;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    switch (ip.section) {
        case _QCSectionMethod: {
            if (ip.row == 0) {
                cell.textLabel.text = @"类名";
                cell.detailTextLabel.text = _draft.className;
            } else if (ip.row == 1) {
                cell.textLabel.text = _draft.isClassMethod ? @"方法（+）" : @"方法（-）";
                cell.detailTextLabel.text = _draft.selector;
            } else if (ip.row == 3) {
                cell.textLabel.text = @"复制 Hook 模板";
                cell.detailTextLabel.text = @"Logos /  %orig 按返回类型生成";
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                cell.textLabel.textColor = UIColor.labelColor;
                cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
                break;
            } else {
                cell.textLabel.text = @"typeEncoding";
                cell.detailTextLabel.text = _draft.typeEncoding;
                // 显示可读描述
                NSString *readable = [FLEXingTypeEncoding readableDescriptionForTypeEncoding:_draft.typeEncoding];
                cell.textLabel.text = [NSString stringWithFormat:@"编码 %@", readable];
            }
            cell.textLabel.textColor    = UIColor.labelColor;
            cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
            break;
        }

        case _QCSectionAction: {
            if (ip.row == 0) {
                // action 选择
                cell.textLabel.text = @"动作";
                cell.detailTextLabel.text = [self _actionShortName:_draft.action];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if ([self _showsValueRows] && ip.row == 1) {
                cell.textLabel.text = @"返回值类型";
                cell.detailTextLabel.text = FLEXingRuleValueTypeShortName(_draft.valueType);
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if ([self _showsValueRows] && ip.row == 2) {
                cell.textLabel.text = @"返回值";
                cell.detailTextLabel.text = _draft.value.length > 0 ? _draft.value : @"(未设置)";
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else {
                // abiValidated 开关
                cell.textLabel.text = @"ABI 已验证";
                UISwitch *sw = [[UISwitch alloc] init];
                sw.on = _draft.abiValidated;
                [sw addTarget:self action:@selector(_toggleABI:)
                    forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = sw;
            }
            break;
        }

        case _QCSectionSave: {
            cell.textLabel.text = @"保存规则";
            cell.textLabel.textAlignment = NSTextAlignmentCenter;
            cell.textLabel.textColor = UIColor.systemBlueColor;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            break;
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];

    if (ip.section == _QCSectionMethod && ip.row == 3) {
        [self _copyHookTemplate];
        return;
    }
    if (ip.section == _QCSectionAction && ip.row == 0) {
        [self _pickAction];
        return;
    }
    if (ip.section == _QCSectionAction && [self _showsValueRows] && ip.row == 1) {
        [self _pickValueType];
        return;
    }
    if (ip.section == _QCSectionAction && [self _showsValueRows] && ip.row == 2) {
        [self _editValue];
        return;
    }
    if (ip.section == _QCSectionSave) {
        [self _save];
        return;
    }
}

// ─── action 选择 ──────────────────────────────────────────────────────────────

- (void)_pickAction {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"选择动作" message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];

    // L1 常用动作（根据 typeEncoding 返回值类型过滤出合理选项）
    NSArray<NSNumber *> *actions = @[
        @(FLEXingRuleActionSkip),
        @(FLEXingRuleActionReturnValue),
        @(FLEXingRuleActionSetArgument),
        @(FLEXingRuleActionCallOrigThenOverride),
    ];

    for (NSNumber *key in actions) {
        FLEXingRuleAction act = (FLEXingRuleAction)key.integerValue;
        NSString *name = [self _actionShortName:act];
        BOOL current = (_draft.action == act);
        NSString *title = current ? [NSString stringWithFormat:@"✓ %@", name] : name;
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                self->_draft.action = act;
                // 自动设置 layer（L1 方法选取，始终 L1）
                self->_draft.layer = FLEXingRuleLayerL1;
                // 如果 returnValue 且 void 返回，自动切 valueType
                if (act == FLEXingRuleActionReturnValue &&
                    self->_draft.typeEncoding.length > 0 &&
                    self->_draft.typeEncoding.UTF8String[0] == 'v') {
                    // void 方法做 returnValue 没意义，自动改 skip
                    self->_draft.action = FLEXingRuleActionSkip;
                }
                [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:_QCSectionAction]
                             withRowAnimation:UITableViewRowAnimationNone];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_toggleABI:(UISwitch *)sw {
    _draft.abiValidated = sw.on;
}

/// 只列出与 methods 返回类型兼容的 valueType，避免手滑选到 ABI 不符的类型。
- (void)_pickValueType {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"返回值类型"
        message:@"按方法的实际返回类型筛选；Class/CGRect 需 ABI 已验证才会安装"
        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSNumber *item in FLEXingQCAllowedValueTypes(_draft.typeEncoding)) {
        FLEXingRuleValueType type = (FLEXingRuleValueType)item.integerValue;
        NSString *title = type == _draft.valueType
            ? [NSString stringWithFormat:@"✓ %@", FLEXingRuleValueTypeShortName(type)]
            : FLEXingRuleValueTypeShortName(type);
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) {
                if (type != self->_draft.valueType) {
                    self->_draft.valueType = type;
                    self->_draft.value = FLEXingRuleDefaultValueForValueType(type);
                }
                [self.tableView reloadData];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_editValue {
    NSString *hint = _draft.valueType == FLEXingRuleValueTypeCGRect
        ? @"{x,y,w,h} 或 {{x, y}, {w, h}}" : @"";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"返回值"
        message:hint preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = self->_draft.value ?: @"";
        field.placeholder = FLEXingRuleValueTypeShortName(self->_draft.valueType);
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            self->_draft.value = alert.textFields.firstObject.text ?: @"";
            [self.tableView reloadData];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

/// 生成类型正确的 Logos 模板：%orig 的赋值类型必须跟返回类型一致。
/// ReveFlex 式 `id result = %orig` 对 BOOL/CGRect 是 ABI 错误，这里按编码分派。
- (void)_copyHookTemplate {
    NSArray<NSString *> *tokens = FLEXingQCTypeTokens(_draft.typeEncoding ?: @"");
    NSString *returnType = tokens.count > 0 ? FLEXingQCHookType(tokens[0]) : @"id";
    NSArray<NSString *> *selectorParts = [_draft.selector componentsSeparatedByString:@":"];
    NSMutableString *signature = [NSMutableString stringWithFormat:@"%@ (%@)",
        _draft.isClassMethod ? @"+" : @"-", returnType];

    if (tokens.count > 3) {
        NSUInteger argIndex = 0;
        for (NSUInteger i = 3; i < tokens.count; i++) {
            NSString *name = argIndex < selectorParts.count - 1 ? selectorParts[argIndex] : @"";
            [signature appendFormat:@"%@:(%@)arg%lu ", name, FLEXingQCHookType(tokens[i]), (unsigned long)argIndex];
            argIndex++;
        }
    } else {
        // 无用户参数：selector 本身不带冒号，整体作为方法名。
        [signature appendString:_draft.selector ?: @""];
    }

    BOOL isVoid = [returnType isEqualToString:@"void"];
    NSMutableString *code = [NSMutableString string];
    [code appendFormat:@"%%hook %@\n", _draft.className ?: @"目标类"];
    [code appendFormat:@"%@ {\n", [signature stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]];
    if (isVoid) {
        [code appendString:@"    %orig;  // 保留原实现；跳过时删除本行\n"];
    } else {
        [code appendFormat:@"    %@ result = %%orig;  // 按返回类型接收，不要统一写成 id\n", returnType];
        [code appendString:@"    return result;  // 覆盖返回值时改为 return 字面量\n"];
    }
    [code appendString:@"}\n%end\n"];

    [UIPasteboard generalPasteboard].string = code;
    UIAlertController *preview = [UIAlertController alertControllerWithTitle:@"Hook 模板已复制"
        message:code preferredStyle:UIAlertControllerStyleAlert];
    [preview addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:preview animated:YES completion:nil];
}

// ─── 保存 ─────────────────────────────────────────────────────────────────────

- (void)_showSaveError:(NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"保存失败" message:message
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)_save {
    // 新增 ABI 敏感类型：字面量非法或未验证时直接拦下，不产生「保存成功但装不上」的规则。
    if (_draft.valueType == FLEXingRuleValueTypeCGRect &&
        !FLEXingRuleTypeEncodingIsCGRect(_draft.typeEncoding)) {
        [self _showSaveError:@"CGRect 规则要求方法的返回类型精确为 CGRect"];
        return;
    }
    if (_draft.valueType == FLEXingRuleValueTypeClass &&
        _draft.typeEncoding.UTF8String[0] != '#') {
        [self _showSaveError:@"Class 规则要求方法的返回类型为 #"];
        return;
    }
    if ((_draft.valueType == FLEXingRuleValueTypeCGRect ||
         _draft.valueType == FLEXingRuleValueTypeClass) && !_draft.abiValidated) {
        [self _showSaveError:@"Class/CGRect 规则必须先确认 ABI 已验证"];
        return;
    }

    // 给规则一个默认名称（如未命名则用 className.selector）
    if (_draft.name.length == 0) {
        _draft.name = [NSString stringWithFormat:@"%@.%@",
            _draft.className ?: @"?", _draft.selector ?: @"?"];
    }

    NSError *err = nil;
    [[FLEXingRuleStore sharedStore] saveLocalRule:_draft error:&err];
    if (err) {
        [self _showSaveError:err.localizedDescription ?: @"未知错误"];
        return;
    }

#if !FLEXING_MANAGER_APP
    // 触发热重载（Manager App 只编辑规则，不安装 hook）
    [[FLEXingRuleInstaller sharedInstaller] reloadRules];
#endif

    if (self.onSaved) {
        // 回调里负责退回搜索列表 / 关闭弹窗
        self.onSaved(_draft);
    } else {
        // 没有外部回调（如从完整方法列表兜底入口进入）时至少退回上一页，避免停在详情页。
        [self.navigationController popViewControllerAnimated:YES];
    }
}

// ─── 工具 ─────────────────────────────────────────────────────────────────────

- (NSString *)_actionShortName:(FLEXingRuleAction)action {
    switch (action) {
        case FLEXingRuleActionSkip:               return @"skip — 跳过原实现";
        case FLEXingRuleActionReturnValue:        return @"returnValue — 覆盖返回值";
        case FLEXingRuleActionSetArgument:        return @"setArgument — 修改参数";
        case FLEXingRuleActionCallOrigThenOverride: return @"callOrigThenOverride";
        default:                                  return @"skip";
    }
}

@end
