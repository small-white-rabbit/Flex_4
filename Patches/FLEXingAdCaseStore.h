//
//  FLEXingAdCaseStore.h
//  FlexPatch — 广告处置案例库（骨架）
//
//  批次 0｜决策层骨架：独立的 JSON 案例文件，与规则存储（FLEXingRuleStore）完全
//  隔离——不读写规则文件、不触发 FLEXingRulesChangedNotification，避免案例库的
//  写入意外引发规则热重载。对应设计文档 §7.4 案例库。
//

#import <Foundation/Foundation.h>
#import "FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAdCase : NSObject

@property (nonatomic, copy) NSString *caseID;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy, nullable) NSString *appVersion;
@property (nonatomic, copy, nullable) NSString *iosVersion;
@property (nonatomic, copy, nullable) NSString *sdkKey;
@property (nonatomic) FLEXingAdType adType;
@property (nonatomic, copy, nullable) NSString *viewClassName;
@property (nonatomic, copy, nullable) NSString *modelClassName;
@property (nonatomic, copy, nullable) NSString *adMarkerKeys;
@property (nonatomic, copy, nullable) NSString *insertionSelector;
@property (nonatomic) FLEXingAdStrategyRank strategyRank;
@property (nonatomic) FLEXingRuleAction strategyAction;
@property (nonatomic, copy, nullable) NSString *strategySelector;
@property (nonatomic, copy, nullable) NSString *strategyRuleUUID;
@property (nonatomic) NSInteger detectionConfidence;
@property (nonatomic) FLEXingAdExecutionSafety executionSafety;
@property (nonatomic) FLEXingAdVerificationResult verificationResult;
@property (nonatomic, copy, nullable) NSString *failureReason;
@property (nonatomic) NSTimeInterval createdAt;
@property (nonatomic) NSTimeInterval lastVerifiedAt;

+ (instancetype)newCaseForBundle:(NSString *)bundleID;
- (NSDictionary *)toDictionary;
+ (nullable instancetype)fromDictionary:(NSDictionary *)dict;

@end

@interface FLEXingAdCaseStore : NSObject

+ (instancetype)sharedStore;

/// 全部案例（内存副本）。
- (NSArray<FLEXingAdCase *> *)allCases;
- (NSArray<FLEXingAdCase *> *)casesForBundle:(NSString *)bundleID;

/// 按 §7.4 版本兼容规则查找可直接复用的案例：
/// 同 bundleID + 同 adType + 同 modelClassName + 同 appVersion + 同 iosVersion
/// 且 verificationResult = Pass。任一维度不吻合都不复用（不猜测）。
- (nullable FLEXingAdCase *)reusableCaseForBundle:(NSString *)bundleID
                                            adType:(FLEXingAdType)adType
                                    modelClassName:(nullable NSString *)modelClassName
                                        appVersion:(nullable NSString *)appVersion
                                        iosVersion:(nullable NSString *)iosVersion;

/// 新增或更新（按 caseID 去重），原子写盘；不发规则变更通知。
- (BOOL)saveCase:(FLEXingAdCase *)adCase error:(NSError *__autoreleasing _Nullable *)error;

/// 从磁盘重新加载。
- (void)reloadFromDisk;

/// 案例库文件实际路径（jbroot 内，仅用于展示/诊断）。
+ (NSString *)filePath;

@end

NS_ASSUME_NONNULL_END
