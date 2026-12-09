//
//  FLEXingPageAdSlotTakeover.h
//  FlexPatch — 整页广告位接管（2026-12-09，方案 §4）
//
//  只操作「已检测到的那一个活的翻页器」，判据基于对象、不基于私有方法名猜测，
//  也不在后台扫全类表（这是 1.7.26~29 FLEXingPageSlotHealer 失败与崩溃的两个根因）。
//
//    · UIPageViewController：在 dataSource 的具体类上接管
//      pageViewController:viewControllerAfter/BeforeViewController:，原实现返回的是广告页
//      就以它为参数再取下一页（最多连跳 2 次）。不改 contentOffset、不碰 App 记账。
//    · UICollectionView 分页列表：只接受「能证明身份」的数组 —— dataSource 的对象属性
//      count == numberOfItemsInSection 且广告页对应位置的元素判为广告。证实后接管该 getter
//      过滤广告元素，并复核 dataSource 的 numberOfItemsInSection 同步变化，否则立即撤销。
//    · 接管后 3 秒内页面无可见内容（白屏）→ 自动撤销并记录，该类本进程不再接管。
//
//  门禁：与 FLEXingFeedAdDataFilter 同口径（准入 + 非安全模式），由 FLEXingRuleInstaller
//  启停；stop 还原全部 IMP（class_addMethod 装上的不能撤，记录表保留找回原实现）。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingPageAdSlotTakeover : NSObject
+ (instancetype)sharedTakeover;
- (void)startForBundle:(NSString *)bundleIdentifier;
- (void)stop;
- (NSDictionary<NSString *, id> *)diagnostics;
@end

NS_ASSUME_NONNULL_END
