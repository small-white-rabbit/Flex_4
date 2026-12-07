//
//  FLEXingPullPosterGuard.h
//  FlexPatch — 下拉海报广告（「二楼」/ 刷新广告）拦截
//
//  场景（虎扑推荐页）：下拉约 20pt 触发普通刷新；继续下拉越过阈值就弹出全屏海报
//  广告 HCADManager.HCPullPosterADV2ViewController，广告自带「摇一摇」互动，
//  摇一下就跳到别的 App / App Store。刷新是用户要的，广告不是。
//
//  为什么不走规则：
//    * 海报广告是 App 自己的 Swift 视图控制器，出现在刷新手势里，
//      没有稳定的视图树节点可以挂 L2/L3 规则；
//    * L1 的 Skip 规则要等规则安装器按类名解析，而这类广告 VC 的类名带版本
//      （…ADV2ViewController / …SDKPosterADViewController），逐个配不现实。
//
//  拦截分两层：
//    1) 类级：解析到海报广告 VC 后，把 -showFromViewWithSourceView: 变成空实现，
//       广告没有机会展示；同时把 autoJumpAction / 摇一摇跳转一并禁掉做兜底。
//    2) 全局兜底：hook -[UIViewController presentViewController:animated:completion:]，
//       拦住任何「类名像海报广告」的 VC 被 modal 出来 —— 即使类还没加载、
//       或者 App 换了新的调用入口。
//
//  拦截后调用该 VC 的 closeClosure（App 自己的「广告已关闭」回调），让下拉头 /
//  刷新态按正常路径复原，避免刷新流程卡在「广告正在展示」。
//
//  开关跟随「去广告 / Hook 规则」（FLEXingIsPatchesEnabled）：关了补丁就不拦，
//  与 F5/F6 的语义保持一致。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingPullPosterGuard : NSObject

+ (instancetype)sharedGuard;

/// 启动拦截（幂等）。内部判断 FLEXingIsPatchesEnabled，关闭时什么都不做。
- (void)startForBundle:(NSString *)bundleIdentifier;

/// 还原全部钩子（关闭开关 / 热重载时调用）。
- (void)stop;

/// 诊断快照：拦了几次、拦到哪些类、最近一次走的哪条通道。
- (NSDictionary<NSString *, id> *)diagnostics;

@end

NS_ASSUME_NONNULL_END
