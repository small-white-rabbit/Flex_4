//
//  FLEXingAdCandidate.m
//  FlexPatch
//

#import "FLEXingAdCandidate.h"

@implementation FLEXingAdEvidence

+ (instancetype)evidenceWithLevel:(FLEXingAdEvidenceLevel)level
                         sourceTag:(NSString *)sourceTag
                              text:(NSString *)text
                            weight:(NSInteger)weight {
    FLEXingAdEvidence *e = [FLEXingAdEvidence new];
    e.level = level;
    e.sourceTag = sourceTag ?: @"";
    e.text = text ?: @"";
    e.weight = weight;
    return e;
}

@end

@interface FLEXingAdCandidate ()
// 必须是 strong 的可变数组：用 copy 会把 NSMutableArray 复制成不可变 NSArray，
// 后续 addEvidence: 调用 addObject: 会直接崩溃。
@property (nonatomic, strong) NSMutableArray<FLEXingAdEvidence *> *mutableEvidences;
@end

@implementation FLEXingAdCandidate

+ (instancetype)candidateWithView:(nullable UIView *)view bundleID:(NSString *)bundleID {
    FLEXingAdCandidate *c = [FLEXingAdCandidate new];
    c.view = view;
    c.bundleID = bundleID ?: @"";
    c.adType = FLEXingAdTypeNone;
    c.scenario = FLEXingAdScenarioUnknown;
    c.mutableEvidences = [NSMutableArray array];
    c.detectionConfidence = 0;
    return c;
}

- (NSArray<FLEXingAdEvidence *> *)evidences {
    return [self.mutableEvidences copy];
}

- (void)addEvidence:(FLEXingAdEvidence *)evidence {
    if (!evidence) return;
    [self.mutableEvidences addObject:evidence];
}

- (NSArray<FLEXingAdEvidence *> *)evidencesOfLevel:(FLEXingAdEvidenceLevel)level {
    NSMutableArray<FLEXingAdEvidence *> *result = [NSMutableArray array];
    for (FLEXingAdEvidence *e in self.mutableEvidences) {
        if (e.level == level) [result addObject:e];
    }
    return result;
}

- (BOOL)hasConflictingEvidence {
    BOOL hasStrong = NO;
    BOOL hasNegative = NO;
    for (FLEXingAdEvidence *e in self.mutableEvidences) {
        if (e.level == FLEXingAdEvidenceLevelStrong) hasStrong = YES;
        if (e.level == FLEXingAdEvidenceLevelNegative) hasNegative = YES;
    }
    return hasStrong && hasNegative;
}

@end
