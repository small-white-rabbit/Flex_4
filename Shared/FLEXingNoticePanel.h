//
//  FLEXingNoticePanel.h
//  FlexPatch
//
//  FLEX 是注入宿主 App 的。如果用系统 UIAlertController 做「二次确认 / 提示」，
//  会同时踩到两类问题：
//    1. 弹窗卡片是一层玻璃/模糊材质，在 FLEX 的透明窗口上没有可折射的底色，
//       表现就是「只有几个字浮着、背景几乎透明，看不清」；
//    2. 宿主 App（尤其带广告 SDK 悬浮窗的）常把自己的窗口层级顶到 alert 之上，
//       系统弹窗会被那层半透明浮窗盖住，同样变成看不清。
//
//  这里给出一套完全自绘的面板：不透明卡片 + 显式字体/颜色 + 独立高层级窗口，
//  既不读宿主 appearance，也不依赖系统弹窗内部视图结构，因此在任何 App 里
//  显示效果一致。只用于「提示 / 确认」这类纯文本交互；需要输入框的场景仍用
//  系统 alert（本文件不接管文本输入）。
//
//  两个函数都可在任意线程调用，内部会切回主线程。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 1.7.33（CI 链接修复）：本头被 Tweak.xm（Objective-C++，C++ 链接）与各 .m（C 链接）
// 同时 include。自由函数声明必须用 extern "C" 包裹，否则 .xm 引用的是 C++ mangled 名、
// .m 定义的是 C 名，链接时报 "Undefined symbols / declaration possibly missing extern C"。
#ifdef __cplusplus
extern "C" {
#endif

/// 单按钮提示（按钮恒为「好」）。
void FLEXingShowNotice(NSString * _Nullable title, NSString * _Nullable message);

/// 双按钮确认。onConfirm 在面板关闭后于主线程回调；取消不回调。
/// destructive=YES 时确认按钮用红色（删除 / 高风险动作）。
void FLEXingShowConfirm(NSString * _Nullable title,
                        NSString * _Nullable message,
                        NSString * _Nullable confirmTitle,
                        NSString * _Nullable cancelTitle,
                        BOOL destructive,
                        void (^ _Nullable onConfirm)(void));

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
