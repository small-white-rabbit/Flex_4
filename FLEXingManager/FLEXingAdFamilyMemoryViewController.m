//
//  FLEXingAdFamilyMemoryViewController.m
//  FLEXingManager
//

#import "FLEXingAdFamilyMemoryViewController.h"
#import "../Shared/FLEXingAdMemory.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingUIStyle.h"

@interface FLEXingAdFamilyMemoryViewController ()
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy) NSString *appName;
@property (nonatomic, copy) NSArray<NSString *> *confirmedNames;
@property (nonatomic, copy) NSDictionary<NSString *, NSDictionary *> *confirmed;
@property (nonatomic, copy) NSArray<NSString *> *rejectedNames;
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *rejected;
@property (nonatomic, copy) NSArray<NSString *> *exports;
@end

@implementation FLEXingAdFamilyMemoryViewController

- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier
                                 appName:(NSString *)appName {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _bundleIdentifier = [bundleIdentifier copy] ?: @"";
        _appName = [appName copy] ?: @"";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"广告类族记忆";
    FLEXingApplyUniformAppearance(self);

    UIBarButtonItem *clear = [[UIBarButtonItem alloc] initWithTitle:@"清除"
                                                              style:UIBarButtonItemStylePlain
                                                             target:self
                                                             action:@selector(clearTapped:)];
    FLEXingStyleBarButtonItem(clear, nil);
    self.navigationItem.rightBarButtonItem = clear;

    UIBarButtonItem *add = [[UIBarButtonItem alloc] initWithTitle:@"标记"
                                                            style:UIBarButtonItemStylePlain
                                                           target:self
                                                           action:@selector(addTapped:)];
    FLEXingStyleBarButtonItem(add, nil);
    self.navigationItem.leftBarButtonItem = add;
    [self reload];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reload];
}

- (void)reload {
    self.confirmed = FLEXingAdMemoryConfirmedClasses(self.bundleIdentifier);
    self.rejected = FLEXingAdMemoryRejectedClasses(self.bundleIdentifier);
    self.exports = FLEXingAdMemoryExportSelectors(self.bundleIdentifier);

    NSArray<NSString *> *confirmedNames = self.confirmed.allKeys ?: @[];
    confirmedNames = [confirmedNames sortedArrayUsingComparator:^NSComparisonResult(
        NSString *left, NSString *right) {
        NSInteger leftCount = [self.confirmed[left][@"n"] integerValue];
        NSInteger rightCount = [self.confirmed[right][@"n"] integerValue];
        if (leftCount != rightCount) return leftCount > rightCount ? NSOrderedAscending : NSOrderedDescending;
        return [left compare:right];
    }];
    self.confirmedNames = confirmedNames;
    self.rejectedNames = [self.rejected.allKeys ?: @[] sortedArrayUsingSelector:@selector(compare:)];
    [self.tableView reloadData];
}

#pragma mark - 表格

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return MAX(self.confirmedNames.count, (NSUInteger)1);
        case 1: return self.rejectedNames.count;
        case 2: return self.exports.count;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"已确认是广告（点行可标为「这不是广告」）";
        case 1: return @"已排除（以后永不处理）";
        case 2: return @"已接管的数据出口";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"这些类来自「类名硬证据」（确实剔掉过广告条目）、全局清扫确认或你手动标记。\n"
               @"批量测试用的规则**不会**写进这里 —— 那类规则常常连作用都不确定，拿它当证据会把误判固化。\n"
               @"下次同族换样式子类时，视图层与数据层都会靠父链直接命中；左滑可移除单条。";
    }
    if (section == 1) {
        return @"标为「这不是广告」的类进白名单，优先级最高：任何判据都不会再对它做隐藏或删除。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"FLEXingAdFamilyMemoryCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                     reuseIdentifier:identifier];
        cell.textLabel.font = [UIFont systemFontOfSize:13];
        cell.textLabel.adjustsFontSizeToFitWidth = YES;
        cell.textLabel.minimumScaleFactor = 0.7;
        cell.detailTextLabel.font = [UIFont systemFontOfSize:11];
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    if (indexPath.section == 0) {
        if (self.confirmedNames.count == 0) {
            cell.textLabel.text = @"还没有学到任何广告类";
            cell.detailTextLabel.text = @"在目标 App 里让广告出现一次即可自动记录";
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }
        NSString *name = self.confirmedNames[(NSUInteger)indexPath.row];
        NSDictionary *entry = self.confirmed[name];
        cell.textLabel.text = name;
        cell.detailTextLabel.text = [NSString stringWithFormat:@"命中 %@ 次 · 来源 %@",
                                     entry[@"n"] ?: @1, entry[@"src"] ?: @"name"];
        return cell;
    }

    if (indexPath.section == 1) {
        NSString *name = self.rejectedNames[(NSUInteger)indexPath.row];
        cell.textLabel.text = name;
        cell.detailTextLabel.text = @"白名单：永不再判";
        return cell;
    }

    cell.textLabel.text = self.exports[(NSUInteger)indexPath.row];
    cell.detailTextLabel.text = @"返回数组时剔除广告条目";
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        [self confirmUnreject:self.rejectedNames[(NSUInteger)indexPath.row]];
        return;
    }
    if (indexPath.section != 0 || self.confirmedNames.count == 0) return;
    [self confirmReject:self.confirmedNames[(NSUInteger)indexPath.row]];
}

/// 已确认列表支持左滑移除单条：只删这一条，不必把整个 App 的记忆清空。
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != 0 || self.confirmedNames.count == 0) return nil;
    if (indexPath.row >= (NSInteger)self.confirmedNames.count) return nil;

    NSString *className = self.confirmedNames[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *remove =
        [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                title:@"移除"
                                              handler:^(UIContextualAction *action,
                                                        UIView *sourceView,
                                                        void (^completionHandler)(BOOL)) {
        BOOL ok = FLEXingAdMemoryForgetClass(weakSelf.bundleIdentifier, className);
        [weakSelf reload];
        completionHandler(ok);
        if (ok) {
            FLEXingShowNotice(@"已移除该广告类", @"以后遇到同名类会重新判断；白名单不受影响。");
        } else {
            FLEXingShowNotice(@"移除失败",
                              @"没能写入目标 App 的容器，请确认目标 App 已安装并启动过一次。");
        }
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[remove]];
}

#pragma mark - 动作

- (void)confirmReject:(NSString *)className {
    __weak typeof(self) weakSelf = self;
    NSString *message = [NSString stringWithFormat:
        @"把「%@」标为这不是广告？\n\n它会被写进白名单：本 App 不再对它隐藏、也不再从列表数据里删它。"
        @"如果是误判，这一步就是撤销。", className];
    FLEXingShowConfirm(@"标记为非广告", message, @"标记", @"取消", NO, ^{
        BOOL ok = FLEXingAdMemoryRejectClass(weakSelf.bundleIdentifier, className);
        [weakSelf reload];
        FLEXingShowNotice(ok ? @"已列入白名单" : @"写入失败",
                          ok ? @"下次刷新生效：这一族不再参与任何广告处理。"
                             : @"没能写入目标 App 的容器，请确认目标 App 已安装并启动过一次。");
    });
}

- (void)confirmUnreject:(NSString *)className {
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"移出白名单",
                       [NSString stringWithFormat:@"%@ 会重新参与广告判定，确定？", className],
                       @"移出", @"取消", NO, ^{
        FLEXingAdMemoryUnrejectClass(weakSelf.bundleIdentifier, className);
        [weakSelf reload];
    });
}

- (void)addTapped:(id)sender {
    // 需要输入框的弹窗仍用系统 alert（自绘提示面板没有文本输入能力）。
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"手动标记成广告"
                         message:@"输入类名（Swift 类写成 模块名.类名）。标记后它的整族都会按广告处理，\n报表本身判断错的，随时可以在下面标回「这不是广告」。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"例如 HCADManager.HCMainListADViewModel";
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"标记" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSString *name = [alert.textFields.firstObject.text
                          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (name.length == 0) return;
        BOOL ok = FLEXingAdMemoryConfirmClass(weakSelf.bundleIdentifier, name, @"manual");
        [weakSelf reload];
        FLEXingShowNotice(ok ? @"已标记为广告" : @"写入失败",
                          ok ? @"这一族下次起直接按广告处理（父链命中）。"
                             : @"没能写入目标 App 的容器，请确认目标 App 已安装并启动过一次。");
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)clearTapped:(id)sender {
    __weak typeof(self) weakSelf = self;
    NSUInteger total = self.confirmedNames.count + self.rejectedNames.count;
    if (total == 0) {
        FLEXingShowNotice(@"没有可清除的记忆", @"这个 App 还没有学到任何广告类。");
        return;
    }
    FLEXingShowConfirm(@"清除本 App 的广告类族记忆",
                       [NSString stringWithFormat:@"将清除 %lu 个已学类（含 %lu 个白名单）。"
                        @"清除后下次遇到广告会重新学习。",
                        (unsigned long)total, (unsigned long)self.rejectedNames.count],
                       @"清除", @"取消", YES, ^{
        FLEXingAdMemoryClearForBundle(weakSelf.bundleIdentifier);
        [weakSelf reload];
    });
}

@end
