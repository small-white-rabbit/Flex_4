//
//  FLEXingNetworkAdBlocker.h
//  FlexPatch — 网络层广告拦截 + WKWebView 内 H5 广告隐藏
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 探测结果：candidates 为用户点选位置命中的网页元素及其祖先（含精确 CSS 选择器、
/// rect、outerHTML 片段）。completion 一定在主线程回调（最长 3 秒兜底）。
/// 注意：探测结果只包含 CSS 选择器，不再返回/写入任何域名 —— 域名拦截只使用
/// 内置高置信列表和规则里用户手动填写的 adFilterKeys。
typedef void (^FLEXingAdProbeCompletion)(NSArray<NSDictionary *> *candidates,
                                         NSError * _Nullable error);

@interface FLEXingNetworkAdBlocker : NSObject

/// 打开/关闭拦截。keywords 为空时使用内置的高置信广告域名列表。
+ (void)setEnabled:(BOOL)enabled hostKeywords:(nullable NSArray<NSString *> *)keywords;

/// 当前是否已启用。
+ (BOOL)isEnabled;

/// 内置广告域名关键词（便于 UI 展示）。
+ (NSArray<NSString *> *)defaultHostKeywords;

/// 对「用户当前在屏幕上点选的位置」做只读 DOM 命中探测。
/// WKCompositingView 以下是 DOM、不是 UIView，FLEX 选不到广告本身；
/// 用 document.elementFromPoint 命中该精确坐标即可拿到真实广告元素（含 iframe）。
/// point 为屏幕坐标（UIWindow 坐标系）。completion 主线程回调。
+ (void)probeAdAtScreenPoint:(CGPoint)point
                  completion:(FLEXingAdProbeCompletion)completion;

/// 把探测到的精确 CSS 选择器写入持久化配置，并立即对在屏 WebView 重新注入。
+ (void)applyProbeSelectors:(NSArray<NSString *> *)selectors;

/// 已保存的自定义选择器（供 UI 展示）。
+ (NSArray<NSString *> *)customSelectors;

/// 清空自定义选择器并撤销注入（回到纯内置规则）。
+ (void)resetCustomProbeResult;

/// 对当前在屏 WKWebView 重新注入最新脚本（自定义选择器变更后立即生效）。
+ (void)reapplyToVisibleWebViews;

@end

NS_ASSUME_NONNULL_END
