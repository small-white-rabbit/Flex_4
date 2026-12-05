//
//  FLEXingAIContextBuilder.h
//  FlexPatch — 完整当前界面树 + 运行时类目录
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingAICaptureIntent.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAIContextBundle : NSObject
@property (nonatomic, copy) NSString *captureId;
/// 单文件导出的完整根对象；包含 capture、intent、viewTree、objectGraph、runtime、existingRules、ruleGuide。
@property (nonatomic, strong) NSDictionary *rootObject;
/// rootObject 的 JSON 数据，由 +dataForBundle: 生成。
@property (nonatomic, strong) NSData *analysisData;
@property (nonatomic) NSUInteger nodeCount;
@property (nonatomic) NSUInteger methodCount;
@property (nonatomic) NSUInteger classCount;
@property (nonatomic) NSUInteger loadedClassCount;
@property (nonatomic) NSUInteger objectCount;
@property (nonatomic) NSUInteger estimatedTokens;
@end

@interface FLEXingAIContextBuilder : NSObject

/// 必须在主线程、前台广告仍可见时调用。完整遍历视图树并读取运行时类元数据，不做评分和截断。
+ (FLEXingAIContextBundle *)buildBundleWithIntent:(FLEXingAICaptureIntent *)intent;

/// 可在后台线程调用：把 rootObject 序列化为单个 JSON，并回填 analysisData / estimatedTokens。
+ (NSData *)dataForBundle:(FLEXingAIContextBundle *)bundle;

@end

NS_ASSUME_NONNULL_END
