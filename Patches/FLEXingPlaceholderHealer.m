//
//  FLEXingPlaceholderHealer.m
//  FlexPatch — F6 · 列表占位自愈
//
//  设计取舍（为什么这样写）：
//   * 不走规则、不读 AI 分析包 —— 触发条件完全来自运行时事实：「这一行确实
//     什么都看不到，却还占着高度」。因此不会因为规则漏配而失效。
//   * 尺寸层有三条通道，覆盖三种真实存在的尺寸来源：
//       1) preferredLayoutAttributesFittingAttributes:  → collection cell 自适应
//       2) systemLayoutSizeFittingSize:（含带优先级重载）→ table cell / 自适应布局
//       3) collectionView:layout:sizeForItemAtIndexPath: → 固定尺寸布局
//     第 3 条是关键补充：IGListKit 的 IGListCollectionViewLayout（以及
//     estimatedItemSize = .zero 的 FlowLayout）根本不会问 cell 要尺寸，只问 delegate
//     / datasource 的固定尺寸。只 hook 1、2 时这类列表（虎扑首页就是）一次都不会调用
//     钩子，表现为「空白占位原样存在、自愈毫无反应」。
//   * 通道 3 需要知道「哪个 indexPath 是空白行」，而布局计算尺寸时 cell 可能还不存在，
//     所以扫描期把「已确认空白」的 indexPath 记在一张按列表实例隔离的表里
//     （cell 类名 + 高度 + 确认次数 + 数据快照），尺寸钩子只对这些行返回 0 高，
//     并主动 invalidateLayout 让布局重排；不自己搬 frame，避免与各种 layout 打架。
//   * 记录必须粘住（不能随 cell 滚出屏幕过期）：否则空白行滚出屏幕后高度恢复，
//     下方内容会突然下跳。安全阀是「数据快照校验」：分区数 / 每个分区的条目数一变，
//     就逐条作废不可信的行记录（下标越界、分区条目变少、分区消失），宁可短暂还原，
//     也不把真实内容收成 0 高；分页追加类变化保留下标不变的老记录，避免翻页跳动。
//   * 绝不给可复用 Cell 写 hidden / alpha / frame：只改「这一行被认为需要的尺寸」，
//     判据消失就自动还原，复用成普通行不会继承零高度。
//   * 连续确认 + 实例级确认标记：短暂空白（骨架屏、转场动画）不会被收掉。
//   * 系统类（UI* / _UI*）一律不装 cell 尺寸钩子：避免拖慢全局列表。
//

#import "FLEXingPlaceholderHealer.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <stdint.h>
#import <string.h>
#import <math.h>
#import "FLEXingAppConfig.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingRuleStore.h"

// 尺寸来源选择器（通道 3）。
// 必须是宏而不是 `static SEL const`：@selector 不是编译期常量，
// 用于静态初始化会直接编译失败（CI 已踩过）。
#define kFLEXingHealerSizeForItemSEL @selector(collectionView:layout:sizeForItemAtIndexPath:)
// 通道 4：表格行高来源（delegate）。同样必须是宏。
#define kFLEXingHealerHeightForRowSEL @selector(tableView:heightForRowAtIndexPath:)

// ─── 硬预算：所有遍历都必须有界，避免列表滚动时掉帧 ──────────────────────────
static const NSInteger kHealerMaxContainers     = 10;    // 每次最多考察几个列表容器
                                                         // （6 不够：tab 页里常有 6+ 个仍在窗口树上的
                                                         //   容器，DFS 顺序会把内层的真列表挤出去）
static const NSInteger kHealerMaxViewVisit      = 900;   // 容器收集阶段最多访问多少视图
// 视图树深度预算：首页类 feed 的列表常常埋在第 16~26 层
// （HPHomePageScrollView > UIView > UIView > UIView > IGListCollectionView），
// 早期设 14 会让这类列表**根本进不了容器列表**，表现为「自愈完全没反应」。
static const NSInteger kHealerMaxTreeDepth      = 30;
static const NSInteger kHealerMaxCellsPerTick   = 120;   // 每次最多考察多少个可见 cell
static const NSInteger kHealerSubtreeDepth      = 3;     // contentView 子树最多下钻几层
static const NSInteger kHealerSubtreeBudget     = 32;    // 单个 cell 最多访问多少个节点
// 1.9.6：表头子树比 cell 深得多（banner 组件常是 宿主>iCarousel>包装>页 4 层），
// 用 cell 的 3 层预算会在「还没走到 banner」的地方就判「预算不足 ⇒ 非空」。
static const NSInteger kHealerHeaderSubtreeDepth  = 8;
static const NSInteger kHealerHeaderSubtreeBudget = 160;
static const CGFloat   kHealerMinHeight         = 24.0;  // 低于这个高度不值得动（分隔行）
// 1.9.6：表里「非槽位」的浮动 banner 容器（App 直接 addSubview 到表上的那种）
// 低于这个高度一律不碰 —— 那可能是分隔线、滚动条、角标，压掉就是画错。
static const CGFloat   kHealerMinFloatingHostHeight = 22.0;
static const NSInteger kHealerConfirmTicks      = 3;     // 连续几次判空才锁定
/// 1.9.10：坍陷后连续几轮看到可见内容就放开。2 轮 ≈ 1.2s（快扫阶段 0.4s），
/// 足够避开「首帧还在渲染」的抖动，又不会让「一条缝」留到用户翻页。
static const NSInteger kHealerRegrowTicksToRelease = 2;
static const NSTimeInterval kHealerTickInterval = 0.6;   // 扫描周期
// 启动后的快速扫描：目标是「打开页面那一瞬间的空白」不要被看见。
// 前 6 轮 × 0.2s ≈ 1.2s 内加速（1.7.7 的消闪效果），之后回到 0.6s。
// 轮数从 12 降到 6：0.2s 一轮要把整棵树走一遍，跑太久会在信息流上掉帧。
static const NSTimeInterval kHealerFastTickInterval = 0.2;
static const NSUInteger   kHealerFastTickCount    = 6;
// 待确认行的加速扫描（1.9.3）：只要还有「已登记、未确认」的行，就把扫描临时切到
// 0.15s 一轮，直到它确认（或撤销）为止。
// 起因：确认需要 3 次，稳态周期 0.6s ⇒ 从「内容被藏掉」到「行高收走」最少 1.2s，
// 加上重排的 0.35s 延后，实测用户看到约 2s 的空白。判定口径一概不动（仍然 3 次），
// 只是把观察间隔压短，所以不会多收一行，也不会缩短「不够稳定」的判断。
static const NSTimeInterval kHealerBurstTickInterval = 0.15;
static const NSUInteger   kHealerBurstTickCount    = 4;
// 确认标记有效期必须**大于最长扫描间隔**（降频后是 3 × 0.6 = 1.8s），
// 否则标记会在两次扫描之间过期，表现为「收掉 → 还原 → 再收掉」的周期闪烁。
static const NSTimeInterval kHealerConfirmTTL   = 3.0;
// 已知空白类（已经锁定过的 cell 类）再次判空时只需 2 次确认：
// 数据刷新会清空行记录，用 2 次把「还原 → 再收掉」的可见空窗压到 1.2s 内。
static const NSInteger kHealerKnownClassConfirmTicks = 2;
// 行记录不是永久有效的：数据快照校验只覆盖「看得见的变化」，
// 一个滚出屏幕、之后被 App 换掉数据源的行会留下僵尸记录，
// 等下次某个 indexPath 复用时把完全无关的正常内容收成 0 高。
// 每轮扫描都会刷新仍在观察的行的 lastSeen，超过这个时长没再见过就作废。
static const NSTimeInterval kHealerRowTTL      = 45.0;
// ─── 1.9.5：稳定性（不再「收 → 展 → 收」多轮反复） ───────────────────────────
// 雪球实测：banner 行的空白会「收起、展开、再收起」来回好几轮，最后才稳住；
// 而且最后一轮里推荐卡会糊到下一行上。两个来源都必须堵：
//   ① 单帧的「这一格换了 cell 类」被当成真漂移 → 撤销记录 → 行高弹回 → 下一轮
//      又判空重记。重排窗口 / 插入动画 / 复用都会产生这种一帧假象，所以要求
//      连续两轮不符才撤销；
//   ② 撤销之后 0.2s 重排一落地就允许重建记录，等于自己给自己制造循环。
//      撤销后给该格一个短冷却，等宿主结构先定下来。
static const NSInteger kHealerDriftSuspectTicks = 2;
static const NSTimeInterval kHealerDriftCooldown = 3.0;
// 主线程护栏：单轮扫描超过这个耗时就主动跳轮。1.7.7~1.7.10 的卡顿教训是
// 「热路径没有上限，靠人肉发现」；这里给 F6 一个可观测、会自动退让的硬预算。
// 4ms 约为 60fps 一帧的 1/4，正常轮次（缓存命中、≤120 cell）远低于它。
static const NSTimeInterval kHealerTickBudget   = 0.004;
static const NSUInteger   kHealerBudgetSkipRounds = 2;   // 超预算后跳过几轮

// ─── 1.7.30：三道新护栏 ──────────────────────────────────────────────────────
// 起因：中国移动（零规则、开关关闭）被误收行后「继续下滑即闪退」。
//   ① 规则闸：没有启用规则的 App 一律不猜空白（它藏不出广告，只会误收骨架屏）；
//   ② 加载中豁免：骨架屏 / 下拉刷新 / 转圈动画的行一律放行 —— 那不是「广告残留的
//      空白」，而是「内容还没来」，收掉它等于骗宿主说这行没人要，分页与布局记账
//      随之错位；
//   ③ 每容器坍陷上限：广告位再多也不会在同一个列表里连着收几十行。超过上限说明
//      判据已经把正常内容当成空白了，此时必须停手，而不是继续收下去。
static const NSTimeInterval kHealerRuleRecheckInterval   = 3.0;  // 规则闸复查间隔
static const NSInteger kHealerMaxConfirmedRowsPerContainer = 12; // 单容器最多收几行
// 加载中特征：类名命中这些词根的视图（骨架屏三方库的常规命名）。
// 只做子串匹配，不做分词 —— 这些词根不会出现在正常内容类名里。
static NSString * const kFLEXingHealerLoadingClassMarkers[] = {
    @"skeleton", @"Skeleton", @"shimmer", @"Shimmer",
    @"loading", @"Loading", @"placeholder", @"Placeholder",
};

/// 实例级「已确认是空占位」标记（存 CFAbsoluteTime）。
/// 钩子只对带这个标记、且当前仍判空的实例生效：cell 复用成普通行后，
/// 实时判空会立刻返回 NO，零高度不会传染给正常条目。
static void *kFLEXingHealerConfirmedKey = &kFLEXingHealerConfirmedKey;

/// 诊断计数（原子，尺寸钩子每帧可能被调用几十次，不能为计数加锁）。
/// 「F6 没生效」时先读 exitCalls：0 = 这条通道根本没被调用（钩子没装 / 布局不问它），
/// 有数但没效果再看 protectedBy 是不是被判据放行了。
typedef NS_ENUM(NSInteger, FLEXingHealerExitKind) {
    FLEXingHealerExitPCAttrs = 0,
    FLEXingHealerExitSize,
    FLEXingHealerExitSizePrio,
    FLEXingHealerExitSizeForItem,
    FLEXingHealerExitHeightForRow,
    FLEXingHealerExitKindCount,
};
static int32_t gHealerExitHits[FLEXingHealerExitKindCount];
static const char * const kFLEXingHealerExitNames[] = {
    "preferredLayoutAttributes", "systemLayoutSize", "systemLayoutSizePrio",
    "sizeForItem", "heightForRow"
};
static inline void FLEXingHealerNoteExit(FLEXingHealerExitKind kind) {
    __sync_fetch_and_add(&gHealerExitHits[kind], 1);
}

typedef NS_ENUM(NSInteger, FLEXingHealerProtectionKind) {
    FLEXingHealerProtectionNone = 0,
    FLEXingHealerProtectionOffscreenContainer,
    FLEXingHealerProtectionHiddenContainer,
    FLEXingHealerProtectionSinglePageMedia,
    FLEXingHealerProtectionZoomableImage,
    FLEXingHealerProtectionKindCount,
};
static int32_t gHealerProtectionHits[FLEXingHealerProtectionKindCount];
static const char * const kFLEXingHealerProtectionNames[] = {
    "none", "offscreenContainer", "hiddenContainer", "singlePageMedia", "zoomableImage"
};

#pragma mark - Hook 记录

@interface FLEXingHealerHookRecord : NSObject
@property (nonatomic, assign) Class cls;
@property (nonatomic, assign) IMP origPCAttrs;    // preferredLayoutAttributesFittingAttributes:
@property (nonatomic, assign) IMP origSize;       // systemLayoutSizeFittingSize:
@property (nonatomic, assign) IMP origSizePrio;   // systemLayoutSizeFittingSize:with...Priority:
@property (nonatomic, assign) BOOL addedPCAttrs;  // YES = 本模块 class_addMethod 加的
@property (nonatomic, assign) BOOL addedSize;
@property (nonatomic, assign) BOOL addedSizePrio;
@end

@implementation FLEXingHealerHookRecord
@end

/// 通道 3 的钩子记录：装在「尺寸来源」的类上（delegate 或 datasource）。
@interface FLEXingHealerSizeSourceRecord : NSObject
@property (nonatomic, assign) Class cls;
@property (nonatomic, assign) IMP original;
@property (nonatomic, assign) BOOL addedMethod;
@end

@implementation FLEXingHealerSizeSourceRecord
@end

static NSMutableDictionary<NSNumber *, FLEXingHealerHookRecord *> *gHealerRecords;
static NSLock *gHealerRecordsLock;          // 保护 gHealerRecords
static NSMutableDictionary<NSNumber *, FLEXingHealerSizeSourceRecord *> *gSizeSourceRecords;
/// 通道 4：装在「tableView:heightForRowAtIndexPath:」实现者类上的记录。
static NSMutableDictionary<NSNumber *, FLEXingHealerSizeSourceRecord *> *gHeightSourceRecords;
static NSLock *gStateLock;                  // 保护 size/height 来源表与 gContainerStates

#pragma mark - 空白行记录（通道 3 用）

/// 一条「这行是空白占位」的记录。粘性存在，直到数据快照变化或这行重新可见且不再是空白。
@interface FLEXingHealerBlankRow : NSObject
@property (nonatomic, copy)   NSString *cellClassName;
@property (nonatomic, assign) CGFloat height;
@property (nonatomic, assign) NSInteger confirms;
@property (nonatomic, assign) CFAbsoluteTime lastSeen;
/// 记账那一刻统一准入闸门的结果。按 indexPath 查询的尺寸钩子拿不到 cell，
/// 只能读这个标志，所以「整屏单页 / 可缩放图片」这类保护必须随记录一起存下来。
@property (nonatomic, assign) BOOL protectedRow;
/// 1.9.5：连续「这一格上的 cell 类与记录不符」的次数。
/// 单帧不符太常见了（重排窗口 / cell 复用 / 宿主插入动画），
/// 一帧不符就撤销记录 → 行高弹回 → 下一轮再判空重记 —— 这就是
/// 「空白收回、展开、再收回」多轮反复的来源。连续两轮才算真漂移。
@property (nonatomic, assign) NSInteger suspectCount;
/// 1.9.5：坍陷期间给 cell 内容视图打的 clipsToBounds，撤销时必须还回去。
/// 记录里存弱引用：cell 被复用/销毁后指针自动变 nil，不持有宿主视图。
@property (nonatomic, weak)   UIView *clippedView;
@property (nonatomic, assign) BOOL clippedOriginalValue;
/// 1.9.9：记账时是否确实看到了「广告类子视图被藏」这种确定性信号。
/// 有这个信号的格子是**真广告位**：哪怕它内部还留着一两个可见的「推广」标签、
/// 轮播圆点，也绝不能因为「内容复现」就撤销（否则广告会重新露出来）。
/// 没有这个信号的是「首帧空壳」（内容还没装载），内容一旦长出来就该撤销。
@property (nonatomic, assign) BOOL adSignal;
/// 1.9.10：坍陷之后「连续看到可见内容」的轮数。
/// 1.9.9 一帧就撤销，遇到「首帧渲染中」的 cell 会来回抖；两轮足够稳，
/// 而坍陷行本来就该尽快放开 —— 这是「只露一条缝」的直接解药。
@property (nonatomic, assign) NSInteger regrowTicks;
@end

@implementation FLEXingHealerBlankRow
@end

/// 单个列表容器的自愈状态。按 UICollectionView 实例弱引用隔离，
/// 同一份布局类被多个列表共用时也不会串味。
@interface FLEXingHealerContainerState : NSObject
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, FLEXingHealerBlankRow *> *rows;
@property (nonatomic, assign) NSInteger sections;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *itemCounts;
@property (nonatomic, assign) BOOL sizeSourceHooked;
@property (nonatomic, assign) CFAbsoluteTime lastValidated;
/// 上次让布局重排的时刻。IGListCollectionViewLayout 的 -invalidateLayout 会整表重算，
/// 同一列表每帧被要求重排时必须去抖，否则滚动直接掉帧。
@property (nonatomic, assign) CFAbsoluteTime lastInvalidate;
@end

@implementation FLEXingHealerContainerState
- (instancetype)init {
    self = [super init];
    if (self) {
        _rows = [NSMutableDictionary dictionary];
        _itemCounts = [NSMutableArray array];
        _lastValidated = 0;
    }
    return self;
}
@end

/// 弱键强值：容器销毁后状态自动出表，不泄漏、也不会把指针复用当成同一个列表。
static NSMapTable<UIScrollView *, FLEXingHealerContainerState *> *gContainerStates;

static NSMutableSet<NSString *> *gKnownBlankClasses;   // 已确认过空白的 cell 类名（进程内）
/// 1.9.7：空白记忆（跨启动）。只记「哪些 cell 类的行被判定过空白」，
/// **绝不记 indexPath** —— 数据刷新/排序后下标会变，按位置恢复等于把正常行收成 0 高。
static NSMutableSet<NSString *> *gPersistedBlankClasses;
static BOOL gPersistedMemoryLoaded;

/// 1.9.10：**误收黑名单**（本次运行 + 跨启动）。
///
/// 这是对「收了又放、放了又收」这类反复的最终回答：一个类只要被撤销过一次
/// （内容复现 / 类名漂移），就说明「这个类的行无法用可见性区分空白与正常」，
/// 本次运行内不再对它做任何坍陷，并把结论写进记忆文件，下次启动直接不碰。
///
/// 为什么必须做到类级：雪球推荐模块里几十行都是同一个 SNBRecommendMarketCell，
/// 类名复核对它们永远「一致」，高度也一样（都是自动行高的 102pt），
/// 于是「记录漂到同类同高正常行上」这件事在**行级无法识别**，只能类级止损。
static NSMutableSet<NSString *> *gAmbiguousClasses;
/// 1.9.11：**表头容器类记忆**（跨启动）。
/// 存的是「哪个类的表头容器曾经被压平过」（SNBRecommendBannerView 之类），
/// 不存 indexPath、不存高度。用途不是「零观察坍陷」那种危险预判，而是
/// 让巡检在 banner 一挂上表时就认出它、立刻装对象级 frame 约束 ——
/// 用户要的「切页面 / 重启 App 也不再出现被收回的占位」就落在这里。
static NSMutableSet<NSString *> *gFlatHeaderClasses;
/// 1.9.13：表头容器类的原始高度（class → 高度）。
/// 重启后表头对象是新建的，巡检看到它时 frame 已被 setFrame: 钩子压成 0，
/// 没有原始高度就无法还原，也无法判断 contentInset.top 是不是为它预留的。
static NSMutableDictionary<NSString *, NSNumber *> *gFlatHeaderHeights;
/// 1.9.14：被「规则亲手隐藏 + 当时整行已空」证明过的 cell 类。
/// 雪球 SNBPublicTimelineADBannerCell 的广告子视图类名（SNBCubeDiscoveryEdtorialView）
/// 不在广告词表里；规则又常在 cell 还没挂进表时就完成隐藏，行记账拿不到容器。
/// 结果：广告确实藏了，但 F6 的准入闸（必须看到「类名像广告」的隐藏子视图）永远不成立。
/// 这里用「规则隐藏事件 + 当时整行已空」留下类级确定性信号，仍然只在行判空时使用。
static NSMutableSet<NSString *> *gTrustedAdCellClasses;
/// 1.9.13：记忆文件结构版本。黑名单是「针对某一版判据」的结论，换版本必须作废：
/// 旧版本（1.9.9~1.9.12）曾把 SNBPublicTimelineADBannerCell 这类广告位拉黑，
/// 升级后若继续沿用，广告空白就永远收不掉。
static const NSInteger kHealerMemorySchemaVersion = 4;
/// 1.9.10：被上述黑名单挡下的行数（诊断用）。
static NSUInteger gHealerAmbiguousSkips = 0;
/// 1.9.10：因误收被拉黑的类数（诊断用）。
static NSUInteger gHealerAmbiguousPardons = 0;

static inline BOOL FLEXingHealerClassIsAmbiguous(NSString *className) {
    if (className.length == 0 || gAmbiguousClasses == nil) return NO;
    return [gAmbiguousClasses containsObject:className];
}

/// 1.9.14：这个类是否被规则隐藏事件证明过是广告行。
static inline BOOL FLEXingHealerClassIsTrustedAdCell(NSString *className) {
    if (className.length == 0 || gTrustedAdCellClasses == nil) return NO;
    return [gTrustedAdCellClasses containsObject:className];
}

static inline NSNumber *FLEXingHealerRowKey(NSIndexPath *indexPath) {
    // section << 20 | item：列表场景下 item 不会到百万级，足够且零字符串开销。
    return @((NSUInteger)(indexPath.section) << 20 | (NSUInteger)(indexPath.item));
}

/// 只在主线程访问：身份指纹首次挡下误收时打一条日志，便于真机确认。
static BOOL gHealerIdentityRejectLogged = NO;
/// 1.9.8：身份指纹总共挡下多少次「高度对不上」的坍陷（诊断用，只增不减）。
static NSUInteger gHealerIdentityRejects = 0;
/// 上次表格空更新（beginUpdates/endUpdates）发起的时刻。1.9.8 起身份指纹不再依赖它
/// （改为永远生效），保留只是为了诊断与后续排查「重排窗口」相关现象。
static CFAbsoluteTime gHealerLastTableInvalidateAt = 0;

/// 尺寸钩子里的查询：这个 indexPath 是否已被扫描确认为空白行。
/// 注意：**绝不在持锁期间调用 UIKit**（numberOfSections / numberOfItemsInSection 会回调
/// App 的数据源，万一它触发别的列表布局，重入本锁就是死锁）。这里只做纯数组范围校验；
/// 完整的数据快照校验放在扫描线程里做（每 0.6s 一次），不等价但足够安全。
///
/// observedHeight ≥ 0 时额外做「身份指纹」校验：宿主 delegate 刚刚为这个 indexPath
/// 算出的原始行高，必须与登记空白记录时那一行自己的高度对得上。
/// indexPath 只是**位置**，beginUpdates/endUpdates 的重排窗口里会漂到相邻行上，
/// 只按它查表就会把正常内容行返回成 0.01（内容溢出叠加到下一行）。
/// 行高是这一行的固有属性，而且是钩子已经从宿主原始 IMP 拿到的值 —— 纯内存比对，
/// 不查 UIKit、不重入、不会把主线程栈打穿（1.8.13 类名复核致崩的教训）。
/// 传 -1 表示调用方拿不到可信的原始高度，退回旧口径。
static BOOL FLEXingHealerRowIsBlank(UIScrollView *collectionView, NSIndexPath *indexPath,
                                    CGFloat observedHeight) {
    if (!collectionView || !indexPath) return NO;
    NSInteger section = indexPath.section;
    NSInteger item = indexPath.item;
    [gStateLock lock];
    FLEXingHealerContainerState *state = [gContainerStates objectForKey:collectionView];
    FLEXingHealerBlankRow *row = nil;
    if (state && state.rows.count > 0 &&
        section >= 0 && section < state.sections &&
        section < (NSInteger)state.itemCounts.count) {
        NSInteger count = state.itemCounts[(NSUInteger)section].integerValue;
        if (item >= 0 && item < count) {
            row = state.rows[FLEXingHealerRowKey(indexPath)];
        }
    }
    // 三道闸：已确认、放行判据没把它保护起来、且近期还被扫描见过。
    BOOL blank = (row != nil &&
                  row.confirms >= kHealerConfirmTicks &&
                  !row.protectedRow &&
                  CFAbsoluteTimeGetCurrent() - row.lastSeen <= kHealerRowTTL);
    // 第四道闸（身份）：高度明显对不上 ⇒ 这个 indexPath 现在挂的不是当初那一行。
    // 已经收成 0.01 的行不参与比对（否则会被判成「换了行」而弹回）；
    // 记录没有有效高度（老记录 / 自动行高）时也不参与，保持向后兼容。
    //
    // 1.9.8：**取消时间窗，改成永远生效**。1.9.5 只在「自家重排后 0.5s」或
    // 「已出现类名不符」时比对，留下一个自锁漏洞：宿主先用 115pt 的高度渲染了一行
    // （自动行高缓存里的旧值），我们把这行记成「115pt 空白」，之后它按真实内容变成
    // 102pt —— 类名还是同一个类，suspectCount 永远 0，身份指纹永不启用，记录里的
    // 0.01 就一直压着这一行。肉眼就是「这一行只露一小条，下面还糊着别的内容」
    // （雪球 SNBRecommendMarketCell）。比对只需要记录表里的数字，尺寸回调里依旧
    // 零 UIKit 调用，所以没有理由再限窗口。
    BOOL identityRejected = NO;
    CGFloat expectedHeight = 0, actualHeight = 0;
    if (blank && observedHeight > 0.5 && row.height > 0.5) {
        CGFloat delta = observedHeight - row.height;
        if (delta < 0) delta = -delta;
        CGFloat tolerance = row.height * 0.05;
        if (tolerance < 2.0) tolerance = 2.0;
        if (delta > tolerance) {
            blank = NO;
            identityRejected = YES;
            expectedHeight = row.height;
            actualHeight = observedHeight;
            gHealerIdentityRejects++;
        }
    }
    [gStateLock unlock];
    if (identityRejected && !gHealerIdentityRejectLogged) {
        gHealerIdentityRejectLogged = YES;
        NSLog(@"[FlexPatch] 占位自愈：行高身份指纹拦下一次 indexPath 错位"
               "（登记 %.1fpt / 当前 %.1fpt），放行宿主原始高度",
              expectedHeight, actualHeight);
    }
    return blank;
}

#pragma mark - 方法签名校验

/// 只比对返回值前缀：结构体返回值（CGSize）与对象返回值（@）分别校验，
/// 类型编码不符的方法一律不 Hook —— 强转 IMP 必须是同一 ABI，否则直接崩。
static BOOL FLEXingHealerSignatureOK(Method method, const char *returnPrefix) {
    if (!method || !returnPrefix) return NO;
    const char *encoding = method_getTypeEncoding(method);
    if (!encoding) return NO;
    return strncmp(encoding, returnPrefix, strlen(returnPrefix)) == 0;
}

/// 只取类自身实现的方法（不含继承），用来区分「重写」与「继承」。
static Method FLEXingHealerOwnMethod(Class cls, SEL selector) {
    if (!cls) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) {
            found = methods[i];
            break;
        }
    }
    free(methods);
    return found;
}

/// 安装一个方法钩子。返回是否安装成功；origIMP 一定是「非本模块钩子」的实现。
static BOOL FLEXingHealerInstallHook(Class cls, SEL selector, IMP hook,
                                     const char *returnPrefix, BOOL *addedMethod,
                                     IMP *origIMP) {
    if (!cls || !selector || !hook) return NO;
    if (addedMethod) *addedMethod = NO;
    if (origIMP) *origIMP = NULL;

    Method own = FLEXingHealerOwnMethod(cls, selector);
    if (own) {
        if (!FLEXingHealerSignatureOK(own, returnPrefix)) return NO;
        IMP original = method_setImplementation(own, hook);
        if (!original) return NO;
        if (origIMP) *origIMP = original;
        return YES;
    }

    Method inherited = class_getInstanceMethod(cls, selector);
    if (!inherited || !FLEXingHealerSignatureOK(inherited, returnPrefix)) return NO;
    IMP superIMP = method_getImplementation(inherited);
    const char *typeEncoding = method_getTypeEncoding(inherited);
    if (!superIMP || !typeEncoding) return NO;
    if (!class_addMethod(cls, selector, hook, typeEncoding)) return NO;
    if (addedMethod) *addedMethod = YES;
    if (origIMP) *origIMP = superIMP;
    return YES;
}

static FLEXingHealerHookRecord *FLEXingHealerRecordForClass(Class cls) {
    if (!cls || !gHealerRecords || !gHealerRecordsLock) return nil;
    // 加锁读：钩子可能在任意线程被调用，而 stop / 安装会在主线程写这张表。
    [gHealerRecordsLock lock];
    FLEXingHealerHookRecord *found = nil;
    Class cursor = cls;
    NSInteger guard = 0;
    while (cursor && guard++ < 4) {   // 兼容 KVO / 运行时动态子类
        found = gHealerRecords[@((uintptr_t)cursor)];
        if (found) break;
        cursor = class_getSuperclass(cursor);
    }
    [gHealerRecordsLock unlock];
    return found;
}

#pragma mark - 通道 3：尺寸来源钩子

// 前置声明：这几个判定定义在「空白判定」段，尺寸钩子要先用到（C 函数没有隐式声明）。
static BOOL FLEXingHealerRowIsSinglePageMedia(UIView *container, CGFloat rowHeight);
static UIScrollView *FLEXingHealerOwningScrollView(UIView *view);
static BOOL FLEXingHealerViewInvisible(UIView *view);
/// 唯一准入闸门：任何「把某行收成 0.01」的出口都必须先过它。
/// 判据只在这个函数里增删，杜绝「新增一条通道忘了加保护」这类反复出现的事故。
static BOOL FLEXingHealerRowIsProtected(UIScrollView *container, CGFloat proposedHeight, id cell);

/// 尺寸来源（delegate / datasource）返回原尺寸，但若这行已被确认为空白行，则把高度收掉。
/// 不自己搬 frame：让 layout 用 0 高重新算一遍，后续行、contentSize 都由它自己处理。
static CGSize FLEXingHealerSizeForItem(id self, SEL _cmd,
                                       UICollectionView *collectionView,
                                       UICollectionViewLayout *layout,
                                       NSIndexPath *indexPath) {
    FLEXingHealerNoteExit(FLEXingHealerExitSizeForItem);
    FLEXingHealerSizeSourceRecord *record = nil;
    if (gSizeSourceRecords) {
        [gStateLock lock];
        Class cursor = [self class];
        NSInteger guard = 0;
        while (cursor && guard++ < 4) {
            record = gSizeSourceRecords[@((uintptr_t)cursor)];
            if (record) break;
            cursor = class_getSuperclass(cursor);
        }
        [gStateLock unlock];
    }

    CGSize size = CGSizeZero;
    if (record && record.original) {
        size = ((CGSize (*)(id, SEL, id, id, id))record.original)(self, _cmd, collectionView,
                                                                 layout, indexPath);
    } else {
        // 记录已空（卸载/热重载中）但方法还没换回去：退到父类实现，绝不凭空造尺寸。
        Class superclass = class_getSuperclass([self class]);
        Method inherited = superclass ? class_getInstanceMethod(superclass, _cmd) : NULL;
        if (!inherited) return CGSizeZero;
        size = ((CGSize (*)(id, SEL, id, id, id))method_getImplementation(inherited))(self, _cmd,
                                                                                     collectionView,
                                                                                     layout,
                                                                                     indexPath);
    }

    // 整屏单页（照片浏览器 / 全屏翻页）：内容还没加载完时和空白行无法区分，直接放行。
    if (FLEXingHealerRowIsProtected(collectionView, size.height, nil)) return size;
    // collection 侧的 sizeForItem 拿不到「这一行本该多高」的可信参照，
    // 传 -1 只走旧的 indexPath 三闸；身份指纹目前只用于表格侧通道 4。
    if (!FLEXingHealerRowIsBlank(collectionView, indexPath, -1)) return size;
    if (size.height <= 0.5) return size;   // 已经是零高度，不重复收
    return CGSizeMake(size.width, 0.01);   // 极小非零值，避免被当成「未计算」
}

/// 在尺寸来源的类上装钩子（幂等）。返回是否装到了东西。
static BOOL FLEXingHealerInstallSizeSourceForClass(Class cls) {
    if (!cls) return NO;
    NSNumber *key = @((uintptr_t)cls);
    [gStateLock lock];
    BOOL already = (gSizeSourceRecords[key] != nil);
    [gStateLock unlock];
    if (already) return YES;

    SEL selector = kFLEXingHealerSizeForItemSEL;
    Method own = FLEXingHealerOwnMethod(cls, selector);
    Method source = own ? own : class_getInstanceMethod(cls, selector);
    if (!source || !FLEXingHealerSignatureOK(source, "{CGSize")) return NO;
    // collectionView:layout:sizeForItemAtIndexPath: = self + _cmd + 3 个参数
    if (method_getNumberOfArguments(source) != 5) return NO;
    IMP original = method_getImplementation(source);
    const char *typeEncoding = method_getTypeEncoding(source);
    if (!original || !typeEncoding) return NO;
    BOOL addedMethod = (own == NULL);

    // 先登记、后换 IMP：钩子一旦生效就必须能查到原实现。反过来做会留出一个窗口，
    // 窗口里钩子会退到「父类实现」—— 与 App 自己重写的 sizeForItem 完全不同，
    // 布局拿到的是凭空来的尺寸。
    FLEXingHealerSizeSourceRecord *record = [FLEXingHealerSizeSourceRecord new];
    record.cls = cls;
    record.original = original;
    record.addedMethod = addedMethod;
    [gStateLock lock];
    if (gSizeSourceRecords[key]) { [gStateLock unlock]; return YES; }
    gSizeSourceRecords[key] = record;
    [gStateLock unlock];

    BOOL ok = own ? (method_setImplementation(own, (IMP)FLEXingHealerSizeForItem) != NULL)
                  : class_addMethod(cls, selector, (IMP)FLEXingHealerSizeForItem,
                                    typeEncoding);
    if (!ok) {
        [gStateLock lock];
        [gSizeSourceRecords removeObjectForKey:key];
        [gStateLock unlock];
        return NO;
    }
    return YES;
}

static void FLEXingHealerRevertSizeSourceHooks(void) {
    if (!gSizeSourceRecords) return;
    [gStateLock lock];
    NSDictionary<NSNumber *, FLEXingHealerSizeSourceRecord *> *snapshot = [gSizeSourceRecords copy];
    [gStateLock unlock];
    if (snapshot.count == 0) return;

    for (FLEXingHealerSizeSourceRecord *record in snapshot.allValues) {
        Class cls = record.cls;
        if (!cls || !record.original) continue;
        SEL selector = kFLEXingHealerSizeForItemSEL;
        if (record.addedMethod) {
            Class superclass = class_getSuperclass(cls);
            Method inherited = superclass ? class_getInstanceMethod(superclass, selector) : NULL;
            if (inherited) {
                class_replaceMethod(cls, selector, method_getImplementation(inherited),
                                    method_getTypeEncoding(inherited));
            }
        } else {
            Method own = FLEXingHealerOwnMethod(cls, selector);
            if (own) method_setImplementation(own, record.original);
        }
    }

    [gStateLock lock];
    [gSizeSourceRecords removeAllObjects];
    [gStateLock unlock];
}

#pragma mark - 通道 4：UITableView 行高来源钩子

/// 表格行高只认 delegate 的 tableView:heightForRowAtIndexPath:。
/// 通道 1/2（cell 的 systemLayoutSizeFittingSize:）在 delegate 返回具体高度时根本不参与
/// 布局：威锋论坛的 WeiFeng.NewsFeedAdCell 被规则 hidden=YES 后，行高仍由
/// WeiFeng.NewsListViewController 的 heightForRow 返回 241，于是「广告没了、241pt 空白还在」。
/// 这一条与 collection 的 sizeForItem 通道对称，专门补上表格侧的固定/计算行高。
///
/// 纯 TLS 重入闸：一旦本钩子被嵌套调用，内层只返回宿主原始高度，不再做任何
/// 判定/查表/UIKit 调用。防止有人在尺寸回调里误加 UIKit 查询把主线程递归打穿。
static __thread int gHealerHeightHookDepth = 0;

static CGFloat FLEXingHealerHeightForRow(id self, SEL _cmd,
                                         UITableView *tableView,
                                         NSIndexPath *indexPath) {
    FLEXingHealerNoteExit(FLEXingHealerExitHeightForRow);
    FLEXingHealerSizeSourceRecord *record = nil;
    if (gHeightSourceRecords) {
        [gStateLock lock];
        Class cursor = [self class];
        NSInteger guard = 0;
        while (cursor && guard++ < 4) {
            record = gHeightSourceRecords[@((uintptr_t)cursor)];
            if (record) break;
            cursor = class_getSuperclass(cursor);
        }
        [gStateLock unlock];
    }

    CGFloat height = 0;
    if (record && record.original) {
        height = ((CGFloat (*)(id, SEL, id, id))record.original)(
            self, _cmd, tableView, indexPath);
    } else {
        // 记录已空（卸载/热重载中）但方法还没换回去：退到父类实现，绝不凭空造高度。
        Class superclass = class_getSuperclass([self class]);
        Method inherited = superclass ? class_getInstanceMethod(superclass, _cmd) : NULL;
        if (!inherited) return tableView.rowHeight;
        height = ((CGFloat (*)(id, SEL, id, id))method_getImplementation(inherited))(
            self, _cmd, tableView, indexPath);
    }

    // 整屏单页 / 照片浏览器一律放行（不能只看「看起来是空白」就收掉）。
    // ─── 绝不能在 heightForRowAtIndexPath: 里查 cell ──────────────────────
    // cellForRowAtIndexPath: / visibleCells 会走 _visibleGlobalRowsInRect: →
    // UISectionRowData refresh → _dataSourceHeightForRowAtIndexPath:，又回到本钩子，
    // 主线程递归 56 次后碰到 STACK GUARD，EXC_BAD_ACCESS(KERN_PROTECTION_FAILURE)。
    // 类名复核因此已整体撤销：改用「宿主原始行高」做身份指纹（见 RowIsBlank），
    // 拿已经算好的 CGFloat 在纯内存里比对，既不查 UIKit 也不会重入；
    // 再配合「隐藏即收不再 forceCollapse」去掉即时空更新，从源头缩小错位窗口。
    if (gHealerHeightHookDepth > 0) return height;
    gHealerHeightHookDepth = 1;
    BOOL shouldCollapse = NO;
    @try {
        if (!FLEXingHealerRowIsProtected(tableView, height, nil) &&
            FLEXingHealerRowIsBlank(tableView, indexPath, height) &&
            height > 0.5) {
            shouldCollapse = YES;
        }
    } @finally {
        gHealerHeightHookDepth = 0;
    }
    return shouldCollapse ? 0.01 : height;
}

/// 行高方法返回 CGFloat：arm64 上编码是 'd'，兼容旧 ABI 的 'f'。
static BOOL FLEXingHealerHeightSignatureOK(Method method) {
    if (!method) return NO;
    const char *encoding = method_getTypeEncoding(method);
    if (!encoding || !*encoding) return NO;
    return encoding[0] == 'd' || encoding[0] == 'f';
}

static BOOL FLEXingHealerInstallHeightSourceForClass(Class cls) {
    if (!cls) return NO;
    NSNumber *key = @((uintptr_t)cls);
    [gStateLock lock];
    BOOL already = (gHeightSourceRecords[key] != nil);
    [gStateLock unlock];
    if (already) return YES;

    SEL selector = kFLEXingHealerHeightForRowSEL;
    Method own = FLEXingHealerOwnMethod(cls, selector);
    Method source = own ? own : class_getInstanceMethod(cls, selector);
    if (!source || !FLEXingHealerHeightSignatureOK(source)) return NO;
    // tableView:heightForRowAtIndexPath: = self + _cmd + 2 个参数
    if (method_getNumberOfArguments(source) != 4) return NO;
    IMP original = method_getImplementation(source);
    const char *typeEncoding = method_getTypeEncoding(source);
    if (!original || !typeEncoding) return NO;
    BOOL addedMethod = (own == NULL);

    // 与 sizeForItem 对称：先登记记录，再换 IMP，避免钩子生效后查不到原实现
    // 而退去调用父类高度（那会把所有行的高度改掉，不只是空白行）。
    FLEXingHealerSizeSourceRecord *record = [FLEXingHealerSizeSourceRecord new];
    record.cls = cls;
    record.original = original;
    record.addedMethod = addedMethod;
    [gStateLock lock];
    if (gHeightSourceRecords[key]) { [gStateLock unlock]; return YES; }
    gHeightSourceRecords[key] = record;
    [gStateLock unlock];

    BOOL ok = own ? (method_setImplementation(own, (IMP)FLEXingHealerHeightForRow) != NULL)
                  : class_addMethod(cls, selector, (IMP)FLEXingHealerHeightForRow,
                                    typeEncoding);
    if (!ok) {
        [gStateLock lock];
        [gHeightSourceRecords removeObjectForKey:key];
        [gStateLock unlock];
        return NO;
    }
    return YES;
}

static void FLEXingHealerRevertHeightSourceHooks(void) {
    if (!gHeightSourceRecords) return;
    [gStateLock lock];
    NSDictionary<NSNumber *, FLEXingHealerSizeSourceRecord *> *snapshot = [gHeightSourceRecords copy];
    [gStateLock unlock];
    if (snapshot.count == 0) return;

    for (FLEXingHealerSizeSourceRecord *record in snapshot.allValues) {
        Class cls = record.cls;
        if (!cls || !record.original) continue;
        SEL selector = kFLEXingHealerHeightForRowSEL;
        if (record.addedMethod) {
            Class superclass = class_getSuperclass(cls);
            Method inherited = superclass ? class_getInstanceMethod(superclass, selector) : NULL;
            if (inherited) {
                class_replaceMethod(cls, selector, method_getImplementation(inherited),
                                    method_getTypeEncoding(inherited));
            }
        } else {
            Method own = FLEXingHealerOwnMethod(cls, selector);
            if (own) method_setImplementation(own, record.original);
        }
    }

    [gStateLock lock];
    [gHeightSourceRecords removeAllObjects];
    [gStateLock unlock];
}

#pragma mark 1.9.7：空白记忆（跨启动，只记类名不记位置）

static NSString *const kHealerMemoryFileSuffix = @"flexing.healermemory.plist";
static const NSUInteger kHealerMemoryMaxClasses = 80;

/// 1.9.13：刷新控件 / 刷新条永远不是「广告表头容器」。
/// 1.9.11/1.9.12 的巡检曾把 SNBRefreshView 写进 flatHeaderClasses（跨启动记忆），
/// 升级后如果继续沿用，会一启动就压刷新条 + 扣它的 inset —— 首行被顶出可视区。
static inline BOOL FLEXingHealerClassNameLooksLikeRefresh(NSString *name) {
    if (name.length == 0) return NO;
    return [name rangeOfString:@"Refresh" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static NSString *FLEXingHealerMemoryPath(NSString *bundleID) {
    if (bundleID.length == 0) return nil;
    NSString *library = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                           NSUserDomainMask, YES).firstObject;
    if (library.length == 0) return nil;
    NSString *name = [NSString stringWithFormat:@"%@.%@", bundleID, kHealerMemoryFileSuffix];
    return [[library stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:name];
}

/// 启用规则集的指纹：规则一改（增删 / 换动作 / 换层），之前学到的
/// 「哪一类是空白」就不一定还成立，结论必须作废重新学。
/// 只用来比对「是不是同一套规则」，用 FNV-1a 就够了。
static NSString *FLEXingHealerRulesFingerprint(NSString *bundleID) {
    if (bundleID.length == 0) return @"none";
    NSArray<FLEXingRule *> *rules = [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (FLEXingRule *rule in rules) {
        if (!rule.enabled) continue;
        if (rule.className.length == 0) continue;
        [parts addObject:[NSString stringWithFormat:@"%@|%ld|%ld",
                          rule.className, (long)rule.action, (long)rule.layer]];
    }
    if (parts.count == 0) return @"none";
    [parts sortUsingSelector:@selector(compare:)];
    NSString *joined = [parts componentsJoinedByString:@","];
    uint64_t hash = 1469598103934665603ULL;
    const char *bytes = joined.UTF8String;
    if (bytes) {
        for (const char *p = bytes; *p; p++) {
            hash ^= (uint64_t)(unsigned char)*p;
            hash *= 1099511628211ULL;
        }
    }
    return [NSString stringWithFormat:@"%llu", (unsigned long long)hash];
}

static void FLEXingHealerMemoryLoad(NSString *bundleID) {
    static NSString *loadedBundle = nil;
    if (gPersistedMemoryLoaded && [loadedBundle isEqualToString:bundleID ?: @""]) return;
    gPersistedMemoryLoaded = YES;
    loadedBundle = [bundleID copy] ?: @"";
    gPersistedBlankClasses = [NSMutableSet set];   // 换 bundle 一律重新读，绝不串味
    NSString *path = FLEXingHealerMemoryPath(bundleID);
    NSDictionary *stored = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    if (![stored isKindOfClass:[NSDictionary class]]) return;

    // 1.9.13：记忆结构版本不符一律作废。旧版本（尤其反复崩溃的 1.9.9~1.9.12）
    // 可能把广告位写成「空白类」，继续沿用会让误收缩水永久化。
    NSInteger storedSchema = [stored[@"schemaVersion"] integerValue];
    if (storedSchema != kHealerMemorySchemaVersion) return;

    NSString *storedFingerprint = stored[@"rulesFingerprint"];
    NSString *currentFingerprint = FLEXingHealerRulesFingerprint(bundleID);
    if (![storedFingerprint isKindOfClass:[NSString class]] ||
        ![storedFingerprint isEqualToString:currentFingerprint ?: @"none"]) {
        // 规则变过：旧结论作废（文件留给下一次写入覆盖），一切重新学。
        return;
    }
    NSArray *classes = stored[@"blankClasses"];
    if (![classes isKindOfClass:[NSArray class]]) return;
    for (id item in classes) {
        if (![item isKindOfClass:[NSString class]]) continue;
        if ([(NSString *)item length] == 0) continue;
        if (gPersistedBlankClasses.count >= kHealerMemoryMaxClasses) break;
        [gPersistedBlankClasses addObject:item];
    }
}

/// 1.9.10：黑名单**不受规则指纹约束**。
/// 「这个类的行无法用可见性区分空白与正常」是宿主布局的性质，换规则不会让它变好；
/// 而黑名单只会让 F6**少收**，所以永远生效才是安全方向（宁可留一行空白，
/// 也绝不把正常推荐行收成一条缝）。
///
/// 1.9.13：但「永远」只应针对**产生这条结论的那一版判据**。旧版本曾把
/// SNBPublicTimelineADBannerCell 这类广告位拉黑（广告素材刷新被当成「内容回来了」），
/// 用户升级后空白就再也收不掉。所以黑名单按 schemaVersion 失效；
/// 表头几何结论（哪个类要压平 / 原始高度）与判据无关，跨版本保留。
static void FLEXingHealerMemoryLoadAmbiguous(NSString *bundleID) {
    if (gAmbiguousClasses) return;
    gAmbiguousClasses = [NSMutableSet set];
    gFlatHeaderClasses = [NSMutableSet set];
    gFlatHeaderHeights = [NSMutableDictionary dictionary];
    gTrustedAdCellClasses = [NSMutableSet set];
    NSString *path = FLEXingHealerMemoryPath(bundleID);
    NSDictionary *stored = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    if (![stored isKindOfClass:[NSDictionary class]]) return;

    NSInteger storedSchema = [stored[@"schemaVersion"] integerValue];
    BOOL schemaMatches = (storedSchema == kHealerMemorySchemaVersion);
    // 1.9.13：旧版本的记忆一律作废（包括表头类与黑名单）。1.9.11/1.9.12 曾把
    // SNBRefreshView 这类刷新条、误判的包裹层写成「要压平的表头类」，也曾把广告位
    // 拉黑；沿用会把错误带到新版本。作废后第一屏由巡检重新学一次（约 0.2s），
    // 从下一次启动起记忆才真正生效。
    if (!schemaMatches) return;

    NSArray *flatHeaders = stored[@"flatHeaderClasses"];
    if ([flatHeaders isKindOfClass:[NSArray class]]) {
        for (id item in flatHeaders) {
            if (![item isKindOfClass:[NSString class]]) continue;
            if ([(NSString *)item length] == 0) continue;
            if (FLEXingHealerClassNameLooksLikeRefresh((NSString *)item)) continue;  // 旧版误记
            if (gFlatHeaderClasses.count >= kHealerMemoryMaxClasses) break;
            [gFlatHeaderClasses addObject:item];
        }
    }
    NSDictionary *flatHeights = stored[@"flatHeaderHeights"];
    if ([flatHeights isKindOfClass:[NSDictionary class]]) {
        for (id key in flatHeights) {
            id value = flatHeights[key];
            if (![key isKindOfClass:[NSString class]]) continue;
            if (FLEXingHealerClassNameLooksLikeRefresh((NSString *)key)) continue;
            if (![value isKindOfClass:[NSNumber class]]) continue;
            gFlatHeaderHeights[key] = @([(NSNumber *)value doubleValue]);
        }
    }

    NSArray *trustedClasses = stored[@"trustedAdCellClasses"];
    if ([trustedClasses isKindOfClass:[NSArray class]]) {
        for (id item in trustedClasses) {
            if (![item isKindOfClass:[NSString class]]) continue;
            if ([(NSString *)item length] == 0) continue;
            if (gTrustedAdCellClasses.count >= kHealerMemoryMaxClasses) break;
            [gTrustedAdCellClasses addObject:item];
        }
    }

    NSArray *classes = stored[@"ambiguousClasses"];
    if (![classes isKindOfClass:[NSArray class]]) return;
    for (id item in classes) {
        if (![item isKindOfClass:[NSString class]]) continue;
        if ([(NSString *)item length] == 0) continue;
        if (FLEXingHealerClassNameLooksLikeRefresh((NSString *)item)) continue;
        if (gAmbiguousClasses.count >= kHealerMemoryMaxClasses) break;
        [gAmbiguousClasses addObject:item];
    }
}

/// 写盘只在后台队列做，且**只吃主线程拍好的快照**：
/// gPersistedBlankClasses 是 NSMutableSet（非线程安全），后台读它会在
/// 「主线程正在 add」时崩（__NSSetM 的并行遍历/写入竞态）。
static void FLEXingHealerMemoryWriteSnapshot(NSString *bundleID,
                                             NSArray<NSString *> *classes,
                                             NSArray<NSString *> *ambiguous,
                                             NSArray<NSString *> *flatHeaders,
                                             NSDictionary<NSString *, NSNumber *> *flatHeights,
                                             NSArray<NSString *> *trustedAdClasses,
                                             NSString *fingerprint) {
    if (bundleID.length == 0) return;
    NSString *path = FLEXingHealerMemoryPath(bundleID);
    if (path.length == 0) return;
    NSDictionary *payload = @{
        @"version": @4,
        @"schemaVersion": @(kHealerMemorySchemaVersion),
        @"bundle": bundleID,
        @"rulesFingerprint": fingerprint ?: @"none",
        @"blankClasses": classes ?: @[],
        @"ambiguousClasses": ambiguous ?: @[],
        @"flatHeaderClasses": flatHeaders ?: @[],
        @"flatHeaderHeights": flatHeights ?: @{},
        @"trustedAdCellClasses": trustedAdClasses ?: @[],
        @"updatedAt": @([[NSDate date] timeIntervalSince1970]),
    };
    if (![payload writeToFile:path atomically:YES]) {
        NSLog(@"[FlexPatch] 占位自愈：空白记忆写入失败（%@）", path);
    }
}

/// 1.9.12：类名集合的安全快照（排序 + 过滤 + 不抛异常）。
/// 1.9.11 的必崩闪退就是原先这里写成 `@selector(compare)` —— **无参选择器**，
/// NSString 只有 `-compare:`。NSArray 排序时给 __NSCFString 发 `-compare` 直接
/// unrecognized selector → NSInvalidArgumentException → SIGABRT，而且发生在
/// `_collapseHeaderHost:` 里（表头正要压平那一刻），所以表头压实、记忆、诊断
/// 全都没机会跑完，冷启动 3.7 秒必崩。
/// 现在统一走 comparator，并且：① 过滤掉任何非 NSString 元素（落盘文件是外部输入，
/// 可能被写坏）；② @try 兜住集合在别的线程被改动的竞态。**纯数据处理绝不升级为
/// 未捕获异常** —— 宁可这一轮不写盘，也绝不拖整个 App 一起 abort。
static NSArray<NSString *> *FLEXingHealerSortedNames(NSSet *set) {
    if (!set) return @[];
    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:set.count];
    @try {
        for (id item in set) {
            if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] > 0) {
                [names addObject:(NSString *)item];
            }
        }
    } @catch (__unused NSException *e) {
        return @[];
    }
    [names sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [a compare:b];
    }];
    return names;
}

/// 主线程拍快照（两个集合都不是线程安全的，后台绝不直接读）。
static void FLEXingHealerMemoryPersist(NSString *bundleID) {
    if (bundleID.length == 0) return;
    NSArray<NSString *> *classes = FLEXingHealerSortedNames(gPersistedBlankClasses);
    if (classes.count > kHealerMemoryMaxClasses) {
        classes = [classes subarrayWithRange:NSMakeRange(0, kHealerMemoryMaxClasses)];
    }
    NSArray<NSString *> *ambiguous = FLEXingHealerSortedNames(gAmbiguousClasses);
    if (ambiguous.count > kHealerMemoryMaxClasses) {
        ambiguous = [ambiguous subarrayWithRange:NSMakeRange(0, kHealerMemoryMaxClasses)];
    }
    NSArray<NSString *> *flatHeaders = FLEXingHealerSortedNames(gFlatHeaderClasses);
    if (flatHeaders.count > kHealerMemoryMaxClasses) {
        flatHeaders = [flatHeaders subarrayWithRange:NSMakeRange(0, kHealerMemoryMaxClasses)];
    }
    NSDictionary<NSString *, NSNumber *> *flatHeights =
        gFlatHeaderHeights ? [gFlatHeaderHeights copy] : @{};
    NSArray<NSString *> *trustedAdClasses = FLEXingHealerSortedNames(gTrustedAdCellClasses);
    if (trustedAdClasses.count > kHealerMemoryMaxClasses) {
        trustedAdClasses = [trustedAdClasses subarrayWithRange:NSMakeRange(0, kHealerMemoryMaxClasses)];
    }
    NSString *fingerprint = [FLEXingHealerRulesFingerprint(bundleID) copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        FLEXingHealerMemoryWriteSnapshot(bundleID, classes, ambiguous, flatHeaders,
                                         flatHeights, trustedAdClasses, fingerprint);
    });
}

/// 记一个类名。调用点在「确认满阈值」那一刻，每个类只会进来一次。
/// 快照与指纹都在调用线程（主线程）算好，后台只负责落盘。
static void FLEXingHealerMemoryNoteBlankClass(NSString *bundleID, NSString *className) {
    if (bundleID.length == 0 || className.length == 0) return;
    if (!gPersistedBlankClasses) gPersistedBlankClasses = [NSMutableSet set];
    if ([gPersistedBlankClasses containsObject:className]) return;
    if (gPersistedBlankClasses.count >= kHealerMemoryMaxClasses) return;
    [gPersistedBlankClasses addObject:className];
    FLEXingHealerMemoryPersist(bundleID);
}

/// 1.9.10：把一个类拉进黑名单并落盘。返回是否是**新**拉黑（调用方据此决定是否清记录）。
static BOOL FLEXingHealerMemoryNoteAmbiguousClass(NSString *bundleID, NSString *className) {
    if (className.length == 0) return NO;
    if (!gAmbiguousClasses) gAmbiguousClasses = [NSMutableSet set];
    if ([gAmbiguousClasses containsObject:className]) return NO;
    [gAmbiguousClasses addObject:className];
    gHealerAmbiguousPardons++;
    if (bundleID.length > 0) FLEXingHealerMemoryPersist(bundleID);
    return YES;
}

static void FLEXingHealerMemoryReset(void) {
    gPersistedMemoryLoaded = NO;
    gPersistedBlankClasses = [NSMutableSet set];
    gAmbiguousClasses = [NSMutableSet set];
    gFlatHeaderClasses = [NSMutableSet set];
    gFlatHeaderHeights = [NSMutableDictionary dictionary];
    gTrustedAdCellClasses = [NSMutableSet set];
}

#pragma mark 1.9.11：表头「入口压实」——对象级 frame 约束

/// 被压平过的表头容器对象（弱引用）。只在主线程访问：
/// setFrame: 只会由 UIKit 在主线程调用，安装/卸载也在主线程。
/// 装了钩子的类绝不能按类名一刀切压平（同类实例可能正在别处正常显示），
/// 必须精确到对象。
static NSHashTable<UIView *> *gFlatHeaderHosts;
/// 类 → 该类的 setFrame: 原实现（卸载时还原）。
static NSMutableDictionary<NSNumber *, FLEXingHealerSizeSourceRecord *> *gHeaderFrameRecords;
static NSUInteger gHealerFrameGuardHits = 0;
/// 1.9.15：兜底原实现（第一个装 frame 约束的类的 setFrame: 原 IMP）。
/// setFrame: 钩子可能被装在 UIView 这种「全 App 共用」的基类上，而调用方的类
/// 可能比它深很多；查表失败时绝不能把这次 setFrame: 吞掉（见下面 FLEXingHealerGuardedSetFrame）。
static IMP gHealerFrameFallbackOriginal = NULL;

static inline BOOL FLEXingHealerHostShouldStayFlat(UIView *host) {
    return host != nil && gFlatHeaderHosts != nil &&
           [gFlatHeaderHosts containsObject:host];
}

/// 1.9.13：这个类是不是「上次已经确认要压平」的表头容器。
/// 只在宿主重新创建、写回自身高度时用来抢先认出它；真正压平还要求对象当前不可见
/// （见 setFrame: 钩子），所以不会把同类里正在正常显示的实例一起压掉。
static inline BOOL FLEXingHealerRememberedFlatHeaderClass(NSString *className) {
    return className.length > 0 && gFlatHeaderClasses != nil &&
           [gFlatHeaderClasses containsObject:className];
}

@interface FLEXingPlaceholderHealer (FlatHeaderAdoption)
/// setFrame: 钩子认出「重建的表头宿主」后回主队列登记（帧约束 → headerHosts/inset 修剪）。
- (void)adoptFlatHeaderHost:(UIView *)host;
@end

/// 查这个对象所属类（含 KVO 动态子类）的 setFrame: 原实现。
///
/// 1.9.15：必须走完**整条**继承链，并且查不到时退回兜底 IMP —— 绝不返回空。
/// 以前只查 4 层、查不到就让钩子直接 return：UIView 层级 ≥4 的类
/// （UITextEffectsWindow / UIRemoteKeyboardWindow / MJRefresh 组件…）每次
/// setFrame: 都被静默吞掉，frame 永远写不进去。威锋回帖时键盘整块错位就是
/// 键盘窗口的 frame 没落地（窗口 center 停在 0,0，键盘画到屏幕左上角外）。
static IMP FLEXingHealerFrameOriginal(id obj) {
    if (!obj) return gHealerFrameFallbackOriginal;
    if (gHeaderFrameRecords.count > 0) {
        Class cursor = object_getClass(obj);
        while (cursor) {
            FLEXingHealerSizeSourceRecord *record =
                gHeaderFrameRecords[@((uintptr_t)cursor)];
            if (record && record.original) return record.original;
            cursor = class_getSuperclass(cursor);
        }
    }
    // 记录已被卸载路径拿走（热重载竞态）或类不在记录里：宁可调兜底实现，
    // 也不能让这次 setFrame: 消失 —— 布局错位比一次多余的调用严重得多。
    return gHealerFrameFallbackOriginal;
}

/// 宿主每次写回 banner 高度时立刻归零 —— 而不是等 0.6s 后的巡检再压。
/// 这是「从别的窗口切过来又会出现全部空白后再收回」的根治点：
/// 表从**来没有**为这段表头分配过空间，就不存在「空白出现再收回」的窗口。
///
/// 1.9.13：如果这个类在跨启动记忆里（上次已经确认是广告表头容器），
/// 新建的宿主第一次布局时也抢先压平 —— 用户要的「重启 App 也不出现空白」。
/// 仍然只压「当前不可见」的实例，避免把同类里正在正常显示的 banner 压掉。
///
/// 1.9.16：setFrame: 重入闸。钩到「自身不实现 setFrame:、从父类继承」的类时，
/// FLEXingHealerInstallHook 会用 class_addMethod 把 setFrame: 新加到该类，original
/// 拿到的是父类（UIScrollView / UIView …）的 IMP；父类 setFrame: 布局时会再向 self
/// 发送 setFrame:（objc_msgSend），又派发到本钩子 → 无限递归 → 主线程撞 STACK GUARD
/// （EXC_BAD_ACCESS KERN_PROTECTION_FAILURE），威锋 com.feng.New.WPForumClient 即此崩溃。
///
/// 1.9.17：闸必须按对象，不能按线程。之前用的是线程级深度计数：外层对象的 original
/// 一旦触发 layoutSubviews，布局过程中给**其它子视图**发的 setFrame 也会进本钩子，
/// 被整批短路 —— 这些子视图的 frame 永远不落地，高度停在 0，表现就是「弹窗背景
/// 变透明 / 布局塌掉」。只有 `original` 内部再次向**同一个 self** 发 setFrame 才是
/// 真正的递归；不同对象的嵌套调用必须照常执行。
static __thread __unsafe_unretained id gHealerFrameHookOwner = nil;

static void FLEXingHealerGuardedSetFrame(id self, SEL _cmd, CGRect frame) {
    // 1.9.15：这里拿到的 original 一定非空（FLEXingHealerFrameOriginal 有兜底），
    // 原实现必须在最后无条件调用 —— 只做「要不要压平」的判断，不接管是否落地。
    IMP original = FLEXingHealerFrameOriginal(self);
    if (!original) return;

    // 同一个对象的重发 = 递归（父类实现向 self 重发 setFrame:）：短路。
    // 外层 original 已经把 frame 落地，内层这次重发是冗余调用。
    if (gHealerFrameHookOwner == self) return;

    id previousOwner = gHealerFrameHookOwner;
    gHealerFrameHookOwner = self;
    @try {
        UIView *view = (UIView *)self;
        if (FLEXingHealerHostShouldStayFlat(view)) {
            if (frame.size.height > 0.5) {
                frame.size.height = 0;
                gHealerFrameGuardHits++;
            }
        } else if ([NSThread isMainThread] &&
                   frame.size.height > kHealerMinFloatingHostHeight &&
                   FLEXingHealerRememberedFlatHeaderClass(NSStringFromClass([view class])) &&
                   view.hidden &&
                   [view.superview isKindOfClass:[UITableView class]] &&
                   frame.size.width >= CGRectGetWidth(UIScreen.mainScreen.bounds) * 0.5) {
            if (!gFlatHeaderHosts) gFlatHeaderHosts = [NSHashTable weakObjectsHashTable];
            [gFlatHeaderHosts addObject:view];
            frame.size.height = 0;
            gHealerFrameGuardHits++;
            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    [[FLEXingPlaceholderHealer sharedHealer] adoptFlatHeaderHost:view];
                } @catch (__unused NSException *exception) {
                    // 纯登记链路，异常只放弃本次收尾，绝不拖 App 一起 abort。
                }
            });
        }
        ((void (*)(id, SEL, CGRect))original)(self, _cmd, frame);
    } @finally {
        gHealerFrameHookOwner = previousOwner;
    }
}

/// 1.9.16：系统容器类沿继承链命中即返回 YES。
/// UIScrollView / UICollectionView / UITableView 等的 setFrame: 布局时会向 self 重发
/// setFrame:（objc_msgSend），钩到它们或其子类会立刻无限递归撞栈（威锋崩溃根因）。
/// 这些类的压平改由巡检定时器从外部置 frame 完成，不靠 setFrame: 钩子即时归零。
static BOOL FLEXingHealerClassIsSystemContainer(Class cls) {
    static NSSet<NSString *> *systemClasses = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        systemClasses = [NSSet setWithArray:@[
            @"UIScrollView", @"UICollectionView", @"UITableView", @"UITextView",
            @"UIWebView", @"WKWebView", @"UIWindow", @"UINavigationBar",
            @"UITabBar", @"UIToolbar", @"UISearchBar", @"UIPickerView",
            @"UIDatePicker", @"UIRefreshControl",
        ]];
    });
    Class cursor = cls;
    while (cursor) {
        NSString *name = NSStringFromClass(cursor);
        if (name.length > 0 && [systemClasses containsObject:name]) return YES;
        cursor = class_getSuperclass(cursor);
    }
    return NO;
}

/// 给「已经确定要压平」的那个具体类装一次 setFrame: 钩子。
/// 只对确定的具体类装钩，绝不遍历全类表（见 §8 的后台全类表铁律）。
static BOOL FLEXingHealerInstallFrameGuard(Class cls) {
    if (!cls || !gHeaderFrameRecords) return NO;
    if (FLEXingHealerClassIsSystemContainer(cls)) return NO;   // 1.9.16：系统容器装钩必递归崩
    NSNumber *key = @((uintptr_t)cls);
    if (gHeaderFrameRecords[key]) return YES;
    BOOL added = NO;
    IMP original = NULL;
    if (!FLEXingHealerInstallHook(cls, @selector(setFrame:),
                                  (IMP)FLEXingHealerGuardedSetFrame,
                                  "v", &added, &original) || !original) {
        return NO;
    }
    FLEXingHealerSizeSourceRecord *record = [FLEXingHealerSizeSourceRecord new];
    record.cls = cls;
    record.original = original;
    record.addedMethod = added;
    gHeaderFrameRecords[key] = record;
    // 1.9.15：兜底原实现只在「被钩的是 UIView」时才记。
    // 这时任何子类（UITextEffectsWindow、MJRefresh 组件…）查表失败都退回 UIView 的
    // 实现 —— 与它继承到的实现完全一致；换成自定义表头类当兜底会把别人的 IMP
    // 用到不相关的对象上，所以宁可不设。
    if (cls == [UIView class] && !gHealerFrameFallbackOriginal) {
        gHealerFrameFallbackOriginal = original;
    }
    return YES;
}

static void FLEXingHealerRevertFrameGuards(void) {
    if (!gHeaderFrameRecords) return;
    for (FLEXingHealerSizeSourceRecord *record in gHeaderFrameRecords.allValues) {
        Method own = FLEXingHealerOwnMethod(record.cls, @selector(setFrame:));
        if (own) method_setImplementation(own, record.original);
    }
    [gHeaderFrameRecords removeAllObjects];
    // 不动 gFlatHeaderHosts：它是弱引用表，宿主销毁后自动出表；
    // stop 可能在后台队列执行，主线程上的 setFrame: 钩子还在读它，清空会构成竞态。
    // IMP 已经还原，钩子不会再被调用，留着这份白名单没有副作用。
}

/// 1.9.11：记住「这个类的表头容器要压平」，并立刻给它的类装 frame 约束。
/// 放在 frame 约束那一段之后：它依赖 gFlatHeaderHosts / gHeaderFrameRecords /
/// FLEXingHealerInstallFrameGuard，C 函数不能隐式前向声明。
/// 1.9.13：同时记住原始高度，供重启后重建的宿主还原与 inset 判定。
static void FLEXingHealerMemoryNoteFlatHeaderClass(NSString *bundleID, Class cls,
                                                   NSString *className, CGFloat height) {
    if (!gFlatHeaderClasses) gFlatHeaderClasses = [NSMutableSet set];
    if (!gFlatHeaderHeights) gFlatHeaderHeights = [NSMutableDictionary dictionary];
    if (!gFlatHeaderHosts) gFlatHeaderHosts = [NSHashTable weakObjectsHashTable];
    if (!gHeaderFrameRecords) gHeaderFrameRecords = [NSMutableDictionary dictionary];
    if (FLEXingHealerClassNameLooksLikeRefresh(className)) return;   // 刷新条永不记忆
    if (cls) FLEXingHealerInstallFrameGuard(cls);
    BOOL changed = NO;
    if (className.length > 0 && height > kHealerMinFloatingHostHeight) {
        NSNumber *old = gFlatHeaderHeights[className];
        // 8pt 容差：布局动画期间高度会抖，不能每一帧都去算规则指纹 + 写盘。
        if (!old || fabs(old.doubleValue - height) > 8.0) {
            gFlatHeaderHeights[className] = @(height);
            changed = YES;
        }
    }
    if (className.length > 0 && ![gFlatHeaderClasses containsObject:className] &&
        gFlatHeaderClasses.count < kHealerMemoryMaxClasses) {
        [gFlatHeaderClasses addObject:className];
        changed = YES;
    }
    if (changed && bundleID.length > 0) FLEXingHealerMemoryPersist(bundleID);
}

/// 1.9.14：记住「规则亲手藏空过」的 cell 类（跨启动）。
/// 只做「准入证」，不改变坍陷判据：扫描时仍然要整行不可见、不是加载中、不是推荐位，
/// 才会真正收行。这样既补上广告词表识别不到的类（Edtorial / Discovery…），
/// 又不会把仍有内容的正常行收掉。
static void FLEXingHealerMemoryNoteTrustedAdCellClass(NSString *bundleID, NSString *className) {
    if (className.length == 0) return;
    if (!gTrustedAdCellClasses) gTrustedAdCellClasses = [NSMutableSet set];
    if ([gTrustedAdCellClasses containsObject:className]) return;
    if (gTrustedAdCellClasses.count >= kHealerMemoryMaxClasses) return;
    [gTrustedAdCellClasses addObject:className];
    NSLog(@"[FlexPatch] 占位自愈：%@ 被规则亲自藏空过，后续空白行按广告位处理"
           "（不再依赖广告词表识别子视图类名）", className);
    if (bundleID.length > 0) FLEXingHealerMemoryPersist(bundleID);
}

#pragma mark - 空白判定

/// 该视图自身是否不可见（不涉及子树）。
static BOOL FLEXingHealerViewInvisible(UIView *view) {
    if (!view) return YES;
    if (view.hidden) return YES;
    if (view.alpha <= 0.01) return YES;
    return NO;
}

/// 只有布局意义、不承载内容的「薄分隔线」。
/// 信息流广告被规则清空后，cell 里经常只剩一条 8pt 通栏 UIView 分隔线（雪球
/// SNBPublicTimelineADBannerCell 的 tag 20150814）。它既不是 hidden、尺寸也不是 0，
/// 旧判空会把它当成「这一行还有内容」，于是广告行永远收不掉，列表自愈也接管不了行高。
/// 只认最保守的形态：恰好是 UIView 本身、无子视图、无手势、通栏宽度、高度 ≤10pt。
/// 有子视图 / 手势 / 图片 / 文字的一律不算；正常内容行仍会因其它可见叶子被判为「有内容」。
static BOOL FLEXingHealerViewIsInertSeparator(UIView *view) {
    if (!view) return NO;
    // 先做便宜的尺寸 / 结构判断，最后才比类，避免滚动期每个叶子都做字符串转换。
    if (view.subviews.count > 0) return NO;
    if (view.gestureRecognizers.count > 0) return NO;
    CGSize size = view.bounds.size;
    if (size.height <= 0.5 || size.height > 10.0) return NO;
    if (size.width < 20.0) return NO;   // 通栏线才认；小方块可能是图标/角标占位
    // 只认 UIView 本体：App 自定义分隔线类可能带业务语义，不在这里替它做决定。
    if ([view class] != [UIView class]) return NO;
    return YES;
}

#pragma mark 1.9.6：表头专用判空（深度 8 + 容忍空壳容器 / 刷新条）

/// 1.9.10：**推荐位不是广告位**（名字闸）。
///
/// 雪球 SNBRecommendMarketCell / SNBRecommendCardsCell 这类「推荐卡片」在 F6 眼里
/// 与「广告被藏后的空壳」长得一模一样（首帧轮播还没装载、高度却已按内容算好），
/// 于是反复被收成 0.01：肉眼就是「这条推荐只露一条缝 / 整屏只剩一部分推荐」，
/// 而它根本不是广告 —— 它是用户要看的核心内容。
///
/// 只在**行通道**生效：表头通道里的 SNBPortfolioRecommendBannerView 是 Banner（View），
/// 名字不含 Cell，仍按 1.9.6 的宽口径正常回收，不受这条影响。
static BOOL FLEXingHealerClassNameIsRecommendCell(NSString *name) {
    if (name.length == 0) return NO;
    if ([name rangeOfString:@"Recommend" options:NSCaseInsensitiveSearch].location == NSNotFound) {
        return NO;
    }
    // 只认真正的 cell 类名；View / ViewController / Banner 一律不在此列。
    if ([name rangeOfString:@"Cell" options:NSCaseInsensitiveSearch].location == NSNotFound) {
        return NO;
    }
    return YES;
}

/// 名字里带 Banner 的视图：表头里「本来要显示广告/推荐」的那类。
static BOOL FLEXingHealerNameLooksLikeBanner(NSString *name) {
    if (name.length == 0) return NO;
    return [name rangeOfString:@"Banner" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

/// 下拉刷新条：无子视图、≤44pt、类名含 Refresh。
/// 雪球的 SNBRefreshView 就压在表头底部，高度约 30pt —— 表头被压平后
/// 它仍按老布局露在顶上，是「先留 30px、刷新后才全消」里那 30px 的来源之一。
static BOOL FLEXingHealerViewIsRefreshStrip(UIView *view) {
    if (!view) return NO;
    if (view.subviews.count > 0) return NO;
    CGFloat height = view.bounds.size.height;
    if (height <= 0.5 || height > 44.0) return NO;
    NSString *name = NSStringFromClass(view.class);
    if (name.length == 0) return NO;
    return [name rangeOfString:@"Refresh" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

/// 1.9.13：**刷新控件 / 刷新条不是广告表头**。
/// 雪球的 SNBRefreshView（55pt，带 Lottie + 文字，挂在表顶 y=-inset.top）以前会被
/// 表头巡检当成「不可见的非槽位 banner 宿主」：压掉它 + 扣掉 55pt 的
/// contentInset.top，整张表的内容会顶位（首行被切掉一截）；下一次 App 显示刷新条
/// 又把 inset 写回来 —— 用户同时看到「留 30~55pt 空白、刷新后才恢复」和
/// 「推荐卡只显示 2/3」。这里直接按类名一票否决，且不参与 inset 修剪。
static BOOL FLEXingHealerViewIsRefreshHost(UIView *view) {
    if (!view) return NO;
    if ([view isKindOfClass:[UIRefreshControl class]]) return YES;
    NSString *name = NSStringFromClass(view.class);
    if (name.length == 0) return NO;
    return [name rangeOfString:@"Refresh" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

/// 视图自身有没有「看得见的东西」（不含子视图）。
/// 只认显式信号：手势 / 不透明背景 / layer 内容 / 文字 / 图片 / 控件。
/// 自绘（drawRect / 渐变层）也算 —— 拿不准就返回 YES（宁可留白，绝不误收）。
static BOOL FLEXingHealerViewDrawsSomething(UIView *view) {
    if (!view) return NO;
    if (view.gestureRecognizers.count > 0) return YES;
    UIColor *background = view.backgroundColor;
    if (background && CGColorGetAlpha(background.CGColor) > 0.01) return YES;
    if (view.layer.contents) return YES;
    NSArray<CALayer *> *sublayers = view.layer.sublayers;
    for (CALayer *layer in sublayers) {
        if (layer.contents) return YES;
        NSString *layerName = NSStringFromClass(layer.class);
        if ([layerName rangeOfString:@"Gradient" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [layerName rangeOfString:@"Shape" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    if ([view isKindOfClass:[UILabel class]] && [(UILabel *)view text].length > 0) return YES;
    if ([view isKindOfClass:[UIImageView class]] && [(UIImageView *)view image]) return YES;
    if ([view isKindOfClass:[UITextView class]] && [(UITextView *)view text].length > 0) return YES;
    if ([view isKindOfClass:[UITextField class]]) return YES;
    if ([view isKindOfClass:[UIControl class]]) return YES;
    return NO;
}

/// 表头子树里有没有「被藏掉的 banner」。这是宽口径的唯一前提：
/// 只有表头本来装着 banner、而 banner 已经被藏了，才允许把剩下的空壳当空白收掉。
static BOOL FLEXingHealerHeaderHasHiddenBanner(UIView *view, NSInteger depth, NSInteger *visited) {
    if (!view) return NO;
    if (depth > kHealerHeaderSubtreeDepth || *visited >= kHealerHeaderSubtreeBudget) return NO;
    (*visited)++;
    if (depth > 0 && FLEXingHealerViewInvisible(view) &&
        FLEXingHealerNameLooksLikeBanner(NSStringFromClass(view.class))) return YES;
    for (UIView *sub in view.subviews) {
        if (FLEXingHealerHeaderHasHiddenBanner(sub, depth + 1, visited)) return YES;
    }
    return NO;
}

/// 表头子树是否「已经没有内容」。比行口径宽的两处：
///   ① 深度 8 / 预算 160（banner 组件嵌套深，行口径的 3 层根本走不到）；
///   ② 叶子只要「不画东西」就算空 —— iCarousel 的空页壳、刷新条、分隔线都在此列。
static BOOL FLEXingHealerHeaderSubtreeEmpty(UIView *view, NSInteger depth, NSInteger *visited) {
    if (!view) return YES;
    if (depth > kHealerHeaderSubtreeDepth || *visited >= kHealerHeaderSubtreeBudget) return NO;
    (*visited)++;
    if (depth > 0 && FLEXingHealerViewInvisible(view)) return YES;

    NSArray<UIView *> *subviews = view.subviews;
    BOOL anyVisibleChild = NO;
    for (UIView *sub in subviews) {
        if (FLEXingHealerViewInvisible(sub)) continue;
        anyVisibleChild = YES;
        break;
    }
    if (!anyVisibleChild) {
        if (FLEXingHealerViewIsInertSeparator(view)) return YES;
        if (FLEXingHealerViewIsRefreshStrip(view)) return YES;
        return !FLEXingHealerViewDrawsSomething(view);
    }
    for (UIView *sub in subviews) {
        if (!FLEXingHealerHeaderSubtreeEmpty(sub, depth + 1, visited)) return NO;
    }
    return YES;
}

/// 「整行几乎占满屏幕」：照片浏览器 / 全屏翻页 / 全屏大图帖子。
/// 这类行刚出现时往往还没拿到图片（内部 scrollView 尺寸为 0、imageView 还是空的），
/// 在 F6 眼里与「空白占位」长得一模一样；一旦收成 0.01 高，图片加载完也没有机会
/// 再长回来 —— 用户看到的就是「全屏显示一秒后自己消失」。
/// 它们不是信息流里的占位行，不归本模块管（宁可留白，也绝不收掉可能要显示的内容）。
static BOOL FLEXingHealerRowSpansScreen(UIView *container, CGFloat rowHeight) {
    if (rowHeight <= 0) return NO;
    CGFloat screenHeight = 0;
    UIWindow *window = container.window;
    if (window) screenHeight = CGRectGetHeight(window.bounds);
    if (screenHeight <= 0) screenHeight = CGRectGetHeight(UIScreen.mainScreen.bounds);
    if (screenHeight <= 0) return NO;
    return rowHeight >= screenHeight * 0.8;
}

/// 列表本身就是「满屏横向翻页器」（照片浏览器）：一行一屏，横向翻页。
/// 不能只看这一行当前多高 —— 转场动画开始时 cell 还是从很小的高度长出来的，
/// 那几帧恰好会被判成「整行空白」，几轮确认下来正好卡在动画结束的那一秒。
/// 所以再按列表自身的形态兜一层：满屏 + 横向翻页 + 只有一屏内容。
static BOOL FLEXingHealerContainerIsFullScreenPager(UIView *container) {
    if (![container isKindOfClass:[UICollectionView class]]) return NO;
    UICollectionView *collectionView = (UICollectionView *)container;
    CGFloat screenHeight = 0;
    UIWindow *window = collectionView.window;
    if (window) screenHeight = CGRectGetHeight(window.bounds);
    if (screenHeight <= 0) screenHeight = CGRectGetHeight(UIScreen.mainScreen.bounds);
    if (screenHeight <= 0) return NO;

    CGSize bounds = collectionView.bounds.size;
    if (bounds.height < screenHeight * 0.8) return NO;   // 列表本身没占满屏
    if (!collectionView.pagingEnabled) return NO;       // 不是翻页器

    UICollectionViewLayout *layout = collectionView.collectionViewLayout;
    if ([layout isKindOfClass:[UICollectionViewFlowLayout class]] &&
        ((UICollectionViewFlowLayout *)layout).scrollDirection ==
            UICollectionViewScrollDirectionHorizontal) {
        return YES;
    }
    // 兜底：横向内容比一屏宽、纵向只有一屏高 → 横向翻页器。
    CGSize content = collectionView.contentSize;
    return content.width > bounds.width * 1.2 && content.height <= bounds.height * 1.2;
}

/// F6 的统一放行判据：整屏单页 / 满屏翻页器都不归它管。
static BOOL FLEXingHealerRowIsSinglePageMedia(UIView *container, CGFloat rowHeight) {
    if (container && FLEXingHealerContainerIsFullScreenPager(container)) return YES;
    return FLEXingHealerRowSpansScreen(container, rowHeight);
}

/// 从 cell / 视图往上找它所属的列表容器（table / collection）。
static UIScrollView *FLEXingHealerOwningScrollView(UIView *view) {
    UIView *cursor = view;
    NSInteger guard = 0;
    while (cursor && guard++ < 8) {
        if ([cursor isKindOfClass:[UIScrollView class]]) return (UIScrollView *)cursor;
        cursor = cursor.superview;
    }
    return nil;
}

/// 祖先链上有没有 hidden / 全透明的视图。
///   includeSelf = YES：连自身一起看（用于「这个列表本身是不是在屏上」）；
///   includeSelf = NO ：只看祖先（用于 cell —— cell 自身被规则 hidden 也是合法信号，
///                     它占的位一样要收；但藏在隐藏子树里的 cell 不能算）。
static BOOL FLEXingHealerChainVisible(UIView *view, BOOL includeSelf) {
    if (!view || view.window == nil) return NO;
    UIView *cursor = includeSelf ? view : view.superview;
    NSInteger guard = 0;
    while (cursor && guard++ < 24) {
        if (cursor.hidden || cursor.alpha <= 0.01) return NO;
        cursor = cursor.superview;
    }
    return YES;
}

/// contentView 子树是否「整体不可见」：所有叶子要么 hidden / 全透明，
/// 要么尺寸为 0；无子视图也算空。超预算一律返回 NO（不敢断言就不动）。
///
/// ignoreZeroSize = YES 用于「这一行已经被我们收成 0.01」的场景：此时子视图
/// 尺寸归零是坍陷的**结果**，不是「没内容」的证据。若继续拿它判空，就会自锁 ——
/// 图片/文字加载回来后子视图仍被 Auto Layout 压成 0 高，记录永远等不到撤销，
/// 行再也长不回来（1.7.20 照片浏览器事故的根因之一）。
static BOOL FLEXingHealerSubtreeAllInvisible(UIView *view, NSInteger depth,
                                             NSInteger *visited, BOOL ignoreZeroSize) {
    if (!view) return YES;
    if (depth > kHealerSubtreeDepth || *visited >= kHealerSubtreeBudget) return NO;
    (*visited)++;

    if (depth > 0 && FLEXingHealerViewInvisible(view)) return YES;

    NSArray<UIView *> *subviews = view.subviews;
    if (subviews.count == 0) {
        // 纯分隔线不承载内容：无论是否已坍陷，都不应该阻止「整行空白」的判定。
        // 放在 ignoreZeroSize 之前：坍陷后它会被压成 0 高，但判空不能因此反过来
        // 把「已收掉的行」当成「有内容」，否则又会退回自锁/弹回。
        if (FLEXingHealerViewIsInertSeparator(view)) return YES;
        if (ignoreZeroSize) return NO;
        CGSize size = view.bounds.size;
        return size.width <= 0.5 || size.height <= 0.5;
    }
    for (UIView *subview in subviews) {
        if (!FLEXingHealerSubtreeAllInvisible(subview, depth + 1, visited,
                                              ignoreZeroSize)) return NO;
    }
    return YES;
}

/// 判定一个 cell 是否是「纯空白占位」——只看内容可见性，**不看当前高度**。
/// 三条判据任一成立即可：
///   A. cell 自身 hidden / 全透明（规则隐藏了整个 cell，但行高还在）；
///   B. contentView 子树整体不可见（广告子视图被隐藏，外壳仍占位）；
///   C. contentView 干脆没有子视图（空壳）。
///
/// 为什么不能带「高度必须 ≥ N」：尺寸层坍陷生效后这一行的高度已经接近 0，
/// 若判据再要求高度，会出现「坍陷 → 高度变小 → 判不空 → 还原 → 再坍陷」的抖动。
/// 高度门槛只在扫描阶段用（识别「值得处理的空白」），不参与钩子期判定。
static BOOL FLEXingHealerCellContentInvisible(id cell) {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    UIView *view = (UIView *)cell;
    if (FLEXingHealerViewInvisible(view)) return YES;

    UIView *contentView = nil;
    if ([view respondsToSelector:@selector(contentView)]) {
        contentView = [(id)view contentView];
    }
    if (!contentView) return NO;
    if (contentView.subviews.count == 0) return YES;

    // 已被收掉的行：尺寸归零是坍陷结果，只认 hidden / alpha 这类真实隐藏信号。
    BOOL collapsed = view.bounds.size.height < 1.0 ||
                     contentView.bounds.size.height < 1.0;
    NSInteger visited = 0;
    return FLEXingHealerSubtreeAllInvisible(contentView, 0, &visited, collapsed);
}

/// 扫描期判据：内容不可见，且这一行确实还占着值得回收的高度。
static BOOL FLEXingHealerCellLooksEmpty(id cell) {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    UIView *view = (UIView *)cell;
    if (view.bounds.size.height < kHealerMinHeight) return NO;
    return FLEXingHealerCellContentInvisible(cell);
}

/// 子树里有没有「可缩放」的滚动视图：照片查看器（捏合放大）的特征。
/// 这类 cell 的空白只说明图片还在下载，不是占位行 —— 收掉就再也长不回来。
static BOOL FLEXingHealerViewHasZoomableScrollView(UIView *view, NSInteger depth,
                                                   NSInteger *visited) {
    if (!view || depth > kHealerSubtreeDepth || *visited >= kHealerSubtreeBudget) return NO;
    (*visited)++;
    if ([view isKindOfClass:[UIScrollView class]] &&
        ((UIScrollView *)view).maximumZoomScale > 1.0) {
        return YES;
    }
    for (UIView *subview in view.subviews) {
        if (FLEXingHealerViewHasZoomableScrollView(subview, depth + 1, visited)) return YES;
    }
    return NO;
}

static BOOL FLEXingHealerCellHasZoomableScrollView(id cell) {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    UIView *view = (UIView *)cell;
    if (![view respondsToSelector:@selector(contentView)]) return NO;
    UIView *contentView = [(id)view contentView];
    if (!contentView) return NO;
    NSInteger visited = 0;
    return FLEXingHealerViewHasZoomableScrollView(contentView, 0, &visited);
}

/// 这一行是不是「正在加载」：骨架屏 / 下拉刷新 / 转圈动画。
/// 这类空白不是「广告被藏掉后留下的空位」，而是内容还没到。把它收成 0 高等于
/// 骗宿主「这行没人要」—— 分页阈值、插入位置、contentOffset 恢复全都会跟着错位，
/// 表现就是「空白收掉了，继续下滑 App 崩了」。
/// 三个廉价信号即可判定，不需要认识具体是哪家骨架屏库：
///   ① 子树里有 UIActivityIndicatorView / UIRefreshControl；
///   ② 某个视图的图层带正在运行的动画（shimmer 扫光、呼吸动画都是 CA 动画）；
///   ③ 类名带骨架屏/加载的常规词根。
static BOOL FLEXingHealerViewLooksLoading(UIView *view, NSInteger depth, NSInteger *visited) {
    if (!view || depth > kHealerSubtreeDepth || *visited >= kHealerSubtreeBudget) return NO;
    (*visited)++;

    // 隐藏 / 几乎透明的子树不算「正在加载」：它的动画不参与渲染，也不构成可见内容。
    // 这一条很关键 —— 否则「App 自己 hidden 的一行」只要里面残留着一个带 CA 动画的
    // 视图，就会被当成加载中放行，而它恰恰是 F6 该收的那种「占高度的隐藏行」。
    if (view.hidden || view.alpha < 0.01) return NO;

    if ([view isKindOfClass:[UIActivityIndicatorView class]] ||
        [view isKindOfClass:[UIRefreshControl class]]) {
        return YES;
    }
    if (view.layer.animationKeys.count > 0) return YES;

    NSString *className = NSStringFromClass([view class]);
    if (className.length > 0) {
        static const size_t markerCount =
            sizeof(kFLEXingHealerLoadingClassMarkers) / sizeof(*kFLEXingHealerLoadingClassMarkers);
        for (size_t i = 0; i < markerCount; i++) {
            if ([className rangeOfString:kFLEXingHealerLoadingClassMarkers[i]].location != NSNotFound) {
                return YES;
            }
        }
    }
    for (UIView *subview in view.subviews) {
        if (FLEXingHealerViewLooksLoading(subview, depth + 1, visited)) return YES;
    }
    return NO;
}

static BOOL FLEXingHealerCellLooksLoading(id cell) {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    NSInteger visited = 0;
    return FLEXingHealerViewLooksLoading((UIView *)cell, 0, &visited);
}

/// F6 的唯一准入闸门：所有「把某行收成 0.01」的出口都必须先过它。
/// 以前这些判据散在五个尺寸出口 + 三个记账入口里，每加一条通道都要人工记得
/// 复制一遍 —— 1.7.20 的照片浏览器误收就是漏了一处，1.7.21 又新增了表格通道。
/// 现在「什么行不许收」只在这里定义，新增通道漏掉调用时最坏只是不生效，
/// 不会再从另一条路径把正常内容收掉。
static BOOL FLEXingHealerRowIsProtected(UIScrollView *container, CGFloat proposedHeight, id cell) {
    // 已经脱离视图树的列表：不该再动，也不该留着旧记录。
    if (container && container.window == nil) {
        __sync_fetch_and_add(&gHealerProtectionHits[FLEXingHealerProtectionOffscreenContainer], 1);
        return YES;
    }
    // 列表自身藏在 hidden / 全透明子树里：那块「空白」是整块被隐藏，不是占位行。
    if (container && !FLEXingHealerChainVisible(container, YES)) {
        __sync_fetch_and_add(&gHealerProtectionHits[FLEXingHealerProtectionHiddenContainer], 1);
        return YES;
    }
    // 整屏单页 / 满屏翻页器：内容还在下载，收掉就再也长不回来。
    // container 为 nil 时内部用屏幕高度兜底，独立 sizing cell 也能过这一关。
    if (FLEXingHealerRowIsSinglePageMedia(container, proposedHeight)) {
        __sync_fetch_and_add(&gHealerProtectionHits[FLEXingHealerProtectionSinglePageMedia], 1);
        return YES;
    }
    // 子树里有可缩放 scrollView（捏合放大）：空白只代表图片还没来。
    if (cell && FLEXingHealerCellHasZoomableScrollView(cell)) {
        __sync_fetch_and_add(&gHealerProtectionHits[FLEXingHealerProtectionZoomableImage], 1);
        return YES;
    }
    return NO;
}

/// 「这个类像不像广告」的答案表：结论只由「类名 + 父类链」决定，而词表是编译期
/// 写死的、继承链在进程内不会变 —— 输入真的不变，所以答案可以一直套用。
/// 这和数据层不同：那边还依赖「广告记忆集合」（用户会标记/撤销、插件会学到新族），
/// 所以必须带记忆版本号；这里没有那部分输入，就不需要失效凭证。
/// 隐藏广告信号扫描会对 contentView 子树里每个被隐藏的视图跑一次，原来每次都要
/// 做 4 层 NSStringFromClass + CamelCase 分词，滚动期是纯浪费。
static NSCache<NSString *, NSNumber *> *FLEXingHealerClassVerdictCache(void) {
    static NSCache<NSString *, NSNumber *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 512;
    });
    return cache;
}
static volatile int32_t gHealerClassVerdictHits = 0;
static volatile int32_t gHealerClassVerdictMisses = 0;

/// 「这个视图类像广告」：自身类名不命中时沿父类链向上再查至多 3 层。
/// 信息流广告的样式子类经常不带 ad 词（HCMainListVerticalVideoView），广告语义
/// 落在基类（HCMainListADBaseView）上。只查自身会把这类被我们隐藏掉的广告
/// 判成「普通内容」，F6 于是永远等不到「这块空白是藏广告藏出来的」直通信号，
/// 白白多等 3 轮确认（打开页面时那一下空白就是这么来的）。
static BOOL FLEXingHealerViewClassLooksLikeAd(Class cls) {
    if (!cls) return NO;
    NSString *className = NSStringFromClass(cls);
    if (className.length == 0) return NO;

    NSCache<NSString *, NSNumber *> *cache = FLEXingHealerClassVerdictCache();
    NSNumber *cached = [cache objectForKey:className];
    if (cached) {
        __sync_fetch_and_add(&gHealerClassVerdictHits, 1);
        return cached.boolValue;
    }
    __sync_fetch_and_add(&gHealerClassVerdictMisses, 1);

    BOOL verdict = NO;
    NSInteger guard = 0;
    Class cursor = cls;
    while (cursor && guard++ < 4) {
        NSString *name = NSStringFromClass(cursor);
        if (name.length > 0 &&
            [FLEXingAdControlHeuristics classNameLooksLikeAdRelated:name]) {
            verdict = YES;
            break;
        }
        cursor = class_getSuperclass(cursor);
    }
    [cache setObject:@(verdict) forKey:className];
    return verdict;
}

// ─── 广告标识文案（文本 / 无障碍通道）──────────────────────────────────────
// 类名被混淆成通用 UIView / 业务中性词时（广告藏在一个看不出语义的容器里），
// 广告位里唯一稳定的信号是「广告 / 推广 / 赞助」这类短角标文案，以及图片按钮的
// accessibilityLabel。这里只认短文本 + 固定词：正文里出现「广告」二字不该把
// 整行判成广告位，所以长度卡在 24 字符内。
static NSString * const kFLEXingHealerAdMarkerCJKTexts[] = {
    @"广告", @"赞助", @"推广", @"品牌合作", @"商业推广",
};
static NSString * const kFLEXingHealerAdMarkerASCIITexts[] = {
    @"AD", @"Advertisement", @"Sponsored", @"Promoted", @"Branded",
};

/// 一个视图自带的短文案：UILabel / UIButton 的可见文字，缺失时退回无障碍标签。
/// 热路径（每个 cell 每轮最多 32 个节点），只读一个属性并限制长度。
static NSString *FLEXingHealerShortTextForView(UIView *view) {
    if (!view) return nil;
    NSString *text = nil;
    if ([view isKindOfClass:UILabel.class]) {
        UILabel *label = (UILabel *)view;
        text = label.text.length > 0 ? label.text : label.attributedText.string;
    } else if ([view isKindOfClass:UIButton.class]) {
        UIButton *button = (UIButton *)view;
        text = button.currentTitle.length > 0 ? button.currentTitle : button.titleLabel.text;
    }
    if (text.length == 0) text = view.accessibilityLabel;
    return (text.length > 0 && text.length <= 24) ? text : nil;
}

/// 文案是否命中广告标识。中文词允许包含匹配（角标常见「广告 · 3s」「赞助内容」）；
/// 英文按整串比较，避免 "Add" / "Adapter" 这类正常词误命中。
static BOOL FLEXingHealerTextLooksLikeAdMarker(NSString *text) {
    if (text.length == 0 || text.length > 24) return NO;
    NSString *trimmed = [text stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return NO;
    for (size_t i = 0; i < sizeof(kFLEXingHealerAdMarkerCJKTexts) / sizeof(*kFLEXingHealerAdMarkerCJKTexts); i++) {
        if ([trimmed containsString:kFLEXingHealerAdMarkerCJKTexts[i]]) return YES;
    }
    for (size_t i = 0; i < sizeof(kFLEXingHealerAdMarkerASCIITexts) / sizeof(*kFLEXingHealerAdMarkerASCIITexts); i++) {
        if ([trimmed caseInsensitiveCompare:kFLEXingHealerAdMarkerASCIITexts[i]] == NSOrderedSame) return YES;
    }
    return NO;
}

/// 1.9.14：**cell 类名本身**就是广告位（…ADBannerCell / …AdCell / …BannerCell）。
/// 之前的准入只检查 contentView 里有没有「类名像广告的隐藏子视图」；
/// 雪球 SNBPublicTimelineADBannerCell 把广告藏在 SNBCubeDiscoveryEdtorialView 里，
/// 这个名字识别不出来，于是广告都藏了、空白却永远收不掉。
/// 行类名命中广告词表同样是确定性证据；推荐位仍先被 Recommend 闸排除。
static inline BOOL FLEXingHealerCellClassNameLooksLikeAd(NSString *className) {
    if (className.length == 0) return NO;
    if (FLEXingHealerClassNameIsRecommendCell(className)) return NO;
    if (FLEXingHealerNameLooksLikeBanner(className)) return YES;
    Class cls = NSClassFromString(className);
    return cls ? FLEXingHealerViewClassLooksLikeAd(cls) : NO;
}

/// contentView 子树里是否存在「被隐藏 / 全透明的、类名像广告」的子视图。
/// 这是「这块空白是我们自己藏广告藏出来的」的确定性信号：隐藏动作就发生在几帧前，
/// 不需要再用 3 轮扫描去确认。打开页面时那块一闪而过的空白，长度基本就等于确认期。
/// 文本通道：类名不可信（通用 UIView / 被混淆）时，「广告 / 推广 / 赞助」角标与
/// 无障碍标签同样算广告信号。hidden / alpha 不继承，父容器被藏时子 label 自己的
/// hidden 仍是 NO，所以必须传「继承后的可见性」，否则这类广告永远判不出来。
static BOOL FLEXingHealerContentHasHiddenAdSignal(UIView *view, NSInteger depth,
                                                  NSInteger *visited, BOOL hiddenAncestor) {
    if (!view) return NO;
    if (depth > kHealerSubtreeDepth || *visited >= kHealerSubtreeBudget) return NO;
    (*visited)++;
    for (UIView *subview in view.subviews) {
        BOOL hiddenNow = hiddenAncestor || subview.hidden || subview.alpha <= 0.01;
        if (hiddenNow) {
            if (FLEXingHealerViewClassLooksLikeAd(subview.class)) return YES;
            if (FLEXingHealerTextLooksLikeAdMarker(FLEXingHealerShortTextForView(subview))) return YES;
        }
        if (FLEXingHealerContentHasHiddenAdSignal(subview, depth + 1, visited, hiddenNow)) return YES;
    }
    return NO;
}

static BOOL FLEXingHealerCellHasHiddenAdSignal(id cell) {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    UIView *view = (UIView *)cell;
    if (![view respondsToSelector:@selector(contentView)]) return NO;
    UIView *contentView = [(id)view contentView];
    if (!contentView) return NO;
    NSInteger visited = 0;
    return FLEXingHealerContentHasHiddenAdSignal(contentView, 0, &visited, NO);
}

/// contentView 子树里是否存在「当前可见的、类名像广告」的子视图。
/// 宿主 / 广告 SDK 会把被规则藏掉的广告重新显示出来（视频素材刷新、cell 复用后
/// 重新绑定），这一刻 `CellContentInvisible` 会变成 NO。若据此撤销行记录，
/// 刚收掉的行立刻还原成空白，下一轮扫描再收一次 —— 用户看到的就是
/// 「空白收回后又出现」。这类「内容」是广告，不是真实内容，记录必须保留；
/// 只有非广告内容出现才算内容回来了，才该还原。
static BOOL FLEXingHealerContentHasVisibleAdSignal(UIView *view, NSInteger depth,
                                                   NSInteger *visited) {
    if (!view) return NO;
    if (depth > kHealerSubtreeDepth || *visited >= kHealerSubtreeBudget) return NO;
    (*visited)++;
    for (UIView *subview in view.subviews) {
        BOOL visible = !subview.hidden && subview.alpha > 0.01;
        if (visible && FLEXingHealerViewClassLooksLikeAd(subview.class)) return YES;
        if (FLEXingHealerContentHasVisibleAdSignal(subview, depth + 1, visited)) return YES;
    }
    return NO;
}

static BOOL FLEXingHealerCellHasVisibleAdSignal(id cell) {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    UIView *view = (UIView *)cell;
    if (![view respondsToSelector:@selector(contentView)]) return NO;
    UIView *contentView = [(id)view contentView];
    if (!contentView) return NO;
    NSInteger visited = 0;
    return FLEXingHealerContentHasVisibleAdSignal(contentView, 0, &visited);
}

/// 钩子期判据：实例必须「已被扫描确认」且「当前内容仍不可见」。
/// 未经确认的实例只在「这个类已被接管」且内容整块不可见时才生效 ——
/// App 若用独立 sizing cell（复用池外的临时实例）量高，那些实例永远拿不到扫描标记，
/// 只认标记会让自适应高这条通道对它们完全失效。
/// 空 contentView（刚出池、还没配置）不参与，避免把正常行量成 0。
static BOOL FLEXingHealerShouldCollapse(id cell) {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    UIView *view = (UIView *)cell;

    NSNumber *stamp = objc_getAssociatedObject(cell, kFLEXingHealerConfirmedKey);
    if (stamp && CFAbsoluteTimeGetCurrent() - stamp.doubleValue <= kHealerConfirmTTL) {
        return FLEXingHealerCellContentInvisible(cell);
    }

    // 1.9.11：**后门必须关上**。这条「无确认标记也能坍陷」的兜底原本是为了
    // 独立 sizing cell（复用池外、永远拿不到扫描标记），但它同时让「同类里
    // 首帧还没装入内容的正常行 / 刚出池未配置的 cell」被量成 0 高——
    // 雪球 SNBRecommendMarketCell 只能显示下半部分（约 2/3）就是这么来的：
    // 类名一致、身高一致，前面所有行级闸都认不出来，只有这里能拦。
    // 现在要求确定性信号：这一行里确实有「被藏掉的广告类子视图」。
    // 没有广告信号 = 内容还没到，不是空白占位 —— 绝不坍陷。
    if (!FLEXingHealerRecordForClass([view class])) return NO;
    if (!FLEXingHealerCellHasHiddenAdSignal(cell) &&
        !FLEXingHealerClassIsTrustedAdCell(NSStringFromClass([view class])) &&
        !FLEXingHealerCellClassNameLooksLikeAd(NSStringFromClass([view class]))) return NO;
    UIView *contentView = nil;
    if ([view respondsToSelector:@selector(contentView)]) {
        contentView = [(id)view contentView];
    }
    if (!contentView || contentView.subviews.count == 0) return NO;
    NSInteger visited = 0;
    // 钩子期的独立 sizing cell 可能本来就是 0 尺寸，这里不能启用 ignoreZeroSize，
    // 否则「空壳 / 全零尺寸」这类真正的空白会永远量不出来。
    return FLEXingHealerSubtreeAllInvisible(contentView, 0, &visited, NO);
}

#pragma mark - 通道 1/2：cell 尺寸钩子

static id FLEXingHealerPCAttrs(id self, SEL _cmd, id layoutAttributes) {
    FLEXingHealerNoteExit(FLEXingHealerExitPCAttrs);
    FLEXingHealerHookRecord *record = FLEXingHealerRecordForClass([self class]);
    // 映射已空（卸载/热重载）但方法还没换回去：绝不能凭空造尺寸，原样返回。
    if (!record) return layoutAttributes;
    id result = layoutAttributes;
    if (record.origPCAttrs) {
        result = ((id (*)(id, SEL, id))record.origPCAttrs)(self, _cmd, layoutAttributes);
    }
    if (!FLEXingHealerShouldCollapse(self)) return result;
    if (![result isKindOfClass:[UICollectionViewLayoutAttributes class]]) return result;

    UICollectionViewLayoutAttributes *attributes = (UICollectionViewLayoutAttributes *)result;
    CGRect frame = attributes.frame;
    if (frame.size.height <= 0.5) return attributes;   // 已经是零高度，不重复改
    // 整屏单页：照片浏览器刚弹出时内部还在加载，收掉就再也长不回来。
    if (FLEXingHealerRowIsProtected(FLEXingHealerOwningScrollView((UIView *)self),
                                    frame.size.height, self)) return attributes;
    frame.size.height = 0.01;                           // 极小非零值，避免被当成“未计算”
    attributes.frame = frame;
    return attributes;
}

static CGSize FLEXingHealerSize(id self, SEL _cmd, CGSize targetSize) {
    FLEXingHealerNoteExit(FLEXingHealerExitSize);
    FLEXingHealerHookRecord *record = FLEXingHealerRecordForClass([self class]);
    if (!record) return targetSize;   // 映射已空：原样返回，不凭空造尺寸
    CGSize size = targetSize;
    if (record.origSize) {
        size = ((CGSize (*)(id, SEL, CGSize))record.origSize)(self, _cmd, targetSize);
    }
    if (!FLEXingHealerShouldCollapse(self)) return size;
    if (FLEXingHealerRowIsProtected(FLEXingHealerOwningScrollView((UIView *)self),
                                    size.height, self)) {
        return size;
    }
    return CGSizeMake(size.width, 0.01);
}

static CGSize FLEXingHealerSizePrio(id self, SEL _cmd, CGSize targetSize,
                                    float horizontalPriority, float verticalPriority) {
    FLEXingHealerNoteExit(FLEXingHealerExitSizePrio);
    FLEXingHealerHookRecord *record = FLEXingHealerRecordForClass([self class]);
    if (!record) return targetSize;   // 映射已空：原样返回，不凭空造尺寸
    CGSize size = targetSize;
    if (record.origSizePrio) {
        size = ((CGSize (*)(id, SEL, CGSize, float, float))record.origSizePrio)(
            self, _cmd, targetSize, horizontalPriority, verticalPriority);
    }
    if (!FLEXingHealerShouldCollapse(self)) return size;
    if (FLEXingHealerRowIsProtected(FLEXingHealerOwningScrollView((UIView *)self),
                                    size.height, self)) {
        return size;
    }
    return CGSizeMake(size.width, 0.01);
}

#pragma mark - 容器 / 窗口查找

/// 所有「可能装着列表」的可见窗口，key window 排在最前。
/// 只扫 key window 是不够的：这个 App 同时有 HPNativeWebWindow 与 UITextEffectsWindow，
/// 键盘/输入法窗口抢到 key 时，feed 所在的窗口会被整轮跳过 —— 又一个「自愈毫无反应」。
static NSArray<UIWindow *> *FLEXingHealerCandidateWindows(void) {
    UIApplication *application = [UIApplication sharedApplication];
    if (!application) return @[];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<UIWindow *> *windows = application.windows;
#pragma clang diagnostic pop

    NSMutableArray<UIWindow *> *ordered = [NSMutableArray arrayWithCapacity:windows.count];
    for (UIWindow *window in windows) {
        if (!window || window.hidden || window.alpha <= 0.01) continue;
        if (window.isKeyWindow) {
            [ordered insertObject:window atIndex:0];
        } else {
            [ordered addObject:window];
        }
    }
    return ordered;
}

static void FLEXingHealerCollectContainers(UIView *view, NSMutableArray<UIScrollView *> *out,
                                          NSInteger depth, NSInteger *visited) {
    if (!view || depth > kHealerMaxTreeDepth) return;
    if (*visited >= kHealerMaxViewVisit || out.count >= kHealerMaxContainers) return;
    (*visited)++;

    if ([view isKindOfClass:[UITableView class]] || [view isKindOfClass:[UICollectionView class]]) {
        [out addObject:(UIScrollView *)view];
        // 嵌套列表（如 cell 内的横向列表）单独考察，但仍继续向下找主列表。
    }
    for (UIView *subview in view.subviews) {
        FLEXingHealerCollectContainers(subview, out, depth + 1, visited);
    }
}

#pragma mark - 自愈器

@interface FLEXingPlaceholderHealer ()
@property (nonatomic, copy)   NSString *bundleIdentifier;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL hooksReverted;
@property (nonatomic, assign) NSUInteger tickCount;
/// className → 连续判空次数
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *probeCounts;
/// className → 锁定次序
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *lockedClasses;
/// className → 跳过原因计数（系统类等）
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *skippedClasses;
@property (nonatomic, copy)   NSString *lastProbeSummary;
@property (nonatomic, assign) NSUInteger installedHookClasses;
/// 通道 3 里装过钩子的类名（诊断用）
@property (nonatomic, strong) NSMutableSet<NSString *> *sizeSourceClasses;
/// 最近一轮找到的列表容器（弱引用，销毁自动出表）。整棵视图树的遍历是扫描里最贵的一步，
/// 不能每 0.6s 重来一次。
@property (nonatomic, strong) NSHashTable<UIScrollView *> *containerCache;
/// 主线程护栏的诊断计数（只在本模块的主线程轮询里写，无需加锁）。
@property (nonatomic, assign) NSTimeInterval lastTickMs;
@property (nonatomic, assign) NSTimeInterval maxTickMs;
@property (nonatomic, assign) NSUInteger overBudgetTicks;
@property (nonatomic, assign) NSUInteger budgetSkips;
@property (nonatomic, assign) NSUInteger scrollSkips;
@property (nonatomic, assign) NSUInteger skipRounds;
@property (nonatomic, assign) NSUInteger tickExceptions;
/// 1.8.16：坍陷记录因 indexPath 漂移（同一位置上换了另一种 cell 类）被撤销的次数。
@property (nonatomic, assign) NSUInteger driftedRecordResets;
/// 规则闸状态：本 App 是否确实有启用规则。没有规则的 App 里「整行空白」只可能
/// 是它自己的骨架屏/懒加载，收掉必误伤 —— 所以这里不是优化，是硬门禁。
@property (nonatomic, assign) BOOL ruleGatePassed;
@property (nonatomic, assign) NSTimeInterval lastRuleCheck;
/// 1.7.30 新增护栏的诊断计数
@property (nonatomic, assign) NSUInteger loadingSkips;     // 因「正在加载」放行的行数
@property (nonatomic, assign) NSUInteger rowLimitHits;     // 因单容器上限停手的次数
@property (nonatomic, assign) NSUInteger ruleGateStops;    // 因规则闸关闭而停机的次数
/// 1.9.3：待确认行触发的加速扫描（剩余轮数 / 累计次数）
@property (nonatomic, assign) NSUInteger fastBurstTicks;
@property (nonatomic, assign) NSUInteger fastBursts;
@property (nonatomic, assign) CFAbsoluteTime lastBurstAt;   // 爆发冷却用
/// 1.9.3：规则亲手藏掉内容后「直通确认」的行数（省掉 2 轮确认的那部分）
@property (nonatomic, assign) NSUInteger trustedRuleConfirms;
/// 1.9.3：规则藏掉了子视图、但整行仍有可见内容 → F6 按设计不接手。
/// key = cell 类名，value = 一行证据（隐藏类 / 行高 / 仍可见的子视图类）。
/// 这是「藏了却收不掉行高」唯一可信的判据来源，别再靠猜。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *uncollapsibleRows;
/// 1.9.3：规则藏掉子视图后「同行仍有可见内容」→ 只做一次重排（自适应行会自己缩）
@property (nonatomic, assign) NSUInteger partialRemeasures;
/// 1.9.4：表头 / 表尾容器（tableView.tableHeaderView / tableFooterView）的空间回收。
/// 为什么单独一条通道：这类视图**不是行**，高度既不走 heightForRowAtIndexPath:，
/// 也不走 F6 的任何尺寸钩子 —— 它们的高度一直躺在自己的 frame 里（由 VC 在
/// viewDidLayoutSubviews 里按 banner 比例算出来再赋给 tableHeaderView）。
/// 所以「隐藏了视图、空白还在几百 pt」在结构上就不归行高逻辑管，必须直接把宿主的
/// frame 高度压掉并重新赋给表，表才会重算 contentSize 与第一个 section 的起点。
/// key = 宿主视图（弱引用，销毁自动出表），value = 原始高度（停机/关开关时还原）。
@property (nonatomic, strong) NSMapTable<UIView *, NSNumber *> *headerHosts;
/// 1.9.4：压平次数 / 宿主又把高度写回来后重压的次数 / 还原次数
@property (nonatomic, assign) NSUInteger headerSpaceCollapsed;
@property (nonatomic, assign) NSUInteger headerSpaceReapplied;
@property (nonatomic, assign) NSUInteger headerSpaceRestored;
/// 1.9.4：没能压平的表头证据。key = 「表类名#位置」，value = 原因 / 高度 / 可见子视图。
/// 「分组头（viewForHeaderInSection:）」这类高度由 delegate 决定，压 frame 无效，
/// 只能靠这里的记录分辨，别再拿 F6 的 blankRows 去解释表头。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *headerSpaceNotes;
/// 1.9.5：坍陷行「内容越界渲染」的兜底裁剪。
/// 坍陷行高度只有 0.01，而 cell 的 contentView 里仍是坍陷前的布局（102pt 内容、
/// clipsToBounds 默认 NO）—— 只要行高被收掉，内容就会画到下一行上（雪球推荐卡
/// 糊到状态卡）。改行高挡住的是「占位」，挡不住「越界绘制」，所以收行时把
/// contentView 裁一下，撤销记录时立刻还原。不改 hidden / alpha / 交互，复用安全。
@property (nonatomic, assign) NSUInteger clipApplied;
/// 1.9.8：裁剪被重新落到「复用后的新 cell」上的次数。
/// 1.9.5 只裁一次，cell 换实例后新实例没被裁 → 0.01 行照样把内容画到下一行。
/// 这个数 > 0 说明旧实例确实被换走过（也就是「错乱叠加」的成因确实存在）。
@property (nonatomic, assign) NSUInteger clipReapplied;
/// 1.9.9：坍陷之后内容又长回来、被主动撤销的次数。
/// > 0 说明确实存在「首帧判空 → 记账 → 内容随后到达」这种误收，
/// 也就是「这一行只露一条缝」的真身（类名与高度都没变，类名复核和身份指纹都拦不住）。
@property (nonatomic, assign) NSUInteger regrownReleases;
/// 1.9.10：被「误收黑名单」挡下的行数（本来会去判空 / 记账，现在直接跳过）。
@property (nonatomic, assign) NSUInteger ambiguousSkips;
/// 1.9.10：因拉黑而清掉的残留坍陷记录条数。
@property (nonatomic, assign) NSUInteger ambiguousPurgedRows;
/// 1.9.11：因「没有确定性广告信号」被拦下的行次数（只观察、不收）。
@property (nonatomic, assign) NSUInteger signalOnlySkips;
/// 1.9.5：漂移撤销后短时间内不再重建该格的记录（防「收 → 展 → 收」振荡）
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *driftCooldowns;
@property (nonatomic, assign) NSUInteger driftCooldownSkips;
/// 1.9.5：同一格在短时间内「撤销 → 重建」的轮次（诊断：>2 说明该行结构不稳定）
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *collapseCycles;
/// 1.9.5：表头压平后补正 contentOffset 的次数（表头被删掉后内容要贴顶）
@property (nonatomic, assign) NSUInteger headerOffsetFixes;
/// 1.9.6：表头「巡检」命中次数。
/// 1.9.4 的通道只挂在「规则隐藏通知」上，而这块 banner 最常见的隐藏来源是
/// FLEXingFeedAdHider（它只写 hidden，不通知 F6）—— 于是表头被藏了、111.5pt 的
/// 空间却留在表顶，直到下拉刷新重建表才「自己消失」。巡检不依赖通知来源。
@property (nonatomic, assign) NSUInteger headerSweepHits;
/// 1.9.6：被压平的表头里，哪些是「因为宿主自己被藏了」才压的。
/// 只有这一类才允许「宿主重新可见 → 自动还原」：可见但子树空的表头压平后
/// 每轮都判「宿主可见」就会还原 → 再压 0，肉眼就是每秒抖一下。
@property (nonatomic, strong) NSHashTable<UIView *> *headerHiddenHosts;
/// 1.9.6：为表头预留的 contentInset.top 被一并扣掉的次数。
/// 有些页面不是用 tableHeaderView 撑高度，而是把 banner 高度写进
/// `tableView.contentInset.top`。表头压平了、inset 还留着，视觉上就是
/// 顶上一条几十 pt 的空白，要等下拉刷新重算 inset 才消失 —— 用户描述的
/// 「留大约 30px，刷新才没了」正是这一种。
@property (nonatomic, assign) NSUInteger headerInsetFixes;
/// 1.9.6：每个宿主被我们扣掉的 inset 数值（还原时加回去）。
@property (nonatomic, strong) NSMapTable<UIView *, NSNumber *> *headerInsetTrims;
/// 1.9.6：压平那一刻表的 inset 实况（只读快照，最多 4 条）。
/// 用途：区分「空白是表头 frame 占的」还是「表头收了、但 App 用 contentInset.top
/// 又给这块留了空间」。下次导包先看这里，不要猜。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *headerInsetProbes;
/// 1.9.13：刷新控件 / 刷新条被表头通道挡下的次数。
/// >0 说明确实存在「隐藏的刷新条被误当成非槽位 banner 宿主」的历史现场。
@property (nonatomic, assign) NSUInteger headerRefreshSkips;
/// 1.9.13：本该拉黑的类因为「名字本身就是广告 / 推荐位」被放过的次数。
/// 广告位重新露出素材不等于「正常内容回来了」；拉黑它只会让这块空白永远收不掉。
@property (nonatomic, assign) NSUInteger ambiguousPardonsSkipped;
/// 1.9.5：表头压平前它的 clipsToBounds 原值。
/// 表头 frame 压到 0 之后，里面的子视图（例如下拉刷新条 SNBRefreshView，约 30pt）
/// 仍按老布局绘制 —— clipsToBounds 默认 NO，于是「表头没了，顶上还露着 30pt」，
/// 要等宿主重新布局 / 下拉刷新才彻底消失。压平必须连裁切一起做，还原时还回去。
@property (nonatomic, strong) NSMapTable<UIView *, NSNumber *> *headerClipOriginals;

// 私有方法原型：ObjC 对「先调用后定义」的实例方法会假定返回 id，
// 而 _probeCell: / _installHooksForClass:className: 返回 BOOL —— 不声明会按
// 指针 ABI 取返回值，在 arm64 上读到脏高位。必须显式声明。
- (void)_armTimerIfNeeded;
- (void)_restartTimerWithInterval:(NSTimeInterval)interval;
- (void)_armFastBurst;
- (void)_noteHiddenContentInView:(UIView *)view trusted:(BOOL)trusted;
- (void)_noteUncollapsibleRow:(id)cell hiddenView:(UIView *)hidden reason:(NSString *)reason;
- (BOOL)_reclaimHeaderSpaceForHiddenView:(UIView *)view;
- (BOOL)_collapseHeaderHost:(UIView *)host;
- (void)adoptFlatHeaderHost:(UIView *)host;
- (void)_installRememberedFrameGuards;
- (NSUInteger)_sweepTableHeaderHostsInContainers:(NSArray<UIScrollView *> *)containers;
- (void)_reapplyHeaderCollapses;
- (void)_applyHeaderInsetTrimForHost:(UIView *)host
                               table:(UITableView *)table
                     originalHeight:(CGFloat)originalHeight;
- (void)_restoreHeaderCollapses;
- (void)_restoreHeaderHost:(UIView *)host;
- (void)_trackCell:(id)cell inCollectionView:(UICollectionView *)collectionView
     forceCollapse:(BOOL)forceCollapse trusted:(BOOL)trusted;
- (void)_trackTableCell:(id)cell inTableView:(UITableView *)tableView
          forceCollapse:(BOOL)forceCollapse trusted:(BOOL)trusted;
- (void)_tick:(NSTimer *)timer;
- (void)_tickBody:(NSTimer *)timer;
- (BOOL)_bundleHasEnabledRules;
- (BOOL)_probeCell:(id)cell;
- (void)_recheckCollapsedCell:(id)cell;
- (void)_pardonClass:(NSString *)className reason:(NSString *)reason;
- (void)_applyClipForRow:(FLEXingHealerBlankRow *)row cell:(id)cell;
- (void)_restoreClipForRow:(FLEXingHealerBlankRow *)row;
- (BOOL)_rowInDriftCooldown:(NSNumber *)key container:(UIScrollView *)container;
- (void)_markDriftCooldown:(NSNumber *)key container:(UIScrollView *)container;
- (void)_pruneExpiredRows;
- (void)_loadBlankMemoryIfNeeded;
- (BOOL)_installHooksForClass:(Class)cls className:(NSString *)className;
- (BOOL)_installSizeSourceHookForCollectionView:(UICollectionView *)collectionView;
- (BOOL)_sizeSourceCoversCollectionView:(UICollectionView *)collectionView;
- (void)_trackCell:(id)cell inCollectionView:(UICollectionView *)collectionView;
- (void)_trackCell:(id)cell
    inCollectionView:(UICollectionView *)collectionView
     forceCollapse:(BOOL)forceCollapse;
- (void)_trackTableCell:(id)cell inTableView:(UITableView *)tableView;
- (void)_trackTableCell:(id)cell
            inTableView:(UITableView *)tableView
          forceCollapse:(BOOL)forceCollapse;
- (void)_validateTableSnapshot:(UITableView *)tableView;
- (BOOL)_installHeightSourceForTableView:(UITableView *)tableView;
- (BOOL)_heightSourceCoversTableView:(UITableView *)tableView;
- (void)_prepareContainerSnapshot:(UIScrollView *)collectionView;
- (void)_dropRowForKey:(NSNumber *)key inCollectionView:(UIScrollView *)collectionView;
- (BOOL)_touchConfirmedRowForKey:(NSNumber *)key inContainer:(UIScrollView *)container;
- (void)_requestInvalidate:(UIScrollView *)collectionView minInterval:(NSTimeInterval)interval;
- (NSArray<UIScrollView *> *)_liveCachedContainers;
- (void)_revertAllHooks;
- (void)_stopOnMain;
@end

@implementation FLEXingPlaceholderHealer

+ (void)initialize {
    if (self != [FLEXingPlaceholderHealer class]) return;
    gHealerRecords = [NSMutableDictionary dictionary];
    gHealerRecordsLock = [NSLock new];
    gSizeSourceRecords = [NSMutableDictionary dictionary];
    gHeightSourceRecords = [NSMutableDictionary dictionary];
    gStateLock = [NSLock new];
    gContainerStates = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory
                                            valueOptions:NSPointerFunctionsStrongMemory];
    gKnownBlankClasses = [NSMutableSet set];
    // 1.9.11：表头 frame 约束的全进程状态（弱对象表，不持有宿主视图）。
    gFlatHeaderHosts = [NSHashTable weakObjectsHashTable];
    gHeaderFrameRecords = [NSMutableDictionary dictionary];
    gFlatHeaderClasses = [NSMutableSet set];
    gFlatHeaderHeights = [NSMutableDictionary dictionary];
    gTrustedAdCellClasses = [NSMutableSet set];
}

+ (instancetype)sharedHealer {
    static FLEXingPlaceholderHealer *healer;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        healer = [[FLEXingPlaceholderHealer alloc] initPrivate];
    });
    return healer;
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _probeCounts = [NSMutableDictionary dictionary];
        _lockedClasses = [NSMutableDictionary dictionary];
        _skippedClasses = [NSMutableDictionary dictionary];
        _sizeSourceClasses = [NSMutableSet set];
        _uncollapsibleRows = [NSMutableDictionary dictionary];
        _headerHosts = [NSMapTable weakToStrongObjectsMapTable];
        _headerSpaceNotes = [NSMutableDictionary dictionary];
        _driftCooldowns = [NSMutableDictionary dictionary];
        _collapseCycles = [NSMutableDictionary dictionary];
        _headerClipOriginals = [NSMapTable weakToStrongObjectsMapTable];
        _headerHiddenHosts = [NSHashTable weakObjectsHashTable];
        _headerInsetTrims = [NSMapTable weakToStrongObjectsMapTable];
        _headerInsetProbes = [NSMutableDictionary dictionary];
    }
    return self;
}

#pragma mark 启动 / 停止

/// 本 App 当前是否有启用规则（执行快照口径）。
/// 快照是内存态、只做过滤，但仍然会拷贝数组，所以只在启动与低频复查时调。
- (BOOL)_bundleHasEnabledRules {
    NSString *bundleID = self.bundleIdentifier;
    if (bundleID.length == 0) return NO;
    // 统一走仓库的口径（已过滤 !enabled）：信息流兜底隐藏、
    // 占位自愈、安装器三处必须用同一个答案，否则会出现「A 认为有规则、
    // B 认为没有」的半启动状态。
    return [[FLEXingRuleStore sharedStore] hasEnabledRulesForBundle:bundleID];
}

- (void)startForBundle:(NSString *)bundleIdentifier {
    @synchronized (self) {
        if (self.started) return;
        self.started = YES;
        self.bundleIdentifier = [bundleIdentifier copy] ?: @"";
    }
    if (!FLEXingIsPlaceholderHealEnabledForBundle(self.bundleIdentifier)) {
        NSLog(@"[FlexPatch] 占位自愈：%@ 未开启（可在设置中启用）", self.bundleIdentifier);
        return;
    }
    // ─── 1.7.30 规则闸：没有规则就没有「被藏出来的空白」 ────────────────────
    // 自愈的判据是「整行什么都看不到却还占高度」。在没有任何规则的 App 里，
    // 这种行只可能是它自己的骨架屏 / 懒加载 / 空状态占位 —— 收掉之后宿主的分页
    // 与布局记账错位，继续下滑就崩（中国移动实测：开关关着、零规则，仍在收行）。
    // 所以这里不看调用方是谁，自己再判一次；调用方漏了也跑不起来。
    self.lastRuleCheck = CFAbsoluteTimeGetCurrent();
    self.ruleGatePassed = [self _bundleHasEnabledRules];
    if (!self.ruleGatePassed) {
        self.ruleGateStops++;
        NSLog(@"[FlexPatch] 占位自愈：%@ 没有任何启用规则，不启动（避免误收骨架屏/空状态占位）",
              self.bundleIdentifier);
        @synchronized (self) {
            self.started = NO;
        }
        return;
    }
    // 1.9.7：规则闸通过后再读记忆 —— 第一轮扫描就能用上「上次已经确认过空白」的类，
    // 不必再等 3 次确认（用户看到的冷启动空白窗口约 0.6~1s 就在这里）。
    [self _loadBlankMemoryIfNeeded];
    dispatch_async(dispatch_get_main_queue(), ^{
        // 1.9.13：把记忆里的表头类先装上 setFrame: 钩子。
        // 只读记忆不装钩子，等于「记住了但永远不用」—— 重启后第一屏照样先露出
        // 111.5pt 空白再收回。装钩后宿主一被创建、一写回高度就被压平。
        [self _installRememberedFrameGuards];
        [self _armTimerIfNeeded];
    });
}

/// 1.9.13：跨启动加载完记忆后，给「上次确认过要压平」的类补装 frame 约束。
/// NSClassFromString 可能因为类还没加载返回 nil —— 巡检里每 5 轮会重试一次，
/// 真正的第一次 _collapseHeaderHost: 也会再调 NoteFlatHeaderClass 补装，保证不丢。
- (void)_installRememberedFrameGuards {
    if (gFlatHeaderClasses.count == 0) return;
    NSArray<NSString *> *names = nil;
    @try {
        names = [gFlatHeaderClasses allObjects];
    } @catch (__unused NSException *e) {
        return;
    }
    for (NSString *name in names) {
        if (name.length == 0) continue;
        if (FLEXingHealerClassNameLooksLikeRefresh(name)) continue;   // 旧记忆里的刷新条
        Class cls = NSClassFromString(name);
        if (!cls) continue;
        FLEXingHealerInstallFrameGuard(cls);
    }
}

/// 1.9.7：加载跨启动的空白记忆（按 bundle 隔离，规则指纹不符就作废）。
/// 放在规则闸之后：没有启用规则就不会启动自愈，记忆也就没有意义。
- (void)_loadBlankMemoryIfNeeded {
    FLEXingHealerMemoryLoad(self.bundleIdentifier ?: @"");
    // 1.9.10：黑名单独立加载（不受规则指纹约束）—— 它的作用是「别再收这些类」。
    FLEXingHealerMemoryLoadAmbiguous(self.bundleIdentifier ?: @"");
}

- (void)_armTimerIfNeeded {
    if (self.timer) return;
    // 刚启动时用快速扫描：广告被规则藏到「自愈收掉」之间那块空白，长度几乎等于
    // 「第一次扫到它的时间」。0.6s 起步会让人明确看到一次空白闪动，所以启动后
    // 先按 kHealerFastTickInterval 连扫若干轮，稳定后再回到常规频率。
    [self _restartTimerWithInterval:kHealerFastTickInterval];
    NSLog(@"[FlexPatch] 占位自愈：已启动守护（%@，前 %lu 轮每 %.2fs 一次，之后每 %.1fs 一次）",
          self.bundleIdentifier, (unsigned long)kHealerFastTickCount,
          kHealerFastTickInterval, kHealerTickInterval);
    // 立刻扫一轮：页面往往在 ctor 之后才完成首次布局，早一轮就少一次可见空白。
    dispatch_async(dispatch_get_main_queue(), ^{
        [self _tick:nil];
    });
}

- (void)_restartTimerWithInterval:(NSTimeInterval)interval {
    [self.timer invalidate];
    NSTimer *timer = [NSTimer timerWithTimeInterval:interval
                                             target:self
                                           selector:@selector(_tick:)
                                           userInfo:nil
                                            repeats:YES];
    // commonModes：列表滚动（tracking mode）期间也要继续扫，否则滚动时空白不会被发现。
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.timer = timer;
}

/// 1.9.3：把扫描临时切到 0.15s 一轮，直到「已登记未确认」的行出结果。
/// 只改「多久看一次」，不改「几次才算确认」—— 判定口径与 1.9.2 完全一致，
/// 因此不会多收一行；省的纯粹是「内容已藏掉、却在等下一次观察」的那段空窗。
/// 冷却：两次爆发之间至少隔 1s，避免「某行反复在空/不空之间跳」把扫描
/// 长期钉在 0.15s（那是 4 倍的主线程扫描频率）。
- (void)_armFastBurst {
    if (!self.timer || !self.started) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (self.fastBurstTicks > 0) {
        self.fastBurstTicks = kHealerBurstTickCount;   // 续期，不重复计数
        return;
    }
    if (self.lastBurstAt > 0 && now - self.lastBurstAt < 1.0) return;
    self.lastBurstAt = now;
    self.fastBursts++;
    self.fastBurstTicks = kHealerBurstTickCount;
    if (self.timer.timeInterval > kHealerBurstTickInterval + 0.001) {
        [self _restartTimerWithInterval:kHealerBurstTickInterval];
    }
}

- (void)stop {
    // started / ruleGatePassed 先同步翻回去（热重载常在同一线程紧接着 startForBundle）。
    @synchronized (self) {
        self.started = NO;
        self.ruleGatePassed = NO;
    }
    // 1.7.31：timer 挂在主 RunLoop、尺寸钩子记录由主线程钩子读取，停机只能在主线程。
    // 以前热重载在后台队列上直接 invalidate 主线程 NSTimer 并还原钩子。
    // 串行队列 → 主队列 FIFO：随后同线程发起的 start 排在本块之后。
    if ([NSThread isMainThread]) {
        [self _stopOnMain];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ [self _stopOnMain]; });
    }
}

- (void)_stopOnMain {
    [self.timer invalidate];
    self.timer = nil;
    [self _revertAllHooks];
}

#pragma mark 扫描

/// 计时包装：无论 _tickBody 从哪个分支返回，都要记下这一轮真实占用主线程多久。
/// 超预算就跳过接下来几轮（快扫阶段不跳，避免拖慢首屏消闪），诊断包里能看到
/// lastTickMs / maxTickMs / overBudgetTicks —— 不用再靠「感觉卡不卡」来定位。
- (void)_tick:(NSTimer *)timer {
    // 稳态超预算后的退让轮次；快扫阶段不跳过，保证首屏空白照常收掉。
    if (self.skipRounds > 0 && self.tickCount > kHealerFastTickCount) {
        self.skipRounds--;
        self.budgetSkips++;
        return;
    }
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    @try {
        [self _tickBody:timer];
    } @catch (NSException *exception) {
        // 轮询里碰到第三方数据源抛异常，绝不让它把宿主 App 带崩；
        // 记进诊断包，下一版按异常名定点修。
        self.tickExceptions++;
        NSLog(@"[FlexPatch] 占位自愈：本轮扫描被异常中断（%@）：%@",
              exception.name, exception.reason);
    } @finally {
        NSTimeInterval ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0;
        self.lastTickMs = ms;
        if (ms > self.maxTickMs) self.maxTickMs = ms;
        if (ms > kHealerTickBudget * 1000.0) {
            self.overBudgetTicks++;
            if (self.tickCount > kHealerFastTickCount) {
                self.skipRounds = kHealerBudgetSkipRounds;
            }
        }
    }
}

- (void)_tickBody:(NSTimer *)timer {
    BOOL enabled = FLEXingIsPlaceholderHealEnabledForBundle(self.bundleIdentifier ?: @"");
    if (!enabled) {
        if (!self.hooksReverted) {
            [self _revertAllHooks];
            self.hooksReverted = YES;
            NSLog(@"[FlexPatch] 占位自愈：开关已关闭，还原全部尺寸钩子");
        }
        return;
    }
    if (self.hooksReverted) {
        // 运行中重新打开：把已锁定的类重新装回去，不必等重启。
        self.hooksReverted = NO;
        for (NSString *className in self.lockedClasses.allKeys) {
            Class cls = NSClassFromString(className);
            if (cls) [self _installHooksForClass:cls className:className];
        }
    }

    // 规则闸低频复查（1.7.30）：运行中把规则删光/禁用后，守护必须自己停手，
    // 不能指望调用方一定记得调 stop —— 之前就是这样在零规则的 App 里一直收行。
    CFAbsoluteTime nowCheck = CFAbsoluteTimeGetCurrent();
    if (nowCheck - self.lastRuleCheck >= kHealerRuleRecheckInterval) {
        self.lastRuleCheck = nowCheck;
        self.ruleGatePassed = [self _bundleHasEnabledRules];
        if (!self.ruleGatePassed) {
            self.ruleGateStops++;
            NSLog(@"[FlexPatch] 占位自愈：%@ 的启用规则已清空，停止自愈并还原尺寸钩子",
                  self.bundleIdentifier ?: @"");
            [self stop];
            return;
        }
    }
    if (!self.ruleGatePassed) {
        [self stop];
        return;
    }

    // 1.9.4：表头每次重新布局都会把高度写回来，这里每轮便宜地复核一次
    // （只有真的压平过表头才会有宿主，绝大多数列表零开销）。
    [self _reapplyHeaderCollapses];
    // 1.9.13：启动时类可能还没加载（NSClassFromString 返回 nil），低频补装记忆里的
    // frame 约束。已有钩子的类会直接跳过，成本只是几次哈希查找。
    if (self.tickCount % 5 == 0) [self _installRememberedFrameGuards];
    // 1.9.5：顺手（每 20 轮一次，约 12s）扫掉过期行记录并还原它们的裁剪。
    if (self.tickCount % 20 == 0) [self _pruneExpiredRows];

    self.tickCount++;
    // 1.9.3：加速爆发结束 → 回到常规频率。初始快速阶段（前 6 轮 0.2s）不能被它拉长，
    // 所以按当前处于哪个阶段选回退间隔。
    if (self.fastBurstTicks > 0) {
        self.fastBurstTicks--;
        if (self.fastBurstTicks == 0) {
            [self _restartTimerWithInterval:(self.tickCount < kHealerFastTickCount
                                                ? kHealerFastTickInterval
                                                : kHealerTickInterval)];
        }
    }
    // 快速扫描阶段结束，回到常规频率：避免长时间停留时持续占用主线程。
    // 正在爆发时不要把间隔改写回 0.6s。
    if (self.tickCount == kHealerFastTickCount && self.fastBurstTicks == 0) {
        [self _restartTimerWithInterval:kHealerTickInterval];
    }
    // 前 60 次（约 36 秒）每轮全扫，之后降到每 3 轮一次：冷启动/进新页面能立刻发现，
    // 长时间停留时也不持续占用主线程。
    if (self.tickCount > 60 && self.tickCount % 3 != 0) return;

    // 容器收集是整轮扫描里最贵的一步（要走完整棵视图树）。找到列表后缓存起来
    // （弱引用，销毁自动出表），之后每轮直接复用：
    //   * 冷启动前 8 轮每轮重建 —— 新页面/新列表能立刻被看到；
    //   * 稳态每 3 轮（约 1.8s）重建一次 —— 既不漏新列表，也不每 0.6s 走一遍全树。
    NSArray<UIScrollView *> *containers = nil;
    BOOL refreshCache = (self.containerCache.count == 0) ||
                        (self.tickCount <= 8) ||
                        (self.tickCount % 3 == 0);
    // 用户正在拖动/惯性滚动时，绝不重走整棵视图树（1.7.7~1.7.10 的卡顿就是
    // 高频全树遍历叠在滚动上）。已有缓存就继续用缓存里的容器判可见 cell ——
    // 滚动中新出现的 list 最多晚一轮（≤1.8s）被发现，不影响已收掉的行。
    if (refreshCache && self.containerCache.count > 0) {
        for (UIScrollView *cached in [self _liveCachedContainers]) {
            if (cached.isDragging || cached.isDecelerating || cached.isTracking) {
                refreshCache = NO;
                self.scrollSkips++;
                break;
            }
        }
    }
    if (!refreshCache) containers = [self _liveCachedContainers];

    if (containers.count == 0) {
        NSArray<UIWindow *> *windows = FLEXingHealerCandidateWindows();
        if (windows.count == 0) return;

        NSMutableArray<UIScrollView *> *found = [NSMutableArray array];
        NSInteger visited = 0;
        for (UIWindow *window in windows) {
            if (found.count >= kHealerMaxContainers || visited >= kHealerMaxViewVisit) break;
            FLEXingHealerCollectContainers(window, found, 0, &visited);
        }
        if (found.count == 0) return;

        if (!self.containerCache) self.containerCache = [NSHashTable weakObjectsHashTable];
        else [self.containerCache removeAllObjects];
        for (UIScrollView *container in found) [self.containerCache addObject:container];
        containers = found;
    }
    if (containers.count == 0) return;

    // 1.9.6：先巡检表头 / 表尾（不依赖隐藏通知来源）。
    // 放在行扫描之前：表头是「表顶那块空白」，先把它收掉，同一轮的行判定与
    // contentOffset 判断都在收缩后的坐标里做，不会出现「按旧表头高度算出来的错位」。
    if ([self _sweepTableHeaderHostsInContainers:containers] > 0) {
        self.headerSweepHits++;
    }

    NSInteger checked = 0;
    NSUInteger emptyCount = 0;
    for (UIScrollView *container in containers) {
        // 区块/条目数一变（分页、插入、删除），按 indexPath 记的行记录就不可信了。
        // 先在锁外把 UIKit 快照读出来，再回锁里比对/清空 —— 持锁期间绝不回调 App 数据源。
        if ([container isKindOfClass:[UITableView class]]) {
            [self _validateTableSnapshot:(UITableView *)container];
        } else if ([container isKindOfClass:[UICollectionView class]]) {
            UICollectionView *collectionView = (UICollectionView *)container;
            [gStateLock lock];
            FLEXingHealerContainerState *state = [gContainerStates objectForKey:collectionView];
            BOOL known = (state != nil);
            BOOL hasRows = (state.rows.count > 0);
            [gStateLock unlock];

            if (!known || hasRows) {
                NSInteger sections = [collectionView numberOfSections];
                if (sections < 0) sections = 0;
                // 瞬时空快照（reloadData / 数据源重建 / 切频道中间态）不代表这些行没了。
                // 照旧校验会把已收掉的行整批还原，数据回来后又要重新收 ——
                // 肉眼就是「空白收回后又出现」。这一轮保留记录，等非空快照再校验。
                if (!(sections == 0 && hasRows)) {
                    NSMutableArray<NSNumber *> *counts =
                        [NSMutableArray arrayWithCapacity:(NSUInteger)sections];
                    for (NSInteger section = 0; section < sections; section++) {
                        [counts addObject:@([collectionView numberOfItemsInSection:section])];
                    }

                    NSUInteger dropped = 0;
                    [gStateLock lock];
                    state = [gContainerStates objectForKey:collectionView];
                    if (!state) {
                        state = [FLEXingHealerContainerState new];
                        state.sections = sections;
                        state.itemCounts = counts;
                        state.lastValidated = CFAbsoluteTimeGetCurrent();
                        [gContainerStates setObject:state forKey:collectionView];
                    } else if (state.rows.count > 0) {
                        // 逐条按「它所在分区还是不是同一批条目」校验：
                        //   * 分区没了 / 条目下标越界 → 这条记录不可信，删；
                        //   * 条目数变化（分页追加 / 裁掉屏幕外旧行）→ 保留下标仍在
                        //     范围内的那些，避免每次翻页或数据窗口收缩都把已收掉的
                        //     行整批还原（那就是肉眼可见的「空白又出现了」）。
                        NSMutableArray<NSNumber *> *deadKeys = [NSMutableArray array];
                        for (NSNumber *key in state.rows) {
                            NSUInteger raw = key.unsignedIntegerValue;
                            NSInteger section = (NSInteger)(raw >> 20);
                            NSInteger item = (NSInteger)(raw & 0xFFFFF);
                            if (section < 0 || section >= sections ||
                                section >= (NSInteger)state.itemCounts.count) {
                                [deadKeys addObject:key];
                                continue;
                            }
                            NSInteger newCount = counts[(NSUInteger)section].integerValue;
                            if (item < 0 || item >= newCount) {
                                [deadKeys addObject:key];
                            }
                        }
                        dropped = deadKeys.count;
                        // 1.9.5：被作废的记录里如果有坍陷期间打的裁剪，锁外一并还原。
                        NSMutableArray<FLEXingHealerBlankRow *> *deadRows =
                            [NSMutableArray arrayWithCapacity:deadKeys.count];
                        for (NSNumber *deadKey in deadKeys) {
                            FLEXingHealerBlankRow *deadRow = state.rows[deadKey];
                            if (deadRow) [deadRows addObject:deadRow];
                        }
                        [state.rows removeObjectsForKeys:deadKeys];
                        state.sections = sections;
                        state.itemCounts = counts;
                        state.lastValidated = CFAbsoluteTimeGetCurrent();
                        [gStateLock unlock];
                        for (FLEXingHealerBlankRow *deadRow in deadRows) {
                            [self _restoreClipForRow:deadRow];
                        }
                        [gStateLock lock];
                    } else {
                        state.sections = sections;
                        state.itemCounts = counts;
                        state.lastValidated = CFAbsoluteTimeGetCurrent();
                    }
                    [gStateLock unlock];

                    if (dropped > 0) {
                        [self _requestInvalidate:collectionView minInterval:0.35];
                        NSLog(@"[FlexPatch] 占位自愈：%@ 数据快照变化，清掉 %lu 条不可信的行记录",
                              NSStringFromClass([collectionView class]), (unsigned long)dropped);
                    }
                }
            }
        }

        NSArray *visibleCells = nil;
        if ([container isKindOfClass:[UITableView class]]) {
            visibleCells = [(UITableView *)container visibleCells];
        } else if ([container isKindOfClass:[UICollectionView class]]) {
            visibleCells = [(UICollectionView *)container visibleCells];
        }
        if (visibleCells.count == 0) continue;
        for (id cell in visibleCells) {
            if (checked >= kHealerMaxCellsPerTick) break;
            checked++;
            if ([self _probeCell:cell]) emptyCount++;
            if ([container isKindOfClass:[UICollectionView class]]) {
                [self _trackCell:cell inCollectionView:(UICollectionView *)container];
            } else if ([container isKindOfClass:[UITableView class]]) {
                [self _trackTableCell:cell inTableView:(UITableView *)container];
            }
        }
        if (checked >= kHealerMaxCellsPerTick) break;
    }

    if (emptyCount > 0) {
        self.lastProbeSummary = [NSString stringWithFormat:@"检查 %ld 个 cell，判定空白 %lu 个",
                                 (long)checked, (unsigned long)emptyCount];
    }
}

/// 返回是否判定为空白占位。
- (BOOL)_probeCell:(id)cell {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    NSString *className = NSStringFromClass([(UIView *)cell class]);
    if (className.length == 0) return NO;
    // 1.9.10 第一道闸：推荐位不是广告位 + 误收黑名单。
    // 这两类一律不判空、不记账、不装钩子 —— 「什么都不做」是这里唯一正确的动作。
    if (FLEXingHealerClassNameIsRecommendCell(className) ||
        (FLEXingHealerClassIsAmbiguous(className) &&
         !FLEXingHealerClassIsTrustedAdCell(className) &&
         !FLEXingHealerCellClassNameLooksLikeAd(className))) {
        self.ambiguousSkips++;
        [self.probeCounts removeObjectForKey:className];
        objc_setAssociatedObject(cell, kFLEXingHealerConfirmedKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return NO;
    }

    CGFloat height = ((UIView *)cell).bounds.size.height;
    // 已经被收掉（高度接近 0）：保持现状，绝不动确认标记 —— 否则会形成
    // 「坍陷 → 高度变小 → 判不空 → 清标记 → 还原 → 再坍陷」的每帧抖动。
    // 1.8.16：但必须补一次「这个 indexPath 上还是不是当初那个 cell 类」的复核，
    // 否则错位记录会自锁。雪球 SNBRecommendMarketCell 被一起收走就是这么来的：
    // banner 行先被判空（记录里存着 115pt），之后推荐模块插到它上面，
    // 记录按 (tableView, indexPath) 粘在推荐行上，行高钩子从此对推荐行返回 0.01；
    // 而坍陷后高度 < 0.5 在这里直接 return，永远走不到 _trackTableCell 的类名复核，
    // 于是这条错位记录再也不会被撤销。复核放在探针里（主线程、不在尺寸回调中），
    // 不违反「尺寸回调内绝不查 UIKit」那条铁律。
    if (height < 0.5) {
        [self _recheckCollapsedCell:cell];
        return NO;
    }
    // 矮行（分隔条 / 说明行）不处理；也不清标记，避免影响已锁定的判定。
    if (height < kHealerMinHeight) {
        [self _recheckCollapsedCell:cell];
        return NO;
    }
    // 唯一准入闸门：整屏单页 / 满屏翻页器 / 可缩放图片 / 隐藏子树，一律不收。
    if (FLEXingHealerRowIsProtected(FLEXingHealerOwningScrollView((UIView *)cell),
                                    height, cell)) {
        return NO;
    }

    // 1.7.30：正在加载（骨架屏 / 转圈 / 下拉刷新）的行一律放行。
    // 它「整行看不到内容」是内容还没到，不是广告被藏出来的空位；收掉它就等于
    // 骗宿主「这行没人要」，分页阈值与插入记账随之错位，继续下滑必崩。
    if (FLEXingHealerCellLooksLoading(cell)) {
        self.loadingSkips++;
        [self.probeCounts removeObjectForKey:className];
        objc_setAssociatedObject(cell, kFLEXingHealerConfirmedKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return NO;
    }

    BOOL looksEmpty = FLEXingHealerCellLooksEmpty(cell);
    if (!looksEmpty) {
        [self.probeCounts removeObjectForKey:className];
        objc_setAssociatedObject(cell, kFLEXingHealerConfirmedKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return NO;
    }

    // 1.9.11：行通道唯一准入 = 确定性广告信号。
    // 「整行看不到内容」本身**不是**空白占位的证据：首帧还没装入内容、
    // 轮播还没装载、骨架屏、刚出池未配置的 cell 都是这个样子。
    // 以前靠「连续 3 轮判空」兜底，结果把正常推荐行一起收了（同类同高、
    // 类名复核与身高指纹全失效）。现在没有 hiddenAdSignal 就只观察、不记账、
    // 不写实例确认标记、不装类级钩子 —— 用户要看的内容再也不会被压成 2/3。
    BOOL hiddenAdSignal = FLEXingHealerCellHasHiddenAdSignal(cell) ||
                          FLEXingHealerClassIsTrustedAdCell(className) ||
                          FLEXingHealerCellClassNameLooksLikeAd(className);
    if (!hiddenAdSignal) {
        self.signalOnlySkips++;
        [self.probeCounts removeObjectForKey:className];
        objc_setAssociatedObject(cell, kFLEXingHealerConfirmedKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return NO;
    }

    NSInteger count = [self.probeCounts[className] integerValue] + 1;
    // 藏掉的是广告类子视图：确定性信号，直接当「已确认」处理，第一轮就收掉。
    // 这条分支专门消掉「打开页面先空白一下再收回」的可见空窗（1.7.7 已验证）。
    if (count < kHealerConfirmTicks) count = kHealerConfirmTicks;
    self.probeCounts[className] = @(count);
    // 1.9.3：还没到阈值 → 下一轮早点再看（0.15s）。自带 1s 冷却，
    // 不会因为某行在空/不空之间跳而长期把扫描钉在快档。
    if (count < kHealerConfirmTicks) [self _armFastBurst];

    // 实例级确认标记：钩子只在标记新鲜且当前仍判空时坍陷。
    objc_setAssociatedObject(cell, kFLEXingHealerConfirmedKey,
                             @(CFAbsoluteTimeGetCurrent()), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (count < kHealerConfirmTicks) return YES;   // 还没稳定，再观察

    if (self.lockedClasses[className]) return YES; // 已接管，钩子自己处理

    // 系统类不装 cell 尺寸钩子：改系统 cell 的 self-sizing 会影响整个 App 的所有列表。
    if ([className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"]) {
        NSNumber *skipped = self.skippedClasses[className] ?: @0;
        self.skippedClasses[className] = @(skipped.integerValue + 1);
        self.lastProbeSummary =
            [NSString stringWithFormat:@"%@ 是系统类，跳过 cell 尺寸钩子（改走固定尺寸通道）", className];
        return YES;
    }

    if ([self _installHooksForClass:[(UIView *)cell class] className:className]) {
        self.lockedClasses[className] = @(self.lockedClasses.count + 1);
        NSLog(@"[FlexPatch] 占位自愈：连续 %ld 次检测到 %@ 整行空白，已在 cell 尺寸层接管",
              (long)count, className);
    }
    return YES;
}

/// 1.9.8：坍陷行的裁剪必须落在**当前这个 cell** 上。
/// 1.9.5 只在第一次收行时裁一次，裁的是当时的 cell 的 contentView；
/// 记录却是按 (容器, indexPath) 粘着的，cell 被复用成另一个实例之后
/// `row.clippedView` 还指着旧实例 —— 新实例没裁剪，0.01 的行照旧把 102pt 的内容
/// 画到下一行上（错乱、重叠）。这里每轮扫描都核对一次：对象不是当前 cell 的
/// contentView 就先还原旧的、再裁当前的。只改 clipsToBounds，不动 hidden/alpha。
- (void)_ensureClipForRow:(FLEXingHealerBlankRow *)row cell:(id)cell {
    if (!row || ![cell isKindOfClass:[UIView class]]) return;
    UIView *view = (UIView *)cell;
    UIView *target = [view respondsToSelector:@selector(contentView)]
                   ? [(id)view contentView] : view;
    if (!target) return;
    if (row.clippedView == target) return;
    // 换了实例：先还旧（可能是 nil，说明旧 cell 已经销毁），再裁当前。
    [self _restoreClipForRow:row];
    row.clippedView = target;
    row.clippedOriginalValue = target.clipsToBounds;
    if (!target.clipsToBounds) {
        target.clipsToBounds = YES;
        self.clipApplied++;
    }
    self.clipReapplied++;
}

/// 1.8.16：坍陷行的「类名复核」。
/// 坍陷记录是按 (容器, indexPath) 存的，而 indexPath 只是**位置**：宿主在上面插入 /
/// 删除模块、或者换了一种 section 布局之后，同一个 indexPath 可能已经换成了另一种 cell。
/// 这时行高钩子继续对「新搬来的那行」返回 0.01，正常内容就被收掉、contentView 又不裁剪，
/// 于是内容糊到下一行上（雪球推荐行情卡）。
///
/// 为什么必须放在这里：坍陷后 cell 高度 < 0.5，_probeCell: 原本在这一行就 return 了，
/// 永远走不到 _trackTableCell: 里那段类名复核，错位记录就自锁。
/// 为什么安全：这里在主线程的扫描循环里，可以用 indexPathForCell:；尺寸回调
/// （heightForRowAtIndexPath:）里仍然只查表，绝不碰 UIKit。
- (void)_recheckCollapsedCell:(id)cell {
    if (![cell isKindOfClass:[UIView class]]) return;
    UIView *view = (UIView *)cell;
    UIScrollView *container = FLEXingHealerOwningScrollView(view);
    if (!container || container.window == nil) return;

    // 绝大多数列表一条记录都没有：先看一眼，避免对每一个矮行都去问 indexPathForCell:。
    [gStateLock lock];
    FLEXingHealerContainerState *quick = [gContainerStates objectForKey:container];
    BOOL hasRows = (quick != nil && quick.rows.count > 0);
    [gStateLock unlock];
    if (!hasRows) return;

    NSIndexPath *indexPath = nil;
    if ([container isKindOfClass:[UITableView class]]) {
        indexPath = [(UITableView *)container indexPathForCell:(UITableViewCell *)cell];
    } else if ([container isKindOfClass:[UICollectionView class]]) {
        indexPath = [(UICollectionView *)container indexPathForCell:(UICollectionViewCell *)cell];
    }
    if (!indexPath) return;

    NSString *className = NSStringFromClass([view class]);
    if (className.length == 0) return;

    NSNumber *key = FLEXingHealerRowKey(indexPath);
    NSString *recordClass = nil;
    FLEXingHealerBlankRow *dropped = nil;
    FLEXingHealerBlankRow *matched = nil;
    [gStateLock lock];
    FLEXingHealerContainerState *state = [gContainerStates objectForKey:container];
    FLEXingHealerBlankRow *row = state.rows[key];
    if (row && row.cellClassName.length > 0) {
        if ([row.cellClassName isEqualToString:className]) {
            // 类名一致：这一格还是当初那一行，之前的「疑似漂移」是假象，清掉计数。
            row.suspectCount = 0;
            matched = row;      // 1.9.8：顺便核对裁剪是否落在当前 cell 上
        } else {
            // 1.9.5：单帧不符不撤销。重排窗口、插入动画、cell 复用都会让同一个
            // indexPath 在相邻两帧里指向不同 cell；一帧就撤销 → 行高弹回 →
            // 下一轮再判空重记，用户看到的就是「收起、展开、再收起」反复。
            row.suspectCount += 1;
            if (row.suspectCount >= kHealerDriftSuspectTicks) {
                recordClass = row.cellClassName;
                dropped = row;
                [state.rows removeObjectForKey:key];
            } else {
                row.lastSeen = CFAbsoluteTimeGetCurrent();
                // 疑似漂移：让表重问一次高度。这一轮身份指纹已经因为这个 suspect
                // 标记而启用，会把「记录 115 / 当前 102」挡下来，行高立刻回正，
                // 不必等到第二次确认再撤销（这 0.3s 就是原先「卡消失」那段）。
                [gStateLock unlock];
                [self _requestInvalidate:container minInterval:0.2];
                [gStateLock lock];
            }
        }
    }
    [gStateLock unlock];

    // 1.9.8：类名一致 ⇒ 这一格确实还是被收掉的那一行。核对裁剪对象是不是当前
    // 这个 cell 的 contentView（cell 复用换过实例的话，旧裁剪管不到新实例）。
    if (matched) [self _ensureClipForRow:matched cell:cell];

    // 1.9.9：内容复现 → 撤销坍陷。
    // 这是「只露一条缝、内容糊到下一行」的病根。坍陷后 cell 高度 < 0.5（或被压到
    // 24 以下），_probeCell: 在这两个分支里直接 return，只做类名复核 —— 于是当同一个
    // cell 类在同一个 indexPath 上把内容长出来之后，没有任何路径能撤销记录，行高永久
    // 0.01。雪球 SNBRecommendMarketCell（iCarousel 轮播）就是这么被压住的：首帧轮播
    // 还没装载 → 判空记账 → 内容随后长出来 → 类名没变（类名复核不触发）、高度也没变
    // （记录 102 / 宿主 102，身份指纹拦不住）→ 整行只剩一条缝。
    //
    // 1.9.10：**去掉 adSignal 否决**，改为「连续两轮看到可见内容就放开」。
    // 1.9.9 用 adSignal 防「广告内部还留着推广标签」被放开，副作用是：记录一旦
    // 漂到同类同高的正常行上（推荐模块几十行都是同一个 Cell 类），adSignal 永远是
    // YES → 永远不放开 → 那一行永久只露一条缝。而判空本来就不允许「有可见内容」，
    // 所以「坍陷后内容可见」只有一个解释：我们收错了。收错了就必须放开。
    // 放开的同时把这个类比拉黑（_pardonClass:）：同类行在行级无法区分，
    // 只能类级止损 —— 这正是用户说的「别再把我正常的那几条推荐收掉」。
    if (matched && !FLEXingHealerCellContentInvisible(cell) &&
        !FLEXingHealerCellLooksLoading(cell)) {
        // 1.9.13：重新露出来的**只是广告本身**（素材刷新 / 宿主把规则藏掉的广告
        // 又显示出来）不算「正常内容回来了」。这类可见如果参与 regrow，
        // 会把 SNBPublicTimelineADBannerCell 这类广告位拉黑 —— 之后这块空白永远
        // 收不掉（用户反馈的「广告行空白不再自动收回」就是这么来的）。
        if (FLEXingHealerCellHasVisibleAdSignal(cell)) {
            matched.regrowTicks = 0;
            matched.lastSeen = CFAbsoluteTimeGetCurrent();
        } else {
            matched.regrowTicks += 1;
        }
    } else if (matched) {
        matched.regrowTicks = 0;
    }
    if (matched && matched.regrowTicks >= kHealerRegrowTicksToRelease) {
        FLEXingHealerBlankRow *live = nil;
        [gStateLock lock];
        FLEXingHealerContainerState *st = [gContainerStates objectForKey:container];
        live = st.rows[key];
        if (live == matched) [st.rows removeObjectForKey:key];
        [gStateLock unlock];
        if (live == matched) {
            [self _restoreClipForRow:matched];
            [self _markDriftCooldown:key container:container];
            self.regrownReleases++;
            NSLog(@"[FlexPatch] 占位自愈：%@@[%ld-%ld] 坍陷后内容又长回来了"
                   "（记录 %.1fpt），撤销记录并放行宿主原始行高；同类行按需止损"
                   "（广告/推荐位不拉黑，避免永久留白）",
                  NSStringFromClass([container class]),
                  (long)indexPath.section, (long)indexPath.item, matched.height);
            objc_setAssociatedObject(cell, kFLEXingHealerConfirmedKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [self.probeCounts removeObjectForKey:className];
            // 先拉黑再重排：清掉别的容器里同类残留记录，避免下一次同样收错。
            [self _pardonClass:className reason:@"regrown"];
            [self _requestInvalidate:container minInterval:0.2];
            return;
        }
    }

    if (recordClass.length == 0) return;
    self.driftedRecordResets++;
    [self _restoreClipForRow:dropped];
    [self _markDriftCooldown:key container:container];
    NSLog(@"[FlexPatch] 占位自愈：%@@[%ld-%ld] 的坍陷记录属于 %@，当前是 %@"
           "（连续 %ld 轮不符，判定 indexPath 已漂移），撤销记录并放行宿主原始行高",
          NSStringFromClass([container class]), (long)indexPath.section,
          (long)indexPath.item, recordClass, className,
          (long)kHealerDriftSuspectTicks);
    // 1.9.10：漂移同样意味着「这个类的行不能被位置记录安全地管」→ 拉黑止损。
    [self _pardonClass:recordClass reason:@"drift"];
    [self _requestInvalidate:container minInterval:0.2];
}

/// 1.9.10：把一个类拉进「绝不坍陷」黑名单，并清掉它残留在所有容器里的记录。
///
/// 为什么必须清残留：记录是按 (容器, indexPath) 粘的，拉黑只是「以后不再新建」，
/// 已经压着 0.01 的那些行不会自己长回来 —— 用户看到的就是「新版还是只显示一部分」。
- (void)_pardonClass:(NSString *)className reason:(NSString *)reason {
    if (className.length == 0) return;
    // 1.9.13：广告位 / Banner 的类名本身就是「这块空间不该显示」的证据。
    // 把它拉黑 = 以后再也不收它的空白，和用户目标完全相反；只清残留记录，
    // 不写黑名单，下一次广告被藏掉时仍然正常坍陷。
    Class cls = NSClassFromString(className);
    BOOL looksLikeAdSlot = FLEXingHealerNameLooksLikeBanner(className) ||
                           (cls && FLEXingHealerViewClassLooksLikeAd(cls));
    if (looksLikeAdSlot) {
        self.ambiguousPardonsSkipped++;
        NSLog(@"[FlexPatch] 占位自愈：%@ 是广告/推荐位（%@），不拉黑；"
               @"只清残留记录，广告再被藏掉时仍会收掉空白",
              className, reason ?: @"?");
    } else {
        BOOL first = FLEXingHealerMemoryNoteAmbiguousClass(self.bundleIdentifier, className);
        if (first) {
            NSLog(@"[FlexPatch] 占位自愈：%@ 被判为「行级无法区分空白与正常」（%@），"
                   @"本次运行与后续启动都不再对它坍陷",
                  className, reason ?: @"?");
        }
    }
    // 即便已经在黑名单里也要清残留：启动时从记忆读进来的类可能还挂着上次留下的记录，
    // 只拦「新建记录」不清「旧记录」，那一行就永远只露一条缝。
    NSMutableArray<FLEXingHealerBlankRow *> *victims = [NSMutableArray array];
    NSMutableArray<UIScrollView *> *touched = [NSMutableArray array];
    [gStateLock lock];
    for (UIScrollView *container in gContainerStates.keyEnumerator.allObjects) {
        FLEXingHealerContainerState *state = [gContainerStates objectForKey:container];
        if (!state || state.rows.count == 0) continue;
        NSMutableArray<NSNumber *> *deadKeys = nil;
        for (NSNumber *rowKey in state.rows.keyEnumerator.allObjects) {
            FLEXingHealerBlankRow *candidate = state.rows[rowKey];
            if (![candidate.cellClassName isEqualToString:className]) continue;
            if (!deadKeys) deadKeys = [NSMutableArray array];
            [deadKeys addObject:rowKey];
            [victims addObject:candidate];
        }
        if (deadKeys.count > 0) {
            [state.rows removeObjectsForKeys:deadKeys];
            [touched addObject:container];
        }
    }
    [gStateLock unlock];

    for (FLEXingHealerBlankRow *row in victims) {
        [self _restoreClipForRow:row];
    }
    self.ambiguousPurgedRows += victims.count;
    for (UIScrollView *container in touched) {
        [self _requestInvalidate:container minInterval:0.2];
    }
}

#pragma mark 1.9.5：漂移冷却 / 坍陷裁剪

/// 刚撤销过记录的格子，短时间内不再重建记录。
/// 撤销 → 行高弹回 → 宿主重排（我们自己发的那次空更新）→ 这一格上的 cell
/// 往往要过一两帧才稳定。如果这期间又判空、又记账，就会形成
/// 「收 0.01 → 撤销 → 115 → 再收 0.01」的循环，肉眼看到的正是那几轮反复。
- (BOOL)_rowInDriftCooldown:(NSNumber *)key container:(UIScrollView *)container {
    if (!key || !container || self.driftCooldowns.count == 0) return NO;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSNumber *expiry = self.driftCooldowns[key];
    if (!expiry) return NO;
    if (now >= expiry.doubleValue) {
        [self.driftCooldowns removeObjectForKey:key];
        // 冷却结束后把「反复次数」折半：这一行如果就此稳定下来，
        // 下次再遇到同类漂移不必一上来就退避很久。
        NSUInteger cycles = [self.collapseCycles[key] unsignedIntegerValue];
        if (cycles > 1) {
            [self.collapseCycles setObject:@(cycles / 2) forKey:key];
        } else {
            [self.collapseCycles removeObjectForKey:key];
        }
        return NO;
    }
    return YES;
}

- (void)_markDriftCooldown:(NSNumber *)key container:(UIScrollView *)container {
    if (!key) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!self.driftCooldowns) self.driftCooldowns = [NSMutableDictionary dictionary];
    if (!self.collapseCycles) self.collapseCycles = [NSMutableDictionary dictionary];
    // 只留最近几十条：键是 indexPath，翻页多了会累积，但都是小对象。
    if (self.driftCooldowns.count > 64) [self.driftCooldowns removeAllObjects];
    if (self.collapseCycles.count > 64) [self.collapseCycles removeAllObjects];

    // 指数退避：同一格反复「撤销 → 重建」说明它的结构在连着变，
    // 每轮都追着收就是用户看到的「收一下、展开、再收一下」。
    // 第一次等 3s，之后 6s / 9s / 12s —— 让宿主先把自己的 section 定下来。
    NSUInteger cycles = [self.collapseCycles[key] unsignedIntegerValue] + 1;
    [self.collapseCycles setObject:@(cycles) forKey:key];
    NSUInteger factor = MIN((NSUInteger)4, cycles);
    NSTimeInterval cooldown = kHealerDriftCooldown * (NSTimeInterval)MAX((NSUInteger)1, factor);
    self.driftCooldowns[key] = @(now + cooldown);

    if (cycles >= 3) {
        NSLog(@"[FlexPatch] 占位自愈：%@@[%ld-%ld] 在反复「撤销 → 重建」%lu 轮"
               "（这一行的结构在变），退避 %.1fs 再试",
              NSStringFromClass([container class]),
              (long)(key.unsignedIntegerValue >> 20),
              (long)(key.unsignedIntegerValue & 0xFFFFF),
              (unsigned long)cycles, cooldown);
    }
}

/// 坍陷行必须裁住内容视图：行高只有 0.01，但 contentView 里还是坍陷前的
/// 102pt 布局，clipsToBounds 默认 NO → 内容会画到下一行上（「叠加」）。
/// 只在真的要把这一行收掉的那一刻打一次；不改 hidden / alpha / 交互，
/// cell 复用回普通行时撤销记录会立刻还原。
- (void)_applyClipForRow:(FLEXingHealerBlankRow *)row cell:(id)cell {
    if (!row || ![cell isKindOfClass:[UIView class]]) return;
    if (row.clippedView) return;   // 已经裁过
    UIView *view = (UIView *)cell;
    UIView *target = [view respondsToSelector:@selector(contentView)]
                   ? [(id)view contentView] : view;
    if (!target) return;
    // 宿主自己已经裁着（YES）就只登记，撤销时还原成 YES，不改变它的语义。
    row.clippedView = target;
    row.clippedOriginalValue = target.clipsToBounds;
    if (!target.clipsToBounds) {
        target.clipsToBounds = YES;
        self.clipApplied++;
    }
}

- (void)_restoreClipForRow:(FLEXingHealerBlankRow *)row {
    UIView *target = row.clippedView;
    if (!target) return;
    row.clippedView = nil;
    // 兜底：改 clipsToBounds 属于改宿主状态，必须在主线程（停机路径可能在后台队列）。
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            target.clipsToBounds = row.clippedOriginalValue;
        });
        return;
    }
    target.clipsToBounds = row.clippedOriginalValue;
}

#pragma mark 通道 3：行记录维护

/// 每轮扫描对一个 collection cell 做两件事：
///   1) 空白 → 记下 (列表实例, indexPath) 是空行，够次数就在尺寸来源上接管；
///   2) 内容回来了 → 立刻删记录并让布局重排（被收掉的行必须能自动长回去）。
/// 只记「祖先链可见」的 cell：轮播广告里自身 hidden 的横向列表不该被当成整行空白。
#pragma mark 隐藏后的即时登记（尺寸来源通道的加速入口）

/// 建 / 刷新一个列表容器的数据快照（分区数 + 每分区条目数）。
/// 必须在锁外调用：numberOfSections / numberOfItemsInSection 会回调 App 数据源。
- (void)_prepareContainerSnapshot:(UIScrollView *)collectionView {
    if (!collectionView) return;
    NSInteger sections = 0;
    NSMutableArray<NSNumber *> *counts = [NSMutableArray array];
    if ([collectionView isKindOfClass:[UITableView class]]) {
        UITableView *tableView = (UITableView *)collectionView;
        sections = (NSInteger)[tableView numberOfSections];
        if (sections < 0) sections = 0;
        counts = [NSMutableArray arrayWithCapacity:(NSUInteger)sections];
        for (NSInteger section = 0; section < sections; section++) {
            [counts addObject:@([tableView numberOfRowsInSection:section])];
        }
    } else if ([collectionView isKindOfClass:[UICollectionView class]]) {
        UICollectionView *cv = (UICollectionView *)collectionView;
        sections = (NSInteger)[cv numberOfSections];
        if (sections < 0) sections = 0;
        counts = [NSMutableArray arrayWithCapacity:(NSUInteger)sections];
        for (NSInteger section = 0; section < sections; section++) {
            [counts addObject:@([cv numberOfItemsInSection:section])];
        }
    } else {
        return;
    }
    [gStateLock lock];
    FLEXingHealerContainerState *state = [gContainerStates objectForKey:collectionView];
    if (!state) {
        state = [FLEXingHealerContainerState new];
        [gContainerStates setObject:state forKey:collectionView];
    }
    state.sections = sections;
    state.itemCounts = counts;
    state.lastValidated = CFAbsoluteTimeGetCurrent();
    [gStateLock unlock];
}

- (void)noteHiddenContentInCellContainingView:(UIView *)view {
    [self _noteHiddenContentInView:view trusted:NO];
}

/// 1.9.3：规则（隐藏 / 持久隐藏）亲手藏掉内容时走这里。
/// 与兜底隐藏的唯一区别是「这一行为什么空」已经是我们造成的确定性结论，
/// 不必再等 2 轮观察 —— 确认次数仍然写满 3 次，只是把已知结论一次写足。
///
/// 为什么不直接恢复 1.8.15 的 forceCollapse：那条路径在隐藏的**同一帧**就发
/// beginUpdates/endUpdates，重排窗口正好压着宿主的插入事务，雪球推荐行被一起
/// 收走就是那么来的。这里确认后仍然走 0.2s 延后的重排，并同时受行高身份指纹
/// 与坍陷行类名复核保护，不再制造那个窗口。
- (void)noteRuleHiddenContentInView:(UIView *)view {
    [self _noteHiddenContentInView:view trusted:YES];
}

- (void)_noteHiddenContentInView:(UIView *)view trusted:(BOOL)trusted {
    if (!view) return;
    if (![NSThread isMainThread]) return;

    UIView *cell = nil;
    UIScrollView *container = nil;
    BOOL isTableCell = NO;
    UIView *cursor = view;
    NSInteger guard = 0;
    while (cursor && guard++ < 24) {
        if (!cell) {
            if ([cursor isKindOfClass:[UICollectionViewCell class]]) {
                cell = cursor;
            } else if ([cursor isKindOfClass:[UITableViewCell class]]) {
                cell = cursor;
                isTableCell = YES;
            }
        }
        // 内层列表优先：信息流常把 UITableView 嵌在 UICollectionViewCell 里，
        // 遇到第一个列表容器就停，别把内层行的账记到外层分页容器上。
        if ([cursor isKindOfClass:[UITableView class]]) {
            if (cell && isTableCell) container = (UIScrollView *)cursor;
            break;
        }
        if ([cursor isKindOfClass:[UICollectionView class]]) {
            if (cell && !isTableCell) container = (UIScrollView *)cursor;
            break;
        }
        cursor = cursor.superview;
    }
    // 1.9.14：先留「准入证」，再判断运行时是否就绪。
    // 规则常在 cell 还没挂进表时就完成隐藏 —— 此时 container == nil，行记账走不到；
    // 而广告子视图的类名又可能不在广告词表里（雪球 SNBCubeDiscoveryEdtorialView），
    // 扫描期就永远拿不到 hiddenAdSignal，空白一直留着。
    // 这里用「规则亲手隐藏 + 当时整行已空」记下这个 cell 类；后续仍然要等整行判空
    // 且不是加载中才收，不会把有内容的正常行收掉。
    if (trusted && cell != nil && FLEXingHealerCellContentInvisible(cell)) {
        NSString *trustedClass = NSStringFromClass([cell class]);
        if (!FLEXingHealerClassNameIsRecommendCell(trustedClass)) {
            FLEXingHealerMemoryNoteTrustedAdCellClass(self.bundleIdentifier, trustedClass);
        }
    }
    // 没启动 / 没开开关时，后续记账与巡检都不做（timer 只在真正启动后才存在）。
    if (!self.timer) return;
    if (!cell || !container) {
        // 视图不在任何列表行里（悬浮广告 / 页面级 banner / 表头表脚）：
        // 行高本来就不归它管，收不掉是结构问题，不是 F6 失效。
        // 只对「真的已经在屏幕上」的视图留证：规则常常在视图还没挂进窗口时就应用，
        // 那种情况不是收不掉，只是还没进入列表。
        if (trusted && view.window != nil) {
            [self _noteUncollapsibleRow:view hiddenView:view reason:@"no-list-row"];
        }
        // 1.9.4：表头 / 表尾不是行，但它们**确实占着高**，而且高度只在自己的 frame 里。
        // 这里补一条「表头空间回收」通道：压 frame + 重新赋给表（等价于把这段空白删掉）。
        // 分组头（viewForHeaderInSection:）高度由 delegate 决定，压 frame 无效，
        // 只记证据 —— 那种情况只能落「heightForHeaderInSection: 返回 0」的规则。
        [self _reclaimHeaderSpaceForHiddenView:view];
        return;
    }
    if (!FLEXingHealerChainVisible(container, YES)) {
        if (trusted) {
            [self _noteUncollapsibleRow:cell hiddenView:view reason:@"list-offscreen"];
        }
        return;
    }

    // 首次隐藏时字典里往往还没这个列表的快照；RowIsBlank 需要它校验下标，
    // 缺了就当成「不空」，这一行要白等一轮扫描 —— 所以先补上。
    [self _prepareContainerSnapshot:container];
    // 1.8.15 的教训保留：可复用 Cell 不走「即时空更新」。
    // 1.9.3 补回的是「确认时机」：规则隐藏是确定性信号，直接把确认写满，
    // 再由 _trackXxx 用 0.2s 延后的重排落地（见 forceCollapse:trusted: 注释）。
    if (!FLEXingHealerCellContentInvisible(cell)) {
        // 整行仍有可见内容：F6 按设计不接手 —— 收掉整行会把同行的正常内容一起删掉。
        // 「藏了广告却还占着几十 pt」这类现象不是 F6 能解的，先把原因记下来：
        //   * 自适应高度行（高度由 contentView 约束决定）→ 一次重排就会按新约束缩短，
        //     这里顺手试一次，不猜高度、不改宿主状态；
        //   * 行高由 delegate 固定返回 → 重排不会变，只能走数据层剔条目。
        if (trusted) {
            [self _noteUncollapsibleRow:cell hiddenView:view reason:@"row-has-visible-content"];
            self.partialRemeasures++;
            [self _requestInvalidate:container minInterval:0.25];
        }
        return;
    }

    if (isTableCell) {
        // 表格行高来自 delegate，隐藏即收必须走通道 4，不能只装 cell 的 self-sizing 钩子。
        [self _trackTableCell:cell inTableView:(UITableView *)container
                forceCollapse:NO trusted:trusted];
    } else {
        [self _trackCell:cell inCollectionView:(UICollectionView *)container
            forceCollapse:NO trusted:trusted];
    }
}

/// 1.9.3：「规则藏了内容、行却没有被收掉」的证据采集。
/// 只在规则隐藏那一刻跑一次（不在扫描热路径里），最多留 8 条、每条最多 3 个可见子视图类。
/// 目的：下次遇到「隐藏了但空白还在」时，先看诊断就能分清
///   ① 同一行还有正常内容（F6 不该收） ② 根本不在列表行里 ③ 容器已离屏。
- (void)_noteUncollapsibleRow:(id)cell hiddenView:(UIView *)hidden reason:(NSString *)reason {
    if (!self.uncollapsibleRows) return;
    UIView *cellView = [cell isKindOfClass:[UIView class]] ? (UIView *)cell : nil;
    NSString *cellClass = cellView ? NSStringFromClass(cellView.class) : @"(no-cell)";
    if (cellClass.length == 0) cellClass = @"(unknown)";
    // 每个 cell 类只留第一条证据：持久隐藏的 layoutSubviews 钩子会反复触发，
    // 每次都重走子树只会白白耗主线程；第一条已经足够定性。
    if (self.uncollapsibleRows[cellClass] != nil) return;
    if (self.uncollapsibleRows.count >= 8) return;

    NSMutableArray<NSString *> *visible = [NSMutableArray array];
    UIView *root = nil;
    if (cellView) {
        root = [cellView respondsToSelector:@selector(contentView)]
             ? [(id)cellView contentView] : cellView;
    }
    if (root) {
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
        NSInteger visited = 0;
        while (stack.count > 0 && visited < 24 && visible.count < 3) {
            UIView *node = stack.lastObject;
            [stack removeLastObject];
            visited++;
            for (UIView *sub in node.subviews) {
                if (sub.hidden || sub.alpha <= 0.01) continue;
                if (visible.count < 3) {
                    NSString *name = NSStringFromClass(sub.class);
                    if (name.length > 0) [visible addObject:name];
                }
                if (stack.count < 32) [stack addObject:sub];
            }
        }
    }
    NSString *hiddenClass = hidden ? NSStringFromClass(hidden.class) : nil;
    CGFloat height = cellView ? cellView.bounds.size.height : 0;
    NSString *entry =
        [NSString stringWithFormat:@"reason=%@ hidden=%@ h=%.1f visible=%@",
         reason, hiddenClass.length > 0 ? hiddenClass : @"?", height,
         visible.count > 0 ? [visible componentsJoinedByString:@","] : @"(none)"];
    self.uncollapsibleRows[cellClass] = entry;
    // 首次见到就上一条日志：设备上不接分析包也能立刻看出「这个类是结构问题，
    // 不是 F6 没生效」。按 cell 类去重，不会刷屏。
    NSLog(@"[FlexPatch] 占位自愈：%@ 藏掉了 %@，但这一行没收 —— %@。"
           "同一行仍有可见内容 / 不在列表行里时，视图层收不掉这块空白，需要数据层剔除条目"
           "（或对整个 cell 做隐藏让整行坍陷）。",
          cellClass, hiddenClass.length > 0 ? hiddenClass : @"?", entry);
}

#pragma mark 通道 5：表头 / 表尾空间回收（1.9.4）

/// 沿父链找「隐藏视图所在的那个表的直接子视图」。
/// 结果可能是表头 / 表尾 / 分组头 / cell —— 调用方再按类型分流。
/// 纯父链遍历，不做任何 UIKit 查询，可以在隐藏通知里随便调。
static UIView *FLEXingHealerOutermostUnderTable(UIView *view, UITableView **outTable) {
    if (outTable) *outTable = nil;
    UIView *cursor = view;
    NSInteger guard = 0;
    while (cursor && guard++ < 32) {
        UIView *parent = cursor.superview;
        if ([parent isKindOfClass:[UITableView class]]) {
            if (outTable) *outTable = (UITableView *)parent;
            return cursor;
        }
        cursor = parent;
    }
    return nil;
}

/// 隐藏的视图属于「表头 / 表尾」时，把它们占的高度真正去掉。
/// 为什么必须单独一条通道：tableView.tableHeaderView / tableFooterView 不是行，
/// 高度既不走 heightForRowAtIndexPath:，也不走 F6 的任何尺寸钩子 ——
/// 它就躺在自己的 frame 里（VC 在 viewDidLayoutSubviews 按 banner 比例算出来再赋给表）。
/// 所以「藏了 banner、上面还留一百多 pt 空白」在结构上不归行高逻辑管：
/// 压 frame + 重新赋给表，表才会重算 contentSize 与第一个 section 的起点。
- (BOOL)_reclaimHeaderSpaceForHiddenView:(UIView *)view {
    if (!view || view.window == nil) return NO;
    if (![NSThread isMainThread]) return NO;

    UITableView *table = nil;
    UIView *host = FLEXingHealerOutermostUnderTable(view, &table);
    if (!host || !table) return NO;
    // 行 / cell 归通道 3、4 管，这里只碰「表的直接子视图里的非 cell 容器」。
    if ([host isKindOfClass:[UITableViewCell class]] ||
        [host isKindOfClass:[UICollectionReusableView class]]) return NO;

    // 隐藏通知常常正好发生在宿主的 didMoveToSuperview / layoutSubviews 里
    // （FeedAdHider 就装在 didMoveToSuperview 上），此时重新赋值 tableHeaderView
    // 会重入表的布局。挪到下一轮 runloop 再动 UIKit，判定仍在 _collapseHeaderHost:
    // 里现查现判 —— 这里只负责把「谁该收尾」传下去。
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [self _collapseHeaderHost:host];
        } @catch (NSException *exception) {
            // 1.9.12：这个 block 就是 1.9.11 闪退的调用栈顶端
            // （_dispatch_call_block_and_release → _collapseHeaderHost: →
            //  NoteFlatHeaderClass → Persist → sortedArrayUsingSelector:）。
            // 隐藏通知触发的收尾一律不许把异常抛到 runloop —— 只记下来、本轮不收。
            NSLog(@"[FlexPatch] 占位自愈：表头入口压实被异常中断（%@）：%@",
                  exception.name, exception.reason);
        }
    });
    return YES;
}

- (BOOL)_collapseHeaderHost:(UIView *)host {
    if (!host || host.window == nil) return NO;
    UIView *superview = host.superview;
    if (![superview isKindOfClass:[UITableView class]]) return NO;
    UITableView *table = (UITableView *)superview;

    CGFloat current = host.frame.size.height;
    // 已经是 0 / 巡检每轮都会走到这里：先按最便宜的条件早退，不要为它拼字符串。
    // 例外：曾经被我们压平、现在宿主又被 App 显示出来了（高度还没写回）——
    // 立刻还原，否则 clipsToBounds 会把它永久裁成空白。
    if (current <= 0.5) {
        // 1.9.13：setFrame: 钩子可能已经先把它压成 0，但对象还没登记进 headerHosts
        // （重启后新建的宿主）。补登记后 inset 修剪与持续约束才会接手。
        if ([self.headerHosts objectForKey:host] == nil &&
            FLEXingHealerHostShouldStayFlat(host)) {
            [self adoptFlatHeaderHost:host];
        }
        if ([self.headerHosts objectForKey:host] != nil &&
            [self.headerHiddenHosts containsObject:host] &&
            !FLEXingHealerViewInvisible(host)) {
            [self _restoreHeaderHost:host];
        }
        return NO;
    }

    // 1.9.7：行 / 分组头不是表头空间通道的活。UITableView 的 cell（以及
    // iOS 14+ 的分组头 reusable view）本身就是表的子视图，巡检会碰到它们；
    // 越过这道闸去压 cell 的 frame，等于绕过 F6 的行高契约直接改布局。
    if ([host isKindOfClass:[UITableViewCell class]] ||
        [host isKindOfClass:[UICollectionReusableView class]] ||
        [host isKindOfClass:[UITableViewHeaderFooterView class]]) {
        return NO;
    }
    NSString *hostClass = NSStringFromClass([host class]);
    // 私有视图（_UITableView* 分隔线 / 包裹层 / 滚动指示器）一律不碰。
    if ([hostClass hasPrefix:@"_"]) return NO;
    // 1.9.13：刷新控件 / 刷新条不是广告表头（见 FLEXingHealerViewIsRefreshHost）。
    // 误压它还会连带扣掉刷新用的 contentInset.top，把首行内容顶出可视区。
    if (FLEXingHealerViewIsRefreshHost(host)) {
        self.headerRefreshSkips++;
        return NO;
    }

    BOOL isHeader = (table.tableHeaderView == host);
    BOOL isFooter = (!isHeader && table.tableFooterView == host);
    BOOL slot = (isHeader || isFooter);
    BOOL selfInvisible = FLEXingHealerViewInvisible(host);
    NSString *noteKey = [NSString stringWithFormat:@"%@#%@",
                         NSStringFromClass([table class]), hostClass];

    // 不是表的 tableHeaderView / tableFooterView：
    //   * 分组头/脚 —— 高度来自 delegate 的 heightForHeaderInSection:，改 frame 会被盖回去；
    //   * 或者这中间还隔着一层包装视图（不能隔着包装改 frame，会把它当成表头压）；
    //   * 或者 App 把 banner 直接 addSubview 到表上（雪球 SNBRecommendBannerView 就是这种）。
    // 1.9.6：最后一类可以收 —— 表里同时躺着滚动条、角标、私有容器，所以只认
    // 「它自己已经不可见 + 块头够大」：不可见 ⇒ 压掉不改变任何可见效果，只把空间还回去。
    // 可见的非槽位子视图一律不碰（可能是正常悬浮控件），仍然只留证据。
    if (!slot) {
        // 只认「通栏 + 够高 + 自身已不可见」：滚动条（窄条）/ 角标 / 小按钮一律不碰。
        BOOL wide = (current > kHealerMinFloatingHostHeight &&
                     host.frame.size.width >= table.bounds.size.width * 0.5);
        // 1.9.13：只有「本来就叫 Banner」或「子树里确实躺着一个被藏掉的 Banner」
        // 的容器才配当非槽位表头压平。以前只凭「不可见 + 够大」，会把刷新条、
        // 背景壳、VC 的私有包裹层一起压掉（用户看到的就是表头/首行内容被收走）。
        NSInteger bannerProbe = 0;
        BOOL bannerLike = FLEXingHealerNameLooksLikeBanner(hostClass) ||
                          FLEXingHealerHeaderHasHiddenBanner(host, 0, &bannerProbe);
        if (!selfInvisible || !wide || !bannerLike) {
            if (!selfInvisible &&
                self.headerSpaceNotes[noteKey] == nil && self.headerSpaceNotes.count < 8) {
                self.headerSpaceNotes[noteKey] =
                    [NSString stringWithFormat:@"reason=not-header-slot h=%.1f bannerLike=%d "
                                               @"(分组头高度归 delegate；或中间有包装视图)", current,
                                               bannerLike ? 1 : 0];
                NSLog(@"[FlexPatch] 占位自愈：%@ 挂在 %@ 下但既不是表头也不是表尾（h=%.1f, bannerLike=%d）—— "
                       "高度不归 frame 管，需要 heightForHeaderInSection: 侧规则或数据层。",
                      hostClass, NSStringFromClass([table class]), current, bannerLike ? 1 : 0);
            }
            return NO;
        }
    }

    // 槽位：只有「这个表头里已经没有任何可见内容」才压。否则是按内容自适应出来的
    // 表头（标题 / 按钮 / 说明），压掉会把正常内容一起删掉。
    // 非槽位已在上面保证 selfInvisible，不做子树遍历（省一轮全树走查）。
    BOOL empty = selfInvisible;
    if (!empty) {
        NSInteger visited = 0;
        empty = FLEXingHealerSubtreeAllInvisible(host, 0, &visited, NO);
    }
    if (!empty) {
        // 1.9.6：严格口径判「还有内容」，但表头里确实躺着一个被藏掉的 banner 时
        // 换宽口径再判一次。雪球这一块是 SNBRecommendBannerView(111.5pt) >
        // iCarousel > 包装 > SNBPortfolioRecommendBannerView(103pt)：藏掉 banner 后
        // 表头里只剩 iCarousel 的空页壳和 30pt 的刷新条，特殊口径会判空，表头才收得掉。
        // 没有 hidden banner 的表头一律走上面那条老口径 —— 正常内容不受影响。
        NSInteger probe = 0;
        if (FLEXingHealerHeaderHasHiddenBanner(host, 0, &probe)) {
            NSInteger wide = 0;
            empty = FLEXingHealerHeaderSubtreeEmpty(host, 0, &wide);
        }
    }
    if (!empty) {
        // 1.9.6：这一块曾经被我们压平过，现在又长回了可见内容（App 重新显示 banner /
        // 换成了正常内容）→ 立刻还高度，别让 clipsToBounds 继续把新内容裁掉。
        if ([self.headerHosts objectForKey:host] != nil) {
            [self _restoreHeaderHost:host];
        }
        if (self.headerSpaceNotes[noteKey] == nil && self.headerSpaceNotes.count < 8) {
            self.headerSpaceNotes[noteKey] =
                [NSString stringWithFormat:@"reason=header-has-visible-content h=%.1f", current];
        }
        return NO;
    }

    if ([self.headerHosts objectForKey:host] == nil) {
        [self.headerHosts setObject:@(current) forKey:host];
        self.headerSpaceCollapsed++;
    } else {
        // 宿主又把高度写回来了（VC 每次布局都会重算 banner 高度）→ 再压一次。
        self.headerSpaceReapplied++;
    }
    // 记下「是因为宿主自己被藏了才压的」：只有这类允许宿主重新可见时自动还原。
    if (selfInvisible) {
        [self.headerHiddenHosts addObject:host];
    } else {
        [self.headerHiddenHosts removeObject:host];
    }

    // 1.9.11：把「压平一次」升级为「宿主再也写不回来」的持续约束。
    // 先记类名（跨启动，下次启动 banner 一挂上表就被认出）+ 给确定的具体类装
    // setFrame: 钩子，再把当前对象加进对象白名单。顺序不能反：加白名单后
    // 下面这句 host.frame = frame 会过钩子，高度本来就是 0，不会出问题。
    FLEXingHealerMemoryNoteFlatHeaderClass(self.bundleIdentifier, [host class], hostClass, current);
    [gFlatHeaderHosts addObject:host];

    CGRect frame = host.frame;
    frame.size.height = 0;
    host.frame = frame;
    // 1.9.5：高度归零后里面的子视图（下拉刷新条等）还会按老布局画出来，
    // 默认 clipsToBounds=NO 就会在顶上留一条几十 pt 的「幽灵空白」。
    if ([self.headerClipOriginals objectForKey:host] == nil) {
        [self.headerClipOriginals setObject:@(host.clipsToBounds) forKey:host];
    }
    if (!host.clipsToBounds) host.clipsToBounds = YES;
    // 光改 frame 表不会重算：tableHeaderView 的高度是在「赋值」那一刻被表记住的。
    // 重新赋一次同一个视图，表才会重算 contentSize 与第一个 section 的起点。
    // 非槽位子视图不能重赋值（表里没有它的槽位），只让表重新布局。
    if (isHeader) {
        table.tableHeaderView = host;
    } else if (isFooter) {
        table.tableFooterView = host;
    }
    [table setNeedsLayout];
    NSLog(@"[FlexPatch] 占位自愈：%@ 已无可见内容，%@ 高度 %.1f → 0",
          hostClass,
          isHeader ? @"tableHeaderView"
                   : (isFooter ? @"tableFooterView" : @"表直接子视图(非槽位)"), current);

    // 1.9.6：留一条 inset 实况（只读）。表头 frame 已经是 0，若这块空白还在，
    // 下一个要怀疑的就是这里 —— App 把 banner 高度写成了 contentInset.top。
    // 只做记录，不改动；修剪逻辑见下面的 dispatch 块（条件很窄，只在明显是
    // 为表头预留时才扣）。
    NSString *probeKey = [NSString stringWithFormat:@"%@#%@",
                          NSStringFromClass([table class]), hostClass];
    if (self.headerInsetProbes[probeKey] == nil && self.headerInsetProbes.count < 4) {
        self.headerInsetProbes[probeKey] =
            [NSString stringWithFormat:@"insetTop=%.1f adjusted=%.1f offset=%.1f headerH=%.1f",
             table.contentInset.top, table.adjustedContentInset.top,
             table.contentOffset.y, current];
    }

    // 1.9.5：表头是我们删掉的，内容必须贴回顶部。
    // 表只在「赋值那一刻」重算 contentSize，contentOffset 往往还停在这段被删掉的
    // 高度里 —— 表现就是「表头没了，顶上还留着几十 pt 空白，要下拉刷新重新布局才对齐」。
    // 只补偿「用户还停在表头区间」这一种情况；已经滚到中段的一律不动（那是跳页，不是收尾）。
    NSNumber *originalNumber = [self.headerHosts objectForKey:host];
    CGFloat originalHeight = originalNumber ? originalNumber.doubleValue : current;
    __weak typeof(self) weakSelf = self;
    __weak UIView *weakHost = host;
    __weak UITableView *weakTable = table;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        UIView *strongHost = weakHost;
        UITableView *strongTable = weakTable;
        if (!strongSelf || !strongTable || strongTable.window == nil) return;
        // 1.9.13：宿主可能已被还原（App 重新显示 banner），别再动表的位置。
        if ([strongSelf.headerHosts objectForKey:strongHost] == nil) return;
        if (strongTable.isTracking || strongTable.isDragging || strongTable.isDecelerating) return;
        if (strongTable.refreshControl.isRefreshing) return;

        // 1.9.6：有些页面不是用 tableHeaderView 撑高度，而是把 banner 高度直接写进
        // `contentInset.top`。表头压平了、inset 还留着 —— 视觉上就是顶上一条几十 pt
        // 的空白，要等下拉刷新重算 inset 才消失（用户说的「留约 30px，刷新才没了」）。
        // 只扣「明显就是为这块表头留的」那部分：数值与原表头高度相差 ≤12pt；
        // 导航栏 / 安全区等其它 inset 一概不动。
        // 1.9.11：inset 修剪改成「持续约束」（见 _applyHeaderInsetTrimForHost:）。
        // 原来只在这里扣一次，App 刷新 / 切页面把 inset.top 写回来之后就没人再管，
        // 那 30px 要等下一次刷新才自己消失 —— 正是用户描述的现象。
        [strongSelf _applyHeaderInsetTrimForHost:strongHost table:strongTable
                                originalHeight:originalHeight];

        CGFloat top = -strongTable.adjustedContentInset.top;
        CGFloat offset = strongTable.contentOffset.y;
        // 只在 [顶部, 旧表头底部] 这一段里补正；中段/底部完全不碰。
        if (offset <= top + 0.5 || offset > originalHeight + 1.0) return;
        [strongTable setContentOffset:CGPointMake(strongTable.contentOffset.x, top) animated:NO];
        strongSelf.headerOffsetFixes++;
        if (strongSelf.headerOffsetFixes <= 3) {
            NSLog(@"[FlexPatch] 占位自愈：表头压平后 contentOffset %.1f → %.1f"
                   "（原表头 %.1f，inset.top %.1f）",
                  offset, top, originalHeight, -top);
        }
        } @catch (NSException *exception) {
            // 1.9.12：主队列 block 里的任何异常只降级（本轮不收尾），绝不让它
            // 变成未捕获异常把宿主 App abort。1.9.11 的闪退就发生在这种 block 里。
            NSLog(@"[FlexPatch] 占位自愈：表头收尾被异常中断（%@）：%@",
                  exception.name, exception.reason);
        }
    });
    return YES;
}

/// 1.9.11：把「为表头预留的 contentInset.top」扣掉，做成每轮可重做的持续约束。
///
/// 1.9.6 只在压平后扣一次、且要求 |inset.top − 表头原高| ≤12pt。雪球这里表头原高
/// 111.5pt、残留却是约 30pt —— 条件永远不成立，那 30px 就一直留到「再次刷新」。
/// 现在放宽为 (8, 原高+12]，但必须同时满足「这块宿主本来就是被藏掉的」
/// （headerHiddenHosts 或子树里有 hidden Banner），导航栏 / 安全区 / 刷新控件的
/// inset 一概不碰。App 每次写回 inset 都会在下一轮被重新扣掉。
///
/// 1.9.13 修三件事：
///   ① 刷新条宿主直接排除（误扣它的 55pt 会把首行顶位，见 FLEXingHealerViewIsRefreshHost）；
///   ② 去掉「last == top 就跳过」的自锁 —— App 把 inset 写回同一个值时必须继续扣，
///      这正是「留 30px、刷新后才消失」的直接原因；
///   ③ 只在用户停在顶部时扣。中段扣 inset 会让 contentOffset 被补偿成 +top，
///      内容瞬移；而中段本来也看不到这块空白。
- (void)_applyHeaderInsetTrimForHost:(UIView *)host
                               table:(UITableView *)table
                     originalHeight:(CGFloat)originalHeight {
    if (!host || !table || originalHeight <= 0.5) return;
    if (table.window == nil) return;
    // 1.9.13：只处理仍在我们控制下的宿主。adopt 的异步收尾可能在
    // _restoreHeaderHost: 之后才跑到，若此时宿主已还原，扣 inset 会把
    // 正常显示的 banner 顶掉。
    if ([self.headerHosts objectForKey:host] == nil) return;
    if (FLEXingHealerViewIsRefreshHost(host)) return;
    if (table.isTracking || table.isDragging || table.isDecelerating) return;
    if (table.refreshControl.isRefreshing) return;
    UIEdgeInsets insets = table.contentInset;
    CGFloat top = insets.top;
    if (top <= 0.5) return;   // 已经贴顶（1.9.11 之前这里记的是 last，会自锁）
    // 1.9.14：只有「就是为这块表头预留的 inset」才扣 —— 值和表头原高对得上（±16）。
    // 刷新条 / 悬浮分类栏的 inset（30 / 55 …）与表头原高对不上，扣掉会把分组头
    // _UITableViewHeaderFooterContentView 顶到 SNBPortfolioRecommendVC 的悬浮 UIView
    // 底下（用户反馈 headerfootercontentview 被藏起来）。
    if (fabs(top - originalHeight) > 16.0) return;
    NSInteger probe = 0;
    BOOL justified = [self.headerHiddenHosts containsObject:host] ||
                     FLEXingHealerNameLooksLikeBanner(NSStringFromClass([host class])) ||
                     FLEXingHealerHeaderHasHiddenBanner(host, 0, &probe);
    if (!justified) return;
    // 用户已经滚进内容中段：这块空白看不见，扣 inset 反而会瞬移内容。
    if (table.contentOffset.y > originalHeight + 1.0) return;

    insets.top = 0;
    table.contentInset = insets;
    // offset 的符号：滚动到顶时 offset = -inset.top。扣掉 inset 后顶部应回到 0，
    // 所以只在「本来就在顶部」时把 offset 归零；中段完全不动。
    if (table.contentOffset.y <= 0.5) {
        CGPoint trimmedOffset = table.contentOffset;
        trimmedOffset.y = 0;
        table.contentOffset = trimmedOffset;
    }
    NSNumber *previousTrim = [self.headerInsetTrims objectForKey:host];
    CGFloat restoreTop = previousTrim ? MAX(previousTrim.doubleValue, top) : top;
    [self.headerInsetTrims setObject:@(restoreTop) forKey:host];
    self.headerInsetFixes++;
    if (self.headerInsetFixes <= 3) {
        NSLog(@"[FlexPatch] 占位自愈：表头压平后扣掉预留的 contentInset.top %.1f"
               "（表头原高 %.1f）", top, originalHeight);
    }
}

/// 每轮扫描便宜地复核一次：宿主重新布局后会把高度写回来（VC 每次都按 banner
/// 比例重算），这时再压一次，避免「压一下、过两秒又冒出空白」的循环。
- (void)_reapplyHeaderCollapses {
    if (self.headerHosts.count == 0) return;
    NSArray<UIView *> *hosts = self.headerHosts.keyEnumerator.allObjects;
    for (UIView *host in hosts) {
        if (!host || host.window == nil) continue;
        if (host.frame.size.height > 0.5) [self _collapseHeaderHost:host];
        UIView *superview = host.superview;
        if ([superview isKindOfClass:[UITableView class]]) {
            NSNumber *original = [self.headerHosts objectForKey:host];
            [self _applyHeaderInsetTrimForHost:host table:(UITableView *)superview
                              originalHeight:original ? original.doubleValue : 0];
        }
    }
}

/// 1.9.13：把「记忆里的表头类」在重启 / 切页后新建的宿主补登记进来。
/// setFrame: 钩子只负责把高度压成 0；如果没有这一层，巡检看到 0 高会跳过，
/// headerHosts 里没有对象 → 持续约束和 contentInset.top 修剪都不会跑，
/// 用户看到的还是「先有一块空白，过一会儿才收掉」。
- (void)adoptFlatHeaderHost:(UIView *)host {
    if (!host || ![NSThread isMainThread]) return;
    if ([self.headerHosts objectForKey:host] != nil) return;
    UIView *superview = host.superview;
    if (![superview isKindOfClass:[UITableView class]]) return;

    NSString *hostClass = NSStringFromClass([host class]);
    CGFloat remembered = 0;
    NSNumber *storedHeight = gFlatHeaderHeights[hostClass];
    if (storedHeight) remembered = storedHeight.doubleValue;
    if (remembered <= 0.5) {
        // 没记住原高时，App 为这块表头预留的 contentInset.top 就是最好的原高线索；
        // 否则 adopt 会把它当成 22pt，随后 30~111pt 的 inset 会因为「超出原高」不敢扣。
        UITableView *owner = (UITableView *)superview;
        remembered = MAX(MAX(host.frame.size.height, owner.contentInset.top),
                         kHealerMinFloatingHostHeight);
    }

    [self.headerHosts setObject:@(remembered) forKey:host];
    self.headerSpaceCollapsed++;
    [self.headerHiddenHosts addObject:host];
    if (!gFlatHeaderHosts) gFlatHeaderHosts = [NSHashTable weakObjectsHashTable];
    [gFlatHeaderHosts addObject:host];
    NSNumber *clipOriginal = [self.headerClipOriginals objectForKey:host];
    if (clipOriginal == nil) {
        [self.headerClipOriginals setObject:@(host.clipsToBounds) forKey:host];
        if (!host.clipsToBounds) host.clipsToBounds = YES;
    }
    CGRect frame = host.frame;
    if (frame.size.height > 0.5) {
        frame.size.height = 0;
        host.frame = frame;
        gHealerFrameGuardHits++;
    }
    UITableView *table = (UITableView *)superview;
    [table setNeedsLayout];
    NSLog(@"[FlexPatch] 占位自愈：%@ 是记忆里的表头容器（原高 %.1f），重启/切页后立即压实",
          hostClass, remembered);

    // adopt 已经在主队列的下一轮执行（不在 layout 事务里），这里可以同步扣 inset：
    // 少等一个 runloop，切页 / 重启时那块 30~111pt 的空白就更不容易被看到。
    @try {
        [self _applyHeaderInsetTrimForHost:host table:table originalHeight:remembered];
    } @catch (__unused NSException *exception) {
        // 纯收尾链路，异常只放弃本轮。
    }
}

/// 1.9.6：表头 / 表尾「巡检」——不依赖隐藏通知来源。
///
/// 1.9.4 的通道只挂在 noteHiddenContent…/noteRuleHiddenContent… 这两条通知上。
/// 但实测这块 banner（雪球 SNBRecommendBannerView，111.5pt，表顶）最常见的隐藏来源
/// 是 FLEXingFeedAdHider：它只写 hidden，不通知 F6。于是「视图藏了、表头高度还在」
/// 这一状态没有任何人收尾 —— 用户看到的就是顶上留一百多 pt（压过一半时约 30pt）
/// 的空白，直到下拉刷新重建表才「自己消失」。
///
/// 所以这里在已收集的列表上补一次巡检：
///   * 槽位（tableHeaderView / tableFooterView）→ 走 _collapseHeaderHost:（重新赋值让表重算）；
///   * 表直接子视图里的非槽位大块容器（App 直接 addSubview 的 banner）→ 同一个函数，
///     但只在它自己已经不可见时才压（见 _collapseHeaderHost: 里的门槛）。
/// 每轮成本 = 每个可见表 ≤ 2 次槽位检查 + ≤24 个子视图的 hidden 判定，不做子树走查。
- (NSUInteger)_sweepTableHeaderHostsInContainers:(NSArray<UIScrollView *> *)containers {
    if (containers.count == 0) return 0;
    NSUInteger touched = 0;
    for (UIScrollView *container in containers) {
        if (![container isKindOfClass:[UITableView class]]) continue;
        if (container.window == nil) continue;
        UITableView *table = (UITableView *)container;

        UIView *header = table.tableHeaderView;
        if (header && [self _collapseHeaderHost:header]) touched++;
        UIView *footer = table.tableFooterView;
        if (footer && footer != header && [self _collapseHeaderHost:footer]) touched++;

        // 非槽位：先按「够大 + 已不可见」筛，再交给 _collapseHeaderHost: 复核一次
        // （那里会再确认 superview 是表、高度还没归零）。
        NSArray<UIView *> *children = table.subviews;
        NSUInteger limit = MIN(children.count, (NSUInteger)24);
        for (NSUInteger i = 0; i < limit; i++) {
            UIView *child = children[i];
            if (child == header || child == footer) continue;
            // 1.9.13：重启后 setFrame: 钩子已经把「记忆里的表头类」压成 0，
            // 巡检看到 0 高会直接跳过，导致 headerHosts / inset 修剪没人接手。
            // 这里把对象补登记进来，让持续约束与 inset 修剪继续生效。
            if (child.frame.size.height <= 0.5) {
                if (FLEXingHealerHostShouldStayFlat(child)) {
                    [self _collapseHeaderHost:child];
                }
                continue;
            }
            if (child.frame.size.height <= kHealerMinFloatingHostHeight) continue;
            if (FLEXingHealerViewIsRefreshHost(child)) continue;
            if (!FLEXingHealerViewInvisible(child)) continue;
            if ([self _collapseHeaderHost:child]) touched++;
        }
    }
    return touched;
}

/// 停机 / 关开关时把表头高度还回去：改过宿主状态就必须有人收尾。
- (void)_restoreHeaderCollapses {
    if (self.headerHosts.count == 0) return;
    NSArray<UIView *> *hosts = self.headerHosts.keyEnumerator.allObjects;
    for (UIView *host in hosts) {
        [self _restoreHeaderHost:host];
    }
    [self.headerHosts removeAllObjects];
    [self.headerHiddenHosts removeAllObjects];
    [self.headerInsetTrims removeAllObjects];
}

/// 1.9.6：把「被我们压平过」的单个宿主还原成压平前的高度。
/// 两处会用到：
///   * 停机 / 关开关（_restoreHeaderCollapses）；
///   * 压平之后宿主又长回了可见内容（App 重新显示 banner）—— 不还回去的话
///     clipsToBounds 会一直把新内容裁掉，表现为「这块区域永久空白」。
- (void)_restoreHeaderHost:(UIView *)host {
    if (!host) return;
    // 1.9.11：先解除 frame 约束再还高度 —— 顺序反了会被钩子立刻重新压成 0。
    [gFlatHeaderHosts removeObject:host];
    NSNumber *original = [self.headerHosts objectForKey:host];
    if (original == nil) return;
    [self.headerHosts removeObjectForKey:host];
    [self.headerHiddenHosts removeObject:host];
    UIView *superview = host.superview;
    UITableView *table = [superview isKindOfClass:[UITableView class]]
                       ? (UITableView *)superview : nil;
    CGFloat height = original.doubleValue;
    // 1.9.5：先把裁切还回去，再还高度（顺序反了会闪一帧被裁的内容）。
    NSNumber *clipOriginal = [self.headerClipOriginals objectForKey:host];
    if (clipOriginal) {
        host.clipsToBounds = clipOriginal.boolValue;
        [self.headerClipOriginals removeObjectForKey:host];
    }
    // 1.9.6：扣掉过的 contentInset.top 一并加回去，并把 offset 还原同样的量。
    NSNumber *insetTrim = [self.headerInsetTrims objectForKey:host];
    if (insetTrim && table) {
        UIEdgeInsets insets = table.contentInset;
        insets.top += insetTrim.doubleValue;
        table.contentInset = insets;
        CGPoint restored = table.contentOffset;
        restored.y -= insetTrim.doubleValue;    // 与扣掉时相反（见 _collapseHeaderHost:）
        table.contentOffset = restored;
    }
    [self.headerInsetTrims removeObjectForKey:host];

    if (fabs(host.frame.size.height - height) <= 0.5) {
        if (table) [table setNeedsLayout];
        return;
    }
    CGRect frame = host.frame;
    frame.size.height = height;
    host.frame = frame;
    if (table) {
        if (table.tableHeaderView == host) {
            table.tableHeaderView = host;
        } else if (table.tableFooterView == host) {
            table.tableFooterView = host;
        }
        [table setNeedsLayout];
    }
    self.headerSpaceRestored++;
}

- (void)_trackCell:(id)cell inCollectionView:(UICollectionView *)collectionView {
    [self _trackCell:cell inCollectionView:collectionView forceCollapse:NO];
}

- (void)_trackCell:(id)cell
    inCollectionView:(UICollectionView *)collectionView
      forceCollapse:(BOOL)forceCollapse {
    [self _trackCell:cell inCollectionView:collectionView
       forceCollapse:forceCollapse trusted:forceCollapse];
}

- (void)_trackCell:(id)cell
    inCollectionView:(UICollectionView *)collectionView
      forceCollapse:(BOOL)forceCollapse
            trusted:(BOOL)trusted {
    if (![cell isKindOfClass:[UICollectionViewCell class]]) return;
    // cell 自己在自家规则里被 hidden 也算空白（那一行照样占位）；
    // 但藏在隐藏子树（例如轮播里自隐藏的横向列表）里的 cell 不算，否则会把
    // 一排看不见的小卡片记成「整行空白」。
    if (!FLEXingHealerChainVisible((UIView *)collectionView, YES)) return;
    if (!FLEXingHealerChainVisible((UIView *)cell, NO)) return;

    NSIndexPath *indexPath = [collectionView indexPathForCell:cell];
    if (!indexPath) return;

    // 1.9.10：推荐位 / 黑名单类不记账（连规则隐藏也不会让这一行被收）。
    // 「Recommend ≠ 广告」是硬约定：这一类里被规则藏掉的往往只是卡片里的一小块，
    // 整行收掉就是用户看到的「推荐只显示一部分」。
    NSString *trackedClass = NSStringFromClass([cell class]);
    if (FLEXingHealerClassNameIsRecommendCell(trackedClass) ||
        (FLEXingHealerClassIsAmbiguous(trackedClass) &&
         !FLEXingHealerClassIsTrustedAdCell(trackedClass) &&
         !FLEXingHealerCellClassNameLooksLikeAd(trackedClass))) {
        self.ambiguousSkips++;
        return;
    }

    UIView *view = (UIView *)cell;
    CGFloat height = view.bounds.size.height;
    NSNumber *key = FLEXingHealerRowKey(indexPath);
    // 唯一准入闸门：受保护的行不但不收，还要把旧版本可能留下的记录撤掉。
    if (FLEXingHealerRowIsProtected(collectionView, height, cell)) {
        [self _dropRowForKey:key inCollectionView:collectionView];
        return;
    }
    // 1.7.30：正在加载（骨架屏 / 转圈 / 下拉刷新）的行绝不收，之前误记的还要撤掉。
    if (FLEXingHealerCellLooksLoading(cell)) {
        self.loadingSkips++;
        [self _dropRowForKey:key inCollectionView:collectionView];
        return;
    }
    BOOL contentInvisible = FLEXingHealerCellContentInvisible(cell);

    // 内容看得见：这已经不是空白行，撤销记录（包括我们自己收成 0.01 的行）。
    // 先看一眼这个列表有没有记录，绝大多数正常行连锁都不用进。
    if (!contentInvisible) {
        // 例外：看得见的只有广告本身（规则藏掉的广告被宿主重新显示 / 换素材）。
        // 此时撤销记录 = 刚收掉的空白立刻回来，下一轮再收，肉眼就是反复闪。
        // 已确认的行继续坍陷（广告本就不该显示），只刷新存活时间。
        if (FLEXingHealerCellHasVisibleAdSignal(cell) &&
            [self _touchConfirmedRowForKey:key inContainer:collectionView]) {
            return;
        }
        [gStateLock lock];
        FLEXingHealerContainerState *existing = [gContainerStates objectForKey:collectionView];
        BOOL hasRows = (existing.rows.count > 0);
        [gStateLock unlock];
        if (hasRows) [self _dropRowForKey:key inCollectionView:collectionView];
        return;
    }
    // 高度已经很小且内容仍不可见：本来就被收掉了，保持现状，不要重复记账。
    // 但要刷新 lastSeen，否则稳态的空白行会在 TTL 到期后被当成僵尸记录作废，
    // 出现「收掉 → 45s 后自己弹回来 → 再收」的周期跳动。
    if (height < kHealerMinHeight) {
        [gStateLock lock];
        FLEXingHealerContainerState *collapsedState =
            [gContainerStates objectForKey:collectionView];
        FLEXingHealerBlankRow *collapsedRow = collapsedState.rows[key];
        if (collapsedRow) collapsedRow.lastSeen = CFAbsoluteTimeGetCurrent();
        [gStateLock unlock];
        return;
    }

    NSString *className = NSStringFromClass([view class]);
    BOOL knownClass = [gKnownBlankClasses containsObject:className];
    // 在锁外读：判据要遍历子树，可能触发 App 的懒加载/布局；持锁期间绝不碰 UIKit。
    // forceCollapse：调用方（规则 / 兜底隐藏）刚刚亲手把这一行的内容藏掉，属于确定性
    // 信号，不必再等 3 轮扫描确认，否则滚动到这块空白时用户会先看到 1.8s 的空档。
    // trusted（1.9.3）：同一件事，但来自「规则亲自隐藏」这条入口，语义更硬。
    BOOL hiddenAdSignal = forceCollapse || trusted ||
                          FLEXingHealerCellHasHiddenAdSignal(cell) ||
                          FLEXingHealerClassIsTrustedAdCell(className) ||
                          FLEXingHealerCellClassNameLooksLikeAd(className);
    // 1.9.11：与 _probeCell: 同口径的唯一准入闸。
    // 没有「规则亲手隐藏」或「看到被藏的广告子视图」，就绝不建/续行记录。
    // 「整行看不见内容」只能证明内容还没到，不能证明这是广告留下的占位。
    if (!hiddenAdSignal) {
        self.signalOnlySkips++;
        [self _dropRowForKey:key inCollectionView:collectionView];
        return;
    }

    BOOL reachedThreshold = NO;
    BOOL needsHook = NO;
    BOOL announce = NO;
    BOOL needsInvalidate = NO;
    BOOL needsBurst = NO;      // 1.9.3：还有未确认的行 → 临时切 0.15s 快扫
    BOOL trustedHit = NO;      // 1.9.3：规则隐藏直通确认（诊断）
    BOOL needClip = NO;        // 1.9.5：确认要收 → 裁住 contentView，防越界叠加

    // 1.9.5：这一格刚从漂移里撤销过 → 等宿主结构定下来再谈重建（见 kHealerDriftCooldown）。
    if ([self _rowInDriftCooldown:key container:collectionView]) {
        self.driftCooldownSkips++;
        return;
    }

    [gStateLock lock];
    FLEXingHealerContainerState *state = [gContainerStates objectForKey:collectionView];
    if (!state) {
        // 正常情况下 _tick 已为每个 collection 建好状态并写好数据快照；
        // 这里只兜底建个空壳（锁里不调 UIKit），下一轮 tick 会补上快照。
        state = [FLEXingHealerContainerState new];
        [gContainerStates setObject:state forKey:collectionView];
    }
    FLEXingHealerBlankRow *row = state.rows[key];
    if (row && row.cellClassName.length > 0) {
        if ([row.cellClassName isEqualToString:className]) {
            row.suspectCount = 0;
        } else {
            // 1.9.5：与表格侧对称 —— 一帧不符只是重排窗口里的假象，
            // 连续两轮不符才撤销，否则会形成「收 → 展 → 收」的多轮反复。
            row.suspectCount += 1;
            if (row.suspectCount < kHealerDriftSuspectTicks) {
                row.lastSeen = CFAbsoluteTimeGetCurrent();
                [gStateLock unlock];
                return;
            }
            row.suspectCount = 0;
            FLEXingHealerBlankRow *droppedRow = row;
            [state.rows removeObjectForKey:key];
            [gStateLock unlock];
            [self _restoreClipForRow:droppedRow];
            [self _markDriftCooldown:key container:collectionView];
            self.driftedRecordResets++;
            [self _requestInvalidate:collectionView minInterval:0.2];
            return;
        }
    }
    if (!row) {
        // 1.7.30 单容器坍陷上限：广告位再多也不会在同一个列表里连着收十几行。
        // 到了上限还在命中「空白」，说明判据已经把正常内容（骨架屏残余、空状态、
        // 懒加载占位）当成广告位 —— 此时必须停手，否则越滚越收，宿主布局与分页
        // 记账越偏，最后整页崩掉。上限只挡「新行」，已收的行照常自动还原。
        NSUInteger confirmedRows = 0;
        for (FLEXingHealerBlankRow *existingRow in state.rows.allValues) {
            if (existingRow.confirms >= kHealerConfirmTicks) confirmedRows++;
        }
        if (confirmedRows >= (NSUInteger)kHealerMaxConfirmedRowsPerContainer) {
            [gStateLock unlock];
            self.rowLimitHits++;
            return;
        }
        row = [FLEXingHealerBlankRow new];
        // 1.9.9：把「记账时看到过被藏的广告子视图」随记录存下来。
        // 有它 = 真广告位，内容复现也不撤销（内部残留的「推广」标签不该让广告复活）。
        row.adSignal = hiddenAdSignal;
        // 藏掉的是广告类子视图：确定性信号，直接到阈值，第一轮就收掉这一行。
        // 否则（内容还没加载、骨架屏、纯空壳）仍按确认次数走，避免误收真实内容。
        if (hiddenAdSignal) {
            row.confirms = kHealerConfirmTicks;
        } else if ([gPersistedBlankClasses containsObject:className]) {
            // 1.9.7 记忆命中：这个类上次启动就被确认过空白，本次判空也成立。
            // 1.9.8：同样改为「阈值 − 1」—— 记忆省的是重复确认，不是取消观察。
            // 首帧的 cell 常常还没装入内容（高度也还是上一行的缓存值），
            // 零观察坍陷会把刚渲染的内容一起裁掉。
            row.confirms = MAX(1, kHealerConfirmTicks - 1);
        } else {
            // 已知空白类（本次运行内确认过）：2 次就够，减少「数据刷新后空白重现」的空窗。
            row.confirms = knownClass ? kHealerKnownClassConfirmTicks : 1;
        }
        state.rows[key] = row;
    } else {
        row.confirms += 1;
    }
    row.cellClassName = className;
    row.height = height;
    row.lastSeen = CFAbsoluteTimeGetCurrent();
    row.protectedRow = NO;   // 能走到这里说明已经过了唯一准入闸门

    if (row.confirms == kHealerConfirmTicks) {
        reachedThreshold = YES;
        announce = YES;
    }
    // 首次到阈值就把尺寸来源接管掉。之后每隔 10 轮（约 6s）复查一次：
    //  * 上次没装成（delegate 当时还没赋值）→ 重试；
    //  * 中途换了 delegate / 数据源 → 重新装到新类上，不让接管悄悄失效。
    if (row.confirms >= kHealerConfirmTicks &&
        (announce || self.tickCount % 10 == 0)) {
        needsHook = YES;
    }
    if (row.confirms < kHealerConfirmTicks) needsBurst = YES;
    if (trusted && row.confirms >= kHealerConfirmTicks) trustedHit = YES;
    if (row.confirms >= kHealerConfirmTicks && row.clippedView == nil) needClip = YES;
    [gStateLock unlock];

    if (needsBurst) [self _armFastBurst];
    if (trustedHit) self.trustedRuleConfirms++;
    // 1.9.5：收行前裁住 contentView，避免 0.01 高度下内容画到相邻行（叠加）。
    if (needClip) [self _applyClipForRow:row cell:cell];

    if (reachedThreshold) {
        [gKnownBlankClasses addObject:className];
        // 1.9.7：写进跨启动记忆（后台队列写盘，热路径不碰 I/O）。
        FLEXingHealerMemoryNoteBlankClass(self.bundleIdentifier, className);
    }
    if (needsHook && !announce &&
        [self _sizeSourceCoversCollectionView:collectionView]) {
        needsHook = NO;   // 当前的 delegate / datasource 已经在钩子里，不重复装
    }
    if (needsHook) {
        if ([self _installSizeSourceHookForCollectionView:collectionView]) {
            needsInvalidate = YES;
            if (announce) {
                NSLog(@"[FlexPatch] 占位自愈：%@[%ld-%ld] 固定尺寸布局，已在尺寸来源接管（%@）",
                      NSStringFromClass([collectionView class]),
                      (long)indexPath.section, (long)indexPath.item, className);
            }
        } else if (announce) {
            NSLog(@"[FlexPatch] 占位自愈：%@ 找不到可 hook 的尺寸来源（delegate/datasource 都不实现 %@），该行无法收掉",
                  NSStringFromClass([collectionView class]),
                  NSStringFromSelector(kFLEXingHealerSizeForItemSEL));
        }
    }
    if (needsInvalidate) {
        // 1.9.3：0.35 → 0.2。重排窗口仍然受行高身份指纹（0.5s）与坍陷行类名复核保护，
        // 缩短的只是「确认之后到真正重排」的那一段，用户少看 0.15s 空白。
        [self _requestInvalidate:collectionView minInterval:0.2];
    }
}

#pragma mark 通道 4：表格行记录 / 行高来源

/// 与 collection 的快照校验对称：分区数 / 行数一变，按 indexPath 记的行记录就不可信。
- (void)_validateTableSnapshot:(UITableView *)tableView {
    if (!tableView) return;
    [gStateLock lock];
    FLEXingHealerContainerState *state = [gContainerStates objectForKey:tableView];
    BOOL known = (state != nil);
    BOOL hasRows = (state.rows.count > 0);
    [gStateLock unlock];
    if (known && !hasRows) return;

    NSInteger sections = (NSInteger)[tableView numberOfSections];
    if (sections < 0) sections = 0;
    // 瞬时空快照（reloadData / 数据源重建 / 切页中间态）不代表「这些行没了」。
    // 此时清空记录会把所有已收掉的行一次性还原，数据回来后又要重新收 ——
    // 表现就是「空白收回后又出现」。跳过这一轮，等非空快照再校验。
    if (sections == 0 && hasRows) return;
    NSMutableArray<NSNumber *> *counts =
        [NSMutableArray arrayWithCapacity:(NSUInteger)sections];
    for (NSInteger section = 0; section < sections; section++) {
        [counts addObject:@([tableView numberOfRowsInSection:section])];
    }

    NSUInteger dropped = 0;
    NSMutableArray<FLEXingHealerBlankRow *> *deadRows = [NSMutableArray array];
    [gStateLock lock];
    state = [gContainerStates objectForKey:tableView];
    if (!state) {
        state = [FLEXingHealerContainerState new];
        state.sections = sections;
        state.itemCounts = counts;
        state.lastValidated = CFAbsoluteTimeGetCurrent();
        [gContainerStates setObject:state forKey:tableView];
    } else if (state.rows.count > 0) {
        NSMutableArray<NSNumber *> *deadKeys = [NSMutableArray array];
        for (NSNumber *key in state.rows) {
            NSUInteger raw = key.unsignedIntegerValue;
            NSInteger section = (NSInteger)(raw >> 20);
            NSInteger row = (NSInteger)(raw & 0xFFFFF);
            if (section < 0 || section >= sections ||
                section >= (NSInteger)state.itemCounts.count) {
                [deadKeys addObject:key];
                continue;
            }
            NSInteger newCount = counts[(NSUInteger)section].integerValue;
            // 只删「新下标已经越界」的记录。条目变少（列表裁掉屏幕外的旧行 /
            // 分页窗口收缩）时，仍在范围内的下标对应的还是同一批行；
            // 之前一看到 newCount < oldCount 就整批删，等于每次裁剪都把
            // 已收掉的空白行全部还原 —— 用户看到的就是「收回后又出现」。
            if (row < 0 || row >= newCount) [deadKeys addObject:key];
        }
        dropped = deadKeys.count;
        // 1.9.5：作废记录前把它的裁剪还回去（否则那条 cell 会一直被裁着）。
        for (NSNumber *deadKey in deadKeys) {
            FLEXingHealerBlankRow *deadRow = state.rows[deadKey];
            if (deadRow) [deadRows addObject:deadRow];
        }
        [state.rows removeObjectsForKeys:deadKeys];
        state.sections = sections;
        state.itemCounts = counts;
        state.lastValidated = CFAbsoluteTimeGetCurrent();
    } else {
        state.sections = sections;
        state.itemCounts = counts;
        state.lastValidated = CFAbsoluteTimeGetCurrent();
    }
    [gStateLock unlock];
    // 1.9.5：锁外还裁剪（UIKit 操作一律在锁外）。
    for (FLEXingHealerBlankRow *deadRow in deadRows) {
        [self _restoreClipForRow:deadRow];
    }
    if (dropped > 0) [self _requestInvalidate:tableView minInterval:0.35];
}

- (BOOL)_heightSourceCoversTableView:(UITableView *)tableView {
    if (!tableView || !gHeightSourceRecords) return NO;
    NSMutableArray *targets = [NSMutableArray array];
    id delegate = tableView.delegate;
    id dataSource = tableView.dataSource;
    if (delegate) [targets addObject:delegate];
    if (dataSource && dataSource != delegate) [targets addObject:dataSource];
    for (id target in targets) {
        if (![target respondsToSelector:kFLEXingHealerHeightForRowSEL]) continue;
        Class cursor = [target class];
        NSInteger guard = 0;
        [gStateLock lock];
        BOOL found = NO;
        while (cursor && guard++ < 4) {
            if (gHeightSourceRecords[@((uintptr_t)cursor)]) { found = YES; break; }
            cursor = class_getSuperclass(cursor);
        }
        [gStateLock unlock];
        if (found) return YES;
    }
    return NO;
}

- (BOOL)_installHeightSourceForTableView:(UITableView *)tableView {
    if (!tableView) return NO;
    NSMutableArray *targets = [NSMutableArray array];
    id delegate = tableView.delegate;
    id dataSource = tableView.dataSource;
    if (delegate) [targets addObject:delegate];
    if (dataSource && dataSource != delegate) [targets addObject:dataSource];

    BOOL installed = NO;
    for (id target in targets) {
        if (![target respondsToSelector:kFLEXingHealerHeightForRowSEL]) continue;
        Class cls = [target class];
        NSString *clsName = NSStringFromClass(cls);
        // 系统类（含 _UI 私有类）不装：语义没把握，宁可放过这一行。
        if ([clsName hasPrefix:@"UI"] || [clsName hasPrefix:@"_UI"]) continue;
        if (FLEXingHealerInstallHeightSourceForClass(cls)) {
            installed = YES;
            [self.sizeSourceClasses addObject:clsName];
        }
    }
    return installed;
}

- (void)_trackTableCell:(id)cell inTableView:(UITableView *)tableView {
    [self _trackTableCell:cell inTableView:tableView forceCollapse:NO];
}

/// 表格侧的「按 (tableView 实例, indexPath) 记账」。cell 被 hidden 后行高仍由
/// delegate 决定，只有接管 heightForRowAtIndexPath: 才能真正把这一行收掉。
- (void)_trackTableCell:(id)cell
            inTableView:(UITableView *)tableView
          forceCollapse:(BOOL)forceCollapse {
    [self _trackTableCell:cell inTableView:tableView
            forceCollapse:forceCollapse trusted:forceCollapse];
}

- (void)_trackTableCell:(id)cell
            inTableView:(UITableView *)tableView
          forceCollapse:(BOOL)forceCollapse
                trusted:(BOOL)trusted {
    if (!tableView || ![cell isKindOfClass:[UITableViewCell class]]) return;
    if (!FLEXingHealerChainVisible(tableView, YES)) return;
    if (!FLEXingHealerChainVisible((UIView *)cell, NO)) return;

    NSIndexPath *indexPath = [tableView indexPathForCell:(UITableViewCell *)cell];
    if (!indexPath) return;

    // 1.9.10：与 collection 侧同一道闸（推荐位 / 黑名单类不记账）。
    NSString *trackedClass = NSStringFromClass([(UIView *)cell class]);
    if (FLEXingHealerClassNameIsRecommendCell(trackedClass) ||
        (FLEXingHealerClassIsAmbiguous(trackedClass) &&
         !FLEXingHealerClassIsTrustedAdCell(trackedClass) &&
         !FLEXingHealerCellClassNameLooksLikeAd(trackedClass))) {
        self.ambiguousSkips++;
        return;
    }

    UIView *view = (UIView *)cell;
    CGFloat height = view.bounds.size.height;
    NSNumber *key = FLEXingHealerRowKey(indexPath);
    if (FLEXingHealerRowIsProtected(tableView, height, cell)) {
        [self _dropRowForKey:key inCollectionView:tableView];
        return;
    }
    // 1.7.30：表格侧同样豁免「正在加载」的行（下拉刷新、骨架 cell、转圈行）。
    if (FLEXingHealerCellLooksLoading(cell)) {
        self.loadingSkips++;
        [self _dropRowForKey:key inCollectionView:tableView];
        return;
    }
    BOOL contentInvisible = FLEXingHealerCellContentInvisible(cell);
    if (!contentInvisible) {
        // 与 collection 侧对称：只有广告重新可见不算「内容回来了」，
        // 已确认的坍陷保留，避免「收回 → 再出现」反复闪。
        if (FLEXingHealerCellHasVisibleAdSignal(cell) &&
            [self _touchConfirmedRowForKey:key inContainer:tableView]) {
            return;
        }
        [self _dropRowForKey:key inCollectionView:tableView];
        return;
    }
    // 已被收掉的行：维持 lastSeen，避免 TTL 到期后出现周期性弹回。
    if (height < kHealerMinHeight) {
        [gStateLock lock];
        FLEXingHealerContainerState *collapsedState =
            [gContainerStates objectForKey:tableView];
        FLEXingHealerBlankRow *collapsedRow = collapsedState.rows[key];
        if (collapsedRow) collapsedRow.lastSeen = CFAbsoluteTimeGetCurrent();
        [gStateLock unlock];
        return;
    }

    // 首次登记前补一次数据快照：RowIsBlank 需要用它校验下标，缺了会当成「不空」。
    [gStateLock lock];
    FLEXingHealerContainerState *pre = [gContainerStates objectForKey:tableView];
    BOOL needSnapshot = (pre == nil || pre.itemCounts.count == 0);
    [gStateLock unlock];
    if (needSnapshot) [self _prepareContainerSnapshot:tableView];

    NSString *className = NSStringFromClass([view class]);
    BOOL knownClass = [gKnownBlankClasses containsObject:className];
    // trusted（1.9.3）：规则亲自隐藏 → honest 的确定性信号，不必等 2 轮观察。
    BOOL hiddenAdSignal = forceCollapse || trusted ||
                          FLEXingHealerCellHasHiddenAdSignal(cell) ||
                          FLEXingHealerClassIsTrustedAdCell(className) ||
                          FLEXingHealerCellClassNameLooksLikeAd(className);
    // 1.9.11：与 collection 侧、_probeCell: 三处同口径的唯一准入闸。
    if (!hiddenAdSignal) {
        self.signalOnlySkips++;
        [self _dropRowForKey:key inCollectionView:tableView];
        return;
    }
    BOOL announce = NO;
    BOOL needsHook = NO;
    BOOL needsInvalidate = NO;
    BOOL needsBurst = NO;      // 1.9.3：还有未确认的行 → 临时切 0.15s 快扫
    BOOL trustedHit = NO;
    BOOL needClip = NO;
    FLEXingHealerBlankRow *droppedRow = nil;

    // 1.9.5：这一格刚从漂移里撤销过 → 等宿主结构定下来再谈重建。
    if ([self _rowInDriftCooldown:key container:tableView]) {
        self.driftCooldownSkips++;
        return;
    }

    [gStateLock lock];
    FLEXingHealerContainerState *state = [gContainerStates objectForKey:tableView];
    if (!state) {
        state = [FLEXingHealerContainerState new];
        [gContainerStates setObject:state forKey:tableView];
    }
    FLEXingHealerBlankRow *row = state.rows[key];
    if (row && row.cellClassName.length > 0) {
        if ([row.cellClassName isEqualToString:className]) {
            row.suspectCount = 0;   // 假的漂移，计数清零
        } else {
            // 与 collection 侧对称：单帧不符不撤销（见 kHealerDriftSuspectTicks 注释）。
            row.suspectCount += 1;
            if (row.suspectCount < kHealerDriftSuspectTicks) {
                row.lastSeen = CFAbsoluteTimeGetCurrent();
                [gStateLock unlock];
                // 让表重问高度：suspect 标记使身份指纹生效，行高立刻回正（同 collection 侧）。
                [self _requestInvalidate:tableView minInterval:0.2];
                return;
            }
            // 连续两轮不符 → 判定 indexPath 真漂移，撤销并进入冷却。
            row.suspectCount = 0;
            droppedRow = row;
            [state.rows removeObjectForKey:key];
            [gStateLock unlock];
            [self _restoreClipForRow:droppedRow];
            [self _markDriftCooldown:key container:tableView];
            self.driftedRecordResets++;
            [self _requestInvalidate:tableView minInterval:0.2];
            return;
        }
    }
    if (!row) {
        // 与 collection 侧对称的单容器上限（见 _trackCell）。
        NSUInteger confirmedRows = 0;
        for (FLEXingHealerBlankRow *existingRow in state.rows.allValues) {
            if (existingRow.confirms >= kHealerConfirmTicks) confirmedRows++;
        }
        if (confirmedRows >= (NSUInteger)kHealerMaxConfirmedRowsPerContainer) {
            [gStateLock unlock];
            self.rowLimitHits++;
            return;
        }
        row = [FLEXingHealerBlankRow new];
        // 1.9.9：同上（collection 侧），把广告信号随记录存下来。
        row.adSignal = hiddenAdSignal;
        // 1.9.7 记忆命中：这个类上次启动被确认过空白，本次判空也成立。
        // 1.9.8：不再「零观察直接收」——首帧的 cell 常常还没把内容装进去
        // （自动行高缓存里是上一行的旧高度），0 次观察就坍陷会把刚开始渲染的
        // 真实内容一起裁掉（雪球推荐卡只露一条就是这么来的）。记忆现在只把
        // 确认次数压到「阈值 − 1」，也就是**再观察一轮**才收；冷启动最多多花
        // 一个 tick（快扫阶段 0.15~0.2s），但不会再冤枉首帧的空壳。
        if (hiddenAdSignal || [gPersistedBlankClasses containsObject:className]) {
            row.confirms = hiddenAdSignal ? kHealerConfirmTicks
                                          : MAX(1, kHealerConfirmTicks - 1);
        } else {
            row.confirms = knownClass ? kHealerKnownClassConfirmTicks : 1;
        }
        state.rows[key] = row;
    } else {
        row.confirms += 1;
    }
    row.cellClassName = className;
    row.height = height;
    row.lastSeen = CFAbsoluteTimeGetCurrent();
    row.protectedRow = NO;   // 能走到这里说明已经过了唯一准入闸门
    if (row.confirms == kHealerConfirmTicks) announce = YES;
    if (row.confirms >= kHealerConfirmTicks && (announce || self.tickCount % 10 == 0)) {
        needsHook = YES;
    }
    if (row.confirms < kHealerConfirmTicks) needsBurst = YES;
    if (trusted && row.confirms >= kHealerConfirmTicks) trustedHit = YES;
    if (row.confirms >= kHealerConfirmTicks && row.clippedView == nil) needClip = YES;
    [gStateLock unlock];

    if (needsBurst) [self _armFastBurst];
    if (trustedHit) self.trustedRuleConfirms++;
    // 1.9.5：确认要收这一行 → 先裁住 contentView。行高变成 0.01 之后，
    // 未裁剪的内容会画到下一行上（雪球推荐卡糊在状态卡上就是这个）。
    if (needClip) [self _applyClipForRow:row cell:cell];

    if (announce) {
        [gKnownBlankClasses addObject:className];
        FLEXingHealerMemoryNoteBlankClass(self.bundleIdentifier, className);
    }
    if (needsHook && !announce && [self _heightSourceCoversTableView:tableView]) {
        needsHook = NO;
    }
    if (needsHook) {
        if ([self _installHeightSourceForTableView:tableView]) {
            needsInvalidate = YES;
            if (announce) {
                NSLog(@"[FlexPatch] 占位自愈：%@[%ld-%ld] 表格行高由 delegate 决定，已接管 %@（%@）",
                      NSStringFromClass([tableView class]), (long)indexPath.section,
                      (long)indexPath.row, NSStringFromSelector(kFLEXingHealerHeightForRowSEL),
                      className);
            }
        } else if (announce) {
            NSLog(@"[FlexPatch] 占位自愈：%@ 的 delegate 不实现 %@，该表格行无法收掉",
                  NSStringFromClass([tableView class]),
                  NSStringFromSelector(kFLEXingHealerHeightForRowSEL));
        }
    }
    if (needsInvalidate) [self _requestInvalidate:tableView minInterval:0.2];
}

/// 刷新一条「已确认空白」记录的存活时间，返回它是否已确认。
/// 用于「内容只是广告回闪 / 广告重新可见」这类**不该撤销**的情形：既不删记录，
/// 也不让它在 45s 后因为没被扫描到而过期弹回。
- (BOOL)_touchConfirmedRowForKey:(NSNumber *)key inContainer:(UIScrollView *)container {
    if (!key || !container) return NO;
    BOOL confirmed = NO;
    [gStateLock lock];
    FLEXingHealerContainerState *state = [gContainerStates objectForKey:container];
    FLEXingHealerBlankRow *row = state.rows[key];
    confirmed = (row != nil && row.confirms >= kHealerConfirmTicks);
    if (confirmed) row.lastSeen = CFAbsoluteTimeGetCurrent();
    [gStateLock unlock];
    return confirmed;
}

- (void)_pruneExpiredRows {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSMutableArray<FLEXingHealerBlankRow *> *dead = [NSMutableArray array];
    [gStateLock lock];
    for (UIScrollView *container in gContainerStates.keyEnumerator) {
        FLEXingHealerContainerState *state = [gContainerStates objectForKey:container];
        if (!state || state.rows.count == 0) continue;
        NSMutableArray<NSNumber *> *deadKeys = nil;
        for (NSNumber *key in state.rows) {
            FLEXingHealerBlankRow *row = state.rows[key];
            if (!row) continue;
            if (now - row.lastSeen <= kHealerRowTTL) continue;
            if (!deadKeys) deadKeys = [NSMutableArray array];
            [deadKeys addObject:key];
            [dead addObject:row];
        }
        if (deadKeys.count > 0) [state.rows removeObjectsForKeys:deadKeys];
    }
    [gStateLock unlock];
    // 1.9.5：过期记录对应的 cell 可能还带着坍陷期间的裁剪 —— 必须还回去，
    // 否则它被复用成正常行时会一直裁着内容（门禁原则②：改过宿主状态必须有人收尾）。
    for (FLEXingHealerBlankRow *row in dead) {
        [self _restoreClipForRow:row];
    }
}

- (void)_dropRowForKey:(NSNumber *)key inCollectionView:(UIScrollView *)collectionView {
    if (!key || !collectionView) return;
    BOOL removed = NO;
    BOOL wasConfirmed = NO;
    FLEXingHealerBlankRow *dropped = nil;
    [gStateLock lock];
    FLEXingHealerContainerState *state = [gContainerStates objectForKey:collectionView];
    if (state) {
        FLEXingHealerBlankRow *row = state.rows[key];
        if (row) {
            wasConfirmed = (row.confirms >= kHealerConfirmTicks);
            dropped = row;
            [state.rows removeObjectForKey:key];
            removed = YES;
        }
    }
    [gStateLock unlock];
    // 1.9.5：撤销记录 = 这一行要还原成正常高度，坍陷期间打的内容裁剪必须还回去。
    [self _restoreClipForRow:dropped];
    // 只有「已经被收掉」的行撤销时才需要重排；观察中的行删了不影响布局。
    if (removed && wasConfirmed) {
        [self _requestInvalidate:collectionView minInterval:0.2];
    }
}

/// 统一的重排入口：按列表实例去抖，并延后到下一个 runloop 执行。
/// 直接在扫描 / 尺寸回调里调用 invalidateLayout 会同步触发一次完整布局计算，
/// IGListCollectionViewLayout 更是整表重算 —— 一帧里被要求几次就是肉眼可见的卡顿。
- (void)_requestInvalidate:(UIScrollView *)collectionView minInterval:(NSTimeInterval)interval {
    if (!collectionView) return;
    // 1.7.30：唯一的重排入口，必须自己保证「主线程 + 容器还在窗口上」。
    // 之前只有表格分支检查 window，collection 分支和调用方（尤其是 stop /
    // 还原钩子这类可能从后台队列进来的路径）都没有 —— 那是在后台线程改 UIKit
    // 布局，属于同一类「布局记账被弄坏」的问题。统一收到这里，调用方不用再记。
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _requestInvalidate:collectionView minInterval:interval];
        });
        return;
    }
    if (collectionView.window == nil) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    [gStateLock lock];
    FLEXingHealerContainerState *state = [gContainerStates objectForKey:collectionView];
    BOOL allow = YES;
    if (state && interval > 0 && now - state.lastInvalidate < interval) allow = NO;
    if (state && allow) state.lastInvalidate = now;
    [gStateLock unlock];
    if (!allow) return;

    if ([collectionView isKindOfClass:[UICollectionView class]]) {
        UICollectionViewLayout *layout = ((UICollectionView *)collectionView).collectionViewLayout;
        if (!layout || ![layout respondsToSelector:@selector(invalidateLayout)]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [layout invalidateLayout];
        });
    } else if ([collectionView isKindOfClass:[UITableView class]]) {
        // 表格的行高来自 delegate 的 heightForRowAtIndexPath:，没有 invalidateLayout。
        // 一次「空更新」会让 tableView 重新逐行问高度，不重建 cell、不播动画。
        UITableView *tableView = (UITableView *)collectionView;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            // 页面已经被 pop / 窗口已摘掉时不要再动它；数据源正在批量更新期间
            // 空更新会抛 NSInternalInconsistencyException —— 自愈绝不能把宿主 App 弄崩。
            if (tableView.window == nil) return;
            // ─── 1.7.30：滚动中绝不做空更新 ────────────────────────────────
            // 「收掉空白 → 继续下滑就崩」的最短路径在这里：手指还在拖/惯性滑动时，
            // 宿主往往正在分页插入行（beginUpdates 还没 endUpdates），此刻我们插一次
            // 空更新，UIKit 的批量更新事务被搅乱 —— 轻则抛异常留下「更新进行中」的
            // 坏状态，重则后续任何插入都直接崩。停稳几帧之后再重排。
            if (tableView.isTracking || tableView.isDragging || tableView.isDecelerating) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [strongSelf _requestInvalidate:tableView minInterval:0];
                });
                return;
            }
            @try {
                // 标记重排窗口起点：这段时间内 heightForRow 里的行高身份指纹生效，
                // 挡住 indexPath 漂到相邻正常行造成的误收 / 内容叠加。
                gHealerLastTableInvalidateAt = CFAbsoluteTimeGetCurrent();
                [tableView beginUpdates];
                [tableView endUpdates];
            } @catch (__unused NSException *exception) {
                NSLog(@"[FlexPatch] 占位自愈：表格重排与宿主批量更新冲突，跳过本轮");
            }
        });
    }
}

/// 缓存里仍在某个窗口上的容器。页面被 pop 掉的列表 window 会变 nil，直接跳过，
/// 让下一轮重建把它们清出去。
- (NSArray<UIScrollView *> *)_liveCachedContainers {
    if (!self.containerCache) return @[];
    NSMutableArray<UIScrollView *> *live = [NSMutableArray array];
    for (UIScrollView *container in self.containerCache.allObjects) {
        if (!container || container.window == nil) continue;
        [live addObject:container];
        if (live.count >= kHealerMaxContainers) break;
    }
    return live;
}

/// 这个列表当前的 delegate / datasource 是否已经在我们的尺寸钩子里。
/// App 可能中途换 delegate（页面复用、数据源重建），只记一个「装过了」的布尔会在
/// 换人之后悄悄失效 —— 所以按当前对象再核一次类。
- (BOOL)_sizeSourceCoversCollectionView:(UICollectionView *)collectionView {
    if (!collectionView || !gSizeSourceRecords) return NO;
    NSMutableArray *targets = [NSMutableArray array];
    id delegate = collectionView.delegate;
    id dataSource = collectionView.dataSource;
    if (delegate) [targets addObject:delegate];
    if (dataSource && dataSource != delegate) [targets addObject:dataSource];

    for (id target in targets) {
        if (![target respondsToSelector:kFLEXingHealerSizeForItemSEL]) continue;
        Class cursor = [target class];
        NSInteger guard = 0;
        [gStateLock lock];
        BOOL found = NO;
        while (cursor && guard++ < 4) {
            if (gSizeSourceRecords[@((uintptr_t)cursor)]) {
                found = YES;
                break;
            }
            cursor = class_getSuperclass(cursor);
        }
        [gStateLock unlock];
        if (found) return YES;
    }
    return NO;
}

- (BOOL)_installSizeSourceHookForCollectionView:(UICollectionView *)collectionView {
    if (!collectionView) return NO;

    NSMutableArray *targets = [NSMutableArray array];
    id delegate = collectionView.delegate;
    id dataSource = collectionView.dataSource;
    if (delegate) [targets addObject:delegate];
    if (dataSource && dataSource != delegate) [targets addObject:dataSource];

    BOOL installed = NO;
    for (id target in targets) {
        if (![target respondsToSelector:kFLEXingHealerSizeForItemSEL]) continue;
        Class cls = [target class];
        // 系统类（含 _UI 私有类）不装：尺寸来源一旦是系统类，说明这条链路的语义
        // 我们没把握，宁可放过这一行，也不去改系统侧的返回值。
        NSString *clsName = NSStringFromClass(cls);
        if ([clsName hasPrefix:@"UI"] || [clsName hasPrefix:@"_UI"]) continue;
        if (FLEXingHealerInstallSizeSourceForClass(cls)) {
            installed = YES;
            [self.sizeSourceClasses addObject:clsName];
        }
    }

    [gStateLock lock];
    FLEXingHealerContainerState *state = [gContainerStates objectForKey:collectionView];
    if (state) state.sizeSourceHooked = installed;
    [gStateLock unlock];
    return installed;
}

#pragma mark 安装 / 还原钩子

- (BOOL)_installHooksForClass:(Class)cls className:(NSString *)className {
    if (!cls || className.length == 0) return NO;

    NSNumber *key = @((uintptr_t)cls);
    [gHealerRecordsLock lock];
    BOOL already = gHealerRecords[key] != nil;
    [gHealerRecordsLock unlock];
    if (already) return YES;

    // 先取 IMP 再进锁，避免在锁内调用可能重入的运行时函数。
    IMP origPCAttrs = NULL, origSize = NULL, origSizePrio = NULL;
    BOOL addedPCAttrs = NO, addedSize = NO, addedSizePrio = NO;

    BOOL okPCAttrs = FLEXingHealerInstallHook(cls,
        @selector(preferredLayoutAttributesFittingAttributes:),
        (IMP)FLEXingHealerPCAttrs, "@", &addedPCAttrs, &origPCAttrs);

    BOOL okSize = FLEXingHealerInstallHook(cls,
        @selector(systemLayoutSizeFittingSize:),
        (IMP)FLEXingHealerSize, "{CGSize", &addedSize, &origSize);

    BOOL okSizePrio = FLEXingHealerInstallHook(cls,
        @selector(systemLayoutSizeFittingSize:withHorizontalFittingPriority:verticalFittingPriority:),
        (IMP)FLEXingHealerSizePrio, "{CGSize", &addedSizePrio, &origSizePrio);

    if (!okPCAttrs && !okSize && !okSizePrio) return NO;

    FLEXingHealerHookRecord *record = [FLEXingHealerHookRecord new];
    record.cls = cls;
    record.origPCAttrs = okPCAttrs ? origPCAttrs : NULL;
    record.addedPCAttrs = addedPCAttrs;
    record.origSize = okSize ? origSize : NULL;
    record.addedSize = addedSize;
    record.origSizePrio = okSizePrio ? origSizePrio : NULL;
    record.addedSizePrio = addedSizePrio;

    [gHealerRecordsLock lock];
    gHealerRecords[key] = record;
    self.installedHookClasses = gHealerRecords.count;
    [gHealerRecordsLock unlock];
    return YES;
}

- (void)_revertAllHooks {
    // 顺序很关键：先取快照但**不清空映射**，逐个恢复 IMP，最后才清空。
    // 如果先清空再恢复，中间那几毫秒里钩子仍可能被调用，而映射已空 —— 钩子拿不到
    // 原始 IMP，只能绕过原实现直接返回，等于让布局拿到一个凭空捏造的尺寸。
    [gHealerRecordsLock lock];
    NSDictionary<NSNumber *, FLEXingHealerHookRecord *> *snapshot = [gHealerRecords copy];
    [gHealerRecordsLock unlock];

    // 注意：即使没有任何 cell 尺寸钩子（只走固定尺寸通道），也必须继续往下还原
    // 尺寸来源钩子，所以这里不能提前 return。
    for (FLEXingHealerHookRecord *record in snapshot.allValues) {
        Class cls = record.cls;
        if (!cls) continue;

        if (record.origPCAttrs) {
            SEL sel = @selector(preferredLayoutAttributesFittingAttributes:);
            if (record.addedPCAttrs) {
                Class superclass = class_getSuperclass(cls);
                Method inherited = superclass ? class_getInstanceMethod(superclass, sel) : NULL;
                if (inherited) {
                    class_replaceMethod(cls, sel, method_getImplementation(inherited),
                                        method_getTypeEncoding(inherited));
                }
            } else {
                Method own = FLEXingHealerOwnMethod(cls, sel);
                if (own) method_setImplementation(own, record.origPCAttrs);
            }
        }

        SEL sizeSel = @selector(systemLayoutSizeFittingSize:);
        if (record.origSize) {
            if (record.addedSize) {
                Class superclass = class_getSuperclass(cls);
                Method inherited = superclass ? class_getInstanceMethod(superclass, sizeSel) : NULL;
                if (inherited) {
                    class_replaceMethod(cls, sizeSel, method_getImplementation(inherited),
                                        method_getTypeEncoding(inherited));
                }
            } else {
                Method own = FLEXingHealerOwnMethod(cls, sizeSel);
                if (own) method_setImplementation(own, record.origSize);
            }
        }

        SEL prioSel = @selector(systemLayoutSizeFittingSize:withHorizontalFittingPriority:verticalFittingPriority:);
        if (record.origSizePrio) {
            if (record.addedSizePrio) {
                Class superclass = class_getSuperclass(cls);
                Method inherited = superclass ? class_getInstanceMethod(superclass, prioSel) : NULL;
                if (inherited) {
                    class_replaceMethod(cls, prioSel, method_getImplementation(inherited),
                                        method_getTypeEncoding(inherited));
                }
            } else {
                Method own = FLEXingHealerOwnMethod(cls, prioSel);
                if (own) method_setImplementation(own, record.origSizePrio);
            }
        }
    }

    // 全部恢复完成，才允许钩子查不到记录（此时方法已不是我们的钩子）。
    [gHealerRecordsLock lock];
    [gHealerRecords removeAllObjects];
    self.installedHookClasses = 0;
    [gHealerRecordsLock unlock];

    // 通道 3/4：先还原尺寸来源，再让用过的布局重排，把被收掉的行长回去。
    FLEXingHealerRevertSizeSourceHooks();
    FLEXingHealerRevertHeightSourceHooks();
    // 1.9.11：停机必须卸掉表头 frame 约束，否则被压平的 banner 永久回不来。
    FLEXingHealerRevertFrameGuards();
    [gStateLock lock];
    NSMutableArray<UIScrollView *> *containers = [NSMutableArray array];
    NSMutableArray<FLEXingHealerBlankRow *> *clippedRows = [NSMutableArray array];
    for (UIScrollView *container in gContainerStates.keyEnumerator) {
        FLEXingHealerContainerState *state = [gContainerStates objectForKey:container];
        if (!state) continue;
        // 1.9.5：坍陷期间给 contentView 打的裁剪属于「改过宿主状态」，停机必须还回去。
        [clippedRows addObjectsFromArray:state.rows.allValues];
        [state.rows removeAllObjects];
        state.sizeSourceHooked = NO;
        if (container) [containers addObject:container];
    }
    [gStateLock unlock];

    // ─── 1.7.30：恢复路径的所有 UIKit 动作必须回主线程，且走同一套护栏 ───────
    // stop 会被谁调用？规则热重载（后台串行队列，删光规则 / 关开关 / 进安全模式）、
    // 安装器零规则分支、用户改设置 —— 大部分不是主线程。原来的实现直接在这里
    // 对每个容器 beginUpdates/endUpdates：那是在后台线程改 UIKit 的批量更新事务，
    // 且容器可能已经离开窗口、宿主可能正在分页插入、滚动中也可能此刻被问到高度。
    // 这与「自愈收行把宿主弄崩」是同一类问题（同一个 _requestInvalidate 里的三条
    // 护栏，这条路径一条都没走），所以这里统一改道，不再自己调 UIKit。
    NSArray<UIScrollView *> *redo = [containers copy];
    NSArray<FLEXingHealerBlankRow *> *restoreClipRows = [clippedRows copy];
    void (^reflow)(void) = ^{
        // 先还裁剪，再让行高长回去：否则还原的那一帧里内容仍被裁着。
        for (FLEXingHealerBlankRow *row in restoreClipRows) {
            [self _restoreClipForRow:row];
        }
        for (UIScrollView *container in redo) {
            // _requestInvalidate 内部已做：去抖 / window 检查 / 滚动中延后 /
            // 表格空更新 @try 兜底。interval 传 0 表示这次必须执行。
            [self _requestInvalidate:container minInterval:0];
        }
    };
    if ([NSThread isMainThread]) {
        reflow();
    } else {
        dispatch_async(dispatch_get_main_queue(), reflow);
    }

    [self.sizeSourceClasses removeAllObjects];

    // 1.9.4：表头 / 表尾是被我们改写过的宿主状态，收尾统一放在这里
    // （_revertAllHooks 的两个调用点都在主线程），避免「钩子还原了、
    // 表头却永久停在被压扁的高度」这种半还原状态。
    [self _restoreHeaderCollapses];
}

#pragma mark 诊断

- (NSDictionary<NSString *, id> *)diagnostics {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"enabled"] = @(FLEXingIsPlaceholderHealEnabledForBundle(self.bundleIdentifier ?: @""));
    info[@"bundle"] = self.bundleIdentifier ?: @"";
    info[@"ticks"] = @(self.tickCount);
    info[@"lockedClasses"] = [self.lockedClasses copy];
    info[@"skippedClasses"] = [self.skippedClasses copy];
    info[@"hookClassCount"] = @(self.installedHookClasses);
    info[@"sizeSourceClasses"] = [[self.sizeSourceClasses allObjects] copy];
    NSMutableArray<NSString *> *heightSources = [NSMutableArray array];
    [gStateLock lock];
    NSDictionary *heightSnapshot = [gHeightSourceRecords copy];
    [gStateLock unlock];
    for (FLEXingHealerSizeSourceRecord *record in heightSnapshot.allValues) {
        NSString *name = record.cls ? NSStringFromClass(record.cls) : nil;
        if (name.length > 0) [heightSources addObject:name];
    }
    info[@"heightSourceClasses"] = [heightSources copy];
    info[@"knownBlankClasses"] = [[gKnownBlankClasses allObjects] copy];
    // 1.8.16：错位记录被撤销的次数。>0 说明这个 App 的列表在换行 / 插模块，
    // 曾经有一条坍陷记录落到了别的 cell 上（雪球推荐行就是这个案子），现在会自愈。
    info[@"driftedRecordResets"] = @(self.driftedRecordResets);
    // 1.9.3 时效性：「确认要不要等」与「多久看一次」分开计。
    //   trustedRuleConfirms > 0 ⇒ 规则隐藏走了直通，没再等 2 轮；
    //   fastBursts 是「有未确认行时临时切 0.15s 快扫」的次数，只影响观察频率。
    info[@"timeliness"] = @{
        @"trustedRuleConfirms": @(self.trustedRuleConfirms),
        @"fastBursts": @(self.fastBursts),
        @"fastBurstTicksRemaining": @(self.fastBurstTicks),
        @"burstInterval": @(kHealerBurstTickInterval),
        @"partialRemeasures": @(self.partialRemeasures),
    };
    // 1.9.3：规则藏了内容、这一行却没收掉的原因（最多 8 条）。
    // 这是「隐藏了但空白还在」唯一可信的判据，先看它再决定改 F6 还是改数据层。
    if (self.uncollapsibleRows.count > 0) {
        info[@"uncollapsibleRows"] = [self.uncollapsibleRows copy];
    }
    // 1.9.4：表头 / 表尾通道。
    //   collapsed > 0  ⇒ 空白是表头占的，已经压平（这类视图不在任何行里，F6 永远收不到）；
    //   reapplied > 0  ⇒ 宿主每次布局都会把高度写回来，我们在反复压（说明该走数据层）；
    //   notes          ⇒ 压不掉的原因：分组头高度归 delegate / 表头还有正常内容。
    info[@"headerSpace"] = @{
        @"collapsed": @(self.headerSpaceCollapsed),
        @"reapplied": @(self.headerSpaceReapplied),
        @"restored": @(self.headerSpaceRestored),
        @"liveHosts": @(self.headerHosts.count),
        // 1.9.5：表头删掉之后补正 contentOffset 的次数。>0 说明之前那种
        // 「表头没了、顶上还留几十 pt，要刷新才对齐」确实存在，现已收尾。
        @"offsetFixes": @(self.headerOffsetFixes),
        // 1.9.6：巡检命中的轮次。>0 说明确实存在「没人通知 F6、表头自己留白」的情况
        // （FeedAdHider 只写 hidden），不必再等下拉刷新。
        @"sweepHits": @(self.headerSweepHits),
        // 1.9.6：为表头预留的 contentInset.top 被一并扣掉的次数（见 _collapseHeaderHost:）。
        @"insetFixes": @(self.headerInsetFixes),
        // 1.9.11：宿主写回 frame 高度时被 setFrame: 钩子即时压回 0 的次数。
        // >0 = 「切窗口回来又全部空白」这条窗口确实被入口压实堵住了。
        @"frameGuardHits": @(gHealerFrameGuardHits),
        @"frameGuardClasses": @(gHeaderFrameRecords.count),
        // 1.9.13：刷新条被表头通道挡下的次数。>0 = 旧版确实误压过刷新控件
        // （会连带扣掉它的 inset，把首行顶出可视区）。
        @"refreshHostSkips": @(self.headerRefreshSkips),
    };
    // 1.9.7：跨启动空白记忆。persistedClasses 越多，冷启动第一轮就能收的类越多；
    // 规则一改指纹不同，这份记忆会在加载时自动作废（回到重新学）。
    info[@"memory"] = @{
        @"loaded": @(gPersistedMemoryLoaded),
        @"schemaVersion": @(kHealerMemorySchemaVersion),
        @"persistedClasses": @((unsigned long)gPersistedBlankClasses.count),
        @"maxClasses": @(kHealerMemoryMaxClasses),
        // 1.9.11：跨启动记住的表头容器类名（下次启动一挂上表就被认出并压实）。
        @"flatHeaderClasses": FLEXingHealerSortedNames(gFlatHeaderClasses) ?: @[],
        // 1.9.13：原始高度（重启后新建宿主还原 + inset 判定都用它）。
        @"flatHeaderHeights": gFlatHeaderHeights ? [gFlatHeaderHeights copy] : @{},
        // 1.9.14：规则亲手藏空过的 cell 类（准入证；仍然要整行判空才收）。
        @"trustedAdCellClasses": FLEXingHealerSortedNames(gTrustedAdCellClasses) ?: @[],
    };
    // 1.9.5 稳定性：这几项专门解释「为什么空白又弹回来 / 为什么收放好几轮」。
    //   driftCooldownSkips ⇒ 撤销后主动压住了重建（冷却），不是失效；
    //   collapseCycles     ⇒ 某格在反复撤销-重建，key 就是「section-row」；
    //   clipApplied        ⇒ 收行前裁了 contentView（叠加已在源头掐死）。
    NSMutableDictionary<NSString *, NSNumber *> *cycles = [NSMutableDictionary dictionary];
    for (NSNumber *key in self.collapseCycles) {
        NSUInteger count = [self.collapseCycles[key] unsignedIntegerValue];
        if (count < 2) continue;
        cycles[[NSString stringWithFormat:@"%ld-%ld",
                (long)(key.unsignedIntegerValue >> 20),
                (long)(key.unsignedIntegerValue & 0xFFFFF)]] = @(count);
    }
    info[@"stability"] = @{
        @"driftSuspectTicks": @(kHealerDriftSuspectTicks),
        @"driftCooldownSeconds": @(kHealerDriftCooldown),
        @"driftCooldownSkips": @(self.driftCooldownSkips),
        @"clipApplied": @(self.clipApplied),
        // 1.9.8：裁剪被重新落到复用后新实例上的次数（>0 说明旧裁剪确实落空了）。
        @"clipReapplied": @(self.clipReapplied),
        // 1.9.8：身份指纹挡下的「高度对不上」次数（>0 = 确实存在错位记录自锁）。
        @"identityRejects": @(gHealerIdentityRejects),
        // 1.9.9：坍陷后内容复现、主动撤销的次数。
        // >0 = 确实发生过「首帧误收 → 内容到达」；这一行本来只露一条缝，现已恢复。
        @"regrownReleases": @(self.regrownReleases),
        // 1.9.10：被判「行级无法区分空白与正常」而拉黑的类（跨启动生效）。
        // 这些类的行从此一律不坍陷 —— 「只显示一部分」的自锁就断在这里。
        @"ambiguousClasses": FLEXingHealerSortedNames(gAmbiguousClasses) ?: @[],
        @"ambiguousSkips": @(self.ambiguousSkips),
        @"ambiguousPurgedRows": @(self.ambiguousPurgedRows),
        // 1.9.13：广告/推荐位因「拉黑等于永久留白」被放过、不写黑名单的次数。
        @"ambiguousPardonsSkipped": @(self.ambiguousPardonsSkipped),
        // 1.9.11：因「没有确定性广告信号」被拦下（只观察、不收）的次数。
        @"signalOnlySkips": @(self.signalOnlySkips),
        @"collapseCycles": [cycles copy],
    };
    if (self.headerSpaceNotes.count > 0) {
        info[@"headerSpaceNotes"] = [self.headerSpaceNotes copy];
    }
    // 1.9.6：压平那一刻的 inset 实况。表头 frame 已是 0 却仍留白时，
    // 这里就是判据：insetTop 是否还等于表头高度（App 用 inset 撑的空白）。
    if (self.headerInsetProbes.count > 0) {
        info[@"headerInsetProbes"] = [self.headerInsetProbes copy];
    }
    // 统一准入闸门放行的原因分布：下次「该收没收」先读这里，
    // 一眼分清是判据主动放行（怕误收）还是尺寸通道根本没被调用。
    NSMutableDictionary<NSString *, NSNumber *> *protections = [NSMutableDictionary dictionary];
    for (NSInteger i = FLEXingHealerProtectionNone + 1;
         i < FLEXingHealerProtectionKindCount; i++) {
        int32_t hits = gHealerProtectionHits[i];
        if (hits <= 0) continue;
        NSString *name = [NSString stringWithUTF8String:kFLEXingHealerProtectionNames[i]];
        if (name.length > 0) protections[name] = @(hits);
    }
    info[@"protectedBy"] = [protections copy];
    NSMutableDictionary<NSString *, NSNumber *> *exitCalls = [NSMutableDictionary dictionary];
    for (NSInteger i = 0; i < FLEXingHealerExitKindCount; i++) {
        int32_t hits = gHealerExitHits[i];
        if (hits <= 0) continue;
        NSString *name = [NSString stringWithUTF8String:kFLEXingHealerExitNames[i]];
        if (name.length > 0) exitCalls[name] = @(hits);
    }
    info[@"exitCalls"] = [exitCalls copy];
    // 1.7.30 三道护栏：先看 ruleGate（没规则就不该有自愈），再看 loadingSkips
    // （豁免了多少「正在加载」的行），最后看 rowLimitHits（是否撞到单容器上限，
    // 撞到说明判据开始把正常内容当空白了）。
    info[@"ruleGate"] = @{
        @"passed": @(self.ruleGatePassed),
        @"stops": @(self.ruleGateStops),
    };
    info[@"guards"] = @{
        @"loadingSkips": @(self.loadingSkips),
        @"rowLimitHits": @(self.rowLimitHits),
        @"maxConfirmedRowsPerContainer": @(kHealerMaxConfirmedRowsPerContainer),
    };
    info[@"perf"] = @{
        @"tickCount": @(self.tickCount),
        @"tickBudgetMs": @(kHealerTickBudget * 1000.0),
        @"lastTickMs": @(self.lastTickMs),
        @"maxTickMs": @(self.maxTickMs),
        @"overBudgetTicks": @(self.overBudgetTicks),
        @"budgetSkips": @(self.budgetSkips),
        @"scrollSkips": @(self.scrollSkips),
        @"tickExceptions": @(self.tickExceptions),
        @"classVerdictHits": @(__sync_fetch_and_add(&gHealerClassVerdictHits, 0)),
        @"classVerdictMisses": @(__sync_fetch_and_add(&gHealerClassVerdictMisses, 0)),
    };
    if (self.lastProbeSummary) info[@"lastProbe"] = self.lastProbeSummary;

    // 固定尺寸通道的「已经收掉哪些行」，每项形如 "列表类名#s-i=高度@确认次数"（含表格）。
    NSMutableArray<NSString *> *rows = [NSMutableArray array];
    NSUInteger hookedContainers = 0;
    [gStateLock lock];
    for (UIScrollView *container in gContainerStates.keyEnumerator) {
        FLEXingHealerContainerState *state = [gContainerStates objectForKey:container];
        if (!state) continue;
        if (state.sizeSourceHooked) hookedContainers++;
        for (NSNumber *key in state.rows) {
            FLEXingHealerBlankRow *row = state.rows[key];
            if (row.confirms < kHealerConfirmTicks) continue;
            NSUInteger raw = key.unsignedIntegerValue;
            // 1.9.8：把**被收掉那一行的 cell 类名**和容器地址一起写出来。
            // 之前只有容器类名（TableView/CollectionView 全都一样），两条记录
            // 分不清是同一张表还是两张表、也看不出收的到底是不是广告类 ——
            // 排查「正常行被收」全靠猜。现在形如：
            //   UITableView@0x14b318200#0-0=115.0@3|SNBPublicTimelineADBannerCell
            [rows addObject:[NSString stringWithFormat:@"%@@%p#%lu-%lu=%.1f@%ld|%@",
                             NSStringFromClass([container class]), (void *)container,
                             (unsigned long)(raw >> 20), (unsigned long)(raw & 0xFFFFF),
                             row.height, (long)row.confirms,
                             row.cellClassName ?: @"?"]];
        }
    }
    [gStateLock unlock];
    info[@"blankRows"] = [rows copy];
    info[@"sizeSourceContainerCount"] = @(hookedContainers);
    return info;
}

@end
