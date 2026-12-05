//
//  FLEXingStrategyPlanner.m
//  FlexPatch
//

#import "FLEXingStrategyPlanner.h"

@implementation FLEXingAdStrategyPlan

+ (instancetype)planWithRank:(FLEXingAdStrategyRank)rank
                        title:(NSString *)title
                       safety:(FLEXingAdExecutionSafety)safety
             prerequisiteText:(NSString *)prerequisiteText
           expectedEffectText:(NSString *)expectedEffectText
           residualEffectText:(NSString *)residualEffectText
                     riskText:(NSString *)riskText
                 fallbackRank:(FLEXingAdStrategyRank)fallbackRank {
    FLEXingAdStrategyPlan *p = [FLEXingAdStrategyPlan new];
    p.rank = rank;
    p.title = title ?: @"";
    p.safety = safety;
    p.prerequisiteText = prerequisiteText ?: @"";
    p.expectedEffectText = expectedEffectText ?: @"";
    p.residualEffectText = residualEffectText ?: @"";
    p.riskText = riskText ?: @"";
    p.fallbackRank = fallbackRank;
    return p;
}

@end

@implementation FLEXingAdAdmissionContext
@end

@implementation FLEXingStrategyPlanner

+ (FLEXingAdExecutionSafety)executionSafetyForContext:(FLEXingAdAdmissionContext *)context {
    if (!context) return FLEXingAdExecutionSafetyBlocked;

    // Q1/Q2/Q4 任一不满足 → 整体 Blocked（ABI/签名/数量越界风险，不可绕过）。
    if (!context.targetBelongsToCurrentAppImage ||
        !context.methodSignatureInWhitelist ||
        !context.countMatchesDataSourceLength) {
        return FLEXingAdExecutionSafetyBlocked;
    }

    // Q3/Q5/Q6/Q7 任一不满足 → Conditional（只允许单条、灰度、附风险提示）。
    BOOL allConditionalGatesPass = context.canLocateDataSourceAndSection &&
                                    context.hasRecoverablePath &&
                                    context.noConflictWithEnabledRule &&
                                    context.withinLaunchWindowScopeAllowed;
    if (!allConditionalGatesPass) {
        return FLEXingAdExecutionSafetyConditional;
    }

    // Q8 是最终门禁：全部准入条件满足，仍必须用户确认才算 Pass。
    return context.userConfirmed ? FLEXingAdExecutionSafetyPass : FLEXingAdExecutionSafetyConditional;
}

// ─── 启动广告优先级链（§5.2，S0 最高，失败逐级降级） ──────────────

+ (NSArray<FLEXingAdStrategyPlan *> *)launchStrategyChain {
    return @[
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankS0
                   title:@"S0 · 素材/配置层前置校验"
                  safety:FLEXingAdExecutionSafetyPass
        prerequisiteText:@"该 SDK 已集成且开屏加载入口规则已启用并命中（FLEXingHitReporter 有计数）"
      expectedEffectText:@"开屏 SDK 素材不加载，宿主容器不展示"
      residualEffectText:@"无规则 / 规则未命中 / SDK 未集成 → 直接进入 S1，不在本级重试"
                riskText:@"复用现有 BlockAdHosts + AdSDKPresets 开屏加载入口 Skip，不新增投入"
            fallbackRank:FLEXingAdStrategyRankS1],
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankS1
                   title:@"S1 · 宿主开屏展示入口 Skip"
                  safety:FLEXingAdExecutionSafetyConditional
        prerequisiteText:@"①控制对象与方法已定位到具体类与方法；②Q1/Q2 通过；③方法属于展示/启动/计时类而非初始化/网络/业务；④单条灰度启用；⑤执行后主页控制器在超时时间内出现"
      expectedEffectText:@"App 走完自己的结束流程，主页恢复，倒计时不再显示"
      residualEffectText:@"主页未出现 / 出现黑屏白屏 / 卡在开屏 / 命中为 0 / 连续启动异常 → 立即卸载该规则并降级 S2"
                riskText:@"S1 与 S2 不得同时对同一控制对象启用（互斥检查）；执行后必须做启动流程到达验证，不能只看命中次数"
            fallbackRank:FLEXingAdStrategyRankS2],
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankS2
                   title:@"S2 · 已验证的正常结束/跳过行为"
                  safety:FLEXingAdExecutionSafetyConditional
        prerequisiteText:@"①行为采样已确认该 selector 与「广告消失→主页出现」存在时序关系；②selector 参数 0 个、返回 void、签名在白名单内；③明确排除仅表示展示状态的属性（例如 isAdFinished 之类不要盲改）"
      expectedEffectText:@"调用原实现后，向已确认的控制对象发送已验证的结束/跳过 selector"
      residualEffectText:@"selector 不存在 / 调用后流程未结束 / 触发崩溃 → 降级 S3"
                riskText:@"对应【新增】FLEXingRuleActionInvokeAdFinish，批次 2 接通；骨架阶段仅展示该级别，不生成规则"
            fallbackRank:FLEXingAdStrategyRankS3],
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankS3
                   title:@"S3 · 广告控制器提前结束（高风险）"
                  safety:FLEXingAdExecutionSafetyConditional
        prerequisiteText:@"①能确认该 VC/容器是独立广告页而非主页根视图；②已有 S1/S2 失败记录；③用户显式确认风险；④有重启恢复预案"
      expectedEffectText:@"广告容器被移除，主页正常显示"
      residualEffectText:@"主页被一起移除 / 触摸被残留蒙层拦截 / 崩溃 → 卸载并降级 S4"
                riskText:@"对应现有 Skip 作用于展示方法，或 RemoveFromSuperview（recoverable=NO）；风险高，需用户二次确认"
            fallbackRank:FLEXingAdStrategyRankS4],
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankS4
                   title:@"S4 · 视图层兜底（明确不能根治）"
                  safety:FLEXingAdExecutionSafetyPass
        prerequisiteText:@"无准入限制，任何失败路径都可到达"
      expectedEffectText:@"广告视觉内容消失"
      residualEffectText:@"倒计时仍在、交互仍被拦截、启动流程仍等待——UI 必须明确写出「预期效果：广告视觉内容消失；可能遗留：倒计时与启动等待；更优方案：继续分析控制对象」"
                riskText:@"复用现有 Hidden / AlphaZero / PersistentHidden / AutoCleanAdSubviews / ReclaimConstraints / ReclaimFrame，零新增投入"
            fallbackRank:FLEXingAdStrategyRankNone],
    ];
}

// ─── 信息流广告优先级链（§6.3，F0 最高，失败逐级降级） ────────────

+ (NSArray<FLEXingAdStrategyPlan *> *)feedStrategyChain {
    return @[
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankF0
                   title:@"F0 · 拦截广告插入点（最高价值新增点）"
                  safety:FLEXingAdExecutionSafetyConditional
        prerequisiteText:@"①已定位到具体的插入方法（insert/addObject/append 等，当前 AdControlHeuristics 对这类 selector 没有建议入口，需批次 1 接通）；②Q1/Q2 通过；③插入方法用户参数 ≤2 且类型在白名单；④条件判断内建在新动作 IMP 里，不依赖 conditionKeyPath（现有限制：仅支持 0~1 个对象类型参数）；⑤排除 UIView 系统方法"
      expectedEffectText:@"广告 model 不进数组，列表 diff 后 section 不存在，零空白"
      residualEffectText:@"插入点不存在 / 参数超白名单 / 命中为 0 / 数量不一致 / 崩溃 → 卸载并降级 F1"
                riskText:@"对应【新增】FLEXingRuleActionSkipAdInsertion，批次 1 接通；骨架阶段仅展示该级别，不生成规则"
            fallbackRank:FLEXingAdStrategyRankF1],
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankF1
                   title:@"F1 · 过滤数据源数组广告条目（最接近根治，现有能力）"
                  safety:FLEXingAdExecutionSafetyConditional
        prerequisiteText:@"①getter 返回 id、用户参数 0~1 且类型在白名单；②数组条目支持 KVC 且 adFilterKeys 已按实际字段核校（默认键里的 adType 等枚举字段需按 App 实测收敛，避免误杀）；③过滤后列表数量与数据源长度一致；④有回滚入口"
      expectedEffectText:@"广告行直接消失，后续内容自动上移，无空白，命中 ≥1 次"
      residualEffectText:@"签名不符 / KVC 全部抛异常 / 数量不一致 / 误删正常条目 → 降级 F2"
                riskText:@"复用现有 FLEXingRuleActionFilterAdItems + adFilterKeys，零新增投入"
            fallbackRank:FLEXingAdStrategyRankF2],
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankF2
                   title:@"F2 · 广告标记 getter 置 NO"
                  safety:FLEXingAdExecutionSafetyConditional
        prerequisiteText:@"①广告与普通条目共用同一 cell/数据源；②标记 getter 为无参 BOOL；③已验证该 getter 只影响展示归类、不影响业务数据"
      expectedEffectText:@"列表不再把该条目渲染为广告样式，原内容仍正常展示"
      residualEffectText:@"getter 影响业务状态 / 内容被误改 / 命中为 0 → 降级 F3"
                riskText:@"复用现有 ReturnValue(action=0) + FLEXingSelectorIsAdMarkerGetter，可配合 conditionKeyPath/conditionValue 按条件生效"
            fallbackRank:FLEXingAdStrategyRankF3],
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankF3
                   title:@"F3 · Section 数量归零"
                  safety:FLEXingAdExecutionSafetyConditional
        prerequisiteText:@"①已确认该 section 完全由广告构成；②数量修改与数据源数组长度一致（Q4 硬门禁）；③已成对绑定行高规则（F4）；④严禁 hook sizeForItemAtIndex:（结构体返回值，类型编码白名单强制拒绝）"
      expectedEffectText:@"section 不生成 cell、不占高度，零空白"
      residualEffectText:@"section 含正常内容 / 数量不一致 / 越界崩溃 → 立即卸载并降级 F4"
                riskText:@"复用现有 ReturnValue 整型动作；必须与数量规则成对安装/成对卸载"
            fallbackRank:FLEXingAdStrategyRankF4],
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankF4
                   title:@"F4 · 数量 + 行高同步（接通既有预留动作）"
                  safety:FLEXingAdExecutionSafetyConditional
        prerequisiteText:@"①已有成对的数量规则 UUID（pairedRuleUUID）；②签名在白名单（返回 d、2 个用户参数）；③命中范围仅限广告 IndexPath，其它行必须返回原实现结果"
      expectedEffectText:@"行高归零且列表无残留间距、无滚动跳动、无越界"
      residualEffectText:@"无配对规则 → 拒绝安装；数量规则被卸载 → 自动卸载本规则；出现错位/跳动 → 成对卸载并降级 F5"
                riskText:@"对应【接通】FLEXingRuleActionReclaimRowHeight，当前返回 UnsupportedAction，批次 3 改写为读取配对状态"
            fallbackRank:FLEXingAdStrategyRankF5],
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankF5
                   title:@"F5 · Cell 级受控坍陷"
                  safety:FLEXingAdExecutionSafetyConditional
        prerequisiteText:@"①仅在 F0~F4 全部失败后开放；②detectionConfidence ≥ 80；③明确标注 recoverable；④灰度单条启用；⑤不修改 FLEXingIsProtectedSpaceView 的全局保护语义，只在本动作内部走受控分支"
      expectedEffectText:@"广告 cell 不再占高度，复用后仍保持收起"
      residualEffectText:@"误伤正常 cell / 复用状态错乱 / 布局异常 / 崩溃 → 立即卸载并降级 F6"
                riskText:@"对应【新增】FLEXingRuleActionCollapseAdCell，批次 3 接通；复用现有 PersistentHidden 类级钩子抗复用"
            fallbackRank:FLEXingAdStrategyRankF6],
        [FLEXingAdStrategyPlan
            planWithRank:FLEXingAdStrategyRankF6
                   title:@"F6 · 视图层兜底（明确会留白）"
                  safety:FLEXingAdExecutionSafetyPass
        prerequisiteText:@"无准入限制，任何失败路径都可到达；四类架构判定（UITableView/UICollectionView/Section Controller/UIScrollView）均失败时也直接落到本级"
      expectedEffectText:@"广告视觉内容消失"
      residualEffectText:@"原广告占位空白仍在——UI 必须明确写出「预期效果：广告视觉内容消失；可能遗留：原广告占位空白；更优方案：继续分析数据源」"
                riskText:@"复用现有 Hidden / AlphaZero / AutoCleanAdSubviews / PersistentHidden / ReclaimConstraints / ReclaimFrame / 全局扫描一键清扫，零新增投入"
            fallbackRank:FLEXingAdStrategyRankNone],
    ];
}

+ (NSArray<FLEXingAdStrategyPlan *> *)strategyChainForCandidate:(FLEXingAdCandidate *)candidate {
    if (!candidate) return @[];
    switch (candidate.scenario) {
        case FLEXingAdScenarioLaunchWindow:
            return [self launchStrategyChain];
        case FLEXingAdScenarioFeedScroll:
            return [self feedStrategyChain];
        default:
            // AfterAction / Unknown：场景判定还不明确时不猜测优先级链，
            // 交由调用方先走探索模式补齐证据（§4.4 D9）。
            return @[];
    }
}

@end
