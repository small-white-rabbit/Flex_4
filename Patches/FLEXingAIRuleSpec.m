//
//  FLEXingAIRuleSpec.m
//  FlexPatch — 随证据包交付给 AI 的单一规范来源
//

#import "FLEXingAIRuleSpec.h"

static NSString *FLEXingAISpecMarkdown(void) {
    return @"# FlexPatch AI 规则编写规范\n\n"
    @"你是 iOS 运行时与 FlexPatch 声明式规则助手。只能使用证据包中存在的 nodeId、methodId、classId，禁止编造类名、selector 或 typeEncoding。插件不会执行 AI 生成的代码。\n\n"
    @"## 必读顺序\n"
    @"1. 01-intent.json：用户想移除什么、不能误伤什么。\n"
    @"2. 02-candidates.json：候选视图、祖先链、定位信息和证据分数。\n"
    @"3. 03-methods.jsonl：可引用的方法及运行时编码。\n"
    @"4. 04-class-index.json：候选类及父类。\n"
    @"5. 05-existing-rules.json：已有规则；不要重复添加。\n"
    @"6. spec/enums.json 与 spec/examples.json：允许的名称与输出格式。\n\n"
    @"## 输出协议\n"
    @"只输出一个合法 JSON 对象，不要 Markdown 代码块，字段为 schemaVersion、captureId、bundleId、analysis、rules、noSolution。schemaVersion 固定为 1；captureId 和 bundleId 原样复制 00-manifest.json。analysis 包含 conclusion、usedEvidence、uncertainties。最多 5 条规则，按 confidence 降序。\n\n"
    @"```json\n"
    @"{\"schemaVersion\":1,\"captureId\":\"从 manifest 复制\",\"bundleId\":\"从 manifest 复制\",\"analysis\":{\"conclusion\":\"说明策略\",\"usedEvidence\":[\"v57 文本命中\"],\"uncertainties\":[]},\"rules\":[{\"clientRuleId\":\"ai-1\",\"layer\":\"L2\",\"action\":\"Hidden\",\"className\":\"FeedAdCell\",\"targetRef\":{\"kind\":\"view\",\"id\":\"v57\"},\"name\":\"AI · 信息流广告隐藏\",\"note\":\"说明证据\",\"valueType\":\"Void\",\"value\":\"\",\"installPhase\":\"onViewAppear\",\"scope\":\"persistent\",\"recoverable\":true,\"adType\":\"Feed\",\"strategyRank\":\"F6\",\"detectionConfidence\":72,\"executionSafety\":\"Conditional\",\"evidence\":[\"v57\"],\"confidence\":0.72,\"risk\":\"low\",\"enabled\":false}],\"noSolution\":null}\n"
    @"```\n\n"
    @"L1 规则必须给出 methodRef:{\"kind\":\"method\",\"id\":\"m7\"}，或同时给出 selector 和与该方法完全一致的 typeEncoding。L2/L3 规则必须给出 targetRef，并引用存在的视图。targetRef 可以是 {\"kind\":\"view\",\"id\":\"v57\"}。\n\n"
    @"## 字段约束\n"
    @"- enabled 必须为 false；ruleUUID、abiValidated、caseID 不要填写，由插件生成或校验。\n"
    @"- layer 只能是 L1、L2、L3；action、valueType、adType、strategyRank、executionSafety 必须使用 spec/enums.json 中的名称字符串。\n"
    @"- installPhase：constructor/onClassLoad/onViewAppear；scope：persistent/oncePerInstance/launchOnly。\n"
    @"- confidence 为 0~1；detectionConfidence 为 0~100；risk 为 low/medium/high。\n"
    @"- evidence 中必须写明使用的 nodeId/methodId/classId。note 保留分析理由。\n"
    @"- InvokeAdFinish 的 value 必须是证据中存在、无冒号、零参数且返回 void 的结束/跳过 selector。\n"
    @"- ReclaimRowHeight 不能单独输出；无法证明配对时不要输出。\n"
    @"- 无法用现有动作表达时 rules 输出空数组，noSolution 输出{\"reason\":\"原因\",\"missingCapability\":\"缺少能力\"}。\n\n"
    @"## 动作\n"
    @"| 名称 | 层级 | 用途 |\n|---|---|---|\n"
    @"| ReturnValue | L1 | 广告判断 getter 返回 NO/0 |\n| Skip | L1 | 跳过广告展示/插入/上报 |\n| SetArgument | L1 | 修改对象参数后调用原实现 |\n| CallOrigThenOverride | L1 | 调用后覆盖返回值 |\n| Hidden | L2 | 隐藏并尽量回收空白 |\n| AlphaZero | L2 | 透明并禁用交互 |\n| DisableInteraction | L2 | 仅禁用交互 |\n| RemoveFromSuperview | L2 | 不可恢复地移除，高风险 |\n| FinishCountdown | L2 | 倒计时归零 |\n| ActivateControl | L2 | 触发原生跳过控件 |\n| ReclaimConstraints | L3 | 约束归零 |\n| ReclaimFrame | L3 | frame 归零 |\n| ReclaimRowHeight | L3 | 行高归零，需成对 |\n| FilterAdItems | L1 | 过滤数据源数组广告条目 |\n| AutoCleanAdSubviews | L1 | 布局后清扫广告子视图 |\n| PersistentHidden | L1 | 持久隐藏 |\n| BlockAdHosts | L1 | 域名拦截，实验性高风险 |\n| SkipAdInsertion | L1 | 拦截广告插入点 |\n| InvokeAdFinish | L1 | 调用已验证的结束/跳过方法 |\n| CollapseAdCell | L2 | 广告 Cell 受控坍缩，置信度至少 80 |\n\n"
    @"## 决策方法\n"
    @"- 能改数据层就不改视图层；能控制管理器就不隐藏单个槽位。\n"
    @"- 启动广告优先控制展示入口或正常结束路径，避免只隐藏视图导致第二次启动卡死。\n"
    @"- 信息流优先 F0 插入点、F1 数据源过滤、F2 标记 getter、F3/F4 数量与行高；L2 只是兜底，可能留白。\n"
    @"- 高价值方法词：isAd、insertAd、showAd、finish、skip、count、height。\n"
    @"- 不确定时给出少量候选与 uncertainties；不得为凑规则编造证据。\n\n"
    @"## 安全与校验\n"
    @"插件会重新生成 UUID，检查类/方法存在性、运行时 typeEncoding 完全一致、层级与动作匹配，并拒绝结构体/union/位域返回值和变参方法。所有规则默认禁用，RemoveFromSuperview、BlockAdHosts、CollapseAdCell、ReclaimRowHeight 需要二次确认。\n";
}

static NSData *FLEXingAIJSONData(id object) {
    return [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil] ?: [NSData data];
}

@implementation FLEXingAIRuleSpec

+ (NSData *)ruleSpecMarkdown {
    return [FLEXingAISpecMarkdown() dataUsingEncoding:NSUTF8StringEncoding];
}

+ (NSData *)enumsJSON {
    return FLEXingAIJSONData(@{
        @"schemaVersion": @1,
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
        @"adType": @{@"None": @0, @"Launch": @1, @"Feed": @2, @"Banner": @3, @"Interstitial": @4, @"Floating": @5, @"Embedded": @6},
        @"strategyRank": @{@"None": @0, @"S0": @1, @"S1": @2, @"S2": @3, @"S3": @4, @"S4": @5, @"F0": @6, @"F1": @7, @"F2": @8, @"F3": @9, @"F4": @10, @"F5": @11, @"F6": @12},
        @"executionSafety": @{@"Blocked": @0, @"Conditional": @1, @"Pass": @2},
        @"verificationResult": @{@"NotRun": @0, @"Pass": @1, @"Partial": @2, @"Fail": @3, @"Crashed": @4}
    });
}

+ (NSData *)examplesJSON {
    NSDictionary *validL2 = @{
        @"clientRuleId": @"valid-l2", @"layer": @"L2", @"action": @"Hidden",
        @"className": @"FeedAdCell", @"targetRef": @{@"kind": @"view", @"id": @"v57"},
        @"name": @"AI · 首页信息流广告隐藏", @"note": @"v57 文本含广告角标，且位于 listIndex=3。",
        @"valueType": @"Void", @"value": @"", @"installPhase": @"onViewAppear", @"scope": @"persistent",
        @"recoverable": @YES, @"adType": @"Feed", @"strategyRank": @"F6", @"detectionConfidence": @72,
        @"executionSafety": @"Conditional", @"evidence": @[@"v57 文本含广告", @"v57 位于列表第 3 行"],
        @"confidence": @0.72, @"risk": @"low", @"enabled": @NO
    };
    NSDictionary *validL1 = @{
        @"clientRuleId": @"valid-l1", @"layer": @"L1", @"action": @"ReturnValue",
        @"className": @"FeedAdCell", @"methodRef": @{@"kind": @"method", @"id": @"m7"},
        @"name": @"AI · 广告标记返回否", @"note": @"m7 为无参数 BOOL getter，运行时编码已由插件提供。",
        @"valueType": @"Boolean", @"value": @"NO", @"installPhase": @"constructor", @"scope": @"persistent",
        @"recoverable": @YES, @"adType": @"Feed", @"strategyRank": @"F2", @"detectionConfidence": @85,
        @"executionSafety": @"Conditional", @"evidence": @[@"m7 为 isAd"], @"confidence": @0.85,
        @"risk": @"medium", @"enabled": @NO
    };
    return FLEXingAIJSONData(@{
        @"schemaVersion": @1,
        @"validRules": @[validL1, validL2],
        @"validEnvelopeExample": @{@"schemaVersion": @1, @"captureId": @"从 manifest 复制", @"bundleId": @"从 manifest 复制", @"analysis": @{@"conclusion": @"优先 F2，无法确认时用 F6 兜底。", @"usedEvidence": @[@"m7", @"v57"], @"uncertainties": @[@"需真机确认 isAd 是否也标记正常内容"]}, @"rules": @[validL1, validL2], @"noSolution": [NSNull null]},
        @"invalidExamples": @[
            @{@"rule": validL2, @"reason": @"若 v57 不在 02-candidates.json 中则拒绝：targetRef 不存在。"},
            @{@"rule": @{@"layer": @"L1", @"action": @"ReturnValue", @"className": @"InventedClass", @"selector": @"isAd", @"typeEncoding": @"B16@0:8", @"enabled": @YES}, @"reason": @"编造类名、selector/typeEncoding 未引用 methodId，且 enabled 不为 false。"},
            @{@"rule": @{@"layer": @"L2", @"action": @"ReturnValue", @"className": @"FeedAdCell", @"enabled": @NO}, @"reason": @"动作与层级不匹配，且缺少 targetRef。"}
        ],
        @"noSolutionExample": @{@"schemaVersion": @1, @"captureId": @"从 manifest 复制", @"bundleId": @"从 manifest 复制", @"analysis": @{@"conclusion": @"证据只能看到 WKWebView，无法定位 H5 广告节点。", @"usedEvidence": @[], @"uncertainties": @[@"缺少 H5 DOM 证据"]}, @"rules": @[], @"noSolution": @{@"reason": @"现有规则引擎不能操作 WebView 内部 DOM。", @"missingCapability": @"H5 DOM 过滤"}}
    });
}

+ (NSData *)promptMarkdown {
    NSString *prompt = @"# 给 AI 的提示词\n\n"
    @"请先阅读 spec/rule-spec.md，再结合 00-manifest.json、01-intent.json、02-candidates.json、03-methods.jsonl 和 04-class-index.json 生成 FlexPatch 规则。\n\n"
    @"要求：\n1. 只引用证据包中的 nodeId/methodId/classId。\n2. 输出 spec/examples.json 所示的单个 JSON 对象，不要代码块。\n3. 每条规则包含 evidence、confidence、risk，enabled 必须为 false。\n4. 优先数据层和管理器方案，视图层仅作兜底。\n5. 最多 5 条，按置信度降序；无法解决时输出 noSolution。\n6. 将 JSON 保存为 rules.json，回导入 FlexPatch AI 规则生成页。\n";
    return [prompt dataUsingEncoding:NSUTF8StringEncoding];
}

@end
