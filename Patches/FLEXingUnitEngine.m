//
//  FLEXingUnitEngine.m
//  FlexPatch
//
//  Hook 后端：直接强链接 libsubstrate.dylib（由 Depends: ellekit 提供），
//  调用 MSHookMessageEx；降级路径：method_setImplementation。
//

#import "FLEXingUnitEngine.h"
#import "FLEXingTypeEncoding.h"
#import "FLEXingElementPriors.h"
#import "FLEXingViewEngine.h"
#import "FLEXingForwardEngine.h"
#import "FLEXingRuleAudit.h"
#import "FLEXingHookRegistry.h"
#import "FLEXingLaunchAdTerminator.h"
#import "../Shared/FLEXingAppConfig.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <CoreFoundation/CoreFoundation.h>

// MSHookMessageEx 来自 libsubstrate（ElleKit 在 roothide 下实现该符号）
// 通过弱引用符号声明，构建时不硬性要求 libsubstrate header
extern void MSHookMessageEx(Class _class, SEL message, IMP hook, IMP *old) __attribute__((weak_import));

// ─── 幂等键 ──────────────────────────────────────────────────────────────────

static inline NSString *idempotentKey(NSString *cls, NSString *sel, BOOL isCls) {
    return [NSString stringWithFormat:@"%@%@%@", cls, isCls ? @"+":@"-", sel];
}

// ─── 记录结构 ─────────────────────────────────────────────────────────────────

@class FLEXingUnitIMPHolder;

@interface FLEXingUnitRecord : NSObject
@property (nonatomic, copy)   NSString *ruleUUID;
@property (nonatomic, copy)   NSString *idempotentKey;
// 1.7.31（审查 F2-5）：卸载时直接按记录还原，不再从 idempotentKey 反解 —— 选择器含
// `+` / `-`（set-frame:、foo+bar:、带连字符的 Swift 桥接名）时字符串拆分会错位，
// objc_getClass 失败 → 钩子没还原但记录已清空，热重载后旧钩子残留。
@property (nonatomic, copy)   NSString *className;
@property (nonatomic, copy)   NSString *selector;
@property (nonatomic)         BOOL      isClassMethod;
@property (nonatomic)         IMP       originalIMP;
@property (nonatomic, strong) FLEXingUnitIMPHolder *impHolder;
@property (nonatomic, assign) NSInteger hitCount;
/// 2026-12-13：YES = 经 FLEXingForwardEngine（消息转发兜底）安装，卸载必须走转发引擎 +
/// HookRegistry，不能直接 method_setImplementation（否则仲裁链错位）。
@property (nonatomic)         BOOL      isForward;
@property (nonatomic, copy, nullable) NSString *forwardOwner;
/// 经 HookRegistry 仲裁安装时的 owner（已有 S0 / 转发链时走这条路），卸载只摘自己。
@property (nonatomic, copy, nullable) NSString *registryOwner;
@end

@implementation FLEXingUnitRecord
@end

// ─── 待安装记录（类未加载时登记） ─────────────────────────────────────────────
// 1.7.31（审查 F2-2）：不再有「最大重试次数」。条目数以规则数为上限，每轮重扫只是对
// 每个类名 objc_getClass 一次；类什么时候加载进来就什么时候装上。规则被卸载 / 热重载
// 重建时整表清空，不会跨代残留（见 uninstallAllRules）。

@interface FLEXingPendingRule : NSObject
@property (nonatomic, strong) FLEXingRule *rule;
/// 诊断用：这条规则经历过了多少轮重扫。
@property (nonatomic) NSInteger retryCount;
@end

@implementation FLEXingPendingRule
@end

/// 保存原 IMP 的引用盒子：SetArgument 的替换 IMP 需要"改参数后调用原实现"，
/// 但原 IMP 要到 MSHookMessageEx 之后才能拿到，所以用盒子延迟注入。
@interface FLEXingUnitIMPHolder : NSObject {
@public
    // 方法层效果证据的采样预算（原子递减，避免热路径每次都进 audit 锁）
    int32_t _probeBudget;
    int32_t _screenProbeBudget;
}
@property (nonatomic, assign) IMP imp;
/// 命中统计：hook 被调用一次 +1，用于判断规则是否真的生效
@property (nonatomic) NSInteger hitCount;
@property (nonatomic, assign) NSTimeInterval lastHitTime;
/// 规则 UUID + 元数据（安装后不再变）：命中后写「规则检查」的方法层效果证据用
@property (nonatomic, copy, nullable) NSString *ruleUUID;
@property (nonatomic, copy, nullable) NSDictionary *methodMeta;
/// 0 参数 BOOL 纯谓词（is/has/should…）可以抽样调原实现做返回值对照
@property (nonatomic) BOOL probeEnabled;
@end

// 条件拦截求值统一在 FLEXingRuleModel（FLEXingEvaluateConditions / FLEXingEvaluateLegacyCondition）。
// P3a 之前这里有一份 static 的 FLEXingEvaluateRuleCondition，已迁入模型层并保留为「自动」主体实现。

@implementation FLEXingUnitIMPHolder
- (instancetype)init {
    self = [super init];
    if (self) {
        _probeBudget = 3;
        _screenProbeBudget = 3;
    }
    return self;
}
@end

static inline void FLEXingTickHit(FLEXingUnitIMPHolder *holder) {
    holder.hitCount += 1;
    holder.lastHitTime = CFAbsoluteTimeGetCurrent();
    // 方法层命中后抽样做屏幕旁证观察（每条规则最多 3 次）。热路径只多一次
    // 原子减法；预算用完后只剩普通读取，不再进 audit 锁。
    if (holder.methodMeta && holder.ruleUUID.length > 0 && holder->_screenProbeBudget > 0) {
        int32_t left = __sync_fetch_and_sub(&holder->_screenProbeBudget, 1);
        if (left > 0) {
            FLEXingRuleAuditScheduleMethodScreenProbe(holder.ruleUUID, holder.methodMeta);
        }
    }
}

static NSDictionary *FLEXingMethodMetaForRule(FLEXingRule *rule) {
    return @{
        @"action": @(rule.action),
        @"layer": @(rule.layer > 0 ? rule.layer : (NSInteger)FLEXingRuleLayerL1),
        @"className": rule.className ?: @"",
        @"selector": rule.selector ?: @"",
        @"name": rule.name ?: @"",
    };
}

static void FLEXingNoteMethodEvent(FLEXingUnitIMPHolder *holder, NSString *event,
                                   NSInteger amount, double origValue, double ruleValue) {
    if (!holder || holder.ruleUUID.length == 0 || !holder.methodMeta) return;
    FLEXingRuleAuditNoteMethodEvent(holder.ruleUUID, holder.methodMeta, event,
                                    amount, origValue, ruleValue);
}

/// 命中并拦截到一条广告插入：既记命中，也记一条直接效果证据。
static inline void FLEXingTickBlockedInsertion(FLEXingUnitIMPHolder *holder) {
    FLEXingTickHit(holder);
    FLEXingNoteMethodEvent(holder, @"blocked", 1, 0, 0);
}

/// 纯谓词返回值对照：调一次原实现，看规则改写后的返回值是否真的与原值不同。
/// 只对 0 参数 BOOL is/has/should… 谓词启用（纯查询、无副作用），每条规则最多 3 次；
/// 线程局部深度防止原实现内部又调回被 hook 的方法时递归。
static __thread NSInteger gFLEXingCounterfactualDepth = 0;

static void FLEXingCounterfactualProbeBOOL(FLEXingUnitIMPHolder *holder, id self, SEL sel,
                                           BOOL ruleValue) {
    IMP orig = holder ? holder.imp : NULL;
    if (!orig || gFLEXingCounterfactualDepth > 0 || holder->_probeBudget <= 0) return;
    int32_t left = __sync_fetch_and_sub(&holder->_probeBudget, 1);
    if (left <= 0) return;

    BOOL origValue = NO;
    gFLEXingCounterfactualDepth++;
    @try {
        origValue = ((BOOL (*)(id, SEL))orig)(self, sel);
    } @catch (__unused NSException *exception) {
        gFLEXingCounterfactualDepth--;
        return;
    }
    gFLEXingCounterfactualDepth--;
    FLEXingNoteMethodEvent(holder,
                           origValue != ruleValue ? @"probeChanged" : @"probeSame",
                           1, origValue ? 1 : 0, ruleValue ? 1 : 0);
}

static BOOL FLEXingRuleSupportsCounterfactualProbe(FLEXingRule *rule, char retType) {
    if (retType != 'B' && retType != 'c') return NO;
    if (rule.action != FLEXingRuleActionSkip && rule.action != FLEXingRuleActionReturnValue) return NO;
    if ([rule.selector rangeOfString:@":"].location != NSNotFound) return NO;
    NSString *lower = rule.selector.lowercaseString;
    static NSArray<NSString *> *prefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[@"is", @"has", @"should", @"can", @"will", @"needs", @"responds"];
    });
    for (NSString *prefix in prefixes) {
        if ([lower hasPrefix:prefix]) return YES;
    }
    return NO;
}

// ─── 同一次运行内的命中累计 ───────────────────────────────────────────────────
// 热重载会销毁并重建 IMP holder，命中数原本会清零，导致"明明生效却显示未命中"。
// 这里在卸载时把计数存起来，重新安装同 UUID 的规则时再种回新 holder。

static NSMutableDictionary<NSString *, NSDictionary *> *FLEXingCumulativeHitsMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

static NSLock *FLEXingCumulativeHitsLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static void FLEXingCumulativeSeedHolder(NSString *uuid, FLEXingUnitIMPHolder *holder) {
    if (uuid.length == 0 || !holder) return;
    [FLEXingCumulativeHitsLock() lock];
    NSDictionary *entry = FLEXingCumulativeHitsMap()[uuid];
    if (entry) {
        holder.hitCount = [entry[@"count"] integerValue];
        holder.lastHitTime = [entry[@"last"] doubleValue];
    }
    [FLEXingCumulativeHitsLock() unlock];
}

static void FLEXingCumulativeStoreRecords(NSDictionary<NSString *, FLEXingUnitRecord *> *records) {
    [FLEXingCumulativeHitsLock() lock];
    for (FLEXingUnitRecord *record in records.allValues) {
        NSString *uuid = record.ruleUUID;
        FLEXingUnitIMPHolder *holder = record.impHolder;
        if (uuid.length == 0 || !holder) continue;

        NSInteger count = holder.hitCount;
        NSTimeInterval last = holder.lastHitTime;
        NSDictionary *existing = FLEXingCumulativeHitsMap()[uuid];
        if (existing) {
            count = MAX(count, [existing[@"count"] integerValue]);
            last = MAX(last, [existing[@"last"] doubleValue]);
        }
        FLEXingCumulativeHitsMap()[uuid] = @{@"count": @(count), @"last": @(last)};
    }
    [FLEXingCumulativeHitsLock() unlock];
}

// 安装期冻结的条件求值器（P3a）：
//   · 条件数组 copy 一次，热路径不再构造条件对象；
//   · 只有条件真用到了「参数」时才在调用期生成取参 block（typed 路径只有第 1 个对象参数）。
@interface FLEXingUnitConditionEvaluator : NSObject
@property (nonatomic, copy, nullable) NSArray<FLEXingRuleCondition *> *conditions;
@property (nonatomic) BOOL matchAny;
@property (nonatomic) BOOL usesArguments;
- (BOOL)matchesTarget:(id _Nullable)target firstObjectArgument:(id _Nullable)argument;
@end

@implementation FLEXingUnitConditionEvaluator

+ (nullable instancetype)evaluatorForRule:(FLEXingRule *)rule {
    NSArray<FLEXingRuleCondition *> *conditions = rule.hasConditions ? [rule.effectiveConditions copy] : nil;
    if (conditions.count == 0) return nil;
    FLEXingUnitConditionEvaluator *evaluator = [FLEXingUnitConditionEvaluator new];
    evaluator.conditions = conditions;
    evaluator.matchAny = rule.conditionsMatchAny;
    for (FLEXingRuleCondition *condition in conditions) {
        if (condition.subject == FLEXingConditionSubjectArgument) { evaluator.usesArguments = YES; break; }
    }
    return evaluator;
}

- (BOOL)matchesTarget:(id)target firstObjectArgument:(id)argument {
    if (!self.usesArguments) {
        return FLEXingEvaluateConditions(self.conditions, self.matchAny, target, argument, nil);
    }
    return FLEXingEvaluateConditions(self.conditions, self.matchAny, target, argument,
                                     ^id(NSUInteger index) { return index == 1 ? argument : nil; });
}

@end

// ─── FLEXingUnitEngine ────────────────────────────────────────────────────────

@class FLEXingUnitIMPHolder;

@interface FLEXingUnitEngine ()
- (IMP)_makeIMPForRule:(FLEXingRule *)rule
                method:(Method)method
                holder:(FLEXingUnitIMPHolder *)holder;
- (IMP)_makeSetArgumentIMPForRule:(FLEXingRule *)rule
                           method:(Method)method
                           holder:(FLEXingUnitIMPHolder *)holder;
- (IMP)_makeFilterAdItemsIMPForRule:(FLEXingRule *)rule
                             method:(Method)method
                             holder:(FLEXingUnitIMPHolder *)holder;
- (IMP)_makeSkipAdInsertionIMPForRule:(FLEXingRule *)rule
                                method:(Method)method
                                holder:(FLEXingUnitIMPHolder *)holder;
- (IMP)_makeInvokeAdFinishIMPForRule:(FLEXingRule *)rule
                               method:(Method)method
                               holder:(FLEXingUnitIMPHolder *)holder;
/// idempotentKey → FLEXingUnitRecord
@property (nonatomic, strong) NSMutableDictionary<NSString *, FLEXingUnitRecord *> *installed;
/// ruleUUID → FLEXingUnitRecord（快速按 UUID 查）
@property (nonatomic, strong) NSMutableDictionary<NSString *, FLEXingUnitRecord *> *byUUID;
/// 待安装（类未加载）
@property (nonatomic, strong) NSMutableArray<FLEXingPendingRule *> *pending;
@property (nonatomic, strong) NSLock *lock;
@end

// 广告标记字段描述：adFilterKeys 支持 "key=value" 精确匹配语法；
// 以 "ALL:" 开头时改为组合条件（全部成立才判定广告），默认仍是任一命中。
@interface FLEXingAdFilterKeySpec : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy, nullable) NSString *requiredValue;
@property (nonatomic) BOOL requiresAll;
@end
@implementation FLEXingAdFilterKeySpec
@end

@interface FLEXingLearnSpec : NSObject
@property (nonatomic, copy) NSString *key;        // KVC keyPath
@property (nonatomic, copy, nullable) NSSet<NSString *> *values;  // 文案/枚举精确值（小写）；nil = 布尔/存在
@property (nonatomic, copy) NSString *name;       // 学习表里的键名（key 或 key=v1|v2）
@property (nonatomic) BOOL legacy;                // 原 7 个默认键
@property (nonatomic) BOOL trusted;               // 外部情报模板键
@end
@implementation FLEXingLearnSpec
@end

// ─── 消息转发兜底资格（P0–P2） ─────────────────────────────────────────────────

/// nil = 转发引擎能接这条规则；否则返回原因。
/// 2026-12-14：不再需要按 App 单独开关，typed 路径拼不出来时一律交给转发引擎兜底。
static NSString *FLEXingForwardIneligibleReason(FLEXingRule *rule) {
    return [FLEXingTypeEncoding forwardUnsupportedReasonForTypeEncoding:rule.typeEncoding
                                                                 action:rule.action
                                                              valueType:(rule.action == FLEXingRuleActionSkip ? -1 : rule.valueType)
                                                                  value:rule.value
                                                          argumentIndex:rule.argumentIndex];
}

static NSString *FLEXingForwardHint(NSString *forwardReason) {
    if (forwardReason) return [NSString stringWithFormat:@"；转发引擎也接不了：%@", forwardReason];
    return @"";
}

@implementation FLEXingUnitEngine

// ─── 消息转发兜底安装（调用方持有 _lock，返回后由调用方解锁） ─────────────────────

- (FLEXingUnitInstallResult)_installForwardLockedForRule:(FLEXingRule *)rule
                                             lookupClass:(Class)lookupClass
                                                     sel:(SEL)sel
                                                  method:(Method)method
                                                    iKey:(NSString *)iKey
                                             typedReason:(NSString *)typedReason {
    FLEXingUnitIMPHolder *impHolder = [FLEXingUnitIMPHolder new];
    FLEXingCumulativeSeedHolder(rule.ruleUUID, impHolder);
    impHolder.ruleUUID = rule.ruleUUID;
    impHolder.methodMeta = FLEXingMethodMetaForRule(rule);
    NSString *owner = [@"unit-forward:" stringByAppendingString:rule.ruleUUID ?: iKey];
    FLEXingRule *ruleRef = rule;
    IMP previousIMP = NULL;
    FLEXingForwardAction forwardAction =
        rule.action == FLEXingRuleActionReturnValue          ? FLEXingForwardActionReturnValue :
        rule.action == FLEXingRuleActionCallOrigThenOverride ? FLEXingForwardActionCallOrigThenOverride :
        rule.action == FLEXingRuleActionSetArgument          ? FLEXingForwardActionSetArgument :
                                                               FLEXingForwardActionSkip;
    // 条件拦截（P3a）：条件数组在安装期冻结，热路径不分配条件对象；
    // 参数值由转发引擎按需装箱（只取条件真正用到的参数）。
    // 第 1 个对象参数单独传，是为了保留旧「自动」主体「self 取不到再试第 1 个对象参数」的口径。
    NSArray<FLEXingRuleCondition *> *conditions = rule.hasConditions ? [rule.effectiveConditions copy] : nil;
    BOOL matchAny = rule.conditionsMatchAny;
    BOOL (^condition)(id, id, id (^)(NSUInteger)) = nil;
    if (conditions.count > 0) {
        condition = ^BOOL(id target, id firstObjectArgument, id (^argumentAt)(NSUInteger)) {
            return FLEXingEvaluateConditions(conditions, matchAny, target, firstObjectArgument, argumentAt);
        };
    }
    NSString *forwardError = FLEXingForwardEngineInstall(
        lookupClass, sel, rule.isClassMethod, method, forwardAction, rule.valueType, rule.value,
        rule.argumentIndex, condition, owner, YES,
        ^{ FLEXingTickHit(impHolder); },
        ^(NSString *reason) {
            ruleRef.installStatus = [NSString stringWithFormat:@"已自动停用：%@", reason];
        },
        &previousIMP);
    if (forwardError) {
        rule.installStatus = [NSString stringWithFormat:@"不支持：%@（转发引擎：%@）", typedReason, forwardError];
        return FLEXingUnitInstallResultUnsupportedSignature;
    }

    FLEXingUnitRecord *record = [FLEXingUnitRecord new];
    record.ruleUUID       = rule.ruleUUID;
    record.idempotentKey  = iKey;
    record.className      = rule.className;
    record.selector       = rule.selector;
    record.isClassMethod  = rule.isClassMethod;
    record.originalIMP    = previousIMP;
    record.impHolder      = impHolder;
    record.hitCount       = 0;
    record.isForward      = YES;
    record.forwardOwner   = owner;
    _installed[iKey]      = record;
    _byUUID[rule.ruleUUID] = record;

    rule.installStatus = @"installedForward";
    NSLog(@"[FlexPatch] ✓ 已安装 L1 规则（转发引擎）：%@%@ → %@（action=%ld%@）",
          rule.isClassMethod ? @"+" : @"-", rule.selector, rule.className, (long)forwardAction,
          conditions.count > 0 ? [NSString stringWithFormat:@"，%lu 个条件", (unsigned long)conditions.count] : @"");
    return FLEXingUnitInstallResultSuccess;
}

+ (instancetype)sharedEngine {
    static FLEXingUnitEngine *e;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ e = [[FLEXingUnitEngine alloc] initPrivate]; });
    return e;
}

- (instancetype)initPrivate {
    self = [super init];
    _installed = [NSMutableDictionary dictionary];
    _byUUID    = [NSMutableDictionary dictionary];
    _pending   = [NSMutableArray array];
    _lock      = [NSLock new];
    return self;
}

// ─── 类型编码支持检查（转发到无 hook 依赖的共享工具） ─────────────────────────

+ (nullable NSString *)unsupportedReasonForTypeEncoding:(NSString *)encoding {
    return [FLEXingTypeEncoding unsupportedReasonForTypeEncoding:encoding];
}

+ (NSString *)readableDescriptionForTypeEncoding:(NSString *)encoding {
    return [FLEXingTypeEncoding readableDescriptionForTypeEncoding:encoding];
}

// ─── 安装单条规则 ─────────────────────────────────────────────────────────────

- (FLEXingUnitInstallResult)installRule:(FLEXingRule *)rule {
    if (!rule.enabled) return FLEXingUnitInstallResultDisabled;
    if (rule.layer != FLEXingRuleLayerL1) return FLEXingUnitInstallResultDisabled; // 非 L1 交给 ViewEngine

    // P3a 准入（与 FLEXingRule.validationError 同源，安装路径也自己判一次）：
    //   · 多条件在旧版本里被保存丢失 → 绝不允许退化成「无条件生效」；
    //   · 条件本身不合法（参数号越界 / 结构体参数 / 缺值…）→ 拒绝，而不是装了永远不命中。
    if (rule.conditionsLostInOldVersion) {
        rule.installStatus = @"不支持：多条件在旧版本里被保存丢失，请重新设置命中条件";
        return FLEXingUnitInstallResultUnsupportedSignature;
    }
    NSString *conditionError = rule.conditionsValidationError;
    if (conditionError) {
        rule.installStatus = [NSString stringWithFormat:@"不支持：%@", conditionError];
        return FLEXingUnitInstallResultUnsupportedSignature;
    }

    // ABI 验证检查
    if (!rule.abiValidated) {
        rule.installStatus = @"unvalidated";
        return FLEXingUnitInstallResultABIUnvalidated;
    }

    // 签名白名单检查
    NSString *unsupported = [FLEXingUnitEngine unsupportedReasonForTypeEncoding:rule.typeEncoding];
    // 2026-12-14：阶段1装不上、但转发引擎能接的签名，直接改走 FLEXingForwardEngine
    // （跳过 / 改返回值 / 原方法后改返回值 / 改参数，可叠加条件拦截），不再需要单独开关。
    // typed IMP 从来没实现过「原方法后改返回值」，也一并交给转发。
    BOOL viaForward = NO;
    if (!unsupported && rule.action == FLEXingRuleActionCallOrigThenOverride) {
        unsupported = @"普通 Hook 不支持「原方法后改返回值」";
    }
    if (unsupported) {
        NSString *forwardReason = FLEXingForwardIneligibleReason(rule);
        if (!forwardReason) {
            viaForward = YES;
        } else {
            rule.installStatus = [NSString stringWithFormat:@"不支持：%@%@", unsupported,
                                  FLEXingForwardHint(forwardReason)];
            return FLEXingUnitInstallResultUnsupportedSignature;
        }
    }
    // Class/CGRect 是新增的 ABI 敏感类型：typed 条件包装器只覆盖 void/id/BOOL/整型，
    // 带条件时直接交给转发引擎，避免静默生成一个装不上的规则。
    if ((rule.valueType == FLEXingRuleValueTypeClass ||
         rule.valueType == FLEXingRuleValueTypeCGRect) &&
        rule.hasConditions && !viaForward) {
        NSString *forwardReason = FLEXingForwardIneligibleReason(rule);
        if (forwardReason) {
            rule.installStatus = [NSString stringWithFormat:@"不支持：Class/CGRect 规则不支持条件拦截%@",
                                  FLEXingForwardHint(forwardReason)];
            return FLEXingUnitInstallResultUnsupportedSignature;
        }
        viaForward = YES;
    }
    // P3a：条件要看第 2 个以后的参数、或第 1 个参数不是对象 —— typed 包装拿不到参数，
    // 只能走消息转发。
    // 只对「转发引擎真的支持的动作」这么做：FilterAdItems / SkipAdInsertion / AutoClean 这类
    // 自带条件逻辑的动作若改走转发，会被 FLEXingFwdRuleActionFor 折成「跳过」，语义完全变了。
    BOOL forwardHandlesAction = rule.action == FLEXingRuleActionSkip ||
                                rule.action == FLEXingRuleActionReturnValue ||
                                rule.action == FLEXingRuleActionCallOrigThenOverride ||
                                rule.action == FLEXingRuleActionSetArgument;
    if (!viaForward && forwardHandlesAction && rule.hasConditions && rule.conditionsNeedForwarding) {
        NSString *forwardReason = FLEXingForwardIneligibleReason(rule);
        if (!forwardReason) {
            viaForward = YES;
        } else {
            rule.installStatus = [NSString stringWithFormat:@"不支持：条件要看第 2 个以后的参数或非对象参数%@",
                                  FLEXingForwardHint(forwardReason)];
            return FLEXingUnitInstallResultUnsupportedSignature;
        }
    }

    NSString *iKey = idempotentKey(rule.className, rule.selector, rule.isClassMethod);

    [_lock lock];

    // 幂等：已安装则直接返回
    if (_installed[iKey]) {
        [_lock unlock];
        return FLEXingUnitInstallResultAlreadyInstalled;
    }

    // 取类
    Class targetClass = objc_getClass(rule.className.UTF8String);
    if (!targetClass) {
        // 类未加载，登记重扫
        BOOL alreadyPending = NO;
        for (FLEXingPendingRule *p in _pending) {
            if ([p.rule.ruleUUID isEqualToString:rule.ruleUUID]) { alreadyPending = YES; break; }
        }
        if (!alreadyPending) {
            FLEXingPendingRule *p = [FLEXingPendingRule new];
            p.rule = rule;
            p.retryCount = 0;
            [_pending addObject:p];
        }
        rule.installStatus = @"classNotFound";
        [_lock unlock];
        return FLEXingUnitInstallResultClassNotFound;
    }

    // 类方法 → 元类
    Class lookupClass = rule.isClassMethod ? object_getClass(targetClass) : targetClass;

    // 取 Method：沿继承链查找。很多广告过滤规则 hook 的是属性 getter
    // （toolbarItems / dataSource / listAdapter …），它们往往声明在父类或系统基类，
    // 只查本类会把这些规则误判成 methodNotFound。
    SEL sel = NSSelectorFromString(rule.selector);
    Method method = rule.isClassMethod
        ? class_getClassMethod(targetClass, sel)
        : class_getInstanceMethod(targetClass, sel);

    if (!method) {
        rule.installStatus = @"methodNotFound";
        [_lock unlock];
        return FLEXingUnitInstallResultMethodNotFound;
    }

    // typeEncoding 二次校验（分支3）
    const char *currentEnc = method_getTypeEncoding(method);
    if (currentEnc && rule.typeEncoding.length > 0) {
        NSString *cur = [NSString stringWithUTF8String:currentEnc];
        // 只比较返回类型字符（忽略数字偏移），App 更新后偏移可能变但类型不变
        char curRet = currentEnc[0];
        char ruleRet = rule.typeEncoding.UTF8String[0];
        if (curRet != ruleRet) {
            rule.installStatus = @"signatureMismatch";
            [_lock unlock];
            return FLEXingUnitInstallResultSignatureMismatch;
        }
    }

    // ── 消息转发分支（viaForward = 签名 / 动作 / 条件 typed 引擎接不了，但转发引擎能接）──
    if (viaForward) {
        FLEXingUnitInstallResult result = [self _installForwardLockedForRule:rule lookupClass:lookupClass
                                                                         sel:sel method:method iKey:iKey
                                                                typedReason:(unsupported ?: @"条件要看第 2 个以后的参数或非对象参数")];
        [_lock unlock];
        return result;
    }

    // 生成替换 IMP
    FLEXingUnitIMPHolder *impHolder = [FLEXingUnitIMPHolder new];
    // 热重载后沿用本次运行之前的命中数，避免列表误报"未命中"。
    FLEXingCumulativeSeedHolder(rule.ruleUUID, impHolder);
    impHolder.ruleUUID = rule.ruleUUID;
    impHolder.methodMeta = FLEXingMethodMetaForRule(rule);
    char *probeRetType = method_copyReturnType(method);
    char probeRetChar = probeRetType ? probeRetType[0] : '\0';
    free(probeRetType);
    impHolder.probeEnabled = FLEXingRuleSupportsCounterfactualProbe(rule, probeRetChar);
    IMP newIMP = [self _makeIMPForRule:rule method:method holder:impHolder];
    if (!newIMP) {
        // P2：签名在白名单内，但 typed 引擎拼不出这种形态（例如参数组合超出支持矩阵）。
        // 默认直接改走转发引擎，只有转发也接不了时才报错。
        NSString *forwardReason = FLEXingForwardIneligibleReason(rule);
        if (!forwardReason) {
            FLEXingUnitInstallResult result = [self _installForwardLockedForRule:rule lookupClass:lookupClass
                                                                             sel:sel method:method iKey:iKey
                                                                    typedReason:@"普通 Hook 拼不出这种参数组合"];
            [_lock unlock];
            return result;
        }
        rule.installStatus = [NSString stringWithFormat:@"Hook 失败：普通 Hook 拼不出这种参数 / 条件组合%@",
                              FLEXingForwardHint(forwardReason)];
        [_lock unlock];
        return FLEXingUnitInstallResultHookFailed;
    }

    // 安装 hook，保存原 IMP
    IMP originalIMP = NULL;
    NSString *registryOwner = nil;

    // 该 selector 已经有钩子链（开屏 S0 / 转发引擎装过）：必须走统一仲裁安装，
    // 不能直写 IMP —— 否则会盖掉对方，之后任一方卸载都会把另一方的钩子一起抹掉。
    if (FLEXingHookRegistryHasLiveChain(lookupClass, sel, rule.isClassMethod)) {
        NSString *hookOwner = [NSString stringWithFormat:@"rule.%@", rule.ruleUUID ?: iKey];
        originalIMP = FLEXingHookRegistryInstall(method, lookupClass, sel,
                                                 rule.isClassMethod, hookOwner, newIMP);
        if (originalIMP) registryOwner = hookOwner;
    }
    if (!registryOwner) {
        if (MSHookMessageEx != NULL) {
            // ElleKit / Substrate 路径
            MSHookMessageEx(lookupClass, sel, newIMP, &originalIMP);
        } else {
            // 降级：method_setImplementation
            originalIMP = method_setImplementation(method, newIMP);
        }
    }

    // SetArgument 的 IMP 需要调用原实现，把原 IMP 注入回盒子里。
    impHolder.imp = originalIMP;

    // 记录
    FLEXingUnitRecord *record = [FLEXingUnitRecord new];
    record.ruleUUID       = rule.ruleUUID;
    record.idempotentKey  = iKey;
    record.className      = rule.className;
    record.selector       = rule.selector;
    record.isClassMethod  = rule.isClassMethod;
    record.originalIMP    = originalIMP;
    record.registryOwner  = registryOwner;
    record.impHolder      = impHolder;
    record.hitCount       = 0;
    _installed[iKey]      = record;
    _byUUID[rule.ruleUUID] = record;

    rule.installStatus = @"installed";
    [_lock unlock];

    NSLog(@"[FlexPatch] ✓ 已安装 L1 规则：%@%@ → %@（%@）",
          rule.isClassMethod ? @"+" : @"-", rule.selector, rule.className, rule.action == FLEXingRuleActionSkip ? @"skip" : @"returnValue");

    return FLEXingUnitInstallResultSuccess;
}

// ─── 生成 Block IMP ───────────────────────────────────────────────────────────
// 阶段1：只支持返回 void/id/BOOL/int，参数 0-2 个 id/BOOL/int 的组合
// 通过 method_copyReturnType + getNumberOfArguments 运行时分派

- (IMP)_makeIMPForRule:(FLEXingRule *)rule
                method:(Method)method
                holder:(FLEXingUnitIMPHolder *)holder {
    FLEXingRuleAction action = rule.action;

    // 修改参数后调用原实现（Flex3 补丁最常用的形式之一）。
    if (action == FLEXingRuleActionSetArgument) {
        IMP imp = [self _makeSetArgumentIMPForRule:rule method:method holder:holder];
        if (imp && rule.hasConditions) {
            imp = [self _conditionalIMPForActionIMP:imp rule:rule method:method holder:holder];
        }
        return imp;
    }

    // 信息流随机插广告：过滤数据源数组里的广告条目（同一 cell 类也能处理）。
    if (action == FLEXingRuleActionFilterAdItems) {
        return [self _makeFilterAdItemsIMPForRule:rule method:method holder:holder];
    }

    // 批次 1 新增：拦截广告插入点（F0）——条件跳过插入方法，广告 model 不进数组。
    if (action == FLEXingRuleActionSkipAdInsertion) {
        return [self _makeSkipAdInsertionIMPForRule:rule method:method holder:holder];
    }

    // 批次 2 新增：调用原实现后触发已验证的结束/跳过 selector（S2）。
    if (action == FLEXingRuleActionInvokeAdFinish) {
        return [self _makeInvokeAdFinishIMPForRule:rule method:method holder:holder];
    }

    // 布局后清扫广告子视图：hook layoutSubviews / didMoveToSuperview。
    if (action == FLEXingRuleActionAutoCleanAdSubviews) {
        return [self _makeAutoCleanIMPForRule:rule method:method holder:holder];
    }

    FLEXingRuleValueType valType = rule.valueType;
    NSString *valStr = rule.value;
    SEL sel = NSSelectorFromString(rule.selector);

    char *retType = method_copyReturnType(method);
    NSUInteger argCount = method_getNumberOfArguments(method); // 含 self + _cmd

    IMP imp = nil;

    // ── void 返回 ─────────────────────────────────────────────────────────────
    if (retType[0] == 'v') {
        // Skip / ReturnValue：不调用原实现（SetArgument 已在方法开头分流）
        if (action == FLEXingRuleActionSkip || action == FLEXingRuleActionReturnValue) {
            imp = imp_implementationWithBlock(^(__unsafe_unretained id self, ...) {
                FLEXingTickHit(holder);
                // 不调用原实现
            });
        }
    }

    // ── id 返回 ───────────────────────────────────────────────────────────────
    else if (retType[0] == '@') {
        if (action == FLEXingRuleActionSkip || action == FLEXingRuleActionReturnValue) {
            id retVal = nil;
            if (valType == FLEXingRuleValueTypeString && valStr.length > 0) {
                retVal = [valStr copy];
            }
            // 其余情况返回 nil
            imp = imp_implementationWithBlock(^id(__unsafe_unretained id self, ...) {
                FLEXingTickHit(holder);
                return retVal;
            });
        }
    }

    // ── Class 返回（#）───────────────────────────────────────────────────────
    // 只对 valueType=FLEXingRuleValueTypeClass 且 abiValidated 的规则生效；
    // 旧规则即使签名是 # 也继续走原来的拒绝路径，不会被悄悄改写语义。
    else if (retType[0] == '#') {
        if (rule.abiValidated && rule.valueType == FLEXingRuleValueTypeClass &&
            (action == FLEXingRuleActionSkip || action == FLEXingRuleActionReturnValue)) {
            Class classVal = FLEXingRuleClassFromLiteral(valStr);
            imp = imp_implementationWithBlock(^Class(__unsafe_unretained id self, ...) {
                FLEXingTickHit(holder);
                return classVal;
            });
        }
    }

    // ── CGRect 返回 ───────────────────────────────────────────────────────────
    // 精确匹配 @encode(CGRect) 才放行；其他结构体一律不生成 IMP。
    else if (retType[0] == '{' &&
             strncmp(retType, @encode(CGRect), strlen(@encode(CGRect))) == 0) {
        if (rule.abiValidated && rule.valueType == FLEXingRuleValueTypeCGRect &&
            (action == FLEXingRuleActionSkip || action == FLEXingRuleActionReturnValue)) {
            CGRect rectVal = FLEXingRuleCGRectFromLiteral(valStr);
            imp = imp_implementationWithBlock(^CGRect(__unsafe_unretained id self, ...) {
                FLEXingTickHit(holder);
                return rectVal;
            });
        }
    }

    // ── BOOL 返回 ─────────────────────────────────────────────────────────────
    else if (retType[0] == 'B' || retType[0] == 'c') {
        BOOL boolVal = NO;
        if (valType == FLEXingRuleValueTypeBoolean) {
            boolVal = [valStr boolValue];
        } else if (valType == FLEXingRuleValueTypeInteger) {
            boolVal = [valStr integerValue] != 0;
        }
        if (action == FLEXingRuleActionSkip || action == FLEXingRuleActionReturnValue) {
            imp = imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, ...) {
                FLEXingTickHit(holder);
                // 抽样调一次原实现做返回值对照：原值与规则值不同才证明规则真的改变了判定。
                if (holder.probeEnabled) FLEXingCounterfactualProbeBOOL(holder, self, sel, boolVal);
                return boolVal;
            });
        }
    }

    // ── 浮点返回（CGFloat 在 64 位上为 'd'）─────────────────────────────────
    // 去占位空间最常用的 -adHeight 之类 getter 都是这个分支。
    else if (retType[0] == 'f') {
        float floatVal = [valStr floatValue];
        if (action == FLEXingRuleActionSkip || action == FLEXingRuleActionReturnValue) {
            imp = imp_implementationWithBlock(^float(__unsafe_unretained id self, ...) {
                FLEXingTickHit(holder);
                return floatVal;
            });
        }
    }
    else if (retType[0] == 'd') {
        double doubleVal = [valStr doubleValue];
        if (action == FLEXingRuleActionSkip || action == FLEXingRuleActionReturnValue) {
            imp = imp_implementationWithBlock(^double(__unsafe_unretained id self, ...) {
                FLEXingTickHit(holder);
                return doubleVal;
            });
        }
    }

    // ── 整型返回（int/long/long long 及无符号变体，含 unsigned char/short）────────
    else if (retType[0] == 'i' || retType[0] == 'l' || retType[0] == 'q' ||
             retType[0] == 'I' || retType[0] == 'L' || retType[0] == 'Q' ||
             retType[0] == 'C' || retType[0] == 's' || retType[0] == 'S') {
        NSInteger intVal = [valStr integerValue];
        if (action == FLEXingRuleActionSkip || action == FLEXingRuleActionReturnValue) {
            imp = imp_implementationWithBlock(^NSInteger(__unsafe_unretained id self, ...) {
                FLEXingTickHit(holder);
                return intVal;
            });
        }
    }

    free(retType);

    // 条件拦截：命中条件成立才执行动作，否则回退原实现。
    if (imp && rule.hasConditions) {
        imp = [self _conditionalIMPForActionIMP:imp rule:rule method:method holder:holder];
    }
    return imp;
}

// 为"无条件动作 IMP"套一层条件判断。支持 0 参数与"第 1 个参数是对象"两种形态，
// 返回值支持 void / id / BOOL / 整型；其他签名直接放弃安装，避免 ABI 不匹配。
// 需要看第 2 个以后参数的条件在 installRule: 里已经改走消息转发，不会走到这里。
- (IMP)_conditionalIMPForActionIMP:(IMP)actionIMP
                             rule:(FLEXingRule *)rule
                           method:(Method)method
                           holder:(FLEXingUnitIMPHolder *)holder {
    NSUInteger userArgCount = method_getNumberOfArguments(method) - 2;
    if (userArgCount > 1) return nil;

    char *returnType = method_copyReturnType(method);
    char rt = returnType ? returnType[0] : '\0';
    free(returnType);

    char at = '\0';
    if (userArgCount == 1) {
        char *argType = method_copyArgumentType(method, 2);
        at = argType ? argType[0] : '\0';
        free(argType);
        if (at != '@') return nil; // 条件只支持对象参数
    }

    SEL sel = NSSelectorFromString(rule.selector);
    FLEXingUnitConditionEvaluator *evaluator = [FLEXingUnitConditionEvaluator evaluatorForRule:rule];
    if (!evaluator) return nil;

    if (userArgCount == 0) {
        if (rt == 'v') {
            return imp_implementationWithBlock(^(__unsafe_unretained id self) {
                IMP orig = holder.imp;
                if ([evaluator matchesTarget:self firstObjectArgument:nil]) {
                    ((void (*)(id, SEL))actionIMP)(self, sel);
                } else if (orig) {
                    ((void (*)(id, SEL))orig)(self, sel);
                }
            });
        }
        if (rt == '@') {
            return imp_implementationWithBlock(^id(__unsafe_unretained id self) {
                IMP orig = holder.imp;
                if ([evaluator matchesTarget:self firstObjectArgument:nil]) {
                    return ((id (*)(id, SEL))actionIMP)(self, sel);
                }
                return orig ? ((id (*)(id, SEL))orig)(self, sel) : nil;
            });
        }
        if (rt == 'B' || rt == 'c') {
            return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self) {
                IMP orig = holder.imp;
                if ([evaluator matchesTarget:self firstObjectArgument:nil]) {
                    return ((BOOL (*)(id, SEL))actionIMP)(self, sel);
                }
                return orig ? ((BOOL (*)(id, SEL))orig)(self, sel) : NO;
            });
        }
        if (rt == 'i' || rt == 'l' || rt == 'q' || rt == 'I' || rt == 'L' ||
            rt == 'Q' || rt == 's') {
            return imp_implementationWithBlock(^NSInteger(__unsafe_unretained id self) {
                IMP orig = holder.imp;
                if ([evaluator matchesTarget:self firstObjectArgument:nil]) {
                    return ((NSInteger (*)(id, SEL))actionIMP)(self, sel);
                }
                return orig ? ((NSInteger (*)(id, SEL))orig)(self, sel) : 0;
            });
        }
        return nil;
    }

    // 1 个对象参数：常见于 -setModel: / -setItem: / -configureWithModel:
    if (rt == 'v') {
        return imp_implementationWithBlock(^(__unsafe_unretained id self, id arg1) {
            IMP orig = holder.imp;
            if ([evaluator matchesTarget:self firstObjectArgument:arg1]) {
                ((void (*)(id, SEL, id))actionIMP)(self, sel, arg1);
            } else if (orig) {
                ((void (*)(id, SEL, id))orig)(self, sel, arg1);
            }
        });
    }
    if (rt == '@') {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self, id arg1) {
            IMP orig = holder.imp;
            if ([evaluator matchesTarget:self firstObjectArgument:arg1]) {
                return ((id (*)(id, SEL, id))actionIMP)(self, sel, arg1);
            }
            return orig ? ((id (*)(id, SEL, id))orig)(self, sel, arg1) : nil;
        });
    }
    if (rt == 'B' || rt == 'c') {
        return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, id arg1) {
            IMP orig = holder.imp;
            if ([evaluator matchesTarget:self firstObjectArgument:arg1]) {
                return ((BOOL (*)(id, SEL, id))actionIMP)(self, sel, arg1);
            }
            return orig ? ((BOOL (*)(id, SEL, id))orig)(self, sel, arg1) : NO;
        });
    }
    if (rt == 'i' || rt == 'l' || rt == 'q' || rt == 'I' || rt == 'L' ||
        rt == 'Q' || rt == 's') {
        return imp_implementationWithBlock(^NSInteger(__unsafe_unretained id self, id arg1) {
            IMP orig = holder.imp;
            if ([evaluator matchesTarget:self firstObjectArgument:arg1]) {
                return ((NSInteger (*)(id, SEL, id))actionIMP)(self, sel, arg1);
            }
            return orig ? ((NSInteger (*)(id, SEL, id))orig)(self, sel, arg1) : 0;
        });
    }
    return nil;
}

// ─── SetArgument：修改指定参数后调用原实现 ────────────────────────────────────
// 对应 Flex3 补丁里的 overrides：argument 1/2 改参数，argument 0 改返回值。
// 阶段1支持最常见的形态：1 个 BOOL/id 参数，或 (id, BOOL) 两个参数。

static BOOL FLEXingBoolArgumentValue(FLEXingRule *rule) {
    if (rule.valueType == FLEXingRuleValueTypeBoolean) return [rule.value boolValue];
    NSString *lower = rule.value.lowercaseString;
    if ([lower isEqualToString:@"yes"] || [lower isEqualToString:@"true"]) return YES;
    if ([lower isEqualToString:@"no"] || [lower isEqualToString:@"false"]) return NO;
    return [rule.value integerValue] != 0;
}

/// 整数参数的字面量：BOOL 语义的 YES/NO 折算成 1/0，其余按十进制解析。
static long long FLEXingIntegerArgumentValue(FLEXingRule *rule) {
    if (rule.valueType == FLEXingRuleValueTypeBoolean) return FLEXingBoolArgumentValue(rule) ? 1 : 0;
    NSString *lower = rule.value.lowercaseString;
    if ([lower isEqualToString:@"yes"] || [lower isEqualToString:@"true"]) return 1;
    if ([lower isEqualToString:@"no"] || [lower isEqualToString:@"false"]) return 0;
    return rule.value.longLongValue;
}

static id FLEXingObjectArgumentValue(FLEXingRule *rule) {
    NSString *value = rule.value;
    if (value.length == 0) return nil;
    if ([value isEqualToString:@"(FLNULL)"] || [value.lowercaseString isEqualToString:@"nil"]) return nil;
    return value;
}

- (IMP)_makeSetArgumentIMPForRule:(FLEXingRule *)rule
                           method:(Method)method
                           holder:(FLEXingUnitIMPHolder *)holder {
    NSUInteger userArgCount = method_getNumberOfArguments(method) - 2;
    if (userArgCount < 1 || userArgCount > 2) return nil;

    NSInteger target = rule.argumentIndex > 0 ? rule.argumentIndex : 1;
    if (target > (NSInteger)userArgCount) return nil;

    char *returnType = method_copyReturnType(method);
    char rt = returnType ? returnType[0] : 'v';
    free(returnType);

    char *argType1Raw = method_copyArgumentType(method, 2);
    char t1 = argType1Raw ? argType1Raw[0] : '\0';
    free(argType1Raw);

    SEL sel = NSSelectorFromString(rule.selector);

    // ── 1 个参数 ───────────────────────────────────────────────────────────────
    if (userArgCount == 1) {
        if (t1 == 'B' || t1 == 'c') {
            BOOL value = FLEXingBoolArgumentValue(rule);
            if (rt == 'v') {
                return imp_implementationWithBlock(^(__unsafe_unretained id self, BOOL p1) {
                    FLEXingTickHit(holder);
                    IMP orig = holder.imp;
                    if (orig) ((void (*)(id, SEL, BOOL))orig)(self, sel, value);
                });
            }
            if (rt == 'B' || rt == 'c') {
                return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, BOOL p1) {
                    FLEXingTickHit(holder);
                    IMP orig = holder.imp;
                    if (!orig) return NO;
                    return ((BOOL (*)(id, SEL, BOOL))orig)(self, sel, value);
                });
            }
            if (rt == '@') {
                return imp_implementationWithBlock(^id(__unsafe_unretained id self, BOOL p1) {
                    FLEXingTickHit(holder);
                    IMP orig = holder.imp;
                    if (!orig) return nil;
                    return ((id (*)(id, SEL, BOOL))orig)(self, sel, value);
                });
            }
            return nil;
        }

        if (t1 == '@') {
            id value = FLEXingObjectArgumentValue(rule);
            if (rt == 'v') {
                return imp_implementationWithBlock(^(__unsafe_unretained id self, id p1) {
                    FLEXingTickHit(holder);
                    IMP orig = holder.imp;
                    if (orig) ((void (*)(id, SEL, id))orig)(self, sel, value);
                });
            }
            if (rt == 'B' || rt == 'c') {
                return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, id p1) {
                    FLEXingTickHit(holder);
                    IMP orig = holder.imp;
                    if (!orig) return NO;
                    return ((BOOL (*)(id, SEL, id))orig)(self, sel, value);
                });
            }
            if (rt == '@') {
                return imp_implementationWithBlock(^id(__unsafe_unretained id self, id p1) {
                    FLEXingTickHit(holder);
                    IMP orig = holder.imp;
                    if (!orig) return nil;
                    return ((id (*)(id, SEL, id))orig)(self, sel, value);
                });
            }
            return nil;
        }

        // 整数参数：如 -setAdType: 的 v24@0:8q16（配置类方法最常见的形态）。
        // arm64 的整型参数一律走通用寄存器，按 long long 声明只是不用 p1，不影响调用约定。
        if (t1 == 'q' || t1 == 'l' || t1 == 'Q' || t1 == 'L' ||
            t1 == 'i' || t1 == 'I' || t1 == 'C' ||
            t1 == 's' || t1 == 'S') {
            long long value = FLEXingIntegerArgumentValue(rule);
            if (rt == 'v') {
                return imp_implementationWithBlock(^(__unsafe_unretained id self, long long p1) {
                    FLEXingTickHit(holder);
                    IMP orig = holder.imp;
                    if (orig) ((void (*)(id, SEL, long long))orig)(self, sel, value);
                });
            }
            if (rt == 'B' || rt == 'c') {
                return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, long long p1) {
                    FLEXingTickHit(holder);
                    IMP orig = holder.imp;
                    if (!orig) return NO;
                    return ((BOOL (*)(id, SEL, long long))orig)(self, sel, value);
                });
            }
            if (rt == '@') {
                return imp_implementationWithBlock(^id(__unsafe_unretained id self, long long p1) {
                    FLEXingTickHit(holder);
                    IMP orig = holder.imp;
                    if (!orig) return nil;
                    return ((id (*)(id, SEL, long long))orig)(self, sel, value);
                });
            }
            if (rt == 'i' || rt == 'l' || rt == 'q' || rt == 'I' || rt == 'L' ||
                rt == 'Q' || rt == 'C' || rt == 's' || rt == 'S') {
                return imp_implementationWithBlock(^NSInteger(__unsafe_unretained id self, long long p1) {
                    FLEXingTickHit(holder);
                    IMP orig = holder.imp;
                    if (!orig) return 0;
                    return ((NSInteger (*)(id, SEL, long long))orig)(self, sel, value);
                });
            }
            return nil;
        }

        // 浮点参数：-setDuration:(CGFloat) / -setAdHeight:(double) 这类配置方法。
        // 'f' 走单精度寄存器（s）、'd' 走双精度（d），不能混用，否则传给原实现的值会错。
        if (t1 == 'f' || t1 == 'd') {
            if (t1 == 'f') {
                float value = rule.value.floatValue;
                if (rt == 'v') {
                    return imp_implementationWithBlock(^(__unsafe_unretained id self, float p1) {
                        FLEXingTickHit(holder);
                        IMP orig = holder.imp;
                        if (orig) ((void (*)(id, SEL, float))orig)(self, sel, value);
                    });
                }
                if (rt == 'B' || rt == 'c') {
                    return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, float p1) {
                        FLEXingTickHit(holder);
                        IMP orig = holder.imp;
                        if (!orig) return NO;
                        return ((BOOL (*)(id, SEL, float))orig)(self, sel, value);
                    });
                }
                if (rt == '@') {
                    return imp_implementationWithBlock(^id(__unsafe_unretained id self, float p1) {
                        FLEXingTickHit(holder);
                        IMP orig = holder.imp;
                        if (!orig) return nil;
                        return ((id (*)(id, SEL, float))orig)(self, sel, value);
                    });
                }
            } else {
                double value = rule.value.doubleValue;
                if (rt == 'v') {
                    return imp_implementationWithBlock(^(__unsafe_unretained id self, double p1) {
                        FLEXingTickHit(holder);
                        IMP orig = holder.imp;
                        if (orig) ((void (*)(id, SEL, double))orig)(self, sel, value);
                    });
                }
                if (rt == 'B' || rt == 'c') {
                    return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, double p1) {
                        FLEXingTickHit(holder);
                        IMP orig = holder.imp;
                        if (!orig) return NO;
                        return ((BOOL (*)(id, SEL, double))orig)(self, sel, value);
                    });
                }
                if (rt == '@') {
                    return imp_implementationWithBlock(^id(__unsafe_unretained id self, double p1) {
                        FLEXingTickHit(holder);
                        IMP orig = holder.imp;
                        if (!orig) return nil;
                        return ((id (*)(id, SEL, double))orig)(self, sel, value);
                    });
                }
            }
            return nil;
        }
        return nil;
    }

    // ── 2 个参数：(id, BOOL)，如 configAdStartViewWithData:isFromBg: ───────────
    char *argType2Raw = method_copyArgumentType(method, 3);
    char t2 = argType2Raw ? argType2Raw[0] : '\0';
    free(argType2Raw);

    if (t1 == '@' && (t2 == 'B' || t2 == 'c')) {
        id objectValue = FLEXingObjectArgumentValue(rule);
        BOOL boolValue = FLEXingBoolArgumentValue(rule);

        if (rt == 'B' || rt == 'c') {
            return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, id p1, BOOL p2) {
                FLEXingTickHit(holder);
                IMP orig = holder.imp;
                if (!orig) return NO;
                id newP1 = (target == 1) ? objectValue : p1;
                BOOL newP2 = (target == 2) ? boolValue : p2;
                return ((BOOL (*)(id, SEL, id, BOOL))orig)(self, sel, newP1, newP2);
            });
        }
        if (rt == 'v') {
            return imp_implementationWithBlock(^(__unsafe_unretained id self, id p1, BOOL p2) {
                FLEXingTickHit(holder);
                IMP orig = holder.imp;
                if (!orig) return;
                id newP1 = (target == 1) ? objectValue : p1;
                BOOL newP2 = (target == 2) ? boolValue : p2;
                ((void (*)(id, SEL, id, BOOL))orig)(self, sel, newP1, newP2);
            });
        }
        if (rt == '@') {
            return imp_implementationWithBlock(^id(__unsafe_unretained id self, id p1, BOOL p2) {
                FLEXingTickHit(holder);
                IMP orig = holder.imp;
                if (!orig) return nil;
                id newP1 = (target == 1) ? objectValue : p1;
                BOOL newP2 = (target == 2) ? boolValue : p2;
                return ((id (*)(id, SEL, id, BOOL))orig)(self, sel, newP1, newP2);
            });
        }
    }

    return nil;
}

// ─── 条件拦截：带 if 判断的 Hook（Flex3 做不到）─────────────────────────────
// 对 self（取不到时回退第 1 个对象参数）做 KVC 取值，满足条件才执行动作；
// 不满足就调用原实现，保持 App 原本行为。

// P3a：条件求值统一到 FLEXingRuleModel 的 FLEXingEvaluateConditions；旧口径（自动主体、
// 为真 / 为假 / 等于）逐字保留在 FLEXingEvaluateLegacyCondition 里。

// ─── AutoCleanAdSubviews：布局后清扫广告子视图 ───────────────────────────────
// 不依赖模型字段：hook 容器的 layoutSubviews / didMoveToSuperview，调用原实现后
// 沿子树查找广告 SDK / 广告命名的视图并隐藏。服务端随机插入、复用 cell 都能覆盖。

static NSArray<NSString *> *FLEXingCleanupKeywordsForRule(FLEXingRule *rule) {
    NSString *raw = rule.adFilterKeys;
    if (raw.length == 0) return @[];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSString *part in [raw componentsSeparatedByString:@","]) {
        NSString *key = [part stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (key.length > 0) [keys addObject:key];
    }
    return keys;
}

/// 类名判定的结果由「类名 + 自定义关键词」唯一决定，与视图实例、内容、时序无关。
/// AutoClean 的 layoutSubviews 钩子每次布局要判上千个子视图，NSStringFromClass +
/// CamelCase 分词重复做几十万次就是滚动掉帧的来源；NSCache 线程安全且自带上限。
static NSCache<NSString *, NSNumber *> *FLEXingAdClassNameVerdictCache(void) {
    static NSCache<NSString *, NSNumber *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 512;
    });
    return cache;
}

static BOOL FLEXingClassNameLooksLikeAd(NSString *className, NSArray<NSString *> *extraKeywords) {
    if (className.length == 0) return NO;
    if ([className hasPrefix:@"FLEXing"] || [className hasPrefix:@"FlexPatch"] ||
        [className hasPrefix:@"FLEX"] || [className hasPrefix:@"FHS"]) return NO;
    // 系统类一律不清扫：避免把 UITableViewCell / UIAlertController 等公共组件误伤。
    if ([className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"] ||
        [className hasPrefix:@"WK"] || [className hasPrefix:@"NS"]) return NO;

    NSString *key = extraKeywords.count > 0
        ? [NSString stringWithFormat:@"%@|%@", className,
                                     [extraKeywords componentsJoinedByString:@","]]
        : className;
    NSCache<NSString *, NSNumber *> *cache = FLEXingAdClassNameVerdictCache();
    NSNumber *cached = [cache objectForKey:key];
    if (cached) return cached.boolValue;

    BOOL verdict = NO;
    for (NSString *keyword in extraKeywords) {
        if ([className rangeOfString:keyword options:NSCaseInsensitiveSearch].location != NSNotFound) {
            verdict = YES;
            break;
        }
    }
    if (!verdict) {
        // 复用智能分析的先验表：AdCell / GADBanner / 穿山甲 / 优量汇等，
        // 同时排除 LoadView / ShadowView / AddressView 这类误判。
        verdict = [FLEXingElementPriors isSuspiciousClassName:className];
    }
    [cache setObject:@(verdict) forKey:key];
    return verdict;
}

static void FLEXingSweepAdSubviews(UIView *container, NSArray<NSString *> *extraKeywords,
                                   NSInteger depth, NSInteger *budget,
                                   NSMutableArray<UIView *> *matched) {
    if (!container || depth > 4 || !budget || *budget <= 0) return;

    // 复制一份，避免隐藏/修改子树时枚举被改动的数组。
    NSArray<UIView *> *subviews = [container.subviews copy];
    for (UIView *subview in subviews) {
        if (*budget <= 0) return;
        (*budget)--;

        if (FLEXingClassNameLooksLikeAd(NSStringFromClass(subview.class), extraKeywords)) {
            // 只在值真正变化时赋值：重复 setHidden/alpha 会不断让 UIKit 重新布局，
            // 与 layoutSubviews 钩子形成“布局 → 清扫 → 再布局”的死循环。
            if (!subview.hidden) subview.hidden = YES;
            if (subview.alpha != 0.0) subview.alpha = 0.0;
            if (subview.userInteractionEnabled) subview.userInteractionEnabled = NO;
            // 记下来，布局结束后统一回收占位（不能在 layoutSubviews 内部改约束）。
            if (matched && matched.count < 32) [matched addObject:subview];
            continue;
        }
        FLEXingSweepAdSubviews(subview, extraKeywords, depth + 1, budget, matched);
    }
}

/// 防重入：setHidden/alpha 在部分 iOS 版本会同步触发父视图 layoutSubviews，
/// 若钩子再次进入会递归到卡死。这里用线程局部标记直接短路内层调用。
static __thread BOOL gFLEXingAutoCleanSweeping = NO;

- (IMP)_makeAutoCleanIMPForRule:(FLEXingRule *)rule
                          method:(Method)method
                          holder:(FLEXingUnitIMPHolder *)holder {
    char *returnType = method_copyReturnType(method);
    char rt = returnType ? returnType[0] : '\0';
    free(returnType);
    if (rt != 'v') return nil;

    if (method_getNumberOfArguments(method) - 2 > 0) return nil;

    // 系统公共基类禁止安装：钩到 UIView 一类会让整个 App 的每次布局都做全子树清扫。
    NSString *className = rule.className ?: @"";
    if ([className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"] ||
        [className hasPrefix:@"WK"] || [className hasPrefix:@"NS"]) {
        return nil;
    }
    Class targetClass = objc_getClass(className.UTF8String);
    const char *imageName = targetClass ? class_getImageName(targetClass) : NULL;
    if (imageName && strstr(imageName, "/System/Library/")) {
        return nil;
    }

    NSArray<NSString *> *keywords = FLEXingCleanupKeywordsForRule(rule);
    SEL sel = NSSelectorFromString(rule.selector);

    return imp_implementationWithBlock(^(__unsafe_unretained id self) {
        FLEXingTickHit(holder);
        IMP orig = holder.imp;
        if (orig) ((void (*)(id, SEL))orig)(self, sel);

        if (![self isKindOfClass:[UIView class]]) return;
        if (gFLEXingAutoCleanSweeping) return; // 内层布局调用直接跳过，防止嵌套死循环

        gFLEXingAutoCleanSweeping = YES;
        NSInteger budget = 1200; // 单次布局最多检查 1200 个子视图，避免超大页面卡顿
        NSMutableArray<UIView *> *matched = [NSMutableArray array];
        FLEXingSweepAdSubviews((UIView *)self, keywords, 0, &budget, matched);
        gFLEXingAutoCleanSweeping = NO;

        // 清扫只负责隐藏；占位回收必须等这次布局结束、回到主循环再做，否则会死循环。
        if (matched.count > 0) {
            // 直接效果证据：这次布局实际清扫了多少个广告类子视图。
            FLEXingNoteMethodEvent(holder, @"cleaned", (NSInteger)matched.count, 0, 0);
            NSArray<UIView *> *targets = [matched copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                for (UIView *v in targets) {
                    [FLEXingViewEngine collapseSpaceForView:v];
                }
            });
        }
    });
}

// ─── FilterAdItems：过滤数据源数组里的广告条目 ───────────────────────────────
// 信息流广告常见形态：广告 cell 与普通 cell 同类、同一个数据源，靠模型里的
// isAd / adType 区分。这里在"取数据数组"的 getter 上逐条过滤，行数随之减少，
// 不会出现空行；也不需要给每个 App 写 if 判断。

static BOOL FLEXingAdFilterRuleRequiresAll(FLEXingRule *rule) {
    NSString *raw = [rule.adFilterKeys stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
    return [raw isEqualToString:@"all"] || [raw hasPrefix:@"all:"];
}

static NSArray<NSString *> *FLEXingAdFilterKeysForRule(FLEXingRule *rule) {
    NSString *raw = rule.adFilterKeys;
    if (raw.length == 0) {
        raw = @"isAd,isAdvertisement,isAdv,isAdvertising,adType,adFlag,adInfo";
    }
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (FLEXingAdFilterRuleRequiresAll(rule)) {
        NSString *lower = trimmed.lowercaseString;
        trimmed = [lower isEqualToString:@"all"] ? @"" : [trimmed substringFromIndex:4];
    }
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSString *part in [trimmed componentsSeparatedByString:@","]) {
        NSString *key = [part stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (key.length > 0) [keys addObject:key];
    }
    return keys;
}

// 批次 1：按字段类型区分——adType 这类枚举字段不再"只要非零就判定为广告"，
// 支持 adFilterKeys 用 "key=value" 语法（如 "adType=1"）要求精确匹配指定值，
// 不写 "=" 的键完全保持旧行为（非空/非零即命中），不影响任何现有已装规则。
static NSArray<FLEXingAdFilterKeySpec *> *FLEXingAdFilterKeySpecsForRule(FLEXingRule *rule) {
    NSArray<NSString *> *rawKeys = FLEXingAdFilterKeysForRule(rule);
    NSMutableArray<FLEXingAdFilterKeySpec *> *specs = [NSMutableArray arrayWithCapacity:rawKeys.count];
    for (NSString *part in rawKeys) {
        NSRange eq = [part rangeOfString:@"="];
        FLEXingAdFilterKeySpec *spec = [FLEXingAdFilterKeySpec new];
        if (eq.location != NSNotFound) {
            spec.key = [part substringToIndex:eq.location];
            spec.requiredValue = [part substringFromIndex:eq.location + 1];
        } else {
            spec.key = part;
            spec.requiredValue = nil;
        }
        if (spec.key.length > 0) [specs addObject:spec];
    }
    if (specs.count > 0) {
        specs.firstObject.requiresAll = FLEXingAdFilterRuleRequiresAll(rule);
    }
    return specs;
}

static NSMutableSet<NSString *> *FLEXingKVCFailureLoggedClasses(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

static NSLock *FLEXingKVCFailureLogLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static BOOL FLEXingItemLooksLikeAd(id item, NSArray<FLEXingAdFilterKeySpec *> *specs) {
    if (!item || [item isKindOfClass:[NSNull class]]) return NO;

    // Swift 模型不暴露 KVC 时，每个条目的每个键都会抛一次 NSException 再被 @catch。
    // 结论只由类决定：确认过一次之后，同类条目直接走类名兜底，避免数组一长就
    // 在主线程连抛几百个异常（这正是「影响 App 使用」的那类热路径开销）。
    NSString *itemClassName = NSStringFromClass([item class]);
    if (specs.count > 0 && itemClassName.length > 0) {
        [FLEXingKVCFailureLogLock() lock];
        BOOL knownFallback = [FLEXingKVCFailureLoggedClasses() containsObject:itemClassName];
        [FLEXingKVCFailureLogLock() unlock];
        if (knownFallback) return FLEXingClassNameLooksLikeAd(itemClassName, @[]);
    }

    NSInteger failedKeys = 0;
    NSInteger matchedKeys = 0;
    BOOL matchAll = specs.firstObject.requiresAll;
    for (FLEXingAdFilterKeySpec *spec in specs) {
        BOOL hit = NO;
        @try {
            id value = [item valueForKeyPath:spec.key];
            if (!value || [value isKindOfClass:[NSNull class]]) continue;

            if (spec.requiredValue.length > 0) {
                // 显式要求精确匹配某个值：避免枚举字段"非零即判广告"的误杀。
                NSString *actual = [value isKindOfClass:[NSString class]] ? value : [value description];
                hit = [actual caseInsensitiveCompare:spec.requiredValue] == NSOrderedSame;
            } else if ([value isKindOfClass:[NSNumber class]]) {
                hit = [value boolValue];
            } else if ([value isKindOfClass:[NSString class]]) {
                NSString *lower = [(NSString *)value lowercaseString];
                hit = lower.length > 0 && ![lower isEqualToString:@"0"] &&
                      ![lower isEqualToString:@"false"] && ![lower isEqualToString:@"no"];
            } else {
                // 非空对象（例如 adInfo / adConfig）按广告条目处理。
                hit = YES;
            }
        } @catch (NSException *exception) {
            // 该键不存在，或 Swift 模型不支持 KVC，继续尝试下一个键。
            failedKeys++;
            continue;
        }
        if (!hit) continue;
        if (!matchAll) return YES;
        matchedKeys++;
    }

    // 全部字段 KVC 均失败：很可能是 Swift 模型不支持 KVC。按类名限流打印一次
    // 诊断日志，再做类名兜底——既不能静默放过广告条目，也不能刷屏。
    if (specs.count > 0 && failedKeys == (NSInteger)specs.count) {
        NSString *className = itemClassName.length > 0 ? itemClassName
                                                       : NSStringFromClass([item class]);
        [FLEXingKVCFailureLogLock() lock];
        BOOL alreadyLogged = [FLEXingKVCFailureLoggedClasses() containsObject:className];
        if (!alreadyLogged) [FLEXingKVCFailureLoggedClasses() addObject:className];
        [FLEXingKVCFailureLogLock() unlock];
        if (!alreadyLogged) {
            NSLog(@"[FlexPatch] ℹ️ 广告标记字段 KVC 全部失败（类：%@，可能是 Swift 模型），"
                  @"改按模型类名兜底判定", className);
        }
        // 类名兜底：Swift 模型通常不暴露 KVC（或字段名不在默认表里），字段判定全部
        // 失败时按模型类名兜底。广告模型的类名本身就是硬证据
        // （HCHomeExtensionAdBannerModel / GDTSplashAdModel / XxxBannerModel），
        // 且只认整词/连写广告特征：Header / Upload / Address / Adapter 这类普通
        // 业务词不会命中，系统类与 FLEX 自身类也已在判定里排除。
        if (FLEXingClassNameLooksLikeAd(className, @[])) return YES;
    }
    if (matchAll) {
        // 组合条件：所有字段必须同时命中才判定为广告。
        return specs.count > 0 && matchedKeys == (NSInteger)specs.count;
    }
    return NO;
}

// ─── 2026-12-09（方案 §5）FilterAdItems 学习型默认键 ─────────────────────────
// 口径：规则明确写了 adFilterKeys → 完全不动（不进本段）。留空的旧规则 / 新规则：
//   · 原 7 个默认键首次就参与剔除（保持旧行为），只受「毒化」约束；
//   · 扩展候选键（isSponsored / promoted_id / _label=广告 …）先影子期只统计，同一条目类
//     连续 3 次都能把数组分开（有命中也有未命中、命中比例 ≤50%）才转正参与剔除；
//   · 毒化：任何键在一次 ≥3 条的数组里命中 100%，或累计 ≥10 个样本命中比例 >80%，
//     对该条目类停用 —— 修掉旧版可能把整个列表删空的问题；
//   · 外部情报库里本 App 已验证的数据层模板键直接转正（仍受毒化约束）。
// 学习表写本进程容器 Library/Preferences/…adfilterkeys.plist，不写 FLEXingAdMemory。

NSString * const FLEXingAdFilterKeyLearningFileName = @"com.github.devnoname120.flexing.adfilterkeys.plist";

typedef NS_ENUM(NSInteger, FLEXingLearnKeyState) {
    FLEXingLearnKeyStateShadow = 0,
    FLEXingLearnKeyStateActive = 1,
    FLEXingLearnKeyStatePoisoned = 2,
};

static NSArray<FLEXingLearnSpec *> *FLEXingLearnCandidatePool(void) {
    static NSArray *pool;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *a = [NSMutableArray array];
        void (^add)(NSString *, NSArray *, BOOL) = ^(NSString *k, NSArray *vals, BOOL legacy) {
            FLEXingLearnSpec *s = [FLEXingLearnSpec new];
            s.key = k; s.legacy = legacy;
            if (vals) {
                NSMutableSet *set = [NSMutableSet set];
                for (NSString *v in vals) [set addObject:v.lowercaseString];
                s.values = set;
                s.name = [NSString stringWithFormat:@"%@=%@", k, [vals componentsJoinedByString:@"|"]];
            } else {
                s.name = k;
            }
            [a addObject:s];
        };
        for (NSString *k in @[@"isAd", @"isAdvertisement", @"isAdv", @"isAdvertising", @"adType", @"adFlag", @"adInfo"])
            add(k, nil, YES);
        for (NSString *k in @[@"isAdvertise", @"isAdvert", @"is_ad", @"isAD", @"isSponsored", @"isPromoted", @"hasAd",
                              @"adModel", @"adData", @"ad_info", @"adInfoModel", @"promoted_id", @"promotedContent",
                              @"sponsorInfo"])
            add(k, nil, NO);
        NSArray *adWords = @[@"广告", @"推广", @"赞助", @"Sponsored", @"Promoted", @"Ad", @"AD"];
        for (NSString *k in @[@"label", @"_label", @"tag", @"tagName", @"typeName", @"badge"]) add(k, adWords, NO);
        for (NSString *k in @[@"cardType", @"showType", @"itemType"]) add(k, @[@"ad", @"advert"], NO);
        pool = [a copy];
    });
    return pool;
}

static NSLock *FLEXingLearnLock(void) {
    static NSLock *l; static dispatch_once_t o; dispatch_once(&o, ^{ l = [NSLock new]; }); return l;
}
static NSString *FLEXingLearnStorePath(void) {
    NSString *library = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    return library.length ? [[library stringByAppendingPathComponent:@"Preferences"]
                             stringByAppendingPathComponent:FLEXingAdFilterKeyLearningFileName] : nil;
}
/// 结构：{ 条目类: { 键名: { s: 状态, h: 命中, n: 样本, r: 分离轮数 } } }（只存本 App）
static NSMutableDictionary<NSString *, NSMutableDictionary *> *FLEXingLearnTable(void) {
    static NSMutableDictionary *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = [NSMutableDictionary dictionary];
        NSString *path = FLEXingLearnStorePath();
        NSDictionary *disk = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
        NSDictionary *mine = [disk[@"classes"] isKindOfClass:NSDictionary.class] ? disk[@"classes"] : nil;
        [mine enumerateKeysAndObjectsUsingBlock:^(NSString *cls, NSDictionary *keys, BOOL *stop) {
            if (![keys isKindOfClass:NSDictionary.class]) return;
            NSMutableDictionary *m = [NSMutableDictionary dictionary];
            [keys enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSDictionary *v, BOOL *s2) {
                if ([v isKindOfClass:NSDictionary.class]) m[k] = [v mutableCopy];
            }];
            table[cls] = m;
        }];
    });
    return table;
}
static BOOL gFLEXingLearnDirty = NO;
static BOOL gFLEXingLearnSaveScheduled = NO;
static void FLEXingLearnScheduleSave(void) {
    if (gFLEXingLearnSaveScheduled) return;
    gFLEXingLearnSaveScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [FLEXingLearnLock() lock];
        gFLEXingLearnSaveScheduled = NO;
        NSDictionary *snapshot = nil;
        if (gFLEXingLearnDirty) {
            gFLEXingLearnDirty = NO;
            NSMutableDictionary *copy = [NSMutableDictionary dictionary];
            [FLEXingLearnTable() enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSMutableDictionary *v, BOOL *stop) {
                NSMutableDictionary *inner = [NSMutableDictionary dictionary];
                [v enumerateKeysAndObjectsUsingBlock:^(id kk, id vv, BOOL *s2) { inner[kk] = [vv copy]; }];
                copy[k] = inner;
            }];
            snapshot = @{ @"bundle": NSBundle.mainBundle.bundleIdentifier ?: @"",
                          @"updated": @([NSDate date].timeIntervalSince1970), @"classes": copy };
        }
        [FLEXingLearnLock() unlock];
        NSString *path = FLEXingLearnStorePath();
        if (snapshot && path) [snapshot writeToFile:path atomically:YES];
    });
}

/// (类, 键) KVC 失败缓存：同类同键失败一次后不再试（Swift 模型每次抛异常是热路径开销）。
static NSMutableSet<NSString *> *FLEXingLearnKVCFailures(void) {
    static NSMutableSet *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [NSMutableSet set]; }); return s;
}

/// 1 = 命中，0 = 未命中，-1 = 键不可用。
static NSInteger FLEXingLearnEvaluate(id item, NSString *className, FLEXingLearnSpec *spec) {
    NSString *failKey = [NSString stringWithFormat:@"%@|%@", className, spec.key];
    [FLEXingLearnLock() lock];
    BOOL failed = [FLEXingLearnKVCFailures() containsObject:failKey];
    [FLEXingLearnLock() unlock];
    if (failed) return -1;
    id value = nil;
    @try {
        value = [item valueForKeyPath:spec.key];
    } @catch (__unused NSException *e) {
        [FLEXingLearnLock() lock];
        if (FLEXingLearnKVCFailures().count < 4096) [FLEXingLearnKVCFailures() addObject:failKey];
        [FLEXingLearnLock() unlock];
        return -1;
    }
    if (!value || [value isKindOfClass:NSNull.class]) return 0;
    if (spec.values) {
        NSString *actual = [value isKindOfClass:NSString.class] ? value : [value description];
        return [spec.values containsObject:actual.lowercaseString] ? 1 : 0;
    }
    if ([value isKindOfClass:NSNumber.class]) return [value boolValue] ? 1 : 0;
    if ([value isKindOfClass:NSString.class]) {
        NSString *lower = [(NSString *)value lowercaseString];
        return (lower.length > 0 && ![lower isEqualToString:@"0"] && ![lower isEqualToString:@"false"] &&
                ![lower isEqualToString:@"no"]) ? 1 : 0;
    }
    if ([value isKindOfClass:NSArray.class] || [value isKindOfClass:NSDictionary.class]) {
        return [(id)value count] > 0 ? 1 : 0;
    }
    return 1;
}

static id FLEXingFilterAdItemsLearning(NSArray *items, NSArray<FLEXingAdFilterKeySpec *> *legacySpecs) {
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return items;
    // 按条目类分组：学习与毒化都以「条目类」为单位。
    NSMutableDictionary<NSString *, NSMutableArray *> *groups = [NSMutableDictionary dictionary];
    for (id item in items) {
        if (!item || [item isKindOfClass:NSNull.class] || [item isKindOfClass:NSString.class] ||
            [item isKindOfClass:NSNumber.class] || [item isKindOfClass:NSArray.class] ||
            [item isKindOfClass:NSDictionary.class]) continue;
        NSString *cn = NSStringFromClass([item class]) ?: @"?";
        NSMutableArray *g = groups[cn] ?: (groups[cn] = [NSMutableArray array]);
        if (g.count < 200) [g addObject:item];
    }
    NSArray<FLEXingLearnSpec *> *pool = FLEXingLearnCandidatePool();
    NSHashTable *drop = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];

    [groups enumerateKeysAndObjectsUsingBlock:^(NSString *cn, NSMutableArray *group, BOOL *stop) {
        __block NSUInteger n = group.count;
        for (FLEXingLearnSpec *spec in pool) {
            // 热路径预算：影子期 / 已毒化的键只抽样前 40 条统计，转正的键才逐条判定。
            [FLEXingLearnLock() lock];
            NSDictionary *prior = FLEXingLearnTable()[cn][spec.name];
            [FLEXingLearnLock() unlock];
            NSInteger priorState = prior ? [prior[@"s"] integerValue]
                                         : ((spec.legacy || spec.trusted) ? FLEXingLearnKeyStateActive : FLEXingLearnKeyStateShadow);
            if (priorState == FLEXingLearnKeyStatePoisoned) continue;
            NSArray *sample = (priorState == FLEXingLearnKeyStateActive || group.count <= 40)
                ? group : [group subarrayWithRange:NSMakeRange(0, 40)];
            n = sample.count;
            NSMutableArray *hitItems = [NSMutableArray array];
            BOOL usable = NO;
            for (id item in sample) {
                NSInteger r = FLEXingLearnEvaluate(item, cn, spec);
                if (r < 0) { usable = NO; break; }
                usable = YES;
                if (r == 1) [hitItems addObject:item];
            }
            if (!usable) continue;
            NSUInteger h = hitItems.count;
            [FLEXingLearnLock() lock];
            NSMutableDictionary *keys = FLEXingLearnTable()[cn] ?: (FLEXingLearnTable()[cn] = [NSMutableDictionary dictionary]);
            NSMutableDictionary *rec = keys[spec.name];
            if (!rec) {
                rec = [@{ @"s": @((spec.legacy || spec.trusted) ? FLEXingLearnKeyStateActive : FLEXingLearnKeyStateShadow),
                          @"h": @0, @"n": @0, @"r": @0 } mutableCopy];
                if (h > 0 || spec.legacy || spec.trusted) { keys[spec.name] = rec; gFLEXingLearnDirty = YES; }
            }
            NSInteger state = [rec[@"s"] integerValue];
            NSInteger totalH = [rec[@"h"] integerValue] + h, totalN = [rec[@"n"] integerValue] + n;
            rec[@"h"] = @(totalH); rec[@"n"] = @(totalN);
            if (state != FLEXingLearnKeyStatePoisoned) {
                BOOL poisonNow = (n >= 3 && h == n) || (totalN >= 10 && (double)totalH / totalN > 0.8);
                if (poisonNow) {
                    state = FLEXingLearnKeyStatePoisoned;
                    NSLog(@"[FlexPatch] FilterAdItems 学习：键 %@ 在 %@ 上命中过宽（%lu/%lu），已停用",
                          spec.name, cn, (unsigned long)h, (unsigned long)n);
                } else if (h > 0 && h < n && (double)h / n <= 0.5) {
                    NSInteger rounds = [rec[@"r"] integerValue] + 1;
                    rec[@"r"] = @(rounds);
                    if (state == FLEXingLearnKeyStateShadow && rounds >= 3) state = FLEXingLearnKeyStateActive;
                }
                rec[@"s"] = @(state);
                gFLEXingLearnDirty = YES;
            }
            [FLEXingLearnLock() unlock];
            if (state == FLEXingLearnKeyStateActive && h > 0) {
                for (id it in hitItems) [drop addObject:it];
            }
        }
    }];
    FLEXingLearnScheduleSave();

    // 旧行为保底：原默认键全部 KVC 失败时的「类名兜底」仍然生效（毒化只作用于字段）。
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:items.count];
    for (id item in items) {
        if ([drop containsObject:item]) continue;
        BOOL classFallback = NO;
        NSString *cn = NSStringFromClass([item class]);
        [FLEXingKVCFailureLogLock() lock];
        BOOL knownFallback = cn.length > 0 && [FLEXingKVCFailureLoggedClasses() containsObject:cn];
        [FLEXingKVCFailureLogLock() unlock];
        if (knownFallback) classFallback = FLEXingClassNameLooksLikeAd(cn, @[]);
        if (!knownFallback && legacySpecs.count > 0) {
            // 首次见到的类：走一次旧判定以登记 KVC 失败类，但只采纳「类名兜底」部分。
            NSInteger failedKeys = 0;
            for (FLEXingAdFilterKeySpec *spec in legacySpecs) {
                @try { (void)[item valueForKeyPath:spec.key]; } @catch (__unused NSException *e) { failedKeys++; }
            }
            if (failedKeys == (NSInteger)legacySpecs.count && cn.length > 0) {
                [FLEXingKVCFailureLogLock() lock];
                [FLEXingKVCFailureLoggedClasses() addObject:cn];
                [FLEXingKVCFailureLogLock() unlock];
                classFallback = FLEXingClassNameLooksLikeAd(cn, @[]);
            }
        }
        if (classFallback) continue;
        [kept addObject:item];
    }
    return kept.count == items.count ? items : kept;
}

NSDictionary<NSString *, id> *FLEXingAdFilterKeyLearningSnapshot(void) {
    [FLEXingLearnLock() lock];
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    [FLEXingLearnTable() enumerateKeysAndObjectsUsingBlock:^(NSString *cls, NSMutableDictionary *keys, BOOL *stop) {
        NSMutableArray *active = [NSMutableArray array], *poisoned = [NSMutableArray array], *shadow = [NSMutableArray array];
        [keys enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSDictionary *rec, BOOL *s2) {
            NSInteger st = [rec[@"s"] integerValue];
            NSString *row = [NSString stringWithFormat:@"%@ (%@/%@)", k, rec[@"h"], rec[@"n"]];
            [(st == FLEXingLearnKeyStateActive ? active : st == FLEXingLearnKeyStatePoisoned ? poisoned : shadow) addObject:row];
        }];
        out[cls] = @{ @"active": active, @"poisoned": poisoned, @"shadow": shadow };
    }];
    [FLEXingLearnLock() unlock];
    return out;
}

static id FLEXingFilterAdItems(NSArray *items, NSArray<FLEXingAdFilterKeySpec *> *specs) {
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return items;

    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:items.count];
    for (id item in items) {
        if (!FLEXingItemLooksLikeAd(item, specs)) [kept addObject:item];
    }
    // 没有广告时返回原数组，保持对象身份，避免影响依赖指针比较的逻辑。
    return kept.count == items.count ? items : kept;
}

- (IMP)_makeFilterAdItemsIMPForRule:(FLEXingRule *)rule
                             method:(Method)method
                             holder:(FLEXingUnitIMPHolder *)holder {
    char *returnType = method_copyReturnType(method);
    char rt = returnType ? returnType[0] : '\0';
    free(returnType);
    if (rt != '@') return nil;

    NSUInteger userArgCount = method_getNumberOfArguments(method) - 2;
    if (userArgCount > 1) return nil;

    NSArray<FLEXingAdFilterKeySpec *> *specs = FLEXingAdFilterKeySpecsForRule(rule);
    SEL sel = NSSelectorFromString(rule.selector);
    // 方案 §5：只有「留空」的规则进入学习型默认；明确写了键的规则行为完全不变。
    BOOL learning = rule.adFilterKeys.length == 0;
    id (^filter)(id) = ^id(id result) {
        if (![result isKindOfClass:[NSArray class]]) return result;
        NSArray *before = (NSArray *)result;
        id after = learning ? FLEXingFilterAdItemsLearning(result, specs)
                            : FLEXingFilterAdItems(result, specs);
        NSInteger removed = (NSInteger)before.count -
                            (after ? (NSInteger)[(NSArray *)after count] : 0);
        if (removed > 0) {
            // 直接效果证据：确实从数据源里移除了广告条目。
            FLEXingNoteMethodEvent(holder, @"filtered", removed, 0, 0);
        } else if (before.count > 0) {
            // 命中但一条也没过滤掉：累计空转样本，用于识别过滤条件匹配不上。
            FLEXingNoteMethodEvent(holder, @"noEffect", 1, 0, 0);
        }
        return after;
    };

    if (userArgCount == 0) {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self) {
            FLEXingTickHit(holder);
            IMP orig = holder.imp;
            if (!orig) return nil;
            return filter(((id (*)(id, SEL))orig)(self, sel));
        });
    }

    char *argTypeRaw = method_copyArgumentType(method, 2);
    char at = argTypeRaw ? argTypeRaw[0] : '\0';
    free(argTypeRaw);

    if (at == '@') {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self, id p1) {
            FLEXingTickHit(holder);
            IMP orig = holder.imp;
            if (!orig) return nil;
            return filter(((id (*)(id, SEL, id))orig)(self, sel, p1));
        });
    }
    if (at == 'B' || at == 'c' || at == 'i' || at == 'l' || at == 'q' ||
        at == 'I' || at == 'L' || at == 'Q' || at == 's' || at == 'S' || at == 'C') {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self, NSInteger p1) {
            FLEXingTickHit(holder);
            IMP orig = holder.imp;
            if (!orig) return nil;
            return filter(((id (*)(id, SEL, NSInteger))orig)(self, sel, p1));
        });
    }
    return nil;
}

// ─── 批次 1：SkipAdInsertion（F0）拦截广告插入点 ──────────────────────────────
// 与 FilterAdItems（F1，作用于"取数组"的 getter）互补：这里作用于"写入数组"的
// 插入方法本身，命中广告标记的条目直接不调用原实现，广告 model 连数组都进不去。
// 条件判断内建在本动作自己的 IMP 里（不复用 conditionKeyPath——它只支持
// 0~1 个用户参数且必须是对象类型，无法覆盖 insert:atIndex: 这类两参数方法）。

- (IMP)_makeSkipAdInsertionIMPForRule:(FLEXingRule *)rule
                                method:(Method)method
                                holder:(FLEXingUnitIMPHolder *)holder {
    // 防御性检查：即便规则是手工构造/导入的，也不允许直接作用于系统基类，
    // 与 AutoCleanAdSubviews 的保护逻辑一致（§6.3 F0 准入条件 ④）。
    NSString *className = rule.className ?: @"";
    if ([className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"] ||
        [className hasPrefix:@"WK"] || [className hasPrefix:@"NS"]) {
        return nil;
    }
    Class targetClass = objc_getClass(className.UTF8String);
    const char *imageName = targetClass ? class_getImageName(targetClass) : NULL;
    if (imageName && strstr(imageName, "/System/Library/")) {
        return nil;
    }

    char *returnTypeRaw = method_copyReturnType(method);
    char rt = returnTypeRaw ? returnTypeRaw[0] : '\0';
    free(returnTypeRaw);
    // 插入方法的返回值通常是 void；少数返回 BOOL 表示插入是否成功。
    // 其它返回类型语义不明确（例如返回插入后的新对象/集合），直接拒绝安装。
    if (rt != 'v' && rt != 'B' && rt != 'c') return nil;

    NSUInteger userArgCount = method_getNumberOfArguments(method) - 2;
    if (userArgCount == 0 || userArgCount > 2) return nil;

    char argTypes[2] = {0, 0};
    NSInteger itemArgPosition = -1; // 第一个对象类型参数的位置（0-based）
    for (NSUInteger i = 0; i < userArgCount; i++) {
        char *argTypeRaw = method_copyArgumentType(method, 2 + i);
        char at = argTypeRaw ? argTypeRaw[0] : '\0';
        free(argTypeRaw);
        BOOL whitelisted = (at == '@' || at == 'B' || at == 'c' || at == 'i' || at == 'l' ||
                           at == 'q' || at == 'I' || at == 'L' || at == 'Q' ||
                           at == 's' || at == 'S' || at == 'C');
        if (!whitelisted) return nil;
        argTypes[i] = at;
        if (at == '@' && itemArgPosition < 0) itemArgPosition = (NSInteger)i;
    }
    if (itemArgPosition < 0) return nil; // 没有对象参数，无法判定待插入条目是否为广告

    NSArray<FLEXingAdFilterKeySpec *> *specs = FLEXingAdFilterKeySpecsForRule(rule);
    SEL sel = NSSelectorFromString(rule.selector);

    // ── 1 个参数：insert:(id)item / addObject:(id)item ──────────────────────
    if (userArgCount == 1) {
        if (rt == 'v') {
            return imp_implementationWithBlock(^(__unsafe_unretained id self, id p1) {
                if (FLEXingItemLooksLikeAd(p1, specs)) {
                    FLEXingTickBlockedInsertion(holder);
                    return; // 条件跳过：不调用原实现，广告条目不会被插入
                }
                IMP orig = holder.imp;
                if (orig) ((void (*)(id, SEL, id))orig)(self, sel, p1);
            });
        }
        return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, id p1) {
            if (FLEXingItemLooksLikeAd(p1, specs)) {
                FLEXingTickBlockedInsertion(holder);
                return NO; // 插入被拦截，视为"未插入成功"
            }
            IMP orig = holder.imp;
            if (!orig) return NO;
            return ((BOOL (*)(id, SEL, id))orig)(self, sel, p1);
        });
    }

    // ── 2 个参数 ──────────────────────────────────────────────────────────
    char otherType = (itemArgPosition == 0) ? argTypes[1] : argTypes[0];
    BOOL itemFirst = (itemArgPosition == 0);

    // (id, id)：两个参数都可能是条目，任一命中即判定为广告（取并集，不漏判）。
    if (otherType == '@') {
        if (rt == 'v') {
            return imp_implementationWithBlock(^(__unsafe_unretained id self, id p1, id p2) {
                BOOL looksAd = FLEXingItemLooksLikeAd(p1, specs) || FLEXingItemLooksLikeAd(p2, specs);
                if (looksAd) { FLEXingTickBlockedInsertion(holder); return; }
                IMP orig = holder.imp;
                if (orig) ((void (*)(id, SEL, id, id))orig)(self, sel, p1, p2);
            });
        }
        return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, id p1, id p2) {
            BOOL looksAd = FLEXingItemLooksLikeAd(p1, specs) || FLEXingItemLooksLikeAd(p2, specs);
            if (looksAd) { FLEXingTickBlockedInsertion(holder); return NO; }
            IMP orig = holder.imp;
            if (!orig) return NO;
            return ((BOOL (*)(id, SEL, id, id))orig)(self, sel, p1, p2);
        });
    }

    BOOL otherIsBool = (otherType == 'B' || otherType == 'c');
    BOOL otherIsInt  = (otherType == 'i' || otherType == 'l' || otherType == 'q' ||
                        otherType == 'I' || otherType == 'L' || otherType == 'Q' ||
                        otherType == 's' || otherType == 'S' || otherType == 'C');
    if (!otherIsBool && !otherIsInt) return nil;

    // (id, index)：典型 insertObject:atIndex:
    if (itemFirst && otherIsInt) {
        if (rt == 'v') {
            return imp_implementationWithBlock(^(__unsafe_unretained id self, id p1, NSInteger p2) {
                if (FLEXingItemLooksLikeAd(p1, specs)) { FLEXingTickBlockedInsertion(holder); return; }
                IMP orig = holder.imp;
                if (orig) ((void (*)(id, SEL, id, NSInteger))orig)(self, sel, p1, p2);
            });
        }
        return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, id p1, NSInteger p2) {
            if (FLEXingItemLooksLikeAd(p1, specs)) { FLEXingTickBlockedInsertion(holder); return NO; }
            IMP orig = holder.imp;
            if (!orig) return NO;
            return ((BOOL (*)(id, SEL, id, NSInteger))orig)(self, sel, p1, p2);
        });
    }
    // (index, id)：典型 addItem:forSection:（index 在前）
    if (!itemFirst && otherIsInt) {
        if (rt == 'v') {
            return imp_implementationWithBlock(^(__unsafe_unretained id self, NSInteger p1, id p2) {
                if (FLEXingItemLooksLikeAd(p2, specs)) { FLEXingTickBlockedInsertion(holder); return; }
                IMP orig = holder.imp;
                if (orig) ((void (*)(id, SEL, NSInteger, id))orig)(self, sel, p1, p2);
            });
        }
        return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, NSInteger p1, id p2) {
            if (FLEXingItemLooksLikeAd(p2, specs)) { FLEXingTickBlockedInsertion(holder); return NO; }
            IMP orig = holder.imp;
            if (!orig) return NO;
            return ((BOOL (*)(id, SEL, NSInteger, id))orig)(self, sel, p1, p2);
        });
    }
    // (id, BOOL)
    if (itemFirst && otherIsBool) {
        if (rt == 'v') {
            return imp_implementationWithBlock(^(__unsafe_unretained id self, id p1, BOOL p2) {
                if (FLEXingItemLooksLikeAd(p1, specs)) { FLEXingTickBlockedInsertion(holder); return; }
                IMP orig = holder.imp;
                if (orig) ((void (*)(id, SEL, id, BOOL))orig)(self, sel, p1, p2);
            });
        }
        return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, id p1, BOOL p2) {
            if (FLEXingItemLooksLikeAd(p1, specs)) { FLEXingTickBlockedInsertion(holder); return NO; }
            IMP orig = holder.imp;
            if (!orig) return NO;
            return ((BOOL (*)(id, SEL, id, BOOL))orig)(self, sel, p1, p2);
        });
    }
    // (BOOL, id)
    if (rt == 'v') {
        return imp_implementationWithBlock(^(__unsafe_unretained id self, BOOL p1, id p2) {
            if (FLEXingItemLooksLikeAd(p2, specs)) { FLEXingTickBlockedInsertion(holder); return; }
            IMP orig = holder.imp;
            if (orig) ((void (*)(id, SEL, BOOL, id))orig)(self, sel, p1, p2);
        });
    }
    return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, BOOL p1, id p2) {
        if (FLEXingItemLooksLikeAd(p2, specs)) { FLEXingTickBlockedInsertion(holder); return NO; }
        IMP orig = holder.imp;
        if (!orig) return NO;
        return ((BOOL (*)(id, SEL, BOOL, id))orig)(self, sel, p1, p2);
    });
}

// ─── 批次 2：InvokeAdFinish（S2）调用原实现后触发已验证的结束/跳过 selector ──
// 严格按设计文档 §5.2 S2 准入条件 ②：仅支持 0 个用户参数、返回 void 的宿主方法
// ——参数/返回值越复杂，"调用原实现后再触发另一个 selector"的时序就越难保证
// 安全，宁可拒绝安装也不猜测分支。rule.value 承载"已验证的结束/跳过 selector"
// 名字（同样要求 0 参数、返回 void），与 §2.5 的提醒一致：不盲改仅表示展示
// 状态的属性（如 isAdFinished），必须是能触发真实结束流程的动作方法。

- (IMP)_makeInvokeAdFinishIMPForRule:(FLEXingRule *)rule
                               method:(Method)method
                               holder:(FLEXingUnitIMPHolder *)holder {
    char *returnTypeRaw = method_copyReturnType(method);
    char rt = returnTypeRaw ? returnTypeRaw[0] : '\0';
    free(returnTypeRaw);
    if (rt != 'v') return nil;
    if (method_getNumberOfArguments(method) - 2 != 0) return nil;

    NSString *finishSelectorName = rule.value;
    if (finishSelectorName.length == 0 || [finishSelectorName containsString:@":"]) return nil;
    // 防守：结束 selector 与被打断的宿主方法同名时，调用原实现后会再次进入本 IMP，
    // 形成无限递归。宁可拒绝安装，也不能让目标 App 卡死/栈溢出。
    if ([finishSelectorName isEqualToString:rule.selector]) return nil;

    SEL hookedSel = NSSelectorFromString(rule.selector);
    SEL finishSel = NSSelectorFromString(finishSelectorName);

    return imp_implementationWithBlock(^(__unsafe_unretained id self) {
        FLEXingTickHit(holder);
        IMP orig = holder.imp;
        if (orig) ((void (*)(id, SEL))orig)(self, hookedSel);

        // 安全调用：respondsToSelector 校验 + methodForSelector 取 IMP 直接调用，
        // 不用 performSelector（避免静态分析对不明确选择器的告警）。
        // 与开屏结束层（S1）共用「已调用结束」登记：同一对象只允许调一次结束方法，
        // 否则规则和备用跳过同时命中时会把 dismiss / 结束回调调用两遍。
        if ([self respondsToSelector:finishSel]) {
            if (FLEXingLaunchAdTerminatorHasEndedObject(self)) {
                FLEXingNoteMethodEvent(holder, @"finishAlreadyEnded", 1, 0, 0);
            } else {
                IMP finishImp = [self methodForSelector:finishSel];
                if (finishImp) {
                    FLEXingLaunchAdTerminatorNoteEndedObject(self);
                    ((void (*)(id, SEL))finishImp)(self, finishSel);
                    FLEXingNoteMethodEvent(holder, @"finished", 1, 0, 0);
                } else {
                    FLEXingNoteMethodEvent(holder, @"finishMissing", 1, 0, 0);
                }
            }
        } else {
            FLEXingNoteMethodEvent(holder, @"finishMissing", 1, 0, 0);
        }
    });
}

// ─── 卸载 ─────────────────────────────────────────────────────────────────

- (BOOL)uninstallRule:(FLEXingRule *)rule needsReboot:(BOOL *)needsReboot {
    NSString *iKey = idempotentKey(rule.className, rule.selector, rule.isClassMethod);
    [_lock lock];
    // 规则被撤销时，它在「类未加载」队列里的登记也要一起走 —— 否则类之后加载进来
    // 会把一条已删除的规则装回去。
    NSIndexSet *pendingIndexes = [_pending indexesOfObjectsPassingTest:^BOOL(FLEXingPendingRule *p, NSUInteger idx, BOOL *stop) {
        return [p.rule.ruleUUID isEqualToString:rule.ruleUUID];
    }];
    [_pending removeObjectsAtIndexes:pendingIndexes];
    FLEXingUnitRecord *record = _installed[iKey];
    if (!record) {
        [_lock unlock];
        if (needsReboot) *needsReboot = NO;
        return YES; // 未安装，视为成功
    }

    // 消息转发兜底装的：经转发引擎 + HookRegistry 还原（记录本身只标停用，途中调用仍走原实现）
    if (record.isForward) {
        Class targetClass = objc_getClass(record.className.UTF8String);
        if (targetClass && record.forwardOwner.length > 0) {
            Class lookupClass = record.isClassMethod ? object_getClass(targetClass) : targetClass;
            FLEXingForwardEngineUninstall(lookupClass, NSSelectorFromString(record.selector),
                                          record.isClassMethod, record.forwardOwner);
        }
        [_installed removeObjectForKey:iKey];
        [_byUUID removeObjectForKey:rule.ruleUUID];
        rule.installStatus = nil;
        [_lock unlock];
        if (needsReboot) *needsReboot = NO;
        return YES;
    }

    // 经 HookRegistry 仲裁安装的：只摘自己的 owner，不覆盖别人的钩子。
    if (record.registryOwner.length > 0) {
        Class targetClass = objc_getClass(rule.className.UTF8String);
        if (targetClass) {
            Class lookupClass = rule.isClassMethod ? object_getClass(targetClass) : targetClass;
            FLEXingHookRegistryRestore(lookupClass, NSSelectorFromString(rule.selector),
                                       rule.isClassMethod, record.registryOwner);
        }
        [_installed removeObjectForKey:iKey];
        [_byUUID removeObjectForKey:rule.ruleUUID];
        rule.installStatus = nil;
        [_lock unlock];
        if (needsReboot) *needsReboot = NO;
        return YES;
    }

    if (record.originalIMP) {
        Class targetClass = objc_getClass(rule.className.UTF8String);
        if (targetClass) {
            Class lookupClass = rule.isClassMethod ? object_getClass(targetClass) : targetClass;
            Method method = class_getInstanceMethod(lookupClass, NSSelectorFromString(rule.selector));
            if (method) {
                method_setImplementation(method, record.originalIMP);
            }
        }
        [_installed removeObjectForKey:iKey];
        [_byUUID removeObjectForKey:rule.ruleUUID];
        rule.installStatus = nil;
        [_lock unlock];
        if (needsReboot) *needsReboot = NO;
        return YES;
    } else {
        // 没有原 IMP，无法恢复，需要重启
        [_lock unlock];
        if (needsReboot) *needsReboot = YES;
        return NO;
    }
}

- (void)uninstallAllRules {
    [_lock lock];
    // 迭代已安装记录，逐一恢复（尽力而为）。按记录里保存的类名 / 选择器还原，
    // 不再反解 idempotentKey（见 FLEXingUnitRecord）。
    for (NSString *iKey in _installed.allKeys) {
        FLEXingUnitRecord *record = _installed[iKey];
        if (record.isForward) {
            // 消息转发兜底：必须经转发引擎 + HookRegistry 还原，不能直接写回 IMP
            Class c = objc_getClass(record.className.UTF8String);
            if (c && record.selector.length > 0 && record.forwardOwner.length > 0) {
                FLEXingForwardEngineUninstall(record.isClassMethod ? object_getClass(c) : c,
                                              NSSelectorFromString(record.selector),
                                              record.isClassMethod, record.forwardOwner);
            }
            continue;
        }
        if (record.registryOwner.length > 0 && record.className.length > 0 && record.selector.length > 0) {
            Class c = objc_getClass(record.className.UTF8String);
            if (c) {
                Class lc = record.isClassMethod ? object_getClass(c) : c;
                FLEXingHookRegistryRestore(lc, NSSelectorFromString(record.selector),
                                           record.isClassMethod, record.registryOwner);
            }
            continue;
        }
        if (record.originalIMP && record.className.length > 0 && record.selector.length > 0) {
            Class c = objc_getClass(record.className.UTF8String);
            if (c) {
                Class lc = record.isClassMethod ? object_getClass(c) : c;
                Method m = class_getInstanceMethod(lc, NSSelectorFromString(record.selector));
                if (m) method_setImplementation(m, record.originalIMP);
            }
        } else if (record.originalIMP) {
            // 兜底（理论上不会再有）：按原键格式 className[+-]selector 拆最后一个符号位。
            NSRange pmRange = [iKey rangeOfString:@"+" options:NSBackwardsSearch];
            if (pmRange.location == NSNotFound) pmRange = [iKey rangeOfString:@"-" options:NSBackwardsSearch];
            if (pmRange.location != NSNotFound && pmRange.location > 0 && pmRange.location + 1 < iKey.length) {
                NSString *cls = [iKey substringToIndex:pmRange.location];
                NSString *sel = [iKey substringFromIndex:pmRange.location + 1];
                BOOL isCls = [[iKey substringWithRange:pmRange] isEqualToString:@"+"];
                Class c = objc_getClass(cls.UTF8String);
                if (c) {
                    Class lc = isCls ? object_getClass(c) : c;
                    Method m = class_getInstanceMethod(lc, NSSelectorFromString(sel));
                    if (m) method_setImplementation(m, record.originalIMP);
                }
            }
        }
    }
    // 卸载前把命中数存进本次运行的累计表，重装后可以继续累计。
    FLEXingCumulativeStoreRecords(_installed);
    [_installed removeAllObjects];
    [_byUUID removeAllObjects];
    // 「类未加载」队列一并清空：热重载紧接着按最新快照重新登记，被删除的规则不会残留。
    [_pending removeAllObjects];
    [_lock unlock];
}

// ─── 批量安装 ─────────────────────────────────────────────────────────────────

- (NSDictionary<NSString *, NSNumber *> *)installRules:(NSArray<FLEXingRule *> *)rules {
    NSMutableDictionary *results = [NSMutableDictionary dictionary];
    for (FLEXingRule *r in rules) {
        if (r.layer != FLEXingRuleLayerL1) continue;
        FLEXingUnitInstallResult res = [self installRule:r];
        results[r.ruleUUID] = @(res);
    }
    return results;
}

// ─── 类延迟加载重扫 ───────────────────────────────────────────────────────────

- (void)rescanPendingRules {
    // 1.7.31（审查 F2-2）：整轮在锁内完成。以前「锁内拷快照 → 锁外 retryCount++ →
    // 锁内整体重建 _pending」在并发重扫时互相覆盖；而且 _dyld_register_func_for_add_image
    // 注册时会对已加载的每个 image 立即回调（数百次），kMaxRescanRetries=5 在目标类
    // 还没加载时就被烧完，延迟加载的类的规则被永久标「未生效」并丢弃。
    [_lock lock];
    if (_pending.count == 0) {
        [_lock unlock];
        return;
    }
    NSMutableArray<FLEXingPendingRule *> *ready = [NSMutableArray array];
    NSMutableArray<FLEXingPendingRule *> *stillPending = [NSMutableArray array];
    for (FLEXingPendingRule *p in _pending) {
        p.retryCount++;
        Class c = objc_getClass(p.rule.className.UTF8String);
        if (c) {
            [ready addObject:p];
        } else {
            [stillPending addObject:p];
        }
    }
    // 先原子地换掉队列：安装期间再来的重扫不会重复处理同一批。
    _pending = stillPending;
    [_lock unlock];

    // installRule 自己要拿锁，必须在锁外调用。安装失败（方法不存在等）的规则不再回队列，
    // 状态由 installRule 写在 rule.installStatus 上。
    for (FLEXingPendingRule *p in ready) {
        [self installRule:p.rule];
    }
}

// ─── 查询 ─────────────────────────────────────────────────────────────────────

- (BOOL)isInstalledForClassName:(NSString *)className selector:(NSString *)selector isClassMethod:(BOOL)isClassMethod {
    NSString *iKey = idempotentKey(className, selector, isClassMethod);
    [_lock lock];
    BOOL result = _installed[iKey] != nil;
    [_lock unlock];
    return result;
}

- (NSInteger)hitCountForRuleUUID:(NSString *)uuid {
    [_lock lock];
    FLEXingUnitRecord *r = _byUUID[uuid];
    NSInteger count = r ? r.impHolder.hitCount : 0;
    [_lock unlock];
    return count;
}

- (NSTimeInterval)lastHitTimeForRuleUUID:(NSString *)uuid {
    [_lock lock];
    FLEXingUnitRecord *r = _byUUID[uuid];
    NSTimeInterval time = r ? r.impHolder.lastHitTime : 0;
    [_lock unlock];
    return time;
}

- (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)hitSnapshot {
    NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
    [_lock lock];
    for (NSString *uuid in _byUUID) {
        FLEXingUnitRecord *record = _byUUID[uuid];
        if (!record) continue;
        snapshot[uuid] = @{
            @"count": @(record.impHolder.hitCount),
            @"last":  @(record.impHolder.lastHitTime),
        };
    }
    [_lock unlock];
    return snapshot;
}

@end
