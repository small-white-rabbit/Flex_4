//
//  FLEXingDataFlowAnalyzer.h
//  FlexPatch
//
//  数据出口观察（只读）。
//
//  红果这类「剧集中间插入广告 / 直播间 / 商品卡」的条目往往和正常剧集共用
//  数据模型与 Cell 类，视图层没有广告锚点。本模块不执行任何过滤，只记录：
//    列表数据出口 selector → 条目类 → 类上可读的字段名 → 出现次数
//  用于回答「广告数据从哪个类、哪个方法进入页面」，并为后续手工配置
//  FilterAdItems 字段提供证据。完整的「创建 → 插入 → 绑定 → 展示」追踪
//  需要运行时插桩，超出本模块范围。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 记录一次列表数据出口（在数据层过滤前调用）。只读，不改变数组。
void FLEXingDataFlowObserveOutlet(NSString * _Nullable selector, NSArray * _Nullable items);

/// 当前 App 的数据出口观察快照：@{ @"outlets": @[ @{ @"selector", @"items" } ] }。
NSDictionary<NSString *, id> *FLEXingDataFlowDiagnosticsForBundle(NSString * _Nullable bundleID);

/// 清空当前 App 的观察数据（切换 App / 重新开始分析时调用）。
void FLEXingDataFlowResetForBundle(NSString * _Nullable bundleID);

NS_ASSUME_NONNULL_END