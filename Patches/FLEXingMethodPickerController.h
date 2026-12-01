//
//  FLEXingMethodPickerController.h
//  FlexPatch — 从运行时选取方法快速生成规则
//
//  三级导航：
//    1. FLEXingClassPickerController   — 类搜索页（本文件为入口）
//    2. FLEXingMethodListController    — 方法列表页（内部，不对外暴露）
//    3. FLEXingRuleQuickConfirmController — 快速确认页（内部）
//
//  使用方式：
//    FLEXingMethodPickerController *picker =
//        [[FLEXingMethodPickerController alloc] initForBundle:bundleID];
//    picker.onSaved = ^(FLEXingRule *rule) { ... };
//    UINavigationController *nav =
//        [[UINavigationController alloc] initWithRootViewController:picker];
//    [self presentViewController:nav animated:YES completion:nil];
//

#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

/// 类搜索页（入口页），呈现为一个可搜索的 UITableViewController
@interface FLEXingMethodPickerController : UITableViewController

- (instancetype)initForBundle:(NSString *)bundleID;

/// 规则保存后回调（由最后一级页面触发）
@property (nonatomic, copy, nullable) void (^onSaved)(FLEXingRule *rule);

@end

NS_ASSUME_NONNULL_END
