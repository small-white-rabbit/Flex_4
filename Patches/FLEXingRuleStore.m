//
//  FLEXingRuleStore.m
//  FlexPatch
//

#import "FLEXingRuleStore.h"
#import "Shared/FLEXingConfig.h"
#import <sys/stat.h>
#import <errno.h>
#import <stdio.h>
#import <CoreFoundation/CoreFoundation.h>

#ifndef FLEXING_MANAGER_APP
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>
#endif

NSString * const FLEXingRulesChangedNotification = @"com.roothide.flexpatch.ruleschanged";
NSString * const FLEXingManagerRulesDidSyncNotification = @"com.roothide.flexpatch.managersynced";
NSString * const FLEXingRuleStoreDidReloadNotification = @"com.roothide.flexpatch.rulesreloaded";

// ─── FLEXingRuleSnapshot ─────────────────────────────────────────────────────

@implementation FLEXingRuleSnapshot
+ (instancetype)snapshotWithRules:(NSArray<FLEXingRule *> *)rules {
    FLEXingRuleSnapshot *s = [FLEXingRuleSnapshot new];
    s->_rules = [rules copy];
    s->_createdAt = [NSDate date];
    return s;
}
@end

// ─── FLEXingRuleOutcomeSummary（D13 采纳率，自包含避免管理 App 反向依赖模型） ──

@interface FLEXingRuleOutcomeSummary ()
@property (nonatomic) NSInteger confirmCount;
@property (nonatomic) NSInteger rejectCount;
@property (nonatomic) CGFloat acceptanceRate;
@property (nonatomic) BOOL hasEnoughSamples;
@end

@implementation FLEXingRuleOutcomeSummary
- (NSString *)summaryText {
    if (!self.hasEnoughSamples) {
        return [NSString stringWithFormat:@"采纳率样本不足（确认 %ld / 误判 %ld，需 ≥2 次才计分）",
                (long)self.confirmCount, (long)self.rejectCount];
    }
    return [NSString stringWithFormat:@"历史采纳率 %.0f%%（确认 %ld / 误判 %ld）",
            self.acceptanceRate * 100, (long)self.confirmCount, (long)self.rejectCount];
}
@end

// ─── FLEXingRuleStore ─────────────────────────────────────────────────────────

@interface FLEXingRuleStore ()
@property (nonatomic, strong) NSMutableArray<FLEXingRule *> *localRules;
@property (nonatomic, strong) NSLock *lock;
/// 内存里改了启停但还没落盘（applyEnabled: 之后、schedulePersistAfter: 之前）。
/// 这段时间内发生的磁盘重载 / 容器导入必须保留内存里的启停值，否则用户会看到
/// 「关闭全部没反应，切个页又全打开了」。
@property (nonatomic, assign) BOOL hasPendingEnabledChanges;
/// 启停改动代号：写盘期间若有新的启停改动，落盘完成时不能把「待落盘」标记清掉。
@property (nonatomic, assign) NSUInteger pendingEnabledGeneration;
/// 删除留痕索引缓存（bundle|dedupKey → 1），按文件 mtime 失效。
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *historyIndexCache;
@property (nonatomic, strong) NSDate *historyIndexMTime;
/// 采纳率事件索引缓存：key = bundle|dedupKey → [确认数, 误判数]，按所有候选文件最大 mtime 失效。
@property (nonatomic, strong) NSDictionary<NSString *, NSArray<NSNumber *> *> *outcomeIndexCache;
@property (nonatomic, strong) NSDate *outcomeIndexMTime;
/// 扫描批次内节流：1 秒内复用索引，避免每个候选都 stat 全部容器路径（ads 卡顿成因）。
@property (nonatomic) NSTimeInterval outcomeIndexCheckedAt;
+ (NSString *)processLocalRulesPath;
+ (NSString *)processDiagnosticPath;
+ (NSString *)processOutcomeHistoryPath;
+ (NSArray<NSString *> *)applicationContainerRulePaths;
+ (void)relaxProcessLocalRuleFilePermissions;
+ (void)appendProcessDiagnostic:(NSString *)text;
+ (NSString *)_describeCandidates:(NSArray<NSString *> *)candidates;
- (NSMutableArray<FLEXingRule *> *)_loadRulesFromPath:(NSString *)path;
- (NSMutableArray<FLEXingRule *> *)_loadRulesFromPath:(NSString *)path
                                          readError:(NSError *__autoreleasing *)readError;
- (NSMutableArray<FLEXingRule *> *)_loadNewestRulesFromCandidates:(NSArray<NSString *> *)candidates;
+ (NSDate *)_newestModificationDateForCandidates:(NSArray<NSString *> *)candidates;
/// 把内存里「还没落盘的启停值」覆盖到另一份规则列表上（按 UUID 对齐，只覆盖 enabled）。
/// 磁盘重载与容器导入都要经过这一步，避免旧快照把用户刚点的启停改回去。
- (void)_overlayPendingEnabledStatesOnRules:(NSMutableArray<FLEXingRule *> *)rules;
/// 纯函数：把 source 里每条规则的 enabled 按 UUID 抄到 target 上（不持锁、不分配新规则）。
- (void)_applyEnabledStatesFromRules:(NSArray<FLEXingRule *> *)source
                             toRules:(NSArray<FLEXingRule *> *)target;
/// 调用方必须持有 _lock：把待落盘的启停值合并进 newRules 后替换内存表。
/// 必须在锁内一次性完成，否则重载/导入期间新拨的开关会落在被替换掉的旧数组上丢失。
- (void)_replaceLocalRulesPreservingPendingEnabled:(NSMutableArray<FLEXingRule *> *)newRules;
/// 持锁调用的版本：把待落盘启停值合并进 rules。
- (void)_overlayPendingEnabledStatesOnRulesLocked:(NSMutableArray<FLEXingRule *> *)rules;
- (BOOL)_saveLocalRuleLocked:(FLEXingRule *)rule error:(NSError *__autoreleasing *)error;
- (BOOL)_saveLocalRulesLocked:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing *)error;
- (BOOL)_saveLocalRulesMergedLocked:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing *)error;
- (BOOL)_deleteLocalRuleWithUUIDLocked:(NSString *)uuid error:(NSError *__autoreleasing *)error;
- (BOOL)_deleteLocalRulesWithUUIDsLocked:(NSArray<NSString *> *)uuids error:(NSError *__autoreleasing *)error;
- (BOOL)persistCurrentRulesWithError:(NSError *__autoreleasing *)error;
/// 取当前「启停改动代号」：写盘前记下，写盘完成后比对，避免把写盘期间的新改动误标为已落盘。
- (NSUInteger)_pendingEnabledGenerationSnapshot;
- (void)_clearPendingEnabledIfGenerationMatches:(NSUInteger)generation;
/// 原子批量改启停：uuidSet / bundleID 二选一，返回实际改动条数。
- (NSUInteger)_applyEnabledLocked:(BOOL)enabled
                          uuidSet:(NSSet<NSString *> *)uuidSet
                         bundleID:(NSString *)bundleID;
- (FLEXingRule *)_localRuleWithUUIDLocked:(NSString *)uuid;
- (NSMutableArray<FLEXingRule *> *)_loadRulesFromCandidates:(NSArray<NSString *> *)candidates
                                                  localPath:(NSString *)localPath;
- (NSData *)_jsonDataForRules:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing *)error;
- (BOOL)_writeRules:(NSArray<FLEXingRule *> *)rules
      toCandidates:(NSArray<NSString *> *)candidates
             error:(NSError *__autoreleasing *)error;
- (BOOL)_writeData:(NSData *)data toPath:(NSString *)path error:(NSError *__autoreleasing *)error;
- (BOOL)_writeData:(NSData *)data
            toPath:(NSString *)path
  postNotification:(BOOL)postNotification
             error:(NSError *__autoreleasing *)error;
- (BOOL)_upsertProcessLocalRule:(FLEXingRule *)rule error:(NSError *__autoreleasing *)error;
- (BOOL)_removeProcessLocalRuleWithUUID:(NSString *)uuid error:(NSError *__autoreleasing *)error;
+ (NSArray<NSDictionary *> *)_loadHistoryRecordsFromNewestCandidate;
- (NSDictionary<NSString *, NSNumber *> *)_historyIndex;
- (NSString *)_outcomeWritePath;
- (NSArray<NSString *> *)_allOutcomeReadPaths;
- (NSDictionary<NSString *, NSArray<NSNumber *> *> *)_outcomeIndex;
- (void)_appendOutcomeRecords:(NSArray<NSDictionary *> *)records;
@end

// 规则文件的「读-改-写」必须串行：批量启停落盘（persist 队列）和容器导入
// （sync 队列）会同时改同一份共享文件，交错写会把刚保存的启停状态覆盖回旧内容。
static NSRecursiveLock *FLEXingRuleIOLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lock = [NSRecursiveLock new]; });
    return lock;
}

// 启停落盘的合并队列：150ms 内的连续操作只写最后一次，且写的永远是「当时的
// 最新内存快照」，不再持有旧对象快照去回写状态。
static dispatch_queue_t FLEXingRulePersistQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.roothide.flexpatch.rule-persist", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static CFAbsoluteTime FLEXingLastRuleWriteTime = 0;
static BOOL FLEXingRulePersistScheduled = NO;

/// 同一个合并窗口内注册的写盘回调；只在 @synchronized(FLEXingRuleStore.class) 内访问。
static NSMutableArray *FLEXingRulePersistCallbackStorage(void) {
    static NSMutableArray *callbacks;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ callbacks = [NSMutableArray array]; });
    return callbacks;
}

@implementation FLEXingRuleStore

+ (instancetype)sharedStore {
    static FLEXingRuleStore *s;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ s = [[FLEXingRuleStore alloc] initPrivate]; });
    return s;
}

- (instancetype)initPrivate {
    self = [super init];
    _lock = [NSLock new];
    _localRules = [NSMutableArray array];
    // 注入进程启动即放开旧镜像文件的权限，manager 才能跨容器导入；
    // manager 侧此调用是空操作。
    [FLEXingRuleStore relaxProcessLocalRuleFilePermissions];
    [self reloadFromDisk];
    return self;
}

// ─── 路径 ─────────────────────────────────────────────────────────────────────

+ (NSString *)localRulesPath {
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.roothide.flexpatch.rules.json");
}

+ (NSString *)actionHistoryPath {
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.roothide.flexpatch.action-history.json");
}

// roothide 的 jbroot() 只在“文件已经存在于 jbroot 内”时才重写路径；对尚未创建的
// 规则文件会原样返回 /var/mobile/...。只认 jbroot 路径会同时踩两个坑：
//   · 独立 App 写 jbroot 目录被拒（目录常常是 root 所有）；
//   · 注入侧与 App 侧解析出不同路径，规则互相看不见。
// 因此每条规则路径都登记多份候选：各可能的 jbroot 路径 + 未重写的真实路径。
static NSArray<NSString *> *FLEXingRulePathCandidates(NSString *resolvedPath) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (resolvedPath.length == 0) {
        return candidates;
    }

    NSString *realPath = nil;
    NSRange range = [resolvedPath rangeOfString:@"/var/mobile/Library/Preferences/"];
    if (range.location != NSNotFound) {
        realPath = [resolvedPath substringFromIndex:range.location];
        // 上面这种切法只在 resolvedPath 比真实路径更长（带 jbroot 前缀）时才成立。
        if ([realPath isEqualToString:resolvedPath]) realPath = nil;
    }

#ifdef FLEXING_MANAGER_APP
    // 注入侧只用 jbroot 路径写共享文件，且 App 的安装位置（deb / TrollStore）不一定
    // 能推出 jbroot。把所有发现到的 jbroot 前缀排在真实路径之前，写入时优先落到
    // 与注入侧相同的文件；都不可写时再由下面的真实路径兜底。
    if (realPath.length > 0) {
        for (NSString *prefix in FLEXingRootPrefixCandidates()) {
            if (prefix.length == 0) continue;
            NSString *jbrootPath = [prefix stringByAppendingString:realPath];
            if (![candidates containsObject:jbrootPath]) {
                [candidates addObject:jbrootPath];
            }
        }
    }
#endif

    if (resolvedPath.length > 0 && ![candidates containsObject:resolvedPath]) {
        [candidates addObject:resolvedPath];
    }

    if (realPath.length > 0 && ![candidates containsObject:realPath]) {
        [candidates addObject:realPath];
    }
    return candidates;
}

+ (NSArray<NSString *> *)localRulesPathCandidates {
    return FLEXingRulePathCandidates([self localRulesPath]);
}

+ (NSArray<NSString *> *)actionHistoryPathCandidates {
    NSMutableArray<NSString *> *candidates =
        [FLEXingRulePathCandidates([self actionHistoryPath]) mutableCopy];
#ifndef FLEXING_MANAGER_APP
    // 注入进程通常写不了共享目录，额外用本进程沙盒做镜像，至少让本 App 内的
    // 评分器能看到自己的删除记录。
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    if (library.length > 0) {
        NSString *local = [library stringByAppendingPathComponent:
                           @"Preferences/com.roothide.flexpatch.action-history.json"];
        if (![candidates containsObject:local]) [candidates addObject:local];
    }
#endif
    return candidates;
}

static NSString * const kFLEXingOutcomeHistoryFileName =
    @"com.roothide.flexpatch.outcome-history.json";

+ (NSString *)outcomeHistoryPath {
    // 必须传字面量：ROOT_PATH_NS 在部分越狱 SDK 里用 Objective-C 字符串拼接实现。
    return FLEXING_ROOT_PATH_NS(
        @"/var/mobile/Library/Preferences/com.roothide.flexpatch.outcome-history.json");
}

+ (NSArray<NSString *> *)outcomeHistoryPathCandidates {
    NSMutableArray<NSString *> *candidates =
        [FLEXingRulePathCandidates([self outcomeHistoryPath]) mutableCopy];
#ifndef FLEXING_MANAGER_APP
    // 注入进程只写本进程容器；把它也列进读候选，保证同进程内立刻能读到刚写的事件。
    NSString *local = [self processOutcomeHistoryPath];
    if (local.length > 0 && ![candidates containsObject:local]) [candidates addObject:local];
#endif
    return candidates;
}

/// 本进程容器内的 outcome 文件（写入路径）。管理 App 不用它写入，但仍会作为读候选。
+ (NSString *)processOutcomeHistoryPath {
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return @"";
    return [[library stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:kFLEXingOutcomeHistoryFileName];
}

/// 复用 applicationContainerRulePaths 已实现的 LSApplicationWorkspace + 目录扫描，
/// 把末尾规则文件名换成 outcome 文件名，不重复造一份容器枚举逻辑。
/// 容器枚举（LSApplicationWorkspace + 目录扫描）很重，60 秒内复用缓存。
+ (NSArray<NSString *> *)applicationContainerOutcomePaths {
    static NSArray<NSString *> *cachedPaths;
    static NSDate *cachedAt;
    @synchronized (self) {
        if (cachedPaths && cachedAt && [cachedAt timeIntervalSinceNow] > -60.0) {
            return cachedPaths;
        }
    }
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *rulePath in [self applicationContainerRulePaths]) {
        NSString *directory = [rulePath stringByDeletingLastPathComponent];
        NSString *outcome = [directory stringByAppendingPathComponent:kFLEXingOutcomeHistoryFileName];
        if (![paths containsObject:outcome]) [paths addObject:outcome];
    }
    @synchronized (self) {
        cachedPaths = [paths copy];
        cachedAt = [NSDate date];
    }
    return cachedPaths;
}

// 注入进程写不了共享目录，只能把规则写进目标 App 自己的沙盒；独立 App 有
// no-sandbox 权限，可以反过来读取/清理这些容器，把规则并入共享列表。
// 这样在目标 App 的 FLEX 面板里新建的规则，回到独立 App 就能看到并统一管理。
// 合并基底固定取磁盘上的最新共享文件（而不是内存快照）：App 启动后其它进程
// 可能已经更新了共享文件，用内存回写会把那些规则覆盖掉。

static NSString * const FLEXingContainerRulesRelativePath =
    @"Library/Preferences/com.roothide.flexpatch.rules.json";

// 容器根候选：优先用本 App 自己容器的上一级（不依赖固定挂载前缀），
// 再补上常见挂载点。部分越狱环境下固定前缀与实际路径不一致，单靠一种会漏。
+ (NSArray<NSString *> *)applicationContainerRoots {
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    void (^addRoot)(NSString *) = ^(NSString *path) {
        if (path.length == 0) return;
        if (![roots containsObject:path]) [roots addObject:path];
    };

    // 本 App 的容器是 <容器根>/<UUID>，上溯一级即所有数据容器的根。
    NSString *home = NSHomeDirectory();
    NSString *parent = [home stringByDeletingLastPathComponent];
    if ([parent.lastPathComponent isEqualToString:@"Application"]) addRoot(parent);
    addRoot(@"/var/mobile/Containers/Data/Application");
    addRoot(@"/private/var/mobile/Containers/Data/Application");
    return roots;
}

// 每个应用容器里的规则文件路径。优先向 LSApplicationWorkspace 要真实 dataContainerURL，
// 它由系统直接给出，不受挂载前缀或沙盒目录枚举权限影响；拿不到时再用目录扫描兜底。
+ (NSArray<NSString *> *)applicationContainerRulePaths {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    void (^addContainer)(NSString *) = ^(NSString *container) {
        if (container.length == 0) return;
        NSString *path = [container stringByAppendingPathComponent:FLEXingContainerRulesRelativePath];
        if (![paths containsObject:path]) [paths addObject:path];
    };

    @try {
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        SEL defaultSelector = NSSelectorFromString(@"defaultWorkspace");
        SEL listSelector = NSSelectorFromString(@"allInstalledApplications");
        if (workspaceClass && [workspaceClass respondsToSelector:defaultSelector]) {
            id workspace = ((id (*)(id, SEL))[workspaceClass methodForSelector:defaultSelector])(workspaceClass, defaultSelector);
            if (workspace && [workspace respondsToSelector:listSelector]) {
                NSArray *proxies = ((id (*)(id, SEL))[workspace methodForSelector:listSelector])(workspace, listSelector);
                if (![proxies isKindOfClass:NSArray.class]) proxies = nil;
                for (id proxy in proxies) {
                    SEL containerSelector = NSSelectorFromString(@"dataContainerURL");
                    if (![proxy respondsToSelector:containerSelector]) continue;
                    id containerURL = ((id (*)(id, SEL))[proxy methodForSelector:containerSelector])(proxy, containerSelector);
                    if ([containerURL isKindOfClass:NSURL.class]) {
                        addContainer([(NSURL *)containerURL path]);
                    }
                }
            }
        }
    } @catch (NSException *exception) {
        NSLog(@"[FlexPatch] 枚举应用数据容器失败：%@", exception.reason);
    }

    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSString *root in [self applicationContainerRoots]) {
        NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:root error:nil];
        for (NSString *child in children) {
            addContainer([root stringByAppendingPathComponent:child]);
        }
    }
    return paths;
}

+ (NSUInteger)importRulesFromApplicationContainers {
    return [[self importRulesFromApplicationContainersDetailed][@"imported"] unsignedIntegerValue];
}

// 返回诊断信息：containers = 检查的容器路径数，files = 实际存在的规则文件数，
// imported = 合并进共享列表的条数，persisted = 是否成功写入共享文件。
+ (NSDictionary<NSString *, id> *)importRulesFromApplicationContainersDetailed {
#ifdef FLEXING_MANAGER_APP
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSArray<NSString *> *containerPaths = [self applicationContainerRulePaths];

    FLEXingRuleStore *store = [self sharedStore];

    NSMutableDictionary<NSString *, id> *report = [NSMutableDictionary dictionary];
    report[@"containers"] = @(containerPaths.count);

    // ① 容器文件读取放在锁外：枚举 / 读取可能耗时数秒，不能阻塞主线程上的启停保存。
    NSMutableArray<NSDictionary *> *sources = [NSMutableArray array];
    NSMutableArray<NSString *> *readFailures = [NSMutableArray array];
    for (NSString *path in containerPaths) {
        if (![fileManager fileExistsAtPath:path]) {
            continue;
        }
        NSError *readError = nil;
        NSArray<FLEXingRule *> *rules = [store _loadRulesFromPath:path readError:&readError];
        if (readError) {
            // 之前这里被静默吞掉：读取失败 → 空数组 → continue，用户只看到
            // “找到 1 份文件，导入 0 条”，不知道是权限问题。现在把原因带回报告。
            [readFailures addObject:[NSString stringWithFormat:@"%@\n  ⇞ %@",
                                     path, readError.localizedDescription ?: @"未知错误"]];
            continue;
        }
        if (rules.count == 0) {
            continue;
        }
        NSDate *modified = [fileManager attributesOfItemAtPath:path error:nil][NSFileModificationDate];
        [sources addObject:@{@"path": path,
                             @"rules": rules,
                             @"modified": modified ?: (id)[NSDate distantPast]}];
    }
    report[@"files"] = @(sources.count);
    report[@"imported"] = @0;
    if (readFailures.count > 0) {
        report[@"readFailures"] = [readFailures copy];
    }
    if (sources.count == 0) {
        return report;
    }

    // ② 读-改-写整段串行：避免与后台的启停落盘交错写同一份共享文件。
    NSRecursiveLock *ioLock = FLEXingRuleIOLock();
    [ioLock lock];
    NSUInteger enabledGeneration = [store _pendingEnabledGenerationSnapshot];

    NSMutableArray<FLEXingRule *> *merged =
        [store _loadNewestRulesFromCandidates:[self localRulesPathCandidates]];
    // 内存里还没落盘的启停改动优先：导入不能把它们改回磁盘里的旧值。
    [store _overlayPendingEnabledStatesOnRules:merged];
    // 合并前快照：用于判断容器里的规则是否真的带来了变化。
    NSArray<FLEXingRule *> *before = [merged copy];

    // 容器镜像不比共享文件新时，它只可能是旧快照：只能补充共享列表里没有的规则，
    // 不能覆盖共享侧已有规则的字段（否则批量启停会被镜像里的旧状态改回去）。
    NSDate *sharedModified = [self _newestModificationDateForCandidates:[self localRulesPathCandidates]]
        ?: [NSDate distantPast];

    // 按 UUID / 去重键建索引，避免每导入一条都线性扫一遍 merged（规则多时 O(n²)）。
    NSMutableDictionary<NSString *, NSNumber *> *uuidIndex = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *dedupIndex = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < merged.count; i++) {
        FLEXingRule *r = merged[i];
        if (r.ruleUUID.length > 0) uuidIndex[r.ruleUUID] = @(i);
        NSString *dedupKey = [r deduplicationKey];
        if (dedupKey.length > 0 && !dedupIndex[dedupKey]) dedupIndex[dedupKey] = @(i);
    }

    NSMutableArray<NSString *> *importedPaths = [NSMutableArray array];
    NSUInteger importedCount = 0;

    for (NSDictionary *source in sources) {
        NSString *path = source[@"path"];
        NSArray<FLEXingRule *> *rules = source[@"rules"];
        BOOL containerIsNewer =
            [sharedModified compare:source[@"modified"]] == NSOrderedAscending;

        for (FLEXingRule *rule in rules) {
            // 以 ruleUUID 合并：不同 UUID 的规则一律保留。
            // 旧实现按 deduplicationKey 合并，同类的多条元素规则（例如同一页面
            // 批量添加多个 UIButton）去重键相同，会互相覆盖，表现为“规则添加
            // 多了以后有些条目在列表里消失”。UUID 才是规则的身份标识。
            NSUInteger index = NSNotFound;
            NSNumber *indexNumber = nil;
            if (rule.ruleUUID.length > 0) {
                indexNumber = uuidIndex[rule.ruleUUID];
            } else {
                // 极旧数据没有 UUID：退回去重键，避免每轮导入重复追加同一目标。
                indexNumber = dedupIndex[[rule deduplicationKey]];
            }
            if (indexNumber) index = indexNumber.unsignedIntegerValue;
            if (index != NSNotFound) {
                if (!containerIsNewer) {
                    // 镜像比共享文件旧：这条以共享侧为准，什么都不改。
                    continue;
                }
                // 同一 UUID 以更新的注入端版本为准，但保留共享列表里的 UUID，
                // 避免同步后规则“换 id”导致目标 App 侧重复安装。
                FLEXingRule *oldRule = merged[index];
                NSDictionary *beforeDict = [oldRule toDictionary];
                NSString *oldDedupKey = [oldRule deduplicationKey];
                NSString *keptUUID = oldRule.ruleUUID;
                rule.ruleUUID = keptUUID;
                // 镜像文件是在本进程最后一次写盘之前写出的：它带的 enabled 一定比用户刚拨的
                // 状态旧。此时只允许它更新其它字段，绝不能用它把启停改回去，否则表现为
                // 「关闭全部没反应，切个页又全开了」。
                BOOL mirrorPredatesLocalWrite =
                    [(NSDate *)source[@"modified"] timeIntervalSinceReferenceDate] < FLEXingLastRuleWriteTime;
                if (mirrorPredatesLocalWrite && rule.enabled != oldRule.enabled) {
                    rule.enabled = oldRule.enabled;
                }
                merged[index] = rule;

                if (keptUUID.length > 0) uuidIndex[keptUUID] = @(index);
                NSString *newDedupKey = [rule deduplicationKey];
                if (newDedupKey.length > 0) dedupIndex[newDedupKey] = @(index);
                if (oldDedupKey.length > 0 &&
                    ![oldDedupKey isEqualToString:newDedupKey] &&
                    [dedupIndex[oldDedupKey] unsignedIntegerValue] == index) {
                    [dedupIndex removeObjectForKey:oldDedupKey];
                }
                if (![beforeDict isEqualToDictionary:[rule toDictionary]]) {
                    importedCount++;
                }
            } else {
                NSUInteger newIndex = merged.count;
                [merged addObject:rule];
                if (rule.ruleUUID.length > 0) uuidIndex[rule.ruleUUID] = @(newIndex);
                NSString *dedupKey = [rule deduplicationKey];
                if (dedupKey.length > 0 && !dedupIndex[dedupKey]) dedupIndex[dedupKey] = @(newIndex);
                importedCount++;
            }
        }
        [importedPaths addObject:path];
    }

    // 容器里更新过的条目可能带着自己的 enabled 覆盖上面叠加过的待落盘值：
    // 合并完再叠一次，保证用户刚点的启停不被容器镜像改回去。
    [store _overlayPendingEnabledStatesOnRules:merged];

    report[@"imported"] = @(importedCount);
    if (importedCount == 0) {
        // 只有读取失败时保留容器副本并提示；规则完全一致的情况也算导入完成
        // （镜像清理不了没关系，下一轮会因内容相同而收敛为 0）。
        [ioLock unlock];
        return report;
    }

    // 内容与共享文件完全一致时不回写：否则「写共享 → Darwin 通知 → 再次导入」
    // 会形成自激循环。此时容器副本已经并进共享列表，可以安全清理。
    BOOL changed = before.count != merged.count;
    if (!changed) {
        for (NSUInteger i = 0; i < merged.count; i++) {
            if (![[before[i] toDictionary] isEqualToDictionary:[merged[i] toDictionary]]) {
                changed = YES;
                break;
            }
        }
    }
    if (!changed) {
        for (NSString *path in importedPaths) {
            [fileManager removeItemAtPath:path error:nil];
        }
        report[@"imported"] = @0;
        [ioLock unlock];
        return report;
    }

    NSError *writeError = nil;
    BOOL persisted = [store _writeRules:merged
                           toCandidates:[self localRulesPathCandidates]
                                  error:&writeError];
    if (!persisted) {
        // 共享文件写不进去时也要让本次会话看到导入结果，且保留容器副本，
        // 否则用户会看到“规则凭空消失”，下次也没有机会重试。
        NSLog(@"[FlexPatch] 导入的规则未能写入共享文件：%@", writeError.localizedDescription);
    }

    [store.lock lock];
    // 锁内替换并保留「导入/写盘期间」新拨的启停值：直接赋值会把旧 localRules 上
    // 刚改的状态连对象一起丢掉（表现为某条规则又弹回旧值）。
    [store _replaceLocalRulesPreservingPendingEnabled:merged];
    [store.lock unlock];
    if (persisted) [store _clearPendingEnabledIfGenerationMatches:enabledGeneration];

    if (persisted) {
        // 共享写成功后再清理沙盒副本，失败时宁可重复导入也不丢规则。
        for (NSString *path in importedPaths) {
            [fileManager removeItemAtPath:path error:nil];
        }
    }
    [ioLock unlock];

    report[@"persisted"] = @(persisted);
    NSLog(@"[FlexPatch] 已从目标 App 沙盒导入 %lu 条规则（检查 %lu 个容器 / %lu 份文件，%@）",
          (unsigned long)importedCount, (unsigned long)containerPaths.count, (unsigned long)sources.count,
          persisted ? @"已写入共享文件" : @"仅本次会话可见");
    return report;
#else
    return @{@"containers": @0, @"files": @0, @"imported": @0};
#endif
}

+ (void)syncRulesInBackgroundWithCompletion:(void (^)(NSUInteger))completion {
#ifdef FLEXING_MANAGER_APP
    static dispatch_queue_t syncQueue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        syncQueue = dispatch_queue_create("com.roothide.flexpatch.rule-sync", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(syncQueue, ^{
        NSUInteger imported = [self importRulesFromApplicationContainers];
        if (imported == 0) {
            [[self sharedStore] reloadFromDisk];
        }
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(imported);
            });
        }
    });
#else
    if (completion) completion(0);
#endif
}

// 注入到目标 App 的进程只有自己沙盒容器的写权限：共享的 Preferences 目录会被沙盒
// 拒绝（这也是 FLEX 面板里保存规则报“没有权限写入 preferences”的原因）。因此给注入
// 进程额外准备一份“进程本地规则文件”，面板内新建/修改的规则先写这里并立即生效。
// 独立 App 不返回本地路径：它必须写共享目录，规则才能对所有应用生效。
+ (NSString *)processLocalRulesPath {
#ifdef FLEXING_MANAGER_APP
    return @"";
#else
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return @"";
    return [library stringByAppendingPathComponent:@"Preferences/com.roothide.flexpatch.rules.json"];
#endif
}

// 注入进程每次启动时把本进程容器里的旧镜像文件权限放开。升级到本版之前写出的
// 镜像是 0600（root 注入进程时 manager 完全读不到），不重新保存一次规则的话
// manager 永远导入不了。属主是自己，chmod 一定成功；manager 侧没有这个权限。
+ (void)relaxProcessLocalRuleFilePermissions {
#ifdef FLEXING_MANAGER_APP
    // manager 不执行：它读的不是自己的容器，chmod 别人的文件必然失败。
#else
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *preferencesDir = [[NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject]
        stringByAppendingPathComponent:@"Preferences"];
    if (preferencesDir.length == 0) return;
    chmod(preferencesDir.fileSystemRepresentation, 0777);

    NSArray<NSString *> *targets = @[
        [self processLocalRulesPath],
        [self processDiagnosticPath],
        [[[NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject]
          stringByAppendingPathComponent:@"Preferences"]
         stringByAppendingPathComponent:@"com.roothide.flexpatch.action-history.json"],
    ];
    for (NSString *path in targets) {
        if (path.length == 0 || ![fm fileExistsAtPath:path]) continue;
        chmod(path.fileSystemRepresentation, 0666);
    }
#endif
}

// ─── 读取 ─────────────────────────────────────────────────────────────────────

- (void)reloadFromDisk {
    NSRecursiveLock *ioLock = FLEXingRuleIOLock();
    [ioLock lock];

    NSMutableArray<FLEXingRule *> *reloaded =
        [self _loadRulesFromCandidates:[FLEXingRuleStore localRulesPathCandidates]
                             localPath:[FLEXingRuleStore processLocalRulesPath]];
    // 来源以「文件归属」为准：本地文件里的规则一律视为本地。
    for (FLEXingRule *rule in reloaded) {
        rule.source = FLEXingRuleSourceLocal;
    }

    // 落盘前的启停改动只存在于内存里：在锁内把「当前内存」的启停值叠到新读出的规则上，
    // 再整体替换。读盘期间用户新拨的开关也还在当前内存里，不会随旧数组一起被丢掉。
    // 不这样做就会出现「关闭全部没反应，切个页又全打开了」。
    [_lock lock];
    [self _replaceLocalRulesPreservingPendingEnabled:reloaded];
    [_lock unlock];

    [ioLock unlock];
}

/// 把内存里还没落盘的启停值覆盖到新读出来的规则上（按 UUID 对齐，只覆盖 enabled）。
/// 调用方不持锁；本方法内部短暂持锁取快照后立刻释放，再做纯数据拷贝。
- (void)_overlayPendingEnabledStatesOnRules:(NSMutableArray<FLEXingRule *> *)rules {
    if (rules.count == 0) return;
    [_lock lock];
    [self _overlayPendingEnabledStatesOnRulesLocked:rules];
    [_lock unlock];
}

/// 调用方必须持有 _lock。
- (void)_overlayPendingEnabledStatesOnRulesLocked:(NSMutableArray<FLEXingRule *> *)rules {
    if (!_hasPendingEnabledChanges || rules.count == 0) return;
    [self _applyEnabledStatesFromRules:_localRules toRules:rules];
}

/// 纯函数：只拷贝 enabled 字段，不替换规则对象，不触碰其他字段（动作 / 名称 / 置顶等）。
- (void)_applyEnabledStatesFromRules:(NSArray<FLEXingRule *> *)source
                             toRules:(NSArray<FLEXingRule *> *)target {
    if (source.count == 0 || target.count == 0) return;
    NSMutableDictionary<NSString *, NSNumber *> *enabledByUUID =
        [NSMutableDictionary dictionaryWithCapacity:source.count];
    for (FLEXingRule *rule in source) {
        if (rule.ruleUUID.length > 0) enabledByUUID[rule.ruleUUID] = @(rule.enabled);
    }
    if (enabledByUUID.count == 0) return;
    for (FLEXingRule *rule in target) {
        if (rule.ruleUUID.length == 0) continue;
        NSNumber *enabled = enabledByUUID[rule.ruleUUID];
        if (!enabled) continue;
        rule.enabled = enabled.boolValue;
    }
}

/// 调用方必须持有 _lock。把「待落盘启停值」合并进 newRules，再替换内存表。
- (void)_replaceLocalRulesPreservingPendingEnabled:(NSMutableArray<FLEXingRule *> *)newRules {
    if (!newRules) newRules = [NSMutableArray array];
    if (_hasPendingEnabledChanges) {
        [self _applyEnabledStatesFromRules:_localRules toRules:newRules];
    }
    _localRules = newRules;
}

// 共享规则 + 进程本地规则合并：本地文件里同 UUID 的规则覆盖共享版本，
// 其余共享规则保持可见，保证独立 App 里新建的规则在目标 App 内同样生效。
- (NSMutableArray<FLEXingRule *> *)_loadRulesFromCandidates:(NSArray<NSString *> *)candidates
                                                  localPath:(NSString *)localPath {
    NSMutableArray<NSString *> *sharedCandidates = [candidates mutableCopy];
    if (localPath.length > 0) {
        [sharedCandidates removeObject:localPath];
    }

    NSMutableArray<FLEXingRule *> *result = [self _loadNewestRulesFromCandidates:sharedCandidates];
    if (localPath.length == 0) {
        return result;
    }

    NSMutableArray<FLEXingRule *> *localRules = [self _loadRulesFromPath:localPath];
    for (FLEXingRule *localRule in localRules) {
        NSUInteger index = NSNotFound;
        for (NSUInteger i = 0; i < result.count; i++) {
            if ([result[i].ruleUUID isEqualToString:localRule.ruleUUID]) {
                index = i;
                break;
            }
        }
        if (index != NSNotFound) {
            result[index] = localRule;
        } else {
            [result addObject:localRule];
        }
    }
    return result;
}

// 多个候选同时存在时（历史遗留的 jbroot 副本 + 新写入的真实路径副本），
// 取修改时间最新的那份，保证 App 与注入侧读到同一份规则。
- (NSMutableArray<FLEXingRule *> *)_loadNewestRulesFromCandidates:(NSArray<NSString *> *)candidates {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *newestPath = nil;
    NSDate *newestDate = nil;

    for (NSString *path in candidates) {
        NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil];
        if (!attributes) continue;
        NSDate *modified = attributes[NSFileModificationDate] ?: [NSDate distantPast];
        if (newestPath == nil || [modified compare:newestDate] == NSOrderedDescending) {
            newestPath = path;
            newestDate = modified;
        }
    }

    if (newestPath.length == 0) {
        return [NSMutableArray array];
    }
    return [self _loadRulesFromPath:newestPath];
}

// 所有候选路径里最新的修改时间（不存在则返回 nil）。容器导入用它判断镜像是否过期。
+ (NSDate *)_newestModificationDateForCandidates:(NSArray<NSString *> *)candidates {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSDate *newest = nil;
    for (NSString *path in candidates) {
        NSDate *modified = [fileManager attributesOfItemAtPath:path error:nil][NSFileModificationDate];
        if (!modified) continue;
        if (!newest || [modified compare:newest] == NSOrderedDescending) newest = modified;
    }
    return newest;
}

- (NSMutableArray<FLEXingRule *> *)_loadRulesFromPath:(NSString *)path {
    return [self _loadRulesFromPath:path readError:NULL];
}

// 读取失败（权限/不存在）与“读到了但解析不出”必须分开上报：
// 前者说明容器镜像 chmod 还没生效或属主仍不对，导入时要把原因带进诊断。
- (NSMutableArray<FLEXingRule *> *)_loadRulesFromPath:(NSString *)path
                                          readError:(NSError *__autoreleasing *)readError {
    NSMutableArray<FLEXingRule *> *result = [NSMutableArray array];
    if (path.length == 0) return result;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return result;

    NSError *err = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&err];
    if (!data) {
        NSLog(@"[FlexPatch] 读取规则文件失败：%@ — %@", path.lastPathComponent, err.localizedDescription);
        if (readError) *readError = err;
        return result;
    }

    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![obj isKindOfClass:NSArray.class]) {
        NSLog(@"[FlexPatch] 规则文件格式错误（非 JSON 数组）：%@", path.lastPathComponent);
        if (readError) {
            *readError = [NSError errorWithDomain:@"com.roothide.flexpatch.rulestore" code:2
                                          userInfo:@{NSLocalizedDescriptionKey:
              [NSString stringWithFormat:@"JSON 解析失败：非数组（%@）",
                                               err.localizedDescription ?: @"未知"]}];
        }
        return result;
    }

    NSInteger skipped = 0;
    for (id item in (NSArray *)obj) {
        FLEXingRule *rule = [FLEXingRule fromDictionary:item];
        if (rule) {
            [result addObject:rule];
        } else {
            skipped++;
        }
    }
    if (skipped > 0) {
        NSLog(@"[FlexPatch] 跳过 %ld 条损坏规则（%@）", (long)skipped, path.lastPathComponent);
    }
    return result;
}

// ─── 写入（原子写：先写 .tmp，再 rename） ────────────────────────────────────

- (NSData *)_jsonDataForRules:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing *)error {
    NSMutableArray *dicts = [NSMutableArray arrayWithCapacity:rules.count];
    for (FLEXingRule *r in rules) {
        // 落盘用压缩序列化：省略缺省值字段 + 不缩进，3000 条规则约 2.9MB → 1.4MB。
        [dicts addObject:[r compactDictionary]];
    }

    NSError *jsonErr = nil;
    // 紧凑输出：规则文件只给机器读，不缩进可直接省掉约 20% 体积（3000 条约 570KB）。
    NSData *data = [NSJSONSerialization dataWithJSONObject:dicts
                                                   options:NSJSONWritingWithoutEscapingSlashes
                                                     error:&jsonErr];
    if (!data) {
        if (error) *error = jsonErr;
        NSLog(@"[FlexPatch] 序列化规则失败：%@", jsonErr.localizedDescription);
    }
    return data;
}

// 依次尝试候选路径：第一个能写成功的就是本次落盘位置。
// 失败通常是沙盒拒绝（真实 /var/mobile）或目录属于 root（jbroot），两种都会报
// “没有权限写入 preferences”，只能靠逐个试来区分。
- (BOOL)_writeRules:(NSArray<FLEXingRule *> *)rules
      toCandidates:(NSArray<NSString *> *)candidates
             error:(NSError *__autoreleasing *)error {
    NSError *jsonErr = nil;
    NSData *data = [self _jsonDataForRules:rules error:&jsonErr];
    if (!data) {
        if (error) *error = jsonErr;
        return NO;
    }

    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    for (NSString *path in candidates) {
        NSError *pathError = nil;
        if ([self _writeData:data toPath:path error:&pathError]) {
            if (candidates.count > 1 && ![path isEqualToString:candidates.firstObject]) {
                NSLog(@"[FlexPatch] 主路径不可写，规则已写入备选路径：%@", path);
            }
            return YES;
        }
        NSLog(@"[FlexPatch] 规则写入失败（%@）：%@", path, pathError.localizedDescription);
        [failures addObject:[NSString stringWithFormat:@"%@\n⇒ %@",
                             path, pathError.localizedDescription ?: @"未知错误"]];
    }

    if (error) {
        // 把每条候选路径各自失败的原因都带出去：真机上只看一条错误分不清
        // “沙盒拒绝真实路径”和“jbroot 目录属于 root”。
        NSString *description = [NSString stringWithFormat:@"规则文件写入失败：\n%@",
                                 [failures componentsJoinedByString:@"\n"]];
        *error = [NSError errorWithDomain:@"com.roothide.flexpatch.rulestore"
                                     code:1
                                 userInfo:@{NSLocalizedDescriptionKey: description}];
    }
    return NO;
}

- (BOOL)_writeData:(NSData *)data toPath:(NSString *)path error:(NSError *__autoreleasing *)error {
    return [self _writeData:data toPath:path postNotification:YES error:error];
}

- (BOOL)_writeData:(NSData *)data
            toPath:(NSString *)path
  postNotification:(BOOL)postNotification
             error:(NSError *__autoreleasing *)error {
    // 每个进程使用独立临时文件；同目录 rename 会原子替换旧文件，读者只会看到完整旧版或新版。
    NSString *tmpPath = [NSString stringWithFormat:@"%@.%d.tmp", path,
                         (int)NSProcessInfo.processInfo.processIdentifier];
    NSFileManager *fileManager = [NSFileManager defaultManager];

    // 全新安装时 Preferences 目录可能还不存在；先补建，否则会被当成“没有权限写入”。
    NSString *directory = [path stringByDeletingLastPathComponent];
    if (![fileManager fileExistsAtPath:directory]) {
        NSError *dirErr = nil;
        if (![fileManager createDirectoryAtPath:directory
                    withIntermediateDirectories:YES
                                     attributes:nil
                                          error:&dirErr]) {
            if (error) *error = dirErr;
            NSLog(@"[FlexPatch] 创建规则目录失败（%@）：%@", directory, dirErr.localizedDescription);
            return NO;
        }
    }

    NSError *writeErr = nil;
    if (![data writeToFile:tmpPath options:NSDataWritingAtomic error:&writeErr]) {
        if (error) *error = writeErr;
        return NO;
    }

    // 在替换前就放开读权限，避免 rename 后到 chmod 前出现短暂的跨进程 EACCES。
    chmod(tmpPath.fileSystemRepresentation, 0666);
    if (rename(tmpPath.fileSystemRepresentation, path.fileSystemRepresentation) != 0) {
        int renameCode = errno;
        NSError *renameError = [NSError errorWithDomain:NSPOSIXErrorDomain
                                                   code:renameCode
                                               userInfo:@{NSFilePathErrorKey: path}];
        [fileManager removeItemAtPath:tmpPath error:nil];
        if (error) *error = renameError;
        return NO;
    }

    // 关键：writeToFile:atomically: 的临时文件默认 0600，rename 后保留。
    // 注入进程（尤其以 root 运行的系统 App）写出的容器镜像会成为 root:0600，
    // mobile uid 的 manager 就会 stat 到 3604 bytes 却 open() EACCES——正是
    // “容器规则文件自检读取失败”的根因。这里显式放开读权限，让 manager
    // 无论以什么属主都能把沙盒镜像导入共享列表；目录也放开，保证导入后
    // 能把镜像清理掉、不至于每次都重复导入。
    chmod(path.fileSystemRepresentation, 0666);
    chmod(directory.fileSystemRepresentation, 0777);
    // 记录本进程的写盘时间：管理 App 据此忽略自己写盘触发的 Darwin 通知，
    // 否则每次批量启停都会再触发一次全量容器导入。
    // 只有规则文件会广播 Darwin 通知，history / outcome 等旁路数据不计入。
    if (postNotification) {
        FLEXingLastRuleWriteTime = CFAbsoluteTimeGetCurrent();
    }

    // Darwin 通知：让 tweak 侧热重载。
    // 删除留痕（history）用它写盘时必须跳过：它不是规则数据，广播会触发规则热
    // 重载，形成无意义的重载循环。
    if (postNotification) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)FLEXingRulesChangedNotification,
            NULL, NULL, YES
        );
    }
    return YES;
}

// 注入进程的兜底写入：只 upsert 当前这条规则，避免把共享规则整份复制成“本地副本”，
// 否则独立 App 之后修改共享规则会被本地旧副本盖住。
- (BOOL)_upsertProcessLocalRule:(FLEXingRule *)rule error:(NSError *__autoreleasing *)error {
    NSString *path = [FLEXingRuleStore processLocalRulesPath];
    if (path.length == 0) return NO;

    NSMutableArray<FLEXingRule *> *rules = [self _loadRulesFromPath:path];
    NSUInteger index = NSNotFound;
    for (NSUInteger i = 0; i < rules.count; i++) {
        if ([rules[i].ruleUUID isEqualToString:rule.ruleUUID]) {
            index = i;
            break;
        }
    }
    if (index != NSNotFound) {
        rules[index] = rule;
    } else {
        [rules addObject:rule];
    }
    return [self _writeRules:rules toCandidates:@[path] error:error];
}

- (BOOL)_removeProcessLocalRuleWithUUID:(NSString *)uuid error:(NSError *__autoreleasing *)error {
    NSString *path = [FLEXingRuleStore processLocalRulesPath];
    if (path.length == 0 || uuid.length == 0) return NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return NO;

    NSMutableArray<FLEXingRule *> *rules = [self _loadRulesFromPath:path];
    NSUInteger before = rules.count;
    NSUInteger index = NSNotFound;
    for (NSUInteger i = 0; i < rules.count; i++) {
        if ([rules[i].ruleUUID isEqualToString:uuid]) {
            index = i;
            break;
        }
    }
    if (index == NSNotFound) return NO;

    [rules removeObjectAtIndex:index];
    NSLog(@"[FlexPatch] 从本进程沙盒删除规则：%@（%lu → %lu）",
          uuid, (unsigned long)before, (unsigned long)rules.count);
    return [self _writeRules:rules toCandidates:@[path] error:error];
}

// ─── 诊断：把两侧所有候选路径、存在与否、写入结果全部落成文本 ──
// 目标：不依赖 Xcode/Console。注入侧把诊断写进自己容器的
// Library/Preferences/com.roothide.flexpatch.diag.txt，manager 侧扫描容器时
// 读回来显示在「设置 → 数据与诊断 → 路径诊断」页面里。

static NSString * const FLEXingDiagnosticFileName = @"Preferences/com.roothide.flexpatch.diag.txt";

+ (NSString *)processDiagnosticPath {
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return @"";
    return [library stringByAppendingPathComponent:FLEXingDiagnosticFileName];
}

// 追加写入并限制大小，避免诊断文件无限增长。
// 同时写两份：本进程容器（一定可写）+ 共享目录（manager 能直接读，不依赖容器权限）。
+ (void)appendProcessDiagnostic:(NSString *)text {
    if (text.length == 0) return;

    NSMutableArray<NSString *> *targets = [NSMutableArray array];
    NSString *containerPath = [self processDiagnosticPath];
    if (containerPath.length > 0) [targets addObject:containerPath];
    NSString *sharedRulePath = [self localRulesPathCandidates].firstObject;
    if (sharedRulePath.length > 0) {
        [targets addObject:[[sharedRulePath stringByDeletingLastPathComponent]
                            stringByAppendingPathComponent:@"com.roothide.flexpatch.diag.txt"]];
    }

    NSString *stamp = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                    dateStyle:NSDateFormatterNoStyle
                                                    timeStyle:NSDateFormatterMediumStyle];

    for (NSString *path in targets) {
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent]
      withIntermediateDirectories:YES attributes:nil error:nil];

        NSString *existing = [NSString stringWithContentsOfFile:path
                                                       encoding:NSUTF8StringEncoding
                                                          error:nil] ?: @"";
        NSString *merged = [existing stringByAppendingFormat:@"\n===== %@ =====\n%@", stamp, text];
        if (merged.length > 60000) {
            merged = [merged substringFromIndex:merged.length - 60000];
        }
        if ([merged writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            // 与规则镜像同理：默认 0600 + 属主差异会让 manager 读不到这份诊断，
            // 上一版“未找到 diag.txt”的假阴性就是这么来的。
            chmod(path.fileSystemRepresentation, 0666);
        }
    }
}

// 把候选路径的「是否存在 / 大小 / 修改时间」压成多行文本，用于对比写入前后。
+ (NSString *)_describeCandidates:(NSArray<NSString *> *)candidates {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSString *p in candidates) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:p error:nil];
        if (!attrs) {
            [lines addObject:[NSString stringWithFormat:@"    ✗ %@", p]];
            continue;
        }
        unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
        NSDate *modified = attrs[NSFileModificationDate];
        [lines addObject:[NSString stringWithFormat:@"    ✓ %@ (%llu bytes, %@)", p, size,
                          modified ? [NSString stringWithFormat:@"%.0f", modified.timeIntervalSince1970] : @"-"]];
    }
    return lines.count > 0 ? [lines componentsJoinedByString:@"\n"] : @"    (无候选)";
}

+ (NSString *)diagnosticReport {
    NSFileManager *fm = [NSFileManager defaultManager];

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:@"========== FlexPatch 规则路径诊断 =========="];

#ifdef FLEXING_MANAGER_APP
    [lines addObject:@"[构建] MANAGER_APP（独立 App）"];
#else
    [lines addObject:@"[构建] INJECTED（目标 App 内 tweak）"];
#endif
    [lines addObject:[NSString stringWithFormat:@"[进程] %@", NSBundle.mainBundle.bundleIdentifier ?: @""]];
    [lines addObject:[NSString stringWithFormat:@"[Home] %@", NSHomeDirectory()]];

    // 1. 共享规则文件候选
    NSArray<NSString *> *shared = [self localRulesPathCandidates];
    [lines addObject:[NSString stringWithFormat:@"[共享候选] 共 %lu 条", (unsigned long)shared.count]];
    [lines addObject:[self _describeCandidates:shared]];

    // 2. 进程本地路径（注入侧独有）
    NSString *local = [self processLocalRulesPath];
    if (local.length > 0) {
        [lines addObject:@"[进程本地]"];
        [lines addObject:[self _describeCandidates:@[local]]];
    } else {
        [lines addObject:@"[进程本地] (manager 不使用)"];
    }

    // 3. 容器规则文件
    NSArray<NSString *> *containers = [self applicationContainerRulePaths];
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    for (NSString *p in containers) {
        if ([fm fileExistsAtPath:p]) [found addObject:p];
    }
    [lines addObject:[NSString stringWithFormat:@"[容器汇总] 检查 %lu 个路径，找到 %lu 份规则文件",
                      (unsigned long)containers.count, (unsigned long)found.count]];
    if (found.count > 0) {
        [lines addObject:[self _describeCandidates:found]];
    }

    // 4. 当前 store 内存里有多少条
    [lines addObject:[NSString stringWithFormat:@"[内存] localRules 共 %lu 条",
                      (unsigned long)[[self sharedStore] allLocalRules].count]];

    // 5. 删除留痕（评分器历史反馈）
    NSArray<NSString *> *historyPaths = [self actionHistoryPathCandidates];
    NSArray<NSDictionary *> *historyRecords = [self _loadHistoryRecordsFromNewestCandidate];
    [lines addObject:[NSString stringWithFormat:@"[删除留痕] 共 %lu 条", (unsigned long)historyRecords.count]];
    [lines addObject:[self _describeCandidates:historyPaths]];

    [lines addObject:@"==========================================="];
    return [lines componentsJoinedByString:@"\n"];
}

+ (void)diagnosticDump {
    NSString *report = [self diagnosticReport];
    NSLog(@"%@", report);
#ifndef FLEXING_MANAGER_APP
    // 注入侧没有可用的日志查看工具，把报告落到自己容器里，manager 侧会读走。
    [self appendProcessDiagnostic:report];
#endif
}

// 所有可能存在的诊断文件：本进程容器 + 共享目录 + 各目标 App 容器。
+ (NSArray<NSString *> *)allDiagnosticFilePaths {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];

    NSString *local = [self processDiagnosticPath];
    if (local.length > 0) [paths addObject:local];

    NSMutableArray<NSString *> *rulePaths = [NSMutableArray array];
    [rulePaths addObjectsFromArray:[self localRulesPathCandidates]];
    [rulePaths addObjectsFromArray:[self applicationContainerRulePaths]];

    for (NSString *rulePath in rulePaths) {
        NSString *diagPath = [[rulePath stringByDeletingLastPathComponent]
                              stringByAppendingPathComponent:@"com.roothide.flexpatch.diag.txt"];
        if (diagPath.length > 0 && ![paths containsObject:diagPath]) {
            [paths addObject:diagPath];
        }
    }
    return paths;
}

+ (NSUInteger)clearAllDiagnosticFiles {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSUInteger removed = 0;
    for (NSString *path in [self allDiagnosticFilePaths]) {
        if ([fm fileExistsAtPath:path] && [fm removeItemAtPath:path error:nil]) {
            removed += 1;
        }
    }
    NSLog(@"[FlexPatch] 已清理 %lu 份诊断文件", (unsigned long)removed);
    return removed;
}

+ (void)rebuildDiagnosticFile {
    [self clearAllDiagnosticFiles];
    NSString *report = [self diagnosticReport];
#ifndef FLEXING_MANAGER_APP
    [self appendProcessDiagnostic:report];
#else
    NSString *path = [self processDiagnosticPath];
    if (path.length == 0) return;
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    if ([report writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
        chmod(path.fileSystemRepresentation, 0666);
    }
#endif
}

// manager 侧：读取诊断文件。先读共享目录（不依赖容器权限），再读各容器副本。
// 返回 @{@"path": 路径, @"content": 内容, @"modified": 修改时间}
+ (NSArray<NSDictionary<NSString *, id> *> *)collectContainerDiagnostics {
    NSMutableArray<NSDictionary<NSString *, id> *> *results = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];

    // 1. 共享目录：注入侧会额外写一份到这里，manager 一定读得到。
    for (NSString *rulePath in [self localRulesPathCandidates]) {
        NSString *diagPath = [[rulePath stringByDeletingLastPathComponent]
                              stringByAppendingPathComponent:@"com.roothide.flexpatch.diag.txt"];
        NSString *content = [NSString stringWithContentsOfFile:diagPath
                                                     encoding:NSUTF8StringEncoding
                                                        error:nil];
        if (content.length == 0) continue;
        NSDictionary *attrs = [fm attributesOfItemAtPath:diagPath error:nil];
        [results addObject:@{
            @"path": diagPath,
            @"content": content,
            @"modified": attrs[NSFileModificationDate] ?: [NSDate date],
        }];
        break; // 三份候选通常指向同一目录，取第一份即可
    }

    // 2. 各目标 App 容器（沙盒允许时才能读到）。
    for (NSString *rulePath in [self applicationContainerRulePaths]) {
        NSString *container = [rulePath stringByDeletingLastPathComponent]; // .../Library/Preferences
        NSString *diagPath = [container stringByAppendingPathComponent:@"com.roothide.flexpatch.diag.txt"];
        if (![fm fileExistsAtPath:diagPath]) continue;

        NSError *readError = nil;
        NSString *content = [NSString stringWithContentsOfFile:diagPath
                                                      encoding:NSUTF8StringEncoding
                                                         error:&readError];
        if (content.length == 0) {
            // 区分“没写”与“写了但读不到”（和规则镜像同一个权限问题）。
            NSDictionary *attrs = [fm attributesOfItemAtPath:diagPath error:nil];
            unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
            [results addObject:@{
                @"path": diagPath,
                @"content": [NSString stringWithFormat:@"（存在 %@ bytes，但读取失败：%@）",
                             @(size), readError.localizedDescription ?: @"权限不足"],
                @"modified": attrs[NSFileModificationDate] ?: [NSDate date],
            }];
            continue;
        }

        NSDictionary *attrs = [fm attributesOfItemAtPath:diagPath error:nil];
        [results addObject:@{
            @"path": diagPath,
            @"content": content,
            @"modified": attrs[NSFileModificationDate] ?: [NSDate date],
        }];
    }
    return results;
}

// manager 侧：逐个读取容器里的规则文件并解析，输出自检结果。
// 用于区分「文件读不到」和「读到了但解析不出规则」这两种完全不同的故障。
+ (NSArray<NSDictionary<NSString *, id> *> *)probeContainerRuleFiles {
    NSMutableArray<NSDictionary<NSString *, id> *> *results = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];

    for (NSString *path in [self applicationContainerRulePaths]) {
        if (![fm fileExistsAtPath:path]) continue;

        NSMutableDictionary<NSString *, id> *item = [NSMutableDictionary dictionary];
        item[@"path"] = path;

        // stat 阶段就能看出属主/权限：open() EACCES 但 stat 成功时，
        // 十有八九是镜像文件 0600 + 属主与 manager 不同（root 注入进程写出的）。
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) == 0) {
            item[@"stat"] = [NSString stringWithFormat:@"uid=%u gid=%u mode=%04o mtime=%lld",
                             (unsigned)st.st_uid, (unsigned)st.st_gid,
                             (unsigned)(st.st_mode & 07777), (long long)st.st_mtimespec.tv_sec];
            item[@"bytes"] = @(st.st_size);
        } else {
            item[@"bytes"] = @"?";
        }

        NSError *err = nil;
        NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&err];
        if (!data) {
            // 保留 stat 得到的真实大小；只把读取错误补上。
            item[@"error"] = err.localizedDescription ?: @"读取失败（权限？）";
            [results addObject:item];
            continue;
        }
        item[@"bytes"] = @(data.length);

        NSUInteger snippetLength = MIN((NSUInteger)400, data.length);
        item[@"snippet"] = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, snippetLength)]
                                                encoding:NSUTF8StringEncoding] ?: @"(非 UTF-8)";

        NSError *jsonError = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
        if (!obj) {
            item[@"error"] = [NSString stringWithFormat:@"JSON 解析失败：%@", jsonError.localizedDescription ?: @"未知"];
        } else if (![obj isKindOfClass:NSArray.class]) {
            item[@"error"] = [NSString stringWithFormat:@"顶层不是数组，而是 %@", NSStringFromClass([obj class])];
        } else {
            NSArray *raw = (NSArray *)obj;
            NSUInteger parsed = 0;
            NSMutableArray<NSString *> *reasons = [NSMutableArray array];
            for (id entry in raw) {
                FLEXingRule *rule = [FLEXingRule fromDictionary:entry];
                if (rule) {
                    parsed++;
                } else {
                    [reasons addObject:@"fromDictionary 返回 nil"];
                }
            }
            item[@"total"] = @(raw.count);
            item[@"parsed"] = @(parsed);
            if (parsed == 0) {
                item[@"error"] = @"文件可读、JSON 是数组，但没有一条规则能解析";
            }
        }

        [results addObject:item];
    }
    return results;
}

// manager 侧：预先创建共享规则文件，并放开目录权限。
// 现状是目标 App 容器里的规则文件 manager 读不了（沙盒拒绝），只能让双方
// 读写同一份 jbroot 内的文件：注入侧的 ROOT_PATH_NS 恰好指向这里。
// 注入侧之前写失败，是因为对应目录不存在/不可写；manager 先建好并 chmod 0777 即可。
+ (BOOL)prepareSharedRuleStorage {
#ifdef FLEXING_MANAGER_APP
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *candidates = [self localRulesPathCandidates];

    for (NSString *path in candidates) {
        if ([fm fileExistsAtPath:path]) return YES;
    }

    for (NSString *path in candidates) {
        NSString *directory = [path stringByDeletingLastPathComponent];
        NSError *error = nil;
        if (![fm createDirectoryAtPath:directory
           withIntermediateDirectories:YES
                            attributes:@{NSFilePosixPermissions: @0777}
                                 error:&error]) {
            continue;
        }
        chmod(directory.fileSystemRepresentation, 0777);

        if ([@"[]" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
            chmod(path.fileSystemRepresentation, 0666);
            NSLog(@"[FlexPatch] 已创建共享规则文件：%@", path);
            return YES;
        }
    }
#endif
    return NO;
}

// 诊断：对每个候选路径做一次「父目录能否创建 / 文件能否写入」的实测，
// 用来看清 manager 到底能写哪条路径。
+ (NSString *)writeTestReport {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];

    for (NSString *path in [self localRulesPathCandidates]) {
        NSString *directory = [path stringByDeletingLastPathComponent];
        NSMutableString *line = [NSMutableString stringWithFormat:@"  %@\n", path];

        NSError *error = nil;
        BOOL dirOK = [fm createDirectoryAtPath:directory
                   withIntermediateDirectories:YES
                                    attributes:nil
                                         error:&error];
        [line appendFormat:@"    建目录：%@%@\n", dirOK ? @"成功" : @"失败",
         dirOK ? @"" : [NSString stringWithFormat:@"（%@）", error.localizedDescription ?: @"未知"]];

        NSString *probe = [directory stringByAppendingPathComponent:@".write_test"];
        NSError *writeError = nil;
        BOOL writeOK = [@"x" writeToFile:probe atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
        [line appendFormat:@"    写文件：%@%@", writeOK ? @"成功" : @"失败",
         writeOK ? @"" : [NSString stringWithFormat:@"（%@）", writeError.localizedDescription ?: @"未知"]];
        if (writeOK) [fm removeItemAtPath:probe error:nil];

        [lines addObject:line];
    }
    return [lines componentsJoinedByString:@"\n"];
}

// ─── 本地规则 CRUD ────────────────────────────────────────────────────────────

- (NSArray<FLEXingRule *> *)allLocalRules {
    [_lock lock];
    NSArray *copy = [_localRules copy];
    [_lock unlock];
    return copy;
}

- (FLEXingRule *)localRuleWithUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    [_lock lock];
    FLEXingRule *found = [self _localRuleWithUUIDLocked:uuid];
    [_lock unlock];
    return found;
}

- (FLEXingRule *)_localRuleWithUUIDLocked:(NSString *)uuid {
    for (FLEXingRule *rule in _localRules) {
        if ([rule.ruleUUID isEqualToString:uuid]) return rule;
    }
    return nil;
}

- (NSArray<FLEXingRule *> *)localRulesForBundle:(NSString *)bundleID {
    [_lock lock];
    NSArray *copy = [_localRules copy];
    [_lock unlock];
    NSMutableArray *result = [NSMutableArray array];
    for (FLEXingRule *r in copy) {
        if ([r.bundleIdentifier isEqualToString:bundleID]) [result addObject:r];
    }
    return result;
}

- (BOOL)saveLocalRule:(FLEXingRule *)rule error:(NSError *__autoreleasing *)error {
    if (!rule) return NO;
    NSRecursiveLock *ioLock = FLEXingRuleIOLock();
    [ioLock lock];
    NSUInteger enabledGeneration = [self _pendingEnabledGenerationSnapshot];
    BOOL saved = [self _saveLocalRuleLocked:rule error:error];
    [ioLock unlock];
    if (saved) [self _clearPendingEnabledIfGenerationMatches:enabledGeneration];
    return saved;
}

- (BOOL)_saveLocalRuleLocked:(FLEXingRule *)rule error:(NSError *__autoreleasing *)error {
    if (!rule) return NO;
    [_lock lock];
    // 启停正在等待落盘时，以内存里的最新状态为准：这次整条保存（详情页 / 置顶 / 动作）
    // 手里的对象可能是旧快照，直接写回会把刚拨的开关改回去。
    if (_hasPendingEnabledChanges && rule.ruleUUID.length > 0) {
        FLEXingRule *pending = [self _localRuleWithUUIDLocked:rule.ruleUUID];
        if (pending) rule.enabled = pending.enabled;
    }
    // 以 ruleUUID 为键，存在则更新，不存在则追加
    NSUInteger idx = [_localRules indexOfObjectPassingTest:^BOOL(FLEXingRule *r, NSUInteger i, BOOL *stop) {
        return [r.ruleUUID isEqualToString:rule.ruleUUID];
    }];
    if (idx != NSNotFound) {
        [_localRules replaceObjectAtIndex:idx withObject:rule];
    } else {
        [_localRules addObject:rule];
    }
    NSArray *snapshot = [_localRules copy];
    [_lock unlock];

#ifndef FLEXING_MANAGER_APP
    // 无论共享目录写没写成功，都在本进程沙盒留一份完整镜像。
    // manager 侧扫描每个 App 容器来发现规则（绕开 jbroot 前缀匹配问题），
    // 如果容器里没文件就永远读不到。删掉旧的单条 upsert——这里直接写完整快照，
    // 让容器文件与共享文件始终一致，manager 合并时也不会冲突。
    NSError *mirrorError = nil;
    BOOL mirrorOK = [self _writeRules:snapshot
                        toCandidates:@[[FLEXingRuleStore processLocalRulesPath]]
                               error:&mirrorError];
#endif

    NSError *sharedError = nil;
    BOOL sharedOK = [self _writeRules:snapshot
                        toCandidates:[FLEXingRuleStore localRulesPathCandidates]
                               error:&sharedError];

#ifndef FLEXING_MANAGER_APP
    // 关键诊断：把「这条规则写到哪了」落盘，manager 侧在「路径诊断」里直接可见。
    [FLEXingRuleStore appendProcessDiagnostic:[NSString stringWithFormat:
        @"[saveLocalRule] bundle=%@\n  uuid=%@\n  共享写入=%@\n  共享候选:\n%@\n  容器镜像=%@ (%@)\n%@",
        rule.bundleIdentifier ?: @"", rule.ruleUUID ?: @"",
        sharedOK ? @"成功" : [NSString stringWithFormat:@"失败：%@", sharedError.localizedDescription ?: @"未知"],
        [FLEXingRuleStore _describeCandidates:[FLEXingRuleStore localRulesPathCandidates]],
        mirrorOK ? @"成功" : [NSString stringWithFormat:@"失败：%@", mirrorError.localizedDescription ?: @"未知"],
        [FLEXingRuleStore processLocalRulesPath],
        [FLEXingRuleStore _describeCandidates:@[[FLEXingRuleStore processLocalRulesPath]]]]];
#endif

    if (sharedOK) {
        return YES;
    }

    // 注入进程写不了共享目录时，容器镜像已经在上面写了，规则在本 App 内仍会生效。
#ifdef FLEXING_MANAGER_APP
    // manager 不写容器，只能写共享
    if (error) *error = sharedError;
    return NO;
#else
    NSLog(@"[FlexPatch] 共享目录不可写，规则已镜像到本进程沙盒");
    return YES;
#endif
}

- (BOOL)saveLocalRules:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing *)error {
    NSRecursiveLock *ioLock = FLEXingRuleIOLock();
    [ioLock lock];
    NSUInteger enabledGeneration = [self _pendingEnabledGenerationSnapshot];
    BOOL saved = [self _saveLocalRulesLocked:rules error:error];
    [ioLock unlock];
    if (saved) [self _clearPendingEnabledIfGenerationMatches:enabledGeneration];
    return saved;
}

- (BOOL)_saveLocalRulesLocked:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing *)error {
    [_lock lock];
    NSMutableArray<FLEXingRule *> *newRules = [rules mutableCopy] ?: [NSMutableArray array];
    // 整表替换前先叠回「已改内存但还没落盘」的启停值，否则这次保存会把它们一起丢回旧值。
    if (_hasPendingEnabledChanges) {
        [self _applyEnabledStatesFromRules:_localRules toRules:newRules];
    }
    _localRules = newRules;
    NSArray *snapshot = [_localRules copy];
    [_lock unlock];
    return [self _writeRules:snapshot toCandidates:[FLEXingRuleStore localRulesPathCandidates] error:error];
}

- (BOOL)saveLocalRulesMerged:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing *)error {
    if (rules.count == 0) return YES;
    NSRecursiveLock *ioLock = FLEXingRuleIOLock();
    [ioLock lock];
    NSUInteger enabledGeneration = [self _pendingEnabledGenerationSnapshot];
    BOOL saved = [self _saveLocalRulesMergedLocked:rules error:error];
    [ioLock unlock];
    if (saved) [self _clearPendingEnabledIfGenerationMatches:enabledGeneration];
    return saved;
}

- (BOOL)_saveLocalRulesMergedLocked:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing *)error {
    if (rules.count == 0) return YES;

    [_lock lock];
    for (FLEXingRule *rule in rules) {
        if (!rule) continue;
        // 与 _saveLocalRuleLocked 一致：待落盘的启停值优先，批量合并不能把它们改回旧值。
        if (_hasPendingEnabledChanges && rule.ruleUUID.length > 0) {
            FLEXingRule *pending = [self _localRuleWithUUIDLocked:rule.ruleUUID];
            if (pending) rule.enabled = pending.enabled;
        }
        NSUInteger idx = [_localRules indexOfObjectPassingTest:^BOOL(FLEXingRule *r, NSUInteger i, BOOL *stop) {
            return [r.ruleUUID isEqualToString:rule.ruleUUID];
        }];
        if (idx != NSNotFound) {
            [_localRules replaceObjectAtIndex:idx withObject:rule];
        } else {
            [_localRules addObject:rule];
        }
    }
    NSArray *snapshot = [_localRules copy];
    [_lock unlock];

#ifndef FLEXING_MANAGER_APP
    // 与 saveLocalRule 一致：同步容器镜像，独立 App 才能从目标 App 沙盒导入。
    [self _writeRules:snapshot
        toCandidates:@[[FLEXingRuleStore processLocalRulesPath]]
               error:nil];
#endif

    NSError *sharedError = nil;
    BOOL sharedOK = [self _writeRules:snapshot
                        toCandidates:[FLEXingRuleStore localRulesPathCandidates]
                               error:&sharedError];

#ifndef FLEXING_MANAGER_APP
    [FLEXingRuleStore appendProcessDiagnostic:[NSString stringWithFormat:
        @"[saveLocalRulesMerged] bundle=%@\n  条数=%lu\n  共享写入=%@",
        rules.firstObject.bundleIdentifier ?: @"", (unsigned long)rules.count,
        sharedOK ? @"成功" : [NSString stringWithFormat:@"失败：%@",
                              sharedError.localizedDescription ?: @"未知"]]];
#endif

    if (sharedOK) return YES;
#ifdef FLEXING_MANAGER_APP
    if (error) *error = sharedError;
    return NO;
#else
    NSLog(@"[FlexPatch] 共享目录不可写，批量规则已镜像到本进程沙盒");
    return YES;
#endif
}

// ─── 启停：只改内存 + 合并落盘 ────────────────────────────────────────────────
// 旧实现是「拿调用方手里的规则对象整条 merge 回写」，有两个隐患：
//   · 对象可能是 store 重载前的旧快照，回写会把之后发生的修改覆盖掉；
//   · 延迟落盘期间再拨单条开关，批量任务会用它捕获的旧状态把这条改回去。
// 现在统一改成「按 UUID 改内存里的最新对象」+「落盘写当时的最新快照」。

- (NSUInteger)applyEnabled:(BOOL)enabled toRulesWithUUIDs:(NSArray<NSString *> *)uuids {
    if (uuids.count == 0) return 0;
    NSSet<NSString *> *targets = [NSSet setWithArray:uuids];
    return [self _applyEnabledLocked:enabled uuidSet:targets bundleID:nil];
}

- (NSUInteger)applyEnabled:(BOOL)enabled toRulesForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return 0;
    return [self _applyEnabledLocked:enabled uuidSet:nil bundleID:bundleID];
}

- (NSUInteger)applyEnabledRuleIDs:(NSArray<NSString *> *)enabledIDs
                  disabledRuleIDs:(NSArray<NSString *> *)disabledIDs {
    if (enabledIDs.count == 0 && disabledIDs.count == 0) return 0;
    NSSet<NSString *> *enabledSet = [NSSet setWithArray:enabledIDs];
    NSSet<NSString *> *disabledSet = [NSSet setWithArray:disabledIDs];
    NSUInteger changed = 0;

    [_lock lock];
    for (FLEXingRule *rule in _localRules) {
        if (rule.ruleUUID.length == 0) continue;
        BOOL targetEnabled;
        if ([enabledSet containsObject:rule.ruleUUID]) {
            targetEnabled = YES;
        } else if ([disabledSet containsObject:rule.ruleUUID]) {
            targetEnabled = NO;
        } else {
            continue;
        }
        if (rule.enabled == targetEnabled) continue;
        rule.enabled = targetEnabled;
        changed += 1;
    }
    if (changed > 0) {
        _hasPendingEnabledChanges = YES;
        _pendingEnabledGeneration += 1;
    }
    [_lock unlock];
    return changed;
}

/// 原子地把内存里命中的规则改成目标状态；uuidSet / bundleID 二选一。
- (NSUInteger)_applyEnabledLocked:(BOOL)enabled
                          uuidSet:(NSSet<NSString *> *)uuidSet
                         bundleID:(NSString *)bundleID {
    if (uuidSet.count == 0 && bundleID.length == 0) return 0;
    NSUInteger changed = 0;
    [_lock lock];
    for (FLEXingRule *rule in _localRules) {
        if (bundleID.length > 0) {
            if (![rule.bundleIdentifier isEqualToString:bundleID]) continue;
        } else {
            if (rule.ruleUUID.length == 0 || ![uuidSet containsObject:rule.ruleUUID]) continue;
        }
        if (rule.enabled == enabled) continue;
        rule.enabled = enabled;
        changed += 1;
    }
    if (changed > 0) {
        _hasPendingEnabledChanges = YES;
        _pendingEnabledGeneration += 1;
    }
    [_lock unlock];
    return changed;
}

- (NSUInteger)_pendingEnabledGenerationSnapshot {
    [_lock lock];
    NSUInteger generation = _pendingEnabledGeneration;
    [_lock unlock];
    return generation;
}

- (void)_clearPendingEnabledIfGenerationMatches:(NSUInteger)generation {
    [_lock lock];
    if (generation == _pendingEnabledGeneration) _hasPendingEnabledChanges = NO;
    [_lock unlock];
}

- (void)schedulePersistAfter:(NSTimeInterval)delay {
    [self schedulePersistAfter:delay completion:nil];
}

- (void)schedulePersistAfter:(NSTimeInterval)delay
                  completion:(void (^)(BOOL success, NSError *error))completion {
    @synchronized ([FLEXingRuleStore class]) {
        if (completion) [FLEXingRulePersistCallbackStorage() addObject:[completion copy]];
        if (FLEXingRulePersistScheduled) return;
        FLEXingRulePersistScheduled = YES;
    }
    NSTimeInterval safeDelay = delay > 0 ? delay : 0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(safeDelay * NSEC_PER_SEC)),
                   FLEXingRulePersistQueue(), ^{
        NSArray *callbacks;
        @synchronized ([FLEXingRuleStore class]) {
            FLEXingRulePersistScheduled = NO;
            callbacks = [FLEXingRulePersistCallbackStorage() copy];
            [FLEXingRulePersistCallbackStorage() removeAllObjects];
        }
        NSError *persistError = nil;
        BOOL success = [self persistCurrentRulesWithError:&persistError];
        if (callbacks.count == 0) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            for (void (^callback)(BOOL, NSError *) in callbacks) {
                callback(success, success ? nil : persistError);
            }
        });
    });
}

/// 把「当时内存里的最新规则」整表写一次（注入侧同时写容器镜像）。
/// 序列化放在后台队列执行，主线程只负责内存状态。
- (BOOL)persistCurrentRulesWithError:(NSError *__autoreleasing *)error {
    NSRecursiveLock *ioLock = FLEXingRuleIOLock();
    [ioLock lock];
    [_lock lock];
    // 没有待落盘的启停改动就不必整表写盘 / 广播 Darwin 通知。
    if (!_hasPendingEnabledChanges) {
        [_lock unlock];
        [ioLock unlock];
        return YES;
    }
    NSArray<FLEXingRule *> *snapshot = [_localRules copy];
    NSUInteger enabledGeneration = _pendingEnabledGeneration;
    [_lock unlock];

#ifndef FLEXING_MANAGER_APP
    [self _writeRules:snapshot
        toCandidates:@[[FLEXingRuleStore processLocalRulesPath]]
               error:nil];
#endif
    NSError *sharedError = nil;
    BOOL sharedOK = [self _writeRules:snapshot
                        toCandidates:[FLEXingRuleStore localRulesPathCandidates]
                               error:&sharedError];
    if (sharedOK) [self _clearPendingEnabledIfGenerationMatches:enabledGeneration];
    [ioLock unlock];

    if (sharedOK) return YES;
#ifdef FLEXING_MANAGER_APP
    if (error) *error = sharedError;
    return NO;
#else
    NSLog(@"[FlexPatch] 共享目录不可写，启停状态已镜像到本进程沙盒");
    return YES;
#endif
}

+ (CFAbsoluteTime)lastRuleWriteTime {
    return FLEXingLastRuleWriteTime;
}

- (BOOL)deleteLocalRuleWithUUID:(NSString *)uuid error:(NSError *__autoreleasing *)error {
    NSRecursiveLock *ioLock = FLEXingRuleIOLock();
    [ioLock lock];
    NSUInteger enabledGeneration = [self _pendingEnabledGenerationSnapshot];
    BOOL deleted = [self _deleteLocalRuleWithUUIDLocked:uuid error:error];
    [ioLock unlock];
    if (deleted) [self _clearPendingEnabledIfGenerationMatches:enabledGeneration];
    return deleted;
}

- (BOOL)_deleteLocalRuleWithUUIDLocked:(NSString *)uuid error:(NSError *__autoreleasing *)error {
    [_lock lock];
    FLEXingRule *target = nil;
    for (FLEXingRule *r in _localRules) {
        if ([r.ruleUUID isEqualToString:uuid]) {
            target = r;
            break;
        }
    }
    [_localRules filterUsingPredicate:[NSPredicate predicateWithFormat:@"ruleUUID != %@", uuid]];
    NSArray *snapshot = [_localRules copy];
    [_lock unlock];

    // 必须在内存过滤前拿到规则对象，过滤后无法再取到被删规则的内容。
    if (target) [self recordDeletionForRule:target];

#ifndef FLEXING_MANAGER_APP
    // 与 saveLocalRule 对称：无论共享写没写成功，都同步容器镜像（完整快照）。
    [self _writeRules:snapshot toCandidates:@[[FLEXingRuleStore processLocalRulesPath]] error:nil];
#endif

    NSError *sharedError = nil;
    if ([self _writeRules:snapshot toCandidates:[FLEXingRuleStore localRulesPathCandidates] error:&sharedError]) {
        return YES;
    }

#ifdef FLEXING_MANAGER_APP
    if (error) *error = sharedError;
    return NO;
#else
    NSLog(@"[FlexPatch] 共享目录不可写，已从本进程沙盒移除规则：%@", uuid);
    return YES;
#endif
}

// 批量删除：与 deleteLocalRuleWithUUID 对称，但整批只做一次内存过滤 + 一次落盘，
// 避免逐条删除时每条都触发完整 JSON 序列化 + 原子写盘（N 条 = 2N 次写盘）造成主线程卡顿。
- (BOOL)deleteLocalRulesWithUUIDs:(NSArray<NSString *> *)uuids error:(NSError *__autoreleasing *)error {
    if (uuids.count == 0) return YES;
    NSRecursiveLock *ioLock = FLEXingRuleIOLock();
    [ioLock lock];
    NSUInteger enabledGeneration = [self _pendingEnabledGenerationSnapshot];
    BOOL deleted = [self _deleteLocalRulesWithUUIDsLocked:uuids error:error];
    [ioLock unlock];
    if (deleted) [self _clearPendingEnabledIfGenerationMatches:enabledGeneration];
    return deleted;
}

- (BOOL)_deleteLocalRulesWithUUIDsLocked:(NSArray<NSString *> *)uuids
                                   error:(NSError *__autoreleasing *)error {
    if (uuids.count == 0) return YES;
    NSSet<NSString *> *uuidSet = [NSSet setWithArray:uuids];
    [_lock lock];
    NSMutableArray<FLEXingRule *> *targets = [NSMutableArray array];
    for (FLEXingRule *r in _localRules) {
        if ([uuidSet containsObject:r.ruleUUID]) [targets addObject:r];
    }
    [_localRules filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(FLEXingRule *r, NSDictionary *bindings) {
        return ![uuidSet containsObject:r.ruleUUID];
    }]];
    NSArray *snapshot = [_localRules copy];
    [_lock unlock];

    // 批量留痕一次落盘：逐条写会在几十条规则时产生几十次 JSON 序列化 + 写盘。
    if (targets.count > 0) [self recordDeletionsForRules:targets];

#ifndef FLEXING_MANAGER_APP
    [self _writeRules:snapshot toCandidates:@[[FLEXingRuleStore processLocalRulesPath]] error:nil];
#endif

    NSError *sharedError = nil;
    if ([self _writeRules:snapshot toCandidates:[FLEXingRuleStore localRulesPathCandidates] error:&sharedError]) {
        return YES;
    }
#ifdef FLEXING_MANAGER_APP
    if (error) *error = sharedError;
    return NO;
#else
    NSLog(@"[FlexPatch] 共享目录不可写，已批量移除 %lu 条规则", (unsigned long)uuids.count);
    return YES;
#endif
}

// ─── 删除留痕（元素评分器的历史反馈） ─────────────────────────────────────────
// 只追加 deleted 记录，用于给"曾被用户删过的同类元素"降权；不是规则数据，
// 因此写盘时必须跳过 FLEXingRulesChangedNotification，避免触发规则热重载。

static NSString * const kFLEXingHistoryEventDeleted = @"deleted";

+ (NSArray<NSDictionary *> *)_loadHistoryRecordsFromNewestCandidate {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *newestPath = nil;
    NSDate *newestDate = nil;
    for (NSString *path in [self actionHistoryPathCandidates]) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if (!attrs) continue;
        NSDate *modified = attrs[NSFileModificationDate] ?: [NSDate distantPast];
        if (newestPath == nil || [modified compare:newestDate] == NSOrderedDescending) {
            newestPath = path;
            newestDate = modified;
        }
    }
    if (newestPath.length == 0) return @[];

    NSData *data = [NSData dataWithContentsOfFile:newestPath];
    if (!data) return @[];

    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:NSArray.class]) return @[];

    NSMutableArray<NSDictionary *> *records = [NSMutableArray array];
    for (id item in (NSArray *)obj) {
        if ([item isKindOfClass:NSDictionary.class]) [records addObject:item];
    }
    return records;
}

- (void)recordDeletionForRule:(FLEXingRule *)rule {
    if (!rule) return;
    [self recordDeletionsForRules:@[rule]];
}

- (void)recordDeletionsForRules:(NSArray<FLEXingRule *> *)rules {
    if (rules.count == 0) return;

    @try {
        NSMutableArray<NSDictionary *> *records =
            [[[self class] _loadHistoryRecordsFromNewestCandidate] mutableCopy];
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

        for (FLEXingRule *rule in rules) {
            if (!rule) continue;
            [records addObject:@{
                @"schemaVersion": @1,
                @"bundleIdentifier": rule.bundleIdentifier ?: @"",
                @"deduplicationKey": [rule deduplicationKey] ?: @"",
                @"className": rule.className ?: @"",
                @"layer": @(rule.layer),
                @"ruleAction": @(rule.action),
                @"event": kFLEXingHistoryEventDeleted,
                @"timestamp": @(now),
            }];
        }

        NSData *data = [NSJSONSerialization dataWithJSONObject:records
                                                       options:NSJSONWritingPrettyPrinted
                                                         error:nil];
        if (!data) return;

        // 留痕写失败不阻断删除：删除是用户明确操作，优先保证规则本身被移除。
        for (NSString *path in [[self class] actionHistoryPathCandidates]) {
            if ([self _writeData:data toPath:path postNotification:NO error:nil]) break;
        }

        // 写入后让索引缓存立即失效。
        self.historyIndexCache = nil;
        self.historyIndexMTime = nil;

        // 删除规则不等于确认误判：可能是规则过期、无效、重复或用户清理。
        // D13 的误判样本只允许通过「明确标记误判」的独立交互写入。

    } @catch (NSException *exception) {
        NSLog(@"[FlexPatch] 写入删除留痕失败：%@", exception.reason ?: @"未知异常");
    }
}

- (BOOL)wasEverDeletedForDeduplicationKey:(NSString *)deduplicationKey bundleID:(NSString *)bundleID {
    if (deduplicationKey.length == 0) return NO;
    NSString *indexKey = [NSString stringWithFormat:@"%@|%@", bundleID ?: @"", deduplicationKey];
    return [self _historyIndex][indexKey] != nil;
}

- (NSDictionary<NSString *, NSNumber *> *)_historyIndex {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDate *newestMTime = nil;
    for (NSString *path in [FLEXingRuleStore actionHistoryPathCandidates]) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if (!attrs) continue;
        NSDate *modified = attrs[NSFileModificationDate];
        if (modified && (!newestMTime || [modified compare:newestMTime] == NSOrderedDescending)) {
            newestMTime = modified;
        }
    }

    if (!newestMTime) {
        self.historyIndexCache = nil;
        self.historyIndexMTime = nil;
        return @{};
    }
    if (self.historyIndexCache && self.historyIndexMTime &&
        [self.historyIndexMTime isEqualToDate:newestMTime]) {
        return self.historyIndexCache;
    }

    NSMutableDictionary<NSString *, NSNumber *> *index = [NSMutableDictionary dictionary];
    for (NSDictionary *record in [[self class] _loadHistoryRecordsFromNewestCandidate]) {
        NSString *event = record[@"event"];
        if (![event isEqualToString:kFLEXingHistoryEventDeleted]) continue;
        NSString *bundle = record[@"bundleIdentifier"] ?: @"";
        NSString *key = record[@"deduplicationKey"] ?: @"";
        if (key.length == 0) continue;
        index[[NSString stringWithFormat:@"%@|%@", bundle, key]] = @1;
    }

    self.historyIndexCache = index;
    self.historyIndexMTime = newestMTime;
    return index;
}

#pragma mark - 采纳率历史（D13 双事件）

/// 注入进程只写本进程容器，绝不 read-modify-write 共享 plist；管理 App 写共享候选里
/// 第一个父目录存在的路径。两侧文件互不覆盖，读取时统一扫描合并。
- (NSString *)_outcomeWritePath {
#ifdef FLEXING_MANAGER_APP
    for (NSString *path in [FLEXingRuleStore outcomeHistoryPathCandidates]) {
        NSString *directory = [path stringByDeletingLastPathComponent];
        if ([[NSFileManager defaultManager] fileExistsAtPath:directory]) return path;
    }
    return [FLEXingRuleStore outcomeHistoryPath];
#else
    return [FLEXingRuleStore processOutcomeHistoryPath];
#endif
}

- (NSArray<NSString *> *)_allOutcomeReadPaths {
    NSMutableArray<NSString *> *paths =
        [[FLEXingRuleStore outcomeHistoryPathCandidates] mutableCopy] ?: [NSMutableArray array];
    for (NSString *path in [FLEXingRuleStore applicationContainerOutcomePaths]) {
        if (![paths containsObject:path]) [paths addObject:path];
    }
    return paths;
}

- (NSArray<NSDictionary *> *)_loadOutcomeRecords {
    NSMutableArray<NSDictionary *> *all = [NSMutableArray array];
    for (NSString *path in [self _allOutcomeReadPaths]) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) continue;
        id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![object isKindOfClass:NSArray.class]) continue;
        for (id item in (NSArray *)object) {
            if ([item isKindOfClass:NSDictionary.class]) [all addObject:item];
        }
    }
    return all;
}

/// 全库索引按所有候选文件的最大 mtime 失效：注入侧写自己容器后，管理 App 下次
/// 读取时能立刻看到新事件，不依赖 Darwin 通知。
- (NSDictionary<NSString *, NSArray<NSNumber *> *> *)_outcomeIndex {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    // 同一扫描批次里几百个候选会连续查询，1 秒内直接复用索引；
    // 写入事件时缓存被清空，因此不会读到过期数据。
    if (self.outcomeIndexCache && (now - self.outcomeIndexCheckedAt) < 1.0) {
        return self.outcomeIndexCache;
    }
    self.outcomeIndexCheckedAt = now;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDate *newestMTime = nil;
    for (NSString *path in [self _allOutcomeReadPaths]) {
        NSDate *modified = [fm attributesOfItemAtPath:path error:nil][NSFileModificationDate];
        if (modified && (!newestMTime || [modified compare:newestMTime] == NSOrderedDescending)) {
            newestMTime = modified;
        }
    }
    if (!newestMTime) {
        self.outcomeIndexCache = nil;
        self.outcomeIndexMTime = nil;
        return @{};
    }
    if (self.outcomeIndexCache && self.outcomeIndexMTime &&
        [self.outcomeIndexMTime isEqualToDate:newestMTime]) {
        return self.outcomeIndexCache;
    }

    NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *index = [NSMutableDictionary dictionary];
    for (NSDictionary *record in [self _loadOutcomeRecords]) {
        NSString *bundle = record[@"bundleIdentifier"] ?: @"";
        NSString *key = record[@"deduplicationKey"] ?: @"";
        NSNumber *event = record[@"eventType"];
        if (key.length == 0 || ![event isKindOfClass:NSNumber.class]) continue;
        NSString *indexKey = [NSString stringWithFormat:@"%@|%@", bundle, key];
        NSArray<NSNumber *> *pair = index[indexKey] ?: @[@0, @0];
        NSInteger confirm = pair[0].integerValue;
        NSInteger reject = pair[1].integerValue;
        if (event.integerValue == FLEXingRuleOutcomeEventConfirmAd) confirm++;
        else if (event.integerValue == FLEXingRuleOutcomeEventConfirmFalsePositive &&
                 [record[@"schemaVersion"] integerValue] >= 2) reject++;
        // schemaVersion=1 的历史「误判」事件由旧版删除规则自动生成，
        // 删除不代表用户确认误判，迁移时不再计入 D13 负样本。
        index[indexKey] = @[@(confirm), @(reject)];
    }
    self.outcomeIndexCache = index;
    self.outcomeIndexMTime = newestMTime;
    return index;
}

- (void)_appendOutcomeRecords:(NSArray<NSDictionary *> *)records {
    if (records.count == 0) return;
    @try {
        NSString *path = [self _outcomeWritePath];
        if (path.length == 0) return;
        NSString *directory = [path stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                 withIntermediateDirectories:YES attributes:nil error:nil];

        NSMutableArray *all = [NSMutableArray array];
        NSData *existing = [NSData dataWithContentsOfFile:path];
        if (existing) {
            id object = [NSJSONSerialization JSONObjectWithData:existing options:0 error:nil];
            if ([object isKindOfClass:NSArray.class]) [all addObjectsFromArray:object];
        }
        [all addObjectsFromArray:records];
        // 单文件上限 500 条：长期积累不让读取变成主线程负担。
        if (all.count > 500) {
            [all removeObjectsInRange:NSMakeRange(0, all.count - 500)];
        }
        NSData *data = [NSJSONSerialization dataWithJSONObject:all options:0 error:nil];
        if (!data) return;
        // 不发 FLEXingRulesChangedNotification：这不是规则数据，不能触发热重载。
        [self _writeData:data toPath:path postNotification:NO error:nil];
        self.outcomeIndexCache = nil;
        self.outcomeIndexMTime = nil;
        self.outcomeIndexCheckedAt = 0;
    } @catch (NSException *exception) {
        NSLog(@"[FlexPatch] 写入采纳率事件失败：%@", exception.reason ?: @"未知异常");
    }
}

- (void)recordOutcomeForDeduplicationKey:(NSString *)deduplicationKey
                                bundleID:(NSString *)bundleID
                                   event:(FLEXingRuleOutcomeEvent)event {
    if (deduplicationKey.length == 0) return;
    [self recordOutcomesForDeduplicationKeys:@[deduplicationKey]
                                    bundleID:bundleID event:event];
}

- (void)recordOutcomesForDeduplicationKeys:(NSArray<NSString *> *)deduplicationKeys
                                  bundleID:(NSString *)bundleID
                                     event:(FLEXingRuleOutcomeEvent)event {
    if (deduplicationKeys.count == 0) return;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSMutableArray<NSDictionary *> *records = [NSMutableArray array];
    for (NSString *key in deduplicationKeys) {
        if (![key isKindOfClass:NSString.class] || key.length == 0) continue;
        [records addObject:@{
            @"schemaVersion": @2,
            @"bundleIdentifier": bundleID ?: @"",
            @"deduplicationKey": key,
            @"eventType": @(event),
            @"timestamp": @(now),
        }];
    }
    [self _appendOutcomeRecords:records];
}

- (FLEXingRuleOutcomeSummary *)outcomeSummaryForDeduplicationKey:(NSString *)deduplicationKey
                                                        bundleID:(NSString *)bundleID {
    FLEXingRuleOutcomeSummary *summary = [FLEXingRuleOutcomeSummary new];
    summary.acceptanceRate = 0.5;
    if (deduplicationKey.length == 0) return summary;

    NSString *indexKey = [NSString stringWithFormat:@"%@|%@",
                          bundleID ?: @"", deduplicationKey];
    NSArray<NSNumber *> *pair = [self _outcomeIndex][indexKey];
    if (pair.count != 2) return summary;
    summary.confirmCount = pair[0].integerValue;
    summary.rejectCount = pair[1].integerValue;
    NSInteger total = summary.confirmCount + summary.rejectCount;
    if (total >= 2) {
        summary.hasEnoughSamples = YES;
        summary.acceptanceRate = (CGFloat)summary.confirmCount / (CGFloat)total;
    }
    return summary;
}


/// 单个 App 的全部规则（仅本地），用于 UI 列表展示。
- (NSArray<FLEXingRule *> *)displayRulesForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return @[];
    [_lock lock];
    NSMutableArray<FLEXingRule *> *result = [NSMutableArray array];
    for (FLEXingRule *rule in _localRules) {
        if ([rule.bundleIdentifier isEqualToString:bundleID]) [result addObject:rule];
    }
    [_lock unlock];
    return result;
}

- (FLEXingRuleSnapshot *)mergedSnapshotForBundle:(NSString *)bundleID {
    [_lock lock];
    NSArray<FLEXingRule *> *local = [_localRules copy];
    [_lock unlock];

    NSMutableDictionary<NSString *, FLEXingRule *> *merged = [NSMutableDictionary dictionary];
    for (FLEXingRule *r in local) {
        if (![r.bundleIdentifier isEqualToString:bundleID]) continue;
        if (!r.enabled) continue;
        // abiValidated 检查由 FLEXingUnitEngine 在安装时做，这里不过滤（允许 UI 展示未验证规则）
        merged[[r deduplicationKey]] = r;
        // 也以 ruleUUID 为备用键，确保同 UUID 不出现两次
        merged[r.ruleUUID] = r;
    }

    // 3. 收集去重后的唯一规则（同一对象可能以 key 和 uuid 两个 key 存在，需去重）
    NSMutableSet *seen = [NSMutableSet set];
    NSMutableArray<FLEXingRule *> *result = [NSMutableArray array];
    for (FLEXingRule *r in merged.allValues) {
        if ([seen containsObject:r.ruleUUID]) continue;
        [seen addObject:r.ruleUUID];
        [result addObject:r];
    }

    // 4. 按 layer 升序排序（L1 → L2 → L3），保证执行顺序
    [result sortUsingComparator:^NSComparisonResult(FLEXingRule *a, FLEXingRule *b) {
        if (a.layer != b.layer) return a.layer < b.layer ? NSOrderedAscending : NSOrderedDescending;
        return [a.ruleUUID compare:b.ruleUUID];
    }];

    return [FLEXingRuleSnapshot snapshotWithRules:result];
}

- (FLEXingRuleSnapshot *)mergedSnapshotForCurrentBundle {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    return [self mergedSnapshotForBundle:bundleID];
}

- (BOOL)hasEnabledRulesForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return NO;
    // 只判断有无，不构建、不排序完整快照：命中第一条即可返回。
    [_lock lock];
    BOOL has = NO;
    for (FLEXingRule *rule in _localRules) {
        if (rule.enabled && [rule.bundleIdentifier isEqualToString:bundleID]) {
            has = YES;
            break;
        }
    }
    [_lock unlock];
    return has;
}

// ─── Flex3 patches.plist 导入 ────────────────────────────────────────────────

static NSString *FLEXingFlex3ValueString(NSDictionary *override, BOOL objectValue) {
    NSDictionary *valueDict = [override[@"value"] isKindOfClass:[NSDictionary class]]
        ? override[@"value"] : nil;
    id value = valueDict[@"value"];

    if ([value isKindOfClass:[NSString class]]) return value;
    if ([value isKindOfClass:[NSNumber class]]) {
        if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) {
            return [value boolValue] ? @"1" : @"0";
        }
        return [value stringValue];
    }
    if (!value || value == [NSNull null]) {
        return objectValue ? @"(FLNULL)" : @"0";
    }
    return [value description];
}

static FLEXingRuleValueType FLEXingFlex3ValueType(NSDictionary *override,
                                                  NSString *typeEncoding,
                                                  BOOL forArgument) {
    NSDictionary *typeDict = [override[@"type"] isKindOfClass:[NSDictionary class]]
        ? override[@"type"] : nil;
    NSNumber *typeNumber = typeDict[@"type"];
    NSInteger type = [typeNumber isKindOfClass:[NSNumber class]] ? typeNumber.integerValue : 0;

    if (type == 6) return FLEXingRuleValueTypeBoolean;   // BOOL
    if (type == 1) return FLEXingRuleValueTypeString;    // id / 对象

    if (!forArgument && typeEncoding.length > 0) {
        char ret = typeEncoding.UTF8String[0];
        if (ret == 'B' || ret == 'c') return FLEXingRuleValueTypeBoolean;
        if (ret == 'f' || ret == 'd') return FLEXingRuleValueTypeFloating;
        if (ret == '@') return FLEXingRuleValueTypeString;
        if (ret == 'v') return FLEXingRuleValueTypeVoid;
    }
    if (type == 14) return FLEXingRuleValueTypeFloating; // double
    return FLEXingRuleValueTypeInteger;
}

+ (nullable NSArray<FLEXingRule *> *)rulesFromFlex3PlistData:(NSData *)data
                                                    skipped:(NSUInteger *)skippedCount {
    if (data.length == 0) return nil;

    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                         options:NSPropertyListImmutable
                                                          format:NULL
                                                           error:NULL];
    if (![plist isKindOfClass:[NSDictionary class]]) return nil;

    NSArray *patches = ((NSDictionary *)plist)[@"patches"];
    if (![patches isKindOfClass:[NSArray class]]) return nil;

    NSMutableArray<FLEXingRule *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seenKeys = [NSMutableSet set];
    NSUInteger skipped = 0;

    for (id patchObject in patches) {
        if (![patchObject isKindOfClass:[NSDictionary class]]) {
            skipped++;
            continue;
        }
        NSDictionary *patch = patchObject;

        NSString *bundleID = patch[@"appIdentifier"];
        NSArray *units = [patch[@"units"] isKindOfClass:[NSArray class]] ? patch[@"units"] : nil;
        if (![bundleID isKindOfClass:[NSString class]] || bundleID.length == 0) {
            skipped += units.count > 0 ? units.count : 1;
            continue;
        }
        if (!units) continue;

        NSString *patchName = [patch[@"name"] isKindOfClass:[NSString class]] ? patch[@"name"] : nil;
        BOOL patchEnabled = [patch[@"switchedOn"] boolValue];

        for (id unitObject in units) {
            if (![unitObject isKindOfClass:[NSDictionary class]]) {
                skipped++;
                continue;
            }
            NSDictionary *unit = unitObject;
            NSDictionary *method = [unit[@"methodObjc"] isKindOfClass:[NSDictionary class]]
                ? unit[@"methodObjc"] : nil;
            if (!method) {
                skipped++;
                continue;
            }

            NSString *className = method[@"className"];
            NSString *selector = method[@"selector"];
            if (![className isKindOfClass:[NSString class]] || className.length == 0 ||
                ![selector isKindOfClass:[NSString class]] || selector.length == 0) {
                skipped++;
                continue;
            }

            BOOL isClassMethod = [method[@"prefix"] isEqualToString:@"+"];
            NSString *dedupeKey = [NSString stringWithFormat:@"%@|%@|%@|%d",
                                   bundleID, className, selector, isClassMethod];
            if ([seenKeys containsObject:dedupeKey]) {
                skipped++;
                continue;
            }
            [seenKeys addObject:dedupeKey];

            NSString *typeEncoding = [method[@"typeEncoding"] isKindOfClass:[NSString class]]
                ? method[@"typeEncoding"] : @"";

            // Flex3 约定：argument 0 = 返回值，argument 1+ = 第 N 个参数。
            NSArray *overrides = [unit[@"overrides"] isKindOfClass:[NSArray class]]
                ? unit[@"overrides"] : @[];
            NSDictionary *returnOverride = nil;
            NSDictionary *argumentOverride = nil;
            for (id overrideObject in overrides) {
                if (![overrideObject isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *override = overrideObject;
                NSInteger argument = [override[@"argument"] integerValue];
                if (argument == 0) returnOverride = override;
                else if (!argumentOverride) argumentOverride = override;
            }

            FLEXingRule *rule = [FLEXingRule new];
            rule.ruleUUID = [[NSUUID UUID] UUIDString];
            rule.schemaVersion = FLEXingRuleCurrentSchemaVersion;
            rule.bundleIdentifier = bundleID;
            rule.layer = FLEXingRuleLayerL1;
            rule.className = className;
            rule.selector = selector;
            rule.isClassMethod = isClassMethod;
            rule.typeEncoding = typeEncoding;
            rule.abiValidated = YES;
            rule.enabled = patchEnabled;
            rule.source = FLEXingRuleSourceLocal;
            rule.installPhase = FLEXingRuleInstallPhaseOnClassLoad;
            rule.scope = FLEXingRuleScopePersistent;
            rule.name = [unit[@"name"] isKindOfClass:[NSString class]]
                ? unit[@"name"]
                : [NSString stringWithFormat:@"%@%@", isClassMethod ? @"+" : @"-", selector];
            rule.note = patchName;

            if (returnOverride) {
                FLEXingRuleValueType valueType = FLEXingFlex3ValueType(returnOverride,
                                                                      typeEncoding, NO);
                rule.valueType = valueType;
                if (valueType == FLEXingRuleValueTypeVoid) {
                    rule.action = FLEXingRuleActionSkip;
                    rule.value = nil;
                } else {
                    rule.action = FLEXingRuleActionReturnValue;
                    rule.value = FLEXingFlex3ValueString(returnOverride,
                                                         valueType == FLEXingRuleValueTypeString);
                }
            } else if (argumentOverride) {
                rule.action = FLEXingRuleActionSetArgument;
                rule.argumentIndex = [argumentOverride[@"argument"] integerValue];
                rule.valueType = FLEXingFlex3ValueType(argumentOverride, typeEncoding, YES);
                rule.value = FLEXingFlex3ValueString(argumentOverride,
                                                     rule.valueType == FLEXingRuleValueTypeString);
            } else {
                rule.action = FLEXingRuleActionSkip;
                rule.valueType = FLEXingRuleValueTypeVoid;
                rule.value = nil;
            }

            [result addObject:rule];
        }
    }

    if (skippedCount) *skippedCount = skipped;
    return result;
}

// ─── 已建规则索引 ────────────────────────────────────────────────────────

NSString *FLEXingRuleMethodIndexKey(NSString *className, NSString *selector, BOOL isClassMethod) {
    return [NSString stringWithFormat:@"%@#%@#%d",
            className ?: @"", selector ?: @"", isClassMethod ? 1 : 0];
}

/// 本地里属于该 bundle 的规则（只读内存快照）。
- (NSArray<FLEXingRule *> *)_allRulesForIndexInBundle:(NSString *)bundleID {
    [_lock lock];
    NSArray<FLEXingRule *> *local = [_localRules copy];
    [_lock unlock];
    NSMutableArray<FLEXingRule *> *result = [NSMutableArray array];
    for (FLEXingRule *r in local) {
        if (bundleID.length == 0 || [r.bundleIdentifier isEqualToString:bundleID]) [result addObject:r];
    }
    return result;
}

- (NSDictionary<NSString *, NSNumber *> *)methodRuleCountsForBundle:(NSString *)bundleID {
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    for (FLEXingRule *r in [self _allRulesForIndexInBundle:bundleID]) {
        if (r.layer != FLEXingRuleLayerL1 || r.className.length == 0 || r.selector.length == 0) continue;
        NSString *key = FLEXingRuleMethodIndexKey(r.className, r.selector, r.isClassMethod);
        counts[key] = @(counts[key].integerValue + 1);
    }
    return counts;
}

- (NSDictionary<NSString *, NSNumber *> *)classRuleCountsForBundle:(NSString *)bundleID {
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    for (FLEXingRule *r in [self _allRulesForIndexInBundle:bundleID]) {
        if (r.className.length == 0) continue;
        counts[r.className] = @(counts[r.className].integerValue + 1);
    }
    return counts;
}

@end
