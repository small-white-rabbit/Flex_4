//
//  FLEXingRuleModel.m
//  FlexPatch
//

#import "FLEXingRuleModel.h"
#import "FLEXingTypeEncoding.h"
#import <UIKit/UIKit.h>

const NSInteger FLEXingRuleCurrentSchemaVersion = 1;

NSString * const FLEXingRuleInstallPhaseConstructor   = @"constructor";
NSString * const FLEXingRuleInstallPhaseOnClassLoad   = @"onClassLoad";
NSString * const FLEXingRuleInstallPhaseOnViewAppear  = @"onViewAppear";
NSString * const FLEXingRuleScopePersistent           = @"persistent";
NSString * const FLEXingRuleScopeOncePerInstance      = @"oncePerInstance";
NSString * const FLEXingRuleScopeLaunchOnly           = @"launchOnly";

// ─── 字典 key 常量（内部） ────────────────────────────────────────────────────

static NSString * const kRuleUUID             = @"ruleUUID";
static NSString * const kSchemaVersion        = @"schemaVersion";
static NSString * const kName                 = @"name";
static NSString * const kNote                 = @"note";
static NSString * const kBundleIdentifier     = @"bundleIdentifier";
static NSString * const kAppVersionCreated    = @"appVersionCreated";
static NSString * const kNeedsVersionReview   = @"needsVersionReview";
static NSString * const kEnabled              = @"enabled";
static NSString * const kLayer                = @"layer";
static NSString * const kClassName            = @"className";
static NSString * const kSelector             = @"selector";
static NSString * const kIsClassMethod        = @"isClassMethod";
static NSString * const kTypeEncoding         = @"typeEncoding";
static NSString * const kAbiValidated         = @"abiValidated";
static NSString * const kAncestorSignature    = @"ancestorSignature";
static NSString * const kWindowClass          = @"windowClass";
static NSString * const kSameClassIndex       = @"sameClassIndex";
static NSString * const kSiblingIndexTargeting = @"siblingIndexTargeting";
static NSString * const kPreciseTargeting     = @"preciseTargeting";
static NSString * const kAction               = @"action";
static NSString * const kValueType            = @"valueType";
static NSString * const kValue                = @"value";
static NSString * const kArgumentIndex        = @"argumentIndex";
static NSString * const kAdFilterKeys         = @"adFilterKeys";
static NSString * const kConditionKeyPath     = @"conditionKeyPath";
static NSString * const kConditionValue       = @"conditionValue";
// P3a 多条件
static NSString * const kConditions           = @"conditions";
static NSString * const kConditionsMatchAny   = @"conditionsMatchAny";
static NSString * const kPinned               = @"pinned";
static NSString * const kReclaimTargets       = @"reclaimTargets";
static NSString * const kInstallPhase         = @"installPhase";
static NSString * const kScope                = @"scope";
static NSString * const kSingleHookOwner      = @"singleHookOwner";
static NSString * const kRecoverable          = @"recoverable";
static NSString * const kSource               = @"source";

// 广告优先级决策层扩展字段 key（§7.2）
static NSString * const kAdType                = @"adType";
static NSString * const kStrategyRank          = @"strategyRank";
static NSString * const kDetectionConfidence   = @"detectionConfidence";
static NSString * const kExecutionSafety       = @"executionSafety";
static NSString * const kPairedRuleUUID        = @"pairedRuleUUID";
static NSString * const kFallbackRuleUUID      = @"fallbackRuleUUID";
static NSString * const kVerificationResult    = @"verificationResult";
static NSString * const kCaseID                = @"caseID";

// ─── FLEXingReclaimTarget ───────────────────────────────────────────────

@implementation FLEXingReclaimTarget

+ (BOOL)supportsSecureCoding { return YES; }

+ (instancetype)targetWithConstraintIdentifier:(nullable NSString *)identifier originalConstant:(CGFloat)constant {
    FLEXingReclaimTarget *t = [FLEXingReclaimTarget new];
    t.constraintIdentifier = identifier;
    t.originalConstant = constant;
    t.originalFrame = CGRectZero;
    return t;
}

+ (instancetype)targetWithOriginalFrame:(CGRect)frame {
    FLEXingReclaimTarget *t = [FLEXingReclaimTarget new];
    t.originalFrame = frame;
    t.originalConstant = 0;
    return t;
}

- (NSDictionary *)toDictionary {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (self.constraintIdentifier) d[@"constraintIdentifier"] = self.constraintIdentifier;
    d[@"originalConstant"] = @(self.originalConstant);
    d[@"originalFrame"] = NSStringFromCGRect(self.originalFrame);
    d[@"archived"] = @(self.archived);
    return d;
}

+ (nullable instancetype)fromDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:NSDictionary.class]) return nil;
    FLEXingReclaimTarget *t = [FLEXingReclaimTarget new];
    t.constraintIdentifier = dict[@"constraintIdentifier"];
    t.originalConstant = [dict[@"originalConstant"] doubleValue];
    NSString *frameStr = dict[@"originalFrame"];
    t.originalFrame = frameStr ? CGRectFromString(frameStr) : CGRectZero;
    t.archived = [dict[@"archived"] boolValue];
    return t;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init];
    self.constraintIdentifier = [coder decodeObjectOfClass:NSString.class forKey:@"ci"];
    self.originalConstant     = [coder decodeDoubleForKey:@"oc"];
    self.archived             = [coder decodeBoolForKey:@"ar"];
    NSString *fs = [coder decodeObjectOfClass:NSString.class forKey:@"of"];
    self.originalFrame = fs ? CGRectFromString(fs) : CGRectZero;
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.constraintIdentifier forKey:@"ci"];
    [coder encodeDouble:self.originalConstant forKey:@"oc"];
    [coder encodeBool:self.archived forKey:@"ar"];
    [coder encodeObject:NSStringFromCGRect(self.originalFrame) forKey:@"of"];
}

@end

// ─── 命中条件（P3a）─────────────────────────────────────────────────────────

NSString * const FLEXingRuleConditionsSentinelKeyPath = @"__flexing_requires_conditions_v2__";
const NSUInteger FLEXingRuleMaxConditions = 8;

static NSString * const kCondSubject = @"subject";
static NSString * const kCondIndex   = @"index";
static NSString * const kCondKeyPath = @"keyPath";
static NSString * const kCondCompare = @"cmp";
static NSString * const kCondValue   = @"value";

NSString *FLEXingConditionComparisonDisplayName(FLEXingConditionComparison comparison) {
    switch (comparison) {
        case FLEXingConditionCompareTruthy:         return @"为真";
        case FLEXingConditionCompareFalsy:          return @"为假";
        case FLEXingConditionCompareEquals:         return @"等于";
        case FLEXingConditionCompareNotEquals:      return @"不等于";
        case FLEXingConditionCompareContains:       return @"包含";
        case FLEXingConditionCompareHasPrefix:      return @"开头是";
        case FLEXingConditionCompareHasSuffix:      return @"结尾是";
        case FLEXingConditionCompareGreater:        return @"大于";
        case FLEXingConditionCompareGreaterOrEqual: return @"不小于";
        case FLEXingConditionCompareLess:           return @"小于";
        case FLEXingConditionCompareLessOrEqual:    return @"不大于";
        case FLEXingConditionCompareIsNil:          return @"为空";
        case FLEXingConditionCompareNotNil:         return @"非空";
        case FLEXingConditionCompareKindOfClass:    return @"类型是";
        default:                                    return @"未知比较";
    }
}

/// 比较方式是否必须填值。
static BOOL FLEXingConditionComparisonNeedsValue(FLEXingConditionComparison comparison) {
    switch (comparison) {
        case FLEXingConditionCompareTruthy:
        case FLEXingConditionCompareFalsy:
        case FLEXingConditionCompareIsNil:
        case FLEXingConditionCompareNotNil:
            return NO;
        default:
            return YES;
    }
}

static BOOL FLEXingConditionComparisonIsNumeric(FLEXingConditionComparison comparison) {
    switch (comparison) {
        case FLEXingConditionCompareGreater:
        case FLEXingConditionCompareGreaterOrEqual:
        case FLEXingConditionCompareLess:
        case FLEXingConditionCompareLessOrEqual:
            return YES;
        default:
            return NO;
    }
}

/// 旧 conditionValue → 比较方式（与旧求值逐字一致）。
static FLEXingConditionComparison FLEXingConditionComparisonForLegacyValue(NSString *value) {
    if (value.length == 0) return FLEXingConditionCompareTruthy;
    NSString *lower = value.lowercaseString;
    if ([lower isEqualToString:@"yes"] || [lower isEqualToString:@"true"]) return FLEXingConditionCompareTruthy;
    if ([lower isEqualToString:@"no"] || [lower isEqualToString:@"false"] ||
        [lower isEqualToString:@"nil"] || [lower isEqualToString:@"null"]) return FLEXingConditionCompareFalsy;
    return FLEXingConditionCompareEquals;
}

/// 比较方式 → 能被旧求值函数读懂的 conditionValue；无法无损表示时返回 nil。
static NSString * _Nullable FLEXingConditionLegacyExpected(FLEXingRuleCondition *condition) {
    switch (condition.comparison) {
        case FLEXingConditionCompareTruthy: return @"";
        case FLEXingConditionCompareFalsy:  return @"no";
        case FLEXingConditionCompareEquals: return condition.value ?: @"";
        default:                            return nil;
    }
}

static BOOL FLEXingConditionIsTruthy(id value) {
    if (!value || [value isKindOfClass:[NSNull class]]) return NO;
    if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
    if ([value isKindOfClass:[NSString class]]) {
        NSString *lower = [(NSString *)value lowercaseString];
        return lower.length > 0 && ![lower isEqualToString:@"0"] &&
               ![lower isEqualToString:@"false"] && ![lower isEqualToString:@"no"];
    }
    return YES;
}

BOOL FLEXingEvaluateLegacyCondition(NSString *keyPath, NSString *expected, id target, id firstObjectArgument) {
    if (keyPath.length == 0) return YES;

    BOOL evaluated = NO;
    id value = nil;
    @try {
        value = [target valueForKeyPath:keyPath];
        evaluated = YES;
    } @catch (__unused NSException *exception) {
        evaluated = NO;
    }
    // cell 的 setModel: 场景：self 上没有该字段，条件写在传入的 model 上。
    if (!evaluated && firstObjectArgument) {
        @try {
            value = [firstObjectArgument valueForKeyPath:keyPath];
            evaluated = YES;
        } @catch (__unused NSException *exception) {
            evaluated = NO;
        }
    }
    // 字段不存在或 Swift 模型不支持 KVC：视为不命中，调用原实现更安全。
    if (!evaluated) return NO;

    if (expected.length == 0) return FLEXingConditionIsTruthy(value);

    NSString *lower = expected.lowercaseString;
    if ([lower isEqualToString:@"yes"] || [lower isEqualToString:@"true"]) {
        return FLEXingConditionIsTruthy(value);
    }
    if ([lower isEqualToString:@"no"] || [lower isEqualToString:@"false"] ||
        [lower isEqualToString:@"nil"] || [lower isEqualToString:@"null"]) {
        return !FLEXingConditionIsTruthy(value);
    }
    NSString *actual = [value isKindOfClass:[NSString class]] ? value : [value description];
    return [actual isEqualToString:expected];
}

@implementation FLEXingRuleCondition

+ (instancetype)conditionWithSubject:(FLEXingConditionSubject)subject
                       argumentIndex:(NSInteger)argumentIndex
                             keyPath:(nullable NSString *)keyPath
                          comparison:(FLEXingConditionComparison)comparison
                               value:(nullable NSString *)value {
    FLEXingRuleCondition *c = [FLEXingRuleCondition new];
    c.subject = subject;
    c.argumentIndex = argumentIndex;
    c.keyPath = keyPath.length > 0 ? keyPath : nil;
    c.comparison = comparison;
    c.value = value.length > 0 ? value : nil;
    return c;
}

+ (nullable instancetype)fromDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:NSDictionary.class]) return nil;
    FLEXingRuleCondition *c = [FLEXingRuleCondition new];
    NSInteger subject = [dict[kCondSubject] integerValue];
    // 未知主体一律按「自动」处理（0 = 旧语义），不因为多了个字段就让规则失效。
    c.subject = (subject >= FLEXingConditionSubjectAuto && subject <= FLEXingConditionSubjectArgument)
        ? (FLEXingConditionSubject)subject : FLEXingConditionSubjectAuto;
    c.argumentIndex = [dict[kCondIndex] integerValue];
    id keyPath = dict[kCondKeyPath];
    c.keyPath = [keyPath isKindOfClass:NSString.class] && [keyPath length] > 0 ? keyPath : nil;
    NSInteger comparison = [dict[kCondCompare] integerValue];
    c.comparison = (comparison >= FLEXingConditionCompareTruthy && comparison <= FLEXingConditionCompareKindOfClass)
        ? (FLEXingConditionComparison)comparison : FLEXingConditionCompareTruthy;
    id value = dict[kCondValue];
    if ([value isKindOfClass:NSString.class]) {
        c.value = [value length] > 0 ? value : nil;
    } else if ([value isKindOfClass:NSNumber.class]) {
        c.value = [value stringValue];
    }
    return c;
}

- (NSDictionary *)toDictionary {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (self.subject != FLEXingConditionSubjectAuto) d[kCondSubject] = @(self.subject);
    if (self.subject == FLEXingConditionSubjectArgument) d[kCondIndex] = @(self.argumentIndex);
    if (self.keyPath.length > 0) d[kCondKeyPath] = self.keyPath;
    // Truthy = 0 是默认值，省掉能少一半体积；读回来仍然是 Truthy。
    if (self.comparison != FLEXingConditionCompareTruthy) d[kCondCompare] = @(self.comparison);
    if (self.value.length > 0) d[kCondValue] = self.value;
    return d;
}

- (BOOL)needsValue { return FLEXingConditionComparisonNeedsValue(self.comparison); }

- (NSString *)summaryText {
    NSString *subjectText = nil;
    switch (self.subject) {
        case FLEXingConditionSubjectSelf:
            subjectText = self.keyPath.length > 0 ? [@"self." stringByAppendingString:self.keyPath] : @"self";
            break;
        case FLEXingConditionSubjectArgument:
            subjectText = self.keyPath.length > 0
                ? [NSString stringWithFormat:@"参数 #%ld.%@", (long)self.argumentIndex, self.keyPath]
                : [NSString stringWithFormat:@"参数 #%ld", (long)self.argumentIndex];
            break;
        case FLEXingConditionSubjectAuto:
        default:
            subjectText = self.keyPath.length > 0 ? self.keyPath : @"自身";
            break;
    }
    NSString *name = FLEXingConditionComparisonDisplayName(self.comparison);
    if (!self.needsValue) return [NSString stringWithFormat:@"%@ %@", subjectText, name];
    return [NSString stringWithFormat:@"%@ %@ “%@”", subjectText, name, self.value ?: @""];
}

- (nullable NSString *)validationErrorForTypeEncoding:(nullable NSString *)encoding {
    if (self.subject == FLEXingConditionSubjectAuto && self.keyPath.length == 0) {
        return @"「自动」主体要填属性路径（先 self，取不到再试第 1 个对象参数）";
    }
    if (self.keyPath.length > 0) {
        if ([self.keyPath rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound) {
            return @"属性名不能含空格";
        }
        if ([self.keyPath componentsSeparatedByString:@"."].count > 4) {
            return @"属性路径太深（最多 4 段）";
        }
    }

    NSArray<NSString *> *tokens = [FLEXingTypeEncoding typeTokensForTypeEncoding:encoding];
    if (self.subject == FLEXingConditionSubjectArgument) {
        if (self.argumentIndex < 1) return @"条件里的参数号要从 1 开始";
        if (tokens.count >= 3) {   // "v@:" 这种 0 参数方法也要能判出「参数不存在」
            NSUInteger argumentCount = tokens.count - 3;   // 0 返回，1 self，2 _cmd
            if ((NSUInteger)self.argumentIndex > argumentCount) {
                return [NSString stringWithFormat:@"条件里的参数 #%ld 不存在：这个方法只有 %lu 个参数",
                        (long)self.argumentIndex, (unsigned long)argumentCount];
            }
            NSString *token = tokens[(NSUInteger)self.argumentIndex + 2];
            unichar lead = token.length > 0 ? [token characterAtIndex:0] : 0;
            if (lead == '{' || lead == '(' || lead == '[' || lead == '^' || lead == '*' || lead == ':') {
                return [NSString stringWithFormat:@"参数 #%ld 是结构体 / 指针，不能当条件",
                        (long)self.argumentIndex];
            }
            if (self.keyPath.length > 0 && lead != '@') {
                return [NSString stringWithFormat:@"参数 #%ld 不是对象，不能取属性，请留空属性路径直接比较",
                        (long)self.argumentIndex];
            }
        }
    }

    if (self.needsValue && self.value.length == 0) return @"条件缺了要比的值";
    if (FLEXingConditionComparisonIsNumeric(self.comparison) && self.value.length > 0) {
        NSScanner *scanner = [NSScanner scannerWithString:self.value];
        double number = 0;
        if (![scanner scanDouble:&number] || !scanner.isAtEnd) {
            return [NSString stringWithFormat:@"「%@」只能比数字，“%@” 不是数字",
                    FLEXingConditionComparisonDisplayName(self.comparison), self.value];
        }
    }
    return nil;
}

- (BOOL)isEqual:(id)object {
    if (![object isKindOfClass:FLEXingRuleCondition.class]) return NO;
    FLEXingRuleCondition *other = object;
    return other.subject == self.subject &&
           other.argumentIndex == self.argumentIndex &&
           other.comparison == self.comparison &&
           (other.keyPath == self.keyPath || [other.keyPath isEqualToString:self.keyPath ?: @""]) &&
           (other.value == self.value || [other.value isEqualToString:self.value ?: @""]);
}

- (NSUInteger)hash {
    return (NSUInteger)self.subject * 31u + (NSUInteger)self.comparison * 7u +
           (NSUInteger)self.argumentIndex + self.keyPath.hash + self.value.hash;
}

- (id)copyWithZone:(nullable NSZone *)zone {
    return [FLEXingRuleCondition conditionWithSubject:self.subject
                                        argumentIndex:self.argumentIndex
                                              keyPath:self.keyPath
                                           comparison:self.comparison
                                                value:self.value];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<FLEXingRuleCondition %@>", self.summaryText];
}

@end

// ─── 统一求值 ────────────────────────────────────────────────────────────────

static BOOL FLEXingConditionHasVisibleText(NSString *text) { return text.length > 0; }

/// 取一个可比较的字符串：NSString 原样，其余走 description（与旧口径一致）。
static NSString *FLEXingConditionStringValue(id value) {
    if (!value || [value isKindOfClass:[NSNull class]]) return @"";
    if ([value isKindOfClass:[NSString class]]) return value;
    return [value description] ?: @"";
}

/// 转数字：NSNumber 直接取；字符串必须能完整解析成一个数字。
static BOOL FLEXingConditionDoubleValue(id value, double *out) {
    if ([value isKindOfClass:[NSNumber class]]) {
        *out = [(NSNumber *)value doubleValue];
        return YES;
    }
    if ([value isKindOfClass:[NSString class]]) {
        NSString *text = [(NSString *)value stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (text.length == 0) return NO;
        NSScanner *scanner = [NSScanner scannerWithString:text];
        double number = 0;
        if ([scanner scanDouble:&number] && scanner.isAtEnd) {
            *out = number;
            return YES;
        }
    }
    return NO;
}

/// 主体取值：subject 定对象，keyPath 非空再做 KVC。取值失败（含异常）返回 NO。
static BOOL FLEXingConditionResolveValue(FLEXingRuleCondition *condition, id target,
                                        id autoFallbackObject, id (^argumentAt)(NSUInteger index),
                                        id _Nullable *outValue) {
    id base = nil;
    switch (condition.subject) {
        case FLEXingConditionSubjectSelf:
            base = target;
            if (base == nil) return NO;
            if (condition.keyPath.length == 0) { *outValue = base; return YES; }
            @try {
                *outValue = [base valueForKeyPath:condition.keyPath];
                return YES;
            } @catch (__unused NSException *exception) {
                return NO;
            }
        case FLEXingConditionSubjectArgument: {
            if (!argumentAt || condition.argumentIndex < 1) return NO;
            base = argumentAt((NSUInteger)condition.argumentIndex);
            if (condition.keyPath.length == 0) { *outValue = base; return YES; }
            if (base == nil || [base isKindOfClass:[NSNull class]]) return NO;
            @try {
                *outValue = [base valueForKeyPath:condition.keyPath];
                return YES;
            } @catch (__unused NSException *exception) {
                return NO;
            }
        }
        case FLEXingConditionSubjectAuto:
        default: {
            if (condition.keyPath.length == 0) { *outValue = target; return target != nil; }
            BOOL evaluated = NO;
            @try {
                *outValue = [target valueForKeyPath:condition.keyPath];
                evaluated = YES;
            } @catch (__unused NSException *exception) {
                evaluated = NO;
            }
            if (evaluated) return YES;
            if (!autoFallbackObject) return NO;
            @try {
                *outValue = [autoFallbackObject valueForKeyPath:condition.keyPath];
                return YES;
            } @catch (__unused NSException *exception) {
                return NO;
            }
        }
    }
}

static BOOL FLEXingConditionEvaluateOne(FLEXingRuleCondition *condition, id target,
                                        id autoFallbackObject, id (^argumentAt)(NSUInteger index)) {
    // 自动主体 + 旧格式比较：逐字走旧实现，保证老规则行为一字不差。
    if (condition.subject == FLEXingConditionSubjectAuto && condition.keyPath.length > 0) {
        NSString *legacyExpected = FLEXingConditionLegacyExpected(condition);
        if (legacyExpected) {
            return FLEXingEvaluateLegacyCondition(condition.keyPath, legacyExpected, target, autoFallbackObject);
        }
    }

    id value = nil;
    if (!FLEXingConditionResolveValue(condition, target, autoFallbackObject, argumentAt, &value)) return NO;

    NSString *expected = condition.value;
    switch (condition.comparison) {
        case FLEXingConditionCompareTruthy:
            return FLEXingConditionIsTruthy(value);
        case FLEXingConditionCompareFalsy:
            return !FLEXingConditionIsTruthy(value);
        case FLEXingConditionCompareIsNil:
            return value == nil || [value isKindOfClass:[NSNull class]];
        case FLEXingConditionCompareNotNil:
            return value != nil && ![value isKindOfClass:[NSNull class]];
        case FLEXingConditionCompareKindOfClass: {
            if (FLEXingConditionHasVisibleText(expected) == NO) return NO;
            Class cls = NSClassFromString(expected);
            if (!cls) return NO;   // 类不存在：这一条永远不满足
            if (value == nil || [value isKindOfClass:[NSNull class]]) return NO;
            return [value isKindOfClass:cls];
        }
        case FLEXingConditionCompareEquals:
        case FLEXingConditionCompareNotEquals: {
            BOOL equal = NO;
            NSString *lower = expected.lowercaseString;
            if (expected.length == 0) {
                equal = [FLEXingConditionStringValue(value) isEqualToString:@""];
            } else if ([lower isEqualToString:@"yes"] || [lower isEqualToString:@"true"]) {
                equal = FLEXingConditionIsTruthy(value);
            } else if ([lower isEqualToString:@"no"] || [lower isEqualToString:@"false"] ||
                       [lower isEqualToString:@"nil"] || [lower isEqualToString:@"null"]) {
                equal = !FLEXingConditionIsTruthy(value);
            } else {
                double left = 0, right = 0;
                BOOL bothNumeric = FLEXingConditionDoubleValue(value, &left) &&
                                   FLEXingConditionDoubleValue(expected, &right);
                equal = bothNumeric ? (left == right)
                                    : [FLEXingConditionStringValue(value) isEqualToString:expected];
            }
            return condition.comparison == FLEXingConditionCompareEquals ? equal : !equal;
        }
        case FLEXingConditionCompareContains: {
            if (expected.length == 0) return NO;
            return [FLEXingConditionStringValue(value) rangeOfString:expected
                                                             options:NSCaseInsensitiveSearch].location != NSNotFound;
        }
        case FLEXingConditionCompareHasPrefix: {
            if (expected.length == 0) return NO;
            return [FLEXingConditionStringValue(value) rangeOfString:expected
                                                             options:(NSCaseInsensitiveSearch | NSAnchoredSearch)].location != NSNotFound;
        }
        case FLEXingConditionCompareHasSuffix: {
            if (expected.length == 0) return NO;
            return [FLEXingConditionStringValue(value) rangeOfString:expected
                                                             options:(NSCaseInsensitiveSearch | NSAnchoredSearch | NSBackwardsSearch)].location != NSNotFound;
        }
        case FLEXingConditionCompareGreater:
        case FLEXingConditionCompareGreaterOrEqual:
        case FLEXingConditionCompareLess:
        case FLEXingConditionCompareLessOrEqual: {
            double left = 0, right = 0;
            if (!FLEXingConditionDoubleValue(value, &left)) return NO;
            if (!FLEXingConditionDoubleValue(expected, &right)) return NO;
            switch (condition.comparison) {
                case FLEXingConditionCompareGreater:        return left > right;
                case FLEXingConditionCompareGreaterOrEqual: return left >= right;
                case FLEXingConditionCompareLess:           return left < right;
                default:                                    return left <= right;
            }
        }
        default:
            return NO;
    }
}

BOOL FLEXingEvaluateConditions(NSArray<FLEXingRuleCondition *> *conditions, BOOL matchAny,
                               id target, id autoFallbackObject, id (^argumentAt)(NSUInteger index)) {
    if (conditions.count == 0) return YES;
    for (FLEXingRuleCondition *condition in conditions) {
        if (![condition isKindOfClass:FLEXingRuleCondition.class]) {
            // 坏条目按不满足处理：宁可规则不生效，也绝不变成无条件生效。
            if (!matchAny) return NO;
            continue;
        }
        BOOL matched = NO;
        @try {
            matched = FLEXingConditionEvaluateOne(condition, target, autoFallbackObject, argumentAt);
        } @catch (__unused NSException *exception) {
            matched = NO;
        }
        if (matchAny) {
            if (matched) return YES;
        } else if (!matched) {
            return NO;
        }
    }
    return matchAny ? NO : YES;
}

// ─── FLEXingRule ─────────────────────────────────────────────────────────────

@implementation FLEXingRule

+ (instancetype)newLocalRuleForBundle:(NSString *)bundleID {
    FLEXingRule *r = [FLEXingRule new];
    r.ruleUUID          = [[NSUUID UUID] UUIDString];
    r.schemaVersion     = FLEXingRuleCurrentSchemaVersion;
    r.bundleIdentifier  = bundleID ?: @"";
    r.enabled           = YES;
    r.layer             = FLEXingRuleLayerL1;
    r.isClassMethod     = NO;
    // 默认视为已验证：规则多来自运行时真实方法签名（method_getTypeEncoding），
    // 默认关闭会导致新建规则不生效，需用户逐条手动打开。签名存疑时可在编辑器关闭暂存。
    r.abiValidated      = YES;
    r.action            = FLEXingRuleActionSkip;
    r.valueType         = FLEXingRuleValueTypeVoid;
    r.argumentIndex     = 0;
    r.sameClassIndex    = 0;
    r.siblingIndexTargeting = NO;
    r.singleHookOwner   = YES;
    r.recoverable       = YES;
    r.source            = FLEXingRuleSourceLocal;
    r.installPhase      = FLEXingRuleInstallPhaseConstructor;
    r.scope             = FLEXingRuleScopePersistent;
    r.hitCount          = 0;
    return r;
}

// ─── 反序列化 ─────────────────────────────────────────────────────────────────

+ (nullable instancetype)fromDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:NSDictionary.class]) return nil;

    // schema 版本检查：不支持的版本跳过（分支 48）
    NSInteger schemaVer = [dict[kSchemaVersion] integerValue];
    if (schemaVer > FLEXingRuleCurrentSchemaVersion) {
        NSLog(@"[FlexPatch] 跳过不支持的规则 schema 版本 %ld", (long)schemaVer);
        return nil;
    }

    FLEXingRule *r = [FLEXingRule new];

    // 必须字段
    r.ruleUUID = dict[kRuleUUID] ?: [[NSUUID UUID] UUIDString];
    r.schemaVersion = schemaVer > 0 ? schemaVer : FLEXingRuleCurrentSchemaVersion;
    r.bundleIdentifier = dict[kBundleIdentifier] ?: @"";

    // 可选字段
    r.name               = dict[kName];
    r.note               = dict[kNote];
    r.appVersionCreated  = dict[kAppVersionCreated];
    r.needsVersionReview = [dict[kNeedsVersionReview] boolValue];
    r.enabled            = dict[kEnabled] ? [dict[kEnabled] boolValue] : YES;

    r.layer         = (FLEXingRuleLayer)[dict[kLayer] integerValue];
    r.className     = dict[kClassName];
    r.selector      = dict[kSelector];
    r.isClassMethod = [dict[kIsClassMethod] boolValue];
    r.typeEncoding  = dict[kTypeEncoding];
    r.abiValidated  = [dict[kAbiValidated] boolValue];

    r.ancestorSignature = dict[kAncestorSignature];
    r.windowClass       = dict[kWindowClass];
    r.sameClassIndex    = [dict[kSameClassIndex] integerValue];
    r.siblingIndexTargeting = [dict[kSiblingIndexTargeting] boolValue];
    r.preciseTargeting  = [dict[kPreciseTargeting] boolValue];

    // 旧规则迁移：8 = 结束倒计时、9 = 触发跳过控件，两个动作已整体删除。
    // 目标类都是 L2 视图，统一迁移到「隐藏元素」，保证旧规则继续生效而不是错位成别的动作。
    NSInteger rawAction = [dict[kAction] integerValue];
    if (rawAction == 8 || rawAction == 9) {
        r.action = FLEXingRuleActionHidden;
        r.layer = FLEXingRuleLayerL2;
    } else {
        r.action = (FLEXingRuleAction)rawAction;
    }
    r.valueType     = (FLEXingRuleValueType)[dict[kValueType] integerValue];
    r.value         = dict[kValue];
    r.argumentIndex = [dict[kArgumentIndex] integerValue];

    // L3 回收目标
    NSArray *reclaimRaw = dict[kReclaimTargets];
    if ([reclaimRaw isKindOfClass:NSArray.class]) {
        NSMutableArray<FLEXingReclaimTarget *> *targets = [NSMutableArray array];
        for (id item in reclaimRaw) {
            FLEXingReclaimTarget *t = [FLEXingReclaimTarget fromDictionary:item];
            if (t) [targets addObject:t];
        }
        r.reclaimTargets = targets;
    }

    r.installPhase    = dict[kInstallPhase] ?: FLEXingRuleInstallPhaseConstructor;
    r.scope           = dict[kScope]        ?: FLEXingRuleScopePersistent;
    r.adFilterKeys    = dict[kAdFilterKeys];
    r.conditionKeyPath = dict[kConditionKeyPath];
    r.conditionValue   = dict[kConditionValue];

    // P3a：有 conditions → 用它，旧字段此时只是降级哨兵，不参与求值。
    id rawConditions = dict[kConditions];
    if ([rawConditions isKindOfClass:NSArray.class] && [(NSArray *)rawConditions count] > 0) {
        NSMutableArray<FLEXingRuleCondition *> *parsed = [NSMutableArray array];
        for (id item in (NSArray *)rawConditions) {
            FLEXingRuleCondition *condition = [FLEXingRuleCondition fromDictionary:item];
            if (condition) [parsed addObject:condition];
        }
        if (parsed.count == 0) {
            // 一条都解析不出：整条规则的条件视为丢失（绝不退化成「无条件生效」），交给校验拒绝安装。
            NSLog(@"[FlexPatch] 规则 %@ 的 conditions 全部解析失败，按「条件丢失」处理", r.ruleUUID);
            r.conditions = nil;
            r.conditionKeyPath = FLEXingRuleConditionsSentinelKeyPath;
            r.conditionValue = nil;
        } else {
            r.conditions = parsed;
            r.conditionsMatchAny = [dict[kConditionsMatchAny] boolValue];
            r.conditionKeyPath = nil;
            r.conditionValue = nil;
        }
    } else if ([r.conditionKeyPath isEqualToString:FLEXingRuleConditionsSentinelKeyPath]) {
        // 旧版本编辑并保存过一次：conditions 被白名单序列化丢掉了，只剩哨兵 → 继续保持「不生效」。
        r.conditions = nil;
        r.conditionValue = nil;
    }
    r.pinned           = [dict[kPinned] boolValue];
    r.singleHookOwner = dict[kSingleHookOwner] ? [dict[kSingleHookOwner] boolValue] : YES;
    r.recoverable     = dict[kRecoverable]  ? [dict[kRecoverable] boolValue] : YES;

    r.source            = (FLEXingRuleSource)[dict[kSource] integerValue];

    // 广告优先级决策层扩展字段：旧规则（无这些 key）一律落到安全缺省值。
    r.adType              = (FLEXingAdType)[dict[kAdType] integerValue];
    r.strategyRank        = (FLEXingAdStrategyRank)[dict[kStrategyRank] integerValue];
    r.detectionConfidence = [dict[kDetectionConfidence] integerValue];
    r.executionSafety     = dict[kExecutionSafety] ? (FLEXingAdExecutionSafety)[dict[kExecutionSafety] integerValue]
                                                    : FLEXingAdExecutionSafetyBlocked;
    r.pairedRuleUUID       = dict[kPairedRuleUUID];
    r.fallbackRuleUUID     = dict[kFallbackRuleUUID];
    r.verificationResult  = (FLEXingAdVerificationResult)[dict[kVerificationResult] integerValue];
    r.caseID               = dict[kCaseID];

    r.hitCount     = 0;
    r.installStatus = nil;
    if (rawAction == 8 || rawAction == 9) {
        // 迁移提示放在这里：上面会统一清空 installStatus，提前写会被覆盖。
        r.installStatus = @"旧动作已删除，已自动改为「隐藏元素」";
    }

    return r;
}

// ─── 序列化 ───────────────────────────────────────────────────────────────────

- (NSDictionary *)toDictionary {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[kSchemaVersion]    = @(self.schemaVersion);
    d[kRuleUUID]         = self.ruleUUID ?: @"";
    d[kBundleIdentifier] = self.bundleIdentifier ?: @"";
    d[kEnabled]          = @(self.enabled);
    d[kLayer]            = @(self.layer);
    d[kAction]           = @(self.action);
    d[kValueType]        = @(self.valueType);
    d[kSource]           = @(self.source);
    d[kInstallPhase]     = self.installPhase ?: FLEXingRuleInstallPhaseConstructor;
    d[kScope]            = self.scope        ?: FLEXingRuleScopePersistent;
    d[kSingleHookOwner]  = @(self.singleHookOwner);
    d[kRecoverable]      = @(self.recoverable);
    d[kIsClassMethod]    = @(self.isClassMethod);
    d[kAbiValidated]     = @(self.abiValidated);
    d[kArgumentIndex]    = @(self.argumentIndex);
    d[kSameClassIndex]   = @(self.sameClassIndex);
    if (self.siblingIndexTargeting) d[kSiblingIndexTargeting] = @YES;
    d[kNeedsVersionReview] = @(self.needsVersionReview);

    // 广告优先级决策层扩展字段：数值型一律写入（默认值本身就有意义，便于排序/展示）；
    // 字符串型沿用既有"仅在有值时写入"风格。
    d[kAdType]              = @(self.adType);
    d[kStrategyRank]        = @(self.strategyRank);
    d[kDetectionConfidence] = @(self.detectionConfidence);
    d[kExecutionSafety]     = @(self.executionSafety);
    d[kVerificationResult]  = @(self.verificationResult);
    if (self.pairedRuleUUID)   d[kPairedRuleUUID]   = self.pairedRuleUUID;
    if (self.fallbackRuleUUID) d[kFallbackRuleUUID] = self.fallbackRuleUUID;
    if (self.caseID)            d[kCaseID]            = self.caseID;

    if (self.name)              d[kName]              = self.name;
    if (self.note)              d[kNote]              = self.note;
    if (self.appVersionCreated) d[kAppVersionCreated] = self.appVersionCreated;
    if (self.className)         d[kClassName]         = self.className;
    if (self.selector)          d[kSelector]          = self.selector;
    if (self.typeEncoding)      d[kTypeEncoding]      = self.typeEncoding;
    if (self.value)             d[kValue]             = self.value;
    if (self.adFilterKeys)      d[kAdFilterKeys]      = self.adFilterKeys;

    // P3a：能无损表示成旧格式（1 条、自动主体、为真 / 为假 / 等于）就只写旧字段，
    // 旧客户端里的旧版本完全兼容；否则写 conditions + 降级哨兵（旧版本里一律不生效）。
    NSArray<FLEXingRuleCondition *> *effective = self.effectiveConditions;
    FLEXingRuleCondition *single = effective.count == 1 ? effective.firstObject : nil;
    NSString *legacyExpected = single ? FLEXingConditionLegacyExpected(single) : nil;
    BOOL losslessLegacy = single != nil &&
                          single.subject == FLEXingConditionSubjectAuto &&
                          single.keyPath.length > 0 &&
                          legacyExpected != nil &&
                          // 「等于空字符串」在旧格式里等于「只要求为真」，语义不同，不能降级
                          (single.comparison != FLEXingConditionCompareEquals || single.value.length > 0);
    if (losslessLegacy) {
        d[kConditionKeyPath] = single.keyPath;
        if (legacyExpected.length > 0) d[kConditionValue] = legacyExpected;
    } else if (effective.count > 0) {
        NSMutableArray *raw = [NSMutableArray arrayWithCapacity:effective.count];
        for (FLEXingRuleCondition *condition in effective) {
            [raw addObject:[condition toDictionary]];
        }
        d[kConditions] = raw;
        if (self.conditionsMatchAny) d[kConditionsMatchAny] = @YES;
        d[kConditionKeyPath] = FLEXingRuleConditionsSentinelKeyPath;
    } else if (self.conditionsLostInOldVersion) {
        d[kConditionKeyPath] = FLEXingRuleConditionsSentinelKeyPath;
    }
    if (self.pinned)            d[kPinned]            = @YES;
    if (self.ancestorSignature) d[kAncestorSignature] = self.ancestorSignature;
    if (self.windowClass)       d[kWindowClass]       = self.windowClass;
    if (self.preciseTargeting)  d[kPreciseTargeting]  = @YES;

    if (self.reclaimTargets.count > 0) {
        NSMutableArray *raw = [NSMutableArray array];
        for (FLEXingReclaimTarget *t in self.reclaimTargets) {
            [raw addObject:[t toDictionary]];
        }
        d[kReclaimTargets] = raw;
    }
    return d;
}

// 仅用于落盘：与 fromDictionary 缺省值相同的字段不写，读回来的值完全一致。
// 实测 3000 条规则可从约 2.9MB 降到约 1.4MB；toDictionary 保持完整语义，
// 供 AI 上下文 / 导出等会直接按字段名读取原始字典的调用方使用。
- (NSDictionary *)compactDictionary {
    NSMutableDictionary *d = [[self toDictionary] mutableCopy];
    if (self.enabled)              [d removeObjectForKey:kEnabled];
    if (self.valueType == FLEXingRuleValueTypeVoid)  [d removeObjectForKey:kValueType];
    if (self.source == FLEXingRuleSourceLocal)       [d removeObjectForKey:kSource];
    NSString *installPhase = self.installPhase ?: FLEXingRuleInstallPhaseConstructor;
    if ([installPhase isEqualToString:FLEXingRuleInstallPhaseConstructor]) [d removeObjectForKey:kInstallPhase];
    NSString *scope = self.scope ?: FLEXingRuleScopePersistent;
    if ([scope isEqualToString:FLEXingRuleScopePersistent]) [d removeObjectForKey:kScope];
    if (self.singleHookOwner)         [d removeObjectForKey:kSingleHookOwner];
    if (self.recoverable)             [d removeObjectForKey:kRecoverable];
    if (!self.isClassMethod)          [d removeObjectForKey:kIsClassMethod];
    if (!self.abiValidated)           [d removeObjectForKey:kAbiValidated];
    if (self.argumentIndex == 0)      [d removeObjectForKey:kArgumentIndex];
    if (self.sameClassIndex == 0)     [d removeObjectForKey:kSameClassIndex];
    if (!self.needsVersionReview)     [d removeObjectForKey:kNeedsVersionReview];
    if (self.adType == FLEXingAdTypeNone)                        [d removeObjectForKey:kAdType];
    if (self.strategyRank == FLEXingAdStrategyRankNone)          [d removeObjectForKey:kStrategyRank];
    if (self.detectionConfidence == 0)                           [d removeObjectForKey:kDetectionConfidence];
    if (self.executionSafety == FLEXingAdExecutionSafetyBlocked) [d removeObjectForKey:kExecutionSafety];
    if (self.verificationResult == FLEXingAdVerificationResultNotRun) [d removeObjectForKey:kVerificationResult];
    return d;
}

// ─── 命中条件（P3a）──────────────────────────────────────────────────────────

- (NSArray<FLEXingRuleCondition *> *)effectiveConditions {
    if (self.conditions.count > 0) return self.conditions;
    if (self.conditionKeyPath.length == 0) return @[];
    if ([self.conditionKeyPath isEqualToString:FLEXingRuleConditionsSentinelKeyPath]) return @[];
    // 旧字段 → 1 条自动主体条件，语义与 FLEXingEvaluateLegacyCondition 逐字一致
    FLEXingConditionComparison comparison = FLEXingConditionComparisonForLegacyValue(self.conditionValue);
    NSString *value = comparison == FLEXingConditionCompareEquals ? self.conditionValue : nil;
    return @[[FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectAuto
                                          argumentIndex:0
                                                keyPath:self.conditionKeyPath
                                             comparison:comparison
                                                  value:value]];
}

- (BOOL)hasConditions { return self.effectiveConditions.count > 0; }

- (BOOL)conditionsLostInOldVersion {
    return self.conditions.count == 0 &&
           [self.conditionKeyPath isEqualToString:FLEXingRuleConditionsSentinelKeyPath];
}

- (nullable NSString *)conditionsSummaryText {
    // 旧版本保存过一次、多条件丢了：列表里必须能看出来，否则用户会以为规则「莫名其妙不生效」。
    if (self.conditionsLostInOldVersion) return @"命中条件在旧版本里被保存丢失，需要重新设置";
    NSArray<FLEXingRuleCondition *> *effective = self.effectiveConditions;
    if (effective.count == 0) return nil;
    if (effective.count == 1) return [effective.firstObject summaryText];

    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:effective.count];
    for (FLEXingRuleCondition *condition in effective) {
        [parts addObject:[condition summaryText]];
    }
    return [NSString stringWithFormat:@"%lu 个条件（%@）：%@",
            (unsigned long)effective.count,
            self.conditionsMatchAny ? @"任一满足" : @"全部满足",
            [parts componentsJoinedByString:self.conditionsMatchAny ? @" 或 " : @" 且 "]];
}

- (nullable NSString *)conditionsValidationError {
    if (self.conditionsLostInOldVersion) {
        return @"多条件数据在旧版本里被保存丢失，请重新设置命中条件";
    }
    // 旧字段合成出来的条件不校验，保持旧行为（宁可让它按旧口径不命中，也不新增拦截）。
    if (self.conditions.count == 0) return nil;
    if (self.conditions.count > FLEXingRuleMaxConditions) {
        return [NSString stringWithFormat:@"命中条件最多 %lu 条", (unsigned long)FLEXingRuleMaxConditions];
    }
    NSUInteger index = 0;
    for (FLEXingRuleCondition *condition in self.conditions) {
        index++;
        NSString *error = [condition validationErrorForTypeEncoding:self.typeEncoding];
        if (!error) continue;
        return self.conditions.count > 1
            ? [NSString stringWithFormat:@"第 %lu 条：%@", (unsigned long)index, error]
            : error;
    }
    return nil;
}

- (BOOL)conditionsNeedForwarding {
    if (self.conditions.count == 0) return NO;
    NSArray<NSString *> *tokens = [FLEXingTypeEncoding typeTokensForTypeEncoding:self.typeEncoding];
    for (FLEXingRuleCondition *condition in self.conditions) {
        if (condition.subject != FLEXingConditionSubjectArgument) continue;
        if (condition.argumentIndex != 1) return YES;   // 第 2 个以后（含非法参数号，交给校验拒绝）
        if (tokens.count <= 3) return YES;              // 没有类型编码：保守走转发
        NSString *token = tokens[3];
        if (token.length == 0 || [token characterAtIndex:0] != '@') return YES;
    }
    return NO;
}

// ─── 去重键 ───────────────────────────────────────────────────────────────────

- (NSString *)deduplicationKey {
    NSString *cls = self.className ?: @"*";
    NSString *sel = self.selector  ?: @"*";
    // 必须带 bundle：从多个目标 App 沙盒导入规则时，不同 App 可能存在同类名规则，
    // 不带 bundle 会因为“同目标”而互相覆盖，导致某些 App 下看不到自己的规则。
    NSString *bundle = self.bundleIdentifier ?: @"";
    if (self.layer == FLEXingRuleLayerL1) {
        return [NSString stringWithFormat:@"%@|L1:%@.%@", bundle, cls, sel];
    } else if (self.layer == FLEXingRuleLayerL2) {
        // 精确规则和类级规则是不同目标：同类的“仅此处”规则不应覆盖“全部同类”。
        if (self.preciseTargeting) {
            // 同类兄弟按序号定位时，祖先链相同，去重键必须带上序号，否则
            // A/B/C/D 四条"仅此处"规则会互相覆盖，只剩最后一条。
            NSString *suffix = self.ancestorSignature ?: @"-";
            if (self.siblingIndexTargeting) {
                suffix = [suffix stringByAppendingFormat:@"#%ld", (long)self.sameClassIndex];
            }
            return [NSString stringWithFormat:@"%@|L2:%@#%@", bundle, cls, suffix];
        }
        return [NSString stringWithFormat:@"%@|L2:%@", bundle, cls];
    } else {
        return [NSString stringWithFormat:@"%@|L3:%@", bundle, cls];
    }
}

// ─── 验证 ─────────────────────────────────────────────────────────────────────

- (nullable NSString *)validationError {
    if (self.bundleIdentifier.length == 0) return @"规则缺少 bundleIdentifier";

    // P3a：多条件只覆盖 L1；条件本身不合法 / 在旧版本里丢失 → 拒绝安装（不是「无条件生效」）。
    if (self.layer == FLEXingRuleLayerL1) {
        NSString *conditionError = self.conditionsValidationError;
        if (conditionError) return conditionError;
    }

    if (self.layer == FLEXingRuleLayerL1) {
        if (self.className.length == 0)  return @"L1 规则缺少 className";
        if (self.selector.length == 0)   return @"L1 规则缺少 selector";
        if (self.typeEncoding.length == 0) return @"L1 规则缺少 typeEncoding，请重新从方法列表选取";

        // 结构体返回值只对精确 CGRect 开口子；其他结构体 / 变参 / 位域继续拒绝。
        if (self.typeEncoding.length > 0) {
            char retType = self.typeEncoding.UTF8String[0];
            if (retType == '{' && !FLEXingRuleTypeEncodingIsCGRect(self.typeEncoding)) {
                return @"不支持结构体返回值（仅精确 CGRect 可用），请选其他方法";
            }
            if (retType == '(' || retType == 'b') {
                return @"不支持联合体 / 位域返回值，请选其他方法";
            }
            // 变参方法（含 "..." 类型编码时 method_getNumberOfArguments 不可信，保守拒绝）
        }

        if (!self.abiValidated) return @"该签名族尚未在实机验证（abiValidated=NO），安装前请确认";
        // 新增的 ABI 敏感类型只允许手选方法且 value 合法；解析失败宁可不装。
        if (self.valueType == FLEXingRuleValueTypeCGRect &&
            !FLEXingRuleTypeEncodingIsCGRect(self.typeEncoding)) {
            return @"CGRect 规则要求 typeEncoding 精确匹配 CGRect 返回值";
        }
        if (self.valueType == FLEXingRuleValueTypeClass &&
            self.typeEncoding.UTF8String[0] != '#') {
            return @"Class 规则要求 typeEncoding 返回类型为 #";
        }
    }

    if (self.layer == FLEXingRuleLayerL2 && self.className.length == 0) {
        return @"L2 规则缺少 className";
    }

    // 广告优先级决策层新增动作的层级/准入硬门禁：防止手工拼装或导入时
    // 把动作放在错误层级，或遗漏 S2/F5 的必要上下文而导致装上了但行为异常。
    if (self.action == FLEXingRuleActionSkipAdInsertion ||
        self.action == FLEXingRuleActionInvokeAdFinish) {
        if (self.layer != FLEXingRuleLayerL1) {
            return @"拦截广告插入点 / 触发结束跳过属于方法层（L1）动作，请检查规则层级";
        }
    }
    if (self.action == FLEXingRuleActionInvokeAdFinish) {
        if (self.value.length == 0 || [self.value containsString:@":"]) {
            return @"InvokeAdFinish 需要在 value 中填写 0 参数、返回 void 的结束/跳过 selector";
        }
        if ([self.value isEqualToString:self.selector]) {
            return @"结束/跳过 selector 不能与规则自身 hook 的 selector 相同（会无限递归）";
        }
    }
    if (self.action == FLEXingRuleActionCollapseAdCell) {
        if (self.layer != FLEXingRuleLayerL2) {
            return @"广告 Cell 受控坍陷属于视图层（L2）动作，请检查规则层级";
        }
        // §6.3 F5 准入条件②：类级坍陷影响该 cell 类的全部实例，置信度不足不放行。
        if (self.detectionConfidence < 80) {
            return @"广告 Cell 受控坍陷要求识别置信度 ≥ 80，当前置信度不足，拒绝安装";
        }
        if (!self.recoverable) {
            return @"广告 Cell 受控坍陷必须标记为可恢复（recoverable=YES）";
        }
    }

    // 批次 3 新增：F4 硬门禁（§6.3 F4 准入条件①）——数量/行高成对规则必须
    // 互相绑定 pairedRuleUUID，禁止单独安装；配对的另一侧是否真实存在/启用，
    // 由安装时机（FLEXingRuleInstaller / FLEXingViewEngine）再做一次运行时核验，
    // 这里只负责拒绝"完全没有配对意图"的规则。
    if (self.action == FLEXingRuleActionReclaimRowHeight && self.pairedRuleUUID.length == 0) {
        return @"ReclaimRowHeight 必须配对一条数量规则（pairedRuleUUID），不可单独安装";
    }
    return nil;
}

// ─── NSCopying ────────────────────────────────────────────────────────────────

- (id)copyWithZone:(nullable NSZone *)zone {
    return [FLEXingRule fromDictionary:[self toDictionary]];
}

@end

// ─── 用途分类与展示名 ────────────────────────────────────────────────────────

FLEXingRuleCategory FLEXingRuleCategoryForAction(FLEXingRuleAction action) {
    switch (action) {
        case FLEXingRuleActionSkip:
        case FLEXingRuleActionReturnValue:
        case FLEXingRuleActionSetArgument:
        case FLEXingRuleActionCallOrigThenOverride:
        case FLEXingRuleActionFilterAdItems:
        case FLEXingRuleActionAutoCleanAdSubviews:
        case FLEXingRuleActionBlockAdHosts:
        case FLEXingRuleActionSkipAdInsertion:
        case FLEXingRuleActionInvokeAdFinish:
        case FLEXingRuleActionHideWebAd:
            return FLEXingRuleCategoryMethod;

        case FLEXingRuleActionHidden:
        case FLEXingRuleActionAlphaZero:
        case FLEXingRuleActionDisableInteraction:
        case FLEXingRuleActionRemoveFromSuperview:
        case FLEXingRuleActionPersistentHidden:
        case FLEXingRuleActionCollapseAdCell:
            return FLEXingRuleCategoryElement;

        case FLEXingRuleActionReclaimConstraints:
        case FLEXingRuleActionReclaimFrame:
        case FLEXingRuleActionReclaimRowHeight:
            return FLEXingRuleCategoryLayout;

        default:
            return FLEXingRuleCategoryElement;
    }
}

NSInteger FLEXingIndexOfMatchingRule(FLEXingRule *rule, NSArray<FLEXingRule *> *rules) {
    for (NSUInteger index = 0; index < rules.count; index++) {
        FLEXingRule *existing = rules[index];
        if (existing.ruleUUID.length && [existing.ruleUUID isEqualToString:rule.ruleUUID]) {
            return (NSInteger)index;
        }
        if ([existing.bundleIdentifier isEqualToString:rule.bundleIdentifier] &&
            [[existing deduplicationKey] isEqualToString:[rule deduplicationKey]]) {
            return (NSInteger)index;
        }
    }
    return -1;
}

NSString *FLEXingRuleActionDisplayName(FLEXingRuleAction action) {
    switch (action) {
        case FLEXingRuleActionSkip:                return @"跳过方法";
        case FLEXingRuleActionReturnValue:         return @"覆盖返回值";
        case FLEXingRuleActionSetArgument:         return @"修改参数";
        case FLEXingRuleActionCallOrigThenOverride:return @"调用后覆盖";
        case FLEXingRuleActionHidden:              return @"隐藏元素";
        case FLEXingRuleActionAlphaZero:           return @"透明元素";
        case FLEXingRuleActionDisableInteraction:  return @"禁用交互";
        case FLEXingRuleActionRemoveFromSuperview: return @"移除视图";
        case FLEXingRuleActionReclaimConstraints:  return @"约束归零";
        case FLEXingRuleActionReclaimFrame:        return @"frame 归零";
        case FLEXingRuleActionReclaimRowHeight:    return @"行高归零";
        case FLEXingRuleActionFilterAdItems:       return @"过滤广告条目";
        case FLEXingRuleActionAutoCleanAdSubviews: return @"自动清扫广告子视图";
        case FLEXingRuleActionPersistentHidden:    return @"持久隐藏";
        case FLEXingRuleActionBlockAdHosts:        return @"拦截广告域名";
        case FLEXingRuleActionHideWebAd:           return @"隐藏网页广告元素";
        case FLEXingRuleActionSkipAdInsertion:      return @"拦截广告插入点";
        case FLEXingRuleActionInvokeAdFinish:       return @"触发已验证的结束/跳过";
        case FLEXingRuleActionCollapseAdCell:       return @"广告 Cell 受控坍陷";
        default:                                   return @"未知动作";
    }
}

NSString *FLEXingRuleLayerShortName(FLEXingRuleLayer layer) {
    switch (layer) {
        case FLEXingRuleLayerL1: return @"L1";
        case FLEXingRuleLayerL2: return @"L2";
        case FLEXingRuleLayerL3: return @"L3";
        default:                 return @"—";
    }
}

// ─── 值类型 ───────────────────────────────────────────────────────────────────

FLEXingRuleValueType FLEXingRuleValueTypeForTypeEncoding(NSString *encoding) {
    if (encoding.length == 0) return FLEXingRuleValueTypeVoid;

    unichar c = [encoding characterAtIndex:0];
    // 属性编码形如 T@"NSString",&,N,V_name：跳过 T 取真实类型
    if (c == 'T' && encoding.length > 1) {
        c = [encoding characterAtIndex:1];
    }
    switch (c) {
        case 'v': return FLEXingRuleValueTypeVoid;
        case 'B': case 'c': case 'C': return FLEXingRuleValueTypeBoolean;
        case 'i': case 'I': case 's': case 'S':
        case 'l': case 'L': case 'q': case 'Q': return FLEXingRuleValueTypeInteger;
        case 'f': case 'd': return FLEXingRuleValueTypeFloating;
        case '@': return FLEXingRuleValueTypeObject;
        case '#': return FLEXingRuleValueTypeClass;
        case '*': case ':': return FLEXingRuleValueTypeString;
        default: {
            // 只对 CGRect 开口子：其他结构体（CGPoint/CGSize/自定义 struct）继续保持
            // 阶段1拒绝，避免为单个规则引入任意 ABI 分支。
            if (FLEXingRuleTypeEncodingIsCGRect(encoding)) return FLEXingRuleValueTypeCGRect;
            return FLEXingRuleValueTypeVoid;
        }
    }
}

BOOL FLEXingRuleTypeEncodingIsCGRect(NSString *encoding) {
    if (encoding.length == 0) return NO;
    const char *enc = encoding.UTF8String;
    if (enc[0] == 'T' && enc[1] != '\0') enc++; // 属性编码 T{CGRect=...}
    if (enc[0] != '{') return NO;
    const char *cgrect = @encode(CGRect);
    size_t length = strlen(cgrect);
    // method_getTypeEncoding 会在返回类型后紧跟堆栈偏移数字，做前缀比较即可。
    return strncmp(enc, cgrect, length) == 0;
}

Class FLEXingRuleClassFromLiteral(NSString *literal) {
    NSString *name = literal ?: @"";
    if (name.length == 0 ||
        [name isEqualToString:@"nil"] ||
        [name isEqualToString:@"Nil"] ||
        [name isEqualToString:@"(FLNULL)"]) return Nil;
    return NSClassFromString(name);
}

CGRect FLEXingRuleCGRectFromLiteral(NSString *literal) {
    if (literal.length == 0) return CGRectZero;
    const char *str = literal.UTF8String;
    double x = 0, y = 0, w = 0, h = 0;
    // NSStringFromCGRect: {{x, y}, {w, h}}
    if (sscanf(str, "{{ %lf , %lf } , { %lf , %lf }}", &x, &y, &w, &h) == 4) {
        return CGRectMake((CGFloat)x, (CGFloat)y, (CGFloat)w, (CGFloat)h);
    }
    // 手工简写：{x,y,w,h}
    if (sscanf(str, "{ %lf , %lf , %lf , %lf }", &x, &y, &w, &h) == 4) {
        return CGRectMake((CGFloat)x, (CGFloat)y, (CGFloat)w, (CGFloat)h);
    }
    return CGRectZero;
}

NSString *FLEXingRuleValueTypeShortName(FLEXingRuleValueType type) {
    switch (type) {
        case FLEXingRuleValueTypeVoid:     return @"void";
        case FLEXingRuleValueTypeObject:   return @"id";
        case FLEXingRuleValueTypeBoolean:  return @"BOOL";
        case FLEXingRuleValueTypeInteger:  return @"int";
        case FLEXingRuleValueTypeFloating: return @"double";
        case FLEXingRuleValueTypeString:   return @"NSString";
        case FLEXingRuleValueTypeNull:     return @"nil";
        case FLEXingRuleValueTypeClass:    return @"Class";
        case FLEXingRuleValueTypeCGRect:   return @"CGRect";
        default:                           return @"void";
    }
}

NSString *FLEXingRuleDefaultValueForValueType(FLEXingRuleValueType type) {
    switch (type) {
        case FLEXingRuleValueTypeVoid:     return @"";
        case FLEXingRuleValueTypeObject:   return @"nil";
        case FLEXingRuleValueTypeBoolean:  return @"YES";
        case FLEXingRuleValueTypeInteger:  return @"0";
        case FLEXingRuleValueTypeFloating: return @"0";
        case FLEXingRuleValueTypeString:   return @"";
        case FLEXingRuleValueTypeNull:     return @"nil";
        case FLEXingRuleValueTypeClass:    return @"nil";
        case FLEXingRuleValueTypeCGRect:   return @"{0,0,0,0}";
        default:                           return @"";
    }
}

NSArray<NSString *> *FLEXingRulePresetValuesForValueType(FLEXingRuleValueType type) {
    switch (type) {
        case FLEXingRuleValueTypeBoolean: return @[@"YES", @"NO"];
        case FLEXingRuleValueTypeNull:    return @[@"nil"];
        case FLEXingRuleValueTypeCGRect:  return @[@"{0,0,0,0}"];
        default:                          return @[];
    }
}

NSString *FLEXingRuleInstallStatusDisplayText(NSString *status, BOOL enabled) {
    if (status.length == 0) return enabled ? @"待安装" : @"已禁用";
    if ([status isEqualToString:@"installed"])            return @"已安装";
    if ([status isEqualToString:@"installedForward"])     return @"已安装（兼容模式，较慢）";
    // 借鉴 appfix：「等待」和「装不上」要说清原因，用户才知道该等还是该改规则
    if ([status isEqualToString:@"classNotFound"])        return @"类未加载（加载后自动重试）";
    if ([status isEqualToString:@"methodNotFound"])       return @"方法不存在（分类未加载或 App 已更新）";
    if ([status isEqualToString:@"hookFailed"])           return @"Hook 失败";
    if ([status isEqualToString:@"signatureMismatch"])    return @"签名不一致";
    if ([status isEqualToString:@"unsupportedSignature"]) return @"签名不支持";
    if ([status isEqualToString:@"needsReboot"])          return @"需重启生效";
    if ([status isEqualToString:@"unvalidated"])          return @"未校验";
    if ([status isEqualToString:@"queued"])               return @"等页面出现后安装";
    if ([status isEqualToString:@"pending"])              return @"已装载（等待命中）";
    if ([status isEqualToString:@"disabled"])             return @"已禁用";
    return status;
}

// ─── 广告优先级决策层展示名（§7.2，骨架新增）──────────────────────────

NSString *FLEXingAdTypeDisplayName(FLEXingAdType type) {
    switch (type) {
        case FLEXingAdTypeNone:         return @"未判定";
        case FLEXingAdTypeLaunch:       return @"启动广告";
        case FLEXingAdTypeFeed:         return @"信息流广告";
        case FLEXingAdTypeBanner:       return @"横幅广告";
        case FLEXingAdTypeInterstitial: return @"插屏广告";
        case FLEXingAdTypeFloating:     return @"浮窗广告";
        case FLEXingAdTypeEmbedded:     return @"正文内嵌广告";
        default:                        return @"未判定";
    }
}

NSString *FLEXingAdVerificationResultDisplayName(FLEXingAdVerificationResult result) {
    switch (result) {
        case FLEXingAdVerificationResultNotRun:  return @"未验证";
        case FLEXingAdVerificationResultPass:    return @"验证通过";
        case FLEXingAdVerificationResultPartial: return @"部分生效";
        case FLEXingAdVerificationResultFail:    return @"验证失败";
        case FLEXingAdVerificationResultCrashed: return @"触发崩溃";
        default:                                 return @"未验证";
    }
}

NSString *FLEXingAdStrategyRankShortName(FLEXingAdStrategyRank rank) {
    switch (rank) {
        case FLEXingAdStrategyRankNone: return @"—";
        case FLEXingAdStrategyRankS0:   return @"S0";
        case FLEXingAdStrategyRankS1:   return @"S1";
        case FLEXingAdStrategyRankS2:   return @"S2";
        case FLEXingAdStrategyRankS3:   return @"S3";
        case FLEXingAdStrategyRankS4:   return @"S4";
        case FLEXingAdStrategyRankF0:   return @"F0";
        case FLEXingAdStrategyRankF1:   return @"F1";
        case FLEXingAdStrategyRankF2:   return @"F2";
        case FLEXingAdStrategyRankF3:   return @"F3";
        case FLEXingAdStrategyRankF4:   return @"F4";
        case FLEXingAdStrategyRankF5:   return @"F5";
        case FLEXingAdStrategyRankF6:   return @"F6";
        default:                        return @"—";
    }
}

// ─── 条件模块自检（P3a §7）───────────────────────────────────────────────────
// 纯模型层，不需要注入、不需要目标 App：Manager「设置 → 数据与诊断 → 命中条件自检」直接调用。

@interface FLEXingConditionSelfTestObject : NSObject
@property (nonatomic) BOOL isAd;
@property (nonatomic, copy) NSString *title;
@property (nonatomic) NSInteger count;
@end
@implementation FLEXingConditionSelfTestObject
@end

/// 取值必抛异常的对象：验证「KVC 抛异常 = 这一条不满足」。
@interface FLEXingConditionSelfTestThrower : NSObject
@end
@implementation FLEXingConditionSelfTestThrower
- (id)valueForUndefinedKey:(NSString *)key {
    @throw [NSException exceptionWithName:NSUndefinedKeyException reason:key userInfo:nil];
}
@end

/// 自检用：把「参数值数组」变成 argumentAt 回调（下标从 1 起，越界返回 nil）。
static id (^FLEXingConditionArgs(NSArray *values))(NSUInteger index) {
    NSArray *captured = [values copy];
    return ^id(NSUInteger index) {
        return (index >= 1 && index <= captured.count) ? captured[index - 1] : nil;
    };
}

NSString *FLEXingRuleConditionSelfTestReport(void) {
    NSMutableString *out = [NSMutableString string];
    __block NSUInteger pass = 0, fail = 0;
    void (^check)(BOOL, NSString *) = ^(BOOL ok, NSString *title) {
        if (ok) pass++; else fail++;
        [out appendFormat:@"%@ %@\n", ok ? @"✅" : @"❌", title];
    };

    [out appendFormat:@"命中条件自检 · %@\n\n", [NSDate date]];

    FLEXingConditionSelfTestObject *target = [FLEXingConditionSelfTestObject new];
    target.isAd = YES;
    target.title = @"vip ad";
    target.count = 3;
    NSDictionary *arg1 = @{@"adFlag": @YES};

    // 1. 旧口径等价：旧字段合成条件 vs 旧实现，12 组输入逐字对比
    {
        NSArray<NSArray<NSString *> *> *cases = @[
            @[@"isAd", @""], @[@"isAd", @"yes"], @[@"isAd", @"no"], @[@"isAd", @"0"], @[@"isAd", @"1"],
            @[@"title", @""], @[@"title", @"vip ad"], @[@"title", @"ad"], @[@"title", @"VIP AD"],
            @[@"count", @"3"], @[@"count", @"0"],
            @[@"adFlag", @""],   // self 取不到 → 回退第 1 个对象参数
        ];
        NSUInteger same = 0;
        NSMutableArray<NSString *> *diff = [NSMutableArray array];
        for (NSArray<NSString *> *pair in cases) {
            NSString *keyPath = pair[0];
            NSString *expected = pair[1].length > 0 ? pair[1] : nil;
            BOOL legacy = FLEXingEvaluateLegacyCondition(keyPath, expected, target, arg1);
            FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:@"selftest"];
            rule.layer = FLEXingRuleLayerL1;
            rule.typeEncoding = @"B@:@@@";
            rule.conditionKeyPath = keyPath;
            rule.conditionValue = expected;
            BOOL synthesized = FLEXingEvaluateConditions(rule.effectiveConditions, NO, target, arg1, nil);
            if (legacy == synthesized) same++;
            else [diff addObject:[NSString stringWithFormat:@"%@=%@(旧 %d/新 %d)", keyPath, expected ?: @"", legacy, synthesized]];
        }
        check(same == cases.count, same == cases.count
              ? [NSString stringWithFormat:@"旧口径等价：%lu/%lu 组与旧实现完全一致",
                 (unsigned long)same, (unsigned long)cases.count]
              : [NSString stringWithFormat:@"旧口径等价：只有 %lu/%lu 组一致（%@）",
                 (unsigned long)same, (unsigned long)cases.count, [diff componentsJoinedByString:@"，"]]);
    }

    // 2. 比较方式
    {
        FLEXingRuleCondition *selfTruthy = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectSelf
                                                                       argumentIndex:0 keyPath:@"isAd"
                                                                          comparison:FLEXingConditionCompareTruthy value:nil];
        check(FLEXingEvaluateConditions(@[selfTruthy], NO, target, nil, nil), @"self.isAd 为真");

        FLEXingRuleCondition *argContains = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                        argumentIndex:3 keyPath:nil
                                                                           comparison:FLEXingConditionCompareContains value:@"VIP"];
        check(FLEXingEvaluateConditions(@[argContains], NO, target, nil, FLEXingConditionArgs(@[@"a", @"b", @"x-vip-y"])),
              @"参数 #3 包含 “VIP”（不区分大小写）");

        FLEXingRuleCondition *arg3Prefix = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                      argumentIndex:3 keyPath:nil
                                                                         comparison:FLEXingConditionCompareHasPrefix value:@"x-"];
        FLEXingRuleCondition *arg3Suffix = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                      argumentIndex:3 keyPath:nil
                                                                         comparison:FLEXingConditionCompareHasSuffix value:@"-Y"];
        check(FLEXingEvaluateConditions(@[arg3Prefix, arg3Suffix], NO, target, nil, FLEXingConditionArgs(@[@"a", @"b", @"x-vip-y"])),
              @"开头是 / 结尾是（不区分大小写）");

        FLEXingRuleCondition *boolFalse = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                      argumentIndex:2 keyPath:nil
                                                                         comparison:FLEXingConditionCompareFalsy value:nil];
        check(FLEXingEvaluateConditions(@[boolFalse], NO, target, nil, FLEXingConditionArgs(@[@"a", @NO])), @"BOOL 参数 #2 为假");

        FLEXingRuleCondition *intGreater = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                      argumentIndex:2 keyPath:nil
                                                                         comparison:FLEXingConditionCompareGreater value:@"5"];
        check(FLEXingEvaluateConditions(@[intGreater], NO, target, nil, FLEXingConditionArgs(@[@"a", @9])), @"整数参数 #2 大于 5");
        check(!FLEXingEvaluateConditions(@[intGreater], NO, target, nil, FLEXingConditionArgs(@[@"a", @3])), @"整数参数 #2 不大于 5");

        FLEXingRuleCondition *doubleLessEqual = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                            argumentIndex:1 keyPath:nil
                                                                               comparison:FLEXingConditionCompareLessOrEqual value:@"1.5"];
        check(FLEXingEvaluateConditions(@[doubleLessEqual], NO, target, nil, FLEXingConditionArgs(@[@1.25])), @"小数参数 #1 不大于 1.5");

        FLEXingRuleCondition *kindOf = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                   argumentIndex:1 keyPath:nil
                                                                      comparison:FLEXingConditionCompareKindOfClass value:@"NSString"];
        check(FLEXingEvaluateConditions(@[kindOf], NO, target, nil, FLEXingConditionArgs(@[@"x"])), @"参数 #1 类型是 NSString");
        check(!FLEXingEvaluateConditions(@[kindOf], NO, target, nil, FLEXingConditionArgs(@[@1])), @"参数 #1 是 NSNumber → 类型是 NSString 不满足");

        FLEXingRuleCondition *isNil = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                  argumentIndex:2 keyPath:nil
                                                                     comparison:FLEXingConditionCompareIsNil value:nil];
        check(FLEXingEvaluateConditions(@[isNil], NO, target, nil, FLEXingConditionArgs(@[@"a"])), @"参数 #2 为空（越界取不到）");
        FLEXingRuleCondition *notNil = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                   argumentIndex:1 keyPath:nil
                                                                      comparison:FLEXingConditionCompareNotNil value:nil];
        check(FLEXingEvaluateConditions(@[notNil], NO, target, nil, FLEXingConditionArgs(@[@"a"])), @"参数 #1 非空");

        FLEXingRuleCondition *numericEquals = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                          argumentIndex:1 keyPath:nil
                                                                             comparison:FLEXingConditionCompareEquals value:@"1.0"];
        check(FLEXingEvaluateConditions(@[numericEquals], NO, target, nil, FLEXingConditionArgs(@[@1])), @"两边都是数字时「等于」按数值比（@1 = 1.0）");

        FLEXingRuleCondition *stringEquals = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                         argumentIndex:1 keyPath:nil
                                                                            comparison:FLEXingConditionCompareEquals value:@"VIP"];
        check(!FLEXingEvaluateConditions(@[stringEquals], NO, target, nil, FLEXingConditionArgs(@[@"vip"])), @"「等于」区分大小写");

        FLEXingRuleCondition *notEquals = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                      argumentIndex:1 keyPath:nil
                                                                         comparison:FLEXingConditionCompareNotEquals value:@"vip"];
        check(FLEXingEvaluateConditions(@[notEquals], NO, target, nil, FLEXingConditionArgs(@[@"ad"])), @"不等于");

        FLEXingRuleCondition *unknownClass = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                         argumentIndex:1 keyPath:nil
                                                                            comparison:FLEXingConditionCompareKindOfClass
                                                                                 value:@"FLEXingNoSuchClass_zzz"];
        check(!FLEXingEvaluateConditions(@[unknownClass], NO, target, nil, FLEXingConditionArgs(@[@"x"])), @"类型是：类不存在时永远不满足");

        // 组内属性（参数是对象，keyPath 取属性）
        FLEXingRuleCondition *argKeyPath = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                       argumentIndex:1 keyPath:@"length"
                                                                          comparison:FLEXingConditionCompareEquals value:@"3"];
        check(FLEXingEvaluateConditions(@[argKeyPath], NO, target, nil, FLEXingConditionArgs(@[@"abc"])), @"参数 #1.length 等于 3");
    }

    // 3. 全部满足 / 任一满足
    {
        FLEXingRuleCondition *a = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectSelf
                                                               argumentIndex:0 keyPath:@"isAd"
                                                                  comparison:FLEXingConditionCompareTruthy value:nil];
        FLEXingRuleCondition *b = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                               argumentIndex:1 keyPath:nil
                                                                  comparison:FLEXingConditionCompareContains value:@"vip"];
        check(FLEXingEvaluateConditions(@[a, b], NO, target, nil, FLEXingConditionArgs(@[@"x-vip"])), @"全部满足：两条都成立");
        check(!FLEXingEvaluateConditions(@[a, b], NO, target, nil, FLEXingConditionArgs(@[@"x-ad"])), @"全部满足：一条不成立即不命中");
        check(FLEXingEvaluateConditions(@[a, b], YES, target, nil, FLEXingConditionArgs(@[@"x-ad"])), @"任一满足：一条成立即命中");

        // 两条都不成立：换成 self.count 大于 100（假）+ 参数不含 vip（假）
        FLEXingRuleCondition *c = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectSelf
                                                               argumentIndex:0 keyPath:@"count"
                                                                  comparison:FLEXingConditionCompareGreater value:@"100"];
        check(!FLEXingEvaluateConditions(@[c, b], YES, target, nil, FLEXingConditionArgs(@[@"x-ad"])),
              @"任一满足：两条都不成立时不命中");
    }

    // 4. KVC 抛异常 → 这一条不满足
    {
        FLEXingConditionSelfTestThrower *thrower = [FLEXingConditionSelfTestThrower new];
        FLEXingRuleCondition *condition = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectSelf
                                                                      argumentIndex:0 keyPath:@"whatever"
                                                                         comparison:FLEXingConditionCompareTruthy value:nil];
        BOOL result = YES;
        @try {
            result = FLEXingEvaluateConditions(@[condition], NO, thrower, nil, nil);
        } @catch (__unused NSException *e) {
            result = YES;   // 抛到外面就是失败
        }
        check(result == NO, @"取值抛异常：按不满足处理，异常不向上抛");
    }

    // 5. 校验文案
    {
        NSString *encoding = @"B@:@@@";
        FLEXingRuleCondition *badIndex = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                     argumentIndex:0 keyPath:nil
                                                                        comparison:FLEXingConditionCompareTruthy value:nil];
        check([badIndex validationErrorForTypeEncoding:encoding] != nil, @"校验：参数号要从 1 开始");

        FLEXingRuleCondition *tooFar = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                    argumentIndex:4 keyPath:nil
                                                                       comparison:FLEXingConditionCompareTruthy value:nil];
        NSString *tooFarText = [tooFar validationErrorForTypeEncoding:encoding];
        check([tooFarText containsString:@"只有 3 个参数"], [NSString stringWithFormat:@"校验：参数号越界（%@）", tooFarText ?: @"没报错"]);

        FLEXingRuleCondition *zeroArg = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                     argumentIndex:1 keyPath:nil
                                                                        comparison:FLEXingConditionCompareTruthy value:nil];
        check([zeroArg validationErrorForTypeEncoding:@"v@:"] != nil, @"校验：0 参数方法上写参数条件被拒绝");

        FLEXingRuleCondition *space = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectSelf
                                                                   argumentIndex:0 keyPath:@"is Ad"
                                                                      comparison:FLEXingConditionCompareTruthy value:nil];
        check([space validationErrorForTypeEncoding:encoding] != nil, @"校验：属性名不能含空格");

        FLEXingRuleCondition *deep = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectSelf
                                                                  argumentIndex:0 keyPath:@"a.b.c.d.e"
                                                                     comparison:FLEXingConditionCompareTruthy value:nil];
        check([deep validationErrorForTypeEncoding:encoding] != nil, @"校验：属性路径最多 4 段");

        FLEXingRuleCondition *nonObject = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                       argumentIndex:1 keyPath:@"length"
                                                                          comparison:FLEXingConditionCompareTruthy value:nil];
        NSString *nonObjectText = [nonObject validationErrorForTypeEncoding:@"v@:B"];
        check([nonObjectText containsString:@"不是对象"], [NSString stringWithFormat:@"校验：非对象参数不能取属性（%@）", nonObjectText ?: @"没报错"]);

        FLEXingRuleCondition *structArg = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                       argumentIndex:1 keyPath:nil
                                                                          comparison:FLEXingConditionCompareTruthy value:nil];
        NSString *structText = [structArg validationErrorForTypeEncoding:
            [NSString stringWithFormat:@"v@:%sB", @encode(CGRect)]];
        check([structText containsString:@"结构体"], [NSString stringWithFormat:@"校验：结构体参数不能当条件（%@）", structText ?: @"没报错"]);

        FLEXingRuleCondition *notNumber = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                       argumentIndex:2 keyPath:nil
                                                                          comparison:FLEXingConditionCompareGreater value:@"abc"];
        check([notNumber validationErrorForTypeEncoding:encoding] != nil, @"校验：大于 / 小于只能比数字");

        FLEXingRuleCondition *missingValue = [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                                                        argumentIndex:2 keyPath:nil
                                                                           comparison:FLEXingConditionCompareContains value:nil];
        check([missingValue validationErrorForTypeEncoding:encoding] != nil, @"校验：需要值的比较要填值");

        NSMutableArray<FLEXingRuleCondition *> *many = [NSMutableArray array];
        for (NSUInteger i = 0; i < FLEXingRuleMaxConditions + 1; i++) {
            [many addObject:[FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectSelf
                                                          argumentIndex:0 keyPath:@"isAd"
                                                             comparison:FLEXingConditionCompareTruthy value:nil]];
        }
        FLEXingRule *manyRule = [FLEXingRule newLocalRuleForBundle:@"selftest"];
        manyRule.layer = FLEXingRuleLayerL1;
        manyRule.typeEncoding = encoding;
        manyRule.conditions = many;
        check([manyRule.conditionsValidationError containsString:@"最多"],
              [NSString stringWithFormat:@"校验：最多 %lu 条", (unsigned long)FLEXingRuleMaxConditions]);
    }

    // 6. 序列化往返与降级哨兵
    {
        FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:@"selftest"];
        rule.layer = FLEXingRuleLayerL1;
        rule.className = @"FLEXingConditionSelfTestObject";
        rule.selector = @"flexingConditionTest:a:b:";
        rule.typeEncoding = @"B@:@@@";
        rule.conditions = @[
            [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectSelf
                                         argumentIndex:0 keyPath:@"isAd"
                                            comparison:FLEXingConditionCompareTruthy value:nil],
            [FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                         argumentIndex:2 keyPath:nil
                                            comparison:FLEXingConditionCompareContains value:@"vip"],
        ];
        NSDictionary *dict = [rule toDictionary];
        check([dict[kConditions] isKindOfClass:NSArray.class] && [dict[kConditions] count] == 2,
              @"序列化：两条以上写 conditions");
        check([dict[kConditionKeyPath] isEqualToString:FLEXingRuleConditionsSentinelKeyPath] && dict[kConditionValue] == nil,
              @"序列化：旧字段写成降级哨兵，不写 conditionValue");
        check([dict[kSchemaVersion] integerValue] == 1, @"序列化：schemaVersion 仍然是 1");

        FLEXingRule *back = [FLEXingRule fromDictionary:dict];
        check(back.conditions.count == 2 && back.hasConditions && !back.conditionsLostInOldVersion,
              @"反序列化：conditions 原样读回");
        check(back.conditionKeyPath.length == 0 && back.conditionValue.length == 0,
              @"反序列化：有 conditions 时旧字段不再保留");
        check(back.conditionsValidationError == nil, @"反序列化：合法条件通过校验");

        // 模拟旧版本管理 App 编辑保存：白名单序列化会把 conditions 丢掉，只剩哨兵
        NSMutableDictionary *stripped = [dict mutableCopy];
        [stripped removeObjectForKey:kConditions];
        FLEXingRule *lost = [FLEXingRule fromDictionary:stripped];
        check(lost.conditionsLostInOldVersion && !lost.hasConditions,
              @"旧版本保存后：conditions 丢失，只剩哨兵 → 规则不生效");
        check(lost.validationError != nil, [NSString stringWithFormat:@"旧版本保存后：安装期拒绝（%@）", lost.validationError ?: @"没拒绝"]);

        // 无损旧格式：1 条自动主体 + 为真 → 只写旧字段
        FLEXingRule *legacyRule = [FLEXingRule newLocalRuleForBundle:@"selftest"];
        legacyRule.layer = FLEXingRuleLayerL1;
        legacyRule.typeEncoding = @"B@:@@@";
        legacyRule.conditionKeyPath = @"isAd";
        NSDictionary *legacyDict = [legacyRule toDictionary];
        check(legacyDict[kConditions] == nil &&
              [legacyDict[kConditionKeyPath] isEqualToString:@"isAd"] &&
              legacyDict[kConditionValue] == nil,
              @"序列化：旧格式规则仍然只写 conditionKeyPath / conditionValue");
        FLEXingRule *legacyBack = [FLEXingRule fromDictionary:legacyDict];
        check(legacyBack.effectiveConditions.count == 1 &&
              legacyBack.effectiveConditions.firstObject.subject == FLEXingConditionSubjectAuto,
              @"反序列化：旧格式合成 1 条自动主体条件");

        // 序列化瘦身：缺省值字段不落盘，读回值必须完全一致
        FLEXingRule *compactRule = [FLEXingRule newLocalRuleForBundle:@"selftest"];
        compactRule.layer = FLEXingRuleLayerL1;
        NSDictionary *compactDict = [compactRule compactDictionary];
        check(compactDict[kEnabled] == nil && compactDict[kValueType] == nil &&
              compactDict[kSource] == nil && compactDict[kInstallPhase] == nil &&
              compactDict[kScope] == nil && compactDict[kSingleHookOwner] == nil &&
              compactDict[kRecoverable] == nil && compactDict[kIsClassMethod] == nil &&
              compactDict[kArgumentIndex] == nil && compactDict[kSameClassIndex] == nil &&
              compactDict[kNeedsVersionReview] == nil && compactDict[kAdType] == nil &&
              compactDict[kStrategyRank] == nil && compactDict[kDetectionConfidence] == nil &&
              compactDict[kExecutionSafety] == nil && compactDict[kVerificationResult] == nil,
              @"序列化瘦身：缺省值字段不落盘");
        FLEXingRule *compactBack = [FLEXingRule fromDictionary:compactDict];
        check(compactBack.enabled && compactBack.valueType == FLEXingRuleValueTypeVoid &&
              compactBack.source == FLEXingRuleSourceLocal &&
              [compactBack.installPhase isEqualToString:FLEXingRuleInstallPhaseConstructor] &&
              [compactBack.scope isEqualToString:FLEXingRuleScopePersistent] &&
              compactBack.singleHookOwner && compactBack.recoverable &&
              !compactBack.isClassMethod && compactBack.abiValidated &&
              compactBack.argumentIndex == 0 && compactBack.sameClassIndex == 0 &&
              !compactBack.needsVersionReview && compactBack.adType == FLEXingAdTypeNone &&
              compactBack.strategyRank == FLEXingAdStrategyRankNone &&
              compactBack.detectionConfidence == 0 &&
              compactBack.executionSafety == FLEXingAdExecutionSafetyBlocked &&
              compactBack.verificationResult == FLEXingAdVerificationResultNotRun,
              @"序列化瘦身：缺省值读回一致");

        // 全部满足 / 任一满足标记
        rule.conditionsMatchAny = YES;
        FLEXingRule *anyBack = [FLEXingRule fromDictionary:[rule toDictionary]];
        check(anyBack.conditionsMatchAny, @"序列化：conditionsMatchAny 往返");

        // 摘要
        NSString *summary = [rule conditionsSummaryText];
        check([summary containsString:@"2 个条件"] && [summary containsString:@"任一满足"],
              [NSString stringWithFormat:@"摘要：%@", summary ?: @"空"]);
        check([[FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectArgument
                                            argumentIndex:2 keyPath:nil
                                               comparison:FLEXingConditionCompareContains value:@"vip"].summaryText
               isEqualToString:@"参数 #2 包含 “vip”"],
              @"摘要文案：参数 #2 包含 “vip”");

        // 参数 #2 以后的条件必须走转发
        check(rule.conditionsNeedForwarding, @"第 2 个以后的参数：要求走消息转发兜底");
        FLEXingRule *selfOnly = [FLEXingRule newLocalRuleForBundle:@"selftest"];
        selfOnly.layer = FLEXingRuleLayerL1;
        selfOnly.typeEncoding = @"B@:@@@";
        selfOnly.conditions = @[[FLEXingRuleCondition conditionWithSubject:FLEXingConditionSubjectSelf
                                                             argumentIndex:0 keyPath:@"isAd"
                                                                comparison:FLEXingConditionCompareTruthy value:nil]];
        check(!selfOnly.conditionsNeedForwarding, @"只看 self 的条件：普通 Hook 就能装");
    }

    [out appendFormat:@"\n%@ %lu 项通过 · %lu 项失败", (fail == 0 ? @"✅" : @"❌"),
     (unsigned long)pass, (unsigned long)fail];
    return out;
}
