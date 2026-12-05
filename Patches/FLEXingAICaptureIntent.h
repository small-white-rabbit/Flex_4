//
//  FLEXingAICaptureIntent.h
//  FlexPatch — AI 证据采集描述卡
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAICaptureIntent : NSObject <NSCopying>

@property (nonatomic, copy) NSString *freeText;
@property (nonatomic, copy) NSString *scene;          // launch/feed/detail/popup/floating/interstitial
@property (nonatomic, copy) NSString *adType;         // None/Launch/Feed/Banner/Interstitial/Floating/Embedded
@property (nonatomic, copy) NSString *timing;
@property (nonatomic, copy) NSString *pageName;
@property (nonatomic, copy) NSString *region;         // top/middle/bottom/fullscreen/list
@property (nonatomic) NSInteger listIndex;
@property (nonatomic, copy) NSString *anchorText;
@property (nonatomic, copy) NSArray<NSString *> *visualCues;
@property (nonatomic, copy) NSArray<NSString *> *classCues;
@property (nonatomic, copy) NSArray<NSString *> *negativeCues;
@property (nonatomic, copy) NSString *expectedEffect;  // removeClean/hideOnly/skipWait/keepContent
@property (nonatomic) BOOL screenshot;
@property (nonatomic) BOOL privacyRedact;

- (NSDictionary *)dictionaryRepresentation;
- (BOOL)isValid;

@end

NS_ASSUME_NONNULL_END
