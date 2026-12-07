//
//  FLEXingPlaceholderHealer.h
//  FlexPatch — F6 · 列表占位自愈（不依赖规则 / 不依赖 AI 分析包）
//
//  解决的问题：广告被隐藏了，但列表里那块空白还在。
//  根因有三层：
//    1) hidden / alpha 只是不绘制，列表仍按原尺寸给这一行分配空间；
//    2) 尺寸来源不在 contentView 上 —— UITableView 自适应行高会跟随 contentView，
//       但 UICollectionView（含 IGListKit）的 item 尺寸由 layout / self-sizing
//       决定，压 contentView 高度对它完全无效（F5 因此对 collection cell 无效）；
//    3) 更隐蔽的一层：IGListKit 的 IGListCollectionViewLayout（以及 estimatedItemSize
//       为 .zero 的 FlowLayout）**根本不问 cell 要尺寸**，只向 delegate / datasource
//       的 collectionView:layout:sizeForItemAtIndexPath: 要固定值。只 hook cell 的
//       self-sizing 入口，这类列表（虎扑首页就是）一次都不会调用钩子，
//       表现为「空白占位原样存在、自愈毫无反应」。
//
//  本模块不走规则，直接做「可疑空白行的自愈」，三条尺寸通道：
//    1) preferredLayoutAttributesFittingAttributes:（collection self-sizing）
//    2) systemLayoutSizeFittingSize:（table / 自适应布局）
//    3) collectionView:layout:sizeForItemAtIndexPath:（固定尺寸布局，按 indexPath 记账）
//    扫描可见 cell → 若「cell 自身或其 contentView 子树完全不可见」且仍占着
//    可见高度 → 连续确认若干次后在尺寸层把这一行收掉，并记住这类 cell 需要自愈。
//    每次尺寸计算都实时重算，普通内容一出现立刻还原，不会污染正常行。
//
//  与 F5 的分工：F5 是「有规则、认锚点类」的受控坍陷；本模块是「没有规则也能
//  自己发现空白」的兜底，两者可共存，互不依赖。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingPlaceholderHealer : NSObject

+ (instancetype)sharedHealer;

/// 启动自愈守护（幂等）。内部读 FLEXingIsPlaceholderHealEnabledForBundle，
/// 关闭时什么都不做。可在 %ctor / 规则安装入口重复调用。
- (void)startForBundle:(NSString *)bundleIdentifier;

/// 停止并还原本模块安装的全部尺寸钩子（关闭开关 / 热重载时调用）。
- (void)stop;

/// 诊断快照：接管了多少类、跳过了多少系统类、最近一次判定结果等。
- (NSDictionary<NSString *, id> *)diagnostics;

@end

NS_ASSUME_NONNULL_END
