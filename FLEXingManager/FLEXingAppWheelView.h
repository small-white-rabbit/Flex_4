//
//  FLEXingAppWheelView.h
//  FLEXingManager
//
//  「测试台」顶部的 App 滚轮选择器：左右滚动，以 App 图标为滚动块，
//  正中间的图标即当前选中的 App。
//   · 一圈 App 能占满一屏：首尾相接循环滚动，永远滚不到头，停下时中间项选中，
//     左右两侧始终有图标、以选中项为中心对称。
//   · 一圈 App 占不满一屏：不循环（避免同屏重复），只放一组并整体水平居中、
//     左右留白相等，全部 App 一次可见，点选即切换选中。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAppWheelItem : NSObject
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, strong) UIImage *icon;
@end

@interface FLEXingAppWheelView : UIView

/// 滚轮中的 App（调用方保证只包含「有规则的 App」），数组顺序即左右滚动顺序。
@property (nonatomic, copy) NSArray<FLEXingAppWheelItem *> *items;
/// 当前居中选中的下标；外部用 selectItemAtIndex:animated: 修改。
@property (nonatomic, assign, readonly) NSInteger selectedIndex;
/// 没有 App 时的提示文字。
@property (nonatomic, copy) NSString *emptyText;
/// 用户滑动 / 点选导致选中项变化时回调（程序调用 selectItemAtIndex: 不回调）。
@property (nonatomic, copy, nullable) void (^onSelect)(NSInteger index);

/// 程序化选中（不触发 onSelect）。
- (void)selectItemAtIndex:(NSInteger)index animated:(BOOL)animated;

@end

NS_ASSUME_NONNULL_END
