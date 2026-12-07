//
//  FLEXingFeedAdHider.h
//  FlexPatch — 信息流广告视图兜底隐藏（不依赖规则 / 不依赖 AI 分析包）
//
//  解决的问题：信息流广告「大多数时候能屏蔽，但偶尔又冒出来一个」。
//  根因不是规则写错，而是规则的锚点跟着「采样到的那一个具体样式类」走：
//  同一个广告位会按素材类型换用不同子类渲染（大图 / 竖图 / 图集 / 视频 …），
//  它们都继承同一个广告基类。规则只覆盖其中一种，下次换成另一种就漏。
//
//  本模块走另一条路：不认具体类，只认「广告视图体系」。
//    1) 启动时在后台线程枚举运行时类，挑出「类名带广告语义」且不是 Cell 的
//       UIView 子类，给它们的 didMoveToSuperview 装一次类级钩子；
//    2) 这类视图一旦进入某个带 contentView 的宿主（UITableViewCell /
//       UICollectionViewCell / ReusableView）子树，就 hidden 掉自己；
//    3) 行高不由本模块处理 —— 隐藏之后「整行什么都看不到」的判定交给
//       FLEXingPlaceholderHealer（F6），由它在尺寸层把这一行收掉，内容回到
//       可见时 F6 自己会还原。两者用同一套「类名像广告」的父链判定。
//
//  为什么只做 hidden、不压高度：压高度要按列表类型走不同通道（table 自适应 /
//  collection self-sizing / IGListKit 固定尺寸），F6 已经把这三条通道都接好了；
//  本模块只负责「让广告不可见」这一件事，职责单一，也不会和 F5 的受控坍陷打架。
//
//  安全边界：
//   * 只碰「类名带广告语义」的类，且必须是 UIView 子类；
//   * 广告 Cell 类（UICollectionReusableView 体系）一律跳过 —— 共用 Cell 类被
//     hidden 后复用到普通行会让正常内容整行消失，这类交给 F5 的受控坍陷；
//   * 只隐藏「位于 cell 内」的广告视图。全屏广告（启动图 / 插屏 / 海报）的视图
//     没有 contentView 宿主，不归本模块管，仍由各自机制处理；
//   * 类枚举在专用后台队列里跑一次，主线程只做 IMP 替换。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingFeedAdHider : NSObject

+ (instancetype)sharedHider;

/// 启动（幂等）。跟随「去广告 / Hook 规则」总开关，由 FLEXingRuleInstaller 在
/// PatchesEnabled 门禁之后调用；重复调用无副作用。
- (void)startForBundle:(NSString *)bundleIdentifier;

/// 还原全部类级钩子（热重载 / 关闭补丁时调用）。
- (void)stop;

/// 诊断快照：接管了多少类、命中多少次、最近命中的类名。
- (NSDictionary<NSString *, id> *)diagnostics;

@end

NS_ASSUME_NONNULL_END
