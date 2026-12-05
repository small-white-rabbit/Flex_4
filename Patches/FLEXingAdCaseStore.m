//
//  FLEXingAdCaseStore.m
//  FlexPatch
//
//  路径解析复用 Shared/FLEXingConfig.h 的 FLEXING_ROOT_PATH_NS 宏，并按
//  FLEXingRuleStore 的同一套策略登记多份候选：jbroot 路径 + 未重写的真实路径
//  + 注入进程自身沙盒镜像（注入进程通常写不了共享目录，不能只依赖 ROOT_PATH_NS）。
//  FLEXingRuleStore.m 内部的候选生成/写盘实现是 static / 私有方法，无法跨文件
//  调用，这里用 NSData 的原子写入实现等价效果，并显式不发
//  FLEXingRulesChangedNotification，避免案例库写入触发规则热重载。
//

#import "FLEXingAdCaseStore.h"
#import "Shared/FLEXingConfig.h"
#import <sys/stat.h>

#ifndef FLEXING_MANAGER_APP
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>
#endif

static NSString * const kCaseFileName = @"com.roothide.flexpatch.ad-cases.json";
static NSString * const kCasePreferencesDirectory = @"/var/mobile/Library/Preferences/";
static const NSInteger kAdCaseSchemaVersion = 1;

// ─── FLEXingAdCase ──────────────────────────────────────────────

@implementation FLEXingAdCase

+ (instancetype)newCaseForBundle:(NSString *)bundleID {
    FLEXingAdCase *c = [FLEXingAdCase new];
    c.caseID = [[NSUUID UUID] UUIDString];
    c.bundleID = bundleID ?: @"";
    c.adType = FLEXingAdTypeNone;
    c.strategyRank = FLEXingAdStrategyRankNone;
    c.strategyAction = FLEXingRuleActionSkip;
    c.detectionConfidence = 0;
    c.executionSafety = FLEXingAdExecutionSafetyBlocked;
    c.verificationResult = FLEXingAdVerificationResultNotRun;
    c.createdAt = [NSDate date].timeIntervalSince1970;
    c.lastVerifiedAt = 0;
    return c;
}

- (NSDictionary *)toDictionary {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"schemaVersion"]        = @(kAdCaseSchemaVersion);
    d[@"caseID"]               = self.caseID ?: @"";
    d[@"bundleID"]             = self.bundleID ?: @"";
    d[@"adType"]               = @(self.adType);
    d[@"strategyRank"]         = @(self.strategyRank);
    d[@"strategyAction"]       = @(self.strategyAction);
    d[@"detectionConfidence"]  = @(self.detectionConfidence);
    d[@"executionSafety"]      = @(self.executionSafety);
    d[@"verificationResult"]   = @(self.verificationResult);
    d[@"createdAt"]            = @(self.createdAt);
    d[@"lastVerifiedAt"]       = @(self.lastVerifiedAt);
    if (self.appVersion)        d[@"appVersion"]        = self.appVersion;
    if (self.iosVersion)        d[@"iosVersion"]        = self.iosVersion;
    if (self.sdkKey)             d[@"sdkKey"]             = self.sdkKey;
    if (self.viewClassName)      d[@"viewClassName"]      = self.viewClassName;
    if (self.modelClassName)     d[@"modelClassName"]     = self.modelClassName;
    if (self.adMarkerKeys)       d[@"adMarkerKeys"]       = self.adMarkerKeys;
    if (self.insertionSelector)  d[@"insertionSelector"]  = self.insertionSelector;
    if (self.strategySelector)   d[@"strategySelector"]   = self.strategySelector;
    if (self.strategyRuleUUID)   d[@"strategyRuleUUID"]   = self.strategyRuleUUID;
    if (self.failureReason)      d[@"failureReason"]      = self.failureReason;
    return d;
}

+ (nullable instancetype)fromDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:NSDictionary.class]) return nil;
    // 未知 schema 一律忽略该条（与 FLEXingRuleModel 的 schema 约束同策略）。
    NSInteger schema = [dict[@"schemaVersion"] integerValue];
    if (schema > kAdCaseSchemaVersion) return nil;

    FLEXingAdCase *c = [FLEXingAdCase new];
    c.caseID   = dict[@"caseID"] ?: [[NSUUID UUID] UUIDString];
    c.bundleID = dict[@"bundleID"] ?: @"";
    c.appVersion = dict[@"appVersion"];
    c.iosVersion = dict[@"iosVersion"];
    c.sdkKey = dict[@"sdkKey"];
    c.adType = (FLEXingAdType)[dict[@"adType"] integerValue];
    c.viewClassName = dict[@"viewClassName"];
    c.modelClassName = dict[@"modelClassName"];
    c.adMarkerKeys = dict[@"adMarkerKeys"];
    c.insertionSelector = dict[@"insertionSelector"];
    c.strategyRank = (FLEXingAdStrategyRank)[dict[@"strategyRank"] integerValue];
    c.strategyAction = (FLEXingRuleAction)[dict[@"strategyAction"] integerValue];
    c.strategySelector = dict[@"strategySelector"];
    c.strategyRuleUUID = dict[@"strategyRuleUUID"];
    c.detectionConfidence = [dict[@"detectionConfidence"] integerValue];
    c.executionSafety = (FLEXingAdExecutionSafety)[dict[@"executionSafety"] integerValue];
    c.verificationResult = (FLEXingAdVerificationResult)[dict[@"verificationResult"] integerValue];
    c.failureReason = dict[@"failureReason"];
    c.createdAt = [dict[@"createdAt"] doubleValue];
    c.lastVerifiedAt = [dict[@"lastVerifiedAt"] doubleValue];
    return c;
}

@end

// ─── FLEXingAdCaseStore ─────────────────────────────────────────

@interface FLEXingAdCaseStore ()
@property (nonatomic, strong) NSMutableArray<FLEXingAdCase *> *cases;
@property (nonatomic, strong) NSLock *lock;
@end

@implementation FLEXingAdCaseStore

+ (instancetype)sharedStore {
    static FLEXingAdCaseStore *s;
    static dispatch_once_t t;
    dispatch_once(&t, ^{
        s = [FLEXingAdCaseStore new];
        s.lock = [NSLock new];
        s.cases = [NSMutableArray array];
        [s reloadFromDisk];
    });
    return s;
}

+ (NSString *)filePath {
    return FLEXING_ROOT_PATH_NS(
        [kCasePreferencesDirectory stringByAppendingString:kCaseFileName]);
}

/// 所有可读写的候选路径，顺序即写入优先级。
+ (NSArray<NSString *> *)candidatePaths {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *resolved = [self filePath];
    if (resolved.length > 0) [paths addObject:resolved];

    // roothide 只对“jbroot 内已存在的文件”重写路径；带前缀时再补一份真实路径。
    NSRange range = [resolved rangeOfString:kCasePreferencesDirectory];
    if (range.location != NSNotFound && range.location > 0) {
        NSString *realPath = [resolved substringFromIndex:range.location];
        if (realPath.length > 0 && ![paths containsObject:realPath]) {
            [paths addObject:realPath];
        }
    }

#ifndef FLEXING_MANAGER_APP
    // 注入进程通常写不了共享目录，额外在自身沙盒留一份镜像，保证本 App 内可用；
    // 写入时会按候选顺序尽力写，只要有一处成功即视为保存成功。
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                             NSUserDomainMask, YES) firstObject];
    if (library.length > 0) {
        NSString *localPath = [[library stringByAppendingPathComponent:@"Preferences"]
                               stringByAppendingPathComponent:kCaseFileName];
        if (![paths containsObject:localPath]) [paths addObject:localPath];
    }
#endif
    return paths;
}

- (NSArray<FLEXingAdCase *> *)allCases {
    [self.lock lock];
    NSArray<FLEXingAdCase *> *copy = [self.cases copy];
    [self.lock unlock];
    return copy;
}

- (NSArray<FLEXingAdCase *> *)casesForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return @[];
    NSMutableArray<FLEXingAdCase *> *result = [NSMutableArray array];
    for (FLEXingAdCase *c in [self allCases]) {
        if ([c.bundleID isEqualToString:bundleID]) [result addObject:c];
    }
    return result;
}

- (nullable FLEXingAdCase *)reusableCaseForBundle:(NSString *)bundleID
                                            adType:(FLEXingAdType)adType
                                    modelClassName:(nullable NSString *)modelClassName
                                        appVersion:(nullable NSString *)appVersion
                                        iosVersion:(nullable NSString *)iosVersion {
    if (bundleID.length == 0 || modelClassName.length == 0) return nil;
    for (FLEXingAdCase *c in [self casesForBundle:bundleID]) {
        if (c.adType != adType) continue;
        if (![c.modelClassName isEqualToString:modelClassName]) continue;
        if (appVersion.length > 0 && ![c.appVersion isEqualToString:appVersion]) continue;
        if (iosVersion.length > 0 && ![c.iosVersion isEqualToString:iosVersion]) continue;
        if (c.verificationResult != FLEXingAdVerificationResultPass) continue;
        return c;
    }
    return nil;
}

- (BOOL)saveCase:(FLEXingAdCase *)adCase error:(NSError *__autoreleasing  _Nullable *)error {
    if (!adCase || adCase.caseID.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"FlexPatch.AdCaseStore" code:1
                                      userInfo:@{NSLocalizedDescriptionKey: @"案例缺少 caseID"}];
        }
        return NO;
    }

    [self.lock lock];
    NSUInteger existingIndex = NSNotFound;
    for (NSUInteger i = 0; i < self.cases.count; i++) {
        if ([self.cases[i].caseID isEqualToString:adCase.caseID]) {
            existingIndex = i;
            break;
        }
    }
    if (existingIndex != NSNotFound) {
        self.cases[existingIndex] = adCase;
    } else {
        [self.cases addObject:adCase];
    }
    NSArray<FLEXingAdCase *> *snapshot = [self.cases copy];
    [self.lock unlock];

    return [self _writeCases:snapshot error:error];
}

- (BOOL)_writeCases:(NSArray<FLEXingAdCase *> *)cases
              error:(NSError *__autoreleasing  _Nullable *)error {
    NSMutableArray<NSDictionary *> *raw = [NSMutableArray arrayWithCapacity:cases.count];
    for (FLEXingAdCase *c in cases) {
        [raw addObject:[c toDictionary]];
    }

    NSError *jsonError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:raw
                                                     options:NSJSONWritingPrettyPrinted
                                                       error:&jsonError];
    if (!data) {
        if (error) *error = jsonError;
        return NO;
    }

    NSString *path = [FLEXingAdCaseStore filePath];
    NSArray<NSString *> *candidates = [FLEXingAdCaseStore candidatePaths];
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL wroteAny = NO;
    NSError *lastError = nil;

    for (NSString *candidate in candidates) {
        NSString *directory = [candidate stringByDeletingLastPathComponent];
        if (![fm fileExistsAtPath:directory]) {
            NSError *dirError = nil;
            if (![fm createDirectoryAtPath:directory
                withIntermediateDirectories:YES
                                 attributes:@{NSFilePosixPermissions: @0777}
                                      error:&dirError]) {
                lastError = dirError;
                NSLog(@"[FlexPatch] 创建案例库目录失败（%@）：%@",
                      directory, dirError.localizedDescription);
                continue;
            }
            chmod(directory.fileSystemRepresentation, 0777);
        }

        NSError *writeError = nil;
        if (![data writeToFile:candidate options:NSDataWritingAtomic error:&writeError]) {
            lastError = writeError;
            NSLog(@"[FlexPatch] 写入案例库失败（%@）：%@",
                  candidate, writeError.localizedDescription);
            continue;
        }
        chmod(candidate.fileSystemRepresentation, 0666);
        wroteAny = YES;
    }

    if (!wroteAny) {
        if (error) {
            *error = lastError ?: [NSError errorWithDomain:@"FlexPatch.AdCaseStore"
                                                      code:2
                                                  userInfo:@{NSLocalizedDescriptionKey:
                                                        @"所有候选路径均不可写"}];
        }
        NSLog(@"[FlexPatch] 案例库全部候选路径写入失败（首个候选：%@）", path);
        return NO;
    }

    // 刻意不发 FLEXingRulesChangedNotification：案例库与规则库互相独立，
    // 写案例不应触发任何一侧的规则热重载。
    return YES;
}

- (void)reloadFromDisk {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *candidates = [FLEXingAdCaseStore candidatePaths];

    // 与规则文件一致：多份候选同时存在时取 mtime 最新的一份。
    NSString *newestPath = nil;
    NSDate *newestDate = nil;
    for (NSString *candidate in candidates) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:candidate error:nil];
        if (!attrs) continue;
        NSDate *modified = attrs[NSFileModificationDate];
        if (!modified) continue;
        if (!newestDate || [modified compare:newestDate] == NSOrderedDescending) {
            newestDate = modified;
            newestPath = candidate;
        }
    }

    NSMutableArray<FLEXingAdCase *> *loaded = [NSMutableArray array];
    if (newestPath.length > 0) {
        NSData *data = [NSData dataWithContentsOfFile:newestPath options:0 error:nil];
        if (data) {
            NSError *jsonError = nil;
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
            if ([obj isKindOfClass:NSArray.class]) {
                for (id item in (NSArray *)obj) {
                    FLEXingAdCase *c = [FLEXingAdCase fromDictionary:item];
                    if (c) [loaded addObject:c];
                }
            } else if (jsonError) {
                NSLog(@"[FlexPatch] 解析案例库失败（%@）：%@",
                      newestPath, jsonError.localizedDescription);
            }
        }
    }

    [self.lock lock];
    self.cases = loaded;
    [self.lock unlock];
}

@end
