//
//  FLEXingAIContextBuilder.h
//  FlexPatch — 当前屏幕描述驱动证据包
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingAICaptureIntent.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAIContextBundle : NSObject
@property (nonatomic, copy) NSString *captureId;
@property (nonatomic, copy) NSDictionary<NSString *, NSData *> *files;
@property (nonatomic) NSUInteger nodeCount;
@property (nonatomic) NSUInteger methodCount;
@property (nonatomic) NSUInteger classCount;
@property (nonatomic) NSUInteger estimatedTokens;
@end

@interface FLEXingAIContextBuilder : NSObject

/// 必须在前台、广告仍可见时调用。同步采集，建议由调用方放到后台队列。
+ (FLEXingAIContextBundle *)buildBundleWithIntent:(FLEXingAICaptureIntent *)intent;

@end

NS_ASSUME_NONNULL_END
