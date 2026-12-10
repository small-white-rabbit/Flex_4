//
//  FLEXingAdConfigRewriter.h
//  FlexPatch
//
//  服务端广告配置键改写（只读数据层，不拦域名）。
//
//  很多 App（如红果短剧）的剧集插入广告、直播间、商品卡不是独立视图，而是由
//  服务端下发的配置开关控制，客户端解析 JSON 后按开关决定是否插入。视图层扫描
//  看不到这类广告，数据层过滤也拿不到条目（条目本身类名是普通剧集模型）。
//
//  本模块只做一件事：在本 App 的 JSON 解析结果里，把用户导入外部情报提供的
//  已知广告配置键置 0。不删除结构、不改其它键、不拦截任何网络请求。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 是否启用广告配置键改写。未手动设置时：本 App 有外部情报配置键则默认开。
BOOL FLEXingAdConfigRewriteEnabledForBundle(NSString * _Nullable bundleID);
void FLEXingAdConfigRewriteSetEnabledForBundle(NSString * _Nullable bundleID, BOOL enabled);

/// 当前参与改写的配置键（来自用户导入的外部情报库）。
NSArray<NSString *> *FLEXingAdConfigRewriteKeysForBundle(NSString * _Nullable bundleID);

/// 安装 NSJSONSerialization 钩子（幂等）。必须在 App 发起网络请求前调用。
void FLEXingAdConfigRewriterStart(void);

#pragma mark - 验证闭环（审计 / 按路径停用）

/// 改写审计：每个被改写的「完整路径」单独记录原始值、改写值、命中次数与匹配方式
/// （path = 情报声明了路径；flatKey = 只按字段名全局匹配）。同名字段出现在不同路径时
/// 分开记录，便于逐条验证，不会因为一个字段叫 enableAd 就把所有同名字段混为一谈。
/// 返回：enabled / configKeyCount / parses / rewrittenParses / changedValues /
///       paths[] / disabledPaths[] / skippedDisabled / verification。
NSDictionary<NSString *, id> *FLEXingAdConfigRewriteDiagnosticsForBundle(NSString * _Nullable bundleID);

/// 按完整路径（如 data.items[].showAd）停用 / 恢复改写，用于 A/B 验证某一路径是否真的影响广告展示。
/// 停用后下一次 JSON 解析即保留该路径的原始值（已解析过的数据不会回滚）。
void FLEXingAdConfigRewriteSetPathDisabled(NSString * _Nullable bundleID, NSString * _Nullable path, BOOL disabled);

/// 当前停用改写的路径。
NSArray<NSString *> *FLEXingAdConfigRewriteDisabledPathsForBundle(NSString * _Nullable bundleID);

/// 清空审计记录（不影响开关与停用路径）。
void FLEXingAdConfigRewriteResetAudit(void);

NS_ASSUME_NONNULL_END
