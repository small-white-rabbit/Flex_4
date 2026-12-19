//
//  FLEXingAdMemory.m
//  FlexPatch
//

#import "FLEXingAdMemory.h"
#import "FLEXingAppConfig.h"
#import "FLEXingConfig.h"
#import <objc/runtime.h>
#import <stdint.h>

NSString * const FLEXingAdMemoryFileName =
    @"com.github.devnoname120.flexing.admemory.plist";
static NSString * const FLEXingAdMemoryPublicFileName =
    @"com.github.devnoname120.flexing.adlibrary.plist";

static NSString * const kAdMemoryAdsKey     = @"ads";      // className -> {n, src, ts}
static NSString * const kAdMemoryNotKey     = @"not";      // className -> 判定时刻
static NSString * const kAdMemoryExportsKey = @"exports";  // selector -> 命中次数
static NSString * const kAdMemoryTimeKey    = @"ts";
static NSString * const kAdMemoryPublicClassesKey = @"classes";

// 沿父链找族根的上限。Swift 模块里的广告族通常 3~6 层，12 层足够且不会走到 NSObject。
static const NSInteger kAdMemoryMaxSuperDepth = 12;

// 答案表的失效凭证。初值 1（0 保留给「尚未初始化」），只增不回绕。
// 用 __sync 内建保持与 F6 保护计数一致的风格：读是无锁原子操作，
// 答案表命中时每个列表元素都要读一次，不能在这里加锁。
static volatile uint64_t gAdMemoryGeneration = 1;

uint64_t FLEXingAdMemoryGeneration(void) {
    return __sync_fetch_and_add(&gAdMemoryGeneration, 0);
}

static NSLock *FLEXingAdMemoryLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSMutableDictionary<NSString *, NSSet<NSString *> *> *FLEXingAdMemoryAdSets(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

static NSMutableDictionary<NSString *, NSSet<NSString *> *> *FLEXingAdMemoryNotSets(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

static NSMutableDictionary<NSString *, NSNumber *> *FLEXingAdMemoryVerdicts(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

/// bundleID -> 该 App 容器根目录（管理 App 专用，按容器元数据里的
/// MCMMetadataIdentifier 精确匹配）。找不到时返回 nil。
// 公共库判定集合缓存：每个进程只从共享文件读一次；本地写入 / 管理 App 同步后失效。
static NSSet<NSString *> *gAdMemoryPublicSet = nil;
static BOOL gAdMemoryPublicLoaded = NO;

static NSMutableDictionary<NSString *, NSString *> *FLEXingAdMemoryContainers(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

#pragma mark - 路径

static NSString *FLEXingAdMemoryOwnPath(void) {
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                             NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return nil;
    return [[library stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:FLEXingAdMemoryFileName];
}

static NSArray<NSString *> *FLEXingAdMemoryPaths(void) {
    return FLEXingAppContainerPreferencePaths(FLEXingAdMemoryFileName) ?: @[];
}

/// 容器根目录里那份元数据 plist 的 identifier 就是 bundleID。
static NSString *FLEXingAdMemoryBundleIDForContainer(NSString *container) {
    if (container.length == 0) return nil;
    NSString *meta = [container stringByAppendingPathComponent:
                      @".com.apple.mobile_container_manager.metadata.plist"];
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:meta];
    if (![dict isKindOfClass:NSDictionary.class]) return nil;
    id identifier = dict[@"MCMMetadataIdentifier"];
    return [identifier isKindOfClass:NSString.class] ? identifier : nil;
}

/// 管理 App 要写别的 App 的白名单，必须落到那个 App 自己的容器里
/// （注入进程读不到共享 Preferences，只读得到自己容器）。
static NSString *FLEXingAdMemoryPathForBundle(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
#ifdef FLEXING_MANAGER_APP
    [FLEXingAdMemoryLock() lock];
    NSString *cached = FLEXingAdMemoryContainers()[bundleIdentifier];
    [FLEXingAdMemoryLock() unlock];
    if (cached.length > 0) {
        return [[cached stringByAppendingPathComponent:@"Library/Preferences"]
                stringByAppendingPathComponent:FLEXingAdMemoryFileName];
    }
    for (NSString *path in FLEXingAdMemoryPaths()) {
        NSString *container = [[path stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
        NSString *identifier = FLEXingAdMemoryBundleIDForContainer(container);
        if (identifier.length == 0) continue;
        [FLEXingAdMemoryLock() lock];
        FLEXingAdMemoryContainers()[identifier] = container;
        [FLEXingAdMemoryLock() unlock];
        if ([identifier isEqualToString:bundleIdentifier]) {
            return path;
        }
    }
    return nil;
#else
    return nil;
#endif
}

#pragma mark - 读写

static NSDictionary *_Nullable FLEXingAdMemoryRecordAtPath(NSString *path,
                                                          NSString *bundleIdentifier) {
    if (path.length == 0) return nil;
    NSDictionary *all = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![all isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *record = all[bundleIdentifier];
    return [record isKindOfClass:NSDictionary.class] ? record : nil;
}

/// 合并所有容器里这个 App 的记录：确认项取命中次数最大的一份，
/// 白名单取最新的判定，出口取次数和。App 重装换容器 UUID 时旧记录不会覆盖新记录。
static NSDictionary *FLEXingAdMemoryMergedRecord(NSString *bundleIdentifier) {
    NSMutableDictionary<NSString *, NSMutableDictionary *> *ads = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *not = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *exports = [NSMutableDictionary dictionary];

    for (NSString *path in FLEXingAdMemoryPaths()) {
        NSDictionary *record = FLEXingAdMemoryRecordAtPath(path, bundleIdentifier);
        if (!record) continue;

        NSDictionary *recordAds = record[kAdMemoryAdsKey];
        if ([recordAds isKindOfClass:NSDictionary.class]) {
            for (NSString *name in recordAds) {
                NSDictionary *entry = recordAds[name];
                if (![entry isKindOfClass:NSDictionary.class]) continue;
                NSMutableDictionary *merged = ads[name] ?: [NSMutableDictionary dictionary];
                NSInteger oldCount = [merged[@"n"] integerValue];
                NSInteger newCount = [entry[@"n"] integerValue];
                if (!merged[@"src"] || newCount > oldCount) {
                    merged[@"src"] = entry[@"src"] ?: @"";
                }
                merged[@"n"] = @(MAX(oldCount, newCount));
                id ts = entry[kAdMemoryTimeKey];
                if (!merged[kAdMemoryTimeKey] ||
                    ([ts respondsToSelector:@selector(doubleValue)] &&
                     [ts doubleValue] > [merged[kAdMemoryTimeKey] doubleValue])) {
                    merged[kAdMemoryTimeKey] = ts ?: @0;
                }
                ads[name] = merged;
            }
        }

        NSDictionary *recordNot = record[kAdMemoryNotKey];
        if ([recordNot isKindOfClass:NSDictionary.class]) {
            for (NSString *name in recordNot) {
                id ts = recordNot[name];
                double value = [ts respondsToSelector:@selector(doubleValue)] ? [ts doubleValue] : 0;
                // 0 表示「早年版本写下的排除」，仍然有效（白名单只会被用户主动撤销）。
                if ([not[name] doubleValue] >= value) continue;
                not[name] = @(value);
            }
        }

        NSDictionary *recordExports = record[kAdMemoryExportsKey];
        if ([recordExports isKindOfClass:NSDictionary.class]) {
            for (NSString *selector in recordExports) {
                exports[selector] = @([exports[selector] integerValue] +
                                      [recordExports[selector] integerValue]);
            }
        }
    }
    return @{ kAdMemoryAdsKey: ads, kAdMemoryNotKey: not, kAdMemoryExportsKey: exports };
}

static void FLEXingAdMemoryInvalidate(NSString *bundleIdentifier) {
    [FLEXingAdMemoryLock() lock];
    [FLEXingAdMemoryAdSets() removeObjectForKey:bundleIdentifier];
    [FLEXingAdMemoryNotSets() removeObjectForKey:bundleIdentifier];
    [FLEXingAdMemoryVerdicts() removeAllObjects];
    gAdMemoryPublicLoaded = NO;
    // 记忆变了下所有的「答案表」都要重算：尤其是新确认的族根，
    // 它能让此前判过 NO 的子类靠父链翻成 YES。少了这一步就是「越用越固化」。
    __sync_fetch_and_add(&gAdMemoryGeneration, 1);
    [FLEXingAdMemoryLock() unlock];
}

static BOOL FLEXingAdMemoryWrite(NSString *bundleIdentifier, NSDictionary *record) {
    NSString *path = FLEXingAdMemoryPathForBundle(bundleIdentifier) ?: FLEXingAdMemoryOwnPath();
    if (path.length == 0) return NO;

    NSString *directory = [path stringByDeletingLastPathComponent];
    NSFileManager *manager = NSFileManager.defaultManager;
    [manager createDirectoryAtPath:directory withIntermediateDirectories:YES
                        attributes:nil error:nil];

    NSMutableDictionary *all = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy];
    if (![all isKindOfClass:NSMutableDictionary.class]) all = [NSMutableDictionary dictionary];
    all[bundleIdentifier] = record;
    if (![all writeToFile:path atomically:YES]) return NO;

    // 注入进程常以 root 运行，默认权限会让管理 App 读不到；与规则镜像同一套处理。
    [manager setAttributes:@{NSFilePosixPermissions: @(0644)} ofItemAtPath:path error:nil];
    [manager setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:directory error:nil];
    return YES;
}

#pragma mark - 集合缓存

static NSSet<NSString *> *FLEXingAdMemoryAdSet(NSString *bundleIdentifier) {
    [FLEXingAdMemoryLock() lock];
    NSSet *cached = FLEXingAdMemoryAdSets()[bundleIdentifier];
    [FLEXingAdMemoryLock() unlock];
    if (cached) return cached;

    NSDictionary *merged = FLEXingAdMemoryMergedRecord(bundleIdentifier);
    NSDictionary *ads = merged[kAdMemoryAdsKey];
    NSSet *set = [NSSet setWithArray:ads.allKeys ?: @[]];
    [FLEXingAdMemoryLock() lock];
    FLEXingAdMemoryAdSets()[bundleIdentifier] = set;
    [FLEXingAdMemoryLock() unlock];
    return set;
}

static NSSet<NSString *> *FLEXingAdMemoryNotSet(NSString *bundleIdentifier) {
    [FLEXingAdMemoryLock() lock];
    NSSet *cached = FLEXingAdMemoryNotSets()[bundleIdentifier];
    [FLEXingAdMemoryLock() unlock];
    if (cached) return cached;

    NSDictionary *merged = FLEXingAdMemoryMergedRecord(bundleIdentifier);
    NSDictionary *not = merged[kAdMemoryNotKey];
    NSSet *set = [NSSet setWithArray:not.allKeys ?: @[]];
    [FLEXingAdMemoryLock() lock];
    FLEXingAdMemoryNotSets()[bundleIdentifier] = set;
    [FLEXingAdMemoryLock() unlock];
    return set;
}

#pragma mark - 公共资料库

NSString *FLEXingAdMemoryPublicLibraryPath(void) {
    NSString *prefsDir = [FLEXingPreferencesPath() stringByDeletingLastPathComponent];
    if (prefsDir.length == 0) return @"";
    return [prefsDir stringByAppendingPathComponent:FLEXingAdMemoryPublicFileName];
}

/// 强标识类才进公共库：跨 App 共享 class 名最怕重名误伤，所以只收
/// ① Swift 模块限定名（含 "."）；② 已知广告 SDK 类前缀；③ 数据层类名硬证据。
/// 短通用名（AdView / AdCell 等）只留本 App 记忆，不跨 App 生效。
static BOOL FLEXingAdMemoryNameIsStrongIdentity(NSString *className, NSString *source) {
    if (className.length == 0) return NO;
    if ([className containsString:@"."]) return YES;
    if ([source isEqualToString:@"name"]) return YES;
    static NSArray<NSString *> *prefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[@"GAD", @"BU", @"PAG", @"CSJ", @"GDT", @"QAD", @"Qad", @"TGGDT",
                     @"KSAd", @"KSSplash", @"KSFeedAd", @"KSInterstitial", @"KSRewardedVideo",
                     @"KSRewardVideo", @"KSNativeExpress", @"KSFullscreen", @"KSDrawAd",
                     @"KSNativeAd", @"KSBannerAd", @"BaiduMob", @"BDM", @"BDNCAdvertise",
                     @"BDNCSplashAdvertise", @"BDNCUIAdvertises", @"BDNCBUSplashAdvertise",
                     @"BDNCPrologueAdvertise", @"BDNCMobileLeavesAdvertise", @"BDNCLastAdvertise",
                     @"BDSplashAdapter", @"BDNativeAdapter", @"BDInterstitialAdapter",
                     @"BDRewardVideoAdapter", @"BDFullVideoAdapter", @"BDSplashAdLoader",
                     @"BDAdLoader", @"ALSdk", @"MAAd", @"MAInterstitial", @"MARewarded",
                     @"MAAdView", @"ALInterstitial", @"ALIncentivized", @"MTG", @"Sigmob",
                     @"WindAd", @"WindSplash", @"WindReward", @"WindInterstitial", @"WindNative",
                     @"WindIntersititial", @"SMAd", @"UnityAds", @"UADS", @"IronSource",
                     @"ISInterstitial", @"ISRewardedVideo", @"ISBanner", @"ISNativeAd",
                     @"CHB", @"Chartboost", @"IMInterstitial", @"IMBanner", @"IMNative",
                     @"InMobi", @"Vungle", @"ATInterstitial", @"ATRewarded", @"ATBanner",
                     @"ATNative", @"ATAdManager", @"ABU", @"GMSplash", @"GMNativeExpress",
                     @"GMReward", @"GMInterstitial", @"GMNativeAd", @"GMBannerAd",
                     @"PPS", @"HwAds", @"MiAd", @"QMAd", @"QXMAd", @"QMAppAd", @"HCAD"];
    });
    for (NSString *prefix in prefixes) {
        if ([className hasPrefix:prefix]) return YES;
    }
    return NO;
}

static NSSet<NSString *> *FLEXingAdMemoryPublicAdSet(void) {
    [FLEXingAdMemoryLock() lock];
    if (gAdMemoryPublicLoaded) {
        NSSet<NSString *> *cached = gAdMemoryPublicSet ?: [NSSet set];
        [FLEXingAdMemoryLock() unlock];
        return cached;
    }
    [FLEXingAdMemoryLock() unlock];

    NSMutableSet<NSString *> *set = [NSMutableSet set];
    NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:FLEXingAdMemoryPublicLibraryPath()];
    NSDictionary *classes = [root isKindOfClass:NSDictionary.class] ? root[kAdMemoryPublicClassesKey] : nil;
    if ([classes isKindOfClass:NSDictionary.class]) {
        for (NSString *name in classes) {
            if ([name isKindOfClass:NSString.class]) [set addObject:name];
        }
    }
    NSSet<NSString *> *frozen = [set copy];
    [FLEXingAdMemoryLock() lock];
    gAdMemoryPublicSet = frozen;
    gAdMemoryPublicLoaded = YES;
    [FLEXingAdMemoryLock() unlock];
    return frozen;
}

NSDictionary<NSString *, NSDictionary *> *FLEXingAdMemoryPublicClasses(void) {
    NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:FLEXingAdMemoryPublicLibraryPath()];
    NSDictionary *classes = [root isKindOfClass:NSDictionary.class] ? root[kAdMemoryPublicClassesKey] : nil;
    return [classes isKindOfClass:NSDictionary.class] ? classes : @{};
}

BOOL FLEXingAdMemorySyncPublicLibrary(void) {
#ifdef FLEXING_MANAGER_APP
    NSMutableDictionary<NSString *, NSMutableDictionary *> *merged = [NSMutableDictionary dictionary];
    for (NSString *path in FLEXingAdMemoryPaths()) {
        NSDictionary *all = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![all isKindOfClass:NSDictionary.class]) continue;
        for (NSString *bundleID in all) {
            if (![bundleID isKindOfClass:NSString.class]) continue;
            NSDictionary *record = all[bundleID];
            if (![record isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *ads = record[kAdMemoryAdsKey];
            if (![ads isKindOfClass:NSDictionary.class]) continue;
            for (NSString *className in ads) {
                if (![className isKindOfClass:NSString.class]) continue;
                NSDictionary *entry = ads[className];
                if (![entry isKindOfClass:NSDictionary.class]) continue;
                NSString *src = [entry[@"src"] isKindOfClass:NSString.class] ? entry[@"src"] : @"";
                if (!FLEXingAdMemoryNameIsStrongIdentity(className, src)) continue;
                NSMutableDictionary *m = merged[className] ?: [NSMutableDictionary dictionary];
                NSInteger oldCount = [m[@"n"] integerValue];
                NSInteger newCount = [entry[@"n"] integerValue];
                if (!m[@"src"] || newCount > oldCount) m[@"src"] = src;
                m[@"n"] = @(MAX(oldCount, newCount));
                id ts = entry[kAdMemoryTimeKey];
                if (!m[kAdMemoryTimeKey] ||
                    ([ts respondsToSelector:@selector(doubleValue)] &&
                     [ts doubleValue] > [m[kAdMemoryTimeKey] doubleValue])) {
                    m[kAdMemoryTimeKey] = ts ?: @0;
                }
                merged[className] = m;
            }
        }
    }
    NSString *publicPath = FLEXingAdMemoryPublicLibraryPath();
    if (publicPath.length == 0) return NO;
    NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:publicPath];
    NSDictionary *existingClasses = [existing isKindOfClass:NSDictionary.class]
        ? existing[kAdMemoryPublicClassesKey] : nil;
    if ([existingClasses isKindOfClass:NSDictionary.class] &&
        [existingClasses isEqualToDictionary:merged]) {
        return NO;   // 没有变化，不重复写盘
    }
    NSString *directory = [publicPath stringByDeletingLastPathComponent];
    NSFileManager *manager = NSFileManager.defaultManager;
    [manager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    NSDictionary *payload = @{
        @"version": @1,
        @"updated": @([NSDate date].timeIntervalSince1970),
        kAdMemoryPublicClassesKey: merged,
    };
    BOOL ok = [payload writeToFile:publicPath atomically:YES];
    if (ok) {
        [manager setAttributes:@{NSFilePosixPermissions: @(0644)} ofItemAtPath:publicPath error:nil];
        FLEXingAdMemoryInvalidate(@"");
    }
    return ok;
#else
    return NO;
#endif
}

#pragma mark - 判定

/// 精确 + 沿父链（族根）判定。白名单在任何一层命中都直接否决：
/// 用户说过「这不是广告」的类，不能被族根的旧结论盖回去。
static BOOL FLEXingAdMemoryVerdict(NSString *bundleIdentifier, NSString *className) {
    if (bundleIdentifier.length == 0 || className.length == 0) return NO;

    NSSet *ads = FLEXingAdMemoryAdSet(bundleIdentifier);
    NSSet *not = FLEXingAdMemoryNotSet(bundleIdentifier);
    NSSet *publicAds = FLEXingAdMemoryPublicAdSet();
    if (ads.count == 0 && not.count == 0 && publicAds.count == 0) return NO;

    // 缓存键只用类名：本进程只服务一个 App，invalidate 时整表清空，
    // 不必每次判都拼一次 bundleID 字符串（列表刷新会走很多次）。
    NSString *cacheKey = className;
    [FLEXingAdMemoryLock() lock];
    NSNumber *cached = FLEXingAdMemoryVerdicts()[cacheKey];
    [FLEXingAdMemoryLock() unlock];
    if (cached) return cached.boolValue;

    // 白名单优先级最高：自身或任一祖先被判「这不是广告」都直接否决，
    // 公共库里别的 App 学到的确认项也不能盖过本 App 的白名单。
    BOOL verdict = NO;
    if (![not containsObject:className]) {
        BOOL whitelistedByAncestor = NO;
        BOOL coveredByAncestor = NO;
        Class cls = NSClassFromString(className);
        NSInteger guard = 0;
        while (cls && guard++ < kAdMemoryMaxSuperDepth) {
            cls = class_getSuperclass(cls);
            if (!cls || cls == [NSObject class]) break;
            NSString *superName = NSStringFromClass(cls);
            if (superName.length == 0) break;
            if ([not containsObject:superName]) { whitelistedByAncestor = YES; break; }
            if ([ads containsObject:superName] || [publicAds containsObject:superName]) {
                coveredByAncestor = YES;
                break;
            }
        }
        if (!whitelistedByAncestor &&
            ([ads containsObject:className] || [publicAds containsObject:className] ||
             coveredByAncestor)) {
            verdict = YES;
        }
    }

    [FLEXingAdMemoryLock() lock];
    FLEXingAdMemoryVerdicts()[cacheKey] = @(verdict);
    [FLEXingAdMemoryLock() unlock];
    return verdict;
}

BOOL FLEXingAdMemoryIsKnownAdClass(NSString *bundleIdentifier, NSString *className) {
    return FLEXingAdMemoryVerdict(bundleIdentifier, className);
}

BOOL FLEXingAdMemoryIsRejectedClass(NSString *bundleIdentifier, NSString *className) {
    if (bundleIdentifier.length == 0 || className.length == 0) return NO;
    return [FLEXingAdMemoryNotSet(bundleIdentifier) containsObject:className];
}

#pragma mark - 写入

BOOL FLEXingAdMemoryConfirmClass(NSString *bundleIdentifier,
                                 NSString *className,
                                 NSString *source) {
    if (bundleIdentifier.length == 0 || className.length == 0) return NO;
    // 用户明确排除过的类不再自动学习，否则白名单会被自己的命中反复推翻。
    if (FLEXingAdMemoryIsRejectedClass(bundleIdentifier, className)) return NO;
    // 已经在集合里：只需累加计数供诊断，不值得每次都落盘（列表刷新会很频繁）。
    if ([FLEXingAdMemoryAdSet(bundleIdentifier) containsObject:className]) {
        // 但族根命中时要把它自己也记进来：下次换样式子类时靠父链也能命中。
        return YES;
    }

    NSMutableDictionary *record = [FLEXingAdMemoryMergedRecord(bundleIdentifier) mutableCopy];
    NSMutableDictionary *ads = [record[kAdMemoryAdsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *entry = [ads[className] mutableCopy] ?: [NSMutableDictionary dictionary];
    entry[@"n"] = @([entry[@"n"] integerValue] + 1);
    entry[@"src"] = source.length > 0 ? source : @"name";
    entry[kAdMemoryTimeKey] = @([NSDate date].timeIntervalSince1970);
    ads[className] = entry;
    record[kAdMemoryAdsKey] = ads;

    BOOL ok = FLEXingAdMemoryWrite(bundleIdentifier, record);
    if (ok) FLEXingAdMemoryInvalidate(bundleIdentifier);
    return ok;
}

BOOL FLEXingAdMemoryRejectClass(NSString *bundleIdentifier, NSString *className) {
    if (bundleIdentifier.length == 0 || className.length == 0) return NO;

    NSMutableDictionary *record = [FLEXingAdMemoryMergedRecord(bundleIdentifier) mutableCopy];
    NSMutableDictionary *not = [record[kAdMemoryNotKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    not[className] = @([NSDate date].timeIntervalSince1970);
    record[kAdMemoryNotKey] = not;

    // 白名单优先于确认：同时清掉确认项，避免两份记录互相打架。
    NSMutableDictionary *ads = [record[kAdMemoryAdsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    [ads removeObjectForKey:className];
    record[kAdMemoryAdsKey] = ads;

    BOOL ok = FLEXingAdMemoryWrite(bundleIdentifier, record);
    if (ok) FLEXingAdMemoryInvalidate(bundleIdentifier);
    return ok;
}

BOOL FLEXingAdMemoryUnrejectClass(NSString *bundleIdentifier, NSString *className) {
    if (bundleIdentifier.length == 0 || className.length == 0) return NO;
    NSMutableDictionary *record = [FLEXingAdMemoryMergedRecord(bundleIdentifier) mutableCopy];
    NSMutableDictionary *not = [record[kAdMemoryNotKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (!not[className]) return YES;
    [not removeObjectForKey:className];
    record[kAdMemoryNotKey] = not;
    BOOL ok = FLEXingAdMemoryWrite(bundleIdentifier, record);
    if (ok) FLEXingAdMemoryInvalidate(bundleIdentifier);
    return ok;
}

BOOL FLEXingAdMemoryForgetClass(NSString *bundleIdentifier, NSString *className) {
    if (bundleIdentifier.length == 0 || className.length == 0) return NO;
    NSDictionary *merged = FLEXingAdMemoryMergedRecord(bundleIdentifier);
    NSDictionary *ads = merged[kAdMemoryAdsKey];
    if (![ads isKindOfClass:NSDictionary.class] || !ads[className]) return YES;

    NSMutableDictionary *record = [merged mutableCopy];
    NSMutableDictionary *nextAds = [ads mutableCopy];
    [nextAds removeObjectForKey:className];
    record[kAdMemoryAdsKey] = nextAds;
    BOOL ok = FLEXingAdMemoryWrite(bundleIdentifier, record);
    if (ok) FLEXingAdMemoryInvalidate(bundleIdentifier);
    return ok;
}

BOOL FLEXingAdMemoryNoteExportSelector(NSString *bundleIdentifier, NSString *selector) {
    if (bundleIdentifier.length == 0 || selector.length == 0) return NO;
    NSDictionary *merged = FLEXingAdMemoryMergedRecord(bundleIdentifier);
    NSDictionary *exports = merged[kAdMemoryExportsKey];
    if ([exports[selector] integerValue] > 0) return YES;   // 已记过，不重复落盘

    NSMutableDictionary *record = [merged mutableCopy];
    NSMutableDictionary *map = [exports mutableCopy] ?: [NSMutableDictionary dictionary];
    map[selector] = @1;
    record[kAdMemoryExportsKey] = map;
    return FLEXingAdMemoryWrite(bundleIdentifier, record);
}

#pragma mark - 读取

NSArray<NSString *> *FLEXingAdMemoryExportSelectors(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return @[];
    NSDictionary *exports = FLEXingAdMemoryMergedRecord(bundleIdentifier)[kAdMemoryExportsKey];
    return exports.allKeys ?: @[];
}

NSDictionary<NSString *, NSDictionary *> *FLEXingAdMemoryConfirmedClasses(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return @{};
    id ads = FLEXingAdMemoryMergedRecord(bundleIdentifier)[kAdMemoryAdsKey];
    return [ads isKindOfClass:NSDictionary.class] ? ads : @{};
}

NSDictionary<NSString *, NSNumber *> *FLEXingAdMemoryRejectedClasses(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return @{};
    id not = FLEXingAdMemoryMergedRecord(bundleIdentifier)[kAdMemoryNotKey];
    return [not isKindOfClass:NSDictionary.class] ? not : @{};
}

BOOL FLEXingAdMemoryClearForBundle(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return NO;
    NSString *path = FLEXingAdMemoryPathForBundle(bundleIdentifier) ?: FLEXingAdMemoryOwnPath();
    if (path.length == 0) return NO;
    NSMutableDictionary *all = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy];
    if (![all isKindOfClass:NSMutableDictionary.class]) return YES;   // 没有文件 = 已经是空的
    [all removeObjectForKey:bundleIdentifier];
    BOOL ok = [all writeToFile:path atomically:YES];
    if (ok) FLEXingAdMemoryInvalidate(bundleIdentifier);
    return ok;
}

NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *FLEXingAdMemoryAllBundleSummaries(void) {
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *ads = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *not = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *exports = [NSMutableDictionary dictionary];

    for (NSString *path in FLEXingAdMemoryPaths()) {
        NSDictionary *all = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![all isKindOfClass:NSDictionary.class]) continue;

        for (NSString *bundleID in all) {
            if (![bundleID isKindOfClass:NSString.class] || bundleID.length == 0) continue;
            NSDictionary *record = all[bundleID];
            if (![record isKindOfClass:NSDictionary.class]) continue;

            NSDictionary *recordAds = record[kAdMemoryAdsKey];
            if ([recordAds isKindOfClass:NSDictionary.class] && recordAds.count > 0) {
                NSMutableSet *set = ads[bundleID] ?: [NSMutableSet set];
                [set addObjectsFromArray:recordAds.allKeys];
                ads[bundleID] = set;
            }

            NSDictionary *recordNot = record[kAdMemoryNotKey];
            if ([recordNot isKindOfClass:NSDictionary.class] && recordNot.count > 0) {
                NSMutableSet *set = not[bundleID] ?: [NSMutableSet set];
                [set addObjectsFromArray:recordNot.allKeys];
                not[bundleID] = set;
            }

            NSDictionary *recordExports = record[kAdMemoryExportsKey];
            if ([recordExports isKindOfClass:NSDictionary.class] && recordExports.count > 0) {
                NSMutableSet *set = exports[bundleID] ?: [NSMutableSet set];
                [set addObjectsFromArray:recordExports.allKeys];
                exports[bundleID] = set;
            }
        }
    }

    NSMutableSet<NSString *> *bundles = [NSMutableSet set];
    [bundles addObjectsFromArray:ads.allKeys];
    [bundles addObjectsFromArray:not.allKeys];
    [bundles addObjectsFromArray:exports.allKeys];

    NSMutableDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *result =
        [NSMutableDictionary dictionaryWithCapacity:bundles.count];
    for (NSString *bundleID in bundles) {
        result[bundleID] = @{
            @"ads": @(ads[bundleID].count),
            @"not": @(not[bundleID].count),
            @"exports": @(exports[bundleID].count),
        };
    }
    return result;
}

NSString *FLEXingAdMemorySummary(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return @"未学习";
    NSUInteger confirmed = FLEXingAdMemoryConfirmedClasses(bundleIdentifier).count;
    NSUInteger rejected = FLEXingAdMemoryRejectedClasses(bundleIdentifier).count;
    if (confirmed == 0 && rejected == 0) return @"未学习：命中 advertisement 类后自动记忆";
    if (rejected == 0) return [NSString stringWithFormat:@"已学 %lu 个广告类", (unsigned long)confirmed];
    return [NSString stringWithFormat:@"已学 %lu 个广告类 · 已排除 %lu 个",
            (unsigned long)confirmed, (unsigned long)rejected];
}

NSString *FLEXingAdMemoryDiagnostics(NSString *bundleIdentifier) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSUInteger files = 0, readable = 0;
    for (NSString *path in FLEXingAdMemoryPaths()) {
        if (![manager fileExistsAtPath:path]) continue;
        files++;
        if ([NSDictionary dictionaryWithContentsOfFile:path]) readable++;
    }
    NSString *target = FLEXingAdMemoryPathForBundle(bundleIdentifier) ?: FLEXingAdMemoryOwnPath();
    BOOL writable = target.length > 0 &&
        [manager isWritableFileAtPath:[target stringByDeletingLastPathComponent]];

    NSMutableString *report = [NSMutableString stringWithFormat:
        @"记忆文件：%lu 份（可读 %lu 份）\n公共库：%lu 个类\n写入目标：%@\n目录可写：%@\n记忆版本：%llu",
        (unsigned long)files, (unsigned long)readable,
        (unsigned long)FLEXingAdMemoryPublicClasses().count,
        target.lastPathComponent ?: @"(无)", writable ? @"是" : @"否",
        (unsigned long long)FLEXingAdMemoryGeneration()];
    if (bundleIdentifier.length > 0) {
        [report appendFormat:@"\n\n本 App：%@\n数据出口：%@",
         FLEXingAdMemorySummary(bundleIdentifier),
         [FLEXingAdMemoryExportSelectors(bundleIdentifier) componentsJoinedByString:@", "] ?: @"（无）"];
    }
    return report;
}
