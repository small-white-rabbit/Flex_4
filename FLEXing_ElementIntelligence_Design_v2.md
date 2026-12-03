# FLEXing-Flex4-Roothide 项目：元素智能分析设计文档（完善版 v2）

> 生成时间：2026-12-03 (Asia/Shanghai)
> 项目目录：`C:\Users\YH\Downloads\Flex_4`
> 基线文档：`FLEXing_ElementIntelligence_Design.md`（原始预想设计稿，尚未执行）
> 配套文档：`ISSUES_AND_FIXES.md`（问题排查与修复记录）
> 代码核对基线：`Patches/`、`Shared/`、`FLEXingManager/` 当前工作树
> 本文档用途：供切换到其它编码工具（Claude Code / Codex / Cursor / Kiro / 手动修改等）时续接实现前的**设计定稿**。

## 版本说明（重要）

原文档是**预想设计稿，尚未落地**。本完善版不改变其目标与模块划分，仅做三件事：

1. **纠错**：把设计稿中与当前代码不匹配的类名、方法名、枚举值、字段名全部替换为真实接口。
2. **补全**：为设计稿里"没写但实现时必然遇到"的条件分支补齐规则，不留模糊描述。
3. **定界**：明确哪些是新增文件/新增接口、哪些是现有文件改动，避免续接工具臆造接口。

凡本文件标注「**现有**」的接口，均已在当前代码库中逐行核实；标注「**本设计新增**」的枚举、属性、方法，是实现时需要新建的，不在现有代码中。

---

## 〇、完善点总览（相对基线的变更清单）

| 编号 | 基线问题 | 本版处理 | 影响章节 |
|---|---|---|---|
| C01 | 伪代码使用 `NoActionNeeded` / `Unsupported`，`FLEXingRuleAction` 中不存在这两个值 | 新增独立枚举 `FLEXingOcclusionRecommendation`，与 `FLEXingRuleAction` 解耦 | 2.1 |
| C02 | 属性 `recommendedAction` 类型写成 `FLEXingRuleAction`，值与类型不匹配 | 改为 `FLEXingOcclusionRecommendation`，并给出到 `FLEXingRuleAction` 的映射表 | 2.1、4.2 |
| C03 | 分析器只检测 `parent.constraints`，但引擎还会清零 `parent.superview.constraints` 中涉及该视图的宽高约束 | 共享检测范围与引擎清零范围对齐，补第二路径 | 2.2、2.5 |
| C04 | 称匿名约束"用 index 定位"，引擎无 index 定位能力；匿名约束恢复必然失败 | 取消 index 定位假设；匿名约束策略改为"标不可恢复 / 退化为 ReclaimFrame" | 2.1、2.5 |
| C05 | 未说明 `rule.reclaimTargets` 实际不被 `applyRule:` 读取 | 明确其仅为持久化诊断记录，回收清单由引擎运行时现场计算 | 2.5 |
| C06 | 建议在 `ReclaimConstraints` case 内返回 `ConstraintShared`，但该 case 在 `dispatch_async` 外已同步 return | 共享检测前移到 `dispatch_async` 之前同步执行，补完整分支 | 2.3 |
| C07 | 未定义共享拒绝时 `installStatus` 的取值 | 明确设为 `nil` 与新增字符串状态的处理 | 2.3 |
| C08 | 维度 5 依赖 `installStatus == installed` 且 `hitCount > 0`；两者均不持久化，且 `hitCount` 无任何递增点 | 维度 5 改为只依赖新增 history 日志；命中加成列为可选增强并给出前置条件 | 3.2、3.4 |
| C09 | history.json 称"与规则 JSON 同目录，ROOT_PATH_NS 同样规则" | 补全候选路径、mtime 选新、容器镜像、沙盒导入、通知隔离、schemaVersion | 3.4 |
| C10 | 保护名单用类名字符串数组，注释却要求 `isKindOfClass` 风格，自相矛盾 | 定义 Class 映射 + 私有类 fallback + 分层保护策略 | 3.3 |
| C11 | 可疑命名用大小写不敏感子串匹配，`Ad` 会命中 `LoadView`/`ShadowView`/`GradientView` | 改为前缀匹配 + 复合词白名单 + 禁用词表 | 3.3 |
| C12 | 关键词全部 1.0，却又称"强关键词跳过削弱"，语义矛盾 | 拆成强/中/弱三级，给出分级映射与组合规则 | 3.2、3.4 |
| C13 | 面积分 `1 - area/window` 再 ×1.3 截断，几乎所有小浮层都满分，无区分度 | 改为非线性映射 + 遮挡作为独立加分项 | 3.2 |
| C14 | "面积 <5pt" 单位混乱（面积应为 pt²） | 明确为 `min(width,height) < 5pt` 与 `area < 25pt²` 两个独立条件 | 3.2 |
| C15 | 遮挡判定未排除 hidden / alpha=0 的兄弟 | 补排除条件与同容器限定 | 3.2 |
| C16 | 称"复用深度优先收集逻辑"，但未提 FLEX 前缀过滤；又声称含 root 自身，与现有收集起点冲突 | 明确复用过滤规则、root 不参与推荐、nil 保护、排序与缩进的关系 | 3.5、4.1 |
| C17 | cell 展示只给示例，无分档阈值与 isProtected 展示规则 | 补主/副文本分工、分数分档、保护标记 | 4.1 |
| C18 | "循环调用两次 `_commitQuickRule:sourceView:host:`" 会产生两次写盘/重载/弹窗 | 给出方案 A/B 与推荐方案，明确新增私有辅助方法的职责 | 4.2 |
| C19 | 未提 L3 `deduplicationKey` 不含祖先链，同类容器回收规则会互相覆盖 | 明确去重行为与用户提示 | 4.2 |
| C20 | 删除方法"预计在 Store.m，未读取到实现" | 补真实方法名（单条/批量）与留痕插入点、失败分支 | 4.3 |
| C21 | 未说明 L3 草稿的 `preciseTargeting` / `ancestorSignature` / `className` 如何设置才能生效 | 补字段对齐规则与"可保存但永不生效"的死规则风险 | 4.2、5 |
| C22 | 未说明三个新模块的落地状态 | 明确全部待新建，并给出依赖关系与文件清单 | 5 |
| C23 | "后续可挪到 FLEXingAppConfig 做用户可编辑词库"过于轻描淡写 | 说明现有 AppConfig 是 C 函数式 API 且仅有 4 个 key，词库属后续增强 | 3.4 |
| C24 | 实施顺序与验证清单缺少关键场景 | 调整顺序，补 7 项验证场景 | 5 |
| C25 | 分析/评分失败时的降级路径缺失 | 补"不阻断用户操作，退回现有手工流程" | 6 |
| C26 | `dimensionScores` 未定义 key | 定义 5 个维度常量 key | 3.1 |
| C27 | 未处理多 bundle / 跨 App 导入场景 | 明确 history 的双进程读写与 bundle 维度 | 3.4 |
| C28 | `hasOwnVisibleContent` 漏判 `layer.contents`、渐变层，且把 `layer.mask` 误当可见内容 | 补判定项与自定义 drawRect 的保守策略 | 2.2 |
| C29 | UIStackView 自身有显式宽高约束时，隐藏子视图不会收缩 | 补该分支 | 2.4 |
| C30 | `inferPrimaryAction(view)` 未定义 | 给出决策依据表 | 2.2 |

---

## 一、背景与目标

现有 L1/L2/L3 三层规则体系（`FLEXingRuleModel` + `FLEXingViewEngine`）已能对"选中的单个视图"执行隐藏/透明/禁用交互/移除/约束回收等动作，但存在两个缺口：

1. **占位无法连带清除**：只处理选中视图本身，不判断父级容器链里哪一层是"纯粹为了包裹这个子视图才撑开尺寸"的容器。`ReclaimConstraints` / `ReclaimFrame` 两个 L3 动作已存在，但由用户手动选择作用层级，没有自动判断。
2. **候选元素无法智能推荐**：视图树很深，找"广告/弹窗/签到"元素靠肉眼在子元素列表里翻找，没有打分排序。

本设计新增两个模块，二者独立但互补：

| 模块 | 职责 | 新增文件 |
|---|---|---|
| `FLEXingOcclusionAnalyzer`（占位链分析器） | 选中元素后分析父链每一层的占位责任，给出"除隐藏/移除本身外，还需在第几层做约束/frame 回收"的建议链 | `Patches/FLEXingOcclusionAnalyzer.h/.m` |
| `FLEXingElementScorer`（元素评分器） | 对候选元素（当前视图子树）打分排序，推荐最可能是"广告/弹窗/无用元素"的目标并附命中理由 | `Patches/FLEXingElementScorer.h/.m` |
| `FLEXingElementPriors`（先验常量表） | 保护名单、可疑命名模式、关键词库 | `Patches/FLEXingElementPriors.h/.m` |

**落地状态声明**：以上三个类、以及 `flex_action_history.json`，在当前代码库中**均不存在**，全部为待新建。本章节表格中的"新增文件"是实施目标，不是现状描述。

两者都是**纯运行时分析**（约束、subviews、intrinsicContentSize 都是运行时状态），不改变现有 L1/L2/L3 规则执行逻辑，只在创建规则前多一步"分析/推荐"，最终仍落地为标准 `FLEXingRule`，兼容现有存储格式（`FLEXingRuleStore`）与安装流程（`FLEXingRuleInstaller`）。

**例外**：本设计有两处会改动现有执行/存储逻辑，需单独提交以便回滚：

- `FLEXingViewEngine.m` 的 `ReclaimConstraints` case 增加共享约束检测（2.3）。
- `FLEXingRuleStore.m` 的单条/批量删除方法增加留痕（4.3）。

---

## 二、模块一：FLEXingOcclusionAnalyzer（占位链分析器）

### 2.1 数据结构

**现有** `FLEXingRuleAction`（`Patches/FLEXingRuleModel.h:24-41`）枚举值只有：
`ReturnValue`、`Skip`、`SetArgument`、`CallOrigThenOverride`、`Hidden`、`AlphaZero`、`DisableInteraction`、`RemoveFromSuperview`、`FinishCountdown`、`ActivateControl`、`ReclaimConstraints`、`ReclaimFrame`、`ReclaimRowHeight`。

**它不存在 `NoActionNeeded` / `Unsupported`**。基线伪代码使用了这两个值，属于臆造。本设计新增独立枚举承载"建议动作"，与规则动作解耦。

```objc
// FLEXingOcclusionAnalyzer.h —— 本设计新增

/// 分析器给出的处置建议，独立于 FLEXingRuleAction（后者没有"无需处理"值）
typedef NS_ENUM(NSInteger, FLEXingOcclusionRecommendation) {
    FLEXingOcclusionRecommendationNone = 0,          // 无需处理
    FLEXingOcclusionRecommendationHidden,            // 建议隐藏本层
    FLEXingOcclusionRecommendationReclaimConstraints,// 建议回收本层宽高约束
    FLEXingOcclusionRecommendationReclaimFrame,      // 建议回收本层 frame
    FLEXingOcclusionRecommendationManualConfirm,     // 本层有可见内容，需用户确认后才隐藏
};

typedef NS_ENUM(NSInteger, FLEXingOcclusionRole) {
    FLEXingOcclusionRoleTarget = 0,
    FLEXingOcclusionRolePureWrapper,
    FLEXingOcclusionRoleStackArrangedChild,
    FLEXingOcclusionRoleVisibleContentCarrier,
    FLEXingOcclusionRoleSharedContainerStop,
    FLEXingOcclusionRoleConstraintShared,
    FLEXingOcclusionRoleUnknown,
};

@interface FLEXingOcclusionNode : NSObject
@property (nonatomic, weak, readonly) UIView *view;
@property (nonatomic, readonly) NSInteger depth;                  // 0 = 目标视图自身
@property (nonatomic, readonly) FLEXingOcclusionRole role;
@property (nonatomic, readonly) FLEXingOcclusionRecommendation recommendation;
@property (nonatomic, copy, readonly, nullable) NSArray<NSString *> *constraintIdentifiersToReclaim;
@property (nonatomic, copy, readonly) NSString *reasonText;
@end

@interface FLEXingOcclusionAnalyzer : NSObject
+ (instancetype)sharedAnalyzer;
- (NSArray<FLEXingOcclusionNode *> *)analyzeChainForView:(UIView *)view
                                                 maxDepth:(NSInteger)maxDepth;
@end
```

**字段约束（必须实现，否则会产生无效规则）**：

1. `constraintIdentifiersToReclaim` **只收录 `c.identifier.length > 0` 的约束**。匿名约束不进入该数组——引擎没有按 index 定位的能力，写入也无法用于恢复。若某层所有可回收约束均为匿名，按 2.5 的规则处理。
2. `recommendation` 到 `FLEXingRuleAction` 的映射只允许下表四种，禁止其它组合：

| recommendation | 生成规则的 layer | action | recoverable |
|---|---|---|---|
| `Hidden` | L2 | `FLEXingRuleActionHidden` | YES |
| `ReclaimConstraints` | L3 | `FLEXingRuleActionReclaimConstraints` | 仅当全部目标约束有 identifier 时 YES，否则 NO |
| `ReclaimFrame` | L3 | `FLEXingRuleActionReclaimFrame` | YES |
| `None` / `ManualConfirm` | — | 不生成规则 | — |

3. `view` 为 weak；调用方在消费 node 前必须判 nil，nil 时按 C25 降级处理。

### 2.2 核心算法

```
function analyzeChainForView(view, maxDepth):
    if view == nil: return []
    nodes = []
    nodes.append(makeNode(view, depth=0, role=Target,
                          recommendation=recommendationForPrimaryAction(view)))
    // C30：主动作决策依据见下方"inferPrimaryAction 决策表"

    current = view
    parent = view.superview
    depth = 1

    while parent != nil and depth <= maxDepth:
        (role, recommendation, constraintIds, reason) = classifyLayer(parent, child=current)
        nodes.append(makeNode(parent, depth, role, recommendation, constraintIds, reason))

        // C29：UIStackView 自身有显式宽高约束时，隐藏子视图不会自动收缩，
        //      必须继续向上分析，不能因 StackArrangedChild 直接停止。
        if role == StackArrangedChild:
            if hasExplicitSizeConstraint(parent):
                // 继续向上，但把本层标记改为需要回收
                nodes.last.recommendation = ReclaimConstraints
                nodes.last.reasonText = "UIStackView 排列子视图，但自身有显式宽高约束，需回收"
            else:
                nodes.last.reasonText = "UIStackView 排列子视图，隐藏后自动抽离，无需回收约束"
            // 两种情况都继续向上（父链仍可能有外层 wrapper）

        if role == SharedContainerStop or role == VisibleContentCarrier:
            break

        current = parent
        parent = parent.superview
        depth += 1

    return nodes


function classifyLayer(parent, child):
    // 规则 0：UIStackView 特判，优先判断
    if parent isKindOfClass UIStackView and parent.arrangedSubviews.contains(child):
        return (StackArrangedChild, None, [],
                "UIStackView 排列子视图，隐藏后自动抽离，无需回收约束")

    // 规则 1：多子视图
    liveSiblings = parent.subviews.filter(v => v != child)
    if liveSiblings.count > 0:
        return (SharedContainerStop, None, [],
                "容器内还有 %d 个其它子视图，不能整体处理" % liveSiblings.count)

    // 规则 2：本层自身承载可见内容
    if hasOwnVisibleContent(parent):
        // C01/C02：不再是 NoActionNeeded，而是 ManualConfirm，保留用户决定权
        return (VisibleContentCarrier, ManualConfirm, [],
                "该层自身有可见内容，隐藏可能影响其它展示，需用户确认")

    // 规则 3：纯包裹容器，检查尺寸来源
    // C03：检测范围必须与引擎清零范围一致，见 2.5
    candidateConstraints = []
    candidateConstraints += parent.constraints.filter(c =>
        c.firstItem == parent and c.secondItem == nil and
        c.firstAttribute in [Width, Height])
    if parent.superview != nil:
        candidateConstraints += parent.superview.constraints.filter(c =>
            (c.firstItem == parent or c.secondItem == parent) and
            c.firstAttribute in [Width, Height])

    sharedConstraints = []
    reclaimable = []
    for c in candidateConstraints:
        if constraintInvolvesOtherLiveView(c, excluding=[parent, child]):
            sharedConstraints.append(c)
        else:
            reclaimable.append(c)

    namedReclaimable = reclaimable.filter(c => c.identifier.length > 0)
    anonymousReclaimable = reclaimable.filter(c => c.identifier.length == 0)

    if sharedConstraints.count > 0 and reclaimable.count == 0:
        return (ConstraintShared, None, [],
                "宽高约束与其它视图共享，回收会误伤，已跳过")

    if namedReclaimable.count > 0:
        reason = "纯包裹容器，回收自身宽高约束即可让其收缩为 0"
        if anonymousReclaimable.count > 0:
            reason += "（%d 条匿名约束不可恢复，回收后需重启还原）" % anonymousReclaimable.count
        return (PureWrapper, ReclaimConstraints,
                namedReclaimable.map(c => c.identifier), reason)

    if anonymousReclaimable.count > 0:
        // C04：全部匿名时不用 ReclaimConstraints，避免生成不可恢复规则
        return (PureWrapper, ReclaimFrame, [],
                "宽高约束均为匿名，无法归档恢复；建议回收 frame")

    // 规则 4：无显式宽高约束，靠 intrinsicContentSize 被子视图撑开
    return (PureWrapper, ReclaimFrame, [],
            "无显式宽高约束，建议回收 frame（需确认父视图是 AutoLayout 还是手动 frame 布局）")


function hasExplicitSizeConstraint(view):
    return view.constraints.any(c =>
        c.firstItem == view and c.secondItem == nil and
        c.firstAttribute in [Width, Height])


function hasOwnVisibleContent(view):
    // C28：补齐判定项，移除对 layer.mask 的误判
    if view.backgroundColor != nil and view.backgroundColor != clearColor: return true
    if view.layer.borderWidth > 0: return true
    if view.layer.shadowOpacity > 0: return true
    // layer.mask 本身不可见，不能作为"承载内容"依据，已移除
    if view.layer.contents != nil: return true
    if view.layer.sublayers.any(l => l is CAGradientLayer or l is CAShapeLayer): return true
    if view isKindOfClass UILabel and (view.text.length > 0 or view.attributedText.length > 0): return true
    if view isKindOfClass UIImageView and view.image != nil: return true
    if view isKindOfClass UIButton and (view.currentTitle.length > 0 or view.currentImage != nil): return true
    // 自定义 UIView 子类 + drawRect: 无法静态判断。
    // 保守策略：非系统类且只有一个子视图时，按"有可见内容"处理，避免误判为纯包裹。
    if isSystemClass(view.class) == false and view.subviews.count == 1: return true
    return false


function constraintInvolvesOtherLiveView(constraint, excluding):
    items = [constraint.firstItem, constraint.secondItem].compact()
    for item in items:
        if item in excluding: continue
        if item is UIView:
            if item.window != nil: return true
            // C03：window == nil 但仍在视图树中的视图（正在转场/复用中）同样视为存活
            if item.superview != nil: return true
        if item is UILayoutGuide:
            // UILayoutGuide 虽非 UIView，但被其它视图持有时同样是共享约束
            if item.owningView != nil and item.owningView not in excluding: return true
    return false


function isSystemClass(cls):
    // 类名以 UI / _UI 开头视为系统类；其余视为自定义类
    name = NSStringFromClass(cls)
    return name hasPrefix "UI" or name hasPrefix "_UI"


function inferPrimaryAction(view):
    // C30：主动作决策表
    if view isKindOfClass UILabel or view isKindOfClass UIImageView:
        if view.subviews.count == 0: return Hidden
    if className matches suspicious pattern: return Hidden
    if text/subtree hits strong keyword: return Hidden
    return Hidden   // 首版一律 Hidden，保守；RemoveFromSuperview 不自动推断
```

### 2.3 与 `FLEXingViewApplyResultConstraintShared` 的关系

**现状（已核实）**：`FLEXingViewApplyResultConstraintShared` 只在 `Patches/FLEXingViewEngine.h:16` 定义，全项目没有任何 `.m` 返回或使用它。`ReclaimConstraints` case（`FLEXingViewEngine.m:119-160`）在 `dispatch_async` 外部同步 `return FLEXingViewApplyResultSuccess`，block 内直接 `c.constant = 0`。

**因此 C06 的实现必须这样做**：

```
function applyRule(rule, view) for action == ReclaimConstraints:
    if view == nil: return ViewNil

    // 同步检测，位置必须在 dispatch_async 之前
    candidates = collectConstraintsToReclaim(view)   // 与 2.5 引擎清零范围一致
    if candidates.any(c => constraintInvolvesOtherLiveView(c, excluding=[view])):
        rule.installStatus = nil                       // C07：不要标记 installed
        return FLEXingViewApplyResultConstraintShared  // 调用方据此给出 UI 提示

    dispatch_async(main):
        按现有逻辑归档 originalConstant 并清零
    rule.installStatus = @"installed"
    return FLEXingViewApplyResultSuccess
```

**约束**：
- 同步检测只读取 `view.constraints` / `view.superview.constraints`，不修改任何状态；调用链来自 `UIView -didMoveToSuperview`（`Tweak.xm:1507-1519`）与 `applyRulesToVisibleViewTree`（主线程），满足 UIKit 主线程要求。
- C07：拒绝时 `installStatus` 设为 `nil`（不得写 `@"installed"`），因为该规则本次未生效。不新增枚举值，也不新增字符串状态，避免影响现有 UI 对 `installStatus` 的展示逻辑。
- 检测只拒绝"共享约束"，不改变 `ReclaimFrame` case 的行为（后者无共享概念）。

### 2.4 UIStackView 特判的边界情况

- `UIStackView.arrangedSubviews` 与 `subviews` 不总相等；判断必须用 `arrangedSubviews.containsObject:`，不能只看 `subviews`。
- `hidden = YES` 会让 arranged subview 从排列中抽离；`alpha = 0` 与 `RemoveFromSuperview` 不具备该语义。因此 2.1 的映射表只把主动作限定为 `Hidden`，不使用 `AlphaZero` 作为"隐藏并回收"组合的第一条规则。
- `UIStackView > UIView(wrapper) > UILabel` 的链式传递：先处理 wrapper（规则 3/4），再往上一层触发规则 0。算法天然支持，无需特殊分支。
- C29：UIStackView 自身若有显式宽高约束，隐藏 arranged subview 后不会收缩，必须继续向上分析并把该层建议改为 `ReclaimConstraints`。

### 2.5 与现有引擎对齐（必须实现的边界）

**引擎实际清零范围**（`FLEXingViewEngine.m:119-160`，已核实）：

1. `view.constraints` 中 `firstItem == view && secondItem == nil` 且属性为 Width/Height；
2. `view.superview.constraints` 中 `firstItem == view || secondItem == view` 且属性为 Width/Height。

**引擎实际恢复范围**（`revertRule:forView:needsReboot:`，`FLEXingViewEngine.m:222-241`）：只遍历 `view.constraints`，**不遍历 `view.superview.constraints`**；且只匹配 `t.constraintIdentifier`，匿名约束存成 `@""` 后无法与 `nil` 相等。

由此产生三条硬约束，分析器必须遵守：

| 现象 | 分析器侧的应对 |
|---|---|
| 引擎会清零父视图上涉及目标视图的约束，但恢复时不还原 | 共享检测必须覆盖父视图约束（C03），否则会把"回收后无法完全还原"的规则推荐给用户 |
| 匿名约束清零后无法恢复 | `constraintIdentifiersToReclaim` 只收有 identifier 的约束；全部匿名时改推 `ReclaimFrame`（C04） |
| `rule.reclaimTargets` 被持久化，但 `applyRule:` 完全不读取它 | 分析器输出的 identifier 列表**仅用于 UI 展示与共享检测**，不写进 `reclaimTargets` 作为"回收清单"；引擎的回收集合由运行时现场计算（C05） |

**不要把 `recoverable = NO` 当作匿名约束的兜底**：当前 `revertRule:` 在全项目没有任何调用方，即便标记为不可恢复，也没有 UI 入口触发恢复。因此匿名约束的正确处理是"不生成 ReclaimConstraints 规则"，而不是"生成但标记不可恢复"。

---

## 三、模块二：FLEXingElementScorer（元素评分器）

### 3.1 数据结构

```objc
// FLEXingElementScorer.h —— 本设计新增

@interface FLEXingElementScore : NSObject
@property (nonatomic, weak, readonly) UIView *view;
@property (nonatomic, readonly) CGFloat totalScore;   // 0~100
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSNumber *> *dimensionScores;
@property (nonatomic, copy, readonly) NSArray<NSString *> *reasons;
@property (nonatomic, readonly) BOOL isProtected;
@end

@interface FLEXingElementScorer : NSObject
+ (instancetype)sharedScorer;
- (FLEXingElementScore *)scoreView:(UIView *)view;
- (NSArray<FLEXingElementScore *> *)rankCandidatesUnderView:(UIView *)root
                                                    maxDepth:(NSInteger)maxDepth
                                                    maxCount:(NSInteger)maxCount;
@end
```

**`dimensionScores` 的 key（C26，必须固定，供调参和 UI 展示对齐）**：

| key | 维度 |
|---|---|
| `@"text"` | 文本关键词 |
| `@"class"` | 类型先验 |
| `@"area"` | 面积 + 遮挡 |
| `@"interaction"` | 交互 |
| `@"history"` | 历史反馈 |

**weak 视图的 nil 保护**：`FLEXingElementScore.view` 与现有 `FLEXingChildViewItem.view`（`FLEXingRuleBridge.m:29-35`）同为 weak。`rankCandidatesUnderView:` 返回后到 cell 渲染之间视图可能释放；消费方必须判 nil，nil 项按 C25 显示"（已释放）"且不参与点击。

### 3.2 维度打分细则与权重

总分 = Σ(维度归一化分 × 权重) × 100，权重合计 1.0。

| # | 维度 | 权重 | 归一化计算方式（本版修正） | 数据来源 |
|---|---|---|---|---|
| 1 | 文本关键词（C12） | 0.30 | 强关键词命中 → 1.0；中关键词命中 → 0.7；弱关键词命中 → 0.4；多个命中取最高；未命中 → 0。命中强关键词时不再削弱其它维度，但也不把总分直接拉满 | 遍历 view 及至多 3 层子视图的 `UILabel.text`、`UIButton` 当前标题、`accessibilityLabel` |
| 2 | 类型先验 | 0.20 | 命中保护名单 → 强制 -1.0 且 `isProtected = YES`；可疑命名命中 → 1.0；`UILabel`/`UIImageView` 单体且无子视图 → 0.3；其它 → 0.5 | `NSStringFromClass(view.class)` + 继承链（见 3.3） |
| 3 | 面积 + 遮挡（C13/C14/C15） | 0.20 | 面积分 = `1 - sqrt(min(area/windowArea, 1))`；当 `min(width,height) < 5pt` 或 `area < 25pt²` 时按 0.5 处理；遮挡分 = 与同容器内更早绘制、且 `hidden == NO`、`alpha > 0.01` 的兄弟 frame 相交时取 1.0，否则 0；本维度分 = `min(1, 面积分 × 0.85 + 遮挡分 × 0.15)` | `view.frame` 经 `convertRect:toView:window` 转换；同容器 `subviews` 中 index 更小者 |
| 4 | 交互 | 0.15 | `isKindOfClass:UIControl` → +0.4；`gestureRecognizers.count > 0` → +0.3；宽高均在 18~48pt → +0.3；可叠加，上限 1.0 | `userInteractionEnabled`、`gestureRecognizers`、`frame.size` |
| 5 | 历史反馈（C08） | 0.15 | history 中存在 `deleted` 记录（bundle + dedupKey 匹配）→ -0.6；存在 enabled 的同类规则（dedupKey 匹配）→ 0.5；无历史 → 0.5 | 新增 history.json + `FLEXingRuleStore` 现有规则（见 3.4） |

**C08 的关键修正**：基线写的 `installStatus == @"installed"` 且 `hitCount > 0` **当前不可能成立**——`FLEXingRuleModel.m:200-201` 在反序列化时把两者重置为 `nil` / `0`，`toDictionary` 不写这两个字段，且全项目没有 `hitCount` 递增代码。因此维度 5 重建为上表所示。

**可选增强（首版不做，需单独设计）**：若要实现"命中加成"，必须同时满足三个前置条件：① `FLEXingRule` 新增持久化字段并保持 `schemaVersion = 1`（`fromDictionary` 对 `schemaVersion > 1` 直接返回 nil，不能升版本）；② `FLEXingViewEngine.applyRule:` 各 case 在真正生效后递增该字段；③ 历史日志写入递增记录。三者缺一不可，不能只改评分器。

**保护名单钳制**：若 `isProtected == YES`，`totalScore = min(totalScore, 15)`。钳制而非剔除，保留用户决定权。

**强关键词命中时的组合规则**：强关键词只影响维度 1 取 1.0，不跳过维度 2/3/4/5 的计算。这样"UITabBar 内的『跳过』按钮"仍会被保护名单钳制到 15 分，符合"分数不是安全保证"的定位。

### 3.3 类型先验名单（新文件 `FLEXingElementPriors.h/.m`）

**C10：保护名单的实现方式**。基线给出类名字符串数组，注释却要求 `isKindOfClass` 风格，二者矛盾。本版定义明确规则：

```
// 保护名单分两层，避免用 UIScrollView 过度保护自定义滚动容器
protectedExactClasses = [
    "UIWindow", "UINavigationBar", "UITabBar", "UIToolbar",
    "UIStatusBar", "_UIAlertControllerView",
]        // 用 isKindOfClass: 判断，含子类

protectedSubclasses = [
    "UITableView", "UICollectionView",
]        // 仅精确类名匹配，不含自定义子类

function matchesProtected(view):
    for name in protectedExactClasses:
        cls = NSClassFromString(name)
        if cls != nil and view isKindOfClass cls: return true
        // C10：私有类在部分 iOS 版本上 NSClassFromString 返回 nil，回退字符串比较
        if cls == nil and className hasPrefix name: return true
    for name in protectedSubclasses:
        if className == name: return true
    return false
```

**C11：可疑命名模式**。基线用大小写不敏感子串匹配，`Ad` 会命中 `LoadView`、`ShadowView`、`GradientView`，误判严重。改为：

```
suspiciousPrefixes = ["Ad", "Banner", "Splash", "Popup", "Interstitial",
                      "Reward", "FloatBall", "FloatWindow", "Guide", "Tip"]
suspiciousCompositeWords = ["AdBanner", "AdView", "SplashView", "PopupView",
                            "RewardAd", "InterstitialAd"]
falsePositiveTokens = ["Load", "Shadow", "Gradient", "Navigation", "Header", "Thread"]

function matchesSuspicious(className):
    for token in falsePositiveTokens:
        if className contains token (case insensitive): return false
    for word in suspiciousCompositeWords:
        if className contains word (case insensitive): return true
    for prefix in suspiciousPrefixes:
        if className hasPrefix prefix (case insensitive): return true
    return false
```

### 3.4 关键词库与历史反馈存储

**关键词库（C12 分级）**：

```
strongKeywords  = ["跳过广告", "关闭广告", "跳过", "广告"]
mediumKeywords  = ["会员", "VIP", "签到", "弹窗", "开通", "限时", "福利"]
weakKeywords    = ["关闭", "活动", "优惠", "立即", "马上"]
```

说明：`关闭` / `立即` / `活动` 是大量正常 UI 的通用文案，设为弱关键词，单独命中只给 0.4；必须与"小面积浮层"或"可疑类名"组合才会进入推荐前列。基线把它们与"跳过广告"同为 1.0，会大量误判。

**C23：FLEXingAppConfig 现状**。它是按 App 的开关/策略配置，暴露的是 C 函数（`FLEXingIsPatchesEnabled`、`FLEXingGetHookEngine` 等，`Shared/FLEXingAppConfig.h:38-69`），持久化在 plist 的 `Applications[bundleID]` 下，仅有 `PatchesEnabled`、`ExplorerEnabled`、`HookEngine`、`ExplorerLoadTrigger` 四个 key。**没有词库字段或读写函数**。把关键词库做成用户可编辑需要新增 plist key + 读写函数 + 设置页 UI，属后续增强，不在首版范围。

**C09：history.json 的完整设计**。基线称"与规则 JSON 同目录，`ROOT_PATH_NS` 同样规则"，低估了实现复杂度。真实 `FLEXingRuleStore.m:87-137` 有多候选路径机制：

- `FLEXING_ROOT_PATH_NS`（`Shared/FLEXingConfig.h:16-20`）在注入侧展开为 `ROOT_PATH_NS`，在独立 App 展开为 `FLEXingResolveRootPath`。
- `FLEXingRulePathCandidates`（`FLEXingRuleStore.m:92-129`）在独立 App 下枚举 `FLEXingRootPrefixCandidates()` 的每个 jbroot 前缀，再加 `resolvedPath` 和真实路径；注入侧只加 `resolvedPath` 与切出的真实路径。
- 读取按 mtime 取最新一份（`_loadNewestRulesFromCandidates`）；写入取第一个可写候选，并做 `.tmp` 原子写 + `chmod 0666/0777`。
- 注入进程另写一份容器镜像 `processLocalRulesPath`（`FLEXingRuleStore.m:357-365`），独立 App 通过 `importRulesFromApplicationContainersDetailed` 导入。

因此 history 日志必须：

1. 文件名 `com.roothide.flexpatch.action-history.json`，与现有规则文件命名风格一致。
2. 复用 `FLEXingRulePathCandidates` 的候选生成逻辑，参数换成 history 路径；不可只调 `ROOT_PATH_NS`。
3. 读取按 mtime 取最新候选，与规则文件保持同步。
4. 写入复用原子写与权限放宽逻辑，但**不得发 `FLEXingRulesChangedNotification`**——`_writeData` 每次写盘都会发该通知，直接复用会触发规则热重载（C09）。需为 history 提供不广播通知的写入路径。
5. 注入进程同时写容器镜像，独立 App 删除规则时写共享候选；两侧按 bundleIdentifier 隔离记录。
6. 文件带 `schemaVersion` 字段（首版 1），后续增字段时不升版本，未知字段忽略。
7. 在 `diagnosticReport` / `diagnosticDump` 中增加 history 路径与条数的输出，否则实机无法定位落点。

**记录结构（本设计新增）**：

```
{
    "schemaVersion": 1,
    "bundleIdentifier": "com.example.app",
    "deduplicationKey": "<bundle>|L2:XXAdBannerView#ParentView",  // 用 FLEXingRule.deduplicationKey 的真实格式
    "className": "XXAdBannerView",
    "layer": 2,                    // FLEXingRuleLayer 原始值
    "ruleAction": 5,               // 原规则的 FLEXingRuleAction 原始值
    "event": "deleted",            // 首版只有 deleted
    "timestamp": 1765000000
}
```

**Store 新增方法（本设计新增）**：

```
- (void)recordDeletionForRule:(FLEXingRule *)rule;   // 删除前调用，append 一条历史
- (BOOL)wasEverDeletedForDeduplicationKey:(NSString *)key bundleID:(NSString *)bundleID;
```

查询时整体加载 history 数组，按 `bundleIdentifier + deduplicationKey` 建内存索引。`deduplicationKey` 必须使用真实格式（L1 `<bundle>|L1:<类>.<selector>`、L2 精确 `<bundle>|L2:<类>#<祖先链>`、L2 类级 `<bundle>|L2:<类>`、L3 `<bundle>|L3:<类>`），否则匹配不到。

### 3.5 收集逻辑对齐（C16）

基线称 `rankCandidatesUnderView:maxDepth:maxCount:` "复用 `_collectChildViewsOfView:depth:into:` 的深度优先收集逻辑"。真实实现（`FLEXingRuleBridge.m:316-330`）必须完整复用以下行为：

| 现有行为 | 评分器必须遵守 |
|---|---|
| 调用起点 `depth = 1`，终止 `depth > 6 || items.count >= 300` | `maxDepth` 默认 6、`maxCount` 默认 300；`maxCount` 是"最多 300 个 item"，不是"遍历 300 个节点" |
| 前序 DFS，按 `view.subviews` 原生顺序 | 收集顺序保持一致，排序只发生在评分之后 |
| 跳过类名前缀 `FLEX` / `FLEXing` / `FlexPatch` 的视图 | **必须复用**，否则 FLEX 面板自身 UI 会被推荐出来 |
| 包含 hidden / alpha=0 / 不可交互的子视图 | 不预先过滤，交给评分器判断 |
| 收集从 `view.subviews` 开始，**不含 root** | `rankCandidatesUnderView:` 的 root 不参与推荐（基线的"含 root 自身"与此冲突，以本版为准） |

**排序与缩进的关系**：排序后 cell 的 `indentationLevel` 仍取 `item.depth - 1`，因此缩进只反映真实层级、不反映列表顺序。基线称"保留缩进避免失去层级方位感"——排序本身已打乱 DFS 顺序，单靠缩进不足以恢复方位感。首版接受该取舍，但副文本保留"第 N 层"字样（见 4.1）。

---

## 四、集成点：接入现有入口

两个模块不改变 `FLEXingRule` / `FLEXingRuleStore` / `FLEXingRuleInstaller` 的核心流程，只在创建规则前的 UI 交互层接入。

### 4.1 `_presentChildPickerFromView:host:`（子元素选择列表）

**现有接口（已核实，`FLEXingRuleBridge.m`）**：

- 私有方法 `- (void)_presentChildPickerFromView:(UIView *)view host:(UIViewController *)host;`（声明 `:18`，实现 `:286`）
- `FLEXingChildViewPickerController` 定义在**同一文件的 `:37-108`**，不是独立文件
- `cell.indentationLevel = item.depth - 1`（`:80`）；副文本格式 `@"第 %ld 层 · %.0f×%.0f · %@"`（`:88-91`），flags 为 `hidden` / `alpha=0` / `不可交互` / `可见`
- 主文本为 `NSStringFromClass(view.class)`，nil 时显示"（已释放）"（`:81`）

**改动**：

1. 收集完 `items` 后，用 `rankCandidatesUnderView:view maxDepth:6 maxCount:300` 的返回值替代原始深度优先序。评分器返回的每个 score 绑定对应的 `FLEXingChildViewItem`（weak view + depth），保持 nil 保护。
2. cell 展示规则（C17）：

| 位置 | 规则 |
|---|---|
| 主文本 | 保留类名；追加分数徽章前缀，格式 `🔴 86 · <类名>` |
| 副文本 | 现有格式前追加理由，格式 `<理由> · 第 %ld 层 · %.0f×%.0f · <flags>` |
| 分数分档 | `>= 70` 红色 🔴；`40~69` 橙色 🟠；`< 40` 灰色 ⚪ |
| isProtected | 徽章固定灰色，`totalScore` 已被钳制到 ≤15；副文本首段追加"系统保护" |

3. `indentationLevel` 仍取 `item.depth - 1`，不随排序变化。
4. 点击行为不变：dismiss 后在 `dispatch_async(主队列)` 回调 `_presentQuickAddSheetForView:host:`（`:299-306`），避免 presentation 冲突。

### 4.2 `_presentQuickAddSheetForView:host:`（快捷添加动作表）

**现有接口（已核实）**：

- 私有方法 `- (void)_presentQuickAddSheetForView:(UIView *)view host:(UIViewController *)host;`（声明 `:17`，实现 `:204`）
- 现有动作标题（`:229-232`）：`隐藏这个元素（仅此处）`、`隐藏所有同类元素`、`设为透明（仅此处）`、`禁用交互（仅此处）`
- 另有 `选择内部的子元素…`（`:236-244`）与 `完整编辑…`（`:246-260`）
- 私有 `- (void)_commitQuickRule:(FLEXingRule *)rule sourceView:(UIView *)view host:(UIViewController *)host;`（`:333`），内部 `saveLocalRule:error:` → `reloadRules` → `applyDeferredRulesToView:` → 提示（`:362-373`）
- 公开 `- (FLEXingRule *)draftL2RuleFromView:(UIView *)view bundleID:(NSString *)bundleID;`（`:439`，基线省略了 `bundleID:` 参数）

**改动**：

1. 在上述四个动作之后、`选择内部的子元素…` 之前，调用 `analyzeChainForView:view maxDepth:5`。若链中存在 `depth > 0` 且 `recommendation != None` 且 `!= ManualConfirm` 的节点，追加动作项 `"隐藏并回收第 N 层容器占位"`。
   - `ManualConfirm` 节点**不自动追加动作**，仅在提示文案中告知用户该层有可见内容。
2. 选择该动作时提交两条规则：

   - 第一条：对 `view` 本身的 L2 `Hidden` 规则，沿用 `draftL2RuleFromView:bundleID:`。
   - 第二条：对第 N 层容器的 L3 规则。**字段必须按 C21 对齐**：
     - `className` = 该容器层的类名（不能用原 view 的类名）
     - `ancestorSignature` = 从该容器层重新计算的祖先链（最多 4 层，`>` 连接，由近及远），与 `draftL2RuleFromView:bundleID:` 的算法一致
     - `windowClass` = 该容器层所在 window 的类名
     - `preciseTargeting` = YES（与第一条一致）
     - `layer` = L3，`action` = `ReclaimConstraints` 或 `ReclaimFrame`
     - `reclaimTargets` 不写（见 2.5）
     - `recoverable` 按 2.1 映射表设置

   **为什么必须重算**：`FLEXingViewEngine.m:297-354` 的匹配逻辑要求 `className` 完全相等，且 `preciseTargeting=YES` 时从 `view.superview` 起严格逐层匹配 `ancestorSignature`。沿用原 view 的字段会导致规则永不生效，且无失败提示。

3. C18 提交方式：

   - **方案 A（最小改动）**：循环调用两次 `_commitQuickRule:sourceView:host:`。代价是两次写盘 + 两次 `reloadRules` + 两次提示弹窗，第二次弹窗会覆盖第一次。
   - **方案 B（推荐，本设计新增私有方法）**：新增 `- (void)_commitQuickRulePair:(NSArray<FLEXingRule *> *)rules sourceView:(UIView *)view host:(UIViewController *)host;`，职责为：对两条规则各自做去重 UUID 复用（复用 `_commitQuickRule:` 中 `:354-360` 的逻辑）→ 两次 `saveLocalRule:error:` → 一次 `reloadRules` → 一次 `applyDeferredRulesToView:` → 一次提示。写盘通知由 Store 内部发出两次，但 UI 只重载一次。
   - 无论哪种方案，**不使用 `saveLocalRules:error:`**：该方法语义是整体替换（`_localRules = [rules mutableCopy]`），用于订阅合并，直接调用会清空现有规则。

4. C19 去重提示：L3 的 `deduplicationKey` 格式为 `<bundle>|L3:<className>`，**不含祖先链**。同一 bundle 下同类名容器只能保留一条 L3 回收规则，重复添加会覆盖旧规则。提交前按 `FLEXingIndexOfMatchingRule`（`FLEXingRuleModel.h:74`）检查，命中时在提示文案中明确"已更新该容器的回收规则"。

### 4.3 `FLEXingRuleStore` 删除流程

**现有接口（已核实，基线称"未读取到实现"，本版补齐）**：

- `- (BOOL)deleteLocalRuleWithUUID:(NSString *)uuid error:(NSError **)error;`（`:1058-1081`）
- `- (BOOL)deleteLocalRulesWithUUIDs:(NSArray<NSString *> *)uuids error:(NSError **)error;`（`:1085-1110`）
- 两者流程：加锁 → 内存过滤 → 注入进程写容器镜像（错误被忽略）→ 写共享候选 → `_writeData` 原子写 + `chmod` + 发 Darwin 通知
- 单条删除在共享写失败时：独立 App 返回 NO 并回填 error；注入进程仍返回 YES（容器镜像已写）
- 批量删除在 `uuids.count == 0` 时直接 return YES，不写盘

**改动（C20）**：

1. 在执行内存过滤**之前**，对待删除的规则逐条调用 `recordDeletionForRule:`。必须在过滤前调用，否则拿不到规则对象。
2. 单条和批量两个方法都要插入，不能只改单条。
3. `recordDeletionForRule:` 内部写 history 失败时**不阻断删除**：history 只是评分器的降权依据，删除是用户明确操作，优先保证删除成功。
4. 批量删除的 `uuids.count == 0` 分支不写 history。
5. history 写入不得复用会广播 `FLEXingRulesChangedNotification` 的路径（见 3.4 第 4 点）。

---

## 五、实施步骤建议

| 步骤 | 内容 | 依赖 | 提交建议 |
|---|---|---|---|
| 1 | 新建 `FLEXingElementPriors.h/.m`（保护名单、可疑命名、分级关键词库） | 无 | 一次 commit |
| 2 | 新建 `FLEXingOcclusionAnalyzer.h/.m`，先实现基础版本（无 UIStackView 特判），再补 2.4 / 2.5 | `FLEXingRuleModel.h` | 一次 commit |
| 3 | `FLEXingViewEngine.m` 的 `ReclaimConstraints` case 增加同步共享检测（2.3） | 无 | **单独 commit**，这是现有行为变更 |
| 4 | 新建 `FLEXingElementScorer.h/.m`，先实现维度 1/2/4，再实现维度 3，最后接维度 5 | 步骤 1 | 一次 commit |
| 5 | `FLEXingRuleStore` 增加 history 读写 + 两个删除方法插入留痕（4.3） | 无 | **单独 commit**，涉及存储层 |
| 6 | 接入 `FLEXingRuleBridge.m` 两个入口（4.1 / 4.2） | 步骤 2、4、5 | **单独 commit**，改动面最大，便于回滚 |
| 7 | 真机验证（见下） | 全部 | — |

**真机验证清单（C24，补 7 项）**：

1. 已知的"顶层小浮层广告"视图，评分是否排到前列、理由是否合理。
2. `UIStackView` 内的子视图，是否正确识别为"无需回收约束"；若 Stack 自身有显式宽高约束，是否改为建议回收。
3. 约束被其它兄弟视图共享的容器，是否被识别为 `ConstraintShared` 并跳过；同时确认 `installStatus` 未被误标为 `installed`。
4. 保护名单内的控件（如 `UITabBar`），即使子视图命中强关键词，是否被钳制到 ≤15 分。
5. 删除一条规则后，同类名视图评分的历史惩罚是否生效；重启 App 后是否仍生效（验证持久化）。
6. "隐藏并回收第 N 层"提交后，第二条 L3 规则是否真正生效（检查 `className` / `ancestorSignature` 是否按容器层重算）；是否有"已更新该容器回收规则"提示。
7. 注入进程与独立 App 两侧是否读写同一份 history 文件；`diagnosticReport` 是否能看到 history 路径与条数。

**额外验证（引擎侧）**：

- 匿名约束的分析结果是否退化为 `ReclaimFrame`，没有生成 `ReclaimConstraints` 规则。
- 新增的共享检测是否影响现有已保存的 L3 规则（原本成功清零的规则是否开始返回 `ConstraintShared`）。

---

## 六、风险与边界条件

- **性能**：`rankCandidatesUnderView:` 对大视图树（深度 6、300 上限）做遮挡检测，最坏情况是单个扁平容器有 300 个兄弟、约 9 万次 `CGRectIntersectsRect`。因坐标转换必须在主线程，仍有卡顿风险。首版建议限制每个视图最多比较前 20 个兄弟，或仅在 `maxCount <= 100` 时启用遮挡维度。
- **坐标转换时机**：`convertRect:toView:` 必须在主线程、视图已 layout 完成后调用。`view.window == nil` 时本维度按 0.5 处理，不参与遮挡判定。
- **UIStackView 之外的第三方布局容器**：不会被规则 0 命中，退化为规则 3/4，可能误判为"需要回收约束/frame"。首版不特殊处理，后续按运行时观察到的具体类名逐个加白名单。
- **history 日志增长**：不去重、不设上限。体量远小于规则数据，暂不设计清理策略；后续可按时间窗口裁剪，但需注意裁剪会影响历史惩罚评分。
- **C25 降级路径**：分析器或评分器在任何环节失败（视图已释放、window 为 nil、约束数组在读取期间变化、history 文件损坏）时，**返回空结果或中性分，不抛异常、不阻断现有流程**，用户仍可使用原有手工方式创建规则。history 文件解析失败时按"无历史"处理。
- **分数不是安全保证**：保护名单只是降权，不是强制禁止。所有最终动作仍要经过"快捷添加"/"完整编辑"的显式确认，保留现有交互安全闭环。
- **现有恢复链路不完整**：`revertRule:` 全项目无调用方，且父视图约束、匿名约束无法恢复。因此本设计对 L3 规则采取保守策略（共享拒绝、匿名退化），不依赖恢复能力。

---

## 七、待决策项（实现前需确认）

以下选择会影响实现形态，建议在编码前确定：

1. **4.2 的提交方式**：方案 A（两次提交，改动小但弹窗重复）还是方案 B（新增私有配对提交方法，体验好但多一个方法）。
2. **可疑命名匹配严格度**：`falsePositiveTokens` 是否会误杀真正的广告 SDK 类名（如某些 SDK 含 `Gradient` 字样）。如有实例，需调整为白名单优先。
3. **遮挡检测的性能上限**：每个视图比较兄弟数的上限（建议 20），以及是否按 `maxCount` 动态关闭遮挡维度。
4. **history 的容器镜像范围**：是否需要把 history 一起纳入 App 容器镜像与 `importRulesFromApplicationContainersDetailed` 导入流程；若纳入，需明确导入冲突时按 `timestamp` 取新还是按来源优先级。
5. **L3 同类容器去重**：是否接受"同类名容器只能有一条回收规则"的限制，或需要把 `ancestorSignature` 纳入 L3 的 `deduplicationKey`（后者会改动现有去重格式，影响已有规则）。

---

*本完善版基于原始预想设计稿与当前代码库逐条核对生成。所有标注「现有」的接口均可在上述行号处直接查看；所有标注「本设计新增」的枚举、属性、方法均尚未实现。*
