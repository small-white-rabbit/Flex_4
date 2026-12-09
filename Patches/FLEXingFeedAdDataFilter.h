//
//  FLEXingFeedAdDataFilter.h
//  FlexPatch
//
//  信息流广告的数据层过滤（与视图层 FLEXingFeedAdHider 互补）。
//
//  视图层只能把广告「藏起来」，行高要靠 F6 在尺寸层收掉，属于事后补救；
//  数据层是直接把广告条目从「喂给列表的数组」里剔掉，列表根本不会为它建行，
//  也就不会有空白占位、不会有隐藏后又被复用的时序问题。
//
//  实现方式完全运行时发现，不依赖具体 App 的类名：
//    · IGListBindingSectionController 的
//      -sectionController:viewModelsForObject:（item 级，一个 section 内多行）
//    · IGListAdapterDataSource 的 -objectsForListAdapter:（section 级）
//    · 业务列表适配器的 -generate*ListViewData:（虎扑 HPADBaseRowViewModelAdapter）
//  把这些方法返回值里的「类名像广告」的对象滤掉，其余原样返回。
//

#import <Foundation/Foundation.h>

@interface FLEXingFeedAdDataFilter : NSObject

+ (instancetype)sharedFilter;

/// 注册额外的数据出口 selector（来自用户导入的外部情报模板）。
/// 只接管「返回数组、参数全是对象」的方法，其它签名会自动跳过。
void FLEXingFeedAdDataFilterRegisterExtraSelectors(NSArray<NSString *> * _Nullable selectors);

/// 幂等。内部自带开关判断，重复调用无副作用。
- (void)startForBundle:(NSString *)bundleIdentifier;

/// 恢复所有被替换的方法实现（关闭开关 / 卸载规则时调用）。
- (void)stop;

/// 诊断：已接管的方法列表、过滤次数、被滤掉的类名。
- (NSDictionary *)diagnostics;

@end
