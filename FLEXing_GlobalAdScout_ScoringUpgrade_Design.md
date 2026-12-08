# FlexPatch 全局广告智能探索 —— 多维度评分模型优化方案

> 生成时间：2026-12-07（Asia/Shanghai）
> 适用基线：`Flex_4` 当前工作树，衔接 `FLEXing_AdPriority_Design.md`（2026-12-05，策略优先级链方案）
> 代码核对范围：`Patches/FLEXingElementScorer.h/.m`、`Patches/FLEXingElementPriors.h/.m`、`Patches/FLEXingOcclusionAnalyzer.h/.m`、`Patches/FLEXingGlobalAdScoutController.h/.m`、`Patches/FLEXingAdControlHeuristics.*`、`Patches/FLEXingAdSDKPresets.*`、`Patches/FLEXingMethodAnalyzer.*`、`Patches/FLEXingFeedStructureAnalyzer.*`、`Patches/FLEXingLaunchLifecycleAnalyzer.*`
> 本文档性质：**设计方案，不含实现代码**。按用户要求，先把"多维度判断广告概率"的思路定稿、经确认后再排开发批次。

---

## 文档约定（先读）

沿用 `FLEXing_AdPriority_Design.md` 的标记体系：

| 标记 | 含义 |
| --- | --- |
| 【现有】 | 当前代码库中已逐行核实存在的类、字段、枚举、方法、文件。可直接引用，无需新建。 |
| 【接通】 | 当前代码库中存在但未被引擎读取/调用，或返回"不支持"的预留能力。本方案要求把它接进主流程。 |
| 【新增】 | 当前代码库**不存在**，为本方案的设计目标。所有新增标识符统一登记在 §6。 |
| 【不改动】 | 明确列为本次不动的部分，避免续接时误改。 |

其他约束（与现有方案保持一致）：

1. 全文不含实现代码、不含伪代码块；所有设计以"维度表 / 判定表 / 分支表 / 流程编号"表达。
2. 所有判定条件均给出成立、不成立、取不到/异常三类分支，不做"等后续再定"的省略。
3. 涉及文件行号，均来自本次核对结果。
4. 本方案不新增任何在线 AI 实时决策；证据采集全部在目标 App 进程内完成，策略排序由本地规则引擎完成，执行前必须由用户确认——与现有方案第 0 条约束一致。

---

## 一、现状盘点：当前已有哪两套"打分"能力

用户的问题陈述是"精准度、智能程度还是有些问题"。核对代码后，根因不是"维度太少"，而是**存在两套互不相通的打分体系**，外加若干维度本身偏弱。先把现状摆清楚。

### 1.1 体系 A：`FLEXingElementScorer`（元素地图用，通用五维）

【现有】`Patches/FLEXingElementScorer.m:60-121`，对任意单个 `UIView` 打分，五个维度固定权重：

| 维度 key | 权重 | 计算依据 | 代码位置 |
| --- | --- | --- | --- |
| `FLEXingElementScoreDimensionText` | 0.30 | `FLEXingElementPriors keywordScoreForViewSubtree:depth:3` 的关键词命中（强/中/弱三档） | `FLEXingElementScorer.m:69-73` |
| `FLEXingElementScoreDimensionClass` | 0.20 | 保护名单 → -1.0；`isSuspiciousClassName:` 命中 → 1.0；无子视图的纯 Label/ImageView → 0.3；否则 0.5 | `FLEXingElementScorer.m:75-88` |
| `FLEXingElementScoreDimensionArea` | 0.20 | 窗口占比 + 与更早绘制兄弟视图的 frame 相交判断 | `FLEXingElementScorer.m:90-92`、`:243-277` |
| `FLEXingElementScoreDimensionInteraction` | 0.15 | 是否 `UIControl`、是否带手势、是否 18~48pt 小尺寸控件 | `FLEXingElementScorer.m:94-101` |
| `FLEXingElementScoreDimensionHistory` | 0.15 | 去重键是否命中"曾被删除过的同类规则"、是否已有同类启用规则 | `FLEXingElementScorer.m:103-110` |

### 1.2 体系 B：`FLEXingGlobalAdScoutController`（全局探索用，自成一套启发式）

【现有】`Patches/FLEXingGlobalAdScoutController.m` 文件头注释自述的判断依据（`:1-16`）：广告标识文本 / 跳过倒计时 / CTA / 角标 / 尺寸占比 / 全屏遮罩 / windowLevel / SDK 类名 / 异构 Cell / 负面业务特征。具体落地的词表与函数：

| 能力 | 函数/常量 | 代码位置 |
| --- | --- | --- |
| 广告标识文本（强证据） | `FLEXingScoutAdMarkerTexts` | `:148-158` |
| 强转化 CTA 文本 | `FLEXingScoutCTATexts` | `:161-170` |
| 宽松跳过/关闭文本 | `FLEXingScoutSkipTexts` | `:173-180` |
| 严格跳过词（整串匹配） | `FLEXingScoutStrictSkipTexts` | `:183-191` |
| 纯符号关闭按钮（×/✕/✖…） | `FLEXingScoutCloseSymbols` | `:194-201` |
| SDK/广告容器类名指纹（小写子串） | `FLEXingScoutAdClassTokens` | `:204-220` |
| 广告对象自带关闭方法白名单（精确匹配） | `FLEXingScoutCloseMethodNames` | `:223-234` |
| 方法名危险前缀黑名单 | `FLEXingScoutBannedMethodTokens` | `:237-245` |
| 倒计时文本识别（防止误命中 "iOS 17" 等） | `FLEXingScoutIsCountdownText` | `:288-301` |
| 高价值业务特征词（负面证据） | `FLEXingScoutBusinessClassTokens` | `:322-331` |

### 1.3 现状问题诊断（这才是精度/智能程度上不去的根因）

| # | 问题 | 证据 |
| --- | --- | --- |
| P1 | **两套评分体系互不复用**：`FLEXingGlobalAdScoutController.m` 的 import 列表里**没有** `FLEXingElementScorer.h`（对照 `:60-71` 的 import 清单）。同一个视图在"元素地图"（体系 A）和"全局探索"（体系 B）里分别用两套独立词表判断，容易给出不一致的结论，且任何一处维度升级都不会自动惠及另一处。 | `FLEXingGlobalAdScoutController.m:60-71` vs `FLEXingElementScorer.m:7-8` |
| P2 | 体系 A 的"类型先验"维度（`FLEXingElementScoreDimensionClass`）只看类名关键词与保护名单，**没有看子视图组成**——一个容器本身类名干净，但内部是"图片+倒计时数字+关闭按钮"的典型广告模板组合时，体系 A 识别不到。 | `FLEXingElementScorer.m:75-88` |
| P3 | 体系 A 的"面积"维度把窗口占比和"是否被兄弟遮挡"耦合成一个数字（`areaScore * 0.85 + occluded * 0.15`），**没有对照行业标准广告尺寸**（320×50 / 300×250 / 320×480 / 全屏），一个恰好占屏 40% 的普通卡片和一个 300×250 的标准广告位会得到相近分数。 | `FLEXingElementScorer.m:243-277` |
| P4 | 体系 A 完全**没有"上层级"维度**：不检查目标视图所在的 `UIWindow.windowLevel`、是否处于一个独立 present 出来的模态容器、是否挂在 `keyWindow` 之外的广告专用窗口。而这恰恰是体系 B 文件头声明要看的 windowLevel，却只在体系 B 里、且没有量化进总分。 | 对照 §1.2 文件头注释 vs `FLEXingElementScorer.m` 全文无 `windowLevel` 字样 |
| P5 | 两套体系都**没有"页面切换后反应"维度**：都是对"当前这一帧"的视图树做一次性快照打分，不采集"跳转到下一页/返回上一页后，这个视图还在不在、是否被重新创建、是否在多个不同页面的相同位置重复出现"的时间序列证据。 | `FLEXingElementScorer.m:131-151`（`rankCandidatesUnderView:` 单次遍历）；`FLEXingGlobalAdScoutController.m` 分阶段枚举（`FLEXingScoutStage*`，`:124-131`）同样是单次扫描 |
| P6 | 体系 A 的"历史"维度只区分"曾删除/已有同类规则"两种状态，**没有跨次采纳率**（这条判断过去 N 次被用户确认为广告的比例）。 | `FLEXingElementScorer.m:103-110` |
| P7 | 体系 B 的 SDK 类名指纹（`FLEXingScoutAdClassTokens`）与 `FLEXingAdSDKPresets` 的 17 组 SDK 预设是**两份独立维护的名单**，一个在全局探索里，一个在启动广告识别里，容易出现"这个 SDK 在启动场景能识别、全局探索却漏判"或反之。 | `FLEXingGlobalAdScoutController.m:204-220` vs `FLEXing_AdPriority_Design.md §2.4` 对 `FLEXingAdSDKPresets` 的描述 |
| P8 | 两套体系都**没有"跨页面位置复现"维度**：真实世界里 Banner/信息流广告的一个强特征是——同一个类名/同一个相对位置，在应用内多个互不相关的业务页面上反复出现（例如底部横幅容器在"首页""详情页""我的"里都在同一相对位置渲染），这是业务代码几乎不会做的事，但现状代码完全没有采集"该视图出现在过几个不同的宿主页面类"这个计数。 | 全文检索确认，两套体系均无页面级计数逻辑 |

**结论**：本方案不是简单地"再加几个维度"，而是要（a）把两套体系合并成一套统一的多维证据模型，（b）补齐用户提到的"内部元素、占位大小升级、上下层级、页面切换反应"四类缺口，（c）顺带堵上 P6/P7/P8 这三个用户没提到但影响准确率的缺口。

---

## 二、新评分体系总览：5 组 14 个维度

维度分组沿用 `FLEXing_AdPriority_Design.md §4.2` 的证据分级思想（强/中/弱/负面），但本方案把"维度"和"证据等级"分开管理：**维度**回答"从哪个角度看"，**证据等级**回答"这个角度给出的信号有多可信"。总表：

| 组 | 维度编号 | 维度名称 | 状态 | 对应用户原话 |
| --- | --- | --- | --- | --- |
| A 静态结构 | D1 | 组件类名与祖先签名 | 【现有】升级 | 组件名称 |
| A 静态结构 | D2 | 内部元素组成指纹 | 【新增】 | 内部元素 |
| A 静态结构 | D3 | 占位尺寸与标准广告位匹配 | 【现有】升级 | 占位大小 |
| A 静态结构 | D4 | 上层级：窗口/呈现层级 | 【新增】 | 上层级 |
| A 静态结构 | D5 | 下层级：子视图深度与规模异常 | 【新增】 | （用户"上下层级"的下半部分） |
| A 静态结构 | D6 | 兄弟关系与重复实例 | 【现有】升级 | （用户"上下层级"的扩展） |
| B 动态行为 | D7 | 页面切换后的持续性反应 | 【新增】 | 页面切换后的反应 |
| B 动态行为 | D8 | 生命周期时序（出现时机/倒计时/自动消失） | 【现有】部分→升级 | （用户"等多维度"里暗含） |
| B 动态行为 | D9 | 跨页面位置复现度 | 【新增】 | （补充维度） |
| C 语义证据 | D10 | 文本关键词（含反义边界） | 【现有】升级 | （既有能力纳入统一模型） |
| C 语义证据 | D11 | SDK/类指纹证据 | 【现有】合并 | （既有能力纳入统一模型） |
| D 交互证据 | D12 | 交互目标特征 | 【现有】升级 | （既有 interaction 维度升级） |
| E 历史证据 | D13 | 用户决策历史与采纳率 | 【现有】升级 | （补充维度） |
| F 负面证据 | D14 | 保护名单与业务正向特征 | 【现有】升级 | （补充维度，防误杀） |

---

## 三、各维度详细设计

### 3.1 D1 组件类名与祖先签名（【现有】升级）

| 项目 | 内容 |
| --- | --- |
| 现状 | `FLEXingElementPriors isSuspiciousClassName:` 只看**自身类名**分词后的 ad 词前后缀；`FLEXingGlobalAdScoutController` 另有一份独立的小写子串词表 `FLEXingScoutAdClassTokens`。 |
| 本方案变化 | ① 两份词表合并为【新增】`FLEXingAdClassFingerprints` 统一词表（结构见 §6.2），供两套场景共用；② 判断范围从"自身类名"扩展到**祖先链前 4 层**——很多广告容器的可疑类名出现在父容器而不是叶子视图上（例如 `GDTUnifiedBannerView` 包了一层通用 `UIView`）。 |
| 正面证据 | 自身或祖先命中 SDK/广告词前缀/后缀。 |
| 负面证据 | 命中 §3.14 的业务正向词表（如 `NavigationBar`、`TabBar`）。 |
| 取不到/异常 | 类名读取恒定可用（`NSStringFromClass` 不会抛异常），本维度没有"取不到"分支。 |
| 建议权重 | 结构组内 0.22（原 0.20，略升因为合并了祖先链信号）。 |

### 3.2 D2 内部元素组成指纹（【新增】）

这是用户"内部元素"诉求的直接落地，目前两套体系都没有。

| 项目 | 内容 |
| --- | --- |
| 定义 | 不看目标视图自己是什么，看它的**直接子视图类型组合**是否匹配已知广告模板的"组件配方"。 |
| 典型配方（样例，需按实测补充） | 配方1：`UIImageView`(大图/铺满) + `UILabel`(倒计时数字,右上) + `UIButton`(×号,右上角，尺寸<=32pt) → 强配方；配方2：`WKWebView`/`UIWebView` 单子节点占满容器 → 中配方（H5 广告常见，但正常业务 WebView 也会用，需配合 D10/D11 共同判断）；配方3：`UIImageView` + `UILabel`(品牌角标文字"广告"/"Sponsored") → 强配方；配方4：子视图数量为 0（纯图片占位） + 尺寸命中标准广告位（见 D3）→ 中配方。 |
| 采集方式 | 新增一次性遍历（深度 ≤2，避免性能问题）统计：子视图类型直方图、是否存在 `WKWebView`/`UIWebView`、是否存在角标文字、关闭按钮候选的尺寸与位置（右上角优先）。复用【现有】`FLEXingElementPriors keywordScoreForViewSubtree:` 的文本采集逻辑，不重复实现文本抽取。 |
| 正面证据 | 命中任一已登记配方。 |
| 负面证据 | 子视图组成与同类兄弟（见 D6）完全一致且数量 ≥ `kScoutGenericInstanceMin`（【现有】常量，`FLEXingGlobalAdScoutController.m:71`）→ 更像可复用的业务模板，降权。 |
| 取不到/异常 | 子视图被懒加载/尚未 layout（`subviews.count == 0` 且非"纯图片占位"预期）→ 记为"证据缺失"，不计入正负分，不中断流程（与 `FLEXing_AdPriority_Design.md §4.2` 的"异常处理"原则一致）。 |
| 建议权重 | 结构组内 0.20（新增维度，从 D3 的原始权重中切出一部分）。 |

### 3.3 D3 占位尺寸与标准广告位匹配（【现有】升级）

| 项目 | 内容 |
| --- | --- |
| 现状 | `_areaDimensionScoreForView:didOcclude:`（`FLEXingElementScorer.m:243-277`）只算"窗口占比 + 是否被遮挡"，公式 `1.0 - sqrt(ratio)`，对标准广告位没有专门识别。 |
| 本方案变化 | 新增【新增】标准广告位尺寸表比对：常见 IAB 尺寸（320×50 Banner、300×250 矩形、320×480/750×1334 全屏插屏、动态根据 `UIScreen.main.bounds` 换算的全屏/半屏启动位）。命中标准尺寸（允许 ±4pt 容差，适配不同机型点数）→ 独立加分项，与"窗口占比"分数叠加而非互斥。 |
| 正面证据 | 命中标准广告位尺寸表；或窗口占比极高（全屏类）且无业务滚动容器特征。 |
| 负面证据 | 尺寸恰好等于常见系统 UI 高度（导航栏 44/88pt、TabBar 49/83pt、状态栏高度）→ 降权，防止和系统控件撞车。 |
| 取不到/异常 | `view.window` 为 nil（视图已从树上摘除或尚未挂载）→ 沿用【现有】处理，返回中性分 0.5（`FLEXingElementScorer.m:245-246` 已有此分支，本方案不改）。 |
| 建议权重 | 结构组内 0.18（原 0.20 的"面积"拆给 D2 一部分后的调整值）。 |

### 3.4 D4 上层级：窗口/呈现层级（【新增】）

用户"上层级"诉求的直接落地。

| 项目 | 内容 |
| --- | --- |
| 定义 | 判断目标视图所在的 `UIWindow` 相对于 `keyWindow` 的关系，以及它是否处于一个"为了展示广告而单独 present 出来"的容器。 |
| 信号来源 | `view.window.windowLevel`（是否高于 `UIWindowLevelNormal`）；`view.window` 是否 ≠ 当前 `keyWindow`；沿 `nextResponder` 上溯找到的 `UIViewController` 是否是通过 `presentViewController:` 弹出的独立 VC（而非主导航栈里的页面）——可复用【现有】`FLEXingOcclusionAnalyzer analyzeChainForView:maxDepth:` 的祖先遍历能力做同层查找，不必重新实现一套遍历。 |
| 正面证据 | 独立广告窗口（`windowLevel` 高）；或独立 present 出来的模态 VC，且该 VC 不是 `FLEXingViewIsViewControllerRoot`（【现有】`FLEXingViewEngine.m:145-150`）判定的主页根视图。 |
| 负面证据 | 挂在主 `keyWindow`、主导航栈内的普通页面上。 |
| 取不到/异常 | `view.window` 为 nil → 本维度记"证据缺失"，不计分，与 D3 的异常分支保持一致的处理哲学。 |
| 建议权重 | 结构组内 0.20。**与执行安全度联动**：命中"独立广告窗口"时，不仅加分，还应把 `Patches/FLEXing_AdPriority_Design.md §4.3` 的 Q1（目标类属于当前 App 镜像）复核结果一并记录，避免把系统级悬浮窗误判为业务。 |

### 3.5 D5 下层级：子视图深度与规模异常（【新增】）

| 项目 | 内容 |
| --- | --- |
| 定义 | 和 D2 关注"组成什么"不同，D5 关注"规模是否反常"——广告容器的子树通常**浅而宽**（1~2 层，几个固定元素），而业务列表/表单通常**深而规则**（嵌套 StackView、重复 Cell 结构）。 |
| 信号来源 | 子树最大深度、子树节点总数、是否存在重复结构（同类名子视图 ≥3 个且互相之间无 `UITableView`/`UICollectionView` 包裹——复用【现有】`FLEXingIsProtectedSpaceView`/`FLEXingIsDedicatedAdSlot` 的判断口径，`FLEXingViewEngine.m:131-163`，不重复定义保护口径）。 |
| 正面证据 | 浅宽子树（深度 ≤3，节点数 ≤12）且不在任何 `UIScrollView`/`UITableView`/`UICollectionView` 的保护子树内。 |
| 负面证据 | 深度 >3 或节点数 >30 → 更像完整业务模块（如一个表单页、一个商品详情卡片），降权。 |
| 取不到/异常 | 子树遍历中断（极端情况下视图层级过深触发【现有】`kScoutMaxViews`/深度上限保护，`FLEXingGlobalAdScoutController.m:66-67`）→ 按"已扫描部分"计分，不因截断而整体判负。 |
| 建议权重 | 结构组内 0.15。 |

### 3.6 D6 兄弟关系与重复实例（【现有】升级）

| 项目 | 内容 |
| --- | --- |
| 现状 | `FLEXingOcclusionAnalyzer analyzeSiblingsForView:` 已能给出 `sameClassSiblingCount` / `indexAmongSameClass` / `sameClassHideAffectsSiblings`（`FLEXingOcclusionAnalyzer.h:38-46`），但【现有】`FLEXingElementScorer` 完全没有调用它，只在 `_areaDimensionScoreForView:` 里做了"是否与更早绘制的兄弟 frame 相交"这一single-purpose 判断（`FLEXingElementScorer.m:260-271`）。 |
| 本方案变化 | 把 `FLEXingOcclusionAnalyzer` 的兄弟关系结果【接通】进统一评分：同类兄弟数量 ≥ `kScoutGenericInstanceMin`（【现有】常量）→ 判定为"通用复用模板"（如 Cell 内部件），独立降权；同类兄弟数量为 1（即独一份）且命中 D1/D2 正面证据 → 升权，因为广告位通常是页面里唯一的"这个样子"的视图。 |
| 正面证据 | 同层无同类兄弟（独一份）+ D1/D2 任一命中。 |
| 负面证据 | 同层同类兄弟 ≥3 个（模板复用特征）。 |
| 取不到/异常 | `view.superview` 为 nil（已从树上摘除）→ 记"证据缺失"。 |
| 建议权重 | 结构组内 0.05（兄弟关系本身证据力较弱，主要作为 D1/D2 的乘数因子而非独立大权重项——见 §4 的"证据乘数"设计）。 |

### 3.7 D7 页面切换后的持续性反应（【新增】）

用户"页面切换后的反应"诉求的直接落地，也是本方案新增维度里信息量最大的一个。

| 项目 | 内容 |
| --- | --- |
| 定义 | 不再只看"这一帧"，而是采集"从页面 A 切到页面 B，再切回 A"这一过程中，目标视图（或同指纹视图）的**生灭模式**，用来区分三类情况：①广告容器（通常随页面切换被整体移除/重建，且在不同宿主页面上反复以相同指纹出现）；②业务内容（随数据变化内容不同，但容器本身不会在"刚进入新页面"时成批消失）；③系统常驻 UI（导航栏/TabBar，永远不消失）。 |
| 采集时机 | 复用【现有】`Tweak.xm:1506-1519` 的 `UIView -didMoveToSuperview` 触发链路和【现有】`FLEXingLaunchLifecycleAnalyzer`（启动场景专用）的设计思路，把"页面切换"事件的捕获范围从"启动时间窗"扩展为【新增】低频常驻观察——但严格遵循 `FLEXing_AdPriority_Design.md §9.3`"探索模式"的性能约束：只在用户主动打开"全局广告智能探索"页面并点击"深度扫描"时，才临时挂一个有时限（如 30 秒，可配置）的轻量观察窗，不做常驻监听，避免违反现有方案"不全局高频扫描、不常驻 NSTimer/CADisplayLink"的硬约束（`FLEXing_AdPriority_Design.md §9.3`"性能保护"行）。 |
| 正面证据 | 同指纹视图（按【现有】`deduplicationKeyForView:bundleID:` 去重键，`FLEXingElementScorer.h:33-34`）在观察窗内出现于 ≥2 个不同的宿主 VC 类上；或目标视图在"返回上一页"后立即消失、在"再次进入该页"后以同样的子视图组成重新出现（典型广告位"每次进入都重新加载"特征）。 |
| 负面证据 | 目标视图在整个观察窗内随页面切换稳定存在、位置不变（更像导航栏/TabBar 等系统常驻 UI，应直接交给 D14 的保护名单复核）。 |
| 取不到/异常 | 用户未开启深度扫描、或观察窗内未发生页面切换 → 本维度标记"未采集"，不参与总分计算（不得把"没切页面"当成"不是广告"的负面证据，这是误判高风险点，需要在 UI 上明确提示"未采集到页面切换证据，本维度不计分"）。 |
| 建议权重 | 行为组内 0.40（行为类证据里权重最高，因为"随页面切换的生灭模式"是结构性最强的广告信号，但只在**采集到**时生效，否则该维度权重会在总分归一化时按 §4.3 的规则重新分配给已采集的维度）。 |

### 3.8 D8 生命周期时序（【现有】部分→升级）

| 项目 | 内容 |
| --- | --- |
| 现状 | 【现有】`FLEXingGlobalAdScoutController` 已有倒计时文本识别（`FLEXingScoutIsCountdownText`，`:288-301`）和严格跳过词匹配，但这些只用于"定位跳过按钮"，**没有折算进广告概率总分**，也没有纳入体系 A。【现有】`FLEXing_AdPriority_Design.md §7.1` 规划的 `FLEXingLaunchLifecycleAnalyzer` 专注于启动场景。 |
| 本方案变化 | 把"倒计时文本存在"“倒计时数字随秒递减”“出现后在 N 秒内自动消失”三项【接通】进统一评分模型的一个维度，不局限于启动场景，全局探索场景同样适用（信息流广告、插屏广告同样常见倒计时/自动消失）。 |
| 正面证据 | 存在倒计时文本且在低频采样窗口内数字递减；或视图在固定短时长后自动从树上消失（无用户交互触发）。 |
| 负面证据 | 倒计时文本命中但数字不随时间变化（可能是"S2 关卡"之类的误判文本，参考【现有】`FLEXingScoutIsCountdownText` 已做的格式校验，`:288-301`）。 |
| 取不到/异常 | 未开启深度扫描（与 D7 共享同一个观察窗，不重复开窗） → 标记"未采集"。 |
| 建议权重 | 行为组内 0.30。 |

### 3.9 D9 跨页面位置复现度（【新增】）

| 项目 | 内容 |
| --- | --- |
| 定义 | 统计同一指纹（类名 + 相对位置档位：顶部/底部/居中/悬浮）在**本次深度扫描覆盖的多个不同宿主页面**上出现的次数。业务代码几乎不会让"同一个长相的东西"出现在毫不相关的多个页面的同一位置，这通常意味着是全局广告 SDK 容器（如全局悬浮球、全局底部 Banner）。 |
| 信号来源 | 深度扫描观察窗内，用户在 App 内正常切换页面时，复用 D7 的生灭事件采集，额外记录"宿主 VC 类名"维度。 |
| 正面证据 | 同指纹出现在 ≥2 个类名不同且无继承关系的 VC 上。 |
| 负面证据 | 只在 1 个页面出现过，或出现的多个页面其实是同一个 VC 的不同实例（如列表详情页模板复用），此时应降权交回 D6 判断。 |
| 取不到/异常 | 扫描覆盖页面数 <2（用户没有切换页面）→ 标记"未采集"。 |
| 建议权重 | 行为组内 0.30。 |

### 3.10 D10 文本关键词（【现有】升级）

| 项目 | 内容 |
| --- | --- |
| 现状 | 体系 A 用 `FLEXingElementPriors` 的强/中/弱三档关键词（`:174-192`）；体系 B 用自己的 `FLEXingScoutAdMarkerTexts`/`FLEXingScoutCTATexts`/`FLEXingScoutSkipTexts` 等六份词表，覆盖的文案种类其实更丰富（CTA、严格跳过词、纯符号关闭按钮）。 |
| 本方案变化 | 两份词表【合并】为统一的分级词表（强/中/弱/CTA/跳过控件文本五类，而不是只有强中弱三类），供两套场景共用，杜绝"同一句文案在两个场景得到不同判断"。合并后仍保留【现有】的多通道文本采集（`accessibilityLabel`/`attributedText`/`titleLabel`，`FLEXingGlobalAdScoutController.m` 2026-12-06 追加的能力，见该文件头注释）。 |
| 正面证据 | 命中强类/CTA类/跳过类任一。 |
| 负面证据 | 文本虽命中 ad 相关词但出现在【现有】保护名单视图子树内（见 D14）。 |
| 取不到/异常 | 文本全程为空（图片类广告无文案）→ 本维度不计分，不等于负面证据，避免"纯图片开屏广告"因为没有文字而被打低分——这是现状一个隐性风险点，需要在实现时特别注意。 |
| 建议权重 | 语义组内 0.55。 |

### 3.11 D11 SDK/类指纹证据（【现有】合并）

| 项目 | 内容 |
| --- | --- |
| 现状 | `FLEXingAdSDKPresets`（17 组 SDK 预设，含开屏加载入口方法级证据）与体系 B 的 `FLEXingScoutAdClassTokens`（类名子串词表）是两份独立名单。 |
| 本方案变化 | 以 `FLEXingAdSDKPresets` 为**唯一真源**，`FLEXingScoutAdClassTokens` 并入其中作为"类名弱证据"子集，不再独立维护。新增判断口径：命中 SDK 方法级证据（如 `BUSplashAd loadAdData` 真实被调用过）→ 强证据；仅命中类名子串 → 弱证据（与 D1 的"组件类名"维度存在信号重叠，故本维度与 D1 共享"互斥取高"的合成规则，见 §4.4）。 |
| 正面证据 | SDK 方法级证据命中（`FLEXingSDKPresence.confidence` ≥ Medium，【现有】）。 |
| 负面证据 | 无。 |
| 取不到/异常 | 该 bundle 下 SDK 扫描尚未执行/缓存为空（【现有】`gFLEXingScoutIntegratedClassesCache`，`FLEXingGlobalAdScoutController.m:84-87`）→ 标记"未采集"，触发一次性惰性扫描（沿用现有缓存机制，不新增扫描逻辑）。 |
| 建议权重 | 语义组内 0.45。 |

### 3.12 D12 交互目标特征（【现有】升级，谨慎新增）

| 项目 | 内容 |
| --- | --- |
| 现状 | 体系 A 的 `interaction` 维度只看"是不是 UIControl / 有没有手势 / 尺寸是否 18~48pt"（`FLEXingElementScorer.m:94-101`），不看点击之后去了哪里。 |
| 本方案变化（风险受限） | **不新增任何主动模拟点击/探测跳转目标的行为**（与 `FLEXing_AdPriority_Design.md §12` 风险边界保持一致：合成触摸类手段只在用户显式开启的"备用跳过"场景使用，本评分维度不引入新的触达面）。本维度仅做**被动**升级：检查已存在的 `target`/`action`（`UIControl` 的 `allTargets`/`actionsForTarget:forControlEvent:`，纯 runtime 反射读取，不触发调用）指向的方法名是否命中【现有】`FLEXingScoutCloseMethodNames` 白名单或"打开外部链接/应用商店"类命名（如包含 `openURL`、`appstore`、`jump`、`landing` 的方法名子串，需新增一个只读词表）。 |
| 正面证据 | `target`/`action` 方法名命中跳转/关闭类命名。 |
| 负面证据 | `target`/`action` 指向的类是当前 App 自身的业务 VC（可用【现有】Q1 的"属于当前 App 镜像"口径复核）。 |
| 取不到/异常 | 控件未使用 `target/action` 机制（纯手势或 block-based，无法反射读取，参考【现有】`FLEXingAdSDKPresets.m:5-6` 对 block 的态度：不强行 hook）→ 标记"未采集"。 |
| 建议权重 | 交互组内 1.0（本维度即交互组唯一成员，原体系 A 的"尺寸/手势"信号并入 D3/D5，见下方"迁移说明"）。 |
| 迁移说明 | 原 `interaction` 维度里"18~48pt 小尺寸控件"信号与尺寸相关，迁移进 D3；"是否 UIControl/有手势"信号与元素组成相关，迁移进 D2。避免一个原始信号同时喂给两个新维度造成重复计分。 |

### 3.13 D13 用户决策历史与采纳率（【现有】升级）

| 项目 | 内容 |
| --- | --- |
| 现状 | 只有二元状态：曾被删除过 → -0.6；已有同类规则 → 仅作为 reason 文案，不改变分数（`FLEXingElementScorer.m:103-110`）。 |
| 本方案变化 | 【新增】按去重键累计"该指纹过去被用户确认为广告 / 确认为误判"的次数比例（复用【现有】`FLEXingRuleStore` 的 `actionHistoryPath` 删除留痕机制存储正反两类事件，而不是只记删除；具体存储结构见 §6.3）。比例越偏向"确认为广告"，加分越高；偏向"确认为误判"，减分越多；次数为 0（首次遇到）→ 中性 0.5，与现状保持一致不回退。 |
| 正面证据 | 历史采纳率 ≥0.7 且样本数 ≥2。 |
| 负面证据 | 历史采纳率 ≤0.3 且样本数 ≥2。 |
| 取不到/异常 | 样本数 <2 → 中性分，不放大单次样本的影响（防止用户一次误操作被无限放大）。 |
| 建议权重 | 历史组内 1.0（历史组唯一成员）。 |

### 3.14 D14 保护名单与业务正向特征（【现有】升级，防误杀的关键闸门）

| 项目 | 内容 |
| --- | --- |
| 现状 | `FLEXingElementPriors isProtectedView:` 精确类名 + 祖先 4 层检查（`:171-183`）；`FLEXingGlobalAdScoutController` 另有 `FLEXingScoutBusinessClassTokens` 高价值业务词表（`:322-331`）。 |
| 本方案变化 | 合并为统一保护与业务正向词表（结构同 D1 的合并方式）；新增【新增】"正常引导页/启动 Logo"的识别口径——与 D7/D9 联动：若视图只在**冷启动后的极短窗口**出现一次、此后再入同一页面不再出现、且不满足 D9 的"跨多页面复现"，则更像是"启动引导动画"而非持久广告位，本维度据此给出负面证据，与 D7/D8/D9 的综合结果做乘数修正（见 §4.4）。 |
| 正面证据（对"是广告"而言，即此处为负面） | 命中保护名单精确类/祖先类；命中业务正向词；符合"仅冷启动出现一次"模式。 |
| 负面证据（对"是广告"而言，即此处为正面） | 无——本维度只产出"不是广告"的证据，不产出"是广告"的证据，这是刻意设计（防误杀闸门不应该反向成为"找广告"的证据源）。 |
| 取不到/异常 | 无（类名读取和祖先遍历恒定可用）。 |
| 建议权重 | 作为**总分硬闸门**，不参与加权求和：命中保护名单精确类 → 总分硬性钳制 ≤15（【现有】`FLEXingElementScorer.m:118` 已有此钳制逻辑，本方案延续）；命中业务正向词但非保护类 → 总分钳制 ≤40，仍允许进入"观察"档但不允许进入"建议屏蔽"档。 |

---

## 四、总分合成与置信度分级

### 4.1 组权重

| 组 | 组内维度 | 组权重 |
| --- | --- | --- |
| A 静态结构 | D1 D2 D3 D4 D5 D6 | 0.35 |
| B 动态行为 | D7 D8 D9 | 0.30（**仅当至少一个行为维度已采集时生效**，否则按 §4.3 重新分配） |
| C 语义证据 | D10 D11 | 0.20 |
| D 交互证据 | D12 | 0.08 |
| E 历史证据 | D13 | 0.07 |

总分公式（未命中 D14 硬闸门时）：

```
总分 = 100 × [ 0.35×(结构组内权重和) + 0.30×(行为组内权重和，缺失维度不参与) + 0.20×(语义组内权重和) + 0.08×D12 + 0.07×D13 ]
```

（按文档约定不写代码，此处用算式而非伪代码表达合成关系，供后续实现时对照字段表落地。）

### 4.2 置信度分级（沿用 `FLEXing_AdPriority_Design.md §4.2` 的四档分级语义，不重复定义新分级标准）

| 总分区间 | 分档 | 允许动作 |
| --- | --- | --- |
| 0~29 | 证据不足 | 不推荐、不生成规则，仅记入探索日志 |
| 30~59 | 疑似，继续观察 | 进入【新增】探索模式，引导用户触发 D7/D8/D9 的深度扫描以补齐证据 |
| 60~79 | 较高概率 | 生成候选策略并展示，必须用户逐条确认 |
| 80~100 | 高置信度 | 进入执行安全度评估（复用【现有】`FLEXing_AdPriority_Design.md §4.3` 的 Q1~Q8 准入表，本方案不重复定义） |

### 4.3 行为组缺失时的权重再分配规则

深度扫描是用户主动触发的可选步骤（见 D7 采集时机说明），多数情况下用户第一次打开"全局广告智能探索"时还没做过页面切换观察。此时：

| 情况 | 处理 |
| --- | --- |
| D7/D8/D9 全部未采集 | 行为组权重 0.30 按比例重新分配给结构组（0.35→0.50）与语义组（0.20→0.30），交互与历史组权重不变；UI 上明确提示"当前判断未包含页面切换行为证据，建议进行一次深度扫描以提升准确率" |
| D7/D8/D9 部分采集 | 仅用已采集维度的权重小计，归一化到 0.30 这个组权重份额内，未采集维度不参与、不计为 0 分 |
| D7/D8/D9 全部采集 | 按 §3.7~§3.9 的组内权重（0.40/0.30/0.30）正常计算 |

此规则直接对应 `FLEXing_AdPriority_Design.md §4.2` 末尾"任一证据采集异常（视图已释放、window 为 nil、KVC 抛异常、类表读取失败）按'该条证据缺失'处理，不阻断整体流程，不抛异常"的既有原则，本方案把它从"单条证据异常"扩展到"整组证据缺失"的场景。

### 4.4 证据乘数修正（处理维度间的信号重叠与冲突）

| 冲突/重叠场景 | 处理规则 |
| --- | --- |
| D1（类名）与 D11（SDK指纹）同时命中同一来源信号（如类名本身就是 SDK 预设里的类） | 互斥取高：只按较高的那个维度计分，避免同一个证据在两个维度里被重复加权放大 |
| D6（兄弟关系：独一份）与 D9（跨页面复现：命中） | 乘数增强：两者同时命中时，D9 的权重在行为组内额外上浮 10 个百分点（从 0.30 升到 0.33，相应从 D8 等比例扣减），因为"页面内独一份 + 跨页面反复出现同款"是复合强信号 |
| D14（命中"仅冷启动出现一次"模式）与 D7/D9 任一命中"跨多页面复现" | 矛盾时以 D7/D9 的实测跨页面证据为准，D14 的"仅一次"假设被推翻，不钳制总分，但在 UI 的 reason 列表里同时展示两条矛盾证据供用户判断（与现有方案"证据冲突不做静默取舍，写明冲突"的原则一致） |
| D2（内部元素）命中"WKWebView 单子节点"但 D10/D11 均未命中任何广告语义/SDK 证据 | 该条 WKWebView 证据单独降权 50%，因为正常业务页面大量使用 WebView，单凭"有个 WebView"不足以判断为广告 |

---

## 五、与现有代码的衔接点清单（不含实现，仅接口/职责）

| 现有文件 | 本方案要求的接通/调整 | 理由 |
| --- | --- | --- |
| `Patches/FLEXingElementScorer.h/.m` | 【接通】调用 `FLEXingOcclusionAnalyzer analyzeSiblingsForView:` 补齐 D6；维度集合从 5 个扩展为 §二 所列 14 个；`dimensionScores` 的 key 常量需要新增但**不删除**现有 5 个 key（向后兼容已读取这些 key 的 UI 代码） | 承接 D1/D2/D3/D5/D6/D12/D13/D14 |
| `Patches/FLEXingElementPriors.h/.m` | 【接通】与体系 B 的词表合并为统一来源，供 `FLEXingGlobalAdScoutController` 调用而非各自维护 | 解决 P1/P7 |
| `Patches/FLEXingGlobalAdScoutController.h/.m` | 【接通】改为调用统一后的 `FLEXingElementScorer`/`FLEXingElementPriors`，删除重复词表（只保留该文件场景特有的"跳过控件定位"逻辑，不重复维护"是否广告"的判断词表） | 解决 P1 |
| `Patches/FLEXingOcclusionAnalyzer.h/.m` | 【不改动】接口已够用，直接复用 | D6/D5 |
| `Patches/FLEXingAdSDKPresets.h/.m` | 【不改动】作为 D11 的唯一真源，不新增字段 | D11 |
| `Patches/FLEXingRuleStore.h/.m` | 【接通】`actionHistoryPath` 机制从"只记删除"扩展为"记删除+记确认采纳"两类事件（字段层面新增，不改变现有 `deleted` 事件的写入格式，向后兼容读取） | D13 |
| `Patches/FLEXingLaunchLifecycleAnalyzer.h/.m`（【现有】规划中，`FLEXing_AdPriority_Design.md §7.1`） | 【接通】其"低频行为采样"的设计思路复用到 D7/D8/D9 的深度扫描窗口，不重复发明一套采样机制 | D7/D8/D9 |
| `Patches/FLEXingFeedStructureAnalyzer.h/.m`（【现有】规划中） | 【接通】其"数据源关联"能力作为 D2"内部元素"里判断"是否挂着数据模型"的辅助信号 | D2 |

---

## 六、新增标识符登记（供后续实现批次直接引用，本阶段仅登记名称与职责，不写实现）

### 6.1 枚举/常量

| 名称 | 用途 |
| --- | --- |
| `FLEXingElementScoreDimensionComposition` | D2 内部元素组成维度 key |
| `FLEXingElementScoreDimensionWindowLevel` | D4 上层级维度 key |
| `FLEXingElementScoreDimensionSubtreeShape` | D5 下层级规模异常维度 key |
| `FLEXingElementScoreDimensionSiblingRecurrence` | D6 升级后的兄弟/重复实例维度 key |
| `FLEXingElementScoreDimensionNavigationPersistence` | D7 页面切换后反应维度 key |
| `FLEXingElementScoreDimensionLifecycleTiming` | D8 生命周期时序维度 key |
| `FLEXingElementScoreDimensionCrossPageRecurrence` | D9 跨页面位置复现维度 key |
| `FLEXingAdClassFingerprints` | D1/D11 合并后的统一类名/SDK 词表 |
| `FLEXingAdTemplateComposition` | D2 的"配方"登记表结构 |
| `FLEXingAdStandardSizeTable` | D3 的标准广告位尺寸表 |

### 6.2 对象/结构

| 名称 | 职责 |
| --- | --- |
| `FLEXingAdTemplateComposition` | 登记已知广告模板的子视图组成"配方"（§3.2），字段：配方名、子视图类型序列、关闭按钮位置约束、证据等级 |
| `FLEXingNavigationObservationSession` | D7/D8/D9 共用的深度扫描观察窗会话对象，字段：开始时间、超时时长、已观察到的宿主 VC 集合、按去重键记录的生灭事件序列 |
| `FLEXingAdOutcomeHistoryRecord` | D13 的历史事件记录（区别于现有仅记删除的 `deleted` 事件），字段：去重键、事件类型（确认广告/确认误判）、时间戳 |

### 6.3 存储扩展

| 项 | 规格 |
| --- | --- |
| 历史事件存储位置 | 复用【现有】`FLEXingRuleStore` 的 action-history 文件机制（`FLEXing_AdPriority_Design.md §7.4` 已规划的案例库路径生成逻辑同源复用），新增事件类型字段，不新建文件、不改变现有 `deleted` 事件的 schema |
| 配方登记表存储位置 | 随 App 内置资源分发（类似【现有】`FLEXingAdSDKPresets` 的预设表性质），不随用户数据同步，更新需要走版本发布，不做远程下发（符合"不引入在线实时决策"的约束） |

---

## 七、分批落地建议（衔接现有"4 批次"节奏，作为其延伸批次）

`FLEXing_AdPriority_Design.md §11` 已规划批次 0~3。本方案的工作量建议作为**批次 4**，在前述批次完成策略优先级链骨架后再启动，原因：D7/D8/D9 的深度扫描依赖 `FLEXingLaunchLifecycleAnalyzer`（批次 2 产出）和 `FLEXingFeedStructureAnalyzer`（批次 1 产出）已经落地，提前做会出现接口空转。

| 批次 | 主题 | 涉及维度 | 验收用例要点 |
| --- | --- | --- | --- |
| 批次 4a | 词表与结构维度合并（不改变任何现有判断结果，纯重构） | D1 D11 词表合并、D6 接通 `FLEXingOcclusionAnalyzer` | 合并前后对同一组测试视图的判断结果一致，仅内部实现路径变化；现有 UI 读取的 5 个 dimension key 仍可读到值 |
| 批次 4b | 新增静态结构维度 | D2 D3 升级 D4 D5 | 对已知广告模板样例（配方1~4）能命中 D2；标准尺寸广告位命中 D3 新增判据；独立广告窗口样例命中 D4 |
| 批次 4c | 深度扫描与行为维度 | D7 D8 D9 | 用户触发深度扫描后，跨页面切换 2 次以上，能在报告里看到"该指纹出现于 N 个页面"的统计；扫描全程主线程无长时间阻塞（沿用现有性能预算） |
| 批次 4d | 历史采纳率与防误杀闸门 | D13 D14 升级 | 连续 2 次确认同一指纹为广告后，第 3 次遇到同指纹总分明显上浮；保护名单命中时总分硬钳制生效不受其他维度影响 |

每批次验收标准与现有方案保持一致：构造包（roothide + rootless）通过、目标 App 重启后规则生效、`FLEXingLaunchGuard` 未进入 SafeMode、`FLEXingHitReporter` 命中数正常上报。

---

## 八、风险与边界（新增维度特有的风险，不重复 `FLEXing_AdPriority_Design.md §12` 已覆盖的通用风险）

| 风险 | 边界与对策 |
| --- | --- |
| D7/D8/D9 深度扫描窗口被误用成常驻监听 | 严格限定观察窗必须由用户在"全局广告智能探索"页面手动触发，有明确超时（建议 30~60 秒可配置），超时后立即解除所有临时 hook，不留常驻监听——与【现有】`FLEXingScoutArmLaunchSkipHooks`/`FLEXingScoutDisarmLaunchSkipHooks` 的"10 秒窗口即装即卸"思路保持一致（`FLEXingGlobalAdScoutController.h:17-20`） |
| D2 的"WKWebView 单子节点"配方误伤正常业务 WebView 页 | 已在 §4.4 的乘数修正里降权处理，且该配方单独命中时不触发任何自动动作，只贡献观察档分数 |
| D9 跨页面复现统计把"同一 VC 类的不同实例"误判为"不同页面" | D9 的判据明确要求"类名不同且无继承关系"，同类不同实例的情况交还给 D6 处理，两者判据互斥，不重复计分 |
| D13 历史采纳率被单次误操作放大 | §3.13 已限定样本数 <2 时不放大，必须累计 ≥2 次确认才生效 |
| D4 把系统级弹出层（如系统分享面板、输入法）误判为广告窗口 | D4 的正面证据必须与 D1/D2/D10/D11 任一同时成立才计入总分（即 D4 不单独成立就给出高分），纯"windowLevel 高"不足以构成证据，须在实现阶段把这条"必须联合判断"写进校验分支，不得单独放行 |
| 词表合并（D1/D11）造成一次性大范围判断结果变化 | 批次 4a 明确要求"合并前后判断结果一致"作为验收用例，先重构再扩展，避免把"消除重复代码"和"引入新判断逻辑"混在一次改动里 |

---

## 九、与 `FLEXing_AdPriority_Design.md` 的关系说明

本文档是该方案在"识别置信度"这一个指标内部的**展开细化**，不替代、不冲突：

- `FLEXing_AdPriority_Design.md §4.1` 定义了"识别置信度 `detectionConfidence`"与"执行安全度 `executionSafety`"两个独立指标的决策铁律——本文档只展开**识别置信度**这一侧的计算方法，执行安全度仍按原方案 §4.3 的 Q1~Q8 准入表执行，本文档不重复定义、不做任何修改。
- `FLEXing_AdPriority_Design.md §4.2` 的证据分级（E1 强~E4 负面）是对"证据来源种类"的分级；本文档的 D1~D14 是对"从哪个角度采集证据"的维度划分，二者是正交的两个轴——每个维度采到的具体证据，仍按原方案的 E1~E4 分级规则归类，本文档不新建分级标准。
- 本文档§ 四的总分合成公式是对 `FLEXingElementScorer.m:118-121`（现有 5 维求和公式）的**替代升级**，升级后仍保持"总分 0~100、保护名单硬钳制 15、总分→分档→分档→允许动作"的既有结构，不改变下游读取总分的 UI 契约。

---

## 十、可行性核验（2026-12-07，逐行对照当前工作树）

本章是「先确定可行性」的交付物：把本文的所有前提、引用行号、依赖文件与项目硬约束逐条实测，
再给出每个维度能否落地的判定。**初核结论：方案方向成立，但按当时自设的「不新增入口 / 模块 /
观察窗 / 存储事件」约束不能全量落地。**

> **2026-12-07 11:42 修订**：用户明确解禁上述限制，并纠正「下游阈值完全可以随新分数重新
> 校准，这属于优化而非破坏功能」。唯一红线是 **功能有效 + 不破坏原有功能**，没有其它红线。
> 因此本章 §10.2 的第 1、3、4 条约束、§10.3 的「不可行 / 降级」判定、§10.4 的三条硬阻塞
> **全部作废**，仅保留作为决策过程记录。全量落地结论与实现映射见 **§十二**。

### 10.1 事实核对：本文与当前代码的偏差

| # | 本文表述 | 实测结果 | 影响 |
| --- | --- | --- | --- |
| F1 | 封面「适用基线 `FLEXing_AdPriority_Design.md`（2026-12-05）」，全文 §4.2 / §4.3 / §7 / §9 反复引用其条款 | **该文件在当前工作树与 git 历史中均不存在**（全库检索无匹配）。但其代码产物已在：`FLEXingAdCandidate / FLEXingAdClassifier / FLEXingStrategyPlanner / FLEXingAdVerification / FLEXingAdCaseStore` 以及两个分析器全部在 `Makefile:117-133` 编译清单内 | 母方案的 Q1~Q8 准入表、E1~E4 分级原文**无法核验**，不能作为本次实现的验收依据；只能以已落地的代码为准 |
| F2 | §7「批次 4 依赖批次 0~3，`FLEXingLaunchLifecycleAnalyzer` / `FLEXingFeedStructureAnalyzer` 尚在规划中，提前做会接口空转」 | **两个分析器已实现并被 `FLEXingGlobalAdScoutController.m` import、被 Makefile 编译**；批次 0~3 产物均已落地 | 前置依赖不是障碍，反而**提高**静态维度的可行性；§7 的排期理由需作废 |
| F3 | §1.1 `FLEXingElementScorer.m:60-121`；§1.2 词表 `:148-158` / `:204-220` / `:322-331` | 实际为 `:70-146`（五维）、词表 `:185` / `:243` / `:429`；探索控制器此后又经历多次原地升级，行数持续增长 | 行号整体偏移 +37~+107（插入代码所致），**内容描述仍然准确**，但后续引用一律改用符号名而不是行号 |
| F4 | P1「探索控制器 import 里没有 `FLEXingElementScorer.h`」 | **属实**。但补充实测：`FLEXingElementScore.totalScore` 被 4 处下游消费——`FLEXingAdClassifier.m:94/100`（`>=40` 档位）、`FLEXingRuleBridge.m:1085`、`FLEXingSmartCenterController.m:630`、`FLEXingSmartReport.m:402`（`>=60` 判关键点） | 「维度集合扩展但不改变下游契约」**不能**仅靠「保留 5 个 dimension key」保证：改总分公式会连锁改变智能识别中心、规则草稿与报告节点的行为 |
| F5 | §5「`FLEXingRuleStore.actionHistoryPath` 从只记 deleted 扩展为记两类事件」 | 属实：`FLEXingRuleStore.m:1280` 只有 `kFLEXingHistoryEventDeleted`；`_loadHistoryRecordsFromNewestCandidate` 只读 mtime 最新的候选文件，`historyIndexCache` 按 mtime 失效 | 扩成双事件要同时改写入格式、缓存索引与多容器读取；叠加「注入进程写不了共享 Preferences」的既有铁律，D13 成本远高于本文估计 |
| F6 | §6 登记的 5 个新标识符（`FLEXingElementScoreDimensionComposition` / `FLEXingNavigationObservationSession` / `FLEXingAdTemplateComposition` / `FLEXingAdStandardSizeTable` / `FLEXingAdClassFingerprints`） | 全库检索 **0 命中**，确属未实现 | 登记有效，但按下述约束不能新建文件来承载 |

### 10.2 项目硬约束（初核时抄录，部分已由用户解禁）

> **状态**：第 1、3、4 条已于 2026-12-07 11:42 由用户解禁，见 §十二。第 2、5、6 条属于
> 「不破坏原有功能 / 已验证的崩溃防护」，继续保留。

这些约束在初核当时的优先级高于本设计方案：

1. **全局广告探索只做原地优化**：不新增入口、页面、模块、源文件；不改 `Makefile`，不改规则 schema。文件头已明确声明并多次复核。
2. **清单准入铁律**：只收 `tier >= Recommend`（≥80）、非冲突、非 Temporary/DataLayerOnly 的项；默认全勾选、清扫即落盘；**撤销功能已移除**，不得加回。
3. **性能铁律**：分批让出主线程（16ms 一帧）、硬预算（`kScoutMaxViews / TreeBatch / MaxCandidates / EvaluateBatch / TextBudget / Timeout`）、不常驻定时器、不全局高频扫描。
4. **存储铁律**：注入进程只写本进程容器 `Library/Preferences/`，管理 App 扫全部容器读取；绝不 read-modify-write 共享 plist。
5. **信息流铁律**：绝不对可复用 Cell 本身写 `hidden/alpha/userInteractionEnabled`，只坍陷 `contentView`。
6. **WKWebView 红线**：启动 3 秒内绝不对任何 WKWebView 调 `evaluateJavaScript:`（已验证的信号级崩溃）。

### 10.3 逐维度可行性判定

| 维度 | 判定 | 依据 / 落地方式 |
| --- | --- | --- |
| D1 组件类名与祖先签名 | **可行** | 祖先链 4 层复用 `FLEXingElementPriors isSuspiciousClassName:` + `FLEXingAdSDKPresets sdkNameForClassName:`，原地静态函数 |
| D2 内部元素组成指纹 | **可行** | 合并进现有 `FLEXingScoutInspectSubtree` 的单次 DFS（深度 ≤2 采样），不新增遍历 |
| D3 标准广告位尺寸 | **可行** | ±4pt 尺寸表 + 系统控件高度降权，两者互斥取高；`window == nil` 走中性分 |
| D4 窗口/呈现层级 | **可行（受限）** | 按 §8 要求必须联合 D1/D2/D10/D11 任一命中才加分；纯 windowLevel 高不放行 |
| D5 子树深度/规模 | **可行** | 已有 `subtreeNodeCount`，补最大深度即可 |
| D6 兄弟关系 | **可行** | `FLEXingOcclusionAnalyzer analyzeSiblingsForView:` 已在 Makefile 内，直接 import 接通 |
| D7 页面切换持续性 | **不可行** | 需新增「深度扫描」入口 + 30~60 秒观察窗 + 临时 hook，与 10.2 第 1、3 条直接冲突 |
| D8 生命周期时序 | **部分可行** | 倒计时文本已有；「数字递减 / 自动消失」必须依赖 D7 的观察窗 → 时序部分延后，不造伪证据 |
| D9 跨页面位置复现 | **降级可行** | 只做「同帧内同一类名出现在 ≥2 个不同宿主 VC 分支」的**弱证据**，明确标注它不等于跨页面复现，且不能单独推到 Recommend |
| D10 文本关键词 | **可行（不删旧表）** | 删除 `FLEXingScout*Texts` 六份词表会一次性改变所有既有判断结果；改为把 `FLEXingElementPriors keywordScoreForText:` 作为补充证据源 |
| D11 SDK/类指纹 | **可行** | `FLEXingAdSDKPresets` 已是唯一真源（`sdkNameForClassName:` 探索侧已在用），补「互斥取高」规则即可 |
| D12 交互目标 | **可行** | `allTargets` / `actionsForTarget:forControlEvent:` 纯只读反射，不模拟点击、不新增触发面 |
| D13 采纳率 | **不可行** | 需要「确认广告 / 确认误判」双向反馈入口与历史事件类型；撤销已移除、现只有 `deleted` 单类事件，采不到正样本 → 降级为只读历史，不落盘新事件 |
| D14 保护/业务闸门 | **可行** | 硬钳制 ≤15 / ≤40 + 准入硬闸门；正是本轮防误杀最需要的一维 |

### 10.4 三条硬阻塞与折中

| 阻塞 | 原文要求 | 冲突 | 折中 |
| --- | --- | --- | --- |
| B1 | §6 新增 3 个对象 + 统一词表对象 + 新 dimension key | 新增模块/源文件 + Makefile | 全部落在 `FLEXingGlobalAdScoutController.m` 的静态函数与 `FLEXingScoutProfile` 字段里，**零新增文件**；`FLEXingElementScorer` 的 5 个 key 与总分公式**不动** |
| B2 | §4.1 用 14 维组权重公式**替代**现有总分公式 | 改 `FLEXingElementScorer` 总分会连锁改变 4 处下游阈值语义；探索侧改公式会让既有 80/60 分档整体漂移 | 保留探索侧既有正向打分与分档阈值，新维度只贡献**有限补分 + 负面扣分 + 硬钳制**；所有补分要求「已有基础证据」或明确联合判据 |
| B3 | D7/D8/D9 深度扫描窗口 + D13 双事件历史 | 新增入口 / 临时常驻观察 / 新存储事件类型 | D9 做同帧弱近似，D7/D8 时序与 D13 显式标注**未实现**；需用户明确解禁「新增入口 + 观察窗 + 历史写入」后才能排期 |

**初核结论（已作废）**：把「一次性 14 维评分体系重构」调整为「**批次 4a′：原地多维证据增强**」，
范围 = D1~D6 + D10~D12 + D14（D9 弱近似）。
这个范围与用户「精准度」诉求直接对应，且满足当时自设的约束。

> **现行结论**：用户解禁后已按原方案全量落地，见 §十二。上表三条阻塞分别由
> 「新增 `FLEXingAdEvidenceModel` 模块 + 改 Makefile」、「totalScore 换 14 维公式 +
> 下游阈值重新校准」、「深度扫描观察窗 + 双事件历史」逐条解除。

---

## 十一、已落地实现映射（批次 4a′，2026-12-07）

批次 4a′ 的全部改动只在 `Patches/FLEXingGlobalAdScoutController.m` 一个文件内，未新增入口 / 页面 /
模块 / 源文件，未改 `Makefile`、规则 schema、Tweak.xm 与 FLEX 补丁链（同批次另有独立的
「视图树选中高亮修复」改动落在 FLEX 子模块与其文本补丁里，不属于本方案范围）。

| 维度 | 实现标识符 | 落地要点 |
| --- | --- | --- |
| D1 | `FLEXingScoutAncestorHasAdSignal`、`ancestorAdSignal` | 祖先 4 层，系统类前缀跳过；**候选筛选阶段就把仅有祖先证据的容器纳入深挖**（否则评估阶段根本走不到这些视图），粗排 +8；与 `sdkName` 互斥取高，不重复计分 |
| D2 | `templateLargeImageBadge` / `templateCountdownClose` / `templateSingleWebView` / `templateBareImageSlot` | 合并进 `FLEXingScoutInspectSubtree` 的同一次 DFS；强配方需大图+角标或倒计时+右上关闭；单 WebView 配方在无语义/SDK 证据时按 §4.4 降权 50% |
| D3 | `FLEXingScoutIsStandardAdSlot`、`FLEXingScoutIsSystemUIHeight`、`standardAdSlot` / `systemUIHeight` | 320×50 / 300×250 / 320×480 / 全屏，±4pt；导航栏 44/88、TabBar 49/83 等高度降权，与标准位互斥 |
| D4 | `independentWindowEvidence` | 独立/高层级窗口仅在 D1/D2/D10/D11 任一命中时补分，对应 §8 的「必须联合判断」 |
| D5 | `subtreeMaxDepth` / `shallowWideSubtree` / `deepSubtree` / `inProtectedScroll` | 浅宽（≤3 层且 ≤12 节点）加分；仅当「节点 ≥30 **且**含多条正文」才降权（纯广告素材节点多不误拒）；滚动/列表容器内不加 Shape 分 |
| D6 | `sameClassSiblings` | 接通 `FLEXingOcclusionAnalyzer analyzeSiblingsForView:`，同类兄弟 ≥3 且名称证据弱时降权；与既有 `genericContainer` 去重不重复扣分 |
| D9（弱） | `hostVCClassName`、`scanClassHostVCs`、`crossHostRecurrence` | 同帧 ≥2 个不同宿主 VC 分支才 +5，文案明确写「同帧」，不冒充跨页面证据 |
| D10 / D11 | `ancestorAdSignal` + 既有 `sdkName` / `strongTextHits` | 统一证据源取高，旧词表不删，既有判断结果不漂移 |
| D12 | `FLEXingScoutControlHasJumpOrCloseAction`、`jumpOrCloseAction` | 只读 `allTargets` / `actionsForTarget:forControlEvent:`，命中 openURL / appstore / landing / close / skip 等方法名；`UIControl` 未用 target-action 时记「未采集」不计分 |
| D14 | `businessPositive`、`FLEXingScoutProtectedClamp=15` / `FLEXingScoutBusinessClamp=40` | 保护名单硬钳制 15、业务正向词硬钳制 40（SDK 明确命中时豁免），并写进 `FLEXingScoutProfileAdmits` 准入闸门 |

### 11.1 性能与稳定性边界

- 新证据采集**不新增整树遍历**：几何 / 窗口 / 业务正向词在 `_lightProfileForView:` 里顺带算；内部元素配方与子树形态复用既有 `FLEXingScoutInspectSubtree` 的同一次 DFS，仍受 `kScoutTextNodesPerView` / `kScoutTextBudget` / `kScoutTextDepth` 三重预算约束；祖先链、宿主 VC、兄弟关系只在 ≤`kScoutMaxCandidates` 个候选上计算，其中祖先链按「4 层类名签名」缓存（`scanAncestorSignalCache`），避免单帧同步的候选筛选里对同一父容器下的子视图重复做类名分词而重现 ads 卡顿。
- 所有反射读取（target-action、nextResponder、祖先类名）只读、不触发方法调用、不 `object_getIvar` 解引用任意 ivar。
- 补分全部有限且要求联合判据；**既有正向打分、80/60 分档、动作决策、清扫与规则生成路径一律不变**，新维度只做「加分要证据、减分不手软、硬闸门不放行」。

### 11.2 批次 4a′ 当时的未实现清单（已在 §十二 全量补齐）

以下 5 项在 4a′ 时确实未实现，**2026-12-07 用户解禁后已全部落地**，不得再视为未完成：

- D7 / D8 的页面切换观察窗与倒计时递减、自动消失时序；D9 的真实跨页面复现统计。
- D13 的采纳率与 `FLEXingRuleStore` 双事件历史。
- §4.1 的组权重总分公式、§4.3 的权重再分配、§6 的三个新对象与 `FLEXingAdClassFingerprints` 统一词表对象。
- `FLEXingElementScorer` 的 14 维改造与 dimension key 的扩展。
- 原「前置条件是用户明确解禁 10.2 第 1、3、4 条」——该前置条件已满足。

### 11.3 验收

本机无 Theos / iOS SDK，编译与真机验证仍走 CI + 真机。静态验收：改动文件括号平衡、
`@interface/@implementation/@end` 配对、新增符号定义先于引用、跨文件依赖存在、`git diff --check`、
FLEX 补丁链在干净 HEAD 可依次应用。行为验收按 §7 原有四项（构造包、重启后规则生效、
未进 SafeMode、命中上报正常）外加本轮重点用例：**NBContainerView 这类混合容器仍不进清单**，
且真开屏 / 独立窗口 / 标准 Banner 的命中率不得因新增负面闸门而下降。

---

*原设计基于当时工作树逐行核对生成；§十为 2026-12-07 的可行性实测修订，§十一为初核范围内的
落地登记，§十二为用户解禁后的全量落地登记。后续批次以 §十二 的现状为准。*

---

## 十二、解禁后全量落地（批次 4b，2026-12-07 11:42 起）

### 12.1 前提变更

| 项 | 初核（§十） | 用户裁定 |
| --- | --- | --- |
| 新增入口 / 页面 / 模块 / 源文件、改 Makefile | 禁 | **解禁** |
| 30~60 秒观察窗、临时采样链 | 禁 | **解禁** |
| 历史双事件写入、跨容器读取 | 禁 | **解禁** |
| `totalScore` 换 14 维公式后改动 4 处下游阈值 | 判为「破坏原功能」 | **纠正**：阈值跟着重新校准是优化，不是破坏；下游按新分档重定即可 |
| 唯一红线 | — | **功能有效 + 不破坏原有功能，没有其它红线** |

据此，§4.1 组权重公式、§4.3 权重再分配、§4.4 乘数修正、§6 全部新增标识符、D7/D8/D9/D13
不再是「延后项」，全部在本批次落地。

### 12.2 新增模块：`Patches/FLEXingAdEvidenceModel.h/.m`

已加入 `Makefile` 的 `$(TWEAK_NAME)_FILES`（`FLEXingManager_FILES` 不需要：管理 App 只用到
`FLEXingRuleStore` 自包含的 `FLEXingRuleOutcomeSummary`，不反向依赖模型层）。

| §6 登记名 | 落地形态 | 说明 |
| --- | --- | --- |
| `FLEXingAdClassFingerprints` | 类 + 来源位掩码 `Priors / SDK / Scout` | 唯一真源。Scout 的 `FLEXingScoutAdClassTokens()` 已改为调用 `tokensForSource:Scout`，旧表逐项迁入且内容一致（P7 解决）；SDK 侧现场汇总 `FLEXingAdSDKPresets allPresets`，不复制 17 组名单；按掩码缓存，默认查询等价既有行为 |
| `FLEXingAdTemplateComposition` | 类 + `builtinTemplates` | 4 个内置配方：大图+角标、倒计时+右上关闭、单 WebView、纯图片标准位；强/中证据分级 |
| `FLEXingAdStandardSizeTable` | 类 | 320×50 / 300×250 / 320×480 / 通栏 / 全屏 / 半屏，±4pt；系统 UI 高度表互斥降权 |
| `FLEXingNavigationObservationSession` | 类 | 45 秒有界观察窗、`dispatch_after` 采样链（0.5s、≤120 轮），不挂 NSTimer、不 swizzle、超时或关闭页面即 `stop` |
| `FLEXingAdOutcomeHistoryRecord` / `FLEXingAdOutcomeSummary` | 类 | §6 登记的事件记录与采纳率摘要结构 |
| 8 个新 dimension key | 常量 | D2 / D4 / D5 / D6 / D7 / D8 / D9 / D11；与旧 5 个 key 合计 13 个加权维度，D14 为硬闸门不参与求和 |
| `FLEXingAdDimensionEvidence` | 组权重合成器 | 实现 §4.1 公式、§4.3 全组缺失时权重再分配（归一到 1.0，修正原文 0.50+0.30+0.08+0.07=0.95 的不闭合）、§4.4 四条乘数修正、D14 硬钳制 ≤15 / ≤40 |

### 12.3 `totalScore` 换公式与下游阈值重校准（用户 11:42 纠正项）

`FLEXingElementScorer.totalScore` **不再使用旧五维求和**，改由 `FLEXingAdDimensionEvidence
synthesizedScore` 产出（0~100）。用户明确指出「下游重新调整阈值也可以用」，因此没有做并行双分数，
而是把四处下游按 §4.2 新分档统一重新校准：

| 下游 | 旧 | 新 | 语义 |
| --- | --- | --- | --- |
| `FLEXingAdClassifier.m` 弱证据门槛 | `>= 40` | `FLEXingAdScoreThresholdSuspect`（30） | 非「证据不足」即补一条弱证据 |
| `FLEXingSmartReport.m` 关键点 | `>= 60` | `FLEXingAdScoreThresholdKeyPoint`（60） | 对齐「60~79 较高概率」起点 |
| `FLEXingRuleBridge.m` 选中元素评分 | 显示裸分数 | 显示「14 维组权重」+ 行为证据标记 | 展示层 |
| `FLEXingSmartCenterController.m` | 「五维评分」 | 「14 维组权重」+ 行为证据标记 | 展示层 |

阈值集中为 `FLEXingAdScoreThresholdSuspect / KeyPoint / Recommend`（30 / 60 / 80）三个常量，
避免魔数再次漂移。`dimensionScores` 的**旧 5 个 key 算法与取值原样保留**（UI 兼容读取），
新增 `multiDimensionScores`（13 项）、`multiDimensionReasons`、`behaviorEvidenceCollected`。

### 12.4 D7 / D8 / D9：真观察窗，不再是同帧弱近似

- 探索页右上新增「深度扫描」按钮，并与「备用跳过」一起进 `_startScan` 的
  `rightBarButtonItems`（沿用既有铁律：单独设会被整体覆盖）。
- 观察窗按指纹（类名 + 相对位置档 + 尺寸档）采集：宿主 VC 类集合、生灭事件、
  「消失后重新出现」重载模式、倒计时数字递减、短时自动消失。单轮 ≤400 视图、
  深度 ≤8、文本节点 ≤120；总轮数 ≤120。
- 只有观察窗覆盖到 **≥2 个不同宿主 VC** 才算「已采集」；用户没切页面时整组记未采集，
  由 §4.3 重分配权重，**绝不把「没切页面」当成负面证据**。
- 观察完成自动重扫一次，`_applyDynamicEvidenceToProfile:` 把 D7/D8/D9 与 D13 叠加到探索侧
  评分（有限补分 / 弱降权 / 重算分档），**不改动作决策、不放宽准入闸门、D14 硬闸门最后重新钳制**。
- 页面关闭、手势下滑关闭、用户点「停止观察」都会立即 `stop`，采样链断开，不留常驻监听。

### 12.5 D13：双事件历史与采纳率

- `FLEXingRuleStore` 新增独立 `com.roothide.flexpatch.outcome-history.json`，事件类型
  `ConfirmAd` / `ConfirmFalsePositive`；`deleted` 单类事件的写入格式与 `wasEverDeletedForDeduplicationKey`
  **完全不变**。
- 存储遵守铁律：注入进程只写本进程容器、绝不 read-modify-write 共享 plist；管理 App 读取时
  扫描 `outcomeHistoryPathCandidates` + 全部容器镜像合并统计（复用 `applicationContainerRulePaths`
  的 LSApplicationWorkspace 枚举，60 秒缓存）。
- 正样本来自「用户点清扫」（`recordOutcomesForDeduplicationKeys:` 批量一次落盘），
  负样本来自「用户在管理 App 删除规则」（`recordDeletionsForRules:` 顺带批量写入）。
- 采纳率样本 **<2 固定 0.5 中性**，≥2 才参与评分，±8 分封顶，防止单次误操作被放大。
- 索引按所有候选文件最大 mtime 失效，并在扫描批次内做 1 秒节流，避免几百个候选各自
  stat 全部容器路径重现 ads 卡顿。

### 12.6 UI 可见性

- 页头：观察窗实时进度、完成摘要（轮数 / 宿主页面数 / 指纹数 / 跨页面复现 / 重载 / 时序）、
  「行为证据已介入 N 项」、未采集时的一键引导。
- 分组详情：新增「14 维组权重评分 XX / 100（含 / 未含行为证据）」，按类名缓存避免滚动重算。
- 清扫确认框：明示「本次清扫会记入采纳样本，删除规则自动记为误判样本」。

### 12.7 本批次改动文件

| 文件 | 变更 |
| --- | --- |
| `Patches/FLEXingAdEvidenceModel.h/.m` | 新增（§6 全部标识符 + 组权重合成器 + 观察窗） |
| `Makefile` | tweak 编译清单新增 1 行 |
| `Patches/FLEXingElementScorer.h/.m` | 13 维主评分、新 API、D2/D4/D5/D6/D11 采集、采纳率接入 |
| `Patches/FLEXingRuleStore.h/.m` | 双事件历史、采纳率、容器合并读取、批量写入 |
| `Patches/FLEXingGlobalAdScoutController.m` | 深度扫描入口、观察窗、动态证据、采纳反馈、14 维展示、统一词表接入 |
| `Patches/FLEXingAdClassifier.m` / `FLEXingSmartReport.m` / `FLEXingSmartCenterController.m` / `FLEXingRuleBridge.m` | 阈值重校准与文案 |
| `FLEXing_GlobalAdScout_ScoringUpgrade_Design.md` | §十/§十一 结论修订 + 本章 |

### 12.8 验收

静态验收已通过：11 个 `.m` 括号 / `@try-@catch` / `@interface-@implementation-@end` 全平衡，
新增静态函数定义均先于调用，跨文件 API 声明齐全，`git diff --check` 通过，三个 FLEX 补丁在
导出的干净 HEAD 上依次 `git apply` 全 PASS。

本机无 Theos / iOS SDK，**仍需 CI 编译 + 真机验证**。真机重点：
1. 打开 ads → 点「深度扫描」→ 在 App 内切换 ≥2 个页面 → 45 秒后自动重扫，页头能看到
   「覆盖 N 个宿主页面 / 行为证据已介入 M 项」，且主线程不卡；
2. 连续 2 次清扫同一指纹后，第 3 次扫描该指纹分数明显上浮；在管理 App 删除规则后分数回落；
3. NBContainerView 这类混合容器仍不进清单（4a′ 的精准度成果不得回退）；
4. 智能识别中心 / 元素地图 / 报告节点在新分档阈值下仍能正常显示与生成候选，无空白或异常；
5. 关闭探索页后观察窗立即解除，无残留后台采样。
