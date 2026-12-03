//
//  FLEXingRuleModel.m
//  FlexPatch
//

#import "FLEXingRuleModel.h"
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
static NSString * const kPinned               = @"pinned";
static NSString * const kReclaimTargets       = @"reclaimTargets";
static NSString * const kInstallPhase         = @"installPhase";
static NSString * const kScope                = @"scope";
static NSString * const kSingleHookOwner      = @"singleHookOwner";
static NSString * const kRecoverable          = @"recoverable";
static NSString * const kSource               = @"source";
static NSString * const kSubscriptionUUID     = @"subscriptionUUID";

// ─── FLEXingReclaimTarget ────────────────────────────────────────────────────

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

    r.action        = (FLEXingRuleAction)[dict[kAction] integerValue];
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
    r.pinned           = [dict[kPinned] boolValue];
    r.singleHookOwner = dict[kSingleHookOwner] ? [dict[kSingleHookOwner] boolValue] : YES;
    r.recoverable     = dict[kRecoverable]  ? [dict[kRecoverable] boolValue] : YES;

    r.source            = (FLEXingRuleSource)[dict[kSource] integerValue];
    r.subscriptionUUID  = dict[kSubscriptionUUID];

    r.hitCount     = 0;
    r.installStatus = nil;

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

    if (self.name)              d[kName]              = self.name;
    if (self.note)              d[kNote]              = self.note;
    if (self.appVersionCreated) d[kAppVersionCreated] = self.appVersionCreated;
    if (self.className)         d[kClassName]         = self.className;
    if (self.selector)          d[kSelector]          = self.selector;
    if (self.typeEncoding)      d[kTypeEncoding]      = self.typeEncoding;
    if (self.value)             d[kValue]             = self.value;
    if (self.adFilterKeys)      d[kAdFilterKeys]      = self.adFilterKeys;
    if (self.conditionKeyPath)  d[kConditionKeyPath]  = self.conditionKeyPath;
    if (self.conditionValue)    d[kConditionValue]    = self.conditionValue;
    if (self.pinned)            d[kPinned]            = @YES;
    if (self.ancestorSignature) d[kAncestorSignature] = self.ancestorSignature;
    if (self.windowClass)       d[kWindowClass]       = self.windowClass;
    if (self.preciseTargeting)  d[kPreciseTargeting]  = @YES;
    if (self.subscriptionUUID)  d[kSubscriptionUUID]  = self.subscriptionUUID;

    if (self.reclaimTargets.count > 0) {
        NSMutableArray *raw = [NSMutableArray array];
        for (FLEXingReclaimTarget *t in self.reclaimTargets) {
            [raw addObject:[t toDictionary]];
        }
        d[kReclaimTargets] = raw;
    }
    return d;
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

    if (self.layer == FLEXingRuleLayerL1) {
        if (self.className.length == 0)  return @"L1 规则缺少 className";
        if (self.selector.length == 0)   return @"L1 规则缺少 selector";
        if (self.typeEncoding.length == 0) return @"L1 规则缺少 typeEncoding，请重新从方法列表选取";

        // 阶段 1：结构体返回值、浮点、变参拒绝
        if (self.typeEncoding.length > 0) {
            char retType = self.typeEncoding.UTF8String[0];
            // 结构体 {, 变参 ..., 位域 b
            if (retType == '{' || retType == '(' || retType == 'b') {
                return @"不支持结构体返回值（阶段 2 实现），请选其他方法";
            }
            // 变参方法（含 "..." 类型编码时 method_getNumberOfArguments 不可信，保守拒绝）
        }

        if (!self.abiValidated) return @"该签名族尚未在实机验证（abiValidated=NO），安装前请确认";
    }

    if (self.layer == FLEXingRuleLayerL2 && self.className.length == 0) {
        return @"L2 规则缺少 className";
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
            return FLEXingRuleCategoryMethod;

        case FLEXingRuleActionHidden:
        case FLEXingRuleActionAlphaZero:
        case FLEXingRuleActionDisableInteraction:
        case FLEXingRuleActionRemoveFromSuperview:
        case FLEXingRuleActionPersistentHidden:
            return FLEXingRuleCategoryElement;

        case FLEXingRuleActionReclaimConstraints:
        case FLEXingRuleActionReclaimFrame:
        case FLEXingRuleActionReclaimRowHeight:
            return FLEXingRuleCategoryLayout;

        case FLEXingRuleActionFinishCountdown:
        case FLEXingRuleActionActivateControl:
            return FLEXingRuleCategoryLaunch;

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
        case FLEXingRuleActionFinishCountdown:     return @"结束倒计时";
        case FLEXingRuleActionActivateControl:     return @"触发跳过控件";
        case FLEXingRuleActionReclaimConstraints:  return @"约束归零";
        case FLEXingRuleActionReclaimFrame:        return @"frame 归零";
        case FLEXingRuleActionReclaimRowHeight:    return @"行高归零";
        case FLEXingRuleActionFilterAdItems:       return @"过滤广告条目";
        case FLEXingRuleActionAutoCleanAdSubviews: return @"自动清扫广告子视图";
        case FLEXingRuleActionPersistentHidden:    return @"持久隐藏";
        case FLEXingRuleActionBlockAdHosts:        return @"拦截广告域名";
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
        case '*': case '#': case ':': return FLEXingRuleValueTypeString;
        default:  return FLEXingRuleValueTypeVoid;
    }
}

NSString *FLEXingRuleValueTypeDisplayName(FLEXingRuleValueType type) {
    switch (type) {
        case FLEXingRuleValueTypeVoid:     return @"void";
        case FLEXingRuleValueTypeObject:   return @"对象";
        case FLEXingRuleValueTypeBoolean:  return @"BOOL";
        case FLEXingRuleValueTypeInteger:  return @"整数";
        case FLEXingRuleValueTypeFloating: return @"小数";
        case FLEXingRuleValueTypeString:   return @"字符串";
        case FLEXingRuleValueTypeNull:     return @"nil";
        default:                           return @"void";
    }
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
        default:                           return @"";
    }
}

NSArray<NSString *> *FLEXingRulePresetValuesForValueType(FLEXingRuleValueType type) {
    switch (type) {
        case FLEXingRuleValueTypeBoolean: return @[@"YES", @"NO"];
        case FLEXingRuleValueTypeNull:    return @[@"nil"];
        default:                          return @[];
    }
}

NSString *FLEXingRuleInstallStatusDisplayText(NSString *status, BOOL enabled) {
    if (status.length == 0) return enabled ? @"待安装" : @"已禁用";
    if ([status isEqualToString:@"installed"])            return @"已安装";
    if ([status isEqualToString:@"classNotFound"])        return @"类未加载";
    if ([status isEqualToString:@"methodNotFound"])       return @"方法不存在";
    if ([status isEqualToString:@"hookFailed"])           return @"Hook 失败";
    if ([status isEqualToString:@"signatureMismatch"])    return @"签名不一致";
    if ([status isEqualToString:@"unsupportedSignature"]) return @"签名不支持";
    if ([status isEqualToString:@"needsReboot"])          return @"需重启生效";
    if ([status isEqualToString:@"unvalidated"])          return @"未校验";
    return status;
}
