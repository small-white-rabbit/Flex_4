//
//  FLEXingAdProbeOracle.h
//  FlexPatch — 广告反事实探针 · 判定器
//
//  探针的全部结论都由本模块给出，且只回答两个互相独立的观测：
//    1. 广告意图（intent）：这一次启动，App 到底有没有试图展示开屏广告；
//    2. 广告在场（presence）：广告载体现在在不在屏幕上、是不是"被规则藏掉但没结束"。
//
//  为什么必须两个都要：冷启动后"没有广告"有三种完全不同的原因——干预生效、
//  这次本来就没拉到、服务端频次已满。只看"没有广告"会把它算成成功，
//  那比现在识别太广更糟。三态判定（见 FLEXingAdProbeVerdict）就是据此设计的。
//
//  意图信号只取两路，都不新增 hook：
//    · FLEXingLaunchAdTerminator 的既有计数（S0 拦截 / 定时器 fire / dismiss block），
//      它本来就在冷启动窗口内装好；
//    · 窗口树里存在广告载体（含被规则藏掉的、不隐藏的）。
//  绝不使用域名：FLEXingNetworkAdBlocker 的域名拦截已下线（installer 恒传 NO），
//  拿它当意图信号会永远得到"无意图"。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FLEXingAdPresenceState) {
    FLEXingAdPresenceStateUnknown = 0,
    /// 没有广告载体在屏。
    FLEXingAdPresenceStateAbsent,
    /// 广告载体在屏且可见 = 广告还没结束。
    FLEXingAdPresenceStatePresent,
    /// 载体还在、但被规则藏掉了。这不算成功：隐藏视图不会触发任何结束信号，
    /// 典型表现是"广告没了、倒计时还在走"。
    FLEXingAdPresenceStateHiddenByRule,
};

typedef NS_ENUM(NSInteger, FLEXingAdProbeVerdict) {
    /// 观测不到意图，无法判断。绝不计成功。
    FLEXingAdProbeVerdictInconclusive = 0,
    /// 意图有、广告也出来了 = 干预无效。
    FLEXingAdProbeVerdictFailed,
    /// 意图有、广告始终没出现 = 干预生效。
    FLEXingAdProbeVerdictSucceeded,
};

@interface FLEXingAdProbeOracle : NSObject

+ (instancetype)sharedOracle;

/// 一次有界观测：每 0.4 秒采一次，直到 duration 秒结束（不超过 10 秒）。
/// 期间记录"广告第一次出现"的时刻；只要出现过，本轮就一定判 Failed。
/// completion 在主线程回调，detail 是可直接展示的中文结论。
- (void)beginObservationWithDuration:(NSTimeInterval)duration
                          completion:(void (^)(FLEXingAdProbeVerdict verdict,
                                               NSString *detail))completion;

/// 中途放弃（页面关闭 / 用户停止 / 即将退出进程）。
- (void)cancel;

/// 当前在场状态（主线程）。
+ (FLEXingAdPresenceState)presenceState;
/// 主界面是否可见（广告结束的必要条件）。
+ (BOOL)appContentVisible;
/// 最外层广告锚点：面积 ≥85% 且类名像开屏/广告的第一个视图。
+ (nullable UIView *)adAnchor;
/// 全部广告候选视图（按面积降序）。
+ (NSArray<UIView *> *)adCandidates;
/// 意图是否可观测（LAT 未武装且窗口树里也没有广告载体时为 NO）。
+ (BOOL)intentObservable;
/// 意图明细：channel / lat 计数 / 窗口命中数。
+ (NSDictionary<NSString *, id> *)intentSummary;

/// 文字描述，给 UI 与台账用。
+ (NSString *)presenceText;
+ (NSString *)intentText;

@end

NS_ASSUME_NONNULL_END
