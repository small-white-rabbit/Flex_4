//
//  FLEXingDataFlowAnalyzer.h
//  FlexPatch
//
//  数据生命周期追踪器（2.0，只读）。
//
//  1.x 只是「数据出口类型统计器」：selector → 条目类 → 字段名 → 出现次数。
//  2.0 在保持旧接口 / 旧输出字段不变的前提下，补齐 AI 分析包需要的因果证据：
//
//    · events          数据出口每次「首次出现 / 数量变化 / 有新对象进入」都记一条有界事件，
//                      含 beforeCount / afterCount / insertedObjects（类名 + 下标），
//                      用来回答「广告模型首次出现在哪个方法、哪个位置」；
//    · arraySnapshots  每个出口最近一次的数组结构：数量、类分布、前 60 个条目的类序列；
//    · filterOutcomes  数据层过滤前后的数量（FilterAdItems 的真实效果）；
//    · objectRegistry  出口里见过的对象（进程内指针 → 类名），只做数值比较，从不解引用；
//                      Cell 绑定的模型指针与之相同且类名一致时，记为 dataflow_pointer_match；
//    · listObservation 用户明确启动后，对当前可见列表的 dataSource / delegate 做有限时长观察
//                      （cellForRow / numberOfRows / heightForRow / willDisplay / didSelect），
//                      记录 indexPath → Cell 类 → 绑定模型类；到期自动通过 HookRegistry 摘钩子，
//                      未能摘掉（别的模块在链顶）时钩子退化为直通，不再记录。
//
//  安全约束（与 FLEXingAIContextBuilder 一致）：
//    · 不调用任意 getter（避免懒加载 / 副作用）；
//    · 只解引用「strong / copy 属性的后备 ivar」里的对象，weak / assign / 无属性声明的
//      ivar 只记录裸指针；
//    · 不全局 Hook addObject / insertObject；只观察用户启动时可见列表的具体实现类；
//    · 所有记录都有硬上限，超出只计数不再增长。
//  对象指针只在当前进程会话内有效，不能作为跨启动的永久 ID。
//

#import <Foundation/Foundation.h>

@class UIView;
@class UIWindow;

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// 记录一次列表数据出口（在数据层过滤前调用）。只读，不改变数组。旧接口，等价于 host 为空。
void FLEXingDataFlowObserveOutlet(NSString * _Nullable selector, NSArray * _Nullable items);

/// 记录一次列表数据出口，并标明实现该出口的宿主类（用于 dataFlowEdge 与事件归属）。
void FLEXingDataFlowObserveOutletFromHost(NSString * _Nullable hostClass,
                                          NSString * _Nullable selector,
                                          NSArray * _Nullable items);

/// 记录一次数据层过滤的前后数量（只在确实剔除了条目时调用即可）。
void FLEXingDataFlowNoteFilterOutcome(NSString * _Nullable hostClass,
                                      NSString * _Nullable selector,
                                      NSUInteger beforeCount,
                                      NSUInteger afterCount);

/// 当前 App 的数据流诊断快照。旧字段 outlets（selector / items[class, seen, fields]）保持不变；
/// 新增 events / arraySnapshots / filterOutcomes / objectRegistry / listObservation / limits / notes，
/// 以及配置观察字段 configOutlets / configCandidates（见下方 FLEXingDataFlowObserveConfigTree）。
NSDictionary<NSString *, id> *FLEXingDataFlowDiagnosticsForBundle(NSString * _Nullable bundleID);

#pragma mark - 配置出口观察（只读，候选改写路径来源）

/// 观察一次 JSON 解析后的配置树：有界遍历对象树，找出「像模块 / 入口配置的数组」与
/// 其中「带广告语义的开关字段」，产出待用户确认的候选改写路径。
/// 只读容器与标量，不修改对象、不调用 getter；单次遍历节点数、记录数都有硬上限。
/// 内部自带 50ms 节流；可在任意线程调用，与其它 dataFlow 观察共用同一把锁。
void FLEXingDataFlowObserveConfigTree(NSString * _Nullable source, id _Nullable jsonRoot);

/// 当前 App 的配置观察快照：configOutlets / configCandidates / limits / dropped / notes。
/// 候选路径只是证据与建议，不会被自动执行；确认改写走 FLEXingAdConfigRewriter 的
/// FLEXingAdConfigConfirmCandidateForBundle。
NSDictionary<NSString *, id> *FLEXingDataFlowConfigSnapshotForBundle(NSString * _Nullable bundleID);

/// 清空当前 App 的观察数据（切换 App / 重新开始分析时调用）。
void FLEXingDataFlowResetForBundle(NSString * _Nullable bundleID);

#pragma mark - 列表运行时观察（必须在主线程调用）

/// 对 windows（传 nil 取当前前台 App 窗口）里可见的 UITableView / UICollectionView 启动有限时长观察。
/// duration 会被夹在 5~120 秒。重复调用只延长时长，不重复装钩子。
/// 返回摘要：listCount / hookCount / skipped（不能观察的原因）/ duration。
NSDictionary<NSString *, id> *FLEXingDataFlowStartListObservation(NSArray<UIWindow *> * _Nullable windows,
                                                                  NSTimeInterval duration);

/// 立即结束观察并尝试摘除钩子（摘不掉的退化为直通）。观察到的数据保留，供导出。
void FLEXingDataFlowStopListObservation(void);

/// 是否仍在观察窗口内。
BOOL FLEXingDataFlowListObservationActive(void);

/// 观察窗口剩余秒数（未在观察时为 0）。
NSTimeInterval FLEXingDataFlowListObservationRemaining(void);

/// 某个列表视图的观察记录（按指针匹配）；没观察过返回 nil。
NSDictionary<NSString *, id> * _Nullable FLEXingDataFlowListObservationForList(UIView * _Nullable listView);

/// Cell 与数据模型的绑定候选（只读）：遍历 Cell 类链上 strong / copy 的对象属性，
/// 输出属性名、声明类型、运行时类、指针、少量「广告语义」标量字段，以及是否与数据出口里
/// 见过的对象指针一致。最多 6 条。必须在主线程、Cell 仍在视图树中时调用。
NSArray<NSDictionary<NSString *, id> *> *FLEXingDataFlowModelBindingsForCell(UIView * _Nullable cell);

/// 类名是否像广告（与 AI 分析包使用同一套保守词表）。
BOOL FLEXingDataFlowClassNameLooksLikeAd(NSString * _Nullable className);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
