//
//  FLEXingNetworkAdBlocker.h
//  FlexPatch — 网络层广告拦截 + WKWebView 内 H5 广告隐藏
//
//  当前生效：WKWebView CSS 注入，只由启用中的 HideWebAd 规则驱动。
//  域名拦截（setEnabled / setCustomBlockedHosts）已下线：Manager 设置入口与规则动作
//  均已移除，installer 每次都会传 NO / 空名单；保留 API 仅为兼容旧规则与旧配置，
//  不再产生实际拦截。网页广告探测只写 CSS 隐藏选择器，绝不碰域名名单。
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

/// 1.7.31：由 installer 在准入门禁之后显式调用 —— +load 不再读盘/装钩子，
/// 改在授权进程里、App 创建任何 WKWebView 之前把两条透明钩子装好（幂等）。
+ (void)armHooksIfAllowed;

/// 已下线：installer 恒传 NO；保留 API 用于兼容旧规则/旧配置，不再注册拦截。
+ (void)setEnabled:(BOOL)enabled hostKeywords:(nullable NSArray<NSString *> *)keywords;
+ (BOOL)isEnabled;

/// 开关 B：设置 WKWebView CSS 隐藏选择器（来自规则库），空数组即关闭注入。
/// 新创建的 WKWebView 会在 configuration 里挂 document-start UserScript，
/// 页面一开始渲染就生效；已在屏的旧 WebView 走 evaluate 兜底。
+ (void)setWebAdSelectors:(NSArray<NSString *> *)selectors;
+ (NSArray<NSString *> *)webAdSelectors;
+ (BOOL)isWebAdInjectionEnabled;

/// 已下线：自定义域名名单入口已从 Manager 删除，installer 恒传空名单 + NO。
/// 保留 API 仅用于读取/清理旧配置，不再注册拦截。
+ (void)setCustomBlockedHosts:(NSArray<NSString *> *)hosts enabled:(BOOL)enabled;
+ (NSArray<NSString *> *)customBlockedHosts;
+ (BOOL)isCustomDomainBlockEnabled;
/// 旧接口，仅为兼容调用方；新代码不应再调用。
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
