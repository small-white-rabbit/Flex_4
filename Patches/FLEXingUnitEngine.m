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
@property (nonatomic)         IMP       originalIMP;
@property (nonatomic, strong) FLEXingUnitIMPHolder *impHolder;
@property (nonatomic, assign) NSInteger hitCount;
@end

@implementation FLEXingUnitRecord
@end

// ─── 待安装记录（类未加载时登记） ─────────────────────────────────────────────

static const NSInteger kMaxRescanRetries = 5;

@interface FLEXingPendingRule : NSObject
@property (nonatomic, strong) FLEXingRule *rule;
@property (nonatomic) NSInteger retryCount;
@end

@implementation FLEXingPendingRule
@end

/// 保存原 IMP 的引用盒子：SetArgument 的替换 IMP 需要"改参数后调用原实现"，
/// 但原 IMP 要到 MSHookMessageEx 之后才能拿到，所以用盒子延迟注入。
@interface FLEXingUnitIMPHolder : NSObject
@property (nonatomic, assign) IMP imp;
/// 命中统计：hook 被调用一次 +1，用于判断规则是否真的生效
@property (nonatomic) NSInteger hitCount;
@property (nonatomic, assign) NSTimeInterval lastHitTime;
@end

// 条件拦截求值（定义在文件后部，供 _conditionalIMPForActionIMP: 提前引用）
static BOOL FLEXingEvaluateRuleCondition(NSString *keyPath, NSString *expected, id self, id arg1);

@implementation FLEXingUnitIMPHolder
@end

static inline void FLEXingTickHit(FLEXingUnitIMPHolder *holder) {
    holder.hitCount += 1;
    holder.lastHitTime = CFAbsoluteTimeGetCurrent();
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
/// idempotentKey → FLEXingUnitRecord
@property (nonatomic, strong) NSMutableDictionary<NSString *, FLEXingUnitRecord *> *installed;
/// ruleUUID → FLEXingUnitRecord（快速按 UUID 查）
@property (nonatomic, strong) NSMutableDictionary<NSString *, FLEXingUnitRecord *> *byUUID;
/// 待安装（类未加载）
@property (nonatomic, strong) NSMutableArray<FLEXingPendingRule *> *pending;
@property (nonatomic, strong) NSLock *lock;
@end

@implementation FLEXingUnitEngine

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

    // ABI 验证检查
    if (!rule.abiValidated) {
        rule.installStatus = @"unvalidated";
        return FLEXingUnitInstallResultABIUnvalidated;
    }

    // 签名白名单检查
    NSString *unsupported = [FLEXingUnitEngine unsupportedReasonForTypeEncoding:rule.typeEncoding];
    if (unsupported) {
        rule.installStatus = [NSString stringWithFormat:@"不支持：%@", unsupported];
        return FLEXingUnitInstallResultUnsupportedSignature;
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

    // 取 Method（只在本类，不走继承链，分支5）
    Method method = NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(lookupClass, &count);
    SEL sel = NSSelectorFromString(rule.selector);
    for (unsigned int idx = 0; idx < count; idx++) {
        if (method_getName(methods[idx]) == sel) {
            method = methods[idx];
            break;
        }
    }
    free(methods);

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

    // 生成替换 IMP
    FLEXingUnitIMPHolder *impHolder = [FLEXingUnitIMPHolder new];
    // 热重载后沿用本次运行之前的命中数，避免列表误报"未命中"。
    FLEXingCumulativeSeedHolder(rule.ruleUUID, impHolder);
    IMP newIMP = [self _makeIMPForRule:rule method:method holder:impHolder];
    if (!newIMP) {
        rule.installStatus = @"hookFailed";
        [_lock unlock];
        return FLEXingUnitInstallResultHookFailed;
    }

    // 安装 hook，保存原 IMP
    IMP originalIMP = NULL;

    if (MSHookMessageEx != NULL) {
        // ElleKit / Substrate 路径
        MSHookMessageEx(lookupClass, sel, newIMP, &originalIMP);
    } else {
        // 降级：method_setImplementation
        originalIMP = method_setImplementation(method, newIMP);
    }

    // SetArgument 的 IMP 需要调用原实现，把原 IMP 注入回盒子里。
    impHolder.imp = originalIMP;

    // 记录
    FLEXingUnitRecord *record = [FLEXingUnitRecord new];
    record.ruleUUID       = rule.ruleUUID;
    record.idempotentKey  = iKey;
    record.originalIMP    = originalIMP;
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
        if (imp && rule.conditionKeyPath.length > 0) {
            imp = [self _conditionalIMPForActionIMP:imp rule:rule method:method holder:holder];
        }
        return imp;
    }

    // 信息流随机插广告：过滤数据源数组里的广告条目（同一 cell 类也能处理）。
    if (action == FLEXingRuleActionFilterAdItems) {
        return [self _makeFilterAdItemsIMPForRule:rule method:method holder:holder];
    }

    // 布局后清扫广告子视图：hook layoutSubviews / didMoveToSuperview。
    if (action == FLEXingRuleActionAutoCleanAdSubviews) {
        return [self _makeAutoCleanIMPForRule:rule method:method holder:holder];
    }

    FLEXingRuleValueType valType = rule.valueType;
    NSString *valStr = rule.value;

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

    // ── 整型返回（int/long/long long 及无符号变体）────────────────────────────
    else if (retType[0] == 'i' || retType[0] == 'l' || retType[0] == 'q' ||
             retType[0] == 'I' || retType[0] == 'L' || retType[0] == 'Q' ||
             retType[0] == 's') {
        NSInteger intVal = [valStr integerValue];
        if (action == FLEXingRuleActionSkip || action == FLEXingRuleActionReturnValue) {
            imp = imp_implementationWithBlock(^NSInteger(__unsafe_unretained id self, ...) {
                FLEXingTickHit(holder);
                return intVal;
            });
        }
    }

    free(retType);

    // 条件拦截：满足 KVC 条件才执行动作，否则回退原实现。
    if (imp && rule.conditionKeyPath.length > 0) {
        imp = [self _conditionalIMPForActionIMP:imp rule:rule method:method holder:holder];
    }
    return imp;
}

// 为"无条件动作 IMP"套一层条件判断。支持 0 参数与"第 1 个参数是对象"两种形态，
// 返回值支持 void / id / BOOL / 整型；其他签名直接放弃安装，避免 ABI 不匹配。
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
    NSString *keyPath = [rule.conditionKeyPath copy];
    NSString *expected = [rule.conditionValue copy];

    if (userArgCount == 0) {
        if (rt == 'v') {
            return imp_implementationWithBlock(^(__unsafe_unretained id self) {
                IMP orig = holder.imp;
                if (FLEXingEvaluateRuleCondition(keyPath, expected, self, nil)) {
                    ((void (*)(id, SEL))actionIMP)(self, sel);
                } else if (orig) {
                    ((void (*)(id, SEL))orig)(self, sel);
                }
            });
        }
        if (rt == '@') {
            return imp_implementationWithBlock(^id(__unsafe_unretained id self) {
                IMP orig = holder.imp;
                if (FLEXingEvaluateRuleCondition(keyPath, expected, self, nil)) {
                    return ((id (*)(id, SEL))actionIMP)(self, sel);
                }
                return orig ? ((id (*)(id, SEL))orig)(self, sel) : nil;
            });
        }
        if (rt == 'B' || rt == 'c') {
            return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self) {
                IMP orig = holder.imp;
                if (FLEXingEvaluateRuleCondition(keyPath, expected, self, nil)) {
                    return ((BOOL (*)(id, SEL))actionIMP)(self, sel);
                }
                return orig ? ((BOOL (*)(id, SEL))orig)(self, sel) : NO;
            });
        }
        if (rt == 'i' || rt == 'l' || rt == 'q' || rt == 'I' || rt == 'L' ||
            rt == 'Q' || rt == 's') {
            return imp_implementationWithBlock(^NSInteger(__unsafe_unretained id self) {
                IMP orig = holder.imp;
                if (FLEXingEvaluateRuleCondition(keyPath, expected, self, nil)) {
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
            if (FLEXingEvaluateRuleCondition(keyPath, expected, self, arg1)) {
                ((void (*)(id, SEL, id))actionIMP)(self, sel, arg1);
            } else if (orig) {
                ((void (*)(id, SEL, id))orig)(self, sel, arg1);
            }
        });
    }
    if (rt == '@') {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self, id arg1) {
            IMP orig = holder.imp;
            if (FLEXingEvaluateRuleCondition(keyPath, expected, self, arg1)) {
                return ((id (*)(id, SEL, id))actionIMP)(self, sel, arg1);
            }
            return orig ? ((id (*)(id, SEL, id))orig)(self, sel, arg1) : nil;
        });
    }
    if (rt == 'B' || rt == 'c') {
        return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self, id arg1) {
            IMP orig = holder.imp;
            if (FLEXingEvaluateRuleCondition(keyPath, expected, self, arg1)) {
                return ((BOOL (*)(id, SEL, id))actionIMP)(self, sel, arg1);
            }
            return orig ? ((BOOL (*)(id, SEL, id))orig)(self, sel, arg1) : NO;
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

static BOOL FLEXingConditionTruthy(id value) {
    if (!value || [value isKindOfClass:[NSNull class]]) return NO;
    if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
    if ([value isKindOfClass:[NSString class]]) {
        NSString *lower = [(NSString *)value lowercaseString];
        return lower.length > 0 && ![lower isEqualToString:@"0"] &&
               ![lower isEqualToString:@"false"] && ![lower isEqualToString:@"no"];
    }
    return YES;
}

static BOOL FLEXingEvaluateRuleCondition(NSString *keyPath, NSString *expected, id self, id arg1) {
    if (keyPath.length == 0) return YES;

    BOOL evaluated = NO;
    id value = nil;
    @try {
        value = [self valueForKeyPath:keyPath];
        evaluated = YES;
    } @catch (__unused NSException *exception) {
        evaluated = NO;
    }
    // cell 的 setModel: 场景：self 上没有该字段，条件写在传入的 model 上。
    if (!evaluated && arg1) {
        @try {
            value = [arg1 valueForKeyPath:keyPath];
            evaluated = YES;
        } @catch (__unused NSException *exception) {
            evaluated = NO;
        }
    }
    // 字段不存在或 Swift 模型不支持 KVC：视为不命中，调用原实现更安全。
    if (!evaluated) return NO;

    if (expected.length == 0) return FLEXingConditionTruthy(value);

    NSString *lower = expected.lowercaseString;
    if ([lower isEqualToString:@"yes"] || [lower isEqualToString:@"true"]) {
        return FLEXingConditionTruthy(value);
    }
    if ([lower isEqualToString:@"no"] || [lower isEqualToString:@"false"] ||
        [lower isEqualToString:@"nil"] || [lower isEqualToString:@"null"]) {
        return !FLEXingConditionTruthy(value);
    }
    NSString *actual = [value isKindOfClass:[NSString class]] ? value : [value description];
    return [actual isEqualToString:expected];
}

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

static BOOL FLEXingClassNameLooksLikeAd(NSString *className, NSArray<NSString *> *extraKeywords) {
    if (className.length == 0) return NO;
    if ([className hasPrefix:@"FLEXing"] || [className hasPrefix:@"FlexPatch"] ||
        [className hasPrefix:@"FLEX"] || [className hasPrefix:@"FHS"]) return NO;
    // 系统类一律不清扫：避免把 UITableViewCell / UIAlertController 等公共组件误伤。
    if ([className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"] ||
        [className hasPrefix:@"WK"] || [className hasPrefix:@"NS"]) return NO;

    for (NSString *keyword in extraKeywords) {
        if ([className rangeOfString:keyword options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    // 复用智能分析的先验表：AdCell / GADBanner / 穿山甲 / 优量汇等，
    // 同时排除 LoadView / ShadowView / AddressView 这类误判。
    return [FLEXingElementPriors isSuspiciousClassName:className];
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

static NSArray<NSString *> *FLEXingAdFilterKeysForRule(FLEXingRule *rule) {
    NSString *raw = rule.adFilterKeys;
    if (raw.length == 0) {
        raw = @"isAd,isAdvertisement,isAdv,isAdvertising,adType,adFlag,adInfo";
    }
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSString *part in [raw componentsSeparatedByString:@","]) {
        NSString *key = [part stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (key.length > 0) [keys addObject:key];
    }
    return keys;
}

static BOOL FLEXingItemLooksLikeAd(id item, NSArray<NSString *> *keys) {
    if (!item || [item isKindOfClass:[NSNull class]]) return NO;

    for (NSString *key in keys) {
        @try {
            id value = [item valueForKeyPath:key];
            if (!value || [value isKindOfClass:[NSNull class]]) continue;

            if ([value isKindOfClass:[NSNumber class]]) {
                if ([value boolValue]) return YES;
                continue;
            }
            if ([value isKindOfClass:[NSString class]]) {
                NSString *lower = [(NSString *)value lowercaseString];
                if (lower.length > 0 && ![lower isEqualToString:@"0"] &&
                    ![lower isEqualToString:@"false"] && ![lower isEqualToString:@"no"]) {
                    return YES;
                }
                continue;
            }
            // 非空对象（例如 adInfo / adConfig）按广告条目处理。
            return YES;
        } @catch (NSException *exception) {
            // 该键不存在，或 Swift 模型不支持 KVC，继续尝试下一个键。
        }
    }
    return NO;
}

static id FLEXingFilterAdItems(NSArray *items, NSArray<NSString *> *keys) {
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return items;

    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:items.count];
    for (id item in items) {
        if (!FLEXingItemLooksLikeAd(item, keys)) [kept addObject:item];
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

    NSArray<NSString *> *keys = FLEXingAdFilterKeysForRule(rule);
    SEL sel = NSSelectorFromString(rule.selector);

    if (userArgCount == 0) {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self) {
            FLEXingTickHit(holder);
            IMP orig = holder.imp;
            if (!orig) return nil;
            return FLEXingFilterAdItems(((id (*)(id, SEL))orig)(self, sel), keys);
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
            return FLEXingFilterAdItems(((id (*)(id, SEL, id))orig)(self, sel, p1), keys);
        });
    }
    if (at == 'B' || at == 'c' || at == 'i' || at == 'l' || at == 'q' ||
        at == 'I' || at == 'L' || at == 'Q') {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self, NSInteger p1) {
            FLEXingTickHit(holder);
            IMP orig = holder.imp;
            if (!orig) return nil;
            return FLEXingFilterAdItems(((id (*)(id, SEL, NSInteger))orig)(self, sel, p1), keys);
        });
    }
    return nil;
}

// ─── 卸载 ─────────────────────────────────────────────────────────────────────

- (BOOL)uninstallRule:(FLEXingRule *)rule needsReboot:(BOOL *)needsReboot {
    NSString *iKey = idempotentKey(rule.className, rule.selector, rule.isClassMethod);
    [_lock lock];
    FLEXingUnitRecord *record = _installed[iKey];
    if (!record) {
        [_lock unlock];
        if (needsReboot) *needsReboot = NO;
        return YES; // 未安装，视为成功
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
    // 迭代已安装记录，逐一恢复（尽力而为）
    for (NSString *iKey in _installed.allKeys) {
        FLEXingUnitRecord *record = _installed[iKey];
        if (record.originalIMP) {
            // 解析 iKey（格式：className[+-]selector）
            NSRange pmRange = [iKey rangeOfString:@"+"];
            if (pmRange.location == NSNotFound) pmRange = [iKey rangeOfString:@"-"];
            if (pmRange.location != NSNotFound) {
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
    [_lock lock];
    NSArray<FLEXingPendingRule *> *snapshot = [_pending copy];
    [_lock unlock];

    NSMutableArray<FLEXingPendingRule *> *stillPending = [NSMutableArray array];

    for (FLEXingPendingRule *p in snapshot) {
        p.retryCount++;
        if (p.retryCount > kMaxRescanRetries) {
            p.rule.installStatus = @"未生效（超过最大重试次数）";
            NSLog(@"[FlexPatch] ⚠ 规则 %@ 超过重试上限，标记未生效", p.rule.ruleUUID);
            continue;
        }
        Class c = objc_getClass(p.rule.className.UTF8String);
        if (c) {
            [self installRule:p.rule]; // 类已加载，尝试安装
        } else {
            [stillPending addObject:p];
        }
    }

    [_lock lock];
    // 重建 pending 列表：移除已超限的，保留仍未加载的
    [_pending removeAllObjects];
    [_pending addObjectsFromArray:stillPending];
    [_lock unlock];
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
