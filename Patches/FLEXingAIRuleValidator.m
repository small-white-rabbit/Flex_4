//
//  FLEXingAIRuleValidator.m
//  FlexPatch — AI 规则导入校验（真实 FLEXingRules 数组格式）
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

static NSNumber *FLEXingAINumberValue(NSDictionary *raw, NSString *key) {
    id value = raw[key];
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}

static NSString *FLEXingAIStringValue(NSDictionary *raw, NSString *key) {
    id value = raw[key];
    return [value isKindOfClass:NSString.class] ? value : nil;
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
        case FLEXingRuleActionPersistentHidden:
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

static void FLEXingAICollectViews(NSArray *nodes,
                                  NSMutableDictionary<NSString *, NSDictionary *> *viewsByID,
                                  NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *viewsByClass) {
    for (NSDictionary *node in nodes) {
        if (![node isKindOfClass:NSDictionary.class]) continue;
        NSString *nodeID = FLEXingAIStringValue(node, @"nodeId");
        NSString *className = FLEXingAIStringValue(node, @"className");
        if (nodeID.length > 0) viewsByID[nodeID] = node;
        if (className.length > 0) {
            NSMutableArray *nodesForClass = viewsByClass[className];
            if (!nodesForClass) {
                nodesForClass = [NSMutableArray array];
                viewsByClass[className] = nodesForClass;
            }
            [nodesForClass addObject:node];
        }
        FLEXingAICollectViews(node[@"children"] ?: @[], viewsByID, viewsByClass);
    }
}

static NSString *FLEXingAIMethodKey(NSString *className, BOOL isClassMethod, NSString *selector) {
    return [NSString stringWithFormat:@"%@|%d|%@", className ?: @"", isClassMethod ? 1 : 0, selector ?: @""];
}

static void FLEXingAICollectMethods(NSDictionary *classDetails,
                                    NSMutableDictionary<NSString *, NSDictionary *> *methods) {
    NSString *className = FLEXingAIStringValue(classDetails, @"className");
    if (className.length == 0) return;
    for (NSDictionary *method in classDetails[@"instanceMethods"] ?: @[]) {
        NSString *selector = FLEXingAIStringValue(method, @"selector");
        if (selector.length > 0) methods[FLEXingAIMethodKey(className, NO, selector)] = method;
    }
    for (NSDictionary *method in classDetails[@"classMethods"] ?: @[]) {
        NSString *selector = FLEXingAIStringValue(method, @"selector");
        if (selector.length > 0) methods[FLEXingAIMethodKey(className, YES, selector)] = method;
    }
}

static NSDictionary *FLEXingAIMethodEvidence(NSDictionary<NSString *, NSDictionary *> *classes,
                                             NSDictionary<NSString *, NSDictionary *> *methods,
                                             NSString *className,
                                             BOOL isClassMethod,
                                             NSString *selector) {
    NSDictionary *details = classes[className];
    NSArray *chain = details[@"superclassChain"] ?: @[className ?: @""];
    for (NSString *ownerClass in chain) {
        NSDictionary *method = methods[FLEXingAIMethodKey(ownerClass, isClassMethod, selector)];
        if (method) return method;
    }
    return nil;
}

static NSDictionary *FLEXingAIMatchingView(NSArray<NSDictionary *> *nodes,
                                           NSString *ancestorSignature,
                                           NSString *windowClass,
                                           NSInteger sameClassIndex,
                                           BOOL requirePreciseMatch) {
    for (NSDictionary *node in nodes) {
        NSDictionary *targeting = node[@"targeting"] ?: @{};
        if (!requirePreciseMatch) return node;
        BOOL ancestorMatches = ancestorSignature.length == 0 || [targeting[@"ancestorSignature"] isEqualToString:ancestorSignature];
        BOOL windowMatches = windowClass.length == 0 || [targeting[@"windowClass"] isEqualToString:windowClass];
        BOOL indexMatches = [targeting[@"sameClassIndex"] integerValue] == sameClassIndex;
        if (ancestorMatches && windowMatches && indexMatches) return node;
    }
    return nil;
}

@implementation FLEXingAIRuleValidator

+ (BOOL)validateData:(NSData *)data
            evidence:(FLEXingAIContextBundle *)evidence
              result:(FLEXingAIRuleValidationResult **)outResult
               error:(NSError **)error {
    if (!data || !evidence) {
        if (error) *error = [NSError errorWithDomain:@"FLEXingAIRuleValidator" code:1 userInfo:@{NSLocalizedDescriptionKey: @"缺少 AI 规则数据或分析树"}];
        return NO;
    }

    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    NSArray *rawRules = nil;
    NSMutableArray<NSString *> *warnings = [NSMutableArray array];
    if ([json isKindOfClass:NSArray.class]) {
        rawRules = json;
    } else if ([json isKindOfClass:NSDictionary.class] && [json[@"rules"] isKindOfClass:NSArray.class]) {
        rawRules = json[@"rules"];
        [warnings addObject:@"输入是旧版 envelope；已按真实规则数组读取其中 rules，但后续输出请使用顶层数组。"];
    } else {
        if (error) *error = [NSError errorWithDomain:@"FLEXingAIRuleValidator" code:2 userInfo:@{NSLocalizedDescriptionKey: @"AI 输出必须是与 FLEXingRules-*.json 相同的顶层 JSON 数组"}];
        return NO;
    }

    NSDictionary *root = evidence.rootObject;
    if (!root && evidence.analysisData.length > 0) {
        id decoded = [NSJSONSerialization JSONObjectWithData:evidence.analysisData options:0 error:nil];
        if ([decoded isKindOfClass:NSDictionary.class]) root = decoded;
    }
    if (![root isKindOfClass:NSDictionary.class]) {
        if (error) *error = [NSError errorWithDomain:@"FLEXingAIRuleValidator" code:3 userInfo:@{NSLocalizedDescriptionKey: @"分析树数据不存在，请重新导出"}];
        return NO;
    }

    FLEXingAIRuleValidationResult *result = [FLEXingAIRuleValidationResult new];
    if (outResult) *outResult = result;

    NSDictionary *capture = root[@"capture"] ?: @{};
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    if (![capture[@"bundleId"] isEqualToString:bundleID]) {
        if (error) *error = [NSError errorWithDomain:@"FLEXingAIRuleValidator" code:4 userInfo:@{NSLocalizedDescriptionKey: @"分析树不属于当前 App，请重新采集"}];
        return NO;
    }

    NSMutableDictionary<NSString *, NSDictionary *> *viewsByID = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *viewsByClass = [NSMutableDictionary dictionary];
    FLEXingAICollectViews(root[@"viewTree"][@"windows"] ?: @[], viewsByID, viewsByClass);

    NSDictionary *runtime = root[@"runtime"] ?: @{};
    NSMutableDictionary<NSString *, NSDictionary *> *classes = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSDictionary *> *methods = [NSMutableDictionary dictionary];
    for (NSDictionary *classDetails in runtime[@"detailedClasses"] ?: @[]) {
        NSString *className = FLEXingAIStringValue(classDetails, @"className");
        if (className.length == 0) continue;
        classes[className] = classDetails;
        FLEXingAICollectMethods(classDetails, methods);
    }

    if (rawRules.count == 0) [warnings addObject:@"AI 输出为空数组，没有可导入规则。"];
    if (rawRules.count > 50) [warnings addObject:@"AI 输出超过 50 条，仅校验前 50 条。"];

    NSMutableArray *rules = [NSMutableArray array];
    NSMutableArray *confirmation = [NSMutableArray array];
    NSMutableArray *rejected = [NSMutableArray array];
    NSArray<FLEXingRule *> *existing = [[FLEXingRuleStore sharedStore] localRulesForBundle:bundleID] ?: @[];
    NSArray<NSString *> *requiredFields = @[
        @"schemaVersion", @"bundleIdentifier", @"enabled", @"layer", @"action", @"valueType", @"source",
        @"installPhase", @"scope", @"singleHookOwner", @"recoverable", @"isClassMethod", @"abiValidated",
        @"argumentIndex", @"sameClassIndex", @"needsVersionReview", @"adType", @"strategyRank",
        @"detectionConfidence", @"executionSafety", @"verificationResult", @"name", @"className"
    ];

    for (NSUInteger index = 0; index < MIN((NSUInteger)50, rawRules.count); index++) {
        @autoreleasepool {
            id rawValue = rawRules[index];
            NSString *clientID = [NSString stringWithFormat:@"%lu", (unsigned long)index + 1];
            if (![rawValue isKindOfClass:NSDictionary.class]) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"规则不是 JSON 对象"}];
                continue;
            }
            NSDictionary *raw = rawValue;
            NSString *ruleName = FLEXingAIStringValue(raw, @"name");
            if (ruleName.length > 0) clientID = ruleName;

            NSMutableArray<NSString *> *missing = [NSMutableArray array];
            for (NSString *field in requiredFields) if (raw[field] == nil) [missing addObject:field];
            if (missing.count > 0) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": [NSString stringWithFormat:@"缺少真实规则字段：%@", [missing componentsJoinedByString:@", "]]}];
                continue;
            }

            NSNumber *schemaNumber = FLEXingAINumberValue(raw, @"schemaVersion");
            NSNumber *layerNumber = FLEXingAINumberValue(raw, @"layer");
            NSNumber *actionNumber = FLEXingAINumberValue(raw, @"action");
            NSNumber *valueTypeNumber = FLEXingAINumberValue(raw, @"valueType");
            NSNumber *sourceNumber = FLEXingAINumberValue(raw, @"source");
            NSNumber *adTypeNumber = FLEXingAINumberValue(raw, @"adType");
            NSNumber *strategyNumber = FLEXingAINumberValue(raw, @"strategyRank");
            NSNumber *confidenceNumber = FLEXingAINumberValue(raw, @"detectionConfidence");
            NSNumber *safetyNumber = FLEXingAINumberValue(raw, @"executionSafety");
            NSNumber *verificationNumber = FLEXingAINumberValue(raw, @"verificationResult");
            if (!schemaNumber || !layerNumber || !actionNumber || !valueTypeNumber || !sourceNumber ||
                !adTypeNumber || !strategyNumber || !confidenceNumber || !safetyNumber || !verificationNumber) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"枚举字段必须全部使用数值，不能使用字符串或空值"}];
                continue;
            }
            if (schemaNumber.integerValue != 1) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"schemaVersion 必须为 1"}];
                continue;
            }
            if (![raw[@"bundleIdentifier"] isKindOfClass:NSString.class] || ![raw[@"bundleIdentifier"] isEqualToString:bundleID]) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": [NSString stringWithFormat:@"bundleIdentifier 必须是当前 App：%@", bundleID]}];
                continue;
            }
            if ([raw[@"enabled"] boolValue]) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"enabled 必须为 false，AI 规则不能自动启用"}];
                continue;
            }
            if (sourceNumber.integerValue != FLEXingRuleSourceLocal) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"source 必须为 0（本地规则）"}];
                continue;
            }

            FLEXingRuleLayer layer = (FLEXingRuleLayer)layerNumber.integerValue;
            FLEXingRuleAction action = (FLEXingRuleAction)actionNumber.integerValue;
            FLEXingRuleValueType valueType = (FLEXingRuleValueType)valueTypeNumber.integerValue;
            if (layer < FLEXingRuleLayerL1 || layer > FLEXingRuleLayerL3) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"layer 必须是 1/2/3"}];
                continue;
            }
            if (action < FLEXingRuleActionReturnValue || action > FLEXingRuleActionCollapseAdCell) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"action 不在现有数值动作词表中"}];
                continue;
            }
            if (!FLEXingAIActionMatchesLayer(action, layer)) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"action 与 layer 不匹配；PersistentHidden 属于 L2"}];
                continue;
            }
            // 7=Class / 8=CGRect 只允许实机手选方法并确认 ABI 后由 UI 生成，
            // AI 导入路径不接受：生成端拿不到真实 typeEncoding，猜错会直接崩宿主。
            if (valueType < FLEXingRuleValueTypeVoid || valueType > FLEXingRuleValueTypeNull) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID,
                                      @"reason": @"valueType 不在 0~6；Class/CGRect 仅支持手选方法后由 UI 生成"}];
                continue;
            }
            if (adTypeNumber.integerValue < FLEXingAdTypeNone || adTypeNumber.integerValue > FLEXingAdTypeEmbedded ||
                strategyNumber.integerValue < FLEXingAdStrategyRankNone || strategyNumber.integerValue > FLEXingAdStrategyRankF6 ||
                safetyNumber.integerValue < FLEXingAdExecutionSafetyBlocked || safetyNumber.integerValue > FLEXingAdExecutionSafetyPass ||
                verificationNumber.integerValue < FLEXingAdVerificationResultNotRun || verificationNumber.integerValue > FLEXingAdVerificationResultCrashed) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"adType/strategyRank/executionSafety/verificationResult 数值越界"}];
                continue;
            }

            NSString *className = FLEXingAIStringValue(raw, @"className");
            if (className.length == 0) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"className 为空"}];
                continue;
            }

            FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:bundleID];
            rule.ruleUUID = [[NSUUID UUID] UUIDString];
            rule.schemaVersion = 1;
            rule.enabled = NO;
            rule.source = FLEXingRuleSourceLocal;
            rule.layer = layer;
            rule.action = action;
            rule.valueType = valueType;
            rule.className = className;
            rule.name = ruleName.length > 0 ? ruleName : @"AI 规则";
            rule.note = FLEXingAIStringValue(raw, @"note") ?: @"";
            rule.installPhase = FLEXingAIStringValue(raw, @"installPhase") ?: @"";
            rule.scope = FLEXingAIStringValue(raw, @"scope") ?: @"";
            rule.singleHookOwner = [raw[@"singleHookOwner"] boolValue];
            rule.recoverable = [raw[@"recoverable"] boolValue];
            rule.isClassMethod = [raw[@"isClassMethod"] boolValue];
            rule.argumentIndex = [raw[@"argumentIndex"] integerValue];
            rule.sameClassIndex = [raw[@"sameClassIndex"] integerValue];
            rule.needsVersionReview = [raw[@"needsVersionReview"] boolValue];
            rule.adType = (FLEXingAdType)adTypeNumber.integerValue;
            rule.strategyRank = (FLEXingAdStrategyRank)strategyNumber.integerValue;
            rule.detectionConfidence = confidenceNumber.integerValue;
            rule.executionSafety = (FLEXingAdExecutionSafety)safetyNumber.integerValue;
            rule.verificationResult = FLEXingAdVerificationResultNotRun;
            rule.value = [raw[@"value"] isKindOfClass:NSString.class] || [raw[@"value"] isKindOfClass:NSNumber.class] ? [raw[@"value"] description] : @"";
            rule.adFilterKeys = FLEXingAIStringValue(raw, @"adFilterKeys");
            // P3a：读到 conditions 就必须原样保留，否则一次保存就会被序列化白名单丢掉。
            NSArray *rawConditions = [raw[@"conditions"] isKindOfClass:NSArray.class] ? raw[@"conditions"] : nil;
            if (rawConditions.count > 0) {
                NSMutableArray<FLEXingRuleCondition *> *conditions = [NSMutableArray array];
                for (id item in rawConditions) {
                    FLEXingRuleCondition *condition = [FLEXingRuleCondition fromDictionary:item];
                    if (condition) [conditions addObject:condition];
                }
                if (conditions.count != rawConditions.count) {
                    [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID,
                                          @"reason": @"conditions 里有无法解析的命中条件"}];
                    continue;
                }
                rule.conditions = conditions;
                rule.conditionsMatchAny = [raw[@"conditionsMatchAny"] boolValue];
                rule.conditionKeyPath = nil;
                rule.conditionValue = nil;
            } else {
                rule.conditionKeyPath = FLEXingAIStringValue(raw, @"conditionKeyPath");
                rule.conditionValue = FLEXingAIStringValue(raw, @"conditionValue");
            }
            rule.pinned = [raw[@"pinned"] boolValue];

            NSArray *validPhases = @[FLEXingRuleInstallPhaseConstructor, FLEXingRuleInstallPhaseOnClassLoad, FLEXingRuleInstallPhaseOnViewAppear];
            NSArray *validScopes = @[FLEXingRuleScopePersistent, FLEXingRuleScopeOncePerInstance, FLEXingRuleScopeLaunchOnly];
            if (![validPhases containsObject:rule.installPhase] || ![validScopes containsObject:rule.scope]) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"installPhase 或 scope 不是当前规则允许值"}];
                continue;
            }
            if (rule.detectionConfidence < 0 || rule.detectionConfidence > 100) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"detectionConfidence 必须在 0~100"}];
                continue;
            }

            if (layer == FLEXingRuleLayerL1) {
                NSString *selector = FLEXingAIStringValue(raw, @"selector");
                NSString *typeEncoding = FLEXingAIStringValue(raw, @"typeEncoding");
                if (selector.length == 0 || typeEncoding.length == 0) {
                    [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"L1 规则必须提供 selector 和 typeEncoding"}];
                    continue;
                }
                NSDictionary *methodEvidence = FLEXingAIMethodEvidence(classes, methods, className, rule.isClassMethod, selector);
                if (!methodEvidence) {
                    [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"L1 方法不存在于分析树 runtime.detailedClasses 的类继承链"}];
                    continue;
                }
                if (![methodEvidence[@"typeEncoding"] isEqualToString:typeEncoding]) {
                    [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"typeEncoding 与分析树中的方法签名不一致"}];
                    continue;
                }
                Class cls = NSClassFromString(className);
                Method runtimeMethod = cls ? (rule.isClassMethod ? class_getClassMethod(cls, NSSelectorFromString(selector)) : class_getInstanceMethod(cls, NSSelectorFromString(selector))) : NULL;
                if (!runtimeMethod) {
                    [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"运行时类或方法不存在"}];
                    continue;
                }
                NSString *runtimeEncoding = [NSString stringWithUTF8String:method_getTypeEncoding(runtimeMethod)] ?: @"";
                if (![runtimeEncoding isEqualToString:typeEncoding]) {
                    [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"运行时 typeEncoding 已变化，请重新采集"}];
                    continue;
                }
                if ([runtimeEncoding containsString:@"..."]) {
                    [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"保守拒绝变参方法"}];
                    continue;
                }
                rule.selector = selector;
                rule.typeEncoding = typeEncoding;
                rule.abiValidated = YES;

                if (action == FLEXingRuleActionInvokeAdFinish) {
                    NSDictionary *finishEvidence = FLEXingAIMethodEvidence(classes, methods, className, NO, rule.value);
                    BOOL verifiedFinish = finishEvidence &&
                                          [finishEvidence[@"argumentCount"] integerValue] == 2 &&
                                          [finishEvidence[@"typeEncoding"] hasPrefix:@"v"] &&
                                          ![rule.value containsString:@":"];
                    if (!verifiedFinish) {
                        [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"InvokeAdFinish 的 value 必须是同类继承链中零参数、返回 void 的结束/跳过 selector"}];
                        continue;
                    }
                }
            } else {
                NSArray<NSDictionary *> *nodes = viewsByClass[className] ?: @[];
                if (nodes.count == 0) {
                    [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"L2/L3 className 不存在于当前完整视图树"}];
                    continue;
                }
                BOOL precise = [raw[@"preciseTargeting"] boolValue];
                NSString *ancestorSignature = FLEXingAIStringValue(raw, @"ancestorSignature");
                NSString *windowClass = FLEXingAIStringValue(raw, @"windowClass");
                NSDictionary *node = FLEXingAIMatchingView(nodes, ancestorSignature, windowClass, rule.sameClassIndex, precise);
                if (!node) {
                    [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"preciseTargeting 的 ancestorSignature/windowClass/sameClassIndex 与视图树节点不匹配"}];
                    continue;
                }
                NSDictionary *targeting = node[@"targeting"] ?: @{};
                rule.preciseTargeting = precise;
                rule.ancestorSignature = ancestorSignature.length > 0 ? ancestorSignature : targeting[@"ancestorSignature"];
                rule.windowClass = windowClass.length > 0 ? windowClass : targeting[@"windowClass"];
                rule.sameClassIndex = precise ? rule.sameClassIndex : [targeting[@"sameClassIndex"] integerValue];
                rule.siblingIndexTargeting = [raw[@"siblingIndexTargeting"] boolValue];
                rule.selector = FLEXingAIStringValue(raw, @"selector");
                rule.typeEncoding = FLEXingAIStringValue(raw, @"typeEncoding");
                rule.abiValidated = YES;

                if (action == FLEXingRuleActionPersistentHidden && ![rule.selector isEqualToString:@"layoutSubviews"]) {
                    [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"PersistentHidden 的 selector 必须是 layoutSubviews"}];
                    continue;
                }
            }

            if (rule.note.length > 0 && ![rule.note hasPrefix:@"[AI]"]) rule.note = [@"[AI] " stringByAppendingString:rule.note];
            NSString *validation = rule.validationError;
            if (validation.length > 0) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": validation}];
                continue;
            }

            BOOL duplicate = NO;
            for (FLEXingRule *old in existing) {
                if ([old.deduplicationKey isEqualToString:rule.deduplicationKey]) {
                    duplicate = YES;
                    break;
                }
            }
            if (duplicate) {
                [rejected addObject:@{@"index": @(index + 1), @"clientRuleId": clientID, @"reason": @"与现有规则目标重复，已跳过；请先修改或删除旧规则"}];
                continue;
            }

            if (FLEXingAIIsHighRisk(action)) {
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

@end
