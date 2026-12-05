//
//  FLEXingAIRuleValidator.m
//  FlexPatch — AI 声明式规则导入校验
//

#import "FLEXingAIRuleValidator.h"
#import "FLEXingAIRuleSpec.h"
#import "FLEXingRuleStore.h"
#import <objc/runtime.h>

@implementation FLEXingAIRuleValidationResult
- (instancetype)init {
    self = [super init];
    if (self) {
        _rules = @[];
        _confirmationRules = @[];
        _rejected = @[];
        _warnings = @[];
    }
    return self;
}
@end

static id FLEXingAINumber(id value) {
    if ([value isKindOfClass:NSNumber.class]) return value;
    if ([value isKindOfClass:NSString.class]) return @([(NSString *)value integerValue]);
    return @0;
}

static NSInteger FLEXingAIEnumValue(id value, NSDictionary<NSString *, NSNumber *> *mapping, NSInteger fallback) {
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value integerValue];
    if ([value isKindOfClass:NSString.class]) {
        NSNumber *number = mapping[value];
        return number ? number.integerValue : fallback;
    }
    return fallback;
}

static BOOL FLEXingAIIsHighRisk(FLEXingRuleAction action) {
    return action == FLEXingRuleActionRemoveFromSuperview || action == FLEXingRuleActionBlockAdHosts ||
           action == FLEXingRuleActionCollapseAdCell || action == FLEXingRuleActionReclaimRowHeight;
}

static BOOL FLEXingAIActionMatchesLayer(FLEXingRuleAction action, FLEXingRuleLayer layer) {
    switch (action) {
        case FLEXingRuleActionHidden:
        case FLEXingRuleActionAlphaZero:
        case FLEXingRuleActionDisableInteraction:
        case FLEXingRuleActionRemoveFromSuperview:
        case FLEXingRuleActionFinishCountdown:
        case FLEXingRuleActionActivateControl:
        case FLEXingRuleActionCollapseAdCell:
            return layer == FLEXingRuleLayerL2;
        case FLEXingRuleActionReclaimConstraints:
        case FLEXingRuleActionReclaimFrame:
        case FLEXingRuleActionReclaimRowHeight:
            return layer == FLEXingRuleLayerL3;
        default:
            return layer == FLEXingRuleLayerL1;
    }
}

@implementation FLEXingAIRuleValidator

+ (BOOL)validateData:(NSData *)data evidence:(FLEXingAIContextBundle *)evidence result:(FLEXingAIRuleValidationResult **)outResult error:(NSError **)error {
    if (!data || !evidence.files.count) {
        if (error) *error = [NSError errorWithDomain:@"FLEXingAIRuleValidator" code:1 userInfo:@{NSLocalizedDescriptionKey: @"缺少 AI 规则数据或证据包"}];
        return NO;
    }
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    if (![json isKindOfClass:NSDictionary.class] || ![json[@"rules"] isKindOfClass:NSArray.class]) {
        if (error) *error = [NSError errorWithDomain:@"FLEXingAIRuleValidator" code:2 userInfo:@{NSLocalizedDescriptionKey: @"AI 输出必须是包含 rules 数组的单个 JSON 对象"}];
        return NO;
    }
    if ([json[@"schemaVersion"] integerValue] != 1) {
        if (error) *error = [NSError errorWithDomain:@"FLEXingAIRuleValidator" code:2 userInfo:@{NSLocalizedDescriptionKey: @"AI 输出 schemaVersion 必须为 1"}];
        return NO;
    }

    FLEXingAIRuleValidationResult *result = [FLEXingAIRuleValidationResult new];
    NSMutableArray<NSString *> *warnings = [NSMutableArray array];
    if (outResult) *outResult = result;
    NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:evidence.files[@"00-manifest.json"] options:0 error:nil] ?: @{};
    NSDictionary *candidates = [NSJSONSerialization JSONObjectWithData:evidence.files[@"02-candidates.json"] options:0 error:nil] ?: @{};
    NSMutableDictionary *views = [NSMutableDictionary dictionary];
    for (NSDictionary *candidate in candidates[@"viewCandidates"] ?: @[]) views[candidate[@"nodeId"]] = candidate;
    NSMutableDictionary *methods = [NSMutableDictionary dictionary];
    NSString *jsonl = [[NSString alloc] initWithData:evidence.files[@"03-methods.jsonl"] ?: [NSData data] encoding:NSUTF8StringEncoding];
    for (NSString *line in [jsonl componentsSeparatedByString:@"\n"]) {
        NSData *lineData = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (!lineData.length) continue;
        id row = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
        if ([row isKindOfClass:NSDictionary.class]) methods[row[@"methodId"]] = row;
    }

    NSDictionary *enums = [NSJSONSerialization JSONObjectWithData:[FLEXingAIRuleSpec enumsJSON] options:0 error:nil] ?: @{};
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    if ([json[@"bundleId"] isKindOfClass:NSString.class] && ![json[@"bundleId"] isEqualToString:bundleID]) {
        if (error) *error = [NSError errorWithDomain:@"FLEXingAIRuleValidator" code:3 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"规则 bundleId=%@ 与当前 App=%@ 不符", json[@"bundleId"], bundleID]}];
        return NO;
    }
    if ([json[@"captureId"] isKindOfClass:NSString.class] && ![json[@"captureId"] isEqualToString:manifest[@"captureId"]]) {
        [warnings addObject:@"captureId 与当前证据包不一致，请确认规则来自同一轮采集。"];
    }
    if (json[@"noSolution"] != [NSNull null] && json[@"noSolution"]) {
        id reason = [json[@"noSolution"] isKindOfClass:NSDictionary.class] ? json[@"noSolution"][@"reason"] : json[@"noSolution"];
        [warnings addObject:[NSString stringWithFormat:@"AI 未给出规则：%@", reason ?: @"无法用现有动作表达"]];
    }
    NSArray *rawRules = json[@"rules"];
    if (rawRules.count > 50) [warnings addObject:@"AI 输出超过 50 条，仅校验前 50 条。"];

    NSMutableArray *rules = [NSMutableArray array];
    NSMutableArray *confirmation = [NSMutableArray array];
    NSMutableArray *rejected = [NSMutableArray array];
    NSArray<FLEXingRule *> *existing = [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID] ?: @[];
    for (NSUInteger index = 0; index < MIN((NSUInteger)50, rawRules.count); index++) {
        id raw = rawRules[index];
        if (![raw isKindOfClass:NSDictionary.class]) {
            [rejected addObject:@{@"index": @(index + 1), @"reason": @"规则不是 JSON 对象"}];
            continue;
        }
        @autoreleasepool {
            NSString *clientID = [raw[@"clientRuleId"] description] ?: [NSString stringWithFormat:@"%lu", (unsigned long)index + 1];
            FLEXingRule *rule = [self _ruleFromDictionary:raw
                                                 bundleID:bundleID
                                                     enums:enums
                                                     views:views
                                                   methods:methods
                                                  rejection:^(NSString *reason) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": reason}];
            }];
            if (!rule) continue;
            NSString *validation = rule.validationError;
            if (validation.length > 0) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": validation}];
                continue;
            }
            BOOL duplicate = NO;
            for (FLEXingRule *old in existing) {
                if ([old.deduplicationKey isEqualToString:rule.deduplicationKey]) { duplicate = YES; break; }
            }
            if (duplicate) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"与现有规则目标重复，已跳过；请先修改或删除旧规则"}];
                continue;
            }
            if (FLEXingAIIsHighRisk(rule.action)) {
                rule.executionSafety = FLEXingAdExecutionSafetyConditional;
                [confirmation addObject:rule];
            } else {
                [rules addObject:rule];
            }
        }
    }
    result.rules = rules;
    result.confirmationRules = confirmation;
    result.rejected = rejected;
    result.warnings = warnings;
    return YES;
}

+ (FLEXingRule *)_ruleFromDictionary:(NSDictionary *)raw
                           bundleID:(NSString *)bundleID
                              enums:(NSDictionary *)enums
                              views:(NSDictionary *)views
                            methods:(NSDictionary *)methods
                           rejection:(void (^)(NSString *reason))rejection {
    FLEXingRuleLayer layer = (FLEXingRuleLayer)FLEXingAIEnumValue(raw[@"layer"], enums[@"layer"], 0);
    FLEXingRuleAction action = (FLEXingRuleAction)FLEXingAIEnumValue(raw[@"action"], enums[@"action"], -1);
    if (layer < FLEXingRuleLayerL1 || layer > FLEXingRuleLayerL3) { rejection(@"layer 必须是 L1/L2/L3"); return nil; }
    if (action < FLEXingRuleActionReturnValue || action > FLEXingRuleActionCollapseAdCell) { rejection(@"action 不在现有动作词表中"); return nil; }
    if (!FLEXingAIActionMatchesLayer(action, layer)) { rejection(@"action 与 layer 不匹配"); return nil; }
    if ([raw[@"enabled"] boolValue]) { rejection(@"enabled 必须为 false，AI 规则不能自动启用"); return nil; }

    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:bundleID];
    rule.layer = layer;
    rule.action = action;
    rule.enabled = NO;
    rule.source = FLEXingRuleSourceLocal;
    rule.name = [raw[@"name"] isKindOfClass:NSString.class] ? raw[@"name"] : @"AI 规则";
    rule.note = [raw[@"note"] isKindOfClass:NSString.class] ? raw[@"note"] : @"";
    rule.installPhase = [raw[@"installPhase"] isKindOfClass:NSString.class] ? raw[@"installPhase"] : FLEXingRuleInstallPhaseOnViewAppear;
    rule.scope = [raw[@"scope"] isKindOfClass:NSString.class] ? raw[@"scope"] : FLEXingRuleScopePersistent;
    rule.singleHookOwner = raw[@"singleHookOwner"] ? [raw[@"singleHookOwner"] boolValue] : YES;
    rule.recoverable = raw[@"recoverable"] ? [raw[@"recoverable"] boolValue] : action != FLEXingRuleActionRemoveFromSuperview;
    rule.valueType = (FLEXingRuleValueType)FLEXingAIEnumValue(raw[@"valueType"], enums[@"valueType"], FLEXingRuleValueTypeVoid);
    rule.value = [raw[@"value"] isKindOfClass:NSString.class] || [raw[@"value"] isKindOfClass:NSNumber.class] ? [raw[@"value"] description] : @"";
    rule.argumentIndex = [FLEXingAINumber(raw[@"argumentIndex"]) integerValue];
    rule.adFilterKeys = [raw[@"adFilterKeys"] description];
    rule.conditionKeyPath = [raw[@"conditionKeyPath"] description];
    rule.conditionValue = [raw[@"conditionValue"] description];
    rule.adType = (FLEXingAdType)FLEXingAIEnumValue(raw[@"adType"], enums[@"adType"], FLEXingAdTypeNone);
    rule.strategyRank = (FLEXingAdStrategyRank)FLEXingAIEnumValue(raw[@"strategyRank"], enums[@"strategyRank"], FLEXingAdStrategyRankNone);
    rule.detectionConfidence = [FLEXingAINumber(raw[@"detectionConfidence"]) integerValue];
    rule.executionSafety = (FLEXingAdExecutionSafety)FLEXingAIEnumValue(raw[@"executionSafety"], enums[@"executionSafety"], FLEXingAdExecutionSafetyConditional);
    rule.verificationResult = FLEXingAdVerificationResultNotRun;
    if (rule.detectionConfidence < 0 || rule.detectionConfidence > 100) { rejection(@"detectionConfidence 必须在 0~100"); return nil; }
    if ([raw[@"confidence"] isKindOfClass:NSNumber.class] && ([raw[@"confidence"] doubleValue] < 0 || [raw[@"confidence"] doubleValue] > 1)) { rejection(@"confidence 必须在 0~1"); return nil; }
    if (rule.note.length > 0 && ![rule.note hasPrefix:@"[AI]"]) rule.note = [@"[AI] " stringByAppendingString:rule.note];

    NSArray *validPhases = @[FLEXingRuleInstallPhaseConstructor, FLEXingRuleInstallPhaseOnClassLoad, FLEXingRuleInstallPhaseOnViewAppear];
    if (![validPhases containsObject:rule.installPhase]) { rejection(@"installPhase 非法"); return nil; }
    NSArray *validScopes = @[FLEXingRuleScopePersistent, FLEXingRuleScopeOncePerInstance, FLEXingRuleScopeLaunchOnly];
    if (![validScopes containsObject:rule.scope]) { rejection(@"scope 非法"); return nil; }

    if (layer == FLEXingRuleLayerL1) {
        NSDictionary *method = nil;
        if ([raw[@"methodRef"] isKindOfClass:NSDictionary.class]) method = methods[raw[@"methodRef"][@"id"]];
        if (!method && [raw[@"className"] isKindOfClass:NSString.class] && [raw[@"selector"] isKindOfClass:NSString.class]) {
            for (NSDictionary *candidate in methods.allValues) {
                if ([candidate[@"className"] isEqualToString:raw[@"className"]] && [candidate[@"selector"] isEqualToString:raw[@"selector"]]) { method = candidate; break; }
            }
        }
        if (!method) { rejection(@"L1 规则没有引用证据包中存在的 methodId/selector"); return nil; }
        if ([raw[@"className"] isKindOfClass:NSString.class] && ![raw[@"className"] isEqualToString:method[@"className"]]) { rejection(@"className 与 methodRef 不一致"); return nil; }
        if ([raw[@"selector"] isKindOfClass:NSString.class] && ![raw[@"selector"] isEqualToString:method[@"selector"]]) { rejection(@"selector 与 methodRef 不一致"); return nil; }
        rule.className = method[@"className"];
        rule.selector = method[@"selector"];
        rule.isClassMethod = [method[@"isClassMethod"] boolValue];
        rule.typeEncoding = method[@"typeEncoding"];
        if ([raw[@"typeEncoding"] isKindOfClass:NSString.class] && ![raw[@"typeEncoding"] isEqualToString:rule.typeEncoding]) {
            rejection(@"AI 填写的 typeEncoding 与证据包不一致"); return nil;
        }
        Class cls = objc_getClass(rule.className.UTF8String);
        Method runtimeMethod = cls ? (rule.isClassMethod ? class_getClassMethod(cls, NSSelectorFromString(rule.selector)) : class_getInstanceMethod(cls, NSSelectorFromString(rule.selector))) : NULL;
        if (!runtimeMethod) { rejection(@"运行时类或方法不存在"); return nil; }
        NSString *runtimeEncoding = [NSString stringWithUTF8String:method_getTypeEncoding(runtimeMethod)] ?: @"";
        if (![runtimeEncoding isEqualToString:rule.typeEncoding]) { rejection(@"运行时 typeEncoding 已变化，请重新采集"); return nil; }
        if ([runtimeEncoding containsString:@"..."]) { rejection(@"保守拒绝变参方法"); return nil; }
        if (rule.action == FLEXingRuleActionInvokeAdFinish) {
            BOOL verifiedFinish = NO;
            for (NSDictionary *candidate in methods.allValues) {
                if ([candidate[@"className"] isEqualToString:rule.className] &&
                    [candidate[@"selector"] isEqualToString:rule.value] &&
                    [candidate[@"argCount"] integerValue] == 0 &&
                    [candidate[@"typeEncoding"] hasPrefix:@"v"]) {
                    verifiedFinish = YES;
                    break;
                }
            }
            if (!verifiedFinish) { rejection(@"InvokeAdFinish 的 value 必须是证据中同类、零参数、返回 void 的结束/跳过方法"); return nil; }
        }
        rule.abiValidated = YES;
    } else {
        NSDictionary *target = nil;
        if ([raw[@"targetRef"] isKindOfClass:NSDictionary.class]) target = views[raw[@"targetRef"][@"id"]];
        if (!target) { rejection(@"L2/L3 规则没有引用证据包中存在的 view nodeId"); return nil; }
        if ([raw[@"className"] isKindOfClass:NSString.class] && ![raw[@"className"] isEqualToString:target[@"className"]]) { rejection(@"className 与 targetRef 不一致"); return nil; }
        rule.className = target[@"className"];
        if (!objc_getClass(rule.className.UTF8String)) { rejection(@"运行时类不存在"); return nil; }
        NSDictionary *targeting = target[@"targeting"] ?: @{};
        rule.ancestorSignature = targeting[@"ancestorSignature"];
        rule.windowClass = targeting[@"windowClass"];
        rule.sameClassIndex = [FLEXingAINumber(targeting[@"sameClassIndex"]) integerValue];
        rule.siblingIndexTargeting = [targeting[@"siblingIndexTargeting"] boolValue];
        rule.preciseTargeting = [targeting[@"preciseTargeting"] boolValue];
    }
    return rule;
}

@end
