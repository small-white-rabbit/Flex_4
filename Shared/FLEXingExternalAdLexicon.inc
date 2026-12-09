// 外部情报库不再编译期内嵌任何第三方 App / SDK 规则。
// 用户主动导入 flexing.externalrules.plist 或 FLEXing.ExternalAdRules/v2 JSON 后，
// 由 FLEXingExternalAdLexicon.m 从目标 App 的 Library/Preferences 读取。
static const char * const kFLEXingExtSDKClasses[] = { NULL };
static const FLEXingExtPair kFLEXingExtAppClasses[] = { { NULL, NULL } };
static const FLEXingExtSplashEntry kFLEXingExtSplash[] = { { NULL, NULL, NULL, 0 } };
static const FLEXingExtSplashEntry kFLEXingExtStrong[] = { { NULL, NULL, NULL, 0 } };
static const FLEXingExtFilterEntry kFLEXingExtFilters[] = { { NULL, NULL, NULL, NULL, NULL } };
static const FLEXingExtPair kFLEXingExtAdConfigKeys[] = { { NULL, NULL } };
static const FLEXingExtPair kFLEXingExtGates[] = { { NULL, NULL } };
