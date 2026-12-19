//
//  FLEXingActionMenu.h
//  FLEXingManager
//
//  测试台分组头「…」的自定义操作菜单。
//  系统 UIMenu 的字体 / 行高 / 图标大小不可控，这里用与 FLEXingNoticePanel /
//  FLEXingShareCenter 同一套面板语言（16pt 圆角、系统表面色、0.45 遮罩、
//  0.18s 淡入 + 轻微缩放）实现：标题区带 App 图标与规则数摘要，操作行支持
//  12pt 副标题说明、右侧勾选态与数量角标，图标统一单色 SF Symbol。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingActionMenuItem : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy, nullable) NSString *subtitle;
@property (nonatomic, copy, nullable) NSString *systemImageName;
@property (nonatomic, assign, getter=isDestructive) BOOL destructive;
@property (nonatomic, assign) BOOL checked;
@property (nonatomic, assign) BOOL separatorBefore;
@property (nonatomic, copy, nullable) NSString *badgeText;
@property (nonatomic, copy, nullable) void (^handler)(void);

+ (instancetype)itemWithTitle:(NSString *)title
                     subtitle:(nullable NSString *)subtitle
                  systemImage:(nullable NSString *)systemImage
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
