//
//  FLEXingAdVerification.m
//  FlexPatch
//

#import "FLEXingAdVerification.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingViewEngine.h"
#import "FLEXingLaunchGuard.h"

@implementation FLEXingAdVerificationItem
@end

@implementation FLEXingAdVerificationReport

- (FLEXingAdVerificationResult)overallResult {
    // §10.1 汇总规则：任一 Crashed → 整体 Crashed；
    // 否则任一 Fail → 整体 Fail；
    // 否则任一 Partial → 整体 Partial；
    // 否则（全部 Pass 或 NotRun）→ 全部 Pass 才算 Pass，有 NotRun 就还不能下结论，
    // 保守起见与"未全部验证完"等价对待，归为 Partial，避免误报"已验证通过"。
    BOOL hasCrashed = NO, hasFail = NO, hasPartial = NO, hasNotRun = NO, hasPass = NO;
    for (FLEXingAdVerificationItem *item in self.items) {
        switch (item.result) {
            case FLEXingAdVerificationResultCrashed: hasCrashed = YES; break;
            case FLEXingAdVerificationResultFail:    hasFail = YES; break;
            case FLEXingAdVerificationResultPartial: hasPartial = YES; break;
            case FLEXingAdVerificationResultNotRun:  hasNotRun = YES; break;
            case FLEXingAdVerificationResultPass:    hasPass = YES; break;
        }
    }
    if (hasCrashed) return FLEXingAdVerificationResultCrashed;
    if (hasFail) return FLEXingAdVerificationResultFail;
    if (hasPartial || hasNotRun) return FLEXingAdVerificationResultPartial;
    return hasPass ? FLEXingAdVerificationResultPass : FLEXingAdVerificationResultNotRun;
}

@end

@implementation FLEXingAdVerification

+ (FLEXingAdVerificationReport *)verifyRule:(FLEXingRule *)rule
                               appliedToView:(UIView *)view
                                    bundleID:(NSString *)bundleID {
    FLEXingAdVerificationReport *report = [FLEXingAdVerificationReport new];
    NSMutableArray<FLEXingAdVerificationItem *> *items = [NSMutableArray array];

    // 1. 宿主稳定性：复用现有 FLEXingLaunchGuard，不新增独立的崩溃检测逻辑。
    //    这是唯一可能产生 Crashed 判定的项——其它项取不到证据时只会判 Partial/NotRun，
    //    不会伪造一个 Crashed 结论。
    FLEXingAdVerificationItem *stability = [FLEXingAdVerificationItem new];
    stability.title = @"宿主稳定";
    BOOL stable = [[FLEXingLaunchGuard sharedGuard] isStableForBundle:bundleID];
    if ([[FLEXingLaunchGuard sharedGuard] shouldSkipAllRulesForBundle:bundleID]) {
        stability.result = FLEXingAdVerificationResultCrashed;
        stability.detailText = @"FLEXingLaunchGuard 已进入安全模式（连续启动未达稳定点）";
    } else {
        stability.result = stable ? FLEXingAdVerificationResultPass : FLEXingAdVerificationResultNotRun;
        stability.detailText = stable ? @"已越过稳定点，未触发安全模式"
                                       : @"尚未越过稳定点，暂不能判定";
    }
    [items addObject:stability];

    // 2. 规则命中：复用 L1/L2/L3 现有的命中计数，不新增统计口径。
    FLEXingAdVerificationItem *hit = [FLEXingAdVerificationItem new];
    hit.title = @"规则命中";
    NSInteger hitCount = 0;
    if (rule.layer == FLEXingRuleLayerL1) {
        hitCount = [[FLEXingUnitEngine sharedEngine] hitCountForRuleUUID:rule.ruleUUID];
    } else {
        NSDictionary *snapshot = [[FLEXingViewEngine sharedEngine] hitSnapshot][rule.ruleUUID];
        hitCount = [snapshot[@"count"] integerValue];
    }
    hit.result = hitCount > 0 ? FLEXingAdVerificationResultPass : FLEXingAdVerificationResultNotRun;
    hit.detailText = [NSString stringWithFormat:@"命中 %ld 次", (long)hitCount];
    [items addObject:hit];

    // 3. 广告视觉消失：只能在拿到具体视图时判定；没有视图（纯 L1 数据层规则，
    //    比如 FilterAdItems/SkipAdInsertion）时，这一项本来就不适用，标 NotRun
    //    而不是硬套一个无意义的判定。
    FLEXingAdVerificationItem *visual = [FLEXingAdVerificationItem new];
    visual.title = @"广告视觉消失";
    if (!view) {
        visual.result = FLEXingAdVerificationResultNotRun;
        visual.detailText = @"该规则不作用于具体视图（数据层/方法层规则），不适用本项";
    } else if (view.window == nil) {
        visual.result = FLEXingAdVerificationResultPass;
        visual.detailText = @"目标视图已不在视图树中";
    } else if (view.hidden || view.alpha <= 0.01) {
        visual.result = FLEXingAdVerificationResultPass;
        visual.detailText = @"目标视图 hidden/alpha 已满足消失条件";
    } else {
        visual.result = FLEXingAdVerificationResultFail;
        visual.detailText = @"目标视图仍可见（hidden=NO，alpha>0）";
    }
    [items addObject:visual];

    // 4. 占位空间恢复：只在有视图且视图仍在树上时才能判定，否则标 NotRun。
    FLEXingAdVerificationItem *space = [FLEXingAdVerificationItem new];
    space.title = @"占位空间恢复";
    if (!view || view.window == nil) {
        space.result = FLEXingAdVerificationResultNotRun;
        space.detailText = @"视图已释放或规则不作用于具体视图，不适用本项";
    } else if (CGRectIsEmpty(view.bounds) || view.bounds.size.height <= 0.5) {
        space.result = FLEXingAdVerificationResultPass;
        space.detailText = @"目标视图当前高度趋近于 0";
    } else {
        space.result = FLEXingAdVerificationResultPartial;
        space.detailText = [NSString stringWithFormat:
            @"目标视图当前高度为 %.1f，可能仍占据空间，建议肉眼确认",
            view.bounds.size.height];
    }
    [items addObject:space];

    report.items = items;
    FLEXingAdVerificationResult overall = report.overallResult;
    report.summaryText = [NSString stringWithFormat:
        @"整体判定：%@（规则命中/视觉/占位均为代理信号，启动流程到达、列表功能完整等"
        @"主观验证项仍需人工确认）",
        FLEXingAdVerificationResultDisplayName(overall)];
    return report;
}

+ (FLEXingAdDowngradeAction)downgradeActionForRank:(FLEXingAdStrategyRank)currentRank
                                             result:(FLEXingAdVerificationResult)result {
    switch (result) {
        case FLEXingAdVerificationResultPass:
            return FLEXingAdDowngradeActionKeep;
        case FLEXingAdVerificationResultPartial:
        case FLEXingAdVerificationResultNotRun:
            return FLEXingAdDowngradeActionKeepAndSuggestNext;
        case FLEXingAdVerificationResultFail:
            return FLEXingAdDowngradeActionUninstallAndFallback;
        case FLEXingAdVerificationResultCrashed:
            return FLEXingAdDowngradeActionUninstallAndStop;
        default:
            return FLEXingAdDowngradeActionKeepAndSuggestNext;
    }
}

@end
