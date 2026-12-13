//
//  FLEXingSubscriptionManager.h
//  FlexPatch — 规则订阅源管理
//
//  存储：com.roothide.flexpatch.subscriptions.json（路线A，ROOT_PATH_NS）
//  缓存：写入 FLEXingRuleStore.subscribedRulesPath
//  安全：仅接受 HTTPS URL
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// ─── 订阅源记录 ───────────────────────────────────────────────────────────────

@interface FLEXingSubscription : NSObject <NSCopying>
@property (nonatomic, copy) NSString *subscriptionUUID;
@property (nonatomic, copy) NSString *name;          // 显示名
@property (nonatomic, copy) NSString *urlString;     // HTTPS URL
@property (nonatomic) BOOL enabled;
@property (nonatomic, copy, nullable) NSString *lastFetchedAt;  // ISO8601
@property (nonatomic) NSInteger ruleCount;           // 上次拉取得到的规则数
@property (nonatomic, copy, nullable) NSString *etag; // HTTP ETag，用于 304 条件请求
@property (nonatomic, copy, nullable) NSString *lastError; // 上次拉取错误描述

+ (instancetype)subscriptionWithName:(NSString *)name url:(NSString *)url;
+ (nullable instancetype)fromDictionary:(NSDictionary *)dict;
- (NSDictionary *)toDictionary;
@end

// ─── FLEXingSubscriptionManager ──────────────────────────────────────────────

@interface FLEXingSubscriptionManager : NSObject

+ (instancetype)sharedManager;

// ─── 订阅源 CRUD ──────────────────────────────────────────────────────────────

- (NSArray<FLEXingSubscription *> *)allSubscriptions;
- (void)addSubscription:(FLEXingSubscription *)sub;
- (void)updateSubscription:(FLEXingSubscription *)sub;
- (void)removeSubscriptionWithUUID:(NSString *)uuid;

/// 按 UUID 查订阅源；找不到返回 nil。
- (nullable FLEXingSubscription *)subscriptionWithUUID:(NSString *)uuid;
/// 订阅源显示名；找不到返回 nil（调用方自行决定兜底文案）。
- (nullable NSString *)displayNameForUUID:(NSString *)uuid;
/// 调整订阅源在列表中的位置（保存后的数组顺序就是合并优先级，越靠前越高）。
/// offset > 0 降低优先级，offset < 0 提高优先级。返回是否真的发生了移动。
- (BOOL)moveSubscriptionWithUUID:(NSString *)uuid byOffset:(NSInteger)offset;

// ─── 拉取 ─────────────────────────────────────────────────────────────────────

/// 手动拉取指定订阅源，完成后回调（主线程）
- (void)fetchSubscription:(FLEXingSubscription *)sub
               completion:(void (^)(NSInteger rulesAdded, NSError * _Nullable error))completion;

/// 拉取所有已启用的订阅源（串行，逐个完成）
- (void)fetchAllEnabledWithCompletion:(void (^)(NSInteger total, NSInteger failed))completion;

// ─── 路径 ─────────────────────────────────────────────────────────────────────

+ (NSString *)subscriptionsPath;

// ─── 自动刷新 ─────────────────────────────────────────────────────────────────

/// 自动刷新间隔（秒），0 表示关闭。默认 24 小时；保存在共享偏好里，注入侧与管理 App 共用。
+ (NSTimeInterval)autoRefreshInterval;
+ (void)setAutoRefreshInterval:(NSTimeInterval)interval;

@end

NS_ASSUME_NONNULL_END
