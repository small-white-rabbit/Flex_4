//
//  FLEXingNetworkAdBlocker.m
//  FlexPatch — 网络层广告拦截 + H5 广告隐藏（实验性）
//

#import "FLEXingNetworkAdBlocker.h"
#import <objc/runtime.h>
#import <WebKit/WebKit.h>

static NSString * const kFLEXingAdBlockHandledKey = @"FLEXingAdBlockHandled";

// 高置信广告域名：命中即中断请求。刻意保持保守，避免误伤正常业务接口。
static NSArray<NSString *> *FLEXingDefaultAdHostKeywords(void) {
    static NSArray *list;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        list = @[
            @"doubleclick.net", @"googlesyndication.com", @"googleadservices.com",
            @"adservice.google.com", @"gdt.qq.com", @"pgdt.gtimg.cn", @"gdtimg.com",
            @"pangolin-sdk-toutiao.com", @"pglstatp-toutiao.com", @"csjplatform.com",
            @"mobads.baidu.com", @"mobads-logs.baidu.com", @"tanx.com",
            @"alimama.com", @"mmstat.com", @"sigmob.cn", @"mintegral.com",
            @"pangle.io", @"applovin.com", @"chartboost.com", @"inmobi.com",
            @"vungle.com", @"mopub.com", @"unityads.unity3d.com",
        ];
    });
    return list;
}

static NSLock *FLEXingAdBlockLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSArray<NSString *> *gFLEXingAdHostKeywords;
static BOOL gFLEXingAdBlockEnabled = NO;

// ─── NSURLProtocol：按域名拦截请求 ────────────────────────────────────────────

@interface FLEXingAdBlockURLProtocol : NSURLProtocol
@end

@implementation FLEXingAdBlockURLProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if (!gFLEXingAdBlockEnabled) return NO;
    if ([NSURLProtocol propertyForKey:kFLEXingAdBlockHandledKey inRequest:request]) return NO;

    NSString *host = request.URL.host.lowercaseString;
    NSString *url = request.URL.absoluteString.lowercaseString;
    if (host.length == 0 && url.length == 0) return NO;

    NSArray<NSString *> *keywords;
    [FLEXingAdBlockLock() lock];
    keywords = gFLEXingAdHostKeywords;
    [FLEXingAdBlockLock() unlock];

    for (NSString *keyword in keywords) {
        if (host.length > 0 && [host rangeOfString:keyword].location != NSNotFound) return YES;
        if (url.length > 0 && [url rangeOfString:keyword].location != NSNotFound) return YES;
    }
    return NO;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain
                                         code:NSURLErrorCancelled
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    @"FLEXing: ad request blocked"}];
    [self.client URLProtocol:self didFailWithError:error];
}

- (void)stopLoading {
    // 无异步任务需要取消。
}

@end

// ─── WKWebView：注入隐藏广告容器的 CSS ────────────────────────────────────────

static IMP gFLEXingOrigWKLoadRequest = NULL;
static const void *kFLEXingWebViewInjectedKey = &kFLEXingWebViewInjectedKey;

static NSString *FLEXingAdBlockScriptSource(void) {
    return @"(function(){"
           @"try{"
           @"var css='[class*=\"ad-\"],[class*=\"ad_\"],[class*=\"advert\"],"
           @"[class*=\"sponsor\"],[class*=\"promot\"]{display:none !important;"
           @"visibility:hidden !important;height:0 !important;}';"
           @"var s=document.createElement('style');s.type='text/css';"
           @"s.appendChild(document.createTextNode(css));"
           @"(document.head||document.documentElement).appendChild(s);"
           @"}catch(e){}"
           @"})();";
}

static void FLEXingInjectAdBlockScriptIntoWebView(WKWebView *webView) {
    if (!webView) return;
    if (objc_getAssociatedObject(webView, kFLEXingWebViewInjectedKey)) return;
    objc_setAssociatedObject(webView, kFLEXingWebViewInjectedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    WKUserContentController *controller = webView.configuration.userContentController;
    if (!controller) return;
    WKUserScript *script = [[WKUserScript alloc]
        initWithSource:FLEXingAdBlockScriptSource()
         injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
      forMainFrameOnly:NO];
    [controller addUserScript:script];
}

static void FLEXingInstallWKWebViewHookIfNeeded(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"WKWebView");
        if (!cls) return;
        Method method = class_getInstanceMethod(cls, @selector(loadRequest:));
        if (!method) return;

        IMP original = method_getImplementation(method);
        IMP replacement = imp_implementationWithBlock(^(WKWebView *webView, NSURLRequest *request) {
            if (gFLEXingAdBlockEnabled) {
                FLEXingInjectAdBlockScriptIntoWebView(webView);
            }
            if (gFLEXingOrigWKLoadRequest) {
                ((void (*)(id, SEL, id))gFLEXingOrigWKLoadRequest)(
                    webView, @selector(loadRequest:), request);
            }
        });
        gFLEXingOrigWKLoadRequest = original;
        method_setImplementation(method, replacement);
    });
}

@implementation FLEXingNetworkAdBlocker

+ (NSArray<NSString *> *)defaultHostKeywords {
    return FLEXingDefaultAdHostKeywords();
}

+ (BOOL)isEnabled {
    return gFLEXingAdBlockEnabled;
}

+ (void)setEnabled:(BOOL)enabled hostKeywords:(NSArray<NSString *> *)keywords {
    NSArray<NSString *> *effective = keywords.count > 0
        ? [keywords copy] : FLEXingDefaultAdHostKeywords();

    [FLEXingAdBlockLock() lock];
    gFLEXingAdHostKeywords = effective;
    BOOL wasEnabled = gFLEXingAdBlockEnabled;
    gFLEXingAdBlockEnabled = enabled;
    [FLEXingAdBlockLock() unlock];

    if (enabled) {
        if (!wasEnabled) {
            [NSURLProtocol registerClass:[FLEXingAdBlockURLProtocol class]];
            NSLog(@"[FlexPatch] 已启用广告域名拦截：%lu 条关键词",
                  (unsigned long)effective.count);
        }
        FLEXingInstallWKWebViewHookIfNeeded();
    } else if (wasEnabled) {
        [NSURLProtocol unregisterClass:[FLEXingAdBlockURLProtocol class]];
        NSLog(@"[FlexPatch] 已关闭广告域名拦截");
    }
}

@end
