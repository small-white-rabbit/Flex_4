//
//  FLEXingQuickRuleViewController.h
//  FLEXingManager
//
//  快速新建补丁：选择应用 → 选择模板 → 填写类名/方法 → 保存，
//  把原来「多级弹窗 + 手动逐项编辑」压缩到一屏完成。
//

#import <UIKit/UIKit.h>
#import "../Patches/FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingQuickRuleViewController : UITableViewController

- (instancetype)initWithDefaultBundleID:(nullable NSString *)bundleID;

/// 保存成功后回调（用于刷新补丁列表）
@property (nonatomic, copy, nullable) void (^onSaved)(FLEXingRule *rule);

@end

NS_ASSUME_NONNULL_END
