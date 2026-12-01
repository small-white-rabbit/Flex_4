//
//  FLEXingUnitEngine.m
//  FlexPatch
//
//  Hook 后端：直接强链接 libsubstrate.dylib（由 Depends: ellekit 提供），
//  调用 MSHookMessageEx；降级路径：method_setImplementation。
//

#import "FLEXingUnitEngine.h"
#import <objc/runtime.h>
#import <dlfcn.h>

// MSHookMessageEx 来自 libsubstrate（ElleKit 在 roothide 下实现该符号）
// 通过弱引用符号声明，构建时不硬性要求 libsubstrate header
extern void MSHookMessageEx(Class _class, SEL message, IMP hook, IMP *old) __attribute__((weak_import));

// ─── 幂等键 ──────────────────────────────────────────────────────────────────

static inline NSString *idempotentKey(NSString *cls, NSString *sel, BOOL isCls) {
    return [NSString stringWithFormat:@"%@%@%@", cls, isCls ? @"+":@"-", sel];
}

// ─── 阶段1支持的签名白名单 ───────────────────────────────────────────────────
// 返回类型：v(void) @(id) B(BOOL) i(int) l(long) q(long long) I(uint) L(ulong) Q(ulonglong) c(char) s(short)
// 参数类型：@ B i l q I L Q c s（不含结构体 { 、变参、block ^?）

static BOOL isSupportedReturnType(char c) {
    // 允许: void, id, BOOL, 整型族, char, short
    return (c == 'v' || c == '@' || c == 'B' ||
            c == 'i' || c == 'l' || c == 'q' ||
            c == 'I' || c == 'L' || c == 'Q' ||
            c == 'c' || c == 's');
}

static BOOL isSupportedArgType(char c) {
    return (c == '@' || c == 'B' ||
            c == 'i' || c == 'l' || c == 'q' ||
            c == 'I' || c == 'L' || c == 'Q' ||
            c == 'c' || c == 's' ||
            c == ':');  // SEL 也允许
}

// ─── 记录结构 ─────────────────────────────────────────────────────────────────

@interface FLEXingUnitRecord : NSObject
@property (nonatomic, copy)   NSString *ruleUUID;
@property (nonatomic, copy)   NSString *idempotentKey;
@property (nonatomic)         IMP       originalIMP;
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

// ─── FLEXingUnitEngine ────────────────────────────────────────────────────────

@interface FLEXingUnitEngine ()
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

// ─── 类型编码支持检查 ─────────────────────────────────────────────────────────

+ (nullable NSString *)unsupportedReasonForTypeEncoding:(NSString *)encoding {
    if (encoding.length == 0) return @"typeEncoding 为空";
    const char *enc = encoding.UTF8String;
    char retType = enc[0];

    if (retType == '{') return @"不支持结构体返回值（阶段2实现）";
    if (retType == '(') return @"不支持联合体返回值";
    if (retType == 'f' || retType == 'd' || retType == 'D') return @"不支持浮点/双精度返回值（阶段2实现）";
    if (retType == 'b') return @"不支持位域返回值";
    if (retType == '^') return @"不支持指针返回值（阶段2实现）";
    if (!isSupportedReturnType(retType)) return [NSString stringWithFormat:@"不支持的返回类型 '%c'", retType];

    // 解析参数（跳过数字偏移，逐字符检查类型）
    // 格式：return_type [offset] self_type(_cmd_type) [arg_type [offset]]*
    NSInteger argCount = 0;
    BOOL parsingOffset = NO;
    for (NSInteger i = 1; enc[i] != '\0'; i++) {
        char c = enc[i];
        if (c >= '0' && c <= '9') { parsingOffset = YES; continue; }
        parsingOffset = NO;
        if (c == '^') { return @"不支持指针类型参数（阶段2实现）"; }
        if (c == '{') { return @"不支持结构体类型参数（阶段2实现）"; }
        if (c == '[') { return @"不支持数组类型参数"; }
        if (c == '?' || c == 'D') { return @"不支持变参/long double 参数"; }
        if (!isSupportedArgType(c)) {
            return [NSString stringWithFormat:@"不支持的参数类型 '%c'", c];
        }
        argCount++;
        if (argCount > 4) return @"阶段1最多支持2个用户参数（self+_cmd 外）";
    }
    return nil; // 支持
}

+ (NSString *)readableDescriptionForTypeEncoding:(NSString *)encoding {
    if (encoding.length == 0) return @"(unknown)";
    NSDictionary *map = @{
        @"v": @"void", @"@": @"id", @"B": @"BOOL",
        @"i": @"int",  @"l": @"long", @"q": @"long long",
        @"I": @"unsigned int", @"L": @"unsigned long", @"Q": @"unsigned long long",
        @"c": @"char", @"s": @"short", @":": @"SEL", @"#": @"Class",
        @"f": @"float", @"d": @"double",
    };
    char ret = encoding.UTF8String[0];
    NSString *retStr = map[[NSString stringWithFormat:@"%c", ret]] ?: [NSString stringWithFormat:@"'%c'", ret];
    return [NSString stringWithFormat:@"(%@)方法", retStr];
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
    IMP newIMP = [self _makeIMPForRule:rule method:method];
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

    // 记录
    FLEXingUnitRecord *record = [FLEXingUnitRecord new];
    record.ruleUUID       = rule.ruleUUID;
    record.idempotentKey  = iKey;
    record.originalIMP    = originalIMP;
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

- (IMP)_makeIMPForRule:(FLEXingRule *)rule method:(Method)method {
    FLEXingRuleAction action = rule.action;
    FLEXingRuleValueType valType = rule.valueType;
    NSString *valStr = rule.value;

    char *retType = method_copyReturnType(method);
    NSUInteger argCount = method_getNumberOfArguments(method); // 含 self + _cmd

    IMP imp = nil;

    // ── void 返回 ─────────────────────────────────────────────────────────────
    if (retType[0] == 'v') {
        // 对于 skip / setArgument，void 返回直接不调用原实现
        if (action == FLEXingRuleActionSkip || action == FLEXingRuleActionReturnValue) {
            imp = imp_implementationWithBlock(^(__unsafe_unretained id self, ...) {
                // 不调用原实现
            });
        }
        // setArgument 暂不支持修改 void 方法参数（通常无意义）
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
                return boolVal;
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
                return intVal;
            });
        }
    }

    free(retType);
    return imp;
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
    NSInteger count = r ? r.hitCount : 0;
    [_lock unlock];
    return count;
}

@end
