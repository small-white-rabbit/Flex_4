//
//  FLEXingAICaptureViewController.h
//  FlexPatch — 描述采集、AI 证据包导出与规则回导
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAICaptureViewController : UIViewController <UIDocumentPickerDelegate>
- (instancetype)initForCurrentBundle;
@end

NS_ASSUME_NONNULL_END
