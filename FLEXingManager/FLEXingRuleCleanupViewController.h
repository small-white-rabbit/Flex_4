//
//  FLEXingRuleCleanupViewController.h
//  FLEXingManager
//
//  清理未成功规则：按安装结果 / 重复情况分类，勾选后批量停用或删除。
//

#import <UIKit/UIKit.h>

@class FLEXingRule;

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingRuleCleanupViewController : UITableViewController

/// rules 为当前 App 的本地规则（调用方应已回填目标 App 上报的 installStatus）。
- (instancetype)initWithBundleID:(NSString *)bundleID
                         appName:(nullable NSString *)appName
                           rules:(NSArray<FLEXingRule *> *)rules;

@end

NS_ASSUME_NONNULL_END
