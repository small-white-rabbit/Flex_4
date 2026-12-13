//
//  FLEXingNetBroker.h
//  FlexPatch — 借用 SpringBoard 代发 HTTPS 请求
//
//  背景（国行设备）：iOS 10 起国行机对「应用联网」有独立授权，首次联网由系统
//  弹框放行。越狱后用 dpkg / uicache 装进 /Applications 的 App（本项目的
//  FLEXingManager、Cydia 等）不会得到这个弹框，系统直接拒绝所有连接，表现为
//  CFNetwork -1020 / NSURLErrorDataNotAllowed，提示
//  “A data connection is not currently allowed.”。删 NECP 授权库或装
//  ConditionalWiFi / Renet 都是让用户改系统状态，代价大。
//
//  本模块不碰系统授权：管理 App（no-sandbox，可写共享 Preferences）把请求写成
//  文件 + Darwin 通知；常驻的 SpringBoard 进程（Apple 平台进程，不受该授权限制）
//  用 NSURLSession 代拉，把结果写回文件。仅支持 HTTPS，限制响应大小与请求时效。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

extern NSString * const FLEXingNetBrokerRequestNotification;
extern NSString * const FLEXingNetBrokerResponseNotification;
/// SpringBoard 侧每 5 秒广播一次，用于判断插件是否真的运行在 SpringBoard 里
/// （不依赖文件写入，可区分「没注入」和「写目录被沙盒拒绝」）。
extern NSString * const FLEXingNetBrokerHeartbeatNotification;

/// 启动 SpringBoard 侧代发服务（幂等）。只在 SpringBoard 进程里生效，其余进程直接返回。
void FLEXingNetBrokerStartServerIfNeeded(void);

/// 通过 SpringBoard 代发 HTTPS GET。completion 在主线程回调。
/// statusCode 为 0 表示请求没有拿到 HTTP 响应（error 非空）。
void FLEXingNetBrokerFetch(NSString *urlString,
                           NSDictionary<NSString *, NSString *> * _Nullable headers,
                           NSTimeInterval timeout,
                           void (^completion)(NSInteger statusCode,
                                              NSDictionary * _Nullable responseHeaders,
                                              NSData * _Nullable data,
                                              NSError * _Nullable error));

/// 诊断：serverSeen（是否检测到 SpringBoard 代发心跳）、serverStatus（心跳内容）、
/// writableDirectory（本进程实际写入的目录）、directories（全部候选目录）。
NSDictionary *FLEXingNetBrokerDiagnostics(void);

/// SpringBoard 代发服务是否可用（检测到心跳）。不可用时不要排队等待，直接走失败提示。
BOOL FLEXingNetBrokerServerIsAvailable(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
