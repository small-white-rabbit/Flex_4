//
//  FLEXingRuleExportViewController.h
//  FLEXingManager
//
//  规则导出范围选择：默认「全部本地规则」，也可只导出某个 App 的规则。
//  本页只负责选范围，序列化和分享仍由「导入导出」页完成，
//  保证导出 JSON 与导入端完全同构（顶层规则数组）。
//

#import <UIKit/UIKit.h>

@class FLEXingRule;

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingRuleExportViewController : UITableViewController

- (instancetype)initWithLocalRules:(NSArray<FLEXingRule *> *)rules;

/// 点击「导出」后回传范围：
///   bundleIdentifier == nil  → 导出全部本地规则；
///   bundleIdentifier != nil  → 只导出该 App 的规则（空串代表「未知应用」分组）。
/// appName 是所选 App 的展示名，供文件名与提示使用；全部导出时为 nil。
/// ruleCount 是选择页快照中的条数，仅用于提示，实际导出会重新读取磁盘。
@property (nonatomic, copy, nullable) void (^onExport)(NSString * _Nullable bundleIdentifier,
                                                        NSString * _Nullable appName,
                                                        NSInteger ruleCount);

@end

NS_ASSUME_NONNULL_END
