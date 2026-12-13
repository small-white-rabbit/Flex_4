//
//  FLEXingForwardEngine.m
//  FlexPatch — L1 消息转发兜底引擎（P0 跳过 / P1 改返回值 + 原方法后改返回值 + 出错熔断 / P2 改参数 + 条件拦截）
//
//  调用链（被接管的方法）：
//    调用方 → method IMP = _objc_msgForward
//          → -methodSignatureForSelector:（NSObject 默认实现，方法表里仍保留原签名）
//          → -forwardInvocation:（本文件 FLEXingFwdForwardInvocation，每个类接管一次）
//          → 查记录：命中 → 按动作处理；记录已停用 → 走回原实现；没有记录 → 交还接管前的实现
//

#import "FLEXingForwardEngine.h"
#import "FLEXingHookRegistry.h"
#import "FLEXingTypeEncoding.h"
#import "FLEXingRuleModel.h"
#import "../Shared/FLEXingUIStyle.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <os/lock.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

// ─── 常量 ────────────────────────────────────────────────────────────────────

/// 频率熔断：连续 kFLEXingForwardHotWindows 个 1 秒窗口都超过这个速率就自动停用（设计 §5.2）。
static const double kFLEXingForwardMaxCallsPerSecond = 2000.0;
static const NSUInteger kFLEXingForwardHotWindows = 2;
/// 出错熔断：规则值写回连续失败这么多次就自动停用（设计 §5.3）。
static const NSUInteger kFLEXingForwardMaxConsecutiveErrors = 5;
/// 原实现备份 selector 前缀：可读，在 FLEX 里能搜到（设计 R7）。
static NSString * const kFLEXingForwardBackupPrefix = @"flexing_fwd_orig_";

/// 接管后的 -forwardInvocation: / +forwardInvocation:（定义在后面「转发处理」段）
static void FLEXingFwdForwardInvocation(__unsafe_unretained id self, SEL _cmd, NSInvocation *invocation);

// ─── 记录 ────────────────────────────────────────────────────────────────────

@interface FLEXingForwardRecord : NSObject
@property (nonatomic, assign) Class lookupClass;          // 实例方法 = 类；类方法 = 元类
@property (nonatomic, assign) SEL sel;
@property (nonatomic, assign) SEL backupSel;
@property (nonatomic, assign) BOOL isClassMethod;
@property (nonatomic, assign) FLEXingForwardAction action;
@property (nonatomic, copy)   NSString *owner;
@property (nonatomic, assign) IMP originalIMP;
@property (nonatomic, copy, nullable) void (^hitHandler)(void);
@property (nonatomic, copy, nullable) void (^autoDisableHandler)(NSString *reason);
// ── 规则值（安装期一次性解析好，热路径只读）──
/// 返回类型首字符（已跳过限定符）
@property (nonatomic, assign) char returnChar;
@property (nonatomic, assign) NSInteger valueType;
/// 对象返回值：记录强持有，保证 forwardInvocation: 返回后调用方拿到的对象仍然有效
@property (nonatomic, strong, nullable) id resolvedObject;
@property (nonatomic, assign, nullable) Class resolvedClass;
@property (nonatomic, assign) BOOL boolValue;
@property (nonatomic, assign) long long intValue;
@property (nonatomic, assign) double doubleValue;
// ── 改参数（P2）──
/// NSInvocation 里的参数下标（= 参数号 + 1：0 是 self、1 是 _cmd）
@property (nonatomic, assign) NSUInteger argumentInvocationIndex;
/// 安装期按参数真实宽度编码好的字节；对象参数存的是 argumentObject 的指针
@property (nonatomic, copy, nullable) NSData *argumentBytes;
@property (nonatomic, strong, nullable) id argumentObject;
// ── 条件拦截（P2 / P3a）──
/// self + 第 1 个对象参数 + 任意参数懒装箱（P3a）
@property (nonatomic, copy, nullable) BOOL (^conditionHandler)(id self, id _Nullable firstObjectArgument,
                                                              id _Nullable (^ _Nullable argumentAt)(NSUInteger index));
/// 第 1 个参数是对象时才交给条件判断（与 typed 引擎一致）
@property (nonatomic, assign) BOOL firstArgumentIsObject;
/// 各用户参数的类型 token（下标 0 = 参数 #1），条件读参数时按它装箱。
@property (nonatomic, copy, nullable) NSArray<NSString *> *argumentTokens;
@property (nonatomic, assign) NSUInteger consecutiveErrors;
@property (nonatomic, copy, nullable) NSString *lastError;
/// 以下字段只在 gFwdLock 内读写（disabled 允许锁外读：BOOL 撕裂无害，最坏多跑一次原实现）
@property (nonatomic, assign) BOOL disabled;
@property (nonatomic, copy, nullable) NSString *disabledReason;
@property (nonatomic, assign) BOOL fuseScheduled;
@property (nonatomic, assign) CFAbsoluteTime windowStart;
@property (nonatomic, assign) NSUInteger windowCount;
@property (nonatomic, assign) NSUInteger hotWindows;
@property (nonatomic, assign) NSUInteger totalHits;
@end

@implementation FLEXingForwardRecord
@end

static os_unfair_lock gFwdLock = OS_UNFAIR_LOCK_INIT;
/// "%p|selector"（类指针 + selector）→ 记录。卸载只标停用、不删除（R6）。
static NSMutableDictionary<NSString *, FLEXingForwardRecord *> *gFwdRecords;
/// 已接管 forwardInvocation: 的类指针 → 接管前的 forwardInvocation: IMP
static NSMutableDictionary<NSValue *, NSValue *> *gFwdPreviousForwardIMPs;

static void FLEXingFwdEnsureTables(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gFwdRecords = [NSMutableDictionary dictionary];
        gFwdPreviousForwardIMPs = [NSMutableDictionary dictionary];
    });
}

static NSString *FLEXingFwdKey(Class cls, SEL sel) {
    return [NSString stringWithFormat:@"%p|%s", (__bridge void *)cls, sel_getName(sel)];
}

static NSValue *FLEXingFwdClassKey(Class cls) {
    return [NSValue valueWithPointer:(__bridge const void *)cls];
}

// ─── 运行时工具（不触发 +initialize） ─────────────────────────────────────────

/// 沿 superclass 链用 class_copyMethodList 查 IMP。比 class_getMethodImplementation 慢，
/// 但只在安装期用，且绝不触发目标类 +initialize（注入侧可能在后台队列安装）。
static IMP FLEXingFwdLookupIMPNoInit(Class cls, SEL sel) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        unsigned int count = 0;
        Method *list = class_copyMethodList(c, &count);
        IMP found = NULL;
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(list[i]) == sel) { found = method_getImplementation(list[i]); break; }
        }
        free(list);
        if (found) return found;
    }
    return NULL;
}

/// _objc_msgForward：查一个不存在的 selector 拿到，不直接链接私有符号（appfix 同款做法）。
/// NSObject 必然已初始化，这里用 class_getMethodImplementation 没有副作用。
static IMP FLEXingFwdMsgForwardIMP(void) {
    static IMP imp;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SEL probe = sel_registerName("flexing_forward_probe_doesNotExist_7f3a:");
        imp = class_getMethodImplementation([NSObject class], probe);
    });
    return imp;
}

static BOOL FLEXingFwdClassIsInAppImage(Class cls) {
    const char *image = class_getImageName(cls);
    if (!image) return NO;
    static NSString *bundlePath;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bundlePath = [NSBundle.mainBundle.bundlePath stringByResolvingSymlinksInPath] ?: @"";
    });
    if (bundlePath.length == 0) return NO;
    NSString *path = [[NSString stringWithUTF8String:image] stringByResolvingSymlinksInPath];
    return [path hasPrefix:bundlePath];
}

static NSSet<NSString *> *FLEXingFwdHotSelectors(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            // 布局 / 绘制 / 事件：每帧或每次触摸都调
            @"layoutSubviews", @"layoutSublayersOfLayer:", @"drawRect:", @"drawLayer:inContext:",
            @"displayLayer:", @"hitTest:withEvent:", @"pointInside:withEvent:",
            @"touchesBegan:withEvent:", @"touchesMoved:withEvent:", @"touchesEnded:withEvent:",
            @"touchesCancelled:withEvent:", @"sizeThatFits:", @"intrinsicContentSize",
            @"setNeedsLayout", @"layoutIfNeeded", @"updateConstraints", @"traitCollectionDidChange:",
            @"scrollViewDidScroll:", @"tableView:cellForRowAtIndexPath:",
            @"tableView:heightForRowAtIndexPath:", @"collectionView:cellForItemAtIndexPath:",
            @"collectionView:layout:sizeForItemAtIndexPath:",
            // 运行时 / 内存 / KVO 基础方法：转发它们会递归或拖垮整个进程
            @"observeValueForKeyPath:ofObject:change:context:", @"respondsToSelector:",
            @"isKindOfClass:", @"isMemberOfClass:", @"conformsToProtocol:", @"class", @"superclass",
            @"description", @"debugDescription", @"hash", @"isEqual:", @"retain", @"release",
            @"autorelease", @"retainCount", @"dealloc", @".cxx_destruct", @"init", @"copyWithZone:",
            @"mutableCopyWithZone:", @"forwardInvocation:", @"methodSignatureForSelector:",
            @"forwardingTargetForSelector:", @"doesNotRecognizeSelector:", @"valueForKey:",
            @"setValue:forKey:", @"valueForKeyPath:", @"setValue:forKeyPath:",
            @"valueForUndefinedKey:", @"setValue:forUndefinedKey:",
        ]];
    });
    return set;
}

static BOOL FLEXingFwdSelectorLooksVariadic(NSString *name) {
    NSString *lower = name.lowercaseString;
    return [lower containsString:@"withformat:"] || [lower hasSuffix:@"format:"] ||
           [lower containsString:@"format:"] || [lower containsString:@"arguments:"] ||
           [name hasSuffix:@"..."];
}

/// ARC 所有权特殊的方法族（alloc / new / copy / mutableCopy / init）：调用方按 +1 处理返回值、
/// init 还会消耗 self。转发里跳过 / 改返回值都会让引用计数错位（泄漏或过度释放），一律不接管。
static BOOL FLEXingFwdIsOwnershipFamily(NSString *name) {
    NSString *n = name;
    while ([n hasPrefix:@"_"]) n = [n substringFromIndex:1];
    for (NSString *prefix in @[@"alloc", @"new", @"copy", @"mutableCopy", @"init"]) {
        if (![n hasPrefix:prefix]) continue;
        if (n.length == prefix.length) return YES;
        unichar c = [n characterAtIndex:prefix.length];
        if (c == ':' || (c >= 'A' && c <= 'Z')) return YES;
    }
    return NO;
}

/// set + 大写字母开头、只有一个参数：属性 setter，通常调用很频繁。
static BOOL FLEXingFwdLooksLikeSetter(NSString *name) {
    if (name.length < 5 || ![name hasPrefix:@"set"] || ![name hasSuffix:@":"]) return NO;
    unichar c = [name characterAtIndex:3];
    if (!(c >= 'A' && c <= 'Z')) return NO;
    return [name componentsSeparatedByString:@":"].count == 2;
}

// ─── 安全闸门 ────────────────────────────────────────────────────────────────

NSString *FLEXingForwardGateReason(Class lookupClass, SEL sel, BOOL isClassMethod, BOOL requireAppImage) {
    if (!lookupClass || !sel) return @"类或方法为空";
    Class baseClass = isClassMethod ? objc_getClass(class_getName(lookupClass)) : lookupClass;
    if (!baseClass) return @"取不到类";

    Class proxyClass = objc_getClass("NSProxy");
    Class root = baseClass;
    for (Class c = baseClass; c; c = class_getSuperclass(c)) {
        if (proxyClass && c == proxyClass) return @"NSProxy 子类不接管";
        root = c;
    }
    if (root != [NSObject class]) return @"根类不是 NSObject（Swift 原生类 / 自定义根类），不接管";

    if (requireAppImage && !FLEXingFwdClassIsInAppImage(baseClass)) {
        return @"只接管 App 自己的类（系统类 / 系统框架里的类不接管）";
    }

    Class nsRef = isClassMethod ? object_getClass([NSObject class]) : [NSObject class];
    SEL sigSel = @selector(methodSignatureForSelector:);
    if (FLEXingFwdLookupIMPNoInit(lookupClass, sigSel) != FLEXingFwdLookupIMPNoInit(nsRef, sigSel)) {
        return @"这个类自己实现了 methodSignatureForSelector:，不接管";
    }
    SEL fwdSel = @selector(forwardInvocation:);
    IMP currentFwd = FLEXingFwdLookupIMPNoInit(lookupClass, fwdSel);
    if (currentFwd != (IMP)FLEXingFwdForwardInvocation &&
        currentFwd != FLEXingFwdLookupIMPNoInit(nsRef, fwdSel)) {
        return @"这个类的 forwardInvocation: 已被其他代码接管（Aspects / RAC / 其它插件），不接管";
    }

    NSString *name = NSStringFromSelector(sel);
    if (FLEXingFwdSelectorLooksVariadic(name)) {
        return @"疑似变参方法（…format: / …arguments:），转发会丢参数，不接管";
    }
    if ([FLEXingFwdHotSelectors() containsObject:name]) {
        return @"高频 / 运行时基础方法，走转发会明显拖慢或递归，不接管";
    }
    if (FLEXingFwdLooksLikeSetter(name)) {
        return @"属性 setter 通常调用很频繁，不接管";
    }
    if (FLEXingFwdIsOwnershipFamily(name)) {
        return @"alloc / new / copy / init 这类方法的返回值所有权特殊，转发会让引用计数错位，不接管";
    }
    return nil;
}

// ─── 转发处理 ────────────────────────────────────────────────────────────────

static FLEXingForwardRecord *FLEXingFwdLookupRecordLocked(Class startClass, SEL sel) {
    // 沿 superclass 链找：子类实例、KVO 动态子类（NSKVONotifying_*）的 isa 都不是登记类（R5）
    for (Class c = startClass; c; c = class_getSuperclass(c)) {
        FLEXingForwardRecord *record = gFwdRecords[FLEXingFwdKey(c, sel)];
        if (record) return record;
    }
    return nil;
}

static IMP FLEXingFwdPreviousForwardIMPLocked(Class startClass) {
    for (Class c = startClass; c; c = class_getSuperclass(c)) {
        NSValue *value = gFwdPreviousForwardIMPs[FLEXingFwdClassKey(c)];
        if (value) return (IMP)value.pointerValue;
    }
    return NULL;
}

static void FLEXingFwdZeroReturn(NSInvocation *invocation) {
    NSUInteger length = invocation.methodSignature.methodReturnLength;
    if (length == 0) return;
    void *buffer = calloc(1, length);   // 结构体只允许整块置零（R9）
    if (!buffer) return;
    [invocation setReturnValue:buffer];
    free(buffer);
}

/// 走回原实现。优先 -invokeUsingIMP:（_cmd 仍是原 selector），没有就退回备份 selector。
static void FLEXingFwdInvokeOriginal(FLEXingForwardRecord *record, NSInvocation *invocation) {
    static SEL invokeUsingIMP;
    static BOOL hasInvokeUsingIMP;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        invokeUsingIMP = NSSelectorFromString(@"invokeUsingIMP:");
        hasInvokeUsingIMP = [NSInvocation instancesRespondToSelector:invokeUsingIMP];
    });
    if (record.originalIMP && hasInvokeUsingIMP) {
        ((void (*)(id, SEL, IMP))objc_msgSend)(invocation, invokeUsingIMP, record.originalIMP);
        return;
    }
    SEL original = invocation.selector;
    invocation.selector = record.backupSel;
    [invocation invoke];
    invocation.selector = original;
}

/// 按返回值长度开一块清零缓冲区，拷入 size 字节的值后写回。size 大于返回值长度说明
/// 编码与实际不符，拒绝写（写了会越界读）。小端序下窄类型拷进宽缓冲区是安全的。
static BOOL FLEXingFwdWriteReturnBytes(NSInvocation *invocation, const void *value, size_t size) {
    NSUInteger length = invocation.methodSignature.methodReturnLength;
    if (length == 0) return YES;
    if (size > length) return NO;
    void *buffer = calloc(1, length);
    if (!buffer) return NO;
    if (value && size > 0) memcpy(buffer, value, size);
    [invocation setReturnValue:buffer];
    free(buffer);
    return YES;
}

/// 把安装期解析好的规则值写进返回值。返回 nil = 成功；否则返回错误描述（计入出错熔断）。
static NSString *FLEXingFwdApplyRuleValue(FLEXingForwardRecord *record, NSInvocation *invocation) {
    BOOL ok = YES;
    switch (record.returnChar) {
        case 'v':
            return nil;
        case '@': {
            __unsafe_unretained id object = record.resolvedObject;   // 记录强持有，这里不再 retain
            ok = FLEXingFwdWriteReturnBytes(invocation, &object, sizeof(id));
            break;
        }
        case '#': {
            Class cls = record.resolvedClass;
            ok = FLEXingFwdWriteReturnBytes(invocation, &cls, sizeof(Class));
            break;
        }
        case 'B': {
            bool value = record.boolValue;
            ok = FLEXingFwdWriteReturnBytes(invocation, &value, sizeof(bool));
            break;
        }
        case 'c': {   // 32 位 BOOL / char：与 typed 引擎一致按 BOOL 解释
            signed char value = record.boolValue ? 1 : 0;
            ok = FLEXingFwdWriteReturnBytes(invocation, &value, sizeof(value));
            break;
        }
        case 'C': { unsigned char v = (unsigned char)record.intValue;      ok = FLEXingFwdWriteReturnBytes(invocation, &v, sizeof(v)); break; }
        case 's': { short v = (short)record.intValue;                      ok = FLEXingFwdWriteReturnBytes(invocation, &v, sizeof(v)); break; }
        case 'S': { unsigned short v = (unsigned short)record.intValue;    ok = FLEXingFwdWriteReturnBytes(invocation, &v, sizeof(v)); break; }
        case 'i': { int v = (int)record.intValue;                          ok = FLEXingFwdWriteReturnBytes(invocation, &v, sizeof(v)); break; }
        case 'I': { unsigned int v = (unsigned int)record.intValue;        ok = FLEXingFwdWriteReturnBytes(invocation, &v, sizeof(v)); break; }
        case 'l': { long v = (long)record.intValue;                        ok = FLEXingFwdWriteReturnBytes(invocation, &v, sizeof(v)); break; }
        case 'L': { unsigned long v = (unsigned long)record.intValue;      ok = FLEXingFwdWriteReturnBytes(invocation, &v, sizeof(v)); break; }
        case 'q': { long long v = record.intValue;                         ok = FLEXingFwdWriteReturnBytes(invocation, &v, sizeof(v)); break; }
        case 'Q': { unsigned long long v = (unsigned long long)record.intValue; ok = FLEXingFwdWriteReturnBytes(invocation, &v, sizeof(v)); break; }
        case 'f': { float v = (float)record.doubleValue;                   ok = FLEXingFwdWriteReturnBytes(invocation, &v, sizeof(v)); break; }
        case 'd': { double v = record.doubleValue;                         ok = FLEXingFwdWriteReturnBytes(invocation, &v, sizeof(v)); break; }
        default:      // 指针 / C 字符串 / SEL / 结构体：安装期已保证规则值是 nil / 0，整块置零
            ok = FLEXingFwdWriteReturnBytes(invocation, NULL, 0);
            break;
    }
    return ok ? nil : [NSString stringWithFormat:@"返回值长度 %lu 与类型 '%c' 不符",
                       (unsigned long)invocation.methodSignature.methodReturnLength, record.returnChar];
}

static dispatch_queue_t FLEXingFwdFuseQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.roothide.flexpatch.forward-fuse", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

/// 熔断：不在热路径上改运行时，异步经 HookRegistry 还原 IMP，再通知上层改状态。
static void FLEXingFwdScheduleFuse(FLEXingForwardRecord *record, NSString *reason) {
    dispatch_async(FLEXingFwdFuseQueue(), ^{
        FLEXingHookRegistryRestore(record.lookupClass, record.sel, record.isClassMethod, record.owner);
        NSLog(@"[FlexPatch] 转发兜底自动停用 %@[%s %@]：%@",
              record.isClassMethod ? @"+" : @"-", class_getName(record.lookupClass),
              NSStringFromSelector(record.sel), reason);
        void (^handler)(NSString *) = record.autoDisableHandler;
        if (handler) handler(reason);
    });
}

/// 把安装期编码好的参数字节写进 invocation。返回 nil = 成功。
static NSString *FLEXingFwdApplyArgument(FLEXingForwardRecord *record, NSInvocation *invocation) {
    NSUInteger index = record.argumentInvocationIndex;
    NSMethodSignature *signature = invocation.methodSignature;
    if (index < 2 || index >= signature.numberOfArguments) {
        return [NSString stringWithFormat:@"参数 #%lu 越界", (unsigned long)(index - 1)];
    }
    NSData *bytes = record.argumentBytes;
    if (!bytes) return @"参数值没有编码";
    NSUInteger size = 0;
    NSGetSizeAndAlignment([signature getArgumentTypeAtIndex:index], &size, NULL);
    if (size != bytes.length) {
        return [NSString stringWithFormat:@"参数 #%lu 宽度不符（%lu ≠ %lu）", (unsigned long)(index - 1),
                (unsigned long)bytes.length, (unsigned long)size];
    }
    [invocation setArgument:(void *)bytes.bytes atIndex:(NSInteger)index];
    return nil;
}

/// 我们自己的写回（返回值 / 参数）结果：成功清零计数；失败累计，连续 5 次熔断（设计 §5.3）。
static void FLEXingFwdNoteOutcome(FLEXingForwardRecord *record, NSString *error) {
    if (!error) {
        if (record.consecutiveErrors > 0) {
            os_unfair_lock_lock(&gFwdLock);
            record.consecutiveErrors = 0;
            os_unfair_lock_unlock(&gFwdLock);
        }
        return;
    }
    BOOL errorFuse = NO;
    NSString *reason = nil;
    os_unfair_lock_lock(&gFwdLock);
    record.consecutiveErrors++;
    record.lastError = error;
    if (record.consecutiveErrors >= kFLEXingForwardMaxConsecutiveErrors && !record.fuseScheduled) {
        record.fuseScheduled = YES;
        record.disabled = YES;
        record.disabledReason = [NSString stringWithFormat:@"连续出错 %lu 次（最后一次：%@）",
                                 (unsigned long)record.consecutiveErrors, error];
        reason = record.disabledReason;
        errorFuse = YES;
    }
    os_unfair_lock_unlock(&gFwdLock);
    if (errorFuse) FLEXingFwdScheduleFuse(record, reason);
}

/// 按参数真实类型把 NSInvocation 里的值装箱（P3a）。结构体返回 nil（安装期已拒绝）。
static id FLEXingFwdBoxedArgument(NSInvocation *invocation, FLEXingForwardRecord *record, NSUInteger index) {
    if (!invocation || !record || index < 1) return nil;
    if (index > record.argumentTokens.count) return nil;
    NSString *token = record.argumentTokens[index - 1];
    NSUInteger invocationIndex = index + 1;      // 0 = self，1 = _cmd
    if (invocationIndex >= invocation.methodSignature.numberOfArguments) return nil;
    unichar type = token.length > 0 ? [token characterAtIndex:0] : 0;
    switch (type) {
        case '@': {
            __unsafe_unretained id value = nil;
            [invocation getArgument:&value atIndex:invocationIndex];
            return value;
        }
        case '#': {
            __unsafe_unretained Class value = Nil;
            [invocation getArgument:&value atIndex:invocationIndex];
            return value;
        }
        case 'B': { BOOL value = NO;             [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 'c': { char value = 0;              [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 'C': { unsigned char value = 0;     [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 's': { short value = 0;             [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 'S': { unsigned short value = 0;    [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 'i': { int value = 0;               [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 'I': { unsigned int value = 0;      [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 'l': { long value = 0;              [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 'L': { unsigned long value = 0;     [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 'q': { long long value = 0;         [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 'Q': { unsigned long long value = 0;[invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 'f': { float value = 0;             [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case 'd': { double value = 0;            [invocation getArgument:&value atIndex:invocationIndex]; return @(value); }
        case ':': {
            SEL value = NULL;
            [invocation getArgument:&value atIndex:invocationIndex];
            return value ? NSStringFromSelector(value) : nil;
        }
        case '^': {
            void *value = NULL;
            [invocation getArgument:&value atIndex:invocationIndex];
            return [NSValue valueWithPointer:value];
        }
        case '*': {
            const char *value = NULL;
            [invocation getArgument:&value atIndex:invocationIndex];
            return value ? [NSString stringWithUTF8String:value] : nil;
        }
        default:
            return nil;   // 结构体 / 联合体：安装期已由校验拒绝
    }
}

static void FLEXingFwdForwardInvocation(__unsafe_unretained id self, SEL _cmd, NSInvocation *invocation) {
    SEL sel = invocation.selector;
    Class cls = object_getClass(self);
    FLEXingForwardRecord *record = nil;
    IMP previous = NULL;
    BOOL fuse = NO;
    double rate = 0;

    os_unfair_lock_lock(&gFwdLock);
    record = FLEXingFwdLookupRecordLocked(cls, sel);
    if (!record) {
        previous = FLEXingFwdPreviousForwardIMPLocked(cls);
    } else if (!record.disabled) {
        record.totalHits++;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        CFAbsoluteTime elapsed = now - record.windowStart;
        if (elapsed >= 1.0) {
            rate = record.windowCount / elapsed;
            record.hotWindows = (rate > kFLEXingForwardMaxCallsPerSecond) ? record.hotWindows + 1 : 0;
            record.windowStart = now;
            record.windowCount = 0;
            if (record.hotWindows >= kFLEXingForwardHotWindows && !record.fuseScheduled) {
                record.fuseScheduled = YES;
                record.disabled = YES;
                record.disabledReason = [NSString stringWithFormat:@"调用过于频繁（约 %.0f 次/秒）", rate];
                fuse = YES;
            }
        }
        record.windowCount++;
    }
    os_unfair_lock_unlock(&gFwdLock);

    if (!record) {
        // 不是我们登记的方法：交还接管前的 forwardInvocation:（R3）。
        if (previous && previous != (IMP)FLEXingFwdForwardInvocation) {
            ((void (*)(id, SEL, NSInvocation *))previous)(self, _cmd, invocation);
        } else {
            [self doesNotRecognizeSelector:sel];
        }
        return;
    }
    if (fuse) FLEXingFwdScheduleFuse(record, record.disabledReason ?: @"调用过于频繁");
    if (record.disabled) {
        // 已卸载 / 已熔断但 IMP 还没（或没能）还原：走回原实现，行为等同没 hook（R6）。
        FLEXingFwdInvokeOriginal(record, invocation);
        return;
    }

    // 条件拦截（P2 / P3a）：不满足 → 原样调用原实现，不计命中（与 typed 引擎一致）
    BOOL (^condition)(id, id, id (^)(NSUInteger)) = record.conditionHandler;
    if (condition) {
        BOOL matched = NO;
        @try {
            __unsafe_unretained id first = nil;
            if (record.firstArgumentIsObject) [invocation getArgument:&first atIndex:2];
            NSInvocation *invocationRef = invocation;
            FLEXingForwardRecord *recordRef = record;
            matched = condition(self, first, ^id(NSUInteger index) {
                return FLEXingFwdBoxedArgument(invocationRef, recordRef, index);
            });
        } @catch (__unused NSException *e) {
            matched = NO;   // 条件取值抛异常：按不满足处理，走原实现更安全
        }
        if (!matched) {
            FLEXingFwdInvokeOriginal(record, invocation);
            return;
        }
    }

    void (^hit)(void) = record.hitHandler;
    if (hit) hit();

    if (record.action == FLEXingForwardActionSkip) {
        FLEXingFwdZeroReturn(invocation);
        return;
    }

    if (record.action == FLEXingForwardActionSetArgument) {
        NSString *error = nil;
        @try {
            error = FLEXingFwdApplyArgument(record, invocation);
        } @catch (NSException *e) {
            error = [NSString stringWithFormat:@"改参数异常：%@", e.reason ?: e.name];
        }
        FLEXingFwdNoteOutcome(record, error);
        // 改参数失败时参数保持原样；无论成败都调用原实现（原实现的异常照常上抛）
        FLEXingFwdInvokeOriginal(record, invocation);
        return;
    }

    if (record.action == FLEXingForwardActionCallOrigThenOverride) {
        // 原实现抛出的 ObjC 异常不吞，照常向上抛（与没 hook 时一致）
        FLEXingFwdInvokeOriginal(record, invocation);
    }

    // 只对「我们自己的写回」做异常保护与出错计数（设计 §5.3）
    NSString *error = nil;
    @try {
        error = FLEXingFwdApplyRuleValue(record, invocation);
    } @catch (NSException *e) {
        error = [NSString stringWithFormat:@"写回返回值异常：%@", e.reason ?: e.name];
    }
    FLEXingFwdNoteOutcome(record, error);
    // 写回失败时返回值整块置零，至少不把半截数据交给调用方
    if (error) FLEXingFwdZeroReturn(invocation);
}

/// 每个类接管一次 forwardInvocation:，永不撤销（没有记录时就是透传，撤掉反而有并发窗口）。
static NSString *FLEXingFwdEnsureTakeoverLocked(Class lookupClass, BOOL isClassMethod) {
    SEL fwdSel = @selector(forwardInvocation:);
    IMP ours = (IMP)FLEXingFwdForwardInvocation;
    IMP current = FLEXingFwdLookupIMPNoInit(lookupClass, fwdSel);
    if (current == ours) return nil;   // 自己或父类已接管：查记录时会沿父类链找到

    Class nsRef = isClassMethod ? object_getClass([NSObject class]) : [NSObject class];
    if (current != FLEXingFwdLookupIMPNoInit(nsRef, fwdSel)) {
        return @"这个类的 forwardInvocation: 已被其他代码接管，不接管";
    }
    gFwdPreviousForwardIMPs[FLEXingFwdClassKey(lookupClass)] = [NSValue valueWithPointer:(const void *)current];
    if (!class_addMethod(lookupClass, fwdSel, ours, "v@:@")) {
        // 类自己已有这个方法（实现等于 NSObject 默认），直接换 IMP
        unsigned int count = 0;
        Method *list = class_copyMethodList(lookupClass, &count);
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(list[i]) == fwdSel) { method_setImplementation(list[i], ours); break; }
        }
        free(list);
    }
    return nil;
}

// ─── 安装 / 卸载 ─────────────────────────────────────────────────────────────

/// 安装期解析规则值（与 typed 引擎口径一致，见头文件注释）。
static void FLEXingFwdResolveValue(FLEXingForwardRecord *record, NSInteger valueType, NSString *value) {
    record.valueType = valueType;
    NSString *lower = value.lowercaseString ?: @"";
    BOOL boolValue = NO;
    if (valueType == FLEXingRuleValueTypeBoolean) {
        boolValue = [value boolValue];
    } else if ([lower isEqualToString:@"yes"] || [lower isEqualToString:@"true"]) {
        boolValue = YES;
    } else {
        boolValue = [value longLongValue] != 0;
    }
    record.boolValue = boolValue;
    if (valueType == FLEXingRuleValueTypeBoolean) {
        record.intValue = boolValue ? 1 : 0;
        record.doubleValue = boolValue ? 1.0 : 0.0;
    } else {
        record.intValue = [value longLongValue];
        record.doubleValue = [value doubleValue];
    }
    // 对象：只认非空字符串，其余一律 nil（与 typed 引擎 '@' 分支一致）
    record.resolvedObject = (valueType == FLEXingRuleValueTypeString && value.length > 0) ? [value copy] : nil;
    record.resolvedClass = (valueType == FLEXingRuleValueTypeClass) ? FLEXingRuleClassFromLiteral(value) : Nil;
}

/// 按参数类型字符编码一个值（宽度 = 该 C 类型的 sizeof）。不支持的类型返回 nil。
static NSData *FLEXingFwdArgumentBytes(NSString *token, FLEXingForwardRecord *record) {
    unichar t = token.length ? [token characterAtIndex:0] : 0;
    switch (t) {
        case '@': {
            // Block 参数（@?）只允许 nil（安装前已校验），这里强制 nil，避免把字符串当 block 传
            __unsafe_unretained id object = [token isEqualToString:@"@?"] ? nil : record.argumentObject;
            return [NSData dataWithBytes:&object length:sizeof(id)];
        }
        case '#': { Class v = record.resolvedClass;                return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'B': { bool v = record.boolValue;                     return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'c': { signed char v = record.boolValue ? 1 : 0;      return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'C': { unsigned char v = (unsigned char)record.intValue;   return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 's': { short v = (short)record.intValue;                   return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'S': { unsigned short v = (unsigned short)record.intValue; return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'i': { int v = (int)record.intValue;                       return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'I': { unsigned int v = (unsigned int)record.intValue;     return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'l': { long v = (long)record.intValue;                     return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'L': { unsigned long v = (unsigned long)record.intValue;   return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'q': { long long v = record.intValue;                      return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'Q': { unsigned long long v = (unsigned long long)record.intValue; return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'f': { float v = (float)record.doubleValue;                return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case 'd': { double v = record.doubleValue;                      return [NSData dataWithBytes:&v length:sizeof(v)]; }
        case '^': case '*': case ':': { void *v = NULL;                 return [NSData dataWithBytes:&v length:sizeof(v)]; }
        default:  return nil;
    }
}

static NSString *FLEXingFwdActionName(FLEXingForwardAction action) {
    switch (action) {
        case FLEXingForwardActionReturnValue:          return @"改返回值";
        case FLEXingForwardActionCallOrigThenOverride: return @"原方法后改返回值";
        case FLEXingForwardActionSetArgument:          return @"改参数";
        case FLEXingForwardActionSkip:
        default:                                       return @"跳过";
    }
}

static NSInteger FLEXingFwdRuleActionFor(FLEXingForwardAction action) {
    switch (action) {
        case FLEXingForwardActionReturnValue:          return FLEXingRuleActionReturnValue;
        case FLEXingForwardActionCallOrigThenOverride: return FLEXingRuleActionCallOrigThenOverride;
        case FLEXingForwardActionSetArgument:          return FLEXingRuleActionSetArgument;
        case FLEXingForwardActionSkip:
        default:                                       return FLEXingRuleActionSkip;
    }
}

NSString *FLEXingForwardEngineInstall(Class lookupClass, SEL sel, BOOL isClassMethod, Method method,
                                      FLEXingForwardAction action, NSInteger valueType, NSString *value,
                                      NSInteger argumentIndex,
                                      BOOL (^conditionHandler)(id self, id firstObjectArgument,
                                                               id (^argumentAt)(NSUInteger index)),
                                      NSString *owner, BOOL requireAppImage,
                                      void (^hitHandler)(void),
                                      void (^autoDisableHandler)(NSString *reason),
                                      IMP *outPreviousIMP) {
    if (!lookupClass || !sel || !method || owner.length == 0) return @"参数不完整";
    FLEXingFwdEnsureTables();

    NSString *gate = FLEXingForwardGateReason(lookupClass, sel, isClassMethod, requireAppImage);
    if (gate) return gate;

    IMP forwardIMP = FLEXingFwdMsgForwardIMP();
    if (!forwardIMP) return @"取不到消息转发入口";
    IMP current = method_getImplementation(method);
    if (!current) return @"取不到方法当前实现";
    if (current == forwardIMP) return @"这个方法本来就走消息转发（已被其他框架占用），不接管";

    const char *types = method_getTypeEncoding(method);
    if (!types) return @"拿不到方法类型编码";
    // 以运行时的真实签名为准再校验一次（规则里存的 typeEncoding 可能是旧版本 App 的）
    NSString *runtimeEncoding = [NSString stringWithUTF8String:types];
    NSString *typeReason = [FLEXingTypeEncoding forwardUnsupportedReasonForTypeEncoding:runtimeEncoding
                                                                                action:FLEXingFwdRuleActionFor(action)
                                                                             valueType:(action == FLEXingForwardActionSkip ? -1 : valueType)
                                                                                 value:value
                                                                         argumentIndex:argumentIndex];
    if (typeReason) return typeReason;
    NSArray<NSString *> *tokens = [FLEXingTypeEncoding typeTokensForTypeEncoding:runtimeEncoding];
    char returnChar = tokens.count > 0 ? (char)[tokens[0] characterAtIndex:0] : 'v';
    NSMethodSignature *signature = nil;
    @try {
        signature = [NSMethodSignature signatureWithObjCTypes:types];
    } @catch (NSException *e) {
        return [NSString stringWithFormat:@"方法签名解析失败：%@", e.reason ?: e.name];
    }
    if (!signature) return @"方法签名解析失败";

    // 原实现备份到 flexing_fwd_orig_<sel>：只在 -invokeUsingIMP: 不可用时才会被调用。
    SEL backupSel = NSSelectorFromString([kFLEXingForwardBackupPrefix stringByAppendingString:NSStringFromSelector(sel)]);
    if (!class_addMethod(lookupClass, backupSel, current, types)) {
        // 已有备份（热重载再装）：用当前实现刷新，避免指向过期 IMP（R8）
        unsigned int count = 0;
        Method *list = class_copyMethodList(lookupClass, &count);
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(list[i]) == backupSel) { method_setImplementation(list[i], current); break; }
        }
        free(list);
    }

    FLEXingForwardRecord *record = [FLEXingForwardRecord new];
    record.lookupClass = lookupClass;
    record.sel = sel;
    record.backupSel = backupSel;
    record.isClassMethod = isClassMethod;
    record.action = action;
    record.owner = owner;
    record.originalIMP = current;
    record.returnChar = returnChar;
    FLEXingFwdResolveValue(record, valueType, value);
    record.conditionHandler = conditionHandler;
    record.firstArgumentIsObject = tokens.count > 3 && [tokens[3] characterAtIndex:0] == '@' &&
                                   ![tokens[3] isEqualToString:@"@?"];
    // 条件读参数时按 token 装箱（下标 0 = 参数 #1）；安装期定好，调用期不再解析类型。
    record.argumentTokens = tokens.count > 3
        ? [tokens subarrayWithRange:NSMakeRange(3, tokens.count - 3)] : @[];
    if (action == FLEXingForwardActionSetArgument) {
        NSInteger index = argumentIndex > 0 ? argumentIndex : 1;
        NSUInteger invocationIndex = (NSUInteger)index + 1;
        if (invocationIndex >= signature.numberOfArguments || 2 + (NSUInteger)index >= tokens.count) {
            return [NSString stringWithFormat:@"参数 #%ld 不存在", (long)index];
        }
        // 对象参数沿用 typed 引擎口径：非空、非 nil / (FLNULL) 的字面量按字符串传入
        NSString *lowerValue = value.lowercaseString ?: @"";
        BOOL nilLiteral = value.length == 0 || [value isEqualToString:@"(FLNULL)"] ||
                          [lowerValue isEqualToString:@"nil"] || valueType == FLEXingRuleValueTypeNull;
        record.argumentObject = nilLiteral ? nil : [value copy];
        record.resolvedClass = FLEXingRuleClassFromLiteral(value);
        record.argumentInvocationIndex = invocationIndex;
        NSString *argToken = tokens[2 + (NSUInteger)index];
        NSData *bytes = FLEXingFwdArgumentBytes(argToken, record);
        NSUInteger expected = 0;
        NSGetSizeAndAlignment([signature getArgumentTypeAtIndex:invocationIndex], &expected, NULL);
        if (!bytes) {
            return [NSString stringWithFormat:@"参数 #%ld 的类型 %@ 暂不支持改写", (long)index, argToken];
        }
        if (bytes.length != expected) {
            return [NSString stringWithFormat:@"参数 #%ld 宽度不符（%lu ≠ %lu），不改", (long)index,
                    (unsigned long)bytes.length, (unsigned long)expected];
        }
        record.argumentBytes = bytes;
    }
    record.hitHandler = hitHandler;
    record.autoDisableHandler = autoDisableHandler;

    // 先登记记录、接管 forwardInvocation:，最后才换方法 IMP：换完的那一刻起就一定查得到记录。
    os_unfair_lock_lock(&gFwdLock);
    NSString *takeoverError = FLEXingFwdEnsureTakeoverLocked(lookupClass, isClassMethod);
    if (!takeoverError) gFwdRecords[FLEXingFwdKey(lookupClass, sel)] = record;
    os_unfair_lock_unlock(&gFwdLock);
    if (takeoverError) return takeoverError;

    IMP previous = FLEXingHookRegistryInstall(method, lookupClass, sel, isClassMethod, owner, forwardIMP);
    if (!previous) {
        os_unfair_lock_lock(&gFwdLock);
        record.disabled = YES;
        record.disabledReason = @"钩子仲裁拒绝安装";
        os_unfair_lock_unlock(&gFwdLock);
        return @"钩子仲裁拒绝安装";
    }
    if (outPreviousIMP) *outPreviousIMP = previous;
    return nil;
}

BOOL FLEXingForwardEngineUninstall(Class lookupClass, SEL sel, BOOL isClassMethod, NSString *owner) {
    if (!lookupClass || !sel || owner.length == 0) return NO;
    FLEXingFwdEnsureTables();
    FLEXingForwardRecord *record = nil;
    os_unfair_lock_lock(&gFwdLock);
    record = gFwdRecords[FLEXingFwdKey(lookupClass, sel)];
    if (record && [record.owner isEqualToString:owner]) {
        record.disabled = YES;           // 只标停用、不删除：途中的调用仍能走回原实现
        if (!record.disabledReason) record.disabledReason = @"已卸载";
    } else {
        record = nil;
    }
    os_unfair_lock_unlock(&gFwdLock);
    if (!record) return NO;
    return FLEXingHookRegistryRestore(lookupClass, sel, isClassMethod, owner);
}

NSDictionary<NSString *, id> *FLEXingForwardEngineDiagnostics(void) {
    FLEXingFwdEnsureTables();
    NSMutableArray<NSString *> *items = [NSMutableArray array];
    NSUInteger active = 0, disabled = 0, takeovers = 0;
    os_unfair_lock_lock(&gFwdLock);
    takeovers = gFwdPreviousForwardIMPs.count;
    for (FLEXingForwardRecord *r in gFwdRecords.allValues) {
        if (r.disabled) disabled++; else active++;
        [items addObject:[NSString stringWithFormat:@"%@[%s %@] %@ · 命中 %lu 次 · %@",
                          r.isClassMethod ? @"+" : @"-", class_getName(r.lookupClass),
                          NSStringFromSelector(r.sel), FLEXingFwdActionName(r.action), (unsigned long)r.totalHits,
                          r.disabled ? (r.disabledReason ?: @"已停用") : @"生效中"]];
    }
    os_unfair_lock_unlock(&gFwdLock);
    [items sortUsingSelector:@selector(compare:)];
    return @{
        @"records": @(active + disabled), @"active": @(active), @"disabled": @(disabled),
        @"takenOverClasses": @(takeovers), @"items": items,
    };
}
