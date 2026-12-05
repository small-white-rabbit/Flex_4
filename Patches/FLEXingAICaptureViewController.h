//
//  FLEXingAICaptureViewController.h
//  FlexPatch — 简化版采集页：关注目标选择、分阶段导出、规则回导
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAICaptureViewController : UIViewController <UIDocumentPickerDelegate>
- (instancetype)initForCurrentBundle;
@end

NS_ASSUME_NONNULL_END
