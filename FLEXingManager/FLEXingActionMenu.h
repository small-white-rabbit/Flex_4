//
//  FLEXingActionMenu.h
//  FLEXingManager
//
//  测试台分组头「…」的自定义操作菜单：
//  替代系统 UIMenu（字体 / 行高 / 图标大小均不可控），统一排版，
//  支持 App 图标标题区、每项副标题、右侧角标与勾选态，超长时内部可滚动。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingActionMenuItem : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy, nullable) NSString *subtitle;
@property (nonatomic, copy, nullable) NSString *systemImageName;
@property (nonatomic, strong, nullable) UIColor *tintColor;
@property (nonatomic, assign, getter=isDestructive) BOOL destructive;
@property (nonatomic, assign) BOOL checked;
@property (nonatomic, assign) BOOL separatorBefore;
@property (nonatomic, copy, nullable) NSString *badgeText;
@property (nonatomic, copy, nullable) void (^handler)(void);

+ (instancetype)itemWithTitle:(NSString *)title
                     subtitle:(nullable NSString *)subtitle
                  systemImage:(nullable NSString *)systemImage
                         tint:(nullable UIColor *)tint
                  destructive:(BOOL)destructive
                      checked:(BOOL)checked
              separatorBefore:(BOOL)separatorBefore
                    badgeText:(nullable NSString *)badgeText
                      handler:(void (^)(void))handler;
@end

@interface FLEXingActionMenu : NSObject

/// 以 anchorView 为锚点弹出卡片菜单；点击外部自动收起，选中某项先收起再执行。
+ (void)showWithTitle:(nullable NSString *)title
             subtitle:(nullable NSString *)subtitle
                 icon:(nullable UIImage *)icon
                items:(NSArray<FLEXingActionMenuItem *> *)items
           anchorView:(UIView *)anchorView;

@end

NS_ASSUME_NONNULL_END
