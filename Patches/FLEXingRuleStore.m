//
//  FLEXingRuleStore.m
//  FlexPatch
//

#import "FLEXingRuleStore.h"
#import "FLEXingSubscriptionManager.h"
#import "Shared/FLEXingConfig.h"
#import <sys/stat.h>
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
@property (nonatomic, strong) NSMutableArray<FLEXingRule *> *subscribedRules;
@property (nonatomic, strong) NSLock *lock;
/// 删除留痕索引缓存（bundle|dedupKey → 1），按文件 mtime 失效。
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *historyIndexCache;
@property (nonatomic, strong) NSDate *historyIndexMTime;
/// 采纳率事件索引缓存：key = bundle|dedupKey → [确认数, 误判数]，按所有候选文件最大 mtime 失效。
@property (nonatomic, strong) NSDictionary<NSString *, NSArray<NSNumber *> *> *outcomeIndexCache;
@property (nonatomic, strong) NSDate *outcomeIndexMTime;
/// 扫描批次内节流：1 秒内复用索引，避免每个候选都 stat 全部容器路径（ads 卡顿成因）。
@property (nonatomic) NSTimeInterval outcomeIndexCheckedAt;
/// 订阅源顺序缓存（执行快照用）：只读文件，按 mtime 失效。
/// hasEnabledRulesForBundle 会被占位自愈模块在布局期反复调用，不能每次都读盘。
@property (nonatomic, strong) NSArray<NSDictionary<NSString *, id> *> *subscriptionOrderCache;
@property (nonatomic, strong) NSDate *subscriptionOrderCacheMTime;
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
    _subscribedRules = [NSMutableArray array];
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

+ (NSString *)subscribedRulesPath {
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.roothide.flexpatch.subscribed-rules.json");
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

+ (NSArray<NSString *> *)subscribedRulesPathCandidates {
    return FLEXingRulePathCandidates([self subscribedRulesPath]);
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
    NSMutableArray<FLEXingRule *> *merged =
        [store _loadNewestRulesFromCandidates:[self localRulesPathCandidates]];
    // 合并前快照：用于判断容器里的规则是否真的带来了变化。
    NSArray<FLEXingRule *> *before = [merged copy];

    NSMutableArray<NSString *> *importedPaths = [NSMutableArray array];
    NSMutableArray<NSString *> *readFailures = [NSMutableArray array];
    NSUInteger foundFiles = 0;
    NSUInteger importedCount = 0;

    for (NSString *path in containerPaths) {
        if (![fileManager fileExistsAtPath:path]) {
            continue;
        }
        foundFiles++;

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

        for (FLEXingRule *rule in rules) {
            // 以 ruleUUID 合并：不同 UUID 的规则一律保留。
            // 旧实现按 deduplicationKey 合并，同类的多条元素规则（例如同一页面
            // 批量添加多个 UIButton）去重键相同，会互相覆盖，表现为“规则添加
            // 多了以后有些条目在列表里消失”。UUID 才是规则的身份标识。
            NSUInteger index = NSNotFound;
            if (rule.ruleUUID.length > 0) {
                for (NSUInteger i = 0; i < merged.count; i++) {
                    if ([merged[i].ruleUUID isEqualToString:rule.ruleUUID]) {
                        index = i;
                        break;
                    }
                }
            } else {
                // 极旧数据没有 UUID：退回去重键，避免每轮导入重复追加同一目标。
                for (NSUInteger i = 0; i < merged.count; i++) {
                    if ([[merged[i] deduplicationKey] isEqualToString:[rule deduplicationKey]]) {
                        index = i;
                        break;
                    }
                }
            }
            if (index != NSNotFound) {
                // 同一 UUID 以注入端版本为准，但保留共享列表里的 UUID，
                // 避免同步后规则“换 id”导致目标 App 侧重复安装。
                NSDictionary *beforeDict = [merged[index] toDictionary];
                NSString *keptUUID = merged[index].ruleUUID;
                rule.ruleUUID = keptUUID;
                merged[index] = rule;
                if (![beforeDict isEqualToDictionary:[rule toDictionary]]) {
                    importedCount++;
                }
            } else {
                [merged addObject:rule];
                importedCount++;
            }
        }
        [importedPaths addObject:path];
    }

    NSMutableDictionary<NSString *, id> *report = [NSMutableDictionary dictionary];
    report[@"containers"] = @(containerPaths.count);
    report[@"files"] = @(foundFiles);
    report[@"imported"] = @(importedCount);
    if (readFailures.count > 0) {
        report[@"readFailures"] = [readFailures copy];
    }

    if (importedCount == 0) {
        // 只有读取失败时保留容器副本并提示；规则完全一致的情况也算导入完成
        // （镜像清理不了没关系，下一轮会因内容相同而收敛为 0）。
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
    store.localRules = merged;
    [store.lock unlock];

    if (persisted) {
        // 共享写成功后再清理沙盒副本，失败时宁可重复导入也不丢规则。
        for (NSString *path in importedPaths) {
            [fileManager removeItemAtPath:path error:nil];
        }
    }
    report[@"persisted"] = @(persisted);
    NSLog(@"[FlexPatch] 已从目标 App 沙盒导入 %lu 条规则（检查 %lu 个容器 / %lu 份文件，%@）",
          (unsigned long)importedCount, (unsigned long)containerPaths.count, (unsigned long)foundFiles,
          persisted ? @"已写入共享文件" : @"仅本次会话可见");
    return report;
#else
    return @{@"containers": @0, @"files": @0, @"imported": @0};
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
    [_lock lock];
    _localRules      = [self _loadRulesFromCandidates:[FLEXingRuleStore localRulesPathCandidates]
                                           localPath:[FLEXingRuleStore processLocalRulesPath]];
    _subscribedRules = [self _loadRulesFromCandidates:[FLEXingRuleStore subscribedRulesPathCandidates]
                                           localPath:@""];
    // 来源以「文件归属」为准：本地文件里的规则一律视为本地，订阅缓存一律视为订阅。
    // 旧版本导出的规则可能带着相反 source，UI 会因此把订阅规则当成本地规则参与拖拽/写盘。
    for (FLEXingRule *rule in _localRules) {
        rule.source = FLEXingRuleSourceLocal;
    }
    for (FLEXingRule *rule in _subscribedRules) {
        rule.source = FLEXingRuleSourceSubscribed;
    }
    [_lock unlock];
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
        [dicts addObject:[r toDictionary]];
    }

    NSError *jsonErr = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dicts
                                                   options:NSJSONWritingPrettyPrinted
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
    NSString *tmpPath = [path stringByAppendingString:@".tmp"];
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

    NSError *moveErr = nil;
    if (![[NSFileManager defaultManager] moveItemAtPath:tmpPath toPath:path error:&moveErr]) {
        // moveItem 若目标存在会失败，先删再 move
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        if (![[NSFileManager defaultManager] moveItemAtPath:tmpPath toPath:path error:&moveErr]) {
            if (error) *error = moveErr;
            return NO;
        }
    }

    // 关键：writeToFile:atomically: 的临时文件默认 0600，rename 后保留。
    // 注入进程（尤其以 root 运行的系统 App）写出的容器镜像会成为 root:0600，
    // mobile uid 的 manager 就会 stat 到 3604 bytes 却 open() EACCES——正是
    // “容器规则文件自检读取失败”的根因。这里显式放开读权限，让 manager
    // 无论以什么属主都能把沙盒镜像导入共享列表；目录也放开，保证导入后
    // 能把镜像清理掉、不至于每次都重复导入。
    chmod(path.fileSystemRepresentation, 0666);
    chmod(directory.fileSystemRepresentation, 0777);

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
    [_lock lock];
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
    [_lock lock];
    _localRules = [rules mutableCopy] ?: [NSMutableArray array];
    NSArray *snapshot = [_localRules copy];
    [_lock unlock];
    return [self _writeRules:snapshot toCandidates:[FLEXingRuleStore localRulesPathCandidates] error:error];
}

- (BOOL)saveLocalRulesMerged:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing *)error {
    if (rules.count == 0) return YES;

    [_lock lock];
    for (FLEXingRule *rule in rules) {
        if (!rule) continue;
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

- (BOOL)deleteLocalRuleWithUUID:(NSString *)uuid error:(NSError *__autoreleasing *)error {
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


// ─── 订阅缓存 ─────────────────────────────────────────────────────────────────

- (BOOL)saveSubscribedRules:(NSArray<FLEXingRule *> *)rules error:(NSError *__autoreleasing *)error {
    [_lock lock];
    _subscribedRules = [rules mutableCopy] ?: [NSMutableArray array];
    NSArray *snapshot = [_subscribedRules copy];
    [_lock unlock];
    return [self _writeRules:snapshot toCandidates:[FLEXingRuleStore subscribedRulesPathCandidates] error:error];
}

- (NSArray<FLEXingRule *> *)allSubscribedRules {
    [_lock lock];
    NSArray *copy = [_subscribedRules copy];
    [_lock unlock];
    return copy;
}

// ─── 展示用合并列表（本地 + 订阅，带来源与冲突标记） ────────────────────────

static void FLEXingBumpRuleStat(NSMutableDictionary<NSString *, NSNumber *> *stats, NSString *key) {
    if (!stats || key.length == 0) return;
    stats[key] = @([stats[key] integerValue] + 1);
}

- (NSSet<NSString *> *)_bundlesWithAnyRules {
    [_lock lock];
    NSMutableSet<NSString *> *bundles = [NSMutableSet set];
    for (FLEXingRule *rule in _localRules) {
        if (rule.bundleIdentifier.length > 0) [bundles addObject:rule.bundleIdentifier];
    }
    for (FLEXingRule *rule in _subscribedRules) {
        if (rule.bundleIdentifier.length > 0) [bundles addObject:rule.bundleIdentifier];
    }
    [_lock unlock];
    return bundles;
}

/// 对单个 App 做一次「谁生效 / 谁被谁覆盖」的判定：
/// display 非空时按展示顺序追加规则；stats 非空时累加全局统计；
/// bySubscription 非空时按下订阅源累加 { total, effective, shadowed }。
- (void)_classifyRulesInBundle:(NSString *)bundleID
                       display:(NSMutableArray<FLEXingRule *> *)display
                         stats:(NSMutableDictionary<NSString *, NSNumber *> *)stats
                bySubscription:(NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *)bySubscription {
    [_lock lock];
    NSArray<FLEXingRule *> *local = [_localRules copy] ?: @[];
    NSArray<FLEXingRule *> *subscribed = [_subscribedRules copy] ?: @[];
    [_lock unlock];

    NSArray<FLEXingSubscription *> *subscriptions =
        [[FLEXingSubscriptionManager sharedManager] allSubscriptions] ?: @[];
    NSMutableDictionary<NSString *, FLEXingSubscription *> *subscriptionByUUID = [NSMutableDictionary dictionary];
    for (FLEXingSubscription *sub in subscriptions) {
        if (sub.subscriptionUUID.length > 0) subscriptionByUUID[sub.subscriptionUUID] = sub;
    }

    // 订阅规则按「订阅源列表顺序」排列；找不到订阅源的缓存规则放最后。
    // firstSubscribedByKey 只记优先级最高的那条，用于给本地规则生成「覆盖了谁」的说明。
    NSMutableDictionary<NSString *, NSMutableArray<FLEXingRule *> *> *subscribedBySub =
        [NSMutableDictionary dictionary];
    NSMutableArray<FLEXingRule *> *orphanSubscribed = [NSMutableArray array];
    NSMutableDictionary<NSString *, FLEXingRule *> *firstSubscribedByKey = [NSMutableDictionary dictionary];
    for (FLEXingRule *rule in subscribed) {
        if (![rule.bundleIdentifier isEqualToString:bundleID]) continue;
        FLEXingSubscription *sub = rule.subscriptionUUID.length > 0
            ? subscriptionByUUID[rule.subscriptionUUID] : nil;
        if (sub) {
            NSMutableArray<FLEXingRule *> *bucket = subscribedBySub[sub.subscriptionUUID];
            if (!bucket) {
                bucket = [NSMutableArray array];
                subscribedBySub[sub.subscriptionUUID] = bucket;
            }
            [bucket addObject:rule];
        } else {
            [orphanSubscribed addObject:rule];
        }
        NSString *key = [rule deduplicationKey];
        // 只有「真的会参与执行」的订阅规则才算被本地覆盖，停用源/停用规则的说明没有意义。
        BOOL executable = rule.enabled && (!sub || sub.enabled);
        if (executable && key.length > 0 && !firstSubscribedByKey[key]) {
            firstSubscribedByKey[key] = rule;
        }
    }

    NSMutableArray<FLEXingRule *> *orderedSubscribed = [NSMutableArray array];
    for (FLEXingSubscription *sub in subscriptions) {
        if (sub.subscriptionUUID.length == 0) continue;
        NSArray<FLEXingRule *> *bucket = subscribedBySub[sub.subscriptionUUID];
        if (bucket.count > 0) [orderedSubscribed addObjectsFromArray:bucket];
    }
    [orderedSubscribed addObjectsFromArray:orphanSubscribed];

    // ── 本地规则：全部启用规则都会参与执行（去重键相同的本地规则也各自安装），
    //    这里只负责标记来源，并记录「哪些去重键已被本地占用」以覆盖订阅规则。
    NSMutableArray<FLEXingRule *> *localInBundle = [NSMutableArray array];
    for (FLEXingRule *rule in local) {
        if (![rule.bundleIdentifier isEqualToString:bundleID]) continue;
        [localInBundle addObject:rule];
    }

    NSMutableSet<NSString *> *claimedKeys = [NSMutableSet set];
    NSMutableDictionary<NSString *, FLEXingRule *> *keyOwner = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *localEnabledUUIDs = [NSMutableSet set];

    for (FLEXingRule *rule in localInBundle) {
        rule.displayOriginLabel = @"本地";
        rule.displayShadowed = NO;
        rule.displayConflictNote = nil;
        if (!rule.enabled) {
            if (display) [display addObject:rule];
            continue;
        }

        NSString *key = [rule deduplicationKey];
        if (key.length > 0) {
            [claimedKeys addObject:key];
            keyOwner[key] = rule;
            // 本地覆盖订阅：给本地行一个说明，避免用户以为订阅规则凭空消失。
            FLEXingRule *covered = firstSubscribedByKey[key];
            if (covered) {
                FLEXingSubscription *coveredSub = covered.subscriptionUUID.length > 0
                    ? subscriptionByUUID[covered.subscriptionUUID] : nil;
                NSString *coveredName = coveredSub.name.length > 0 ? coveredSub.name : @"未知源";
                rule.displayConflictNote = [NSString stringWithFormat:
                    @"覆盖订阅「%@」同目标规则", coveredName];
            }
        }
        if (rule.ruleUUID.length > 0) [localEnabledUUIDs addObject:rule.ruleUUID];
        if (display) [display addObject:rule];
    }

    // ── 订阅规则：按优先级依次判定是否真的会执行 ──
    NSMutableSet<NSString *> *seenSubscribedUUIDs = [NSMutableSet set];
    for (FLEXingRule *rule in orderedSubscribed) {
        FLEXingSubscription *sub = rule.subscriptionUUID.length > 0
            ? subscriptionByUUID[rule.subscriptionUUID] : nil;
        rule.displayOriginLabel = sub
            ? [NSString stringWithFormat:@"订阅 · %@", sub.name.length > 0 ? sub.name : @"未命名订阅源"]
            : @"订阅 · 未知源";
        rule.displayShadowed = NO;
        rule.displayConflictNote = nil;

        FLEXingBumpRuleStat(stats, @"total");
        NSMutableDictionary<NSString *, NSNumber *> *subStats = nil;
        if (bySubscription) {
            NSString *subKey = sub.subscriptionUUID ?: @"";
            subStats = bySubscription[subKey];
            if (!subStats) {
                subStats = [NSMutableDictionary dictionary];
                bySubscription[subKey] = subStats;
            }
            FLEXingBumpRuleStat(subStats, @"total");
        }

        BOOL duplicateUUID = rule.ruleUUID.length > 0 && [seenSubscribedUUIDs containsObject:rule.ruleUUID];
        if (rule.ruleUUID.length > 0) [seenSubscribedUUIDs addObject:rule.ruleUUID];
        NSString *key = [rule deduplicationKey];

        if (sub && !sub.enabled) {
            rule.displayShadowed = YES;
            rule.displayConflictNote = @"未生效 · 订阅源已停用";
            FLEXingBumpRuleStat(stats, @"sourceDisabled");
            FLEXingBumpRuleStat(subStats, @"shadowed");
        } else if (!rule.enabled) {
            rule.displayShadowed = YES;
            rule.displayConflictNote = @"未生效 · 该订阅规则已停用";
            FLEXingBumpRuleStat(stats, @"ruleDisabled");
            FLEXingBumpRuleStat(subStats, @"shadowed");
        } else if (duplicateUUID) {
            rule.displayShadowed = YES;
            rule.displayConflictNote = @"未生效 · 同一订阅源内重复";
            FLEXingBumpRuleStat(stats, @"shadowedByDuplicate");
            FLEXingBumpRuleStat(subStats, @"shadowed");
        } else {
            BOOL coveredByLocalUUID = rule.ruleUUID.length > 0 &&
                [localEnabledUUIDs containsObject:rule.ruleUUID];
            BOOL coveredByKey = key.length > 0 && [claimedKeys containsObject:key];
            if (coveredByLocalUUID || coveredByKey) {
                FLEXingRule *owner = key.length > 0 ? keyOwner[key] : nil;
                BOOL byLocal = coveredByLocalUUID || owner.source == FLEXingRuleSourceLocal;
                rule.displayShadowed = YES;
                if (byLocal) {
                    rule.displayConflictNote = @"未生效 · 本地规则优先";
                    FLEXingBumpRuleStat(stats, @"shadowedByLocal");
                } else {
                    FLEXingSubscription *ownerSub = owner.subscriptionUUID.length > 0
                        ? subscriptionByUUID[owner.subscriptionUUID] : nil;
                    NSString *ownerName = ownerSub.name.length > 0 ? ownerSub.name : @"其它订阅源";
                    rule.displayConflictNote = [NSString stringWithFormat:
                        @"未生效 · 与订阅「%@」重复", ownerName];
                    FLEXingBumpRuleStat(stats, @"shadowedByDuplicate");
                }
                FLEXingBumpRuleStat(subStats, @"shadowed");
            } else {
                rule.displayShadowed = NO;
                if (key.length > 0) {
                    [claimedKeys addObject:key];
                    keyOwner[key] = rule;
                }
                FLEXingBumpRuleStat(stats, @"effective");
                FLEXingBumpRuleStat(subStats, @"effective");
            }
        }

        if (display) [display addObject:rule];
    }
}

- (NSArray<FLEXingRule *> *)displayRulesForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return @[];
    NSMutableArray<FLEXingRule *> *display = [NSMutableArray array];
    [self _classifyRulesInBundle:bundleID display:display stats:nil bySubscription:nil];
    return display;
}

- (NSDictionary<NSString *, NSNumber *> *)subscribedRuleStats {
    NSMutableDictionary<NSString *, NSNumber *> *stats = [NSMutableDictionary dictionary];
    for (NSString *bundleID in [self _bundlesWithAnyRules]) {
        [self _classifyRulesInBundle:bundleID display:nil stats:stats bySubscription:nil];
    }
    return stats;
}

- (NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *)subscribedRuleStatsBySubscription {
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *bySubscription =
        [NSMutableDictionary dictionary];
    for (NSString *bundleID in [self _bundlesWithAnyRules]) {
        [self _classifyRulesInBundle:bundleID display:nil stats:nil bySubscription:bySubscription];
    }
    return bySubscription;
}

// ─── 合并快照（本地 > 订阅，去重） ────────────────────────────────────────────

/// 只读订阅源文件的顺序与启用状态，不实例化 FLEXingSubscriptionManager。
/// 注入进程构造订阅单例会给每个宿主 App 挂上前台自动刷新（网络 + 写共享缓存），
/// 执行快照只需要「谁排前面、谁被停用」，不该产生这些副作用。
- (NSArray<NSDictionary<NSString *, id> *> *)_subscriptionOrderEntries {
    NSString *path = [FLEXingSubscriptionManager subscriptionsPath];
    if (path.length == 0) return @[];

    NSDate *mtime = [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil]
        objectForKey:NSFileModificationDate];

    [_lock lock];
    NSArray<NSDictionary<NSString *, id> *> *cached = self.subscriptionOrderCache;
    NSDate *cachedMTime = self.subscriptionOrderCacheMTime;
    [_lock unlock];
    if (cached && (mtime == cachedMTime || [mtime isEqualToDate:cachedMTime])) {
        return cached;
    }

    NSData *data = [NSData dataWithContentsOfFile:path];
    NSMutableArray<NSDictionary<NSString *, id> *> *entries = [NSMutableArray array];
    if (data) {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([json isKindOfClass:NSArray.class]) {
            for (id item in (NSArray *)json) {
                if (![item isKindOfClass:NSDictionary.class]) continue;
                NSDictionary *dict = item;
                NSString *uuid = [dict[@"subscriptionUUID"] isKindOfClass:NSString.class]
                    ? dict[@"subscriptionUUID"] : nil;
                if (uuid.length == 0) continue;
                BOOL enabled = dict[@"enabled"] ? [dict[@"enabled"] boolValue] : YES;
                NSString *name = [dict[@"name"] isKindOfClass:NSString.class] ? dict[@"name"] : @"";
                [entries addObject:@{@"uuid": uuid, @"enabled": @(enabled), @"name": name}];
            }
        }
    }

    [_lock lock];
    self.subscriptionOrderCache = entries;
    self.subscriptionOrderCacheMTime = mtime;
    [_lock unlock];
    return entries;
}

- (FLEXingRuleSnapshot *)mergedSnapshotForBundle:(NSString *)bundleID {
    [_lock lock];
    NSArray<FLEXingRule *> *local      = [_localRules copy];
    NSArray<FLEXingRule *> *subscribed = [_subscribedRules copy];
    [_lock unlock];

    NSMutableDictionary<NSString *, FLEXingRule *> *merged = [NSMutableDictionary dictionary];

    // 1. 本地规则优先入表
    for (FLEXingRule *r in local) {
        if (![r.bundleIdentifier isEqualToString:bundleID]) continue;
        if (!r.enabled) continue;
        // abiValidated 检查由 FLEXingUnitEngine 在安装时做，这里不过滤（允许UI展示未验证规则）
        NSString *key = [r deduplicationKey];
        merged[key] = r;
        // 也以 ruleUUID 为备用键，确保同 UUID 不出现两次
        merged[r.ruleUUID] = r;
    }

    // 2. 订阅规则：按订阅源列表顺序入表（越靠前优先级越高），本地优先逻辑不变。
    //    停用的订阅源与停用的规则不参与执行；找不到订阅源的缓存规则排在最后，
    //    避免删除订阅源后残留缓存永远占据一个去重键。
    //    这里直接读订阅源文件，不构造 FLEXingSubscriptionManager 单例：注入进程
    //    构造单例会挂上前台自动刷新（网络 + 写共享缓存），执行快照不该有副作用。
    NSArray<NSDictionary<NSString *, id> *> *subscriptionOrder = [self _subscriptionOrderEntries];
    NSMutableSet<NSString *> *knownSubscriptionUUIDs = [NSMutableSet set];
    for (NSDictionary<NSString *, id> *entry in subscriptionOrder) {
        [knownSubscriptionUUIDs addObject:entry[@"uuid"]];
    }

    NSMutableDictionary<NSString *, NSMutableArray<FLEXingRule *> *> *bySubscribedSource =
        [NSMutableDictionary dictionary];
    NSMutableArray<FLEXingRule *> *orphanSubscribed = [NSMutableArray array];
    for (FLEXingRule *r in subscribed) {
        if (![r.bundleIdentifier isEqualToString:bundleID]) continue;
        if (!r.enabled) continue;
        NSString *sourceUUID = r.subscriptionUUID;
        if (sourceUUID.length > 0 && [knownSubscriptionUUIDs containsObject:sourceUUID]) {
            NSMutableArray<FLEXingRule *> *bucket = bySubscribedSource[sourceUUID];
            if (!bucket) {
                bucket = [NSMutableArray array];
                bySubscribedSource[sourceUUID] = bucket;
            }
            [bucket addObject:r];
        } else {
            [orphanSubscribed addObject:r];
        }
    }

    NSMutableArray<FLEXingRule *> *orderedSubscribed = [NSMutableArray array];
    for (NSDictionary<NSString *, id> *entry in subscriptionOrder) {
        if (![entry[@"enabled"] boolValue]) continue;
        NSArray<FLEXingRule *> *bucket = bySubscribedSource[entry[@"uuid"]];
        if (bucket.count > 0) [orderedSubscribed addObjectsFromArray:bucket];
    }
    [orderedSubscribed addObjectsFromArray:orphanSubscribed];

    for (FLEXingRule *r in orderedSubscribed) {
        if (!r.enabled) continue;
        NSString *key = [r deduplicationKey];
        if (merged[key] || merged[r.ruleUUID]) continue;
        merged[key] = r;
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
    // mergedSnapshotForBundle 已过滤 !enabled 并按 layer 排序，这里只关心有无。
    return [self mergedSnapshotForBundle:bundleID].rules.count > 0;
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

/// 本地 + 订阅里属于该 bundle 的规则（只读内存快照）。
- (NSArray<FLEXingRule *> *)_allRulesForIndexInBundle:(NSString *)bundleID {
    [_lock lock];
    NSArray<FLEXingRule *> *local = [_localRules copy];
    NSArray<FLEXingRule *> *subscribed = [_subscribedRules copy];
    [_lock unlock];
    NSMutableArray<FLEXingRule *> *result = [NSMutableArray array];
    for (FLEXingRule *r in local) {
        if (bundleID.length == 0 || [r.bundleIdentifier isEqualToString:bundleID]) [result addObject:r];
    }
    for (FLEXingRule *r in subscribed) {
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
