//
//  FLEXingTabBarController.h
//  FLEXingManager
//
//  独立 App 的四页结构：
//    [首页] 运行状态与已添加应用（右上角 + 进入应用选择）
//    [测试台] App 图标滚轮切换，只显示选中 App 的规则
//    [导入导出] 规则导入 / 导出 / 复制
//    [设置] 应用加载白名单、默认引擎策略、数据与关于
//

#import <UIKit/UIKit.h>

@interface FLEXingTabBarController : UITabBarController

/// 「用 FLEXing 打开」文件：切到「导入导出」页并把文件交给该页的文件导入链路。
- (void)openImportForFileURL:(NSURL *)url;

@end
