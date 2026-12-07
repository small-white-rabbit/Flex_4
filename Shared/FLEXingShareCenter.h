//
//  FLEXingShareCenter.h
//  FlexPatch
//
//  统一分享出口。管理 App、FLEX 面板（AI 分析包）都从这里走，原因：
//    · 系统分享面板的「更多」一层由 ShareSheetUI 自己渲染，页面里各写一份
//      presentViewController: 时，宿主 VC 常常正处于「已经 presenting」或
//      「不在窗口里」的状态，那一层最容易连带崩掉（表现为点「更多」直接闪退）；
//    · 分享结束后要清临时文件，散落实现总会漏；
//    · iOS 上真正好用的出口不止系统面板：20MB+ 的 AI 分析包 / 规则 JSON 走
//      「存储到文件」比系统面板稳，所以统一给一个三通道菜单。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^FLEXingShareCleanupBlock)(void);

/// 解析出真正可以 present 的宿主：沿 presentedViewController 追到最上层；
/// 宿主没挂窗口 / 视图已在转场时，回退到 key window 的根控制器链路。
UIViewController * _Nullable FLEXingShareResolveHost(UIViewController * _Nullable preferred);

/// 三通道分享菜单：① 系统分享面板（微信 / QQ / AirDrop）② 存储到「文件」App
/// ③ 拷贝到剪贴板（clipboardText 为空时不出现）。
/// items 里含 NSURL(fileURLWithPath:) 时才出现「存储到文件」。
/// cleanup 会在面板关闭 / 取消 / 出错后执行一次（用于删临时文件）。
void FLEXingPresentShareMenu(UIViewController * _Nullable host,
                             UIView * _Nullable anchorView,
                             NSArray *items,
                             NSString * _Nullable clipboardText,
                             NSString * _Nullable title,
                             FLEXingShareCleanupBlock _Nullable cleanup);

/// 直接弹系统分享面板。返回 NO 表示没能弹出来（宿主不可用 / 抛异常），
/// 调用方应给出兜底提示，而不是静默失败。
BOOL FLEXingPresentSystemShareSheet(UIViewController * _Nullable host,
                                    UIView * _Nullable anchorView,
                                    NSArray *items,
                                    NSString *traceTag,
                                    FLEXingShareCleanupBlock _Nullable cleanup);

/// 用文档选择器把文件导出到「文件」App（不经过系统分享面板，「更多」闪退时仍可用）。
BOOL FLEXingExportFileToFilesApp(UIViewController * _Nullable host,
                                 UIView * _Nullable anchorView,
                                 NSURL *fileURL,
                                 FLEXingShareCleanupBlock _Nullable cleanup);

/// 复制文本到剪贴板，返回是否成功。
BOOL FLEXingCopyTextToPasteboard(NSString * _Nullable text);

NS_ASSUME_NONNULL_END
