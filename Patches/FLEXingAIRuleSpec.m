//
//  FLEXingAIRuleSpec.m
//  FlexPatch — 随分析树交付给 AI 的真实规则格式说明
//
//  规则示例严格对齐 FLEXingRule -toDictionary 与当前 FLEXingRules-*.json：
//  顶层是数组，枚举全部使用数值，固定基础字段全部保留。
//

#import "FLEXingAIRuleSpec.h"

static NSDictionary *FLEXingAIBaseRule(NSString *name, NSString *className, NSInteger layer, NSInteger action) {
    return [@{
        @"schemaVersion": @1,
        @"ruleUUID": @"4E8D7A4C-7B6E-4E52-9F1C-2A3B4C5D6E7F",
        @"bundleIdentifier": @"从 capture.bundleId 原样复制",
        @"enabled": @NO,
        @"layer": @(layer),
        @"action": @(action),
        @"valueType": @0,
        @"source": @0,
        @"installPhase": @"constructor",
        @"scope": @"persistent",
        @"singleHookOwner": @YES,
        @"recoverable": @YES,
        @"isClassMethod": @NO,
        @"abiValidated": @YES,
        @"argumentIndex": @0,
        @"sameClassIndex": @0,
        @"needsVersionReview": @NO,
        @"adType": @0,
        @"strategyRank": @0,
        @"detectionConfidence": @0,
        @"executionSafety": @0,
        @"verificationResult": @0,
        @"name": name,
        @"className": className
    } mutableCopy];
}

@implementation FLEXingAIRuleSpec

+ (NSDictionary *)enumDictionary {
    return @{
        @"layer": @{@"L1": @1, @"L2": @2, @"L3": @3},
        @"action": @{
            @"ReturnValue": @0, @"Skip": @1, @"SetArgument": @2, @"CallOrigThenOverride": @3,
            @"Hidden": @4, @"AlphaZero": @5, @"DisableInteraction": @6, @"RemoveFromSuperview": @7,
            @"FinishCountdown": @8, @"ActivateControl": @9, @"ReclaimConstraints": @10,
            @"ReclaimFrame": @11, @"ReclaimRowHeight": @12, @"FilterAdItems": @13,
            @"AutoCleanAdSubviews": @14, @"PersistentHidden": @15, @"BlockAdHosts": @16,
            @"SkipAdInsertion": @17, @"InvokeAdFinish": @18, @"CollapseAdCell": @19
        },
        @"valueType": @{@"Void": @0, @"Object": @1, @"Boolean": @2, @"Integer": @3, @"Floating": @4, @"String": @5, @"Null": @6},
        @"source": @{@"Local": @0, @"Subscribed": @1},
        @"adType": @{@"None": @0, @"Launch": @1, @"Feed": @2, @"Banner": @3, @"Interstitial": @4, @"Floating": @5, @"Embedded": @6},
        @"strategyRank": @{@"None": @0, @"S0": @1, @"S1": @2, @"S2": @3, @"S3": @4, @"S4": @5, @"F0": @6, @"F1": @7, @"F2": @8, @"F3": @9, @"F4": @10, @"F5": @11, @"F6": @12},
        @"executionSafety": @{@"Blocked": @0, @"Conditional": @1, @"Pass": @2},
        @"verificationResult": @{@"NotRun": @0, @"Pass": @1, @"Partial": @2, @"Fail": @3, @"Crashed": @4}
    };
}

+ (NSDictionary *)guideDictionary {
    NSMutableDictionary *skipRule = [FLEXingAIBaseRule(@"AI · 跳过广告展示入口", @"AdManager", 1, 1) mutableCopy];
    skipRule[@"selector"] = @"showAd:";
    skipRule[@"typeEncoding"] = @"v24@0:8@16";
    skipRule[@"note"] = @"依据 runtime.detailedClasses 中 AdManager 的实例方法签名；阻止广告对象创建和展示。";

    NSMutableDictionary *returnRule = [FLEXingAIBaseRule(@"AI · 广告标记返回否", @"FeedItem", 1, 0) mutableCopy];
    returnRule[@"selector"] = @"isAd";
    returnRule[@"typeEncoding"] = @"B16@0:8";
    returnRule[@"valueType"] = @2;
    returnRule[@"value"] = @"NO";
    returnRule[@"detectionConfidence"] = @85;
    returnRule[@"note"] = @"只改广告标记 getter；必须确认该字段不会被正常内容复用。";

    NSMutableDictionary *hiddenRule = [FLEXingAIBaseRule(@"AI · 隐藏当前广告视图", @"FeedAdView", 2, 4) mutableCopy];
    hiddenRule[@"ancestorSignature"] = @"FeedContainer>UITableView";
    hiddenRule[@"windowClass"] = @"UIWindow";
    hiddenRule[@"preciseTargeting"] = @YES;
    hiddenRule[@"siblingIndexTargeting"] = @YES;
    hiddenRule[@"note"] = @"ancestorSignature、sameClassIndex 和 windowClass 必须直接取自 viewTree 对应节点。";

    NSMutableDictionary *persistentRule = [FLEXingAIBaseRule(@"AI · 持久隐藏独立广告类", @"SplashAdView", 2, 15) mutableCopy];
    persistentRule[@"selector"] = @"layoutSubviews";
    persistentRule[@"preciseTargeting"] = @YES;
    persistentRule[@"note"] = @"PersistentHidden 在真实规则中属于 L2，并 hook layoutSubviews；仅用于独立广告类。";

    NSMutableDictionary *filterRule = [FLEXingAIBaseRule(@"AI · 过滤信息流广告条目", @"NewsListViewController", 1, 13) mutableCopy];
    filterRule[@"selector"] = @"items";
    filterRule[@"typeEncoding"] = @"@16@0:8";
    filterRule[@"valueType"] = @6;
    filterRule[@"note"] = @"数据源数组按 isAd/adType 等字段过滤；优先于隐藏单个 Cell。";

    NSDictionary *invalidEnvelope = @{
        @"schemaVersion": @1,
        @"captureId": @"cap-example",
        @"analysis": @{@"conclusion": @"旧格式"},
        @"rules": @[skipRule],
        @"noSolution": [NSNull null]
    };

    NSMutableDictionary *invalidStringEnum = [FLEXingAIBaseRule(@"错误：字符串枚举", @"FeedAdView", 2, 4) mutableCopy];
    invalidStringEnum[@"layer"] = @"L2";
    invalidStringEnum[@"action"] = @"Hidden";

    NSMutableDictionary *invalidEnabled = [FLEXingAIBaseRule(@"错误：自动启用", @"AdManager", 1, 1) mutableCopy];
    invalidEnabled[@"selector"] = @"showAd:";
    invalidEnabled[@"typeEncoding"] = @"v24@0:8@16";
    invalidEnabled[@"enabled"] = @YES;

    NSDictionary *invalidInventedMethod = @{
        @"schemaVersion": @1,
        @"bundleIdentifier": @"从 capture.bundleId 原样复制",
        @"enabled": @NO,
        @"layer": @1,
        @"action": @1,
        @"valueType": @0,
        @"source": @0,
        @"installPhase": @"constructor",
        @"scope": @"persistent",
        @"singleHookOwner": @YES,
        @"recoverable": @YES,
        @"isClassMethod": @NO,
        @"abiValidated": @YES,
        @"argumentIndex": @0,
        @"sameClassIndex": @0,
        @"needsVersionReview": @NO,
        @"adType": @0,
        @"strategyRank": @0,
        @"detectionConfidence": @0,
        @"executionSafety": @0,
        @"verificationResult": @0,
        @"name": @"错误：编造方法",
        @"className": @"InventedAdManager",
        @"selector": @"disableAllAds",
        @"typeEncoding": @"v@:"
    };

    return @{
        @"formatVersion": @2,
        @"outputType": @"JSON array",
        @"summary": @"输出必须与当前 FLEXingRules-*.json 完全同构：顶层是规则数组，枚举使用数值，不使用旧版 envelope、字符串枚举、methodRef、targetRef、evidence、confidence、risk、analysis 或 noSolution 字段。",
        @"instructions": @[
            @"只输出一个 JSON 数组，不要 Markdown 代码块，不要任何解释文本。",
            @"每条规则都使用 ruleGuide.validExamples 中的固定基础字段；bundleIdentifier 必须等于 capture.bundleId。",
            @"layer、action、valueType、source、adType、strategyRank、executionSafety、verificationResult 必须使用 ruleGuide.enums 中的数值。",
            @"先沿 viewTree 找到广告视图，再沿 viewControllers/objectGraph 的 ivar 引用查找 Manager、配置、数据源和模型对象；不要只根据可见类名猜规则。",
            @"L1 规则的 className、selector、typeEncoding 必须能在 runtime.detailedClasses 的实例方法或类方法中找到；typeEncoding 必须原样复制。",
            @"L2/L3 规则的 className 必须出现在 viewTree；preciseTargeting=true 时 ancestorSignature、sameClassIndex、windowClass 必须取自同一节点。",
            @"PersistentHidden 必须使用 layer=2、action=15、selector=layoutSubviews；它不是 L1 动作。",
            @"enabled 必须为 false。ruleUUID 即使填写也会被插件重新生成；abiValidated 会由插件重新校验。",
            @"把证据 ID、节点路径、判断理由写进 note，不要增加真实规则模型中不存在的字段。",
            @"优先数据源、插入点、广告标记 getter、展示入口和结束路径；视图隐藏只作兜底。",
            @"无法用现有动作可靠表达时输出空数组 []。"
        ],
        @"requiredBaseFields": @[
            @"schemaVersion", @"ruleUUID", @"bundleIdentifier", @"enabled", @"layer", @"action", @"valueType", @"source",
            @"installPhase", @"scope", @"singleHookOwner", @"recoverable", @"isClassMethod", @"abiValidated",
            @"argumentIndex", @"sameClassIndex", @"needsVersionReview", @"adType", @"strategyRank",
            @"detectionConfidence", @"executionSafety", @"verificationResult", @"name", @"className"
        ],
        @"optionalFields": @[
            @"note", @"selector", @"typeEncoding", @"value", @"ancestorSignature", @"windowClass", @"preciseTargeting",
            @"siblingIndexTargeting", @"adFilterKeys", @"conditionKeyPath", @"conditionValue", @"pinned"
        ],
        @"actionLayers": @{
            @"L1": @[@0, @1, @2, @3, @13, @14, @16, @17, @18],
            @"L2": @[@4, @5, @6, @7, @8, @9, @15, @19],
            @"L3": @[@10, @11, @12]
        },
        @"enums": [self enumDictionary],
        @"validExamples": @[skipRule, returnRule, hiddenRule, persistentRule, filterRule],
        @"invalidExamples": @[
            @{@"output": invalidEnvelope, @"reason": @"旧版 envelope 不是当前规则文件格式；顶层必须是数组。"},
            @{@"output": @[invalidStringEnum], @"reason": @"layer/action 必须是数值，不是字符串。"},
            @{@"output": @[invalidEnabled], @"reason": @"AI 规则不能自动启用。"},
            @{@"output": @[invalidInventedMethod], @"reason": @"className/selector/typeEncoding 不存在于 runtime.detailedClasses。"}
        ],
        @"noSolutionOutput": @[]
    };
}

@end
