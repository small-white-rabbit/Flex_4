# FLEXing-Flex4-Roothide 项目：元素智能分析设计文档

> 生成时间：2026-12-03 (Asia/Shanghai)
> 项目目录：C:\Users\YH\Downloads\Flex_4
> 关联项目：[FlexPatch](kg://entity:821470ed8aad)
> 配套文档：`ISSUES_AND_FIXES.md`（问题排查与修复记录）
> 本文档供切换到其它编码工具（Claude Code / Codex / Cursor / Kiro / 手动修改等）时续接使用。

---

## 一、背景与目标

现有的 L1/L2/L3 三层规则体系（`FLEXingRuleModel` + `FLEXingViewEngine`）已经可以对
"选中的单个视图"做隐藏/透明/禁用交互/移除/约束回收等动作，但存在两个明确缺口：

1. **占位无法连带清除**：只处理选中视图本身，不判断它的父级容器链里哪一层是
   "纯粹为了包裹这个子视图才撑开尺寸"的容器。类比网页 `div > div.wrapper > a`，
   仅移除 `a` 不代表 `div.wrapper` 不再占位——现有的 `ReclaimConstraints` /
   `ReclaimFrame` 两个 L3 动作已经存在，但由用户手动选择作用层级，没有自动判断。
2. **候选元素无法智能推荐**：FLEX 面板里视图树很深，想找到"广告/弹窗/签到"这类
   元素基本靠用户肉眼在 `FLEXingChildViewPickerController` 的列表里翻找，没有任何
   打分排序。

本文档设计两个独立但互补的新模块，解决上述两个问题：

| 模块 | 职责 | 新增文件 |
|---|---|---|
| **FLEXingOcclusionAnalyzer**（占位链分析器） | 选中元素后，分析父链每一层的占位责任，给出"除了隐藏/移除本身，还需要在第几层做约束/frame回收"的建议链 | `Patches/FLEXingOcclusionAnalyzer.{h,m}` |
| **FLEXingElementScorer**（元素评分器） | 对候选元素（当前视图及其子树）打分排序，推荐最可能是"广告/弹窗/无用元素"的目标，附带命中理由 | `Patches/FLEXingElementScorer.{h,m}` |

两者都是**纯运行时分析**（约束、subviews、intrinsicContentSize 都是运行时状态），
不改变现有 L1/L2/L3 规则执行逻辑，只是在创建规则前多一步"分析/推荐"，最终仍然落地为
标准的 `FLEXingRule`，完全兼容现有存储格式（`FLEXingRuleStore`）与安装流程
（`FLEXingRuleInstaller`）。

---

## 二、模块一：FLEXingOcclusionAnalyzer（占位链分析器）

### 2.1 数据结构

```objc
// FLEXingOcclusionAnalyzer.h

typedef NS_ENUM(NSInteger, FLEXingOcclusionRole) {
    FLEXingOcclusionRoleTarget = 0,          // 用户选中的目标视图本身
    FLEXingOcclusionRolePureWrapper,         // 纯占位容器：唯一子视图 + 无自身可见内容
    FLEXingOcclusionRoleStackArrangedChild,  // UIStackView 的排列子视图，设 hidden 会自动抽离占位
    FLEXingOcclusionRoleVisibleContentCarrier, // 本层自身承载可见内容，不能被连带隐藏/移除
    FLEXingOcclusionRoleSharedContainerStop, // 多子视图容器，其它子视图仍需保留，分析到此为止
    FLEXingOcclusionRoleConstraintShared,    // 约束被其它存活兄弟视图共享，拒绝回收
    FLEXingOcclusionRoleUnknown,
};

@interface FLEXingOcclusionNode : NSObject
@property (nonatomic, weak, readonly) UIView *view;
@property (nonatomic, readonly) NSInteger depth;            // 0 = 目标视图自身
@property (nonatomic, readonly) FLEXingOcclusionRole role;
@property (nonatomic, readonly) FLEXingRuleAction recommendedAction; // 对这一层推荐的动作，Unsupported 表示无需处理
@property (nonatomic, copy, readonly, nullable) NSArray<NSString *> *constraintIdentifiersToReclaim; // 本层需回收的约束 identifier（可能为空字符串，表示无 identifier 的匿名约束用 index 定位）
@property (nonatomic, copy, readonly) NSString *reasonText;  // 人类可读说明，用于 UI 展示
@end

@interface FLEXingOcclusionAnalyzer : NSObject
+ (instancetype)sharedAnalyzer;

/// 从 view 本身开始向上遍历父链，直到遇到 SharedContainerStop 或到达 maxDepth / window。
/// 返回数组按 depth 升序排列，index 0 一定是 target 本身。
- (NSArray<FLEXingOcclusionNode *> *)analyzeChainForView:(UIView *)view
                                                 maxDepth:(NSInteger)maxDepth;
@end
```

### 2.2 核心算法伪代码

```
function analyzeChainForView(view, maxDepth):
    nodes = []
    nodes.append(makeNode(view, depth=0, role=Target,
                           action=inferPrimaryAction(view)))  // 通常是 Hidden

    current = view
    parent = view.superview
    depth = 1

    while parent != nil and depth <= maxDepth:
        role, action, constraintIds, reason = classifyLayer(parent, child=current)
        nodes.append(makeNode(parent, depth, role, action, constraintIds, reason))

        if role == SharedContainerStop or role == VisibleContentCarrier:
            break   // 停止向上探索

        current = parent
        parent = parent.superview
        depth += 1

    return nodes


function classifyLayer(parent, child):
    // 规则 0：UIStackView 特判，优先判断
    if parent isKindOfClass UIStackView and parent.arrangedSubviews.contains(child):
        return (StackArrangedChild, action=NoActionNeeded,
                reason="UIStackView 排列子视图，隐藏后自动从布局抽离，无需回收约束")

    // 规则 1：多子视图 && 其它子视图并非全部也是"待隐藏目标"
    liveSiblings = parent.subviews.filter(v => v != child)
    if liveSiblings.count > 0:
        return (SharedContainerStop, action=NoActionNeeded,
                reason="容器内还有 %d 个其它子视图，不能整体处理" % liveSiblings.count)

    // 规则 2：本层自身是否承载可见内容（不是纯包裹容器）
    if hasOwnVisibleContent(parent):
        return (VisibleContentCarrier, action=NoActionNeeded,
                reason="该层自身有背景色/图片/文字/描边等内容，可能不应隐藏")

    // 规则 3：纯包裹容器，检查尺寸来源
    ownSizeConstraints = parent.constraints.filter(c =>
        c.firstItem == parent and c.secondItem == nil and
        c.firstAttribute in [Width, Height])

    sharedConstraints = []
    reclaimable = []
    for c in ownSizeConstraints:
        if constraintInvolvesOtherLiveView(c, excluding=[parent, child]):
            sharedConstraints.append(c)
        else:
            reclaimable.append(c)

    if sharedConstraints.count > 0 and reclaimable.count == 0:
        return (ConstraintShared, action=Unsupported,
                reason="宽高约束与其它视图共享，回收会误伤，已跳过")

    if reclaimable.count > 0:
        return (PureWrapper, action=ReclaimConstraints,
                constraintIds=reclaimable.map(identifierOrIndex),
                reason="纯包裹容器，回收自身宽高约束即可让其收缩为 0")

    // 规则 4：没有显式宽高约束，靠 intrinsicContentSize 被子视图撑开
    return (PureWrapper, action=ReclaimFrame,
            reason="无显式宽高约束，建议直接回收 frame（需确认父视图是 AutoLayout 还是手动 frame 布局）")


function hasOwnVisibleContent(view):
    if view.backgroundColor != nil and view.backgroundColor != clearColor: return true
    if view.layer.borderWidth > 0: return true
    if view.layer.shadowOpacity > 0: return true
    if view.layer.mask != nil: return true
    if view isKindOfClass UILabel and view.text.length > 0: return true
    if view isKindOfClass UIImageView and view.image != nil: return true
    if view isKindOfClass UIButton and (view.currentTitle.length > 0 or view.currentImage != nil): return true
    // 自定义 drawRect: 无法静态判断，退化为"有子视图则不算纯内容层"交给规则1处理
    return false


function constraintInvolvesOtherLiveView(constraint, excluding):
    items = [constraint.firstItem, constraint.secondItem].compact()
    for item in items:
        if item not in excluding and item is UIView and item.window != nil:
            return true
    return false
```

### 2.3 与现有 `FLEXingViewApplyResultConstraintShared` 的关系

`FLEXingViewEngine.h` 里这个枚举值目前只是定义了但从未真正 return（见
`applyRule:toView:` 的 `ReclaimConstraints` case，没有共享检测就直接清零）。

本次设计建议：

1. `FLEXingOcclusionAnalyzer` 在**分析阶段**做共享检测（见上面伪代码规则 3），
   避免把共享约束推荐给用户。
2. `FLEXingViewEngine.applyRule:toView:` 的 `ReclaimConstraints` case 补一个
   运行时二次校验（防御性编程：规则创建时没共享，但 App 后续版本可能变了），
   检测到共享时真正返回 `FLEXingViewApplyResultConstraintShared` 并跳过清零，
   而不是像现在一样无条件执行。

### 2.4 UIStackView 特判的边界情况

- `UIStackView.arrangedSubviews` 和 `subviews` 不总相等（可以有子视图在
  `subviews` 里但不参与排列）。判断必须用 `arrangedSubviews.containsObject:`，
  不能只看 `subviews`。
- 如果目标视图是 `UIStackView` 内某个 **wrapper** 的子视图（比如
  `UIStackView > UIView(wrapper) > UILabel`），wrapper 本身不是 arranged child
  意义上的直接判定对象，分析链要先处理 wrapper（规则 3 的纯包裹容器逻辑），
  再往上一层才会碰到 `UIStackView` 触发规则 0。算法本身天然支持这种链式传递，
  不需要特殊处理。

---

## 三、模块二：FLEXingElementScorer（元素评分器）

### 3.1 数据结构

```objc
// FLEXingElementScorer.h

@interface FLEXingElementScore : NSObject
@property (nonatomic, weak, readonly) UIView *view;
@property (nonatomic, readonly) CGFloat totalScore;   // 0~100，越高越像"该清除的元素"
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSNumber *> *dimensionScores; // 每维度 0~1 归一化分，便于调参/展示
@property (nonatomic, copy, readonly) NSArray<NSString *> *reasons;       // 人类可读命中理由，如"命中关键词『跳过』"
@property (nonatomic, readonly) BOOL isProtected;      // 命中系统关键容器白名单，强制排除，即使分数高也不推荐
@end

@interface FLEXingElementScorer : NSObject
+ (instancetype)sharedScorer;

/// 对单个视图打分
- (FLEXingElementScore *)scoreView:(UIView *)view;

/// 对 root 的子树（含 root 自身）批量打分并按分数降序排列，
/// 复用 FLEXingRuleBridge 现有的深度优先收集逻辑（maxDepth/maxCount 对齐 _collectChildViewsOfView:）。
- (NSArray<FLEXingElementScore *> *)rankCandidatesUnderView:(UIView *)root
                                                    maxDepth:(NSInteger)maxDepth
                                                    maxCount:(NSInteger)maxCount;
@end
```

### 3.2 维度打分细则与权重

总分 = Σ(维度归一化分 × 权重) × 100，权重合计 1.0。

| # | 维度 | 权重 | 归一化计算方式 | 数据来源 |
|---|---|---|---|---|
| 1 | 文本关键词 | 0.30 | 子树内任意 `UILabel.text` / `UIButton` 标题 / `accessibilityLabel` 命中关键词库 → 1.0；命中"强关键词"（如"跳过广告"完整短语）直接 1.0 并跳过其它维度削弱；未命中 → 0 | 遍历 view 及至多 3 层子视图的文本属性 |
| 2 | 类型先验 | 0.20 | 命中保护名单（见 3.3）→ **强制 -1.0 并设置 `isProtected=YES`**；命中"可疑容器名单"（自定义 UIView 子类、常见广告 SDK 命名模式如含 `Ad`/`Banner`/`Splash`/`Popup`）→ 1.0；普通系统控件（UILabel/UIImageView 单体，非容器）→ 0.3；其它 → 0.5 | `NSStringFromClass(view.class)` |
| 3 | 面积 + 层级遮挡 | 0.20 | 面积占屏比越小分越高（`1 - min(area/windowArea, 1)`，但面积为 0 或极小 <5pt 的视为无意义浮层，直接按 0.5 处理避免除零异常被误判为满分）；再乘以"遮挡加成"：若该视图在 `window` 坐标系下与更早绘制的兄弟视图 frame 相交且 z-order 更靠后（index 更大），遮挡加成 ×1.3（上限截断到 1.0） | `view.frame` 转换到 `window` 坐标系（`convertRect:toView:`），逐一与同容器内先绘制的 subview 做 `CGRectIntersectsRect` |
| 4 | 交互 | 0.15 | `isKindOfClass:UIControl` → +0.4；`gestureRecognizers.count > 0` → +0.3；尺寸落在常见关闭按钮范围（18~48pt 见方）→ +0.3；三者可叠加，上限 1.0 | `userInteractionEnabled`、`gestureRecognizers`、`frame.size` |
| 5 | 历史反馈 | 0.15 | 同 bundle 下存在 `deduplicationKey` 匹配的历史规则且 `installStatus == @"installed"` 且 `hitCount > 0` → 0.8~1.0（按 hitCount 对数增长）；存在"曾被用户删除"记录（见 3.4 新增日志）→ **-0.6 惩罚**（拉黑降权，不是硬排除，避免误杀同类名下真正不同的新目标）；无历史 → 0.5（中性） | `FLEXingRuleStore` 现有数据 + 新增的删除日志 |

最终 `totalScore` 在计算完 Σ 后，如果 `isProtected == YES`，直接钳制到 `min(totalScore, 15)`，
确保保护名单内的元素即使命中关键词也不会排到推荐列表前列，但不是完全隐藏（极端情况下用户仍可能
真的想处理一个命中关键词的系统控件，钳制而非剔除，保留用户决定权）。

### 3.3 类型先验名单（静态常量表，新文件 `FLEXingElementPriors.h/.m`）

```objc
// 保护名单：包含即大幅降权，防止用户误删核心导航/交互元素
static NSArray<NSString *> *FLEXingProtectedClassPrefixes(void) {
    return @[
        @"UIWindow", @"UINavigationBar", @"UITabBar", @"UIToolbar",
        @"UITableView", @"UICollectionView", @"UIScrollView",
        @"_UIAlertControllerView", @"UIStatusBar",
    ];
    // 注意：精确类名优先于前缀匹配；子类（如自定义 UITableView 子类）也应命中保护，
    // 所以遍历类继承链用 isKindOfClass 风格判断，不是简单字符串 hasPrefix。
}

// 可疑容器命名模式：常见广告/弹窗 SDK 命名习惯
static NSArray<NSString *> *FLEXingSuspiciousClassNamePatterns(void) {
    return @[
        @"Ad", @"Banner", @"Splash", @"Popup", @"Interstitial",
        @"Reward", @"FloatBall", @"FloatWindow", @"Guide", @"Tip",
    ]; // 大小写不敏感的子串匹配
}
```

### 3.4 文本关键词库 + 历史反馈新增存储

```objc
// FLEXingElementPriors.h 追加

static NSArray<NSString *> *FLEXingSuspiciousKeywords(void) {
    return @[
        @"广告", @"会员", @"VIP", @"签到", @"弹窗", @"关闭", @"跳过",
        @"活动", @"优惠", @"开通", @"限时", @"福利", @"立即", @"马上",
    ];
    // 后续可考虑挪到 FLEXingAppConfig 做成用户可编辑词库，首版先写死常量。
}
```

**历史反馈需要的新增持久化结构**（这是本设计唯一要求修改存储层的部分）：

`FLEXingRuleStore` 目前删除规则时直接从数组移除并重写 JSON，没有留痕。建议新增一个
轻量追加日志文件 `flex_action_history.json`（与规则 JSON 同目录，`ROOT_PATH_NS` 同样的
路径解析规则），记录结构：

```objc
// 每条记录
{
    "className": "XXAdBannerView",
    "deduplicationKey": "XXAdBannerView@2",
    "bundleIdentifier": "com.example.app",
    "action": "deleted",        // 目前只需要 "deleted" 这一种，未来可扩展 "disabled"
    "timestamp": 1765000000
}
```

`FLEXingRuleStore` 增加一个方法：

```objc
- (void)recordDeletionForRule:(FLEXingRule *)rule;   // 删除规则时调用，内部 append 到历史日志
- (BOOL)wasEverDeletedForDeduplicationKey:(NSString *)key bundleID:(NSString *)bundleID; // 评分器查询用
```

日志只做 append，不做复杂索引；体量预期很小（用户手动删除规则的次数有限），每次查询时
整体加载进内存做 `NSDictionary` 索引即可，不需要引入数据库。

---

## 四、集成点：接入现有入口

两个模块都不改变 `FLEXingRule` / `FLEXingRuleStore` / `FLEXingRuleInstaller` 的核心流程，
只在用户创建规则之前的 UI 交互层接入，具体改动两处（均在 `FLEXingRuleBridge.m`）：

### 4.1 `_presentChildPickerFromView:host:`（子元素选择列表）

- 调用链：`_collectChildViewsOfView:depth:into:` 收集完 `items` 后，
  改为调用 `[[FLEXingElementScorer sharedScorer] rankCandidatesUnderView:view maxDepth:6 maxCount:300]`，
  用返回的 `FLEXingElementScore` 数组替代原始深度优先序。
- `FLEXingChildViewPickerController` 的 cell 展示文本追加分数徽章和理由，例如：
  `"🔴 86分 · 命中关键词『跳过』· 顶层小面积浮层 · 第3层 · 44×44 · 可交互"`。
- 保留原有"第 N 层"缩进展示（`cell.indentationLevel`），分数仅影响排序，不影响缩进结构，
  避免用户失去层级方位感。

### 4.2 `_presentQuickAddSheetForView:host:`（快捷添加动作表）

- 在现有四个动作（隐藏仅此处/隐藏同类/透明/禁用交互）之后，
  调用 `[[FLEXingOcclusionAnalyzer sharedAnalyzer] analyzeChainForView:view maxDepth:5]`，
  如果返回链中存在 `depth > 0` 且 `recommendedAction != Unsupported` 的节点，
  追加动作项："隐藏并回收第 N 层容器占位"。
- 选择该动作时，需要**提交两条规则**而不是一条：
  1. 对 `view` 本身的 `Hidden`/`AlphaZero` 规则（沿用现有 `draftL2RuleFromView:`）。
  2. 对第 N 层容器的 `ReclaimConstraints`/`ReclaimFrame` 规则，`ancestorSignature`
     用从该容器层重新计算的祖先链（不是从原始 view 算的），`className` 填该层的类名。
  两条规则各自走 `_commitQuickRule:sourceView:host:` 现有保存+热重载逻辑，
  不需要新增批量提交接口，循环调用两次即可。

### 4.3 `FLEXingRuleStore` 删除流程

- 找到现有删除规则的方法（预计在 `FLEXingRuleStore.m`，本次未读取到具体实现，
  接续时需要先定位），在实际执行删除前插入 `recordDeletionForRule:` 调用。

---

## 五、实施步骤建议（供续接工具参考顺序）

1. 新建 `FLEXingElementPriors.h/.m`（静态常量表：保护名单/可疑命名/关键词库），
   无依赖，最简单，先做。
2. 新建 `FLEXingOcclusionAnalyzer.h/.m`，依赖 `FLEXingRuleModel.h`（复用
   `FLEXingReclaimTarget`）。按 2.2 伪代码实现，先写**无 UIStackView 特判**的基础版本
   跑通，再补特判。
3. 在 `FLEXingViewEngine.m` 的 `ReclaimConstraints` case 补共享约束二次校验
   （对应 2.3），这是独立的小改动，可以单独提交一次 commit。
4. 新建 `FLEXingElementScorer.h/.m`，依赖 `FLEXingElementPriors`。先实现维度 1/2/4
   （文本关键词、类型先验、交互），这三个不需要坐标转换，容易验证；再实现维度 3
   （面积+遮挡，涉及坐标系转换，需要真机/模拟器跑一次肉眼确认遮挡判断没有误判）。
5. 给 `FLEXingRuleStore` 增加 `recordDeletionForRule:` / `wasEverDeletedForDeduplicationKey:`，
   补上维度 5（历史反馈）。
6. 接入 `FLEXingRuleBridge.m` 两个现有入口（4.1 / 4.2），这一步改动面最大，
   建议单独一次 commit，方便回滚。
7. 真机验证清单：
   - 对一个已知的"顶层小浮层广告"视图，评分器是否排到列表前列、理由是否合理。
   - 对一个 `UIStackView` 内的子视图，占位分析是否正确识别为"无需回收约束"。
   - 对一个约束被其它兄弟视图共享的容器，是否被正确识别为 `ConstraintShared` 并跳过。
   - 对系统保护名单内的控件（如 `UITabBar`），即使子视图命中关键词，是否被钳制到低分。
   - 删除一条规则后，再次对同类名视图评分，历史惩罚是否生效。

---

## 六、风险与边界条件

- **性能**：`rankCandidatesUnderView:` 对大视图树（深度 6、数量 300 上限，与现有
  `_collectChildViewsOfView:` 一致）做遮挡检测是 O(n²) 级别（每个视图和同容器内更早
  绘制的兄弟比较），在 300 上限下可接受，但如果未来放宽上限需要重新评估。
- **坐标转换时机**：`convertRect:toView:` 必须在主线程、视图已 layout 完成后调用，
  FLEX 面板选中视图时通常已经完成一次 layout pass，风险较低，但建议在真机验证清单里
  显式检查。
- **UIStackView 之外的第三方布局容器**（如一些 SDK 自己实现的流式布局）不会被规则 0
  命中，会退化到规则 3 的纯包裹容器逻辑，可能误判为"需要回收约束/frame"但实际该容器
  有自己的尺寸计算逻辑。首版先不特殊处理，留在风险列表，后续可以按运行时观察到的
  具体 SDK 容器类名逐个加白名单特判（类似 UIStackView 的做法）。
- **"历史反馈"的删除日志不去重也不设上限**，长期使用可能缓慢增长，但体量远小于
  规则数据本身，暂不设计清理策略，后续如有需要可以按时间窗口裁剪。
- **分数不是安全保证**，钳制保护名单只是降权，不是强制禁止。所有最终动作仍然要经过
  用户在"快捷添加"/"完整编辑"里的显式确认才会落地为规则，保留现有交互安全闭环不变。

---

*本文档由 AWS Quick 根据与用户关于元素智能分析功能的讨论整理生成，供后续切换到
Kiro / Claude Code / Codex / Cursor 等编码工具时续接实现。*
