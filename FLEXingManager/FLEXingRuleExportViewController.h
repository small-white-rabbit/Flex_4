//
//  FLEXingRuleExportViewController.h
//  FLEXingManager
//
//  规则导出范围选择：默认「全部本地规则」，也可只导出指定 App 的规则（支持多选）。
//  本页只负责选范围，序列化和分享仍由「导入导出」页完成，
//  保证导出 JSON 与导入端完全同构（顶层规则数组）。
//

#import <UIKit/UIKit.h>

@class FLEXingRule;

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingRuleExportViewController : UITableViewController

- (instancetype)initWithLocalRules:(NSArray<FLEXingRule *> *)rules;

/// 点击「导出」后回传范围：
///   bundleIdentifiers == nil → 导出全部本地规则；
///   bundleIdentifiers 非空  → 只导出这些 App 的规则（空串代表「未知应用」分组）。
/// appName 仅在只选了一个 App 时给展示名，供文件名使用；全部导出或多选时为 nil。
/// ruleCount 是选择页快照中的条数，仅用于提示，实际导出会重新读取磁盘。
/// gzipCompressed 为 YES 时导出 .json.gz（体积约 1/10，Flex 导入自动解压）。
@property (nonatomic, copy, nullable) void (^onExport)(NSArray<NSString *> * _Nullable bundleIdentifiers,
                                                        NSString * _Nullable appName,
                                                        NSInteger ruleCount,
                                                        BOOL gzipCompressed);

@end

NS_ASSUME_NONNULL_END
