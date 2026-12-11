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
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingPlaceholderHealer : NSObject

+ (instancetype)sharedHealer;

/// 启动自愈守护（幂等）。内部读 FLEXingIsPlaceholderHealEnabledForBundle，
/// 关闭时什么都不做。可在 %ctor / 规则安装入口重复调用。
- (void)startForBundle:(NSString *)bundleIdentifier;

/// 停止并还原本模块安装的全部尺寸钩子（关闭开关 / 热重载时调用）。
- (void)stop;

/// 规则 / 兜底隐藏刚把某个视图藏掉时调用：立刻把「这一行是空白」登记进去。
///
/// 为什么需要这个入口：扫描只看**可见** cell，而行被藏掉的那一刻往往还没滚进视野，
/// 等它进视野再走「连续 3 次确认」（约 1.8s）才会被收掉 —— 用户看到的就是一块
/// 广告消失后残留的空白。这里把「我们自己刚藏掉了这一行的内容」这个确定性结论
/// 直接写成「已确认」，下一帧布局就把高度收掉，连空白都不会被看见。
///
/// 只在主线程调用；视图不在 collection cell 里（表格 / 全屏广告 / 普通子视图）时
/// 直接返回，表格行高由 cell 的 self-sizing 钩子处理。
- (void)noteHiddenContentInCellContainingView:(UIView *)view;

/// 1.9.3：**规则亲自隐藏**（隐藏 / 持久隐藏）时调用，语义比上面那条更强。
///
/// 上面那条为了避开「可复用 Cell + 即时空更新」造成的 indexPath 漂移（1.8.15），
/// 把这类行降级成「常规扫描 + 连续 3 次确认」——代价是稳态扫描 0.6s/轮时，
/// 从藏掉内容到行高收走要 1.2s 以上，加上重排延后用户会看到约 2s 的空白。
/// 这条入口把「这一行为什么空」当成确定性结论，一次把确认写满，再由 0.2s 延后的
/// 重排队落地；判定口径（3 次确认、受保护行、加载中豁免）一概不变。
///
/// 整行仍有可见内容时不会收行（那会把正常内容一起删），只会：
///   ① 在诊断里留下 uncollapsibleRows 证据（隐藏类 / 行高 / 仍可见的子视图类）；
///   ② 对自适应高度行做一次重排，让它按新约束自己缩短（不猜高度）。
- (void)noteRuleHiddenContentInView:(UIView *)view;

/// 诊断快照：接管了多少类、跳过了多少系统类、最近一次判定结果等。
- (NSDictionary<NSString *, id> *)diagnostics;

@end

NS_ASSUME_NONNULL_END
