//
//  FLEXingAppIconLoader.h
//  FLEXingManager
//
//  统一的应用图标读取：首页与「测试台」的 App 滚轮共用一套实现，
//  避免两个页面各自维护一遍私有接口调用。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAppIconLoader : NSObject

/// 返回 side×side 的圆角应用图标；确实取不到时返回 nil，由调用方使用占位图。
/// 依次尝试：.app 目录 PNG → Assets.car → LSApplicationProxy 图标数据
///          → UIKit 私有接口 → SpringBoardServices。
+ (nullable UIImage *)iconForBundleIdentifier:(NSString *)bundleIdentifier
                                  bundlePath:(nullable NSString *)bundlePath
                                        side:(CGFloat)side;

/// 图标取不到时的中性灰底首字占位图（永远返回非 nil）。
+ (UIImage *)placeholderIconForDisplayName:(nullable NSString *)displayName
                                      side:(CGFloat)side;

@end

NS_ASSUME_NONNULL_END
