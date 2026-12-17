//
//  FLEXingMethodPickerController.h
//  FlexPatch — 从运行时选取方法快速生成规则
//
//  三级导航：
//    1. FLEXingMethodPickerController   — 类 / 方法搜索页（本文件为入口）
//    2. FLEXingMethodListController     — 方法列表页（内部，不对外暴露）
//    3. FLEXingRuleQuickConfirmController — 快速确认页（内部）
//
//  搜索页支持三种范围（搜索栏 scope：类 / 组合 / 方法）：
//    · 类：只按类名命中，点击进入该类完整方法列表；
//    · 组合：类名整串命中 → 类行；否则按「类名 → 方法名」分层匹配，
//      命中的实例 / 类方法以树形挂在类下面，可直接点方法生成规则（默认）；
//    · 方法：只看方法名，命中的方法平铺展示（副标题带类名），不再显示类行；
//    · 批量：右上角「批量选择」进入 iOS 原生编辑多选（勾选框 / 两指拖选），
//      勾选多个方法后点「添加选中（N）」一次批量生成规则，规则内容与单个添加一致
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

/// 类 / 方法搜索页（入口页），呈现为一个可搜索的 UITableViewController
@interface FLEXingMethodPickerController : UITableViewController

- (instancetype)initForBundle:(NSString *)bundleID;

/// 规则保存后回调（由最后一级页面触发）
@property (nonatomic, copy, nullable) void (^onSaved)(FLEXingRule *rule);

@end

NS_ASSUME_NONNULL_END
