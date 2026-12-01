//
//  FLEXingRuleEditorController.h
//  FlexPatch — 规则管理 / 编辑器 UI（中英混排）
//
//  标签页结构：
//    [规则列表] [订阅源]
//

#import <UIKit/UIKit.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingRuleEditorController : UIViewController

/// 初始化并绑定当前进程的 bundleIdentifier
- (instancetype)initForCurrentBundle;

/// 外部也可指定 bundle（用于设置页跨 App 管理，阶段2）
- (instancetype)initForBundle:(NSString *)bundleID;

@end

// ─── 单条规则详情/编辑页 ──────────────────────────────────────────────────────

@interface FLEXingRuleDetailController : UITableViewController

- (instancetype)initWithRule:(FLEXingRule *)rule bundleID:(NSString *)bundleID isNew:(BOOL)isNew;

/// 保存后回调（用于刷新列表）
@property (nonatomic, copy, nullable) void (^onSaved)(FLEXingRule *rule);

@end

NS_ASSUME_NONNULL_END
