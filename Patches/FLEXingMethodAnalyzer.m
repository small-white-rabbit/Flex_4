//
//  FLEXingMethodAnalyzer.m
//  FlexPatch — METHODS 智能分析
//

#import "FLEXingMethodAnalyzer.h"
#import "FLEXingAdSDKPresets.h"
#import <objc/runtime.h>
#include <string.h>

// 全局类扫描结果缓存（按进程 + bundleID）。
static NSArray<FLEXingMethodCandidate *> *gFLEXingGlobalCache;
static NSString *gFLEXingGlobalCacheBundleID;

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
static NSSet<NSString *> *FLEXingTokensInSelector(NSString *selector) {
    NSMutableString *spaced = [NSMutableString stringWithCapacity:selector.length * 2];
    NSCharacterSet *uppercase = [NSCharacterSet uppercaseLetterCharacterSet];
    NSCharacterSet *lowercase = [NSCharacterSet lowercaseLetterCharacterSet];

    for (NSUInteger i = 0; i < selector.length; i++) {
        unichar ch = [selector characterAtIndex:i];
        if (i > 0 && [uppercase characterIsMember:ch]) {
            unichar prev = [selector characterAtIndex:i - 1];
            BOOL prevIsLowerOrDigit = [lowercase characterIsMember:prev] ||
                                      (prev >= '0' && prev <= '9');
            BOOL nextIsLower = (i + 1 < selector.length) &&
                               [lowercase characterIsMember:[selector characterAtIndex:i + 1]];
            if (prevIsLowerOrDigit || ([uppercase characterIsMember:prev] && nextIsLower)) {
                [spaced appendString:@" "];
            }
        }
        [spaced appendFormat:@"%C", ch];
    }

    NSArray<NSString *> *parts = [[spaced lowercaseString]
        componentsSeparatedByCharactersInSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]];
    NSMutableSet<NSString *> *tokens = [NSMutableSet set];
    for (NSString *part in parts) {
        if (part.length > 0) [tokens addObject:part];
    }
    return tokens;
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
    @try {
        return [NSMethodSignature signatureWithObjCTypes:encoding];
    } @catch (NSException *exception) {
        return nil;
    }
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
                candidate.suggestedValue = forceValue ? @"1" : @"0";
                candidate.reasonText = [NSString stringWithFormat:
                    @"命中开关词「%@」：把参数改为 %@ 可关闭该模块 · 返回 void",
                    removeKeyword, forceValue ? @"YES" : @"NO"];
            } else if (parameterCount == 0 &&
                       returnKind == FLEXingMethodReturnKindBoolean &&
                       FLEXingSelectorIsAdMarkerGetter(selector)) {
                candidate.suggestedAction = FLEXingRuleActionReturnValue;
                candidate.suggestedValueType = FLEXingRuleValueTypeBoolean;
                candidate.suggestedValue = @"0";
                candidate.reasonText = [NSString stringWithFormat:
                    @"广告标记 getter「%@」：返回 NO 后该条目不再被识别为广告", selector];
            } else if (feedDataGetter) {
                candidate.suggestedAction = FLEXingRuleActionFilterAdItems;
                candidate.suggestedValueType = FLEXingRuleValueTypeVoid;
                candidate.reasonText = [NSString stringWithFormat:
                    @"列表数据 getter「%@」：过滤 isAd/adType 条目，行数同步减少，不产生空行",
                    removeKeyword];
            } else if (returnsNumber) {
                candidate.suggestedAction = FLEXingRuleActionReturnValue;
                candidate.suggestedValue = @"0";
                if (returnKind == FLEXingMethodReturnKindBoolean) {
                    candidate.suggestedValueType = FLEXingRuleValueTypeBoolean;
                } else if (returnKind == FLEXingMethodReturnKindFloating) {
                    candidate.suggestedValueType = FLEXingRuleValueTypeFloating;
                } else {
                    candidate.suggestedValueType = FLEXingRuleValueTypeInteger;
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

+ (void)invalidateGlobalClassCache {
    @synchronized (self) {
        gFLEXingGlobalCache = nil;
        gFLEXingGlobalCacheBundleID = nil;
    }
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

        if (progress && (i % 500 == 0 || i == classCount - 1)) {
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
        if (!removeKeyword && !spaceKeyword && !classStrong && !classWeak) continue;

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

        if (!removeKeyword && !spaceKeyword) continue;
        if (FLEXingSelectorIsSetter(selector, parameterCount) && !removeKeyword) continue;

        BOOL weakRemove = removeKeyword != nil &&
            ([FLEXingWeakRemoveTokens() containsObject:removeKeyword] || containerHeuristic);

        CGFloat score = 10;
        if (removeKeyword) score += weakRemove ? 20 : 38;
        if (spaceKeyword) score += 28;
        if (removeKeyword && spaceKeyword) score = MAX(score, 60);
        if (classStrong) score += 18;
        else if (classWeak || businessClass) score += 8;
        if (returnsNumber) score += 10;
        if (parameterCount == 0) score += 3;
        if ([selector hasPrefix:@"_"]) score -= 10;
        if ([lower containsString:@"layout"]) score -= 20;
        if (classMeta) score += 4;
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
        candidate.groupTitle = [self _groupTitleForImagePath:imagePath sdkName:sdkName];
        candidate.score = MAX(0, MIN(95, score));
        candidate.reasonText = reason;
        candidate.returnTypeName = FLEXingReturnKindName(returnKind);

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
            candidate.suggestedValue = forceValue ? @"1" : @"0";
        } else if (parameterCount == 0 &&
                   returnKind == FLEXingMethodReturnKindBoolean &&
                   FLEXingSelectorIsAdMarkerGetter(selector)) {
            candidate.suggestedAction = FLEXingRuleActionReturnValue;
            candidate.suggestedValueType = FLEXingRuleValueTypeBoolean;
            candidate.suggestedValue = @"0";
            candidate.reasonText = [NSString stringWithFormat:
                @"%@ · 广告标记 getter：返回 NO 后该条不再被识别为广告",
                candidate.reasonText];
        } else if (feedDataGetter) {
            candidate.suggestedAction = FLEXingRuleActionFilterAdItems;
            candidate.suggestedValueType = FLEXingRuleValueTypeVoid;
            candidate.reasonText = [NSString stringWithFormat:
                @"%@ · 列表数据 getter：过滤 isAd/adType 条目，行数同步减少",
                candidate.reasonText];
        } else if (returnsNumber) {
            candidate.suggestedAction = FLEXingRuleActionReturnValue;
            candidate.suggestedValue = @"0";
            if (returnKind == FLEXingMethodReturnKindBoolean) {
                candidate.suggestedValueType = FLEXingRuleValueTypeBoolean;
            } else if (returnKind == FLEXingMethodReturnKindFloating) {
                candidate.suggestedValueType = FLEXingRuleValueTypeFloating;
            } else {
                candidate.suggestedValueType = FLEXingRuleValueTypeInteger;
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
