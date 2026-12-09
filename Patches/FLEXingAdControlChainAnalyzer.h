//
// FLEXingAdControlChainAnalyzer.h
// Read-only discovery of ad-related UIControl -> target -> action chains.
// No action is invoked and no rule is created by this analyzer.
#import <UIKit/UIKit.h>
NS_ASSUME_NONNULL_BEGIN
@interface FLEXingAdControlChainCandidate : NSObject
@property (nonatomic, weak, nullable) UIControl *view;
@property (nonatomic) CGFloat score;
@property (nonatomic) BOOL strongSignal;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *controlClassName;
@property (nonatomic, copy) NSString *targetClassNames;
@property (nonatomic, copy) NSString *actionNames;
@property (nonatomic, copy) NSString *chainSummary;
@property (nonatomic, copy) NSString *reason;
@end
@interface FLEXingAdControlChainAnalyzer : NSObject
+ (NSArray<FLEXingAdControlChainCandidate *> *)candidatesForView:(nullable UIView *)root
                                                        maxDepth:(NSInteger)maxDepth
                                                        maxCount:(NSInteger)maxCount;
@end
NS_ASSUME_NONNULL_END
