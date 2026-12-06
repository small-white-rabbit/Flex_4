//
//  FLEXingNetworkAdBlocker.h
//  FlexPatch — 网络层广告拦截 + WKWebView 内 H5 广告隐藏
//
//  三个互不自动触发的开关：
//   · setEnabled:hostKeywords:  → NSURLProtocol 域名拦截，只由手动启用的 BlockAdHosts 规则驱动；
//   · setCustomBlockedHosts:    → 用户显式填写的自定义域名名单，与规则来源并列；
//   · setWebAdSelectors:        → WKWebView CSS 注入，只由启用中的 HideWebAd 规则驱动。
//  网页广告探测只展示 DOM 命中结果，绝不自动打开域名拦截或写入名单。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 探测结果：candidates 为用户点选位置命中的网页元素及其祖先（含精确 CSS 选择器、
/// rect、outerHTML 片段）。completion 一定在主线程回调（最长 3 秒兜底）。
/// 探测不返回、也不写入任何域名。
typedef void (^FLEXingAdProbeCompletion)(NSArray<NSDictionary *> *candidates,
                                         NSError * _Nullable error);

@interface FLEXingNetworkAdBlocker : NSObject

/// 开关 A：打开/关闭域名拦截。keywords 为空时使用内置的高置信广告域名列表。
+ (void)setEnabled:(BOOL)enabled hostKeywords:(nullable NSArray<NSString *> *)keywords;
+ (BOOL)isEnabled;
+ (NSArray<NSString *> *)defaultHostKeywords;

/// 开关 B：设置 WKWebView CSS 隐藏选择器（来自规则库），空数组即关闭注入。
/// 新创建的 WKWebView 会在 configuration 里挂 document-start UserScript，
/// 页面一开始渲染就生效；已在屏的旧 WebView 走 evaluate 兜底。
+ (void)setWebAdSelectors:(NSArray<NSString *> *)selectors;
+ (NSArray<NSString *> *)webAdSelectors;
+ (BOOL)isWebAdInjectionEnabled;

/// 开关 C：自定义域名拦截名单（用户显式填写，探测不会自动写入）。
/// 与 BlockAdHosts 规则并列生效；任一开启即注册 NSURLProtocol。
+ (void)setCustomBlockedHosts:(NSArray<NSString *> *)hosts enabled:(BOOL)enabled;
+ (NSArray<NSString *> *)customBlockedHosts;
+ (BOOL)isCustomDomainBlockEnabled;
/// 仅供用户手动操作调用（UI 里的「加入拦截名单」/「移除」）。
+ (void)addCustomBlockedHost:(NSString *)host;
+ (void)removeCustomBlockedHost:(NSString *)host;

/// 对「用户当前在屏幕上点选的位置」做只读 DOM 命中探测。
/// WKCompositingView 以下是 DOM、不是 UIView，FLEX 选不到广告本身；
/// 用 document.elementFromPoint 命中该精确坐标即可拿到真实广告元素（含 iframe）。
/// point 为屏幕坐标（UIWindow 坐标系）。completion 主线程回调。
+ (void)probeAdAtScreenPoint:(CGPoint)point
                  completion:(FLEXingAdProbeCompletion)completion;

/// 对当前在屏 WKWebView 重新注入最新脚本（选择器变更后立即生效）。
/// 内部带启动期安全门禁：进程启动后数秒内一律不 evaluateJavaScript。
+ (void)reapplyToVisibleWebViews;

/// 内部调度：启动窗口内只登记延迟任务，窗口结束后才注入；稳定期下一 runloop 注入。
/// 由 setWebAdSelectors: 调用，无需外部直接使用。
+ (void)scheduleWebAdInjectionIfNeeded;

@end

NS_ASSUME_NONNULL_END
