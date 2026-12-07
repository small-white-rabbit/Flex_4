//
//  FLEXingAdClassifier.m
//  FlexPatch
//

#import "FLEXingAdClassifier.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingElementScorer.h"
#import "FLEXingAdEvidenceModel.h"
#import "FLEXingSmartReport.h"   // FLEXingSDKPresence / FLEXingSDKConfidence

@implementation FLEXingAdClassifier

+ (void)classifyCandidate:(FLEXingAdCandidate *)candidate {
    if (!candidate) return;
    NSArray<FLEXingAdEvidence *> *evidences = candidate.evidences;
    if (evidences.count == 0) {
        candidate.detectionConfidence = 0;
        candidate.conflictNote = nil;
        return;
    }

    NSInteger sum = 0;
    BOOL hasStrong = NO;
    BOOL hasNegative = NO;
    for (FLEXingAdEvidence *e in evidences) {
        sum += e.weight;
        if (e.level == FLEXingAdEvidenceLevelStrong)   hasStrong = YES;
        if (e.level == FLEXingAdEvidenceLevelNegative) hasNegative = YES;
    }

    NSInteger confidence = MAX(0, MIN(100, sum));

    if (hasStrong && hasNegative) {
        confidence = MIN(confidence, 59);
        candidate.conflictNote = @"强证据与负面证据同时命中，置信度已钳制为不超过 59，"
                                  @"按设计文档 §4.2 强制转入探索模式复核，不直接按高分执行。";
    } else {
        candidate.conflictNote = nil;
    }

    candidate.detectionConfidence = confidence;
}

+ (FLEXingAdCandidate *)candidateFromView:(UIView *)view
                                  bundleID:(NSString *)bundleID
                                 selfScore:(FLEXingElementScore *)selfScore
                              sdkPresences:(NSArray<FLEXingSDKPresence *> *)sdkPresences {
    FLEXingAdCandidate *candidate = [FLEXingAdCandidate candidateWithView:view bundleID:bundleID];
    if (!view) {
        [self classifyCandidate:candidate];
        return candidate;
    }

    NSString *className = NSStringFromClass(view.class);

    // E1 强证据：类名命中已集成（中/强置信度）广告 SDK 的真实类。
    for (FLEXingSDKPresence *presence in sdkPresences) {
        if (!presence.isIntegrated) continue;
        if (presence.confidence < FLEXingSDKConfidenceMedium) continue;
        if ([presence.matchedClasses containsObject:className]) {
            [candidate addEvidence:
                [FLEXingAdEvidence evidenceWithLevel:FLEXingAdEvidenceLevelStrong
                                            sourceTag:@"SDK"
                                                 text:[NSString stringWithFormat:
                                                       @"类名命中已集成 SDK「%@」的真实类",
                                                       presence.displayName]
                                               weight:38]];
            break;
        }
    }

    // E2 中 / 弱证据：控制点角色判定（权威经验库，现有能力，纯读取）。
    FLEXingAdControlRole role = [FLEXingAdControlHeuristics roleForClassName:className];
    if (role == FLEXingAdControlRoleManager ||
        role == FLEXingAdControlRoleDataModel ||
        role == FLEXingAdControlRolePage) {
        [candidate addEvidence:
            [FLEXingAdEvidence evidenceWithLevel:FLEXingAdEvidenceLevelMedium
                                        sourceTag:@"Role"
                                             text:[NSString stringWithFormat:@"类角色判定为「%@」",
                                                   [FLEXingAdControlHeuristics roleDisplayName:role]]
                                           weight:24]];
    } else if (role == FLEXingAdControlRoleAdView || role == FLEXingAdControlRoleAdContainer) {
        [candidate addEvidence:
            [FLEXingAdEvidence evidenceWithLevel:FLEXingAdEvidenceLevelWeak
                                        sourceTag:@"Role"
                                             text:[NSString stringWithFormat:@"类角色判定为「%@」",
                                                   [FLEXingAdControlHeuristics roleDisplayName:role]]
                                           weight:12]];
    }

    // E3 弱证据 / E4 负面证据：复用元素评分器（14 维组权重 + 保护名单判定）。
    if (selfScore) {
        if (selfScore.isProtected) {
            [candidate addEvidence:
                [FLEXingAdEvidence evidenceWithLevel:FLEXingAdEvidenceLevelNegative
                                            sourceTag:@"Negative"
                                                 text:@"元素评分器判定为系统/保护名单对象"
                                               weight:-32]];
        } else if (selfScore.totalScore >= FLEXingAdScoreThresholdSuspect) {
            // 总分改按 14 维组权重后，弱证据门槛由旧的 40 对齐到新分档
            // 「30~59 疑似，继续观察」起点，语义保持「非证据不足即补一条弱证据」。
            NSString *reason = selfScore.reasons.firstObject ?: @"多维综合打分达到「疑似」档";
            [candidate addEvidence:
                [FLEXingAdEvidence evidenceWithLevel:FLEXingAdEvidenceLevelWeak
                                            sourceTag:@"Priors"
                                                 text:reason
                                               weight:10]];
        }
    }

    [self classifyCandidate:candidate];
    return candidate;
}

@end
