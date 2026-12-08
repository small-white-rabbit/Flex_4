//
//  FLEXingPageSlotHealer.h
//  FlexPatch
//
//  整页广告位（广告独占翻页器一页，如 UC 小说插页）在视图层无解：
//  广告视图 hidden / frame 归零 / F6 行高坍陷都只改变「这一页画什么」，
//  改变不了「页序列里有几页」—— 页槽位由 pageDataSource 决定。
//  本模块在页数据链上工作：接管翻页器「取相邻页 VC」的出口，
//  发现整页广告 VC 就沿原链再取一页，让广告页根本不进入复用页容器。
//  不改 contentOffset、不改阅读进度记账、不硬编码任何 App 类名。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingPageSlotHealer : NSObject

+ (instancetype)sharedHealer;

/// 幂等启动。内部读 FLEXingIsPageSlotSkipEnabledForBundle，
/// 并跟随「去广告 / Hook 规则」总门禁（由 FLEXingRuleInstaller 调用）。
- (void)startForBundle:(NSString *)bundleIdentifier;

/// 停止生效（钩子保留但空转，避免开关切换后 IMP 已还原却因去重不再安装）。
- (void)stop;

/// 供识别诊断 modules.pageSlotHealer 使用。
- (NSDictionary<NSString *, id> *)diagnostics;

@end

NS_ASSUME_NONNULL_END
