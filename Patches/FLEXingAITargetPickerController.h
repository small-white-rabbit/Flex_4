//
//  FLEXingAITargetPickerController.h
//  FlexPatch — AI 分析关注目标选择
//
//  两个来源：
//  · 当前页面 UI：按类名聚合当前前台视图树（广告显示层类 UI 可在此直接搜索勾选）。
//  · 搜索全部类：按类名搜索已加载的 App / 内嵌 Framework 类（对应 Explorer 里看到的方法所属类）。
//  选中的类会在导出 JSON 的 runtime.detailedClasses 中优先获得完整方法、属性、ivar 与协议。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAITargetPickerController : UITableViewController

- (instancetype)initWithSelectedClassNames:(nullable NSArray<NSString *> *)selectedClassNames;

/// 初始来源：0 = 当前页面 UI，1 = 搜索全部类。
@property (nonatomic) NSUInteger preferredMode;

/// 点击「完成」后回传全部选中类名（已排序、去重）。
@property (nonatomic, copy, nullable) void (^onConfirm)(NSArray<NSString *> *classNames);

@end

NS_ASSUME_NONNULL_END
