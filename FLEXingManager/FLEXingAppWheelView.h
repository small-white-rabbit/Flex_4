//
//  FLEXingAppWheelView.h
//  FLEXingManager
//
//  「测试台」顶部的 App 滚轮选择器：左右滚动，以 App 图标为滚动块，
//  居中的图标即当前选中的 App。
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
