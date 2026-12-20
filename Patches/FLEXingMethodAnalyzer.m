//
//  FLEXingMethodAnalyzer.m
//  FlexPatch — METHODS 智能分析
//

#import "FLEXingMethodAnalyzer.h"
#import "FLEXingAdSDKPresets.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingAdCaseStore.h"
#import <objc/runtime.h>
#include <string.h>

static void FLEXingInvalidateCaseKnowledgeCache(void);

// 全局类扫描结果缓存（按进程 + bundleID）。
static NSArray<FLEXingMethodCandidate *> *gFLEXingGlobalCache;
static NSString *gFLEXingGlobalCacheBundleID;
/// 案例库指纹：只有案例库内容变化才需要作废上面的扫描结果。
static NSString *gFLEXingGlobalCacheCaseFingerprint;

/// 分词与 NSMethodSignature 都是纯函数，而同一个 selector、同一份 typeEncoding
/// 会在成千上万个类里反复出现。进程内缓存后全军深度扫描只需真正计算一次，
/// 其余全部命中缓存（NSCache 自带线程安全与容量淘汰）。
static NSCache *FLEXingAnalysisCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 30000;
    });
    return cache;
}

@interface FLEXingMethodAnalyzer ()
+ (BOOL)_isSystemClass:(Class)cls;
+ (NSArray<FLEXingMethodCandidate *> *)_scanGlobalClassesWithProgress:(FLEXingGlobalScanProgress)progress
                                                            cancelled:(FLEXingGlobalScanShouldCancel)cancelled;
+ (void)_collectGlobalCandidatesFromClass:(Class)target
                                classMeta:(BOOL)classMeta
                                className:(NSString *)className
                                imagePath:(NSString *)imagePath
                                  sdkName:(NSString *)sdkName
                              classStrong:(NSString *)classStrong
                                classWeak:(NSString *)classWeak
                            businessClass:(BOOL)businessClass
                               candidates:(NSMutableArray<FLEXingMethodCandidate *> *)candidates
                                    byKey:(NSMutableDictionary<NSString *, FLEXingMethodCandidate *> *)byKey;
+ (NSString *)_groupTitleForImagePath:(NSString *)imagePath sdkName:(NSString *)sdkName;
@end

@implementation FLEXingMethodCandidate
@end

// ─── 关键词表 ────────────────────────────────────────────────────────────────

static NSSet<NSString *> *FLEXingRemoveTokens(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"ad", @"ads", @"advert", @"advertisement", @"banner", @"splash",
            @"popup", @"interstitial", @"reward", @"promote", @"promotion",
            @"float", @"floatball", @"floatwindow", @"guide", @"mask", @"overlay",
            @"close", @"dismiss", @"skip", @"remove", @"unmount", @"hide", @"hidden",
            @"block", @"shield",
        ]];
    });
    return set;
}

static NSSet<NSString *> *FLEXingSpaceTokens(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"height", @"width", @"size", @"inset", @"insets", @"spacing",
            @"margin", @"margins", @"frame", @"bounds", @"offset", @"padding",
            @"gap", @"constraint", @"constraints",
        ]];
    });
    return set;
}

/// 开关/展示类词：不如 ad/banner 明确，但在"void 直接跳过"的场景里非常有效，
/// 例如 -setShowSwitch、-switchStock、-startupAdViewShow。
static NSSet<NSString *> *FLEXingWeakRemoveTokens(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"show", @"switch", @"toggle", @"enable", @"disable",
            @"startup", @"launch", @"welcome", @"checkin", @"sign",
            @"recommend", @"upgrade",
        ]];
    });
    return set;
}

/// 推荐/广告模块常用的"数据容器 getter"：返回 nil 就能把整块内容清空。
static NSSet<NSString *> *FLEXingDataContainerTokens(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"array", @"list", @"items", @"data", @"views", @"sections", @"models", @"cells",
        ]];
    });
    return set;
}

/// 信息流数据源 getter 的典型命名；命中时建议"过滤广告条目"而不是整体清空。
static NSSet<NSString *> *FLEXingFeedDataTokens(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"items", @"list", @"data", @"models", @"feeds", @"records",
            @"results", @"datasource", @"entries", @"cards",
        ]];
    });
    return set;
}

/// SetArgument 方向判断：名字表示"隐藏/关闭"就强制 YES；表示"展示/开启"就强制 NO。
static NSSet<NSString *> *FLEXingHideIntentTokens(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"hide", @"hidden", @"remove", @"dismiss", @"skip", @"close",
            @"block", @"shield", @"mask", @"overlay", @"ad", @"ads", @"banner",
            @"popup", @"splash", @"interstitial", @"reward", @"promote",
            @"promotion", @"float", @"guide",
        ]];
    });
    return set;
}

static NSSet<NSString *> *FLEXingShowIntentTokens(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[@"show", @"enable", @"display", @"present"]];
    });
    return set;
}

/// BOOL 返回建议：名字表示「已隐藏 / 已禁用 / 已关闭 / 已跳过」→ 返回 YES，
/// 才能让上层判断「广告已经不可见/不可用」。
static NSSet<NSString *> *FLEXingBooleanHideTokens(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"hide", @"hides", @"hiding", @"hidden", @"hid",
            @"block", @"blocks", @"blocking", @"blocked",
            @"disable", @"disables", @"disabling", @"disabled",
            @"close", @"closes", @"closing", @"closed",
            @"dismiss", @"dismisses", @"dismissing", @"dismissed",
            @"remove", @"removes", @"removing", @"removed",
            @"skip", @"skips", @"skipping", @"skipped",
            @"invisible", @"gone", @"deny", @"denies", @"denied",
            @"forbid", @"forbids", @"forbidden",
            @"suppress", @"suppresses", @"suppressed",
            @"prevent", @"prevents", @"prevented",
            @"stop", @"stops", @"stopped", @"cancel", @"cancels", @"cancelled", @"canceled",
            @"exclude", @"excludes", @"excluded", @"ignore", @"ignores", @"ignored",
            @"off", @"inactive", @"invalid", @"unavailable", @"unsupported", @"notready",
            @"pause", @"pauses", @"paused", @"pausing", @"suspend", @"suspended",
            @"end", @"ends", @"ended", @"finish", @"finished", @"complete", @"completed",
            @"noad", @"noads", @"adfree", @"withoutad",
        ]];
    });
    return set;
}

/// BOOL 返回建议：名字表示「展示 / 可见 / 启用 / 允许 / 有效 / 已加载」→ 返回 NO，
/// 让上层走无广告分支。
static NSSet<NSString *> *FLEXingBooleanShowTokens(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"show", @"shows", @"showing", @"shown",
            @"display", @"displays", @"displaying", @"displayed",
            @"present", @"presents", @"presenting", @"presented",
            @"visible", @"appear", @"appears", @"appearing", @"appeared",
            @"enable", @"enables", @"enabling", @"enabled",
            @"allow", @"allows", @"allowing", @"allowed",
            @"valid", @"ready", @"available", @"support", @"supports", @"supported",
            @"open", @"opens", @"opening", @"opened",
            @"load", @"loads", @"loading", @"loaded",
            @"play", @"plays", @"playing", @"playable",
            @"can", @"should", @"need", @"needs", @"active", @"exists", @"exist", @"possible",
            @"has", @"contains", @"contain",
        ]];
    });
    return set;
}

/// 全小写 selector（如 isadshow / adhidden）没有 camelCase 边界，分词只会得到
/// 一个整串，这里补一层包含匹配兜底；只用于单词边界不可用的场景。
static NSArray<NSString *> *FLEXingBooleanHideSubstrings(void) {
    static NSArray<NSString *> *words;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        words = @[@"hidden", @"hide", @"block", @"disabled", @"disable",
                  @"closed", @"close", @"dismiss", @"removed", @"remove",
                  @"skipped", @"skip", @"invisible", @"forbidden", @"forbid",
                  @"suppressed", @"suppress", @"prevented", @"prevent",
                  @"cancelled", @"canceled", @"cancel", @"excluded", @"exclude",
                  @"ignored", @"ignore", @"denied", @"gone", @"noad", @"adfree",
                  @"withoutad", @"invalid", @"unavailable", @"unsupported"];
    });
    return words;
}

static NSArray<NSString *> *FLEXingBooleanShowSubstrings(void) {
    static NSArray<NSString *> *words;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        words = @[@"showing", @"shown", @"show", @"displaying", @"displayed", @"display",
                  @"presenting", @"presented", @"present", @"visible",
                  @"appearing", @"appeared", @"appear", @"enabled", @"enable",
                  @"allowed", @"allow", @"valid", @"ready", @"available",
                  @"supported", @"support", @"opened", @"open", @"loading", @"loaded",
                  @"load", @"playing", @"playable", @"play", @"active", @"exists"];
    });
    return words;
}

/// 广告标记 getter：-isAd、-isAdvertisement、-isPromoted 这类无参 BOOL 方法。
/// 信息流广告常和普通条目共用同一套 cell / 数据源，只能靠模型字段区分；
/// 把 getter 返回值改成 NO，列表就不会把这条识别成广告（等价于 Flex3 覆写 isAd）。
static BOOL FLEXingSelectorIsAdMarkerGetter(NSString *selector) {
    if (selector.length == 0) return NO;
    static NSSet<NSString *> *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"isad", @"isads", @"isadvert", @"isadvertised", @"isadvertisement",
            @"isadvertising", @"isadv", @"isaditem", @"isadcell", @"ispromoted",
            @"issponsored", @"hasad", @"hasads", @"containsad",
        ]];
    });
    return [set containsObject:selector.lowercaseString];
}

/// 2026-12-09：广告「有效性 / 能否展示」判定 getter（通用语义启发式，不绑定具体 App）。
/// 与 marker getter 都是「返回 NO」，但语义不同：这里是「这条广告不可展示」，
/// SDK / 聚合层 / App 开屏流程拿到 NO 会直接走无广告分支（开屏不再等倒计时）。
static BOOL FLEXingSelectorIsAdValidityGetter(NSString *selector) {
    if (selector.length == 0) return NO;
    static NSSet<NSString *> *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"isadvalid", @"advalid", @"isvalidad", @"isadready", @"adready",
            @"isadshowing", @"isadviewdidcallshow", @"canshowad", @"canshowads",
            @"needshowad", @"needshowads", @"shouldshowad", @"shouldshowads",
            @"isshowad", @"isshowads", @"isshowsplash", @"canshowsplash",
            @"isshowinscreen", @"isshowingadstartview", @"islaunchwithad",
            @"islaunchadshow", @"canshowcoldsplash", @"shouldshowbannerad",
            @"canshowplayerad", @"shouldreqlivead", @"istodayadvalid",
            @"isqadsplashenabled", @"isadsenabled", @"isadenabled",
        ]];
    });
    return [set containsObject:selector.lowercaseString];
}

/// 与去广告无关、且 Hook 后极易破坏系统的选择器（小写精确匹配）。
static NSSet<NSString *> *FLEXingDangerSelectors(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"dealloc", @".cxx_destruct", @"initialize", @"load",
            @"forwardinvocation", @"forwardingtargetforselector",
            @"methodsignatureforselector", @"respondsselector",
            @"iskindofclass", @"ismemberofclass", @"description", @"debugdescription",
            @"hash", @"isequal", @"isequaltostring",
            @"layoutsubviews", @"layoutifneeded", @"setneedslayout", @"layoutmargins",
            @"drawrect", @"didmovetosuperview", @"willmovetosuperview",
            @"didmovetowindow", @"willmovetowindow", @"updateconstraints",
            @"traitcollectiondidchange", @"safeareainsetsdidchange",
            @"viewdidlayoutsubviews", @"encodedwithcoder", @"initwithcoder",
            @"awakefromnib", @"prepareforreuse",
        ]];
    });
    return set;
}

/// camelCase / 下划线 / 冒号拆词，便于识别独立的 ad、height 等词，
/// 避免把 LoadView、ShadowView、AddressView 里的字母 "ad" 误判成广告。
/// 注意要按标准 camelCase 规则拆：连续大写（ADBanner、GADBanner）不能被拆成
/// 单字母，否则 ADView 里的 "ad" 会漏掉。
/// ASCII 走直接比较，避开每个字符多次 characterIsMember: 消息发送；非 ASCII
/// 仍回退到 NSCharacterSet，保证与原实现完全等价。
static inline BOOL FLEXingUnicharIsUpper(unichar ch) {
    if (ch <= 127) return (ch >= 'A' && ch <= 'Z');
    return [[NSCharacterSet uppercaseLetterCharacterSet] characterIsMember:ch];
}
static inline BOOL FLEXingUnicharIsLower(unichar ch) {
    if (ch <= 127) return (ch >= 'a' && ch <= 'z');
    return [[NSCharacterSet lowercaseLetterCharacterSet] characterIsMember:ch];
}

static NSSet<NSString *> *FLEXingTokensInSelector(NSString *selector) {
    NSUInteger length = selector.length;
    if (length == 0) return [NSSet set];

    NSString *cacheKey = [@"T|" stringByAppendingString:selector];
    NSCache *cache = FLEXingAnalysisCache();
    NSSet<NSString *> *cached = [cache objectForKey:cacheKey];
    if (cached) return cached;

    // 原实现逐字符 appendFormat:@"%C"，几十万个方法 × 几十字符会产生数百万次
    // 字符串格式化。改为一次性取 UTF-16 缓冲 + 单次 initWithCharacters: 构造。
    unichar *src = (unichar *)malloc(length * sizeof(unichar));
    unichar *dst = (unichar *)malloc((length * 2 + 1) * sizeof(unichar));
    if (!src || !dst) {
        free(src); free(dst);
        return [NSSet set];
    }
    [selector getCharacters:src range:NSMakeRange(0, length)];

    NSUInteger out = 0;
    for (NSUInteger i = 0; i < length; i++) {
        unichar ch = src[i];
        if (i > 0 && FLEXingUnicharIsUpper(ch)) {
            unichar prev = src[i - 1];
            BOOL prevIsLowerOrDigit = FLEXingUnicharIsLower(prev) ||
                                      (prev >= '0' && prev <= '9');
            BOOL nextIsLower = (i + 1 < length) && FLEXingUnicharIsLower(src[i + 1]);
            if (prevIsLowerOrDigit || (FLEXingUnicharIsUpper(prev) && nextIsLower)) {
                dst[out++] = ' ';
            }
        }
        dst[out++] = ch;
    }
    NSString *spaced = [[NSString alloc] initWithCharacters:dst length:out];
    free(src);
    free(dst);

    NSArray<NSString *> *parts = [[spaced lowercaseString]
        componentsSeparatedByCharactersInSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]];
    NSMutableSet<NSString *> *tokens = [NSMutableSet set];
    for (NSString *part in parts) {
        if (part.length > 0) [tokens addObject:part];
    }
    NSSet<NSString *> *result = [tokens copy];
    [cache setObject:result forKey:cacheKey];
    return result;
}

static BOOL FLEXingSelectorIsSetter(NSString *selector, NSUInteger parameterCount) {
    if (parameterCount != 1) return NO;
    if (![selector hasPrefix:@"set"] || selector.length <= 3) return NO;
    unichar ch = [selector characterAtIndex:3];
    return [[NSCharacterSet uppercaseLetterCharacterSet] characterIsMember:ch];
}

// ─── 返回类型 ────────────────────────────────────────────────────────────────

/// NSMethodSignature 遇到 union / 位域 / 复杂指针编码时会抛 NSInvalidArgumentException
/// （例如 App 里的 `(?=BiqIQfd@@@i)`），必须提前过滤并兜底，否则全局扫描会闪退。
static NSMethodSignature *FLEXingSafeMethodSignature(const char *encoding) {
    if (!encoding) return nil;
    if (strchr(encoding, '(') || strchr(encoding, '^') || strchr(encoding, '[')) {
        return nil;
    }
    // 同一份 typeEncoding 在几千个类里重复出现；解析签名（含 @try）比做一次
    // 字典查找贵得多，失败结果也缓存成 NSNull，避免反复抛异常。
    NSString *cacheKey = [NSString stringWithFormat:@"S|%s", encoding];
    if (!cacheKey) return nil;
    NSCache *cache = FLEXingAnalysisCache();
    id cached = [cache objectForKey:cacheKey];
    if (cached) return [cached isKindOfClass:NSNull.class] ? nil : (NSMethodSignature *)cached;

    NSMethodSignature *signature = nil;
    @try {
        signature = [NSMethodSignature signatureWithObjCTypes:encoding];
    } @catch (NSException *exception) {
        signature = nil;
    }
    [cache setObject:(signature ?: (id)[NSNull null]) forKey:cacheKey];
    return signature;
}

typedef NS_ENUM(NSInteger, FLEXingMethodReturnKind) {
    FLEXingMethodReturnKindVoid = 0,
    FLEXingMethodReturnKindBoolean,
    FLEXingMethodReturnKindInteger,
    FLEXingMethodReturnKindFloating,
    FLEXingMethodReturnKindObject,
    FLEXingMethodReturnKindStruct,
};

static FLEXingMethodReturnKind FLEXingReturnKindForSignature(NSMethodSignature *signature) {
    const char *ret = signature.methodReturnType;
    if (!ret || ret[0] == '\0') return FLEXingMethodReturnKindVoid;
    switch (ret[0]) {
        case 'v': return FLEXingMethodReturnKindVoid;
        case 'c': case 'C': case 'B': return FLEXingMethodReturnKindBoolean;
        case 'i': case 's': case 'l': case 'q':
        case 'I': case 'S': case 'L': case 'Q':
            return FLEXingMethodReturnKindInteger;
        case 'f': case 'd': return FLEXingMethodReturnKindFloating;
        case '@': return FLEXingMethodReturnKindObject;
        default: return FLEXingMethodReturnKindStruct;
    }
}

static NSString *FLEXingReturnKindName(FLEXingMethodReturnKind kind) {
    switch (kind) {
        case FLEXingMethodReturnKindVoid:     return @"void";
        case FLEXingMethodReturnKindBoolean:  return @"BOOL";
        case FLEXingMethodReturnKindInteger:  return @"NSInteger";
        case FLEXingMethodReturnKindFloating: return @"CGFloat";
        case FLEXingMethodReturnKindObject:   return @"id";
        default:                              return @"结构体";
    }
}

// ─── 多维语义评分辅助（全局类扫描）──────────────────────────────────────────

static BOOL FLEXingTokensContainAny(NSSet<NSString *> *tokens, NSArray<NSString *> *words) {
    for (NSString *word in words) {
        if ([tokens containsObject:word]) return YES;
    }
    return NO;
}

/// 从类名 / 方法名 / 返回值 / 角色推断「这个方法大致是干什么的」。
static NSString *FLEXingPurposeForCandidate(NSString *className,
                                            NSSet<NSString *> *classTokens,
                                            NSSet<NSString *> *methodTokens,
                                            FLEXingAdControlRole role,
                                            BOOL adMarkerGetter,
                                            BOOL feedDataGetter,
                                            BOOL hasSpaceKeyword,
                                            BOOL hasRemoveKeyword,
                                            NSString *sdkName) {
    BOOL launch = FLEXingTokensContainAny(classTokens, @[@"splash", @"launch", @"boot",
                                                        @"welcome", @"openscreen", @"startup"]) ||
                  FLEXingTokensContainAny(methodTokens, @[@"splash", @"launch", @"startup", @"welcome"]);
    BOOL feed = FLEXingTokensContainAny(classTokens, @[@"feed", @"stream", @"native",
                                                       @"banner", @"cell", @"list"]) ||
                FLEXingTokensContainAny(methodTokens, @[@"items", @"list", @"data", @"models",
                                                        @"feeds", @"cards", @"datasource"]);

    if (adMarkerGetter) return @"广告标记判定；返回 NO 后该条目不再被识别为广告";
    if (feedDataGetter) return @"信息流数据源；过滤广告条目，行数同步减少，不留空行";
    if (hasSpaceKeyword) return @"广告占位尺寸；返回 0 可去掉预留空间";
    if (FLEXingTokensContainAny(methodTokens, @[@"finish", @"skip", @"close", @"dismiss",
                                                @"complete", @"completed", @"countdown"])) {
        return launch ? @"启动广告结束/跳过控制；跳过调用可让广告立即结束"
                      : @"广告关闭/跳过控制";
    }
    if (FLEXingTokensContainAny(methodTokens, @[@"load", @"request", @"fetch", @"preload", @"prepare"])) {
        return @"广告加载/请求入口；跳过调用可阻止广告对象创建";
    }
    if (FLEXingTokensContainAny(methodTokens, @[@"show", @"present", @"display", @"play", @"open"])) {
        return @"广告展示控制；跳过调用或改参可阻止展示";
    }
    if (FLEXingTokensContainAny(methodTokens, @[@"hide", @"remove", @"unmount", @"block", @"shield", @"mount"])) {
        return @"广告隐藏/移除控制";
    }
    if (FLEXingTokensContainAny(methodTokens, @[@"enable", @"disable", @"switch", @"toggle",
                                                @"config", @"setting"])) {
        return @"广告开关/配置";
    }
    if (hasRemoveKeyword) {
        return launch ? @"启动广告相关方法" : (feed ? @"信息流广告相关方法" : @"广告相关控制方法");
    }
    switch (role) {
        case FLEXingAdControlRoleManager:    return @"广告 SDK 管理器控制";
        case FLEXingAdControlRoleDataModel:  return @"广告数据模型/数据源控制";
        case FLEXingAdControlRolePage:       return @"广告页面控制";
        case FLEXingAdControlRoleAdView:
        case FLEXingAdControlRoleAdContainer:return @"广告视图/容器控制";
        default: break;
    }
    if (sdkName.length > 0) return [NSString stringWithFormat:@"%@ 相关方法", sdkName];
    return @"广告相关方法（用途需人工确认）";
}

static NSString *FLEXingRiskForPurpose(NSString *purpose,
                                       FLEXingAdControlRole role,
                                       BOOL classMeta) {
    if (role == FLEXingAdControlRoleManager) {
        return @"管理器级动作影响范围最大，可能影响广告以外的逻辑；建议一次只启用 1 条并验证。";
    }
    if (role == FLEXingAdControlRolePage) {
        return @"页面级动作可能影响页面流程；建议单条启用验证。";
    }
    if ([purpose containsString:@"结束"] || [purpose containsString:@"跳过"]) {
        return @"结束/跳过入口是静态推断，未做运行时验证；若调用后流程异常请停用。";
    }
    if ([purpose containsString:@"数据源"]) {
        return @"只过滤模型层广告标记；字段识别不全时可能漏过滤，但不会误删普通内容。";
    }
    if ([purpose containsString:@"占位"]) return @"只改布局尺寸，风险较低；若页面高度异常可停用。";
    if ([purpose containsString:@"标记"]) return @"只影响广告判定；若 App 依赖该字段做业务判断，可能影响功能。";
    return classMeta ? @"类方法可能被全局调用，影响范围比实例方法大。"
                     : @"视图/实例级动作，影响范围相对较小。";
}

/// 案例库作为知识库：同 bundle 下验证通过的案例，按「类名|selector」和「类名|*」建索引。
static NSMutableDictionary<NSString *, NSDictionary *> *gFLEXingCaseKnowledgeCache;
static NSLock *gFLEXingCaseKnowledgeLock;

static void FLEXingInvalidateCaseKnowledgeCache(void) {
    [gFLEXingCaseKnowledgeLock lock];
    [gFLEXingCaseKnowledgeCache removeAllObjects];
    [gFLEXingCaseKnowledgeLock unlock];
}

static NSDictionary<NSString *, NSDictionary *> *FLEXingCaseKnowledgeForBundle(NSString *bundleID) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gFLEXingCaseKnowledgeCache = [NSMutableDictionary dictionary];
        gFLEXingCaseKnowledgeLock = [NSLock new];
    });

    [gFLEXingCaseKnowledgeLock lock];
    NSDictionary *cached = gFLEXingCaseKnowledgeCache[bundleID];
    [gFLEXingCaseKnowledgeLock unlock];
    if (cached) return cached;

    NSMutableDictionary<NSString *, NSDictionary *> *index = [NSMutableDictionary dictionary];
    for (FLEXingAdCase *adCase in [[FLEXingAdCaseStore sharedStore] casesForBundle:bundleID]) {
        if (adCase.verificationResult != FLEXingAdVerificationResultPass) continue;
        if (adCase.modelClassName.length == 0) continue;
        NSString *classNameKey = adCase.modelClassName.lowercaseString;
        NSString *selector = adCase.strategySelector ?: adCase.insertionSelector ?: @"";
        NSString *exactKey = [NSString stringWithFormat:@"%@|%@", classNameKey, selector.lowercaseString];
        if (!index[exactKey]) {
            index[exactKey] = @{@"case": adCase, @"exact": @YES};
        }
        NSString *classKey = [NSString stringWithFormat:@"%@|*", classNameKey];
        if (!index[classKey]) index[classKey] = @{@"case": adCase, @"exact": @NO};
    }

    [gFLEXingCaseKnowledgeLock lock];
    gFLEXingCaseKnowledgeCache[bundleID] = index;
    [gFLEXingCaseKnowledgeLock unlock];
    return index;
}

// ─── 分析器 ──────────────────────────────────────────────────────────────────

// 批次 2 新增：生命周期回调词表（§3.1 A5 指出的缺口——原词表只有
// splash/startup/launch/close/dismiss/skip，没有计时/完成类回调词）。
// 独立词表，不参与 rankCandidatesForView: 的现有打分分支，不改变任何已有候选的
// 分数或排序；只服务于新的 selectorLooksLikeLifecycleCallback: 查询。
static NSSet<NSString *> *FLEXingLifecycleTokens(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
            @"timer", @"countdown", @"tick", @"timeout", @"duration",
            @"completion", @"finish", @"finished", @"didfinish", @"fire",
            @"fired", @"elapse", @"elapsed", @"expire", @"expired",
        ]];
    });
    return set;
}

@implementation FLEXingMethodAnalyzer

+ (NSArray<FLEXingMethodCandidate *> *)rankCandidatesForView:(UIView *)view
                                           maxSuperclassDepth:(NSInteger)depth
                                                   maxCount:(NSInteger)maxCount {
    if (!view) return @[];
    if (depth <= 0) depth = 3;
    if (maxCount <= 0) maxCount = 80;

    // 1. 收集要分析的类：选中视图的类继承链 + 直接父容器的类（父容器常常
    //    提供 -adHeight / -updateLayout 这类撑开占位的方法）。
    NSMutableArray<Class> *classes = [NSMutableArray array];
    NSMutableSet<NSString *> *classNames = [NSMutableSet set];

    void (^addClassChain)(Class, NSInteger) = ^(Class cls, NSInteger maxDepth) {
        NSInteger level = 0;
        while (cls && level < maxDepth) {
            NSString *name = NSStringFromClass(cls);
            if (![self _isSystemClass:cls] && ![classNames containsObject:name]) {
                [classNames addObject:name];
                [classes addObject:cls];
            }
            cls = class_getSuperclass(cls);
            level++;
        }
    };

    addClassChain(view.class, depth);
    UIView *superview = view.superview;
    if (superview) {
        addClassChain(superview.class, 1);
    }

    // 2. 逐个类枚举实例方法并打分。
    NSMutableDictionary<NSString *, FLEXingMethodCandidate *> *byKey = [NSMutableDictionary dictionary];
    NSMutableArray<FLEXingMethodCandidate *> *candidates = [NSMutableArray array];

    for (NSUInteger classIndex = 0; classIndex < classes.count; classIndex++) {
        Class cls = classes[classIndex];
        NSString *ownerName = NSStringFromClass(cls);
        NSInteger superclassDepth = 0;
        Class walk = view.class;
        while (walk && walk != cls) {
            superclassDepth++;
            walk = class_getSuperclass(walk);
        }
        if (walk != cls) superclassDepth = 2; // 来自父容器的类

        // 类名本身可疑（AdBanner / RecommendView）时，对象返回的容器 getter
        // （如 visibleViewArray）也应当作为候选。
        NSSet<NSString *> *classTokens = FLEXingTokensInSelector(ownerName);
        BOOL classSuspicious = NO;
        for (NSString *token in classTokens) {
            if ([FLEXingRemoveTokens() containsObject:token] ||
                [FLEXingWeakRemoveTokens() containsObject:token]) {
                classSuspicious = YES;
                break;
            }
        }

        unsigned int methodCount = 0;
        Method *methods = class_copyMethodList(cls, &methodCount);
        if (!methods) continue;

        for (unsigned int i = 0; i < methodCount; i++) {
            Method method = methods[i];
            NSString *selector = NSStringFromSelector(method_getName(method));
            if (selector.length == 0) continue;

            NSString *lower = selector.lowercaseString;
            if ([FLEXingDangerSelectors() containsObject:lower]) continue;
            if ([lower hasPrefix:@"init"] || [lower hasPrefix:@"copy"] ||
                [lower hasPrefix:@"mutablecopy"] || [lower hasPrefix:@"_xct"]) {
                continue;
            }

            const char *encoding = method_getTypeEncoding(method);
            if (!encoding) continue;
            NSMethodSignature *signature = FLEXingSafeMethodSignature(encoding);
            if (!signature) continue;

            NSUInteger parameterCount = signature.numberOfArguments >= 2
                ? signature.numberOfArguments - 2 : 0;
            if (parameterCount > 2) continue;

            FLEXingMethodReturnKind returnKind = FLEXingReturnKindForSignature(signature);
            // 阶段1引擎不支持结构体返回值（CGSize/CGRect 等），列出来也无法生效。
            if (returnKind == FLEXingMethodReturnKindStruct) continue;
            BOOL returnsNumber = (returnKind == FLEXingMethodReturnKindBoolean ||
                                  returnKind == FLEXingMethodReturnKindInteger ||
                                  returnKind == FLEXingMethodReturnKindFloating);

            NSSet<NSString *> *tokens = FLEXingTokensInSelector(selector);
            // 优先命中强词（ad/banner/dismiss 等），没有再退回弱词（show/switch 等），
            // 避免 -startupAdViewShow 因为集合无序而只识别成弱词。
            NSString *strongKeyword = nil;
            NSString *weakKeyword = nil;
            for (NSString *token in tokens) {
                if ([FLEXingRemoveTokens() containsObject:token]) {
                    strongKeyword = token;
                    break;
                }
                if (!weakKeyword && [FLEXingWeakRemoveTokens() containsObject:token]) {
                    weakKeyword = token;
                }
            }
            NSString *removeKeyword = strongKeyword ?: weakKeyword;
            NSString *spaceKeyword = nil;
            for (NSString *token in tokens) {
                if ([FLEXingSpaceTokens() containsObject:token]) {
                    spaceKeyword = token;
                    break;
                }
            }

            // 推荐/广告类里的 -visibleViewArray 这类容器 getter：返回 nil 即清空整块。
            BOOL containerHeuristic = NO;
            BOOL feedDataGetter = NO;
            if (!removeKeyword && !spaceKeyword && classSuspicious &&
                returnKind == FLEXingMethodReturnKindObject) {
                for (NSString *token in tokens) {
                    if ([FLEXingDataContainerTokens() containsObject:token]) {
                        removeKeyword = token;
                        containerHeuristic = YES;
                        if ([FLEXingFeedDataTokens() containsObject:token]) {
                            feedDataGetter = YES;
                        }
                        break;
                    }
                }
            }

            if (!removeKeyword && !spaceKeyword) continue;

            // setter 默认排除（setFrame: 之类太危险）。但名字带 ad/show/switch 的
            // setter 恰恰是关闭广告开关的入口，必须保留：-setShowSwitch:、
            // -setAdHeight: 这类跳过调用后就能去掉广告或占位。
            if (FLEXingSelectorIsSetter(selector, parameterCount) && !removeKeyword) continue;

            BOOL weakRemove = removeKeyword != nil &&
                ([FLEXingWeakRemoveTokens() containsObject:removeKeyword] || containerHeuristic);
            CGFloat score = 0;
            if (removeKeyword) score += weakRemove ? 30 : 45;
            if (spaceKeyword) score += 40;
            if (removeKeyword && spaceKeyword) score = MAX(score, 65);
            if (returnsNumber) score += 15;
            if (superclassDepth == 0) score += 10; else score -= superclassDepth * 4;
            if (parameterCount == 0) score += 5;
            if ([selector hasPrefix:@"_"]) score -= 10;
            if ([lower containsString:@"layout"]) score -= 20;

            if (score < 20) continue;

            NSMutableString *reason = [NSMutableString string];
            if (removeKeyword && spaceKeyword) {
                [reason appendFormat:@"命中「%@」与「%@」：返回值置 0 可关闭模块并去掉占位", removeKeyword, spaceKeyword];
            } else if (spaceKeyword) {
                [reason appendFormat:@"命中尺寸词「%@」：返回值置 0 可去掉占位空间", spaceKeyword];
            } else if (containerHeuristic) {
                [reason appendFormat:@"命中推荐/广告类容器方法「%@」：返回 nil 可清空该模块", removeKeyword];
            } else if (weakRemove) {
                [reason appendFormat:@"命中开关/展示词「%@」：跳过调用可关闭该模块", removeKeyword];
            } else {
                [reason appendFormat:@"命中隐藏/广告词「%@」：跳过调用可关闭该模块", removeKeyword];
            }
            [reason appendFormat:@" · 返回 %@", FLEXingReturnKindName(returnKind)];

            NSString *key = [NSString stringWithFormat:@"%@#%@", ownerName, selector];
            if (byKey[key]) continue;

            FLEXingMethodCandidate *candidate = [FLEXingMethodCandidate new];
            candidate.className = ownerName;
            candidate.ownerClassName = ownerName;
            candidate.selector = selector;
            candidate.typeEncoding = [NSString stringWithUTF8String:encoding] ?: @"";
            candidate.superclassDepth = superclassDepth;
            candidate.score = MAX(0, MIN(99, score));
            candidate.reasonText = reason;
            candidate.returnTypeName = FLEXingReturnKindName(returnKind);
            candidate.returnsUnsupportedStruct = (returnKind == FLEXingMethodReturnKindStruct);

            // Flex3 常见写法：-(void)setHideRecommend:(BOOL) 强制传 YES。
            // 对只有一个 BOOL 参数的 setter，优先建议改参数而不是整体跳过。
            BOOL isSetter = FLEXingSelectorIsSetter(selector, parameterCount);
            BOOL settableBool = NO;
            if (isSetter && parameterCount == 1) {
                const char *argType = [signature getArgumentTypeAtIndex:2];
                char argChar = argType ? argType[0] : '\0';
                settableBool = (argChar == 'B' || argChar == 'c');
            }

            if (isSetter && settableBool &&
                returnKind == FLEXingMethodReturnKindVoid && removeKeyword) {
                BOOL hideIntent = NO;
                for (NSString *token in tokens) {
                    if ([FLEXingHideIntentTokens() containsObject:token]) { hideIntent = YES; break; }
                }
                BOOL showIntent = NO;
                for (NSString *token in tokens) {
                    if ([FLEXingShowIntentTokens() containsObject:token]) { showIntent = YES; break; }
                }
                BOOL forceValue = hideIntent ? YES : (showIntent ? NO : YES);

                candidate.suggestedAction = FLEXingRuleActionSetArgument;
                candidate.suggestedArgumentIndex = 1;
                candidate.suggestedValueType = FLEXingRuleValueTypeBoolean;
                candidate.suggestedValue = forceValue ? @"YES" : @"NO";
                candidate.reasonText = [NSString stringWithFormat:
                    @"命中开关词「%@」：把参数改为 %@ 可关闭该模块 · 返回 void",
                    removeKeyword, forceValue ? @"YES" : @"NO"];
            } else if (parameterCount == 0 &&
                       returnKind == FLEXingMethodReturnKindBoolean &&
                       FLEXingSelectorIsAdMarkerGetter(selector)) {
                candidate.suggestedAction = FLEXingRuleActionReturnValue;
                candidate.suggestedValueType = FLEXingRuleValueTypeBoolean;
                candidate.suggestedValue = [FLEXingMethodAnalyzer suggestedBooleanLiteralForSelector:selector];
                candidate.reasonText = [NSString stringWithFormat:
                    @"广告标记 getter「%@」：返回 %@ 后该条目不再被识别为广告",
                    selector, candidate.suggestedValue];
            } else if (feedDataGetter) {
                candidate.suggestedAction = FLEXingRuleActionFilterAdItems;
                candidate.suggestedValueType = FLEXingRuleValueTypeVoid;
                candidate.reasonText = [NSString stringWithFormat:
                    @"列表数据 getter「%@」：过滤 isAd/adType 条目，行数同步减少，不产生空行",
                    removeKeyword];
            } else if (returnsNumber) {
                candidate.suggestedAction = FLEXingRuleActionReturnValue;
                if (returnKind == FLEXingMethodReturnKindBoolean) {
                    candidate.suggestedValueType = FLEXingRuleValueTypeBoolean;
                    candidate.suggestedValue = [FLEXingMethodAnalyzer suggestedBooleanLiteralForSelector:selector];
                    candidate.reasonText = [NSString stringWithFormat:
                        @"%@ · 方法名语义建议返回值 %@", candidate.reasonText, candidate.suggestedValue];
                } else {
                    candidate.suggestedValue = @"0";
                    if (returnKind == FLEXingMethodReturnKindFloating) {
                        candidate.suggestedValueType = FLEXingRuleValueTypeFloating;
                    } else {
                        candidate.suggestedValueType = FLEXingRuleValueTypeInteger;
                    }
                }
            } else {
                candidate.suggestedAction = FLEXingRuleActionSkip;
                candidate.suggestedValueType = FLEXingRuleValueTypeVoid;
            }

            byKey[key] = candidate;
            [candidates addObject:candidate];
        }
        free(methods);
    }

    [candidates sortUsingComparator:^NSComparisonResult(FLEXingMethodCandidate *a, FLEXingMethodCandidate *b) {
        if (a.score == b.score) {
            return [a.selector compare:b.selector];
        }
        return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
    }];

    if (candidates.count > (NSUInteger)maxCount) {
        return [candidates subarrayWithRange:NSMakeRange(0, (NSUInteger)maxCount)];
    }
    return candidates;
}

+ (BOOL)_isSystemClass:(Class)cls {
    NSString *name = NSStringFromClass(cls);
    if (name.length == 0) return YES;
    if ([name hasPrefix:@"NS"] || [name hasPrefix:@"UI"] || [name hasPrefix:@"_UI"] ||
        [name hasPrefix:@"CA"] || [name hasPrefix:@"CF"]) {
        return YES;
    }
    if ([name hasPrefix:@"FLEX"] || [name hasPrefix:@"FlexPatch"]) return YES;
    return NO;
}

// ─── 全局类分析（Manager / Config / Service 等非视图类）──────────────────────
// Flex3 里大量有效补丁打在非视图类上（广告管理器、开关配置、启动流程）。
// 这里只扫主 App 二进制内的类，避免系统类和 tweak 自身混进来。

/// 案例库指纹（数量 + 最新验证时间 + 最后一条 caseID）：足以识别新增 / 更新，
/// 且只需读一次内存副本，比重新扫描几万个类便宜几个数量级。
static NSString *FLEXingCaseLibraryFingerprint(NSString *bundleID) {
    NSArray<FLEXingAdCase *> *cases = [[FLEXingAdCaseStore sharedStore] casesForBundle:bundleID];
    NSTimeInterval newest = 0;
    NSString *lastID = @"";
    for (FLEXingAdCase *adCase in cases) {
        if (adCase.lastVerifiedAt > newest) newest = adCase.lastVerifiedAt;
        if (adCase.caseID.length > 0) lastID = adCase.caseID;
    }
    return [NSString stringWithFormat:@"%@|%lu|%.0f|%@", bundleID,
            (unsigned long)cases.count, newest, lastID];
}

+ (void)invalidateGlobalClassCache {
    @synchronized (self) {
        gFLEXingGlobalCache = nil;
        gFLEXingGlobalCacheBundleID = nil;
        gFLEXingGlobalCacheCaseFingerprint = nil;
    }
    // 案例库更新后，知识库索引也要一起失效，避免继续用旧分数。
    FLEXingInvalidateCaseKnowledgeCache();
}

+ (void)invalidateGlobalClassCacheIfCaseLibraryChanged {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSString *fingerprint = FLEXingCaseLibraryFingerprint(bundleID);
    @synchronized (self) {
        // 案例库没变就保留扫描结果：重复打开页面直接命中缓存，无需再跑一遍全类分析。
        if (gFLEXingGlobalCache &&
            [gFLEXingGlobalCacheBundleID isEqualToString:bundleID] &&
            [gFLEXingGlobalCacheCaseFingerprint isEqualToString:fingerprint]) {
            return;
        }
        gFLEXingGlobalCache = nil;
        gFLEXingGlobalCacheBundleID = nil;
        gFLEXingGlobalCacheCaseFingerprint = fingerprint;
    }
    FLEXingInvalidateCaseKnowledgeCache();
}

// 批次 2 新增：生命周期回调词表查询，纯分词匹配，不做任何打分。
+ (BOOL)selectorLooksLikeLifecycleCallback:(NSString *)selector {
    if (selector.length == 0) return NO;
    NSSet<NSString *> *tokens = FLEXingTokensInSelector(selector);
    for (NSString *token in tokens) {
        if ([FLEXingLifecycleTokens() containsObject:token]) return YES;
    }
    return NO;
}

+ (BOOL)selectorLooksLikeFinishOrSkip:(NSString *)selector {
    if (selector.length == 0) return NO;
    static NSSet<NSString *> *hints;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        hints = [NSSet setWithArray:@[
            @"finish", @"finished", @"didfinish", @"close", @"dismiss", @"skip",
            @"complete", @"completed", @"stop", @"end", @"cancel", @"timeup",
            @"countdownend", @"endcountdown", @"countdowncomplete", @"countdownfinish",
            @"skipad", @"closead", @"hidead",
        ]];
    });
    return [FLEXingTokensInSelector(selector) intersectsSet:hints];
}

+ (NSString *)suggestedBooleanLiteralForSelector:(NSString *)selector {
    if (selector.length == 0) return @"NO";
    NSString *lower = selector.lowercaseString;
    NSSet<NSString *> *tokens = FLEXingTokensInSelector(selector);
    // 明确的「无广告」命名：isAdFree / hasNoAds / withoutAd → 返回 YES。
    BOOL hasAdToken = [tokens containsObject:@"ad"] || [tokens containsObject:@"ads"];
    if (hasAdToken && ([tokens containsObject:@"no"] || [tokens containsObject:@"free"] ||
                       [tokens containsObject:@"without"])) {
        return @"YES";
    }
    // 否定词翻转语义：isAdNotShowing → YES（让「未展示」成立）；isAdNotHidden → NO。
    BOOL negated = [tokens containsObject:@"not"] || [tokens containsObject:@"never"] ||
                   [tokens containsObject:@"dont"] || [tokens containsObject:@"cannot"];
    // 隐藏/禁用/跳过语义优先：例如 shouldShowAdWhenHidden 返回 YES 更符合
    // 「让广告处于隐藏/关闭状态」的目标；常见 isAdShow / adHidden 都能命中。
    for (NSString *token in tokens) {
        if ([FLEXingBooleanHideTokens() containsObject:token]) {
            return negated ? @"NO" : @"YES";
        }
    }
    for (NSString *token in tokens) {
        if ([FLEXingBooleanShowTokens() containsObject:token]) {
            return negated ? @"YES" : @"NO";
        }
    }
    // 全小写 selector 无法按 camelCase 拆词时，用包含匹配兜底。
    if (tokens.count <= 1) {
        if ([lower containsString:@"adfree"] || [lower containsString:@"noad"] ||
            [lower containsString:@"withoutad"]) {
            return @"YES";
        }
        for (NSString *word in FLEXingBooleanHideSubstrings()) {
            if ([lower containsString:word]) return @"YES";
        }
        for (NSString *word in FLEXingBooleanShowSubstrings()) {
            if ([lower containsString:word]) return @"NO";
        }
    }
    // 默认 NO：isAd / hasAd 这类广告标记 getter 与未知 getter 一律取消/关闭。
    return @"NO";
}

+ (NSArray<FLEXingMethodCandidate *> *)rankCandidatesForGlobalClasses:(NSInteger)maxCount {
    return [self rankCandidatesForGlobalClasses:maxCount progress:nil cancelled:nil];
}

+ (NSArray<FLEXingMethodCandidate *> *)rankCandidatesForGlobalClasses:(NSInteger)maxCount
                                                             progress:(FLEXingGlobalScanProgress)progress
                                                            cancelled:(FLEXingGlobalScanShouldCancel)cancelled {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSArray<FLEXingMethodCandidate *> *cached = nil;
    @synchronized (self) {
        if (gFLEXingGlobalCache && [gFLEXingGlobalCacheBundleID isEqualToString:bundleID]) {
            cached = gFLEXingGlobalCache;
        }
    }
    if (!cached) {
        cached = [self _scanGlobalClassesWithProgress:progress cancelled:cancelled];
        @synchronized (self) {
            gFLEXingGlobalCache = cached;
            gFLEXingGlobalCacheBundleID = bundleID;
            if (gFLEXingGlobalCacheCaseFingerprint.length == 0) {
                gFLEXingGlobalCacheCaseFingerprint = FLEXingCaseLibraryFingerprint(bundleID);
            }
        }
    }
    if (maxCount > 0 && cached.count > (NSUInteger)maxCount) {
        return [cached subarrayWithRange:NSMakeRange(0, (NSUInteger)maxCount)];
    }
    return cached;
}

+ (NSString *)_groupTitleForImagePath:(NSString *)imagePath sdkName:(NSString *)sdkName {
    if (sdkName.length > 0) return @"广告 SDK";
    if ([imagePath rangeOfString:@"/Frameworks/"].location != NSNotFound) return @"内嵌 Framework";
    return @"主程序";
}

+ (NSArray<FLEXingMethodCandidate *> *)_scanGlobalClassesWithProgress:(FLEXingGlobalScanProgress)progress
                                                            cancelled:(FLEXingGlobalScanShouldCancel)cancelled {
    NSMutableArray<FLEXingMethodCandidate *> *candidates = [NSMutableArray array];
    NSMutableDictionary<NSString *, FLEXingMethodCandidate *> *byKey = [NSMutableDictionary dictionary];

    NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
    int classCount = objc_getClassList(NULL, 0);
    if (classCount <= 0) return @[];

    Class *classes = (Class *)malloc(sizeof(Class) * (NSUInteger)classCount);
    if (!classes) return @[];
    classCount = objc_getClassList(classes, classCount);

    for (int i = 0; i < classCount; i++) {
        if (cancelled && cancelled()) break;

        @autoreleasepool {
            Class cls = classes[i];
            if (!cls) continue;

            // 先按二进制路径过滤，再转字符串，减少无谓开销。
            const char *image = class_getImageName(cls);
            if (!image) continue;
            NSString *imagePath = [NSString stringWithUTF8String:image];
            if (bundlePath.length > 0 && ![imagePath hasPrefix:bundlePath]) continue;

            NSString *className = NSStringFromClass(cls);
            if (className.length == 0) continue;
            // 允许 _TtC 等 Swift 类；只排除 FLEX 自身。
            if ([className hasPrefix:@"FLEX"] || [className hasPrefix:@"FlexPatch"]) continue;
            if ([self _isSystemClass:cls]) continue;

            NSSet<NSString *> *classTokens = FLEXingTokensInSelector(className);
            NSString *classStrong = nil;
            NSString *classWeak = nil;
            for (NSString *token in classTokens) {
                if ([FLEXingRemoveTokens() containsObject:token]) { classStrong = token; break; }
                if (!classWeak && [FLEXingWeakRemoveTokens() containsObject:token]) classWeak = token;
            }

            // 类名无关时，只继续看 Manager/Config/Service 这类业务类。
            NSString *lowerClass = className.lowercaseString;
            BOOL businessClass = [lowerClass containsString:@"manager"] ||
                                 [lowerClass containsString:@"config"] ||
                                 [lowerClass containsString:@"service"] ||
                                 [lowerClass containsString:@"helper"] ||
                                 [lowerClass containsString:@"util"] ||
                                 [lowerClass containsString:@"center"] ||
                                 [lowerClass containsString:@"controller"] ||
                                 [lowerClass containsString:@"viewmodel"] ||
                                 [lowerClass containsString:@"model"];
            if (!classStrong && !classWeak && !businessClass) continue;

            NSString *sdkName = [FLEXingAdSDKPresets sdkNameForClassName:className];

            // 广告 SDK 类额外扫描父类（很多加载入口声明在基类里）。
            // 不能用 NSMutableArray 装 Class：容器会对类对象发送 retain，进而触发
            // 该类的 +initialize。部分 App 的 +initialize 会创建 UIKit 视图，而本方法
            // 运行在后台队列上，UIKit 的主队列断言会直接 SIGTRAP 闪退。
            // 这里改用 C 数组只保存指针，不产生任何消息发送。
            Class targets[4] = { cls, Nil, Nil, Nil };
            NSUInteger targetCount = 1;
            if (sdkName.length > 0) {
                Class superCls = class_getSuperclass(cls);
                NSInteger depth = 0;
                while (superCls && depth < 3 && targetCount < 4) {
                    targets[targetCount++] = superCls;
                    superCls = class_getSuperclass(superCls);
                    depth++;
                }
            }

            for (NSUInteger targetIndex = 0; targetIndex < targetCount; targetIndex++) {
                Class target = targets[targetIndex];
                NSString *targetName = NSStringFromClass(target);
                if (targetName.length == 0) continue;

                // 实例方法
                [self _collectGlobalCandidatesFromClass:target
                                              classMeta:NO
                                              className:targetName
                                              imagePath:imagePath
                                                sdkName:sdkName
                                            classStrong:classStrong
                                              classWeak:classWeak
                                          businessClass:businessClass
                                             candidates:candidates
                                                  byKey:byKey];
                // 类方法
                [self _collectGlobalCandidatesFromClass:target
                                              classMeta:YES
                                              className:targetName
                                              imagePath:imagePath
                                                sdkName:sdkName
                                            classStrong:classStrong
                                              classWeak:classWeak
                                          businessClass:businessClass
                                             candidates:candidates
                                                  byKey:byKey];
            }
        }

        // 进度回调需要拷贝一份候选快照给主线程，频率过高会拖慢扫描本身。
        // 每 1500 个类或最后一批才上报，UI 进度仍足够平滑。
        if (progress && (i % 1500 == 0 || i == classCount - 1)) {
            progress((NSUInteger)(i + 1), (NSUInteger)classCount, [candidates copy]);
        }
    }
    free(classes);

    [candidates sortUsingComparator:^NSComparisonResult(FLEXingMethodCandidate *a, FLEXingMethodCandidate *b) {
        if (a.score != b.score) return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
        // 同分时主程序优先，其次按类名 / 方法名稳定排序。
        NSInteger aGroup = [a.groupTitle isEqualToString:@"主程序"] ? 0 : 1;
        NSInteger bGroup = [b.groupTitle isEqualToString:@"主程序"] ? 0 : 1;
        if (aGroup != bGroup) return aGroup < bGroup ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult classResult = [a.className compare:b.className];
        if (classResult != NSOrderedSame) return classResult;
        return [a.selector compare:b.selector];
    }];
    return candidates;
}

+ (void)_collectGlobalCandidatesFromClass:(Class)target
                                classMeta:(BOOL)classMeta
                                className:(NSString *)className
                                imagePath:(NSString *)imagePath
                                  sdkName:(NSString *)sdkName
                              classStrong:(NSString *)classStrong
                                classWeak:(NSString *)classWeak
                            businessClass:(BOOL)businessClass
                               candidates:(NSMutableArray<FLEXingMethodCandidate *> *)candidates
                                    byKey:(NSMutableDictionary<NSString *, FLEXingMethodCandidate *> *)byKey {
    Class methodOwner = classMeta ? object_getClass(target) : target;
    if (!methodOwner) return;

    unsigned int methodCount = 0;
    Method *methods = class_copyMethodList(methodOwner, &methodCount);
    if (!methods) return;

    // 类级不变量只算一次。原实现在「每个方法」里都重复分词类名、查角色、
    // 读案例库索引、算 groupTitle —— 一个类几十个方法就是几十倍浪费，
    // 乘以几万个类正是全军深度扫描最耗时的地方。
    NSSet<NSString *> *ownerClassTokens = FLEXingTokensInSelector(className);
    FLEXingAdControlRole role = [FLEXingAdControlHeuristics roleForClassName:className];
    BOOL classAdRelated = [FLEXingAdControlHeuristics classNameLooksLikeAdRelated:className] ||
                          classStrong != nil || classWeak != nil || sdkName.length > 0;
    NSString *caseBundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSDictionary<NSString *, NSDictionary *> *caseIndex = FLEXingCaseKnowledgeForBundle(caseBundleID);
    NSString *lowerClassName = className.lowercaseString;
    NSString *classCaseKey = [NSString stringWithFormat:@"%@|*", lowerClassName];
    NSString *groupTitle = [self _groupTitleForImagePath:imagePath sdkName:sdkName];

    for (unsigned int j = 0; j < methodCount; j++) {
        Method method = methods[j];
        NSString *selector = NSStringFromSelector(method_getName(method));
        if (selector.length == 0) continue;

        NSString *lower = selector.lowercaseString;
        if ([FLEXingDangerSelectors() containsObject:lower]) continue;
        if ([lower hasPrefix:@"init"] || [lower hasPrefix:@"copy"] ||
            [lower hasPrefix:@"mutablecopy"] || [lower hasPrefix:@"_xct"]) {
            continue;
        }

        // 先用分词做低成本预筛，明显无关的方法就不构造 NSMethodSignature。
        NSSet<NSString *> *tokens = FLEXingTokensInSelector(selector);
        NSString *strongKeyword = nil;
        NSString *weakKeyword = nil;
        for (NSString *token in tokens) {
            if ([FLEXingRemoveTokens() containsObject:token]) {
                strongKeyword = token;
                break;
            }
            if (!weakKeyword && [FLEXingWeakRemoveTokens() containsObject:token]) {
                weakKeyword = token;
            }
        }
        NSString *removeKeyword = strongKeyword ?: weakKeyword;
        NSString *spaceKeyword = nil;
        for (NSString *token in tokens) {
            if ([FLEXingSpaceTokens() containsObject:token]) {
                spaceKeyword = token;
                break;
            }
        }
        if (!removeKeyword && !spaceKeyword && !classStrong && !classWeak &&
            !FLEXingSelectorIsAdValidityGetter(selector)) continue;

        const char *encoding = method_getTypeEncoding(method);
        if (!encoding) continue;
        NSMethodSignature *signature = FLEXingSafeMethodSignature(encoding);
        if (!signature) continue;

        NSUInteger parameterCount = signature.numberOfArguments >= 2
            ? signature.numberOfArguments - 2 : 0;
        if (parameterCount > 2) continue;

        FLEXingMethodReturnKind returnKind = FLEXingReturnKindForSignature(signature);
        if (returnKind == FLEXingMethodReturnKindStruct) continue;
        BOOL returnsNumber = (returnKind == FLEXingMethodReturnKindBoolean ||
                              returnKind == FLEXingMethodReturnKindInteger ||
                              returnKind == FLEXingMethodReturnKindFloating);

        BOOL containerHeuristic = NO;
        BOOL feedDataGetter = NO;
        if (!removeKeyword && !spaceKeyword && (classStrong || classWeak) &&
            returnKind == FLEXingMethodReturnKindObject) {
            for (NSString *token in tokens) {
                if ([FLEXingDataContainerTokens() containsObject:token]) {
                    removeKeyword = token;
                    containerHeuristic = YES;
                    if ([FLEXingFeedDataTokens() containsObject:token]) {
                        feedDataGetter = YES;
                    }
                    break;
                }
            }
        }

        BOOL adValidityGetter = parameterCount == 0 && FLEXingSelectorIsAdValidityGetter(selector);
        if (!removeKeyword && !spaceKeyword && !adValidityGetter) continue;
        if (FLEXingSelectorIsSetter(selector, parameterCount) && !removeKeyword) continue;

        BOOL weakRemove = removeKeyword != nil &&
            ([FLEXingWeakRemoveTokens() containsObject:removeKeyword] || containerHeuristic);

        BOOL adMarkerGetter = FLEXingSelectorIsAdMarkerGetter(selector);
        // 多维评分：方法语义 + 类语义/角色 + 行为签名 + 一致性约束 + 负向 + 案例库知识。
        // ownerClassTokens / role / classAdRelated / caseIndex / groupTitle 均复用类级结果。
        CGFloat score = 6;
        NSMutableArray<NSString *> *dimensions = [NSMutableArray array];

        if (removeKeyword) {
            if (weakRemove) {
                score += 9;
                [dimensions addObject:[NSString stringWithFormat:@"方法弱命中「%@」+9", removeKeyword]];
            } else {
                score += 22;
                [dimensions addObject:[NSString stringWithFormat:@"方法命中「%@」+22", removeKeyword]];
            }
        }
        if (spaceKeyword) {
            score += 14;
            [dimensions addObject:[NSString stringWithFormat:@"尺寸词「%@」+14", spaceKeyword]];
        }
        if (removeKeyword && spaceKeyword) {
            score += 6;
            [dimensions addObject:@"移除+尺寸组合 +6"];
        }

        if (classStrong) {
            score += 10;
            [dimensions addObject:@"类名强命中 +10"];
        } else if (classWeak) {
            score += 3;
            [dimensions addObject:@"类名弱命中 +3"];
        }
        if (businessClass) {
            score += 3;
            [dimensions addObject:@"业务类 +3"];
        }
        switch (role) {
            case FLEXingAdControlRoleManager:
                score += 8; [dimensions addObject:@"角色 Manager +8"]; break;
            case FLEXingAdControlRoleDataModel:
                score += 8; [dimensions addObject:@"角色 DataModel +8"]; break;
            case FLEXingAdControlRolePage:
                score += 6; [dimensions addObject:@"角色 Page +6"]; break;
            case FLEXingAdControlRoleAdView:
            case FLEXingAdControlRoleAdContainer:
                score += 5; [dimensions addObject:@"角色 AdView +5"]; break;
            default:
                break;
        }
        if (sdkName.length > 0) {
            score += 4;
            [dimensions addObject:[NSString stringWithFormat:@"SDK(%@) +4", sdkName]];
        }

        // 行为/签名比单纯命中词更能说明真实用途。
        if (adMarkerGetter) {
            score += 12;
            [dimensions addObject:@"广告标记 getter +12"];
        }
        if (adValidityGetter) {
            score += 16;
            [dimensions addObject:@"广告有效性判定 getter +16"];
        }
        if (feedDataGetter) {
            score += 12;
            [dimensions addObject:@"信息流数据 getter +12"];
        }
        if (returnsNumber && (removeKeyword || adMarkerGetter || adValidityGetter)) {
            score += 6;
            [dimensions addObject:@"数值返回 +6"];
        }
        if (parameterCount == 0) score += 2;
        if (classMeta) score += 2;

        // 一致性约束：避免「只命中一个词就给高分」。
        if (!classAdRelated && !businessClass) {
            score = MIN(score, 45);
            [dimensions addObject:@"类无广告/业务信号，上限 45"];
        }
        if (weakRemove && !classAdRelated) {
            score = MIN(score, 35);
            [dimensions addObject:@"仅弱移除词，上限 35"];
        }
        if (!removeKeyword && !spaceKeyword && !adValidityGetter) score = MIN(score, 30);

        if ([selector hasPrefix:@"_"]) {
            score -= 6;
            [dimensions addObject:@"下划线 -6"];
        }
        if ([lower containsString:@"layout"]) {
            score -= 15;
            [dimensions addObject:@"layout -15"];
        }

        // 案例库作为知识库：同 bundle 下验证通过的案例优先（索引已在类级建好）。
        NSString *exactCaseKey = [NSString stringWithFormat:@"%@|%@",
                                  lowerClassName, selector.lowercaseString];
        NSDictionary *caseHit = caseIndex[exactCaseKey] ?: caseIndex[classCaseKey];
        NSString *historyPurpose = nil;
        if (caseHit) {
            BOOL exact = [caseHit[@"exact"] boolValue];
            score += exact ? 18 : 5;
            [dimensions addObject:exact ? @"历史案例精确命中 +18" : @"同类历史案例 +5"];

            FLEXingAdCase *knownCase = caseHit[@"case"];
            if (exact && knownCase) {
                historyPurpose = [NSString stringWithFormat:@"历史案例已验证：%@（置信度 %ld）",
                                  FLEXingRuleActionDisplayName(knownCase.strategyAction),
                                  (long)knownCase.detectionConfidence];
            }
        }

        score = MAX(0, MIN(100, score));
        if (score < 20) continue;

        NSString *key = [NSString stringWithFormat:@"%@#%@%@",
                         className, classMeta ? @"+" : @"-", selector];
        if (byKey[key]) continue;

        NSMutableString *reason = [NSMutableString string];
        if (classMeta) [reason appendString:@"类方法 · "];
        if (classStrong) {
            [reason appendFormat:@"类名命中「%@」", classStrong];
        } else if (classWeak) {
            [reason appendFormat:@"类名命中「%@」", classWeak];
        } else {
            [reason appendString:@"业务类"];
        }
        if (removeKeyword) [reason appendFormat:@" · 方法命中「%@」", removeKeyword];
        if (spaceKeyword) [reason appendFormat:@" · 尺寸词「%@」", spaceKeyword];
        if (containerHeuristic) [reason appendString:@" · 容器 getter"];

        FLEXingMethodCandidate *candidate = [FLEXingMethodCandidate new];
        candidate.className = className;
        candidate.ownerClassName = className;
        candidate.selector = selector;
        candidate.typeEncoding = [NSString stringWithUTF8String:encoding] ?: @"";
        candidate.superclassDepth = 0;
        candidate.isClassMethod = classMeta;
        candidate.imagePath = imagePath;
        candidate.sdkName = sdkName;
        candidate.groupTitle = groupTitle;
        NSString *purpose = historyPurpose ?: FLEXingPurposeForCandidate(className, ownerClassTokens, tokens, role,
                                                        adMarkerGetter, feedDataGetter,
                                                        spaceKeyword != nil, removeKeyword != nil,
                                                        sdkName);
        if (!historyPurpose && adValidityGetter) {
            purpose = @"广告有效性判定；返回 NO 后 SDK / App 走无广告分支（开屏不再等倒计时）";
        }
        candidate.score = MAX(0, MIN(100, score));
        candidate.reasonText = reason;
        candidate.returnTypeName = FLEXingReturnKindName(returnKind);
        candidate.purposeText = purpose;
        candidate.riskText = FLEXingRiskForPurpose(purpose, role, classMeta);
        candidate.scoreBreakdown = [dimensions componentsJoinedByString:@" · "];

        NSMutableArray<NSString *> *matched = [NSMutableArray array];
        for (NSString *keyword in @[classStrong ?: @"", classWeak ?: @"",
                                    removeKeyword ?: @"", spaceKeyword ?: @""]) {
            if (keyword.length > 0 && ![matched containsObject:keyword]) {
                [matched addObject:keyword];
            }
        }
        candidate.matchedKeywords = matched;

        BOOL isSetter = FLEXingSelectorIsSetter(selector, parameterCount);
        BOOL settableBool = NO;
        if (isSetter && parameterCount == 1) {
            const char *argType = [signature getArgumentTypeAtIndex:2];
            char argChar = argType ? argType[0] : '\0';
            settableBool = (argChar == 'B' || argChar == 'c');
        }

        if (isSetter && settableBool &&
            returnKind == FLEXingMethodReturnKindVoid && removeKeyword) {
            BOOL hideIntent = NO;
            for (NSString *token in tokens) {
                if ([FLEXingHideIntentTokens() containsObject:token]) { hideIntent = YES; break; }
            }
            BOOL showIntent = NO;
            for (NSString *token in tokens) {
                if ([FLEXingShowIntentTokens() containsObject:token]) { showIntent = YES; break; }
            }
            BOOL forceValue = hideIntent ? YES : (showIntent ? NO : YES);

            candidate.suggestedAction = FLEXingRuleActionSetArgument;
            candidate.suggestedArgumentIndex = 1;
            candidate.suggestedValueType = FLEXingRuleValueTypeBoolean;
            candidate.suggestedValue = forceValue ? @"YES" : @"NO";
        } else if (parameterCount == 0 &&
                   returnKind == FLEXingMethodReturnKindBoolean &&
                   FLEXingSelectorIsAdMarkerGetter(selector)) {
            candidate.suggestedAction = FLEXingRuleActionReturnValue;
            candidate.suggestedValueType = FLEXingRuleValueTypeBoolean;
            candidate.suggestedValue = [FLEXingMethodAnalyzer suggestedBooleanLiteralForSelector:selector];
            candidate.reasonText = [NSString stringWithFormat:
                @"%@ · 广告标记 getter：返回 %@ 后该条不再被识别为广告",
                candidate.reasonText, candidate.suggestedValue];
        } else if (feedDataGetter) {
            candidate.suggestedAction = FLEXingRuleActionFilterAdItems;
            candidate.suggestedValueType = FLEXingRuleValueTypeVoid;
            candidate.reasonText = [NSString stringWithFormat:
                @"%@ · 列表数据 getter：过滤 isAd/adType 条目，行数同步减少",
                candidate.reasonText];
        } else if (returnsNumber) {
            candidate.suggestedAction = FLEXingRuleActionReturnValue;
            if (returnKind == FLEXingMethodReturnKindBoolean) {
                candidate.suggestedValueType = FLEXingRuleValueTypeBoolean;
                candidate.suggestedValue = [FLEXingMethodAnalyzer suggestedBooleanLiteralForSelector:selector];
                candidate.reasonText = [NSString stringWithFormat:
                    @"%@ · 方法名语义建议返回值 %@",
                    candidate.reasonText, candidate.suggestedValue];
            } else {
                candidate.suggestedValue = @"0";
                if (returnKind == FLEXingMethodReturnKindFloating) {
                    candidate.suggestedValueType = FLEXingRuleValueTypeFloating;
                } else {
                    candidate.suggestedValueType = FLEXingRuleValueTypeInteger;
                }
            }
        } else {
            candidate.suggestedAction = FLEXingRuleActionSkip;
            candidate.suggestedValueType = FLEXingRuleValueTypeVoid;
        }

        byKey[key] = candidate;
        [candidates addObject:candidate];
    }
    free(methods);
}

@end
