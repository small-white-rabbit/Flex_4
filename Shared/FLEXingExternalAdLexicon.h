//
//  FLEXingExternalAdLexicon.h
//  FlexPatch — 外部情报库（三方去广告插件逆向规则，编译期内嵌、只读）
//
//  数据来源：_reverse/output/FLEXing_ExternalAdRules_v2.json
//  生成：tools/gen_external_ad_lexicon.py → Shared/FLEXingExternalAdLexicon.inc
//  只收「广告」标签规则，会员/破解与越狱检测规则在生成阶段已丢弃。
//
//  口径（MEMORY §5 记忆铁律）：外部情报命中**不写** FLEXingAdMemory；只作为评分证据、
//  开屏预防层与数据层模板的先验，用户在探索页确认后才按「手动标记」写入记忆。
//  全部查询是纯查表（首次调用时在调用线程建一次字典），不碰 ObjC 运行时。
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

/// 三方 SDK 广告类精确名（316 个，外部插件实际 hook 过）。
BOOL FLEXingExternalLexiconIsKnownSDKClass(NSString * _Nullable className);

/// 本 App 已知广告类（bundle 专属 + SDK 精确名）。bundleID 可传 nil 只查 SDK。
BOOL FLEXingExternalLexiconIsKnownAdClass(NSString * _Nullable bundleID, NSString * _Nullable className);

/// 本 App 已知广告类列表（不含 SDK 通用表），用于探索页「外部情报」行。
NSArray<NSString *> *FLEXingExternalLexiconAdClassesForBundle(NSString * _Nullable bundleID);

/// 是否有本 App 的开屏预防条目（用于「开屏处理」默认开）。
BOOL FLEXingExternalLexiconHasSplashRulesForBundle(NSString * _Nullable bundleID);

/// 本 App 的开屏预防条目：@{ @"class", @"selector", @"kind"(NSNumber) }。
/// class 以 "+" 开头表示类方法。
NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconSplashEntriesForBundle(NSString * _Nullable bundleID);

/// 强力档条目（init / alloc / shared* 返回 nil，精确类名）：@{ @"class", @"selector" }。
NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconStrongEntriesForBundle(NSString * _Nullable bundleID);

/// 数据层模板：@{ @"class", @"selector", @"keys"(逗号分隔 key / key=value), @"itemClasses" }。
NSArray<NSDictionary<NSString *, id> *> *FLEXingExternalLexiconDataFilterTemplatesForBundle(NSString * _Nullable bundleID);

/// App 专章里的服务端广告配置键（KVC / JSON 字段名），用于学习型数据层判据。
/// 这些键不依赖 tags，只要出现在 App 专章里就直接并入；无记录返回空数组。
NSArray<NSString *> *FLEXingExternalLexiconAdConfigKeysForBundle(NSString * _Nullable bundleID);

/// 外部插件当时针对的 App 版本（可能已过期），无记录返回 nil。
NSString * _Nullable FLEXingExternalLexiconPluginGateForBundle(NSString * _Nullable bundleID);

/// 尝试从本进程容器 Library/Preferences/flexing.externalrules.plist 读取热更新词库。
/// 版本必须高于内嵌表、且 sdkClasses 是非空数组，否则忽略并继续用内嵌兜底。
/// 返回 YES 表示本次采用了容器文件。可重复调用（用于运行中手动刷新）。
BOOL FLEXingExternalLexiconReloadOverride(void);

/// 诊断：表规模与本 App 命中情况。
NSDictionary<NSString *, id> *FLEXingExternalLexiconDiagnostics(NSString * _Nullable bundleID);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
