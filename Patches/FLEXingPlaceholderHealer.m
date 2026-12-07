//
//  FLEXingPlaceholderHealer.m
//  FlexPatch — F6 · 列表占位自愈
//
//  设计取舍（为什么这样写）：
//   * 不走规则、不读 AI 分析包 —— 触发条件完全来自运行时事实：「这一行确实
//     什么都看不到，却还占着高度」。因此不会因为规则漏配而失效。
//   * 尺寸归零放在 self-sizing 的两条通用入口上，而不是压 contentView：
//       - preferredLayoutAttributesFittingAttributes:  → collection cell（含 IGListKit）
//       - systemLayoutSizeFittingSize:（含带优先级的重载）→ table cell / 自适应布局
//     这样不依赖具体列表类型，也不依赖 App 用哪种 layout。
//   * 绝不给可复用 Cell 写 hidden / alpha / frame：只改「这一行被认为需要的尺寸」，
//     判据消失就自动还原，复用成普通行不会继承零高度。
//   * 连续确认 + 实例级确认标记：短暂空白（骨架屏、转场动画）不会被收掉。
//   * 系统类（UI* / _UI*）一律不 Hook：避免拖慢全局列表，这类交给数据层规则。
//

#import "FLEXingPlaceholderHealer.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <stdint.h>
#import <string.h>
#import "FLEXingAppConfig.h"

// ─── 硬预算：所有遍历都必须有界，避免列表滚动时掉帧 ──────────────────────────
static const NSInteger kHealerMaxContainers     = 6;     // 每次最多考察几个列表容器
static const NSInteger kHealerMaxViewVisit      = 700;   // 容器收集阶段最多访问多少视图
static const NSInteger kHealerMaxCellsPerTick   = 120;   // 每次最多考察多少个可见 cell
static const NSInteger kHealerSubtreeDepth      = 3;     // contentView 子树最多下钻几层
static const NSInteger kHealerSubtreeBudget     = 32;    // 单个 cell 最多访问多少个节点
static const CGFloat   kHealerMinHeight         = 24.0;  // 低于这个高度不值得动（分隔行）
static const NSInteger kHealerConfirmTicks      = 3;     // 连续几次判空才锁定
static const NSTimeInterval kHealerTickInterval = 0.6;   // 扫描周期
// 确认标记有效期必须**大于最长扫描间隔**（降频后是 3 × 0.6 = 1.8s），
// 否则标记会在两次扫描之间过期，表现为「收掉 → 还原 → 再收掉」的周期闪烁。
static const NSTimeInterval kHealerConfirmTTL   = 3.0;

/// 实例级「已确认是空占位」标记（存 CFAbsoluteTime）。
/// 钩子只对带这个标记、且当前仍判空的实例生效：cell 复用成普通行后，
/// 实时判空会立刻返回 NO，零高度不会传染给正常条目。
static void *kFLEXingHealerConfirmedKey = &kFLEXingHealerConfirmedKey;

#pragma mark - Hook 记录

@interface FLEXingHealerHookRecord : NSObject
@property (nonatomic, assign) Class cls;
@property (nonatomic, assign) IMP origPCAttrs;    // preferredLayoutAttributesFittingAttributes:
@property (nonatomic, assign) IMP origSize;       // systemLayoutSizeFittingSize:
@property (nonatomic, assign) IMP origSizePrio;   // systemLayoutSizeFittingSize:with...Priority:
@property (nonatomic, assign) BOOL addedPCAttrs;  // YES = 本模块 class_addMethod 加的
@property (nonatomic, assign) BOOL addedSize;
@property (nonatomic, assign) BOOL addedSizePrio;
@end

@implementation FLEXingHealerHookRecord
@end

static NSMutableDictionary<NSNumber *, FLEXingHealerHookRecord *> *gHealerRecords;
static NSLock *gHealerRecordsLock;

#pragma mark - 方法签名校验

/// 只比对返回值前缀：结构体返回值（CGSize）与对象返回值（@）分别校验，
/// 类型编码不符的方法一律不 Hook —— 强转 IMP 必须是同一 ABI，否则直接崩。
static BOOL FLEXingHealerSignatureOK(Method method, const char *returnPrefix) {
    if (!method || !returnPrefix) return NO;
    const char *encoding = method_getTypeEncoding(method);
    if (!encoding) return NO;
    return strncmp(encoding, returnPrefix, strlen(returnPrefix)) == 0;
}

/// 只取类自身实现的方法（不含继承），用来区分「重写」与「继承」。
static Method FLEXingHealerOwnMethod(Class cls, SEL selector) {
    if (!cls) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) {
            found = methods[i];
            break;
        }
    }
    free(methods);
    return found;
}

/// 安装一个方法钩子。返回是否安装成功；origIMP 一定是「非本模块钩子」的实现。
static BOOL FLEXingHealerInstallHook(Class cls, SEL selector, IMP hook,
                                     const char *returnPrefix, BOOL *addedMethod,
                                     IMP *origIMP) {
    if (!cls || !selector || !hook) return NO;
    if (addedMethod) *addedMethod = NO;
    if (origIMP) *origIMP = NULL;

    Method own = FLEXingHealerOwnMethod(cls, selector);
    if (own) {
        if (!FLEXingHealerSignatureOK(own, returnPrefix)) return NO;
        IMP original = method_setImplementation(own, hook);
        if (!original) return NO;
        if (origIMP) *origIMP = original;
        return YES;
    }

    Method inherited = class_getInstanceMethod(cls, selector);
    if (!inherited || !FLEXingHealerSignatureOK(inherited, returnPrefix)) return NO;
    IMP superIMP = method_getImplementation(inherited);
    const char *typeEncoding = method_getTypeEncoding(inherited);
    if (!superIMP || !typeEncoding) return NO;
    if (!class_addMethod(cls, selector, hook, typeEncoding)) return NO;
    if (addedMethod) *addedMethod = YES;
    if (origIMP) *origIMP = superIMP;
    return YES;
}

static FLEXingHealerHookRecord *FLEXingHealerRecordForClass(Class cls) {
    if (!cls || !gHealerRecords || !gHealerRecordsLock) return nil;
    // 加锁读：钩子可能在任意线程被调用，而 stop / 安装会在主线程写这张表。
    [gHealerRecordsLock lock];
    FLEXingHealerHookRecord *found = nil;
    Class cursor = cls;
    NSInteger guard = 0;
    while (cursor && guard++ < 4) {   // 兼容 KVO / 运行时动态子类
        found = gHealerRecords[@((uintptr_t)cursor)];
        if (found) break;
        cursor = class_getSuperclass(cursor);
    }
    [gHealerRecordsLock unlock];
    return found;
}

#pragma mark - 空白判定

/// 该视图自身是否不可见（不涉及子树）。
static BOOL FLEXingHealerViewInvisible(UIView *view) {
    if (!view) return YES;
    if (view.hidden) return YES;
    if (view.alpha <= 0.01) return YES;
    return NO;
}

/// contentView 子树是否「整体不可见」：所有叶子要么 hidden / 全透明，
/// 要么尺寸为 0；无子视图也算空。超预算一律返回 NO（不敢断言就不动）。
static BOOL FLEXingHealerSubtreeAllInvisible(UIView *view, NSInteger depth, NSInteger *visited) {
    if (!view) return YES;
    if (depth > kHealerSubtreeDepth || *visited >= kHealerSubtreeBudget) return NO;
    (*visited)++;

    if (depth > 0 && FLEXingHealerViewInvisible(view)) return YES;

    NSArray<UIView *> *subviews = view.subviews;
    if (subviews.count == 0) {
        CGSize size = view.bounds.size;
        return size.width <= 0.5 || size.height <= 0.5;
    }
    for (UIView *subview in subviews) {
        if (!FLEXingHealerSubtreeAllInvisible(subview, depth + 1, visited)) return NO;
    }
    return YES;
}

/// 判定一个 cell 是否是「纯空白占位」——只看内容可见性，**不看当前高度**。
/// 三条判据任一成立即可：
///   A. cell 自身 hidden / 全透明（规则隐藏了整个 cell，但行高还在）；
///   B. contentView 子树整体不可见（广告子视图被隐藏，外壳仍占位）；
///   C. contentView 干脆没有子视图（空壳）。
///
/// 为什么不能带「高度必须 ≥ N」：尺寸层坍陷生效后这一行的高度已经接近 0，
/// 若判据再要求高度，会出现「坍陷 → 高度变小 → 判不空 → 还原 → 再坍陷」的抖动。
/// 高度门槛只在扫描阶段用（识别「值得处理的空白」），不参与钩子期判定。
static BOOL FLEXingHealerCellContentInvisible(id cell) {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    UIView *view = (UIView *)cell;
    if (FLEXingHealerViewInvisible(view)) return YES;

    UIView *contentView = nil;
    if ([view respondsToSelector:@selector(contentView)]) {
        contentView = [(id)view contentView];
    }
    if (!contentView) return NO;
    if (contentView.subviews.count == 0) return YES;

    NSInteger visited = 0;
    return FLEXingHealerSubtreeAllInvisible(contentView, 0, &visited);
}

/// 扫描期判据：内容不可见，且这一行确实还占着值得回收的高度。
static BOOL FLEXingHealerCellLooksEmpty(id cell) {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    UIView *view = (UIView *)cell;
    if (view.bounds.size.height < kHealerMinHeight) return NO;
    return FLEXingHealerCellContentInvisible(cell);
}

/// 钩子期判据：实例必须「已被扫描确认」且「当前内容仍不可见」。
/// 双重条件保证：cell 复用成普通行后立刻不再坍陷，不会污染正常条目。
static BOOL FLEXingHealerShouldCollapse(id cell) {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    NSNumber *stamp = objc_getAssociatedObject(cell, kFLEXingHealerConfirmedKey);
    if (!stamp) return NO;
    if (CFAbsoluteTimeGetCurrent() - stamp.doubleValue > kHealerConfirmTTL) return NO;
    return FLEXingHealerCellContentInvisible(cell);
}

#pragma mark - 尺寸钩子

static id FLEXingHealerPCAttrs(id self, SEL _cmd, id layoutAttributes) {
    FLEXingHealerHookRecord *record = FLEXingHealerRecordForClass([self class]);
    // 映射已空（卸载/热重载）但方法还没换回去：绝不能凭空造尺寸，原样返回。
    if (!record) return layoutAttributes;
    id result = layoutAttributes;
    if (record.origPCAttrs) {
        result = ((id (*)(id, SEL, id))record.origPCAttrs)(self, _cmd, layoutAttributes);
    }
    if (!FLEXingHealerShouldCollapse(self)) return result;
    if (![result isKindOfClass:[UICollectionViewLayoutAttributes class]]) return result;

    UICollectionViewLayoutAttributes *attributes = (UICollectionViewLayoutAttributes *)result;
    CGRect frame = attributes.frame;
    if (frame.size.height <= 0.5) return attributes;   // 已经是零高度，不重复改
    frame.size.height = 0.01;                           // 用极小非零值，避免被当成“未计算”
    attributes.frame = frame;
    return attributes;
}

static CGSize FLEXingHealerSize(id self, SEL _cmd, CGSize targetSize) {
    FLEXingHealerHookRecord *record = FLEXingHealerRecordForClass([self class]);
    if (!record) return targetSize;   // 映射已空：原样返回，不凭空造尺寸
    CGSize size = targetSize;
    if (record.origSize) {
        size = ((CGSize (*)(id, SEL, CGSize))record.origSize)(self, _cmd, targetSize);
    }
    if (!FLEXingHealerShouldCollapse(self)) return size;
    return CGSizeMake(size.width, 0.01);
}

static CGSize FLEXingHealerSizePrio(id self, SEL _cmd, CGSize targetSize,
                                    float horizontalPriority, float verticalPriority) {
    FLEXingHealerHookRecord *record = FLEXingHealerRecordForClass([self class]);
    if (!record) return targetSize;   // 映射已空：原样返回，不凭空造尺寸
    CGSize size = targetSize;
    if (record.origSizePrio) {
        size = ((CGSize (*)(id, SEL, CGSize, float, float))record.origSizePrio)(
            self, _cmd, targetSize, horizontalPriority, verticalPriority);
    }
    if (!FLEXingHealerShouldCollapse(self)) return size;
    return CGSizeMake(size.width, 0.01);
}

#pragma mark - 容器 / 窗口查找

static UIWindow *FLEXingHealerActiveWindow(void) {
    UIApplication *application = [UIApplication sharedApplication];
    if (!application) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<UIWindow *> *windows = application.windows;
#pragma clang diagnostic pop
    UIWindow *fallback = nil;
    for (UIWindow *window in windows) {
        if (window.hidden || window.alpha <= 0.01) continue;
        if (window.isKeyWindow) return window;
        if (!fallback) fallback = window;
    }
    return fallback;
}

static void FLEXingHealerCollectContainers(UIView *view, NSMutableArray<UIScrollView *> *out,
                                          NSInteger depth, NSInteger *visited) {
    if (!view || depth > 14) return;
    if (*visited >= kHealerMaxViewVisit || out.count >= kHealerMaxContainers) return;
    (*visited)++;

    if ([view isKindOfClass:[UITableView class]] || [view isKindOfClass:[UICollectionView class]]) {
        [out addObject:(UIScrollView *)view];
        // 嵌套列表（如 cell 内的横向列表）单独考察，但仍继续向下找主列表。
    }
    for (UIView *subview in view.subviews) {
        FLEXingHealerCollectContainers(subview, out, depth + 1, visited);
    }
}

#pragma mark - 自愈器

@interface FLEXingPlaceholderHealer ()
@property (nonatomic, copy)   NSString *bundleIdentifier;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL hooksReverted;
@property (nonatomic, assign) NSUInteger tickCount;
/// className → 连续判空次数
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *probeCounts;
/// className → 锁定次序
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *lockedClasses;
/// className → 跳过原因计数（系统类等）
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *skippedClasses;
@property (nonatomic, copy)   NSString *lastProbeSummary;
@property (nonatomic, assign) NSUInteger installedHookClasses;

// 私有方法原型：ObjC 对「先调用后定义」的实例方法会假定返回 id，
// 而 _probeCell: / _installHooksForClass:className: 返回 BOOL —— 不声明会按
// 指针 ABI 取返回值，在 arm64 上读到脏高位。必须显式声明。
- (void)_armTimerIfNeeded;
- (void)_tick:(NSTimer *)timer;
- (BOOL)_probeCell:(id)cell;
- (BOOL)_installHooksForClass:(Class)cls className:(NSString *)className;
- (void)_revertAllHooks;
@end

@implementation FLEXingPlaceholderHealer

+ (void)initialize {
    if (self != [FLEXingPlaceholderHealer class]) return;
    gHealerRecords = [NSMutableDictionary dictionary];
    gHealerRecordsLock = [NSLock new];
}

+ (instancetype)sharedHealer {
    static FLEXingPlaceholderHealer *healer;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        healer = [[FLEXingPlaceholderHealer alloc] initPrivate];
    });
    return healer;
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _probeCounts = [NSMutableDictionary dictionary];
        _lockedClasses = [NSMutableDictionary dictionary];
        _skippedClasses = [NSMutableDictionary dictionary];
    }
    return self;
}

#pragma mark 启动 / 停止

- (void)startForBundle:(NSString *)bundleIdentifier {
    @synchronized (self) {
        if (self.started) return;
        self.started = YES;
        self.bundleIdentifier = [bundleIdentifier copy] ?: @"";
    }
    if (!FLEXingIsPlaceholderHealEnabledForBundle(self.bundleIdentifier)) {
        NSLog(@"[FlexPatch] 占位自愈：%@ 未开启（可在设置中启用）", self.bundleIdentifier);
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self _armTimerIfNeeded];
    });
}

- (void)_armTimerIfNeeded {
    if (self.timer) return;
    NSTimer *timer = [NSTimer timerWithTimeInterval:kHealerTickInterval
                                             target:self
                                           selector:@selector(_tick:)
                                           userInfo:nil
                                            repeats:YES];
    // commonModes：列表滚动（tracking mode）期间也要继续扫，否则滚动时空白不会被发现。
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.timer = timer;
    NSLog(@"[FlexPatch] 占位自愈：已启动守护（%@，每 %.1fs 一次）",
          self.bundleIdentifier, kHealerTickInterval);
}

- (void)stop {
    [self.timer invalidate];
    self.timer = nil;
    [self _revertAllHooks];
    @synchronized (self) {
        self.started = NO;
    }
}

#pragma mark 扫描

- (void)_tick:(NSTimer *)timer {
    BOOL enabled = FLEXingIsPlaceholderHealEnabledForBundle(self.bundleIdentifier ?: @"");
    if (!enabled) {
        if (!self.hooksReverted) {
            [self _revertAllHooks];
            self.hooksReverted = YES;
            NSLog(@"[FlexPatch] 占位自愈：开关已关闭，还原全部尺寸钩子");
        }
        return;
    }
    if (self.hooksReverted) {
        // 运行中重新打开：把已锁定的类重新装回去，不必等重启。
        self.hooksReverted = NO;
        for (NSString *className in self.lockedClasses.allKeys) {
            Class cls = NSClassFromString(className);
            if (cls) [self _installHooksForClass:cls className:className];
        }
    }

    self.tickCount++;
    // 前 60 次（约 36 秒）每轮全扫，之后降到每 3 轮一次：冷启动/进新页面能立刻发现，
    // 长时间停留时也不持续占用主线程。
    if (self.tickCount > 60 && self.tickCount % 3 != 0) return;

    UIWindow *window = FLEXingHealerActiveWindow();
    if (!window) return;

    NSMutableArray<UIScrollView *> *containers = [NSMutableArray array];
    NSInteger visited = 0;
    FLEXingHealerCollectContainers(window, containers, 0, &visited);
    if (containers.count == 0) return;

    NSInteger checked = 0;
    NSUInteger emptyCount = 0;
    for (UIScrollView *container in containers) {
        NSArray *visibleCells = nil;
        if ([container isKindOfClass:[UITableView class]]) {
            visibleCells = [(UITableView *)container visibleCells];
        } else if ([container isKindOfClass:[UICollectionView class]]) {
            visibleCells = [(UICollectionView *)container visibleCells];
        }
        if (visibleCells.count == 0) continue;
        for (id cell in visibleCells) {
            if (checked >= kHealerMaxCellsPerTick) break;
            checked++;
            if ([self _probeCell:cell]) emptyCount++;
        }
        if (checked >= kHealerMaxCellsPerTick) break;
    }

    if (emptyCount > 0) {
        self.lastProbeSummary = [NSString stringWithFormat:@"检查 %ld 个 cell，判定空白 %lu 个",
                                 (long)checked, (unsigned long)emptyCount];
    }
}

/// 返回是否判定为空白占位。
- (BOOL)_probeCell:(id)cell {
    if (![cell isKindOfClass:[UIView class]]) return NO;
    NSString *className = NSStringFromClass([(UIView *)cell class]);
    if (className.length == 0) return NO;

    CGFloat height = ((UIView *)cell).bounds.size.height;
    // 已经被收掉（高度接近 0）：保持现状，绝不动确认标记 —— 否则会形成
    // 「坍陷 → 高度变小 → 判不空 → 清标记 → 还原 → 再坍陷」的每帧抖动。
    if (height < 0.5) return NO;
    // 矮行（分隔条 / 说明行）不处理；也不清标记，避免影响已锁定的判定。
    if (height < kHealerMinHeight) return NO;

    BOOL looksEmpty = FLEXingHealerCellLooksEmpty(cell);
    if (!looksEmpty) {
        [self.probeCounts removeObjectForKey:className];
        objc_setAssociatedObject(cell, kFLEXingHealerConfirmedKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return NO;
    }

    NSInteger count = [self.probeCounts[className] integerValue] + 1;
    self.probeCounts[className] = @(count);

    // 实例级确认标记：钩子只在标记新鲜且当前仍判空时坍陷。
    objc_setAssociatedObject(cell, kFLEXingHealerConfirmedKey,
                             @(CFAbsoluteTimeGetCurrent()), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (count < kHealerConfirmTicks) return YES;   // 还没稳定，再观察

    if (self.lockedClasses[className]) return YES; // 已接管，钩子自己处理

    // 系统类不 Hook：改系统 cell 的 self-sizing 会影响整个 App 的所有列表。
    if ([className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"]) {
        NSNumber *skipped = self.skippedClasses[className] ?: @0;
        self.skippedClasses[className] = @(skipped.integerValue + 1);
        self.lastProbeSummary =
            [NSString stringWithFormat:@"%@ 是系统类，跳过自愈（建议用数据层规则）", className];
        return YES;
    }

    if ([self _installHooksForClass:[(UIView *)cell class] className:className]) {
        self.lockedClasses[className] = @(self.lockedClasses.count + 1);
        NSLog(@"[FlexPatch] 占位自愈：连续 %ld 次检测到 %@ 整行空白，已在尺寸层接管",
              (long)count, className);
    }
    return YES;
}

#pragma mark 安装 / 还原钩子

- (BOOL)_installHooksForClass:(Class)cls className:(NSString *)className {
    if (!cls || className.length == 0) return NO;

    NSNumber *key = @((uintptr_t)cls);
    [gHealerRecordsLock lock];
    BOOL already = gHealerRecords[key] != nil;
    [gHealerRecordsLock unlock];
    if (already) return YES;

    // 先取 IMP 再进锁，避免在锁内调用可能重入的运行时函数。
    IMP origPCAttrs = NULL, origSize = NULL, origSizePrio = NULL;
    BOOL addedPCAttrs = NO, addedSize = NO, addedSizePrio = NO;

    BOOL okPCAttrs = FLEXingHealerInstallHook(cls,
        @selector(preferredLayoutAttributesFittingAttributes:),
        (IMP)FLEXingHealerPCAttrs, "@", &addedPCAttrs, &origPCAttrs);

    BOOL okSize = FLEXingHealerInstallHook(cls,
        @selector(systemLayoutSizeFittingSize:),
        (IMP)FLEXingHealerSize, "{CGSize", &addedSize, &origSize);

    BOOL okSizePrio = FLEXingHealerInstallHook(cls,
        @selector(systemLayoutSizeFittingSize:withHorizontalFittingPriority:verticalFittingPriority:),
        (IMP)FLEXingHealerSizePrio, "{CGSize", &addedSizePrio, &origSizePrio);

    if (!okPCAttrs && !okSize && !okSizePrio) return NO;

    FLEXingHealerHookRecord *record = [FLEXingHealerHookRecord new];
    record.cls = cls;
    record.origPCAttrs = okPCAttrs ? origPCAttrs : NULL;
    record.addedPCAttrs = addedPCAttrs;
    record.origSize = okSize ? origSize : NULL;
    record.addedSize = addedSize;
    record.origSizePrio = okSizePrio ? origSizePrio : NULL;
    record.addedSizePrio = addedSizePrio;

    [gHealerRecordsLock lock];
    gHealerRecords[key] = record;
    self.installedHookClasses = gHealerRecords.count;
    [gHealerRecordsLock unlock];
    return YES;
}

- (void)_revertAllHooks {
    // 顺序很关键：先取快照但**不清空映射**，逐个恢复 IMP，最后才清空。
    // 如果先清空再恢复，中间那几毫秒里钩子仍可能被调用，而映射已空 —— 钩子拿不到
    // 原始 IMP，只能绕过原实现直接返回，等于让布局拿到一个凭空捏造的尺寸。
    [gHealerRecordsLock lock];
    NSDictionary<NSNumber *, FLEXingHealerHookRecord *> *snapshot = [gHealerRecords copy];
    [gHealerRecordsLock unlock];
    if (snapshot.count == 0) return;

    for (FLEXingHealerHookRecord *record in snapshot.allValues) {
        Class cls = record.cls;
        if (!cls) continue;

        if (record.origPCAttrs) {
            SEL sel = @selector(preferredLayoutAttributesFittingAttributes:);
            if (record.addedPCAttrs) {
                Class superclass = class_getSuperclass(cls);
                Method inherited = superclass ? class_getInstanceMethod(superclass, sel) : NULL;
                if (inherited) {
                    class_replaceMethod(cls, sel, method_getImplementation(inherited),
                                        method_getTypeEncoding(inherited));
                }
            } else {
                Method own = FLEXingHealerOwnMethod(cls, sel);
                if (own) method_setImplementation(own, record.origPCAttrs);
            }
        }

        SEL sizeSel = @selector(systemLayoutSizeFittingSize:);
        if (record.origSize) {
            if (record.addedSize) {
                Class superclass = class_getSuperclass(cls);
                Method inherited = superclass ? class_getInstanceMethod(superclass, sizeSel) : NULL;
                if (inherited) {
                    class_replaceMethod(cls, sizeSel, method_getImplementation(inherited),
                                        method_getTypeEncoding(inherited));
                }
            } else {
                Method own = FLEXingHealerOwnMethod(cls, sizeSel);
                if (own) method_setImplementation(own, record.origSize);
            }
        }

        SEL prioSel = @selector(systemLayoutSizeFittingSize:withHorizontalFittingPriority:verticalFittingPriority:);
        if (record.origSizePrio) {
            if (record.addedSizePrio) {
                Class superclass = class_getSuperclass(cls);
                Method inherited = superclass ? class_getInstanceMethod(superclass, prioSel) : NULL;
                if (inherited) {
                    class_replaceMethod(cls, prioSel, method_getImplementation(inherited),
                                        method_getTypeEncoding(inherited));
                }
            } else {
                Method own = FLEXingHealerOwnMethod(cls, prioSel);
                if (own) method_setImplementation(own, record.origSizePrio);
            }
        }
    }

    // 全部恢复完成，才允许钩子查不到记录（此时方法已不是我们的钩子）。
    [gHealerRecordsLock lock];
    [gHealerRecords removeAllObjects];
    self.installedHookClasses = 0;
    [gHealerRecordsLock unlock];
}

#pragma mark 诊断

- (NSDictionary<NSString *, id> *)diagnostics {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"enabled"] = @(FLEXingIsPlaceholderHealEnabledForBundle(self.bundleIdentifier ?: @""));
    info[@"bundle"] = self.bundleIdentifier ?: @"";
    info[@"ticks"] = @(self.tickCount);
    info[@"lockedClasses"] = [self.lockedClasses copy];
    info[@"skippedClasses"] = [self.skippedClasses copy];
    info[@"hookClassCount"] = @(self.installedHookClasses);
    if (self.lastProbeSummary) info[@"lastProbe"] = self.lastProbeSummary;
    return info;
}

@end
