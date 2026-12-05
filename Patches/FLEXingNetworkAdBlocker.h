//
//  FLEXingNetworkAdBlocker.h
//  FlexPatch — 网络层广告拦截 + WKWebView 内 H5 广告隐藏
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 探测结果：candidates 为疑似底部/固定浮层广告元素（含精确 CSS 选择器与 rect），
/// hosts 为页面里出现的第三方资源域名。completion 一定会在主线程回调（最长 3 秒兜底）。
typedef void (^FLEXingAdProbeCompletion)(NSArray<NSDictionary *> *candidates,
                                         NSArray<NSString *> *hosts,
                                         NSError * _Nullable error);

@interface FLEXingNetworkAdBlocker : NSObject

/// 打开/关闭拦截。keywords 为空时使用内置的高置信广告域名列表。
+ (void)setEnabled:(BOOL)enabled hostKeywords:(nullable NSArray<NSString *> *)keywords;

/// 当前是否已启用。
+ (BOOL)isEnabled;

/// 内置广告域名关键词（便于 UI 展示）。
+ (NSArray<NSString *> *)defaultHostKeywords;

/// 对当前在屏 WKWebView 执行只读 DOM 探针，找出底部/固定浮层广告元素与第三方域名。
/// 这是「WKCompositingView 以下选不到」的替代定位手段：不靠猜 CSS 选择器。
+ (void)probeAdsWithCompletion:(FLEXingAdProbeCompletion)completion;

/// 把探测到的精确 CSS 选择器与域名写入持久化配置，并立即对在屏 WebView 重新注入。
/// selectors 形如 @"#bottom-ad", @"div.ad-float:nth-of-type(2)"；hosts 会追加到域名关键词。
+ (void)applyProbeSelectors:(NSArray<NSString *> *)selectors
                      hosts:(NSArray<NSString *> *)hosts;

/// 已保存的自定义选择器 / 域名关键词（供 UI 展示）。
+ (NSArray<NSString *> *)customSelectors;
+ (NSArray<NSString *> *)customHosts;

/// 清空自定义选择器与域名关键词并撤销注入（回到纯内置规则）。
+ (void)resetCustomProbeResult;

/// 对当前在屏 WKWebView 重新注入最新脚本（自定义选择器变更后立即生效）。
+ (void)reapplyToVisibleWebViews;

@end

NS_ASSUME_NONNULL_END
