# ads 全自动「重启—验证」闭环设计（反事实探针）

> 对象：Flex_4 / FlexPatch 注入侧（ads 全局广告探索 + 开屏处理链路）
> 日期：2026-12-13　状态：设计（未改代码）
> 前序文档：`docs/FLEXing_AdScout_Precision_Analysis_20261213.md`（识别过广的病因 R1~R7）
> 关联既有实现：`FLEXingLaunchAdTerminator`、`FLEXingForwardEngine`、`FLEXingRuleModel`、
> `FLEXingAdCaseStore`、`FLEXingAdEvidenceModel`、`FLEXingGlobalAdScoutController`

---

## 1. 结论先说

**方向对，而且是当前唯一能真正解决「识别太广」的解法，但机制不是「重启刷数据」，而是「反事实验证」。**

你的直觉可以精确重述为一句话：

> 广告是否消失，不由"这个元素像不像广告"推断，而由"只改这一个点，广告是否真的没了"测定。

这是个判定口径的切换：从**归纳（打分）**切到**实验（干预）**。它天然免疫上一份报告里的 R1~R5（按类名聚合、子树证据上翻、父子重复成立、加法评分虚高、hidden/离屏混入）——因为无论评分器把多少个类算成 90 分，实验只会认一行：改了它，广告结束了没有。

但要做成，必须先解决三个判定问题（§4），否则"全自动"只会把误判从"几十条建议"变成"几十次重启 + 一堆假成功"。

**已具备 / 缺失**（已逐项在代码中核对）：

| 能力 | 现状 | 依据 |
|---|---|---|
| 参数级干预（bool→NO、倒计时→0、方法返回 NO） | **已具备** | `FLEXingRuleActionFinishCountdown`、`FLEXingRuleActionActivateControl`、`FLEXingRuleActionSkipAdInsertion`、`FLEXingRuleActionInvokeAdFinish`（`FLEXingRuleModel.h:38-52`）；`FLEXingForwardActionSetArgument` / `ReturnValue` / `CallOrigThenOverride`（`FLEXingForwardEngine.h:38-45`） |
| 值类型（BOOL / 整数 / 小数 / 对象 / CGRect） | **已具备** | `FLEXingRuleValueType`（`FLEXingRuleModel.h:55-68`），`argumentIndex`（`:309`） |
| 开屏「真的结束了」判据 | **已具备** | `FLEXingLaunchAdTerminatorFinishSplash` 四层降级 S0/S1/S2/S3；且已有 `FLEXingLaunchAdTerminatorMarkViewHiddenByRule` / `ViewHiddenByRule` 专门区分"被规则藏掉"与"真结束" |
| 跨进程台账（崩溃即退档） | **已具备，可直接复用形态** | `kFLEXingLATStateFile`（Library/Preferences）+ `pending` / `stable` / `armedAt` / `disabled` 四字段，`FLEXingLATMarkPending` 写 pending 后 `kFLEXingLATStableDelay` 置 stable；`FLEXingLATApplyDowngrade` 读上次未到稳定点即退档 |
| 已验证结论可持久化 | **已具备** | `FLEXingAdCase.verificationResult` / `FLEXingAdVerificationResult` / `lastVerifiedAt` / `FLEXingAdCaseStore reusableCaseForBundle:...`（同 bundle+adType+model+appVer+iosVer 才复用，不猜） |
| 广告在场评分 | 已具备（14 维） | `FLEXingAdEvidenceModel.h` 组权重合成 + 三档阈值 30/60/80 |
| **重启 / 重入能力** | **缺失** | 全项目 `LSApplicationWorkspace` 仅用于取 `dataContainerURL`（`FLEXingRuleStore.m:290`），无 `openApplicationWithBundleID`、无 `_exit(0)`、无 respring |
| **「广告意图」观测** | **缺失（且不能再走域名）** | `FLEXingNetworkAdBlocker.h` 头部明确：域名拦截已下线（installer 恒传 NO），只保留 CSS 隐藏。意图只能靠 SDK 方法调用 / 数据对象创建来记 |
| **跨冷启动探针日志** | **缺失** | 有稳定性台账，但没有"第几轮、试了哪个干预、结果如何"的账本 |

---

## 2. 为什么"参数干预"比"藏元素"更接近你要的东西

你举的两个例子值得单独强调，因为它们改变了整个问题的形状：

- `bool → NO`：`FLEXingRuleActionSkipAdInsertion` / `SetArgument(Boolean, NO)` 直接落在**调用参数**上；
- `倒计时 → 0`：`FLEXingRuleActionFinishCountdown` 直接落在**时间信号**上。

这两类改动都只有 **1 个作用点**。而"藏元素"是视图层的判定，一个开屏实例包含十几个类、几十个祖先，于是必然得出几十条建议（R1/R2/R3）。**"3 个以内"不是你运气好，而是这类广告的收尾开关本来就只有 1~3 个。**

所以自动化的目标不是"更全地收集候选"，而是**在这 1~3 个真实开关上做实验，把其余几十个高分候选全部证伪**。证伪是免费且可批量做的，验证是昂贵且必须逐个做的——这个不对称是整套设计的经济学基础（§6）。

---

## 3. 核心洞察：重启不是"测试手段"，而是"补货手段"

直觉上"每个候选都要重启一次"，成本无法接受（8 候选 = 8 次冷启动）。实际不是：

| 干预结果 | 广告状态 | 后果 |
|---|---|---|
| 干预**失败** | 广告仍在屏上 | **回滚该干预，在同一实例上继续试下一个——零重启成本** |
| 干预**成功** | 广告结束、进首页 | 实例被消耗，**此时才需要重启换新实例** |

即：**失败免费，成功消耗实例。** 需要多少次重启 ≈ 需要多少次"成功确认"，而不是候选数。

冷启动只对一类干预是硬性的：**必须在广告出现之前就生效的干预**（`shouldShowAd` 返回 NO、插入点跳过、`isAd` 置假、预加载拦截）。这类干预看不到中间态，只能"装上去 → 冷启动 → 看有没有广告"，因此每个候选确实要一次冷启动。它们应排在热探测之后，且只允许 top-3 进入（与你说的"3 个以内"一致）。

由此得到两条并行通道：

- **热通道（同实例、可逆）**：倒计时归零、激活跳过控件、`muted`/`skipEnabled` 类 bool、`dismiss` 调用 → 观察窗 600ms，失败即回滚续试。
- **冷通道（跨启动、不可逆或需前置）**：插入点跳过、返回 NO、数据层过滤 → 每候选 1 次重启，top-3 限额。

---

## 4. 三个必须先回答的判定问题

这三个问题不答清楚，"全自动"就是负收益。它们是本设计的技术核心。

### Q1 成功判据：广告"看不见" ≠ 广告"结束了"

`FLEXingLaunchAdTerminator.h` 头部已经写死了这个坑：开屏是否进首页靠的是**结束信号**（delegate 回调 / 倒计时 / dismiss block / 超时兜底），只隐藏视图时这些信号一个都不触发，表现就是「广告没了，倒计时还在走」。

因此探针的成功判据必须用 **S3 口径**，且必须复用已有的豁免标记：

- 判成功：主界面可见（首个非广告 VC 上屏）∧ 广告载体不在屏 ∧ **且广告载体没有被规则标记为 hidden**（`ViewHiddenByRule == NO`）。
- 判失败：广告载体要么可见，要么"被规则藏掉但倒计时仍在走"。
- 这样才不会被自己刚装的规则骗过去——这正是 `MarkViewHiddenByRule` 存在的理由。

### Q2 反事实：怎么区分"屏蔽成功"和"本来就没广告"

这是全自动方案唯一会致命的地方。冷启动后"没有广告"有三种完全不同的原因：

1. 干预生效了；
2. 这次本来就没拉到广告（网络/缓存/服务端）；
3. 服务端开屏频次已达上限（"每天 N 次"）。

只有第 1 种算成功。必须用**两个独立观测**做三态判定：

| 广告意图 trace | 广告在场 | 判定 | 计入 |
|---|---|---|---|
| 有（SDK 初始化 / 请求方法被调用 / 广告数据对象被创建） | 有 | 干预**无效** | 失败，回滚续试 |
| 有 | 无（≤T 秒内） | 干预**生效** | 候选成功 |
| 无 | 无 | **无供给** | 不计成功、不计失败；连续 2 次 → 挂起 24h |

关键约束（踏错就全盘皆输）：**"意图"不能用域名判断**——`FLEXingNetworkAdBlocker` 的域名拦截已下线（installer 恒传 NO、空名单），拿它当意图信号会永远得到"无意图"，把每次成功都误判成"无供给"。意图只能由以下三类信号合成，且必须在**冷启动窗口**（与 `FLEXingScoutArmLaunchSkipHooks` / `FLEXingLaunchAdTerminatorArmTimerCapture` 同一个 ~10s 窗口）内采集：

- 已知开屏 SDK 的加载/请求方法被调用（`FLEXingAdSDKPresets` 类名 + 方法名关键词：load / request / preload / show / prepare）；
- 冷启动窗口内新建的广告数据对象（`FLEXingFeedAdDataFilter` 的 `adFilterKeys` 口径：`isAd` / `adType` / `adInfo`）；
- 冷启动窗口内新建的 NSTimer（S2 已捕获的位置）且周期 ≤1s（倒计时特征）。

**这一项是三态判定的地基，必须先在真机上量到，不能靠假设。**

### Q3 因果 vs 时序：一次成功不算证据

单次"改了它就没了"可能是缓存命中、预加载失败、限频、或广告素材本就坏了。要称得上 `verified`，至少满足：

- **同一实例内**：回滚该干预 → 广告恢复（若广告尚未被消耗，可当场 A/B）；或
- **跨启动 A/B**：装该干预 2 次均无广告 ∧ 不装 1 次有广告（且意图 trace 存在），3 次一致。

不满足就只能是 `Partial`（与 `FLEXingAdVerificationResult` 既定四态对齐：NotRun / Pass / Partial / Fail / Crashed），不进晋升队列。

---

## 5. 闭环协议（状态机）

```
IDLE
 └─ 用户点「自动验证」+ 准入闸门通过 ──────────────────────────────┐
                                                                  ↓
 RECORD ── 冷启动窗口内采集：在场评分(14维) + 意图 trace + 干预候选池(≤24)
   │       落盘：probe journal {round, candidates[], oracleBefore}
   ↓
 PLAN ── 候选按先验排序，切分 热通道 / 冷通道（§6.1），冷通道 ≤3
   ↓
 PROBE_HOT ── 逐个：装干预 → 等 600ms → 三态判定 → 失败回滚续试
   │            不可逆动作先标 dirty（该实例此后只能整实例重启）
   ├─ 成功 → CONFIRM
   └─ 全败 → PROBE_COLD
                 │ 逐个（≤3）：装干预 → 重启 → 三态判定
                 ├─ 成功 → CONFIRM
                 └─ 全败 → GIVEUP（本实例记为 unsolved，保留意图 trace 供人工看）
   ↓
 CONFIRM ── 跨启动 A/B（最多 3 次冷启动）：一致 → PASS；不一致 → PARTIAL
   ↓
 PROMOTE ── 写 FLEXingAdCase(verificationResult=Pass, lastVerifiedAt) + 生成 1 条规则
            （验证过的干预优先，其余同实例候选全部丢弃，且不再出现在建议列表）
   ↓
 IDLE（台账记 verified / giveup / crash / exhausted）
```

### 5.1 退出与熔断（硬约束）

| 触发条件 | 动作 | 依据 |
|---|---|---|
| 同一 plan 步骤连续 2 次未到稳定点 | 该步骤标 `crash` → 永久黑名单 → 本轮终止 | 复用 `pending/stable` 台账形态（`FLEXingLATMarkPending` + `FLEXingLATApplyDowngrade`） |
| 连续 2 次「无意图」 | 判定**供给枯竭** → 挂起 24h（不是"成功"） | Q2 三态 |
| 单轮冷启动 >3 次 / 每小时 >6 / 每日 >20 | 硬停，UI 显示"今日预算用完" | 频次上限保护，避免触发服务端开屏封顶 |
| 出现 dirty 干预且失败 | 该实例立刻丢弃、换新实例，不再续试 | 不可逆动作可能已改变 SDK 内部状态 |
| 任一干预导致进程异常退出 | 该候选进黑名单，记 `Crashed` | `FLEXingAdVerificationResultCrashed` 语义 |

### 5.2 只在两个前提下运行

- 前台是**目标 App 自身**且已通过 `FLEXingIsBundleAdmittedForPatches`（与五处统一门禁一致）；
- 由用户**显式**触发，默认关。绝不在后台静默反复重启（这会被用户感知成"App 一直闪退"）。

---

## 6. 搜索策略：最小干预集

### 6.1 先验排序（热通道优先）

按"这一类干预最可能收尾 + 失败最便宜"排序：

| 序 | 干预 | 通道 | 动作 / 取值 | 先说为什么排这 |
|---|---|---|---|---|
| 1 | 倒计时归零 | 热 | `FinishCountdown` | 你举的原例；几乎必然触发 App 自己的收尾 |
| 2 | 激活原生跳过控件 | 热 | `ActivateControl` | 已有点击链分析（`FLEXingAdControlChainAnalyzer`），最贴近真人操作 |
| 3 | 调用已验证结束 selector | 热 | `InvokeAdFinish` | 命中 delegate / dismiss 回调即可进首页 |
| 4 | 可逆 bool 置反 | 热 | `SetArgument(Boolean, NO)` 于 `setSkipEnabled` / `setAutoClose` / `setMuted` 等 | 你举的另一个原例；注意可逆性 |
| 5 | 插入点跳过 | 冷 | `SkipAdInsertion` + `conditionKeyPath=isAd` | 必须在广告出现前生效 |
| 6 | 广告对象返回 nil / 空数据 | 冷 | `ReturnValue(Object,nil)` 或数据过滤 | 最强，但也最容易连带业务（需 Q1 复核） |

### 6.2 组合搜索（"一般 3 个以内"）

单个全败后才进组合，且只做 top-4 的二元组（6 种），三元组默认不做（预算不允许，且真机经验上二元组已覆盖绝大多数"需要两个开关"的情形）。

搜索成本（失败免费原理）：候选 n=8、上限 K=2 时，
**期望冷启动次数 ≈ 1（基线）+ 成功后的确认次数（≤3）**，而不是 n 或 C(n,2)。这就是这套方案能落地的原因。

### 6.3 证伪的副产品（顺手解决"太广"）

同一个实例里，热通道失败的那些候选——**它们的证伪本身就是结论**：这些高分元素不是收尾开关。把它们记进 case 的 `failureReason`，之后同 bundle + 同 SDK 版本的探索可以直接把它们从建议列表里降权/折叠，不再重复出现几十条。这比上一份报告的 5.2/5.3 更硬：一个靠结构裁决，一个靠实验证伪。

---

## 7. 重启能力怎么落地

三条路径，按可用性降级，全部在主线程、写盘之后执行：

| 序 | 手段 | 判据 | 失败回退 |
|---|---|---|---|
| 1 | `LSApplicationWorkspace.openApplicationWithBundleID:` | 返回 YES | ② |
| 2 | `SBSLaunchApplicationWithIdentifier`（dlopen SpringBoardServices） | 返回 0 | ③ |
| 3 | 半自动：探针装好后弹提示"请手动点回桌面图标"，下次启动自动接着跑 | 用户操作 | 本轮挂起 |

必须遵守的四条：

1. **先写盘再退出**：probe journal 用原子写（`writeToFile:atomically:YES`，与 `FLEXingLATSaveState` 同口径），且退出前确保 fsync，否则跨进程读不到"第几轮"。
2. **用 `_exit(0)`，不用 `exit` / `abort` / respring**：`exit` 会跑 atexit 与静态析构，广告 SDK 的析构路径不可控（1.9.12 冷启动 SIGABRT 那次教训的同类风险）；`respring` 会连累 SpringBoard 与其他 App，属于对系统动手，不做。
3. **退出前 disarm 所有钩子**（`FLEXingLaunchAdTerminatorTeardown` 口径），避免"我改了 IMP 然后进程死了"留下半装状态。
4. **恢复策略**：重启会丢会话态（登录、选股列表、当前页）。因此冷通道只在开屏场景跑，且一轮结束立刻停——不做"空闲时循环采样"。

---

## 8. 风险清单

| # | 风险 | 后果 | 缓解 |
|---|---|---|---|
| X1 | 服务端开屏限频（每天 N 次） | 重启刷不出广告 → 全部误判为"成功" | Q2 三态 + 连续 2 次无意图挂起 24h |
| X2 | 干预不可逆 | 同一实例后续全是脏数据 | dirty 标记 + 失败即弃实例 |
| X3 | 重启改变时序（缓存命中、首屏加速） | 假成功 | Q3 跨启动 A/B ≥3 次一致 |
| X4 | 把 App 自身业务界面当广告干预 | 误杀功能 | Q1 判据（进首页而非"看不见"）+ `FLEXingAdExecutionSafety` 既有三态 |
| X5 | 反复重启被用户感知为崩溃 | 信任损失 | 默认关、显式触发、预算与进度可见 |
| X6 | SDK 反调试 / 校验 | 崩溃或功能异常 | crash 黑名单 + 该 SDK 整个 bundle 退出自动验证 |
| X7 | 与既有铁律冲突（后台线程查类、尺寸钩子重入） | STACK GUARD / EXC_BAD_ACCESS | 探针全程主线程；干预安装走 `FLEXingHookRegistry` 仲裁；类查询只走 `objc_getClassList` + `class_copyMethodList` |
| X8 | 规则兼容性 | 旧客户端整条丢弃 | 晋升出的规则保持 `schemaVersion = 1`；新字段缺省即"不生效"，绝不退化成无条件 |

---

## 9. 与原报告的关系（先做哪个）

两份不是二选一：

- **上一份（结构裁决 5.2 + 5.3）**：不改阈值、不动 schema、纯结构性，零风险，条目数立刻降 80%+。**先做。**
- **本份（自动验证）**：把"建议"升级为"证明"，是精度天花板。**后做**，且必须先把 P0 记录器做好。

理由：自动验证的候选池来自探索侧排序，如果候选池本身被 R1~R4 污染（父子同分、同源重复计分），热通道就会先去试一堆容器和祖先，浪费实例。结构裁决先把候选池压到"每个实例 ≤1 个代表锚点"，自动验证才试得动。

---

## 10. 分阶段实施

| 阶段 | 内容 | 可独立验收 | 风险 |
|---|---|---|---|
| **P0** 观测器 | 冷启动窗口内三元记录：14 维在场分 + 意图 trace + 干预候选池；落盘（只写不执行） | 能导出"一次开屏 = 几次意图 + 候选各几个" | 零（不执行任何干预） |
| **P1** 热探测 | 同实例逐个试 + 600ms 观察窗 + 三态判定 + 回滚；**无重启** | 单实例内能自动证伪 ≥5 个候选、证真 ≤1 个 | 低（可逆动作 + dirty 保护） |
| **P2** 冷通道 | 重启能力 + probe journal 跨进程续跑 + crash 熔断 + 预算 | 装一个 `SkipAdInsertion`，重启后判"生效/无供给"零混淆 | 中（重启本身） |
| **P3** 最小集与晋升 | 组合搜索、A/B 确认、写 `FLEXingAdCase`、生成 1 条规则、其余候选折叠 | 一个开屏最终只留 1 条已验证规则 | 低 |
| **P4** UI | 探索页按"实例行"展示；每实例一个状态（待验证/已证明/已放弃）；预算与进度 | 用户看得见"在验证什么、还剩几次" | 零 |

P0 就是上一份报告里建议的"审计导出"，只是把字段从"评分明细"扩到"意图 trace + 候选池"。它单独就有价值：能回答"一次开屏为什么出了几十条"，不用等整套闭环。

---

## 11. 验收指标

| 指标 | 目标 |
|---|---|
| 单实例最终建议条数 | ≤1（已验证）或 0（已放弃） |
| 平均实际干预点数 | ≤1.4（"3 个以内"的实测均值） |
| 每次 `verified` 消耗的冷启动次数 | ≤3（含 A/B 确认） |
| 三态判定混淆 | 真机 ≥20 次开屏，"成功/失败/无供给"人工复核不一致 = 0 |
| 误杀 | 0（广告结束且进首页，业务界面不可见任何变化） |
| 证伪收益 | 同 bundle 第二次开屏的候选数下降 ≥80% |
| 崩溃 | 探针相关崩溃 0；出现即该候选永久黑名单 |

---

## 12. 真机需先确认的 6 项数据（决定 P2 能不能做）

1. 目标 App 冷启动时，`LSApplicationWorkspace.openApplicationWithBundleID:` 是否可用（越狱 / roothide / rootless 三套环境各一次）；
2. `_exit(0)` 后下次启动能否读到 journal（原子写 + Preferences 目录权限）；
3. 每次冷启动的**意图 trace** 是否稳定出现（多少次里有几次有意图）；
4. 连续重启 5 次，开屏实际出现次数曲线（多久触发服务端限频）；
5. 热通道 600ms 观察窗是否够（不同 SDK 收尾延迟差异）；
6. 各 SDK 的"结束信号"能否被 `FinishCountdown` / `InvokeAdFinish` 稳定命中（命中率）。

---

## 13. 与既有铁律的对齐

- 运行时准入统一走 `FLEXingIsBundleAdmittedForPatches`，探针不新增第二条准入路径；
- 探针不自动停用、不改写任何旧规则；晋升出的规则 `schemaVersion = 1`，新字段缺失即"不生效"；
- 全部 runtime 操作主线程；不新增对可复用 Cell 的 hidden / alpha / userInteractionEnabled 写入；
- 类查询只走 `objc_getClassList` + `class_copyMethodList`，不用 `class_getInstanceMethod`；
- 干预安装一律经 `FLEXingHookRegistry` 仲裁，卸载只标停用不删记录。

---

## 14. 一句话总结

**别让 ads 去"猜"哪个元素是广告的关键点，让它去"试"——试一个、看广告结束了没有、没结束就回滚换下一个。失败的尝试是免费的，只有成功的尝试需要重启换新广告，所以这套全自动的代价是"成功次数级"而不是"候选数级"。前提只有一条：必须同时看见「广告想展示」和「广告在不在」，否则"没广告"会被当成"屏蔽成功"，那比现在识别太广更糟。**

---

## 15. 落地清单（v1，2026-12-13）

### 15.1 新增源文件（5 对，已进 Makefile）

| 文件 | 职责 | 关键出口 |
|---|---|---|
| `FLEXingAdProbeJournal.h/.m` | 跨进程台账：阶段/游标/armedIndex、候选与结果、三重预算、供给枯竭、黑名单、崩溃闸 | `FLEXingAdProbeJournal`、`+filePath` |
| `FLEXingAdProbeOracle.h/.m` | 判定器：意图两路合成 + 在场四态 + 三态裁决 | `beginObservationWithDuration:completion:`、`presenceState`、`intentSummary` |
| `FLEXingAppRelauncher.h/.m` | 重启：LSApplicationWorkspace → SBSLaunchApplicationWithIdentifier → 失败 | `relaunchBundle:afterDelay:` |
| `FLEXingAdProbeEngine.h/.m` | 状态机：基线 → 热 → 冷 → 确认 → 晋升；预算与熔断 | `FLEXingAdProbeNoteLaunch()`、`startForBundle:` |
| `FLEXingAdProbeController.h/.m` | 页面：状态 / 意图 / 在场 / 基线 / 预算 / 候选结论 / 复制诊断 | `+probeController` |

### 15.2 接线点（3 处改动，均为一两行）

1. `Makefile`：源码列表加 5 个 `.m`；
2. `FLEXingRuleInstaller.m`：准入 + 安全模式**之后**调用 `FLEXingAdProbeNoteLaunch(bundleID)`；
3. `FLEXingGlobalAdScoutController.m`：右上角新增「自动验证」按钮（扫描中与扫描后两处按钮数组都补上）。

### 15.3 与设计稿的差异（都是实现时发现必须这么做的）

| 设计稿 | 实现 | 为什么改 |
|---|---|---|
| 热探测在观测窗结束后跑 | **广告一出现就立刻跑**（`_startBaselineWatch` 每 0.4s 探测） | 开屏广告通常 3~5 秒自己收尾，等 9.5 秒窗口结束，热通道就没得试了 |
| 「意图」可以靠 SDK 请求方法 | 实现用 **LAT 既有计数 + 窗口树命中** 两路，且明确禁止域名 | 域名拦截已下线（`NetworkAdBlocker` 恒传 NO），用域名会永远得到"无意图" |
| 成功判据：进首页 | 实现加了一条 `contentVisible` 反查 | 「广告没了但主界面也没出来」= 卡在开屏，不能算成功 |
| 冷候选从探索页候选来 | 实现从 `FLEXingAdSDKPresets` 已识别 SDK 的**方法表**里按语义词挑（show/present/load/request/set*Skip*） | 探索页候选是视图级的，冷通道需要"类+selector"；视图候选没法在广告出现前生效 |

### 15.4 运行期自检（UI 上能直接看到的四件事）

- 阶段与游标：现在在试第几条、本次装的是哪条；
- 意图：`channel` 是 `lat` / `hierarchy` / `both` / `none` —— 显示 `none` 时页面会挂一句警告"此时判不出屏蔽成功"；
- 在场：在屏 / 被规则藏掉 / 无载体；
- 预算：单轮 3、本小时 6、今日 20，以及是否已因供给枯竭挂起。

### 15.5 还没做的（下一版）

1. 组合搜索（两个干预一起上）——v1 只有单条；
2. 信息流广告（当前只覆盖开屏场景，`adType` 已按 Launch 写死）；
3. 晋升后的规则在管理 App 里的「来源=自动验证」筛选；
4. 冷候选的**用户勾选**：v1 是自动挑前 3 条，可能挑到"跳过会崩"的入口（有崩溃闸兜着，但白烧一轮）。

