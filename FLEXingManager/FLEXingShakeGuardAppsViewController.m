//
//  FLEXingShakeGuardAppsViewController.m
//  FLEXingManager
//

#import "FLEXingShakeGuardAppsViewController.h"
#import <UIKit/UIKit.h>
#import "../Shared/FLEXingAppConfig.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingUIStyle.h"

@interface FLEXingShakeGuardAppsViewController ()
@property (nonatomic, copy) NSArray<FLEXingAppInfo *> *apps;
@property (nonatomic, strong) NSMutableSet<NSString *> *selected;
@end

@implementation FLEXingShakeGuardAppsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _selected = [NSMutableSet set];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"摇一摇拦截 App";
    FLEXingApplyUniformAppearance(self);

    NSArray<FLEXingAppInfo *> *all = [FLEXingAppEnumerator installedApplications] ?: @[];
    NSMutableArray<FLEXingAppInfo *> *visible = [NSMutableArray array];
    for (FLEXingAppInfo *info in all) {
        if (info.bundleIdentifier.length == 0) continue;
        if (info.isSystemApplication) continue;   // 系统 App 不会有广告，别占屏
        [visible addObject:info];
    }
    self.apps = [visible sortedArrayUsingComparator:^NSComparisonResult(FLEXingAppInfo *a, FLEXingAppInfo *b) {
        return [a.displayName localizedCaseInsensitiveCompare:b.displayName];
    }];

    [self.selected addObjectsFromArray:FLEXingShakeGuardApps()];

    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                                            style:UIBarButtonItemStyleDone
                                                           target:self
                                                           action:@selector(doneTapped:)];
    FLEXingStyleBarButtonItem(done, nil);
    self.navigationItem.rightBarButtonItem = done;
}

- (void)doneTapped:(id)sender {
    [self.navigationController popViewControllerAnimated:YES];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @"勾选的 App 才会拦截摇一摇广告";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"只对广告专属的摇一摇/传感器类下手，不动 App 自己的摇动功能。勾选后该 App 的「Hook 与加载」里会出现摇一摇总控开关；关闭本页全部勾选即全局不拦截。";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.apps.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ShakeGuardAppCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                     reuseIdentifier:@"ShakeGuardAppCell"];
    }
    FLEXingAppInfo *info = self.apps[(NSUInteger)indexPath.row];
    cell.textLabel.text = info.displayName ?: info.bundleIdentifier;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.text = info.bundleIdentifier;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

    BOOL on = [self.selected containsObject:info.bundleIdentifier];
    cell.accessoryType = on ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.tintColor = on ? UIColor.systemGreenColor : UIColor.secondaryLabelColor;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    FLEXingAppInfo *info = self.apps[(NSUInteger)indexPath.row];
    NSString *bundleID = info.bundleIdentifier;
    if (bundleID.length == 0) return;

    BOOL listed = ![self.selected containsObject:bundleID];
    if (!FLEXingSetShakeGuardAppListed(bundleID, listed)) {
        FLEXingShowNotice(@"写入失败", @"共享配置不可写，请检查偏好设置目录权限后重试。");
        return;
    }
    if (listed) [self.selected addObject:bundleID];
    else [self.selected removeObject:bundleID];
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
}

@end
