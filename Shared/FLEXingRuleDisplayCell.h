//
//  FLEXingRuleDisplayCell.h
//  规则列表统一三行展示：名称 / 目标（值类型 · 类.selector）/ 动作与命中。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingRuleDisplayCell : UITableViewCell

/// 第一行：规则名称。字体颜色由调用方按装载状态设置。
@property (nonatomic, strong, readonly) UILabel *nameLabel;
/// 第三行：动作、命中、条件、状态等摘要。
@property (nonatomic, strong, readonly) UILabel *actionLabel;

/// 第二行：值类型 + 目标。单行显示，超出宽度时自动匀速往返滚动。
/// dotColor 为行首左侧的返回值类型色点颜色（与 Explorer 方法列表色点一致），nil 隐藏。
- (void)setTargetText:(nullable NSString *)text dotColor:(nullable UIColor *)dotColor;

+ (CGFloat)rowHeight;

@end

NS_ASSUME_NONNULL_END
