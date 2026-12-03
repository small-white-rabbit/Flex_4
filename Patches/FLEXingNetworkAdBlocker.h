//
//  FLEXingNetworkAdBlocker.h
//  FlexPatch — 网络层广告拦截 + H5 广告隐藏（实验性）
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingNetworkAdBlocker : NSObject

/// 打开/关闭拦截。keywords 为空时使用内置的高置信广告域名列表。
/// 关闭时会同时撤销 NSURLProtocol 注册（WKWebView 钩子保持惰性，不再注入）。
+ (void)setEnabled:(BOOL)enabled hostKeywords:(nullable NSArray<NSString *> *)keywords;

/// 当前是否已启用。
+ (BOOL)isEnabled;

/// 内置广告域名关键词（便于 UI 展示）。
+ (NSArray<NSString *> *)defaultHostKeywords;

@end

NS_ASSUME_NONNULL_END
