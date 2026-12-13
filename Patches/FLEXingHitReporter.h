//
//  FLEXingHitReporter.h
//  FlexPatch — 把规则命中统计定期写入当前 App 容器
//
//  2026-12-13（借鉴 appfix「注入状态」页）：同一份 hits.json 里顺带回写每条规则的
//  装载状态（installed / classNotFound / methodNotFound / 不支持：… / queued），
//  管理 App 不进目标 App 也能看到「装上没有、为什么没装上」。
//

#import <Foundation/Foundation.h>

@class FLEXingRule;

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingHitReporter : NSObject

/// 规则装载完成后调用；会先清空上一轮统计，再每 2 秒落盘一次。
+ (void)startForBundle:(NSString *)bundleID;

/// 立即落盘（切后台 / 关闭补丁时调用）。
+ (void)flush;

/// 停止统计并清空本次运行的数据（含装载状态登记）。
+ (void)stop;

/// 登记要回写装载状态的规则（持有规则对象本身，落盘时读它当下的 installStatus，
/// 这样「类延迟加载 → 重扫装上」之后状态会自动变成已装上）。
/// installed：已交给 L1 / L2 引擎的规则；queued：onViewAppear 排队、还没交给引擎的规则。
/// replace=YES 时先清空旧登记（冷启动 / 热重载整轮替换）；NO 为追加（排队规则补装）。
+ (void)trackInstalledRules:(NSArray<FLEXingRule *> *)installed
                queuedRules:(nullable NSArray<FLEXingRule *> *)queued
                    replace:(BOOL)replace;

@end

NS_ASSUME_NONNULL_END
