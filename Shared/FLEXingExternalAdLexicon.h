//
//  FLEXingExternalAdLexicon.h
//  FlexPatch — 用户可选导入的外部情报库（默认空库，不编译第三方规则）
//
//  外部情报只有在用户主动导入并确认后才参与识别 / 生成草稿；默认不含任何
//  第三方 App 专属类、selector、开屏或数据层规则。导入文件保存在目标 App 容器内。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

typedef NS_ENUM(NSInteger, FLEXingExternalSplashKind) {
    FLEXingExternalSplashKindReturnNO = 1,     // 返回 NO / 0 / nil
    FLEXingExternalSplashKindReturnYES = 2,    // 返回 YES
    FLEXingExternalSplashKindSkipLoad = 3,     // 拦截加载 + 回调 delegate 失败方法
    FLEXingExternalSplashKindSkipShow = 4,     // 拦截展示（void）+ 调用无参 dismiss/completion block
};

/// 用户导入的通用 SDK 广告类精确名；默认空集。
BOOL FLEXingExternalLexiconIsKnownSDKClass(NSString * _Nullable className);
/// 用户导入的 SDK 类精确名列表（默认空），仅用于集成证据，不生成可执行规则。
NSArray<NSString *> *FLEXingExternalLexiconSDKClassNames(void);

/// 本 App 可执行的广告类只读取用户导入的 bundle 专属类，且必须先显式启用执行开关；SDK 类名不在此处自动视为广告。
BOOL FLEXingExternalLexiconIsKnownAdClass(NSString * _Nullable bundleID, NSString * _Nullable className);

/// 本 App 已知广告类列表（不含 SDK 通用表），用于探索页「外部情报」行。
NSArray<NSString *> *FLEXingExternalLexiconAdClassesForBundle(NSString * _Nullable bundleID);

/// 是否有本 App 的开屏预防条目（用于「开屏处理」默认开）。
BOOL FLEXingExternalLexiconHasSplashRulesForBundle(NSString * _Nullable bundleID);

/// 本 App 的开屏预防条目：默认关闭；只有用户显式启用执行开关后才会返回。
/// @{ @"class", @"selector", @"kind"(NSNumber) }；class 以 "+" 开头表示类方法。
NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconSplashEntriesForBundle(NSString * _Nullable bundleID);
/// 仅供探索页生成停用草稿 / AI 上下文读取，不会参与自动执行。
NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconRawSplashEntriesForBundle(NSString * _Nullable bundleID);

/// 用户导入的强力档条目：默认关闭；只有用户显式启用执行开关后才会返回。
NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconStrongEntriesForBundle(NSString * _Nullable bundleID);
NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconRawStrongEntriesForBundle(NSString * _Nullable bundleID);

/// 数据层模板只供探索页生成停用草稿 / AI 上下文使用，不自动注入 UnitEngine。
NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconRawDataFilterTemplatesForBundle(NSString * _Nullable bundleID);

/// App 专章里的服务端广告配置键（KVC / JSON 字段名），用于学习型数据层判据。
/// 这些键不依赖 tags，只要出现在 App 专章里就直接并入；无记录返回空数组。
NSArray<NSString *> *FLEXingExternalLexiconRawAdConfigKeysForBundle(NSString * _Nullable bundleID);

/// 结构化配置键条目：@{ @"key": 字段名, @"path": 可选 JSON 路径,
///                       @"expectedType": 可选 boolean/number/string,
///                       @"replacement": 可选替换值 }。
/// 有 path 的条目只改该路径上的字段，避免全局同名 key 误伤正常业务开关。
NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconRawAdConfigKeyEntriesForBundle(NSString * _Nullable bundleID);

/// 用户导入情报记录的 App 版本（可能已过期），无记录返回 nil。
NSString * _Nullable FLEXingExternalLexiconRawPluginGateForBundle(NSString * _Nullable bundleID);

/// 从本进程容器 Library/Preferences/flexing.externalrules.plist 读取用户导入词库。
/// 默认内嵌版本为 0；导入版本必须 >0，且至少包含一个有效情报类别。
BOOL FLEXingExternalLexiconReloadOverride(void);
/// 导入的执行型规则默认关闭；只有用户在全局广告探索页明确确认后才启用。
BOOL FLEXingExternalLexiconExecutableRulesEnabled(void);
void FLEXingExternalLexiconSetExecutableRulesEnabled(BOOL enabled);
/// 导入 plist / JSON 解码后的字典；同时兼容 FLEXing.ExternalAdRules/v2 提取文件。
/// 成功后原子写入容器文件并立即刷新内存索引。
BOOL FLEXingExternalLexiconImportData(NSDictionary *data, NSError **error);
/// 当前容器词库文件路径（供 UI 展示 / 导出说明）。
NSString *FLEXingExternalLexiconOverridePath(void);

/// 诊断：表规模与本 App 命中情况。
NSDictionary<NSString *, id> *FLEXingExternalLexiconDiagnostics(NSString * _Nullable bundleID);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
