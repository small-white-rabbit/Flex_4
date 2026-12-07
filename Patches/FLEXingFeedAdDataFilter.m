//
//  FLEXingFeedAdDataFilter.m
//  FlexPatch
//

#import "FLEXingFeedAdDataFilter.h"
#import <objc/runtime.h>
#import <UIKit/UIKit.h>
#import <string.h>
#import "FLEXingAdMemory.h"

/// 一条被接管的方法记录。class_addMethod 装上去的 IMP 无法撤除，所以 stop 时
/// 只把「原本就存在」的方法实现换回去；记录表保留，钩子函数仍能找回原实现。
@interface FLEXingDFHook : NSObject
@property (nonatomic, assign) Class cls;
@property (nonatomic, copy) NSString *selector;
@property (nonatomic, assign) Method method;
@property (nonatomic, assign) IMP originalIMP;
@property (nonatomic, assign) BOOL addedMethod;
@property (nonatomic, assign) NSUInteger hitCount;
@property (nonatomic, assign) NSUInteger droppedCount;
@property (nonatomic, strong) NSMutableArray<NSString *> *droppedClassNames;
@end

@implementation FLEXingDFHook
- (instancetype)init {
    self = [super init];
    if (self) _droppedClassNames = [NSMutableArray array];
    return self;
}
@end

static NSMutableArray<FLEXingDFHook *> *gDFHooks;
static NSMutableSet<NSString *> *gDFHookKeys;
static NSMutableSet<NSString *> *gDFLoggedDrops;
static NSMutableDictionary<NSString *, NSNumber *> *gDFClassVerdicts;
static BOOL gDFInstalled;
static BOOL gDFEnabled;
static NSString *gDFBundleID;
static dispatch_queue_t gDFQueue;
static dispatch_once_t gDFOnce;

static NSLock *FLEXingDFLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSMutableArray<FLEXingDFHook *> *FLEXingDFHooks(void) {
    static NSMutableArray *hooks;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ hooks = [NSMutableArray array]; });
    return hooks;
}

static NSMutableSet<NSString *> *FLEXingDFHookKeys(void) {
    static NSMutableSet *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ keys = [NSMutableSet set]; });
    return keys;
}

static NSMutableSet<NSString *> *FLEXingDFLoggedDrops(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

static NSMutableSet<NSString *> *FLEXingDFNotedExports(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

static NSMutableSet<NSString *> *FLEXingDFConfirmedClasses(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

static NSMutableDictionary<NSString *, NSNumber *> *FLEXingDFClassVerdicts(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

#pragma mark - 广告判定

// 广告 SDK 的名字特征。只收「只会出现在广告链路」的词，不做 recommend / banner /
// sponsor 这类宽松词——数据层是删对象，判宽了会把正常推荐条目整屏删光
// （FLEXingAdTokens 里有 recommend，"HCRecommendListThreadView" 就会命中，
//  那在视图层顶多是选错锚点，在这里是灾难）。
static const char * const kFLEXingDFStrongHints[] = {
    "hcad", "gdt", "buad", "csj", "pangle", "noahad", "sigmob", "mintegral",
    "applovin", "unityads", "vungle", "ironsource", "baidumob", "inmobi",
    "mopub", "chartboost", "tapjoy", "adcolony", "fyber", "ksad", "kwaiads",
    NULL
};

/// 类名里是否有「AD」这个整词（驼峰边界上的 AD / Ad）。
/// 判定边界而不是裸子串：Adapter / Address / Load 这类词不能命中。
static BOOL FLEXingDFHasAdWord(const char *name) {
    if (!name) return NO;
    size_t n = strlen(name);
    for (size_t i = 0; i + 1 < n; i++) {
        if (name[i] != 'A' || (name[i + 1] != 'D' && name[i + 1] != 'd')) continue;
        char prev = i > 0 ? name[i - 1] : '\0';
        char next = (i + 2 < n) ? name[i + 2] : '\0';
        BOOL beforeOK = (prev == '\0' || prev == '.' || prev == '_' ||
                         (prev >= 'a' && prev <= 'z') || (prev >= '0' && prev <= '9'));
        BOOL afterOK = (next == '\0' || next == '.' || next == '_' ||
                        (next >= 'A' && next <= 'Z') || (next >= '0' && next <= '9'));
        if (beforeOK && afterOK) return YES;
    }
    return NO;
}

/// 名字里是否含广告 SDK 特征（大小写不敏感）。
static BOOL FLEXingDFHasSDKHint(const char *name) {
    if (!name) return NO;
    char lower[256];
    size_t n = strlen(name);
    if (n >= sizeof(lower)) n = sizeof(lower) - 1;
    for (size_t i = 0; i < n; i++) {
        char c = name[i];
        lower[i] = (c >= 'A' && c <= 'Z') ? (char)(c - 'A' + 'a') : c;
    }
    lower[n] = '\0';
    for (int i = 0; kFLEXingDFStrongHints[i] != NULL; i++) {
        if (strstr(lower, kFLEXingDFStrongHints[i]) != NULL) return YES;
    }
    return NO;
}

static BOOL FLEXingDFClassNameLooksLikeAd(NSString *name);

/// 广告「类族根」：沿父类链向上找到最高的「仍带广告语义」的类。
/// 只记叶子没用——同一广告位的样式子类（大图 / 竖图 / 视频）是兄弟关系，
/// 记下族根后它们靠父链命中，等于一次覆盖整族。
static NSString *FLEXingDFFamilyRoot(Class cls) {
    NSString *root = nil;
    Class cursor = cls;
    NSInteger guard = 0;
    while (cursor && guard++ < 12) {
        NSString *name = NSStringFromClass(cursor);
        if (name.length == 0) break;
        if (!FLEXingDFClassNameLooksLikeAd(name)) break;
        root = name;
        cursor = class_getSuperclass(cursor);
    }
    return root;
}

static BOOL FLEXingDFClassNameLooksLikeAd(NSString *name) {
    if (name.length == 0) return NO;
    NSString *lower = name.lowercaseString;
    if ([lower hasPrefix:@"flexing"] || [lower hasPrefix:@"flexpatch"] ||
        [lower hasPrefix:@"fhs"]) {
        return NO;
    }
    const char *raw = name.UTF8String;
    return FLEXingDFHasAdWord(raw) || FLEXingDFHasSDKHint(raw);
}

/// 类名像广告：自身不命中就沿父类链向上查 3 层（广告语义常只在基类上）。
static BOOL FLEXingDFClassLooksLikeAd(Class cls) {
    if (!cls) return NO;

    // 类名 → 是否广告 的缓存：列表每次刷新都要判一遍整数组，重复做字符串
    // 切分没有意义（类数有限，一个 App 里也就几百种）。
    NSString *className = NSStringFromClass(cls);
    [FLEXingDFLock() lock];
    NSNumber *cached = FLEXingDFClassVerdicts()[className];
    [FLEXingDFLock() unlock];
    if (cached) return cached.boolValue;

    BOOL verdict = NO;
    NSInteger guard = 0;
    Class cursor = cls;
    while (cursor && guard++ < 4) {
        if (cursor == [NSObject class]) break;
        if (FLEXingDFClassNameLooksLikeAd(NSStringFromClass(cursor))) {
            verdict = YES;
            break;
        }
        cursor = class_getSuperclass(cursor);
    }
    if (className.length > 0) {
        [FLEXingDFLock() lock];
        FLEXingDFClassVerdicts()[className] = @(verdict);
        [FLEXingDFLock() unlock];
    }
    return verdict;
}


/// 把「已经确认是广告」的类连同族根写进本 App 的记忆。
/// 只在第一次见到时落盘：列表每次刷新都会经过这里，重复写盘没有意义。
static void FLEXingDFRemember(Class cls, NSString *className, NSString *source) {
    if (gDFBundleID.length == 0 || className.length == 0) return;
    [FLEXingDFLock() lock];
    BOOL seen = [FLEXingDFConfirmedClasses() containsObject:className];
    if (!seen) [FLEXingDFConfirmedClasses() addObject:className];
    [FLEXingDFLock() unlock];
    if (seen) return;

    FLEXingAdMemoryConfirmClass(gDFBundleID, className, source);
    NSString *root = FLEXingDFFamilyRoot(cls);
    if (root.length > 0 && ![root isEqualToString:className]) {
        FLEXingAdMemoryConfirmClass(gDFBundleID, root, source);
    }
}

/// 这个数组元素是不是「广告条目」。
/// 只认自定义模型对象：字符串 / 数字 / 集合 / 字典这类容器不会带广告语义，
/// 但它们的类名也不该参与判定（避免把 @"AD" 这类值当成广告）。
static BOOL FLEXingDFItemLooksLikeAd(id item) {
    if (!item || item == [NSNull null]) return NO;
    if (![item isKindOfClass:[NSObject class]]) return NO;
    if ([item isKindOfClass:[NSString class]] ||
        [item isKindOfClass:[NSNumber class]] ||
        [item isKindOfClass:[NSArray class]] ||
        [item isKindOfClass:[NSDictionary class]] ||
        [item isKindOfClass:[NSSet class]] ||
        [item isKindOfClass:[NSData class]]) {
        return NO;
    }
    @try {
        Class cls = [item class];
        NSString *className = NSStringFromClass(cls);
        if (className.length == 0) return NO;

        // 1) 白名单优先：用户点过「这不是广告」的类，任何证据都不再删它。
        if (FLEXingAdMemoryIsRejectedClass(gDFBundleID, className)) return NO;

        // 2) 类名硬证据（驼峰 AD 整词 / SDK 前缀）。
        if (FLEXingDFClassLooksLikeAd(cls)) {
            FLEXingDFRemember(cls, className, @"name");
            return YES;
        }

        // 3) 记忆兜底：以前确认过的类族。靠父链命中，所以「换了样式子类」
        //    或「名字不带 ad token 的自营链路」也能覆盖，不必每次等人分析。
        if (FLEXingAdMemoryIsKnownAdClass(gDFBundleID, className)) {
            FLEXingDFRemember(cls, className, @"memory");
            return YES;
        }
        return NO;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

/// 记下「这个出口真的吐过广告」：诊断用，也方便以后只盯这几种出口。
/// 每个选择器只在第一次剔除时记一次 —— 落盘要点磁盘，不能每条广告都来一次。
static void FLEXingDFNoteExportOnce(FLEXingDFHook *hook) {
    NSString *selector = hook.selector;
    if (selector.length == 0 || gDFBundleID.length == 0) return;
    [FLEXingDFLock() lock];
    BOOL seen = [FLEXingDFNotedExports() containsObject:selector];
    if (!seen) [FLEXingDFNotedExports() addObject:selector];
    [FLEXingDFLock() unlock];
    if (!seen) FLEXingAdMemoryNoteExportSelector(gDFBundleID, selector);
}

static void FLEXingDFRecordDrop(FLEXingDFHook *hook, NSString *className) {
    if (className.length == 0) return;
    FLEXingDFNoteExportOnce(hook);
    [FLEXingDFLock() lock];
    hook.droppedCount += 1;
    BOOL first = NO;
    if (![gDFLoggedDrops containsObject:className]) {
        [gDFLoggedDrops addObject:className];
        first = YES;
        if (hook.droppedClassNames.count < 8) [hook.droppedClassNames addObject:className];
    }
    NSUInteger totalDropped = 0;
    for (FLEXingDFHook *h in FLEXingDFHooks()) totalDropped += h.droppedCount;
    [FLEXingDFLock() unlock];

    if (first) {
        NSLog(@"[FlexPatch] 信息流广告数据层过滤：已剔除广告条目 %@（-%@，累计 %lu 条）",
              className, hook.selector, (unsigned long)totalDropped);
    }
}

/// 过滤数组里的广告条目。非数组、空数组、没有广告时原样返回（保持对象身份）。
static id FLEXingDFFilterItems(id items, FLEXingDFHook *hook) {
    if (![items isKindOfClass:[NSArray class]]) return items;
    NSArray *array = (NSArray *)items;
    if (array.count == 0) return items;

    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:array.count];
    BOOL dropped = NO;
    for (id item in array) {
        if (!FLEXingDFItemLooksLikeAd(item)) {
            [kept addObject:item];
            continue;
        }
        dropped = YES;
        FLEXingDFRecordDrop(hook, NSStringFromClass([item class]));
    }
    // 没有广告时返回原数组，保持对象身份，避免影响依赖指针比较的逻辑。
    return dropped ? kept : items;
}

#pragma mark - 需要接管的方法

/// 数据层「喂列表的数组」出入口。逐个精确列出，避免前缀匹配误伤
/// （例如 -viewModels 这类 getter 不能动：IGListKit 内部 diff 与它同源，
///  单方面过滤会让 section 内部计数与 diff 结果不一致而触发断言）。
static BOOL FLEXingDFSelectorWanted(NSString *selector) {
    static NSSet<NSString *> *exact;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exact = [NSSet setWithArray:@[
            // IGListKit：item 级（一个 section 内多行），广告条目在这里被剔掉最干净
            @"sectionController:viewModelsForObject:",
            @"sectionController:viewModelsForObject:animated:",
            @"viewModelsForObject:",
            // IGListKit：section 级
            @"objectsForListAdapter:",
            // 虎扑 HPADBaseRowViewModelAdapter：各页型的列表数据
            @"generateMainListViewData:",
            @"generateBoardListViewData:",
            @"generateFollowListViewData:",
            @"generateMatchListViewData:",
            @"generateNewsListViewData:",
            @"generateReplyListViewData:",
            @"generateScoreReplyListViewData:",
            @"generateSquareListViewData:",
            @"generateBaseFeedListViewData:viewModel:",
        ]];
    });
    return [exact containsObject:selector];
}

/// 方法签名是否「返回数组、参数全是对象」。不满足就跳过，绝不硬改。
static BOOL FLEXingDFMethodIsSupported(Method method, NSUInteger *userArgCount) {
    if (!method) return NO;
    char *returnType = method_copyReturnType(method);
    char rt = returnType ? returnType[0] : '\0';
    free(returnType);
    // 返回类型必须是对象（NSArray 也是对象）；void / BOOL 一律不动。
    if (rt != '@') return NO;

    NSUInteger total = method_getNumberOfArguments(method);
    if (total < 2) return NO;
    NSUInteger argc = total - 2;
    if (argc > 3) return NO;
    for (NSUInteger i = 0; i < argc; i++) {
        char *argType = method_copyArgumentType(method, (unsigned int)(i + 2));
        char at = argType ? argType[0] : '\0';
        free(argType);
        if (at != '@') return NO;   // 有非对象参数（整型 / 结构体）就不碰
    }
    if (userArgCount) *userArgCount = argc;
    return YES;
}

#pragma mark - 安装

static IMP FLEXingDFMakeIMP(FLEXingDFHook *hook, NSUInteger argc) {
    SEL sel = NSSelectorFromString(hook.selector);
    if (argc == 0) {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self_) {
            IMP orig = hook.originalIMP;
            if (!orig) return nil;
            if (!gDFEnabled) return ((id (*)(id, SEL))orig)(self_, sel);
            hook.hitCount += 1;
            return FLEXingDFFilterItems(((id (*)(id, SEL))orig)(self_, sel), hook);
        });
    }
    if (argc == 1) {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self_, __unsafe_unretained id p1) {
            IMP orig = hook.originalIMP;
            if (!orig) return nil;
            if (!gDFEnabled) return ((id (*)(id, SEL, id))orig)(self_, sel, p1);
            hook.hitCount += 1;
            return FLEXingDFFilterItems(((id (*)(id, SEL, id))orig)(self_, sel, p1), hook);
        });
    }
    if (argc == 2) {
        return imp_implementationWithBlock(^id(__unsafe_unretained id self_,
                                              __unsafe_unretained id p1,
                                              __unsafe_unretained id p2) {
            IMP orig = hook.originalIMP;
            if (!orig) return nil;
            if (!gDFEnabled) return ((id (*)(id, SEL, id, id))orig)(self_, sel, p1, p2);
            hook.hitCount += 1;
            return FLEXingDFFilterItems(((id (*)(id, SEL, id, id))orig)(self_, sel, p1, p2), hook);
        });
    }
    return imp_implementationWithBlock(^id(__unsafe_unretained id self_,
                                          __unsafe_unretained id p1,
                                          __unsafe_unretained id p2,
                                          __unsafe_unretained id p3) {
        IMP orig = hook.originalIMP;
        if (!orig) return nil;
        if (!gDFEnabled) return ((id (*)(id, SEL, id, id, id))orig)(self_, sel, p1, p2, p3);
        hook.hitCount += 1;
        return FLEXingDFFilterItems(((id (*)(id, SEL, id, id, id))orig)(self_, sel, p1, p2, p3), hook);
    });
}

static BOOL FLEXingDFShouldSkipClass(Class cls) {
    if (!cls) return YES;
    const char *rawName = class_getName(cls);
    if (!rawName) return YES;
    // 自己的类、系统 UI 私有类不碰：它们不会实现上面那些业务方法，
    // 万一同名也只是噪声。
    if (strncmp(rawName, "FLEXing", 7) == 0 ||
        strncmp(rawName, "FlexPatch", 9) == 0 ||
        strncmp(rawName, "_", 1) == 0) {
        return YES;
    }
    return NO;
}

static NSUInteger FLEXingDFInstallHooksForClass(Class cls) {
    if (FLEXingDFShouldSkipClass(cls)) return 0;
    NSUInteger installed = 0;

    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (!methods) return 0;
    for (unsigned int i = 0; i < count; i++) {
        Method method = methods[i];
        NSString *selector = NSStringFromSelector(method_getName(method));
        if (selector.length == 0 || !FLEXingDFSelectorWanted(selector)) continue;

        NSUInteger argc = 0;
        if (!FLEXingDFMethodIsSupported(method, &argc)) continue;

        // 关键：只对「实现在这个类自身」的方法动手。方法继承自父类时我们已经在
        // 父类那一轮处理过了，再改一次会把父类的实现改成指向子类记录的钩子，
        // 子类实例走父类钩子却按 [self class] 找不到对应记录 → 原实现丢失。
        if (class_getInstanceMethod(cls, method_getName(method)) != method) continue;

        NSString *key = [NSString stringWithFormat:@"%s.%@", class_getName(cls), selector];
        [FLEXingDFLock() lock];
        BOOL known = [FLEXingDFHookKeys() containsObject:key];
        [FLEXingDFLock() unlock];
        if (known) continue;

        FLEXingDFHook *hook = [FLEXingDFHook new];
        hook.cls = cls;
        hook.selector = selector;
        hook.method = method;
        hook.originalIMP = method_getImplementation(method);

        IMP newIMP = FLEXingDFMakeIMP(hook, argc);
        if (!newIMP) continue;
        method_setImplementation(method, newIMP);

        [FLEXingDFLock() lock];
        [FLEXingDFHookKeys() addObject:key];
        [FLEXingDFHooks() addObject:hook];
        [FLEXingDFLock() unlock];

        NSLog(@"[FlexPatch] 信息流广告数据层过滤：接管 -[%s %@]（返回数组时剔除广告条目）",
              class_getName(cls), selector);
        installed++;
    }
    free(methods);
    return installed;
}

static NSUInteger FLEXingDFScanAllClasses(void) {
    if (!gDFEnabled) return 0;
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return 0;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (!classes) return 0;
    count = objc_getClassList(classes, count);

    NSUInteger installed = 0;
    for (int i = 0; i < count; i++) {
        @autoreleasepool {
            installed += FLEXingDFInstallHooksForClass(classes[i]);
        }
    }
    free(classes);
    return installed;
}

static void FLEXingDFScheduleScans(void) {
    dispatch_async(gDFQueue, ^{
        FLEXingDFScanAllClasses();
    });
    // 有些 dataSource / adapter 类在首屏数据回来后才加载，补扫几次（零常驻开销）。
    for (NSNumber *delay in @[@1.0, @3.0, @7.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       gDFQueue, ^{
            FLEXingDFScanAllClasses();
        });
    }
}

#pragma mark - 公开接口

@implementation FLEXingFeedAdDataFilter

+ (instancetype)sharedFilter {
    static FLEXingFeedAdDataFilter *filter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ filter = [FLEXingFeedAdDataFilter new]; });
    return filter;
}

- (void)startForBundle:(NSString *)bundleIdentifier {
    dispatch_once(&gDFOnce, ^{
        gDFQueue = dispatch_queue_create("com.flexpatch.feedad.datafilter",
                                         DISPATCH_QUEUE_SERIAL);
    });
    gDFEnabled = YES;
    @synchronized (self) {
        if (gDFInstalled) {
            // 已经装过（运行中重新打开开关）：补一次扫描即可。
            FLEXingDFScheduleScans();
            return;
        }
        gDFInstalled = YES;
    }
    gDFBundleID = [bundleIdentifier copy];
    NSLog(@"[FlexPatch] 信息流广告数据层过滤：%@ 启动，开始接管列表数据出口", bundleIdentifier);
    if (gDFBundleID.length > 0) {
        // 预热：把记忆集合读进内存，避免第一帧列表在主线程做磁盘 IO。
        dispatch_async(gDFQueue, ^{
            (void)FLEXingAdMemoryConfirmedClasses(gDFBundleID);
        });
    }
    FLEXingDFScheduleScans();
}

- (void)stop {
    gDFEnabled = NO;
    NSArray<FLEXingDFHook *> *snapshot = nil;
    @synchronized (self) {
        if (!gDFInstalled) return;
        gDFInstalled = NO;
        snapshot = [FLEXingDFHooks() copy];
    }
    for (FLEXingDFHook *hook in snapshot) {
        if (hook.addedMethod || !hook.method || !hook.originalIMP) continue;
        method_setImplementation(hook.method, hook.originalIMP);
    }
    NSLog(@"[FlexPatch] 信息流广告数据层过滤：已停止（恢复 %lu 个方法）",
          (unsigned long)snapshot.count);
}

- (NSDictionary *)diagnostics {
    NSMutableArray *rows = [NSMutableArray array];
    NSUInteger dropped = 0;
    for (FLEXingDFHook *hook in FLEXingDFHooks()) {
        dropped += hook.droppedCount;
        [rows addObject:@{
            @"class": hook.cls ? [NSString stringWithUTF8String:class_getName(hook.cls)] : @"",
            @"selector": hook.selector ?: @"",
            @"hits": @(hook.hitCount),
            @"dropped": @(hook.droppedCount),
            @"droppedClasses": [hook.droppedClassNames copy] ?: @[],
        }];
    }
    return @{
        @"installed": @(gDFInstalled),
        @"enabled": @(gDFEnabled),
        @"hookCount": @(rows.count),
        @"droppedTotal": @(dropped),
        @"hooks": rows,
    };
}

@end
