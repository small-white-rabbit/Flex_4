//
//  FLEXingDataViewController.h
//  FLEXingManager
//
//  底部「导入导出」Tab 的根页面：集中负责规则导入、合并与导出。
//

#import <UIKit/UIKit.h>

@interface FLEXingDataViewController : UITableViewController

/// 「用 FLEXing 打开」外部文件：直接走文件导入链路（解析 → 预览 → 勾选写入），
/// 不再要求用户先去分享收件箱里手动找文件。
- (void)importExternalFileAtURL:(NSURL *)url;

@end
