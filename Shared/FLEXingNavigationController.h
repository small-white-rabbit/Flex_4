//
//  FLEXingNavigationController.h
//  FlexPatch
//
//  FLEXing 自己的多级页面统一使用的导航控制器。
//

#import <UIKit/UIKit.h>

/// 统一处理「多级页面怎么退回去」：
/// 1. 左缘右滑返回上一层。页面只要把返回按钮换成自定义左栏按钮，或者自己挂了
///    左右滑手势，系统默认的边缘返回手势就会失效，这里接管 delegate 后重新放行。
/// 2. 导航栏下滑关闭当前弹窗（含 pageSheet / formSheet，避免 sheet 多档位时
///    下滑只是收成小卡片而不是关掉）。
@interface FLEXingNavigationController : UINavigationController
@end
