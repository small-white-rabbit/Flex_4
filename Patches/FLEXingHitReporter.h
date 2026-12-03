//
//  FLEXingHitReporter.h
//  FlexPatch — 把规则命中统计定期写入当前 App 容器
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingHitReporter : NSObject

/// 规则装载完成后调用；会先清空上一轮统计，再每 2 秒落盘一次。
+ (void)startForBundle:(NSString *)bundleID;

/// 立即落盘（切后台 / 关闭补丁时调用）。
+ (void)flush;

/// 停止统计并清空本次运行的数据。
+ (void)stop;

@end

NS_ASSUME_NONNULL_END
