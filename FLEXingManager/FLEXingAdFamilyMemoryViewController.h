//
//  FLEXingAdFamilyMemoryViewController.h
//  FLEXingManager
//
//  「这个 App 自己学到了哪些广告类」。核心作用只有一个：**撤销**。
//  自动判定一定会有判歪的时候（尤其数据层删除条目这种重动作），所以必须有一个
//  明确的出口让用户说「这不是广告」——写进白名单后，本 App 不再对它做任何处理。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAdFamilyMemoryViewController : UITableViewController

- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier
                                 appName:(NSString *)appName;

@end

NS_ASSUME_NONNULL_END
