//
//  FLEXingFeedAdDataFilter.m
//  FlexPatch
//

#import "FLEXingFeedAdDataFilter.h"
#import "FLEXingDataFlowAnalyzer.h"
#import "Shared/FLEXingExternalAdLexicon.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <UIKit/UIKit.h>
#import <stdint.h>
#import <string.h>
#import "FLEXingAdMemory.h"
#import "FLEXingHookRegistry.h"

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
static BOOL gDFInstalled;
static BOOL gDFEnabled;
static NSString *gDFBundleID;
static dispatch_queue_t gDFQueue;
static dispatch_once_t gDFOnce;

// 「答案表」命中 / 未命中计数：诊断里能看出是不是真的越用越顺手。
static volatile int32_t gDFAnswerHits = 0;
static volatile int32_t gDFAnswerMisses = 0;
// NSCache 自带上限与线程安全，命中路径不用加锁；类名种类有限，1024 足够。
static const NSUInteger kDFAnswerTableLimit = 1024;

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

/// 第 2 层答案（整链结论）：className -> @[ @(结论), @(当时的记忆版本号) ]。
/// 2、9、1、0、3 比大小，比熟了就不用逐个比 —— 只要数字没变，直接取上次那个答案。
/// 这里「数字」= 类名 + 记忆快照（白名单 / 已确认类族），两者都不变时结论必然相同，
/// 与实例内容、时序、滚动位置无关。
/// 记忆一变（用户标记「这不是广告」、撤销、插件新学到族根）版本号自增，
/// 所有旧答案立刻作废重算 —— 否则新学到的族对「已经判过一次 NO 的类」永远不生效。
/// 重算只重走「白名单 / 记忆查表」，第 1 层的类名硬证据直接套用，不重复分词。
/// 这层结论依赖本 App 的记忆，所以要按 bundle 隔离；第 1 层不用。
static NSCache<NSString *, NSArray *> *FLEXingDFAnswers(void) {
    static NSCache<NSString *, NSArray *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = kDFAnswerTableLimit;
    });
    return cache;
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
    // 2026-12-09（通用广告语义补充）：Advert / Advertise / Advertisement
    // 无常用英文误伤词；补上后 827 个已验证广告类覆盖 453 → 616，740 个非广告类 0 误判。
    "advert",
    NULL
};

/// 类名里是否有「AD」这个整词（驼峰边界上的 AD / Ad）。
/// 判定边界而不是裸子串：Adapter / Address / Load 这类词不能命中。
/// 2026-12-09：前一个字符是大写、且本词写作「Ad」（d 小写）时也是新词起点
/// （TTAdManager / BBAdCardModel / CLLAdSdkBase）；旧版要求前字符小写导致整族漏判。
/// 另认复数整词「Ads」（IGStoryAdsManager / XYFeedAdsCellViewModel）。
static BOOL FLEXingDFHasAdWord(const char *name) {
    if (!name) return NO;
    size_t n = strlen(name);
    for (size_t i = 0; i + 1 < n; i++) {
        if (name[i] != 'A' || (name[i + 1] != 'D' && name[i + 1] != 'd')) continue;
        char prev = i > 0 ? name[i - 1] : '\0';
        char next = (i + 2 < n) ? name[i + 2] : '\0';
        BOOL beforeOK = (prev == '\0' || prev == '.' || prev == '_' ||
                         (prev >= 'a' && prev <= 'z') || (prev >= '0' && prev <= '9') ||
                         ((prev >= 'A' && prev <= 'Z') && name[i + 1] == 'd'));
        BOOL afterOK = (next == '\0' || next == '.' || next == '_' ||
                        (next >= 'A' && next <= 'Z') || (next >= '0' && next <= '9'));
        if (beforeOK && afterOK) return YES;
        // 复数整词 Ads：后面必须是边界 / 大写 / 数字（Adsorb 之类小写续写不算）。
        if (name[i + 1] == 'd' && next == 's') {
            char after = (i + 3 < n) ? name[i + 3] : '\0';
            BOOL pluralBefore = (prev == '\0' || prev == '.' || prev == '_' ||
                                 (prev >= 'a' && prev <= 'z') || (prev >= 'A' && prev <= 'Z') ||
                                 (prev >= '0' && prev <= '9'));
            BOOL pluralAfter = (after == '\0' || after == '.' || after == '_' ||
                                (after >= 'A' && after <= 'Z') || (after >= '0' && after <= '9'));
            if (pluralBefore && pluralAfter) return YES;
        }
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

/// 旧版「AD 整词」判据（影子采样对照用）：只认前一个小写/数字/边界，不认大写+Ad，
/// 也不认复数 Ads。只用于统计「新判据 YES、旧判据 NO」的实际在场类，不参与放行。
static BOOL FLEXingDFHasAdWordLegacy(const char *name) {
    if (!name) return NO;
    size_t n = strlen(name);
    for (size_t i = 0; i + 1 < n; i++) {
        if (name[i] != 'A' || name[i + 1] != 'D') continue;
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

static BOOL FLEXingDFHasSDKHintLegacy(const char *name) {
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
        if (strcmp(kFLEXingDFStrongHints[i], "advert") == 0) continue;   // 旧表没有 advert
        if (strstr(lower, kFLEXingDFStrongHints[i]) != NULL) return YES;
    }
    return NO;
}

// 影子采样：新判据 YES、旧判据 NO 的类名计数（按类名去重，上限 64）。只写诊断，不改行为。
static volatile int32_t gDFShadowNewOnly = 0;
static NSMutableDictionary<NSString *, NSNumber *> *gDFShadowClasses;
static NSLock *gDFShadowLock;
static void FLEXingDFRecordShadowSampleIfNewOnly(NSString *name) {
    if (name.length == 0) return;
    const char *raw = name.UTF8String;
    BOOL legacy = FLEXingDFHasAdWordLegacy(raw) || FLEXingDFHasSDKHintLegacy(raw);
    if (legacy) return;   // 旧判据也 YES：不算新增判据样本
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gDFShadowClasses = [NSMutableDictionary dictionary];
        gDFShadowLock = [NSLock new];
    });
    [gDFShadowLock lock];
    NSNumber *old = gDFShadowClasses[name];
    if (old || gDFShadowClasses.count < 64) {
        gDFShadowClasses[name] = @(old.integerValue + 1);
        __sync_fetch_and_add(&gDFShadowNewOnly, 1);
    }
    [gDFShadowLock unlock];
}

static BOOL FLEXingDFClassNameLooksLikeAd(NSString *name);
static NSDictionary<NSString *, id> *FLEXingDFShadowSamplesDiagnostics(void);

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
    BOOL verdict = FLEXingDFHasAdWord(raw) || FLEXingDFHasSDKHint(raw);
    if (verdict) FLEXingDFRecordShadowSampleIfNewOnly(name);
    return verdict;
}

/// 第 1 层答案：**纯类名硬证据**，输入只有「类名 + 父类链」。词表是编译期
/// 写死的、继承链在进程内不变，所以这部分答案**永不失效**，也不跟随 App
/// （"HCADxxx" 在哪个 App 都像广告）。它不参与白名单 / 记忆判断，因此就算
/// 用户改了白名单、插件学到了新族，也不必把分词重做一遍 —— 只有第 2 层
/// 的「整链结论」需要随记忆版本号失效。
static NSCache<NSString *, NSNumber *> *FLEXingDFNameAnswers(void) {
    static NSCache<NSString *, NSNumber *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = kDFAnswerTableLimit;
    });
    return cache;
}
static volatile int32_t gDFNameAnswerHits = 0;
static volatile int32_t gDFNameAnswerMisses = 0;

static BOOL FLEXingDFClassLooksLikeAd(Class cls) {
    if (!cls) return NO;
    NSString *className = NSStringFromClass(cls);
    if (className.length == 0) return NO;

    NSCache<NSString *, NSNumber *> *cache = FLEXingDFNameAnswers();
    NSNumber *cached = [cache objectForKey:className];
    if (cached) {
        __sync_fetch_and_add(&gDFNameAnswerHits, 1);
        return cached.boolValue;
    }
    __sync_fetch_and_add(&gDFNameAnswerMisses, 1);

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
    [cache setObject:@(verdict) forKey:className];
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

        // ── 先套答案：输入（类名 + 记忆快照）没变就直接取上次的结论 ──────────
        // 列表每次刷新都要把整数组判一遍，原来每个元素都要走「白名单查表 →
        // 类名分词 → 父链 4 层 → 记忆族判定」四步；现在稳态下只剩一次字典查询。
        uint64_t generation = FLEXingAdMemoryGeneration();
        NSArray *answer = [FLEXingDFAnswers() objectForKey:className];
        if (answer.count == 2 &&
            [answer[1] unsignedLongLongValue] == generation) {
            __sync_fetch_and_add(&gDFAnswerHits, 1);
            return [answer[0] boolValue];
        }
        __sync_fetch_and_add(&gDFAnswerMisses, 1);

        // ── 没有答案 / 答案已失效，才重走白名单 + 记忆两步 ──────────────────
        // 类名硬证据走第 1 层答案，不重复分词；这里只处理「会变的那部分输入」。
        // 证据口径不变：白名单最优先；只有「类名硬证据」和「用户手动标记过的
        // 记忆」算数，规则安装、命中次数都不写记忆（否则批量测试规则会固化误判）。
        BOOL verdict = NO;
        if (!FLEXingAdMemoryIsRejectedClass(gDFBundleID, className)) {
            if (FLEXingDFClassLooksLikeAd(cls)) {
                FLEXingDFRemember(cls, className, @"name");
                verdict = YES;
            } else if (FLEXingAdMemoryIsKnownAdClass(gDFBundleID, className)) {
                FLEXingDFRemember(cls, className, @"memory");
                verdict = YES;
            }
        }

        // 答案写入时用「进入时的版本号」。FLEXingDFRemember 首次落盘会让版本号
        // 自增，所以这条答案下一轮自动重算一次，把刚学到的族根吃进来之后就稳定了。
        // 这正是旧版缺的那一步：以前内层类名缓存永不过期，新族对判过 NO 的类
        // 要等冷启动才生效（越用越固化，而不是越用越顺手）。
        [FLEXingDFAnswers() setObject:@[@(verdict), @(generation)]
                                forKey:className];
        return verdict;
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
#pragma mark - 广告标记 getter（通用广告标记 getter）

// 信息流里相当一部分广告条目「类名不像广告」，只能靠字段区分：
//   Instagram IGFeedItem.isSponsored / Twitter TFNTwitterStatus.isPromoted / IT之家 isAdvertise …
// 这一步只在「类名硬证据 + 记忆」都判 NO 之后才跑，命中**绝不写记忆**
// （IGFeedItem 是通用条目类，写进记忆等于以后整列表都删）。
static const char * const kFLEXingDFMarkerSelectors[] = {
    "isSponsored", "isPromoted", "isAd", "isAdvertisement", "isAdvertise",
    "isAdvert", "isAdv", "isAdvertising", NULL
};
static volatile int32_t gDFMarkerDrops = 0;
static volatile int32_t gDFMarkerPoisonSkips = 0;

/// 条目「具体类」上找 0 参、返回 BOOL/char 的广告标记方法，按类名缓存（@"" = 没有）。
/// 只在拿到活实例时调用（类已初始化），只用 class_copyMethodList，不走消息转发。
static NSCache<NSString *, NSString *> *FLEXingDFMarkerCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = kDFAnswerTableLimit; });
    return cache;
}

static SEL FLEXingDFMarkerSelectorForClass(Class cls, NSString *className) {
    if (!cls || className.length == 0) return NULL;
    NSString *cached = [FLEXingDFMarkerCache() objectForKey:className];
    if (cached) return cached.length > 0 ? NSSelectorFromString(cached) : NULL;
    NSString *found = @"";
    Class cursor = cls;
    NSInteger guard = 0;
    while (cursor && cursor != [NSObject class] && guard++ < 4 && found.length == 0) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cursor, &count);
        for (unsigned int i = 0; i < count && found.length == 0; i++) {
            const char *name = sel_getName(method_getName(methods[i]));
            if (!name) continue;
            for (int k = 0; kFLEXingDFMarkerSelectors[k] != NULL; k++) {
                if (strcmp(name, kFLEXingDFMarkerSelectors[k]) != 0) continue;
                if (method_getNumberOfArguments(methods[i]) != 2) break;
                char rt[8] = {0};
                method_getReturnType(methods[i], rt, sizeof(rt));
                if (rt[0] == 'B' || rt[0] == 'c') found = [NSString stringWithUTF8String:name];
                break;
            }
        }
        free(methods);
        cursor = class_getSuperclass(cursor);
    }
    [FLEXingDFMarkerCache() setObject:found forKey:className];
    return found.length > 0 ? NSSelectorFromString(found) : NULL;
}

static BOOL FLEXingDFItemHasAdMarker(id item) {
    if (!item || item == [NSNull null]) return NO;
    if ([item isKindOfClass:[NSString class]] || [item isKindOfClass:[NSNumber class]] ||
        [item isKindOfClass:[NSArray class]] || [item isKindOfClass:[NSDictionary class]] ||
        [item isKindOfClass:[NSSet class]] || [item isKindOfClass:[NSData class]]) return NO;
    @try {
        Class cls = object_getClass(item);
        NSString *className = NSStringFromClass(cls);
        if (gDFBundleID.length > 0 && FLEXingAdMemoryIsRejectedClass(gDFBundleID, className)) return NO;
        SEL sel = FLEXingDFMarkerSelectorForClass(cls, className);
        if (!sel) return NO;
        return ((BOOL (*)(id, SEL))objc_msgSend)(item, sel);
    } @catch (__unused NSException *e) {
        return NO;
    }
}

static id FLEXingDFFilterItems(id items, FLEXingDFHook *hook) {
    if (![items isKindOfClass:[NSArray class]]) return items;
    NSArray *array = (NSArray *)items;
    if (array.count == 0) return items;

    // 数据出口观察（只读）：记录 宿主类 / selector → 条目类 → 反射字段名，以及数组前后差异
    // （新增对象、数量变化、广告类首次出现的位置），用于定位「广告数据从哪里进入页面」，
    // 不参与任何过滤决策。
    NSString *hostClassName = hook.cls ? ([NSString stringWithUTF8String:class_getName(hook.cls)] ?: @"") : @"";
    if (hook.selector.length > 0) {
        FLEXingDataFlowObserveOutletFromHost(hostClassName, hook.selector, array);
    }

    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:array.count];
    NSMutableArray *markerCandidates = [NSMutableArray array];
    NSMutableArray *afterName = [NSMutableArray arrayWithCapacity:array.count];
    BOOL dropped = NO;
    for (id item in array) {
        if (!FLEXingDFItemLooksLikeAd(item)) {
            [afterName addObject:item];
            continue;
        }
        dropped = YES;
        FLEXingDFRecordDrop(hook, NSStringFromClass([item class]));
    }
    // 第 3 步：广告标记 getter。毒化保护：一次 ≥3 条的数组里全部命中 = 字段语义不对
    // （例如 isAd 被 App 用作别的意思），本轮不按标记剔除，避免整屏删空。
    NSUInteger markerHits = 0;
    for (id item in afterName) {
        if (FLEXingDFItemHasAdMarker(item)) { markerHits++; [markerCandidates addObject:item]; }
    }
    BOOL markerPoisoned = markerHits > 0 && afterName.count >= 3 && markerHits == afterName.count;
    if (markerPoisoned) __sync_fetch_and_add(&gDFMarkerPoisonSkips, 1);
    for (id item in afterName) {
        if (markerHits > 0 && !markerPoisoned && [markerCandidates indexOfObjectIdenticalTo:item] != NSNotFound) {
            dropped = YES;
            __sync_fetch_and_add(&gDFMarkerDrops, 1);
            FLEXingDFRecordDrop(hook, [NSString stringWithFormat:@"%@(marker)", NSStringFromClass([item class])]);
            continue;
        }
        [kept addObject:item];
    }
    // 规则效果证据：过滤前后的数量（只在确实剔除时记录，避免每次刷新都写一条）。
    if (dropped && hook.selector.length > 0) {
        FLEXingDataFlowNoteFilterOutcome(hostClassName, hook.selector, array.count, kept.count);
    }
    // 没有广告时返回原数组，保持对象身份，避免影响依赖指针比较的逻辑。
    return dropped ? kept : items;
}

#pragma mark - 需要接管的方法

static NSMutableSet<NSString *> *gDFExtraSelectors;
static NSLock *gDFExtraSelectorLock;

void FLEXingFeedAdDataFilterRegisterExtraSelectors(NSArray<NSString *> *selectors) {
    if (selectors.count == 0) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gDFExtraSelectors = [NSMutableSet set];
        gDFExtraSelectorLock = [NSLock new];
    });
    [gDFExtraSelectorLock lock];
    for (id selector in selectors) {
        if ([selector isKindOfClass:NSString.class] && [selector length] > 0) {
            [gDFExtraSelectors addObject:selector];
        }
    }
    [gDFExtraSelectorLock unlock];
}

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
    if ([exact containsObject:selector]) return YES;
    if (gDFExtraSelectors) {
        [gDFExtraSelectorLock lock];
        BOOL wanted = [gDFExtraSelectors containsObject:selector];
        [gDFExtraSelectorLock unlock];
        return wanted;
    }
    return NO;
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

        // class_copyMethodList 只返回本类实现的方法，天然不会重复装继承来的钩子。
        // 不要再加 class_getInstanceMethod 复核：后台逐类探测 selector 会走
        // lookUpImpOrForward / resolveInstanceMethod: 触发 +initialize。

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
        IMP prev = FLEXingHookRegistryInstall(method, cls, method_getName(method), NO, key, newIMP);
        if (!prev) continue;
        hook.originalIMP = prev;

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
    // 每次启动 / 热重载同步一次外部情报的数据出口 selector：导入情报后无需重启，
    // 下一次扫描会把新增方法一并接管（签名不满足的会自动跳过）。
    NSArray<NSDictionary<NSString *, id> *> *extTemplates =
        FLEXingExternalLexiconRawDataFilterTemplatesForBundle(bundleIdentifier);
    if (extTemplates.count > 0) {
        NSMutableArray<NSString *> *extSelectors = [NSMutableArray array];
        for (NSDictionary<NSString *, id> *template in extTemplates) {
            NSString *selector = template[@"selector"];
            if ([selector isKindOfClass:NSString.class] && selector.length > 0) {
                [extSelectors addObject:selector];
            }
        }
        FLEXingFeedAdDataFilterRegisterExtraSelectors(extSelectors);
    }
    @synchronized (self) {
        if (gDFInstalled) {
            // 已经装过（运行中重新打开开关）：补一次扫描即可。
            FLEXingDFScheduleScans();
            return;
        }
        gDFInstalled = YES;
    }
    NSString *previousBundle = gDFBundleID;
    gDFBundleID = [bundleIdentifier copy];
    // 注入进程是「一个进程一个 App」：管理 App 是独立进程、不编译本文件，
    // 所以在管理 App 里切换目标 App 根本不会走到这里。真换 bundle 才清第 2 层
    // 答案表（它依赖这个 App 的记忆集合，绝不能把 A 的答案套到 B 上）。
    // 关掉再打开数据层开关属于同一个 App，答案要**原样留着** —— 否则每次
    // 开关都要把攒下的答案全丢掉，就享受不到「越用越顺手」了。
    // 第 1 层（纯类名硬证据）与 App 无关，任何时候都不清。
    if (previousBundle.length > 0 && ![previousBundle isEqualToString:gDFBundleID]) {
        [FLEXingDFAnswers() removeAllObjects];
    }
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
        if (hook.addedMethod || !hook.cls || hook.selector.length == 0) continue;
        NSString *key = [NSString stringWithFormat:@"%s.%@", class_getName(hook.cls), hook.selector];
        FLEXingHookRegistryRestore(hook.cls, NSSelectorFromString(hook.selector), NO, key);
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
    int32_t hits = __sync_fetch_and_add(&gDFAnswerHits, 0);
    int32_t misses = __sync_fetch_and_add(&gDFAnswerMisses, 0);
    NSInteger hitRate = (hits + misses) > 0 ? (NSInteger)(hits * 100 / (hits + misses)) : 0;
    int32_t nameHits = __sync_fetch_and_add(&gDFNameAnswerHits, 0);
    int32_t nameMisses = __sync_fetch_and_add(&gDFNameAnswerMisses, 0);
    NSInteger nameRate = (nameHits + nameMisses) > 0
        ? (NSInteger)(nameHits * 100 / (nameHits + nameMisses)) : 0;
    return @{
        @"installed": @(gDFInstalled),
        @"enabled": @(gDFEnabled),
        @"hookCount": @(rows.count),
        @"droppedTotal": @(dropped),
        @"hooks": rows,
        @"answerTable": @{
            @"countLimit": @(kDFAnswerTableLimit),
            @"hits": @(hits),
            @"misses": @(misses),
            @"hitRatePercent": @(hitRate),
            @"memoryGeneration": @(FLEXingAdMemoryGeneration()),
            @"nameAnswerHits": @(nameHits),
            @"nameAnswerMisses": @(nameMisses),
            @"nameAnswerHitRatePercent": @(nameRate),
        },
        @"markerDrops": @(__sync_fetch_and_add(&gDFMarkerDrops, 0)),
        @"markerPoisonSkips": @(__sync_fetch_and_add(&gDFMarkerPoisonSkips, 0)),
        @"shadowSamples": FLEXingDFShadowSamplesDiagnostics(),
    };
}

@end

/// 影子采样诊断：新判据 YES、旧判据 NO 的类（按命中次数降序，最多 40 个）。
static NSDictionary<NSString *, id> *FLEXingDFShadowSamplesDiagnostics(void) {
    NSMutableArray *rows = [NSMutableArray array];
    if (gDFShadowClasses && gDFShadowLock) {
        [gDFShadowLock lock];
        NSArray<NSString *> *keys = [gDFShadowClasses.allKeys sortedArrayUsingComparator:
            ^NSComparisonResult(NSString *a, NSString *b) {
                return [gDFShadowClasses[b] compare:gDFShadowClasses[a]];
            }];
        for (NSString *k in keys) {
            if (rows.count >= 40) break;
            [rows addObject:@{ @"class": k, @"count": gDFShadowClasses[k] }];
        }
        [gDFShadowLock unlock];
    }
    return @{
        @"newOnlyTotal": @(__sync_fetch_and_add(&gDFShadowNewOnly, 0)),
        @"distinctClasses": @(rows.count),
        @"classes": rows,
        @"reading": @"newOnly = 新判据判 YES、旧判据判 NO 的类。它只说明这些类在真实 App 里出现并被新判据捞到；"
                    "若某类长期只出现在这里、却从未带来有效剔除，说明新判据权重可能偏高。",
    };
}
