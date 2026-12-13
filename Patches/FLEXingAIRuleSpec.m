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
    persistentRule[@"note"] = @"PersistentHidden 在真实规则中属于 L2，并 hook layoutSubviews；仅用于独立广告类，不要用于与正常内容同处一个列表的 UITableViewCell / UICollectionViewCell。";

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

    // 动作目录：与规则编辑器「选择动作」同源，供 AI 生成规则时自校验。
    // 这里只描述前置条件，不放松 FLEXingAIRuleValidator 的运行时硬门禁。
    NSArray<NSDictionary *> *actionCatalog = @[
        @{@"action": @0, @"name": @"ReturnValue", @"displayName": @"覆盖返回值", @"layer": @1,
          @"requires": @"返回类型非 void；不调用原实现；value 按 valueType 填写", @"risk": @"medium"},
        @{@"action": @1, @"name": @"Skip", @"displayName": @"跳过原实现", @"layer": @1,
          @"requires": @"无签名限制；避开生命周期/析构/清理回调（会堵死结束路径）", @"risk": @"high"},
        @{@"action": @2, @"name": @"SetArgument", @"displayName": @"修改参数", @"layer": @1,
          @"requires": @"至少 1 个用户参数；argumentIndex 从 1 起；0 参数 void 方法无效", @"risk": @"medium"},
        @{@"action": @3, @"name": @"CallOrigThenOverride", @"displayName": @"调用后覆盖", @"layer": @1,
          @"requires": @"返回类型非 void；先跑原实现再覆盖返回值", @"risk": @"medium"},
        @{@"action": @4, @"name": @"Hidden", @"displayName": @"隐藏元素", @"layer": @2,
          @"requires": @"className 在 viewTree；hidden=YES 并回收占位；列表 Cell 优先用数据层 FilterAdItems", @"risk": @"low"},
        @{@"action": @5, @"name": @"AlphaZero", @"displayName": @"设为透明", @"layer": @2,
          @"requires": @"className 在 viewTree；alpha=0 且禁用交互，占位不会消失", @"risk": @"low"},
        @{@"action": @6, @"name": @"DisableInteraction", @"displayName": @"禁用交互", @"layer": @2,
          @"requires": @"className 在 viewTree；只关交互，广告仍可见", @"risk": @"low"},
        @{@"action": @7, @"name": @"RemoveFromSuperview", @"displayName": @"从父视图移除", @"layer": @2,
          @"requires": @"className 在 viewTree；不可恢复", @"risk": @"high"},
        @{@"action": @8, @"name": @"FinishCountdown", @"displayName": @"结束倒计时", @"layer": @2,
          @"requires": @"启动广告视图；把倒计时归零", @"risk": @"medium"},
        @{@"action": @9, @"name": @"ActivateControl", @"displayName": @"触发跳过控件", @"layer": @2,
          @"requires": @"启动广告视图且存在唯一原生跳过按钮", @"risk": @"medium"},
        @{@"action": @10, @"name": @"ReclaimConstraints", @"displayName": @"约束归零", @"layer": @3,
          @"requires": @"容器视图；约束归零 + layoutIfNeeded", @"risk": @"medium"},
        @{@"action": @11, @"name": @"ReclaimFrame", @"displayName": @"frame 归零", @"layer": @3,
          @"requires": @"容器视图；frame 归零 + layoutIfNeeded", @"risk": @"medium"},
        @{@"action": @12, @"name": @"ReclaimRowHeight", @"displayName": @"行高归零", @"layer": @3,
          @"requires": @"必须配对 pairedRuleUUID 指向数量规则，否则校验器拒绝", @"risk": @"high"},
        @{@"action": @13, @"name": @"FilterAdItems", @"displayName": @"过滤广告条目", @"layer": @1,
          @"requires": @"方法返回数组/对象；按 isAd/adType 等字段过滤（adFilterKeys）", @"risk": @"low"},
        @{@"action": @14, @"name": @"AutoCleanAdSubviews", @"displayName": @"自动清扫广告子视图", @"layer": @1,
          @"requires": @"hook layoutSubviews/didMoveToSuperview；视图类；adFilterKeys 为类名关键词", @"risk": @"medium"},
        @{@"action": @15, @"name": @"PersistentHidden", @"displayName": @"持久隐藏", @"layer": @2,
          @"requires": @"selector 必须为 layoutSubviews；仅独立广告类；className 在 viewTree；不要用于列表 Cell（Row 仍在数据源里，会让相邻正常 Cell 错位）", @"risk": @"low"},
        @{@"action": @17, @"name": @"SkipAdInsertion", @"displayName": @"拦截广告插入点", @"layer": @1,
          @"requires": @"插入点方法应带参数；条件跳过后广告 model 不进列表", @"risk": @"medium"},
        @{@"action": @18, @"name": @"InvokeAdFinish", @"displayName": @"触发结束/跳过", @"layer": @1,
          @"requires": @"宿主方法 0 个参数且返回 void；value 填同类的 0 参数 void 结束 selector（如 enterApp），先跑原实现再调用", @"risk": @"medium"},
        @{@"action": @19, @"name": @"CollapseAdCell", @"displayName": @"广告 Cell 受控坍陷", @"layer": @2,
          @"requires": @"detectionConfidence >= 80 且 recoverable=YES；一般由 AI 生成", @"risk": @"high"}
    ];

    NSDictionary *diagnostics = @{
        @"coverage": @"顶层 coverage：每个 focus 类是否具备 detailedClasses / viewTree 证据、关联规则数与可操作重采建议；intentAlignment 提示「描述场景与关注类不符」，webContent 摘要与 recommendations 里的 WebView 盲区提示说明目标页面是否被采集；canProduceL1Rules/canProduceL2Rules 为 false 时不要硬凑规则。",
        @"candidateSelectors": @"顶层 candidateSelectors：结束/跳过 selector 与广告标记 getter 候选；source 区分 runtime.detailedClasses 与 existingRules，usableForInvokeAdFinish=true 可直接作为 action=18 的 value；adFlagGetter / adFlagSetter / adFlagRuleFromExistingRule 与 suggestedAdFilterKey 是信息流广告的数据层证据。",
        @"adCandidates": @"顶层 adCandidates：当前页面疑似广告位节点索引（nodeId/className/frame/ancestorSignature）。信息流广告常与正常内容共用同一 Cell 类，此处可能没有独立节点，需改用 candidateSelectors 里的广告身份证据。",
        @"webViews": @"顶层 webViews：当前页面 WKWebView 索引（onScreen / offscreenPreload / compositingViewCount / businessViewControllers）、blockAdHostsEnabled、原生视图树盲区说明与手动处理步骤。visibleWebContentCount=0 表示目标广告所在页面没被采集；WKCompositingView 以下的 DOM 广告不能用 L2/L3 视图规则。",
        @"ruleSummary": @"顶层 ruleSummary：existingRules 数量、启用分布、按 action/layer/adType 与类名的统计；warnings 会指出 Skip 占比过高这类策略失衡。",
        @"capture.truncation": @"capture.truncation：结构化裁剪观测值与限额；truncated=true 时优先确认 focus 类是否被裁掉。",
        @"evidenceSummary": @"顶层 evidenceSummary（schemaVersion 3）：由采集结果直接计数的证据概览——视觉候选 / 数据模型候选 / 插入点候选 / 显示位置 / 模型↔Cell 绑定数 / 未解析关系 / 受保护邻居 / 误伤嫌疑，以及 recommendedNextCapture（下一步该采什么）。先读这里。",
        @"evidenceFusion": @"顶层 evidenceFusion：五个问题分开回答（isAdObject / isAdDataModel / isInsertionPoint / isDisplayLocation / actionRisk），每个只认对应层的证据；protectedNeighbors 是广告行相邻、必须保留的正常行；candidateCategories 区分视觉 / 数据 / 配置三类候选与各自置信度。",
        @"listStructures": @"顶层 listStructures：每个 UITableView / UICollectionView 的 dataSource / delegate 类与指针、宿主 VC、分区行数、respondsTo，以及可见 Cell 的 indexPath / reuseIdentifier / 绑定模型类 / hidden / alpha / 高度；viewTree 中 Cell 节点的 listCell 字段与之按 nodeId 关联。",
        @"dataFlow": @"顶层 dataFlow：events（数据出口首次出现 / 数量变化 / 新增对象，含下标与类名）、arraySnapshots（每个出口最近的类分布与类序列）、filterOutcomes（过滤前后数量）、modelBindings（Cell 的 strong 属性持有的模型及广告语义字段；evidence=dataflow_pointer_match 为最强证据）、listObservation（用户启动的列表运行时观察：indexPath → Cell → 模型、行数变化、点击）、objectRelations（relationKind 区分 declaredReference / runtimeObservedReference / viewBinding / dataFlowEdge）。",
        @"lifecycle": @"顶层 lifecycle：与上一份快照（基线或上一次导出）的差异——新增 / 消失的类、VC 切换、列表行数与可见 Cell 类分布变化、同一 Cell 换位（复用）。用于随机插入广告与「隐藏后布局错位」。",
        @"controlChains": @"顶层 controlChains：listChains（列表数据源 / 代理实现了哪些方法，evidence=runtime_observed 表示观察期间真的被调用）与 controlTargets（UIControl target/action，只读）。",
        @"ruleEffects": @"顶层 ruleEffects：现有规则本次运行命中数、listCellViewLayerWarnings（对列表 Cell 做视图层隐藏的规则）、collateralSuspects（非广告却被隐藏的行）、数据层过滤前后数量、F6 放行 / 收缩原因、广告配置改写的逐路径审计。"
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
            @"无法用现有动作可靠表达时输出空数组 []。",
            @"先读顶层 coverage：若 focus 类不在 runtime.detailedClasses 或 viewTree，不要编造 className/selector，按 coverage.recommendations 重新采集或输出空数组 []。",
            @"candidateSelectors 中 usableForInvokeAdFinish=true 的条目可直接作为 action=18 的 value，且规则 className 必须与该条目一致、selector 为 0 参数 void 方法；source=existingRules 的条目先看 existingAction/existingEnabled，判断结束路径是否已被 Skip 堵死。",
            @"adCandidates 是当前页面疑似广告位节点索引，ruleSummary 是已有规则分布；先查重再新增，避免把已生效规则改成 Skip。",
            @"信息流广告与正常内容常共用同一个 Cell 类，靠数据里的广告身份字段区分：先在 candidateSelectors 找 adFlagGetter / adFlagSetter / adFlagRuleFromExistingRule 及其 suggestedAdFilterKey，优先对「取数组」的数据源用 action=13 FilterAdItems 或广告插入点用 action=17 SkipAdInsertion；只对 adIdentityLabel 这类 getter/setter 用 Skip 只会隐藏「广告」标签，不会让广告条目消失。",
            @"schemaVersion 3：先读 evidenceSummary 与 evidenceFusion。isInsertionPoint 里 evidence=runtime_observed 的出口（hostClass + selector）优先生成 FilterAdItems(13)，className 用 hostClass、selector 用该出口；evidence=display_side_only 只是展示侧数据源，必须在 runtime.detailedClasses 找到其返回数组的方法后再生成，并在 note 写明「待数据流确认」。",
            @"广告 Cell 与正常 Cell 同属一个列表（listStructures 同一 listNodeId）时，禁止对广告 Cell 生成 Hidden(4) / PersistentHidden(15) / AlphaZero(5) / RemoveFromSuperview(7)；ruleEffects.listCellViewLayerWarnings 中已有的此类规则应建议停用并改为数据层规则。evidenceFusion.protectedNeighbors 中的行必须在 note 中说明会被保留。",
            @"evidenceSummary.recommendedNextCapture 不为 none 且证据不足以确定数据入口时，输出空数组 []（用户会按该建议重新采集），不要用视图层规则硬凑。",
            @"WKCompositingView / WKContentView 以下的广告是 DOM 元素，不是 UIView，FLEX 视图选择器与原生视图树都无法选择具体广告元素；禁止对这类广告生成 L2/L3 视图规则（action=4/5/6/7/10/11/12/15/19）。先读 webViews：若 webAdRuleEnabled=false 或 visibleWebContentCount=0，不要硬凑规则，输出 [] 并在 note 里提示用户在插件内「探测网页广告 → 存为规则」生成 action=20 HideWebAd 规则，或在广告真实显示的页面重新采集；action=20 与 action=16 都使用虚拟类，无法通过 AI 导入校验，不要输出这两个动作的 AI 规则，也不要建议开启域名拦截。"
        ],
        @"requiredBaseFields": @[
            @"schemaVersion", @"ruleUUID", @"bundleIdentifier", @"enabled", @"layer", @"action", @"valueType", @"source",
            @"installPhase", @"scope", @"singleHookOwner", @"recoverable", @"isClassMethod", @"abiValidated",
            @"argumentIndex", @"sameClassIndex", @"needsVersionReview", @"adType", @"strategyRank",
            @"detectionConfidence", @"executionSafety", @"verificationResult", @"name", @"className"
        ],
        @"optionalFields": @[
            @"note", @"selector", @"typeEncoding", @"value", @"ancestorSignature", @"windowClass", @"preciseTargeting",
            @"siblingIndexTargeting", @"adFilterKeys", @"conditionKeyPath", @"conditionValue", @"pinned",
            @"conditions", @"conditionsMatchAny"
        ],
        @"actionLayers": @{
            @"L1": @[@0, @1, @2, @3, @13, @14, @16, @17, @18],
            @"L2": @[@4, @5, @6, @7, @8, @9, @15, @19],
            @"L3": @[@10, @11, @12]
        },
        @"actionCatalog": actionCatalog,
        @"diagnostics": diagnostics,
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
