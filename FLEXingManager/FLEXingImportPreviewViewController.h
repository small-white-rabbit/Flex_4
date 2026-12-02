//
//  FLEXingImportPreviewViewController.h
//  FLEXingManager
//
//  导入预览：先逐条确认再写入，避免剪贴板/文件导入直接覆盖现有规则。
//

#import <UIKit/UIKit.h>
#import "../Patches/FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingImportPreviewViewController : UITableViewController

- (instancetype)initWithRules:(NSArray<FLEXingRule *> *)rules
                   sourceName:(NSString *)sourceName
                 skippedCount:(NSUInteger)skippedCount;

@end

NS_ASSUME_NONNULL_END
