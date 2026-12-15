# 上游去广告项目横评：对 FlexPatch 的可用参考面

- 日期：2026-12-14
- 对象：FlexPatch（本仓库 v2.3.14，iOS 15+ 越狱注入，规则引擎 + 全局广告探索 + F6 占位自愈 + AI 分析包）
- 样本：ddgksf2013 / 217heidai-adblockfilters / hujiayucc-Fuck-AD / app2smile-rules / Biliverse-ADBlock
- 目的：只回答「哪些东西值得抄、哪些东西抄了会崩、哪些东西抄了会跑偏」

---

## 0. 一句话结论

五个上游里没有一个是同类项目（**没有一个做进程内 Hook**），所以不存在可直接移植的代码。它们真正的价值集中在三处：**规则库的工程化治理**（合并、去重、剪枝、多产物、版本绑定）、**去广告动作的安全护栏**（原子写、健康度、区域约束、排除条件）、**规范与体积的分层**（规范文档分层、产物不进主分支）。

其中 4 条建议可以直接落到现有模块上，2 条必须先解决 schema 兼容前提，1 条属于「他们做错了、我们别学」。

---

## 1. 五个仓库的真实定位

| 仓库 | 规模 | 技术路线 | 和我们的关系 |
|---|---|---|---|
| ddgksf2013 | 14,096★，本仓库仅 417KB | **索引库**：README 大表链到 `Rewrite` / `Scripts` / `Filter` 等子仓库，实际内容是 QX / Loon / Surge 的 conf + JS | 分类法与「失效标记」习惯可参考；技术路线完全不重叠 |
| 217heidai/adblockfilters | 7,955★，GPL-3.0，**仓库 27GB** | **DNS / 域名级**规则聚合流水线：多上游 → 合并去重 → DNS 解析剔除死域名 → 黑名单 → 每 8 小时 CI → 一套数据生成 25 种格式 | **最值得学的一个**：纯规则库治理，几乎 1:1 可映射到我们的「外部情报库」 |
| hujiayucc/Fuck-AD | 510★，Apache-2.0，Kotlin | **安卓 Xposed（libxposed）**：App 级 Hooker + SDK 级 Hooker + 无障碍自动跳过（集成 GKD 选择器） | 结构与我们最像：按 App 分文件、按 SDK 兜底、启动广告自动点。**护栏设计最值得学** |
| app2smile/rules | 4,170★，MIT | **MITM + 脚本改写 JSON/protobuf**（QX / Loon / Surge 三端各一份） | 路线不同，但**广告字段判据**是现成情报；「能力边界写在最前」的做法值得学 |
| Biliverse/ADBlock | 147★，Apache-2.0，JS | **gRPC / protobuf 层删字段**，含 rollup 多端构建、参数生成器、测试 | 工程化程度最高；`AGENTS.md` 的规范分层与「保留原始字节」原则值得学 |

一条必须先说清的路线差异：**他们全部在网络层拦截（代理 / MITM / DNS），我们在进程内拦截（Hook / 视图层 / 数据层）**。网络层不需要越狱、覆盖面广，但依赖证书与代理；进程内不需要代理、可抓私有 UI，但拿不到「纯服务端下发且不经本地数组」的广告对象。这是两条互斥的取舍，**不要因为看他们的实现就想把 MITM 引进来**——README 已经写死「域名拦截入口已下线」，且 WKWebView 子资源本来就看不到主机名。

---

## 2. 逐家拆解：能抄什么，不能抄什么

### 2.1 217heidai/adblockfilters —— 抄流水线，别抄「合并即生效」

**值得抄的四个设计**

1. **单一 canonical 数据集 → N 种产物**。`rules/` 下一个域名集合被生成器铺成 AdGuard / Clash / Loon / Surge / mihomo（.mrs/.yaml）/ sing-box（.json/.srs）/ v2ray（.dat/.txt）/ smartdns / mosdns / dnsmasq / hosts / QX / Shadowrocket，共 25 个文件，每个再出 Lite 版。改一次上游，全端同源。
2. **上游合并 + 去重 + 失效剪枝**。`filter.py` 用线程池并发解析三类上游（host / dns / filter），按域名合并成 `blockDict` / `unblockDict`（放行规则 `@@`），再用国内外各 3 组 DNS 实际解析，**把已经解析不出来的域名剔除**——理由写得很直白：上游库里堆积了大量死域名，拦它们只增加体积不增加收益。
3. **黑名单（`blacklist.py` + `.cache/black`）与白名单（`rules/white.txt`）分开**：黑名单是「测出来解析不了」的机器结论，白名单是人工放行，两者不混在一个文件里。
4. **Lite 变体不是另写一份**，而是同一份数据的「仅国内域名」视图——体积从 5.8MB 降到 180KB（约 3%），用于「客户端有规则条数上限」的场景。

**别抄的**：它的产物是**合并即生效**。这是 DNS 拦截的合理性所在（误杀一个域名，用户加一条放行就好，代价极低）。我们做的是**进程内删数据对象**，误判一次就是整屏推荐消失，所以「导入即停用、逐条人工核对」必须保持，**不能因为上游是自动合并就跟着改成自动启用**。

**顺带一个警钟**：它 2026-11-20 因为「仓库不断膨胀」被迫把产物迁到 `dist` 分支 + Releases，并要求所有人换订阅链接。教训直接落在我们身上——`资料/backup-before-*` 三份快照 + `_reverse/extracted` 二进制已经是同类堆积。

### 2.2 hujiayucc/Fuck-AD —— 抄护栏，别抄「无脑 replaceUnit」

**值得抄的四个设计**

1. **两级 Hooker 注册表**：`hooker/app/`（按包名精确）+ `hooker/sdk/`（按 SDK marker class 兜底），`HookerRegistry` / `SdkHookerRegistry` 决定跑哪个；App 需要额外禁用 SDK 时显式 `loadSdk()`。这和我们「L1/L2 规则 + SDK 预设指纹」是同一思路，但它把「某 App 需要某 SDK 兜底」写成了**显式依赖关系**，而不是靠类名撞。
2. **`@Run(appName, packageName, action, versions)`** —— 每条 Hooker 声明**已验证的 App 版本**。这是它最有价值的一行元数据：规则不是「永久有效」，而是「在 1.0.0 上验证过」。我们已有 `appVersionCreated` 字段，但只写不读（见 §3.2）。
3. **加壳处理有明确契约**：`@RunJiaGu` 必须提供 `jiaGuMarkerClasses`（必须是能代表真实 Dex 已加载的稳定类），基类负责 ClassLoader 探针 + 延迟重试，并明确要求「不要自己写重复轮询」。对应我们的「多容器 / appex / 独立进程」——**用标记类证明环境就绪，而不是靠 sleep 猜**。
4. **自动跳过的工程化护栏**（`autoskip/` 目录 15 个文件）：`AutoSkipAtomicFile`（原子写）、`AutoSkipHealth`（健康度）、`AutoSkipCoordination`（多来源协调）、`AutoSkipBounds`（点击边界校验）、`AutoSkipRuleMatcher`（GKD 选择器，支持 `visible` / `region` / `exclude` 排除条件）。我们的「位置记忆抢跑」只覆盖了其中「坐标 + 验证」，缺原子写与健康度。

**别抄的**：它的 App Hooker 大量是 `methodOrNull("show")?.hook { replaceUnit() }` —— 把方法打成空实现。在安卓重载场景里这通常够用，在我们这边会直接踩「跳过 SDK 生命周期 / 析构方法导致状态机错乱」的坑（README 已列为保留但有限定的动作）。它的 `replaceWithDefault()` 按返回类型返回 `false/0/""/null` 也算不上安全：`nil` 返回给 `NSArray *` 的调用方，在我们这里是崩溃源，不是「安全默认值」。

### 2.3 app2smile/rules —— 抄判据与「边界前置」

1. **广告判据是最现成的资产**。`bilibili-json.js` 里，推荐页广告就是几个字段的组合：`card_type === 'cm_v2'` 且 `card_goto ∈ {ad_web_s, ad_av, ad_web_gif, ad_player, ad_inline_3d, ad_inline_eggs}`，另有 `banner_v8 + banner + banner_item[].type === 'ad'`、`small_cover_v10 + game`。`tieba-json.js` 里是 `c/f/ad/getSplashAd`（开屏把 `error_code` 改成非 0 + `data = null`）、`commonbatch` 的 `res.ad = []`、`c/s/sync` 的 `floating_icon = null` / `advertisement_config = null`、`picpage` 的 `recom_live_list = []`。
   → 这些正是我们**数据层过滤模板**该长成的样子：不是「类名带 Ad」，而是「**字段 + 取值域**」。可以直接进外部情报的 `filters` 段。
2. **参数化**：`#!arguments=per_filter_video:0` + 脚本里 `argument=per_filter_video={{{per_filter_video}}}`。规则带可调参数（例如「推荐页要不要连视频贴一起滤」），比我们「一条规则一个动作」更灵活。
3. **`-test` 版本长期并行**：`bilibili-test.sgmodule`、`tieba-proto-test.js`、`spotify-lyric-test.js` 与正式版共存。对应我们「影子采样」——但他们把「候选规则」做成了**可订阅的一等公民**，而不是只埋在诊断 JSON 里。
4. **把能力边界写进第一段**：起点那条直接写「qx 不支持对 TCP 链接 MITM，去广告无效，只能删 App 重装」。我们 README 已经有「不做通用整页跳过」的铁律，做法正确，可再往前挪到每个功能入口的说明里。

**别抄的**：`console.log` + `$notification.post` 满天飞（一个开屏脚本里十几条）。我们是热路径，任何一次字符串拼接都要进预算。

### 2.4 Biliverse/ADBlock —— 抄工程规范，别抄构建复杂度

1. **「未发生删除时保留原响应字节」**：删除时才重建，且重建后保留正常数据与未知字段。这条和 README 里「返回非数组一律原样返回，保持对象身份」是同一条原则的两种表述——**说明这条不是我们的洁癖，是行业共识**，可以正式写进不变量清单。
2. **协议头修复**：`fixHeaders` 在 `x-bili-moss-engine-type: 1` 时补齐缺失的 `grpc-status: 0`，国际版移除成功状态但保留非零状态。这说明「删了内容还要让协议自洽」——对应我们数据层过滤后**列表行数变化是否有配套的刷新/分页记账**（F6 的 `maxConfirmedRowsPerContainer` 与分页阈值错位问题正是同一类）。
3. **版本锚定**：正式版模板固定到对应 Release tag，dev 固定到 `dev.<commit>`，并通过 `X-PreferencePanes-Version` 响应头让客户端能探测版本。我们的 `overrideVersion` / `overrideLoaded` 已有雏形，缺的是**「客户端上报自己用的哪版情报」**。
4. **`AGENTS.md` 的规范分层**：根规范只写通用协作，package 级规范写自己目录；明确「禁止新增仅一处调用的辅助函数」「注释中英双语」「提交前确认 staged 只含目标变更」「有歧义先确认方案，不得自行假设直接改」。这套东西我们目前是塞在 900 行 README 里的。

**别抄的**：`functions/[[route]].js` + Hono + wrangler + vercel 多套部署并存、`arguments-builder` 三份 config。我们不是多端发布商，抄这层只会让构建期多三个失败点（我们已经有 plist 生成 + 三个 FLEX patch + 三套 CI 了）。

### 2.5 ddgksf2013 —— 抄分类法，别抄结构

1. **按「意图」而非「技术」分类**：会员解锁 / 广告屏蔽 / 应用增强 / 网页优化。我们现在的分区是按技术分的（L1/L2/L3、探索/识别/诊断），用户视角其实更接近「我要去掉哪个位置的广告」。
2. **失效标记是一等公民**：大量条目标了 `<s>` 删除线 + 原因（「官方停止运营」「未适配新版」「已失效」）。这是规则库必然腐烂的诚实表达。我们目前只有 `badRuns` 阈值把规则标「待复查 / 建议停用」，但**没有「上游已声明失效」这个外部输入**。
3. 它本身只是索引（417KB，README 28KB），真正的资产在 `Rewrite` / `Scripts` / `Filter` 四个兄弟仓库——**「索引库 / 内容库分离」**让我们这种单仓库项目不太适用，但「README 只做导航」这一点值得学（见 §3.5）。

---

## 3. 对 FlexPatch 的可落地建议

按「价值 ÷ 风险」排序。每条给出：现状 → 上游依据 → 建议 → 落点 → 前提/风险。

### 3.1 P0：外部情报做成「源 → 生成器 → 产物」，并加失效剪枝

- **现状**：`Shared/FLEXingExternalAdLexicon` + `docs/…v1.template.json`，两种格式（原始 v2 / 归一化 v1），靠手工模板维护；导入是把整包复制进目标 App 的 `flexing.externalrules.plist`，靠 `version` 高于内嵌表才覆盖。
- **上游依据**：217heidai 的 25 端同源 + Lite 视图 + DNS 剪枝；Biliverse 的 tag 锚定。
- **建议**：
  1. 情报源改成**一份 canonical 数据**（`sdkClasses` / `apps[].adClasses` / `filters` / `adConfigKeys` / `gates`），由 `tools/` 下的生成脚本产出 v1 与 v2 两种格式 + 一份 **Lite 变体**（只含通用 SDK 类，去掉 App 专章），解决「小体积 / 首装」场景。
  2. 合并去重按**指纹**：`bundleID + className + selector + action`，而不是按类名——同一个类在不同 App 下是两条独立情报。
  3. **失效剪枝**做成离线检查：导入时对每条模板校验「类是否存在 / 方法是否还在 / typeEncoding 是否一致」，失败项进 `stale` 分区而不是静默安装（我们已有 `FLEXingAIRuleValidator` 的能力，缺的是批量模式与报告）。
  4. 加一个**黑名单**：与「广告类族记忆」的反向白名单区分开——黑名单是「这批情报整体不可信」（来源不明 / 版本过旧），白名单是「这个类不是广告」。
- **落点**：`Shared/FLEXingExternalAdLexicon.m`（已有 version 覆盖逻辑）+ `tools/` 新增生成脚本 + 导入页新增「差异预览」。
- **前提/风险**：不能动 `schemaVersion`（保持 1）；Lite 变体必须是同一份源的子集，不能另写一份人工表，否则立刻分叉。

### 3.2 P0：把 `needsVersionReview` 从「只写不读」接成健康度出口

- **现状（已核实）**：`FLEXingRuleModel` 有 `appVersionCreated`（创建时 App 版本）与 `needsVersionReview`（布尔）；`FLEXingGlobalAdScoutController` 在 6415 / 6500 行写入 `appVersionCreated`，5141 / 5146 行按「规则创建版本 ≠ 当前 App 版本」计算分组复查标记。但全仓库**没有任何地方读取 `needsVersionReview` 去影响安装或排序**——它是纯标记。
- **上游依据**：Fuck-AD 的 `@Run(versions=[...])`（规则与 App 版本绑定）；Biliverse 的 tag 锚定；ddgksf2013 的失效划线。
- **建议**：App 版本变化时，把所有 `appVersionCreated != 当前版本` 的规则批量标 `needsVersionReview`，并在**规则列表置顶、规则检查页优先级最高、诊断包计数**三处露出；探索页生成新规则时不再只写当前版本，而是要求「这条规则在哪个版本上验证通过」。
- **铁律约束**：**只能标记、排序、提示，绝不自动停用或改写**（README 已写死）。这一点必须写进实现说明，否则下一个人会顺手加个 `enabled = NO`。
- **落点**：`Patches/FLEXingRuleAudit.m`（已有的「命中 ≠ 有效」判定）+ 管理 App 规则列表。
- **风险**：`appVersionCreated` 为空的历史规则会被全部标成待复查，需要一次「视为当前版本」的迁移，否则老用户升级后满地红点。

### 3.3 P1：命中条件增加「排除」语义（前提已具备）

- **现状**：`FLEXingRule` 支持最多 8 条条件（all-of / any-of），判据包括键路径、参数本身或属性、等于/包含/开头/结尾/大于/小于/为真/为假/为空/非空/类型是。**全部是正向匹配，没有「不满足则放行」的反向条件**。
- **上游依据**：GKD 选择器的 `excludeGkdSelectors`（Fuck-AD `AutoSkipRuleMatcher` 里先判 `hasAny(exclude)` 直接放弃匹配）；`visible` / `region` 的空间约束。
- **为什么值得做**：我们误伤的两大来源——**共用 Cell**（同一个Cell类，一个是广告一个是正常行）与**混合容器**（广告与正文同宿主）——本质都是「正向条件不足以区分，我需要说『但它不能同时具备 X』」。
- **建议**：加一个可选的 `conditionsExclude` 数组，语义是「任一命中即本条规则不生效」，并配一个**旧端哨兵**（沿用现有 `FLEXingRuleConditionsSentinelKeyPath` 的机制：带排除条件的规则额外写一个旧客户端能识别的「条件丢失 → 不生效」标记）。
- **前提（关键）**：已核实 `FLEXingRule +fromDictionary:` 只读已知 key、未知 key 直接忽略，且只有 `schemaVer > 当前` 才整条跳过。所以**加可选字段对旧客户端是静默忽略**——这意味着旧客户端会把「有排除条件」的规则当成**更宽的条件**去执行，屏蔽范围反而变大。因此**不能裸加字段**，必须走哨兵降级。这是本条唯一的硬前提，不满足就不能上。

### 3.4 P1：启动广告跳过补「区域约束 + 原子写 + 健康度」

- **现状**：`AdSkipFallbackEnabled` 默认关；冷启动 10 秒窗口；归一化坐标 + 屏幕尺寸 + 方向；只有验证成功才落盘；打偏不固化；HID 按公开签名构造事件。
- **上游依据**：GKD 的 `region`（把匹配收敛到指定区域）+ `visible`；Fuck-AD 的 `AutoSkipAtomicFile` / `AutoSkipHealth` / `AutoSkipBounds`。
- **建议**：
  1. 记忆命中时增加**区域约束**：记忆点必须落在「右上角小按钮」区域且含跳过词（README 已要求「命中视图须右上角小按钮或含跳过词」，可把它从「识别通道」前移到「记忆抢跑通道」，目前抢跑是靠坐标 + 尺寸方向校验）。
  2. 落盘改**原子写**（写临时文件 + 重命名），避免进程被杀留下半截 plist —— 我们目前写的是 `Library/Preferences/…admemory.plist`。
  3. 加**健康度指标**进诊断包：`learned / taps / verified / misTap / stale / aborted`，与现有 `adskip.learned.*` trace 合并成一张表。
- **风险**：区域约束会把「跳过按钮不在右上角」的 App 变成永不抢跑（但识别通道仍兜底，不会完全失效）——属于可接受的降级，需要在设置页说明。

### 3.5 P2：规范与文档分层（README 减负）

- **现状**：`README.md` 91211 字节 / 661 行，同时承担：产品介绍、功能清单、规则引擎手册、构建说明、维护约定（「改 `FLEXing.plist` 必须同步改脚本」）、FAQ、免责声明。已有明显漂移风险（同一件事在多处描述，改一处漏一处）。
- **上游依据**：Biliverse `AGENTS.md` 的「根规范只写通用，package 规范写自己目录，冲突时以更具体者为准」；ddgksf2013 的「README 只做索引」。
- **建议**：
  - `docs/spec/invariants.md`：五条不妥协的约定 + 动作取舍表（现在散在 README 两处）。
  - `docs/spec/rule-schema.md`：字段、枚举、schema 兼容规则、哨兵机制。
  - `docs/runbook/build.md`：构建期三个 patch、plist 生成、新增 `.m` 必须进 Makefile 这类**踩过坑的维护约定**（现在混在「从源码构建」末尾）。
  - `AGENTS.md`（根）：只写协作红线——禁止单点辅助函数、注释规范、提交前 staged 检查、有歧义先问。Biliverse 那套可以直接借骨架。
  - README 保留：定位、能力表、安装、快速上手、指向 `docs/`。
- **风险**：低。唯一成本是搬迁时要防「两份都留着」——建议搬完就删原文段落，不留副本。

### 3.6 P2：产物与历史快照出主分支

- **现状**：`资料/` 下已有 `backup-before-ai-review-20261210`、`backup-before-appfix-learn-20261213`、`backup-before-healer-1.9.13-20261211` 三份快照，`.gitignore` 已排除 `_reverse/extracted`。
- **上游依据**：217heidai 27GB 被迫迁 `dist` 分支的教训。
- **建议**：`backup-before-*` 打成 tag 对应的 Release 附件，或移出仓库；保留「规则样本」与「报告」两类文本资产即可。

### 3.7 明确不做（抄了就跑偏）

| 不做 | 理由 |
|---|---|
| 引入 MITM / 证书 / 代理 | 与「按 App 授权注入」的产品定位互斥；README 已下线域名拦截；WKWebView 子资源拿不到 host |
| 重开域名拦截动作 | 同上，且会复活 `BlockAdHosts` 这条已标记「弃用，仅兼容」的动作 |
| 会员 / VIP 解锁类规则 | 免责声明红线。ddgksf2013 与 Fuck-AD 有大量此类条目，**必须明确切割，不能因为「顺手」而扩大范围** |
| 外部情报「合并即生效」 | 上游是 DNS 拦截，误杀代价低；我们是删数据对象，误杀代价是整屏消失 |
| 照抄 protobuf 网络层删字段 | 需要 MITM。但**字段判据**可以借（见 3.8） |
| 多端构建矩阵（Hono / wrangler / vercel） | 构建期已有 plist 生成 + 3 个 FLEX patch + 3 套 CI，再加只会多失败点 |

### 3.8 一个低成本的「情报升级」捷径

app2smile 与 Biliverse 的脚本里已经沉淀了大量**字段级判据**（B 站 `cm_v2` + `ad_web_s/ad_av/ad_web_gif/ad_player/ad_inline_3d/ad_inline_eggs`；贴吧 `floating_icon` / `advertisement_config` / `res.ad` / `recom_live_list`；开屏 `getSplashAd` 的 `error_code`）。这些字段名可以直接进我们外部情报的 `filters` 模板与 `adConfigKeys`（「广告配置键」），用于：

- 数据层过滤的**候选字段**（KVC 读这些键判断是否为广告对象）；
- 智能识别的**词库补充**（`adConfigKeys` 参与配置类候选）；
- 规则检查的**误伤判据**（字段为广告语义但行仍可见 → 判 `无效`）。

注意：只用**字段名与取值域**，不用它们的「改写响应」逻辑（那需要 MITM）。这是唯一能白拿的部分，成本几乎为零。

---

## 4. 他们踩过的坑，正好印证我们的铁律

| 上游现象 | 我们的对应铁律 | 结论 |
|---|---|---|
| ddgksf2013 大量条目被划 `<s>`（官方停运 / 未适配新版） | 规则会腐烂 | 铁律方向对，但缺「上游声明失效」这个外部输入（见 3.2） |
| 217heidai 27GB 被迫迁 dist 分支 | 产物不进主分支 | 立即处理 `资料/backup-before-*`（见 3.6） |
| app2smile 明写「qx 不支持 TCP MITM → 只能重装 App」 | 能力边界必须前置声明 | 做法正确，可再前移到功能入口 |
| Fuck-AD 用 `toClassOrNull()` / `methodOrNull()` 避免缺失类抛异常 | 纯数据链路不抛异常 | 行业同类做法，可写进代码注释作为依据 |
| Fuck-AD 必须处理加壳 / 多 ClassLoader，用 marker class + 延迟重试 | 多容器 / appex / 独立进程用 process identity 闸门 | 我们的「标记类证明就绪」思路一致，可补文档 |
| Biliverse「未删除时保留原响应字节 / 保留未知字段」 | 数据层过滤「无广告原样返回，保持对象身份」 | **行业共识，可正式写进不变量** |
| Fuck-AD `replaceWithDefault()` 返回 `null` 当「安全默认」 | `nil` 返回给 `NSArray *` 是崩溃源 | 不能抄，明确写进「不做」 |

---

## 5. 建议的落地顺序

1. **先做 3.2**（版本健康度出口）——纯增量、零 schema 风险、直接减少「App 升级后规则默默失效」的排查成本，且字段已经躺在那儿。
2. **再做 3.1**（情报源 + 生成器 + 剪枝）——这是唯一能规模化提升「装完就有规则」的路径，且不违反任何铁律。先离线脚本，确认收益再进产品。
3. **3.8 顺手做**（字段判据进模板）——成本最低，和 3.1 同一条流水线。
4. **3.4 与 3.3 视 P3b 进度**——3.3 必须先解决哨兵降级（旧客户端会把排除条件当「没有条件」），否则宁可不做。
5. **3.5 / 3.6 随时可做**——纯工程卫生，不碰运行时。

---

## 6. 需要你决策的三件事

1. **外部情报是否接受「两份产物」（完整版 + Lite）**？Lite 的取舍是「只留通用 SDK 类，丢掉 App 专章」——首装体积与命中率之间的权衡，需要你定阈值。
2. **`needsVersionReview` 标记后要不要影响安装**？我的建议是**不影响**（只标记 + 排序 + 诊断计数），但这会让「App 升级后规则静默失效」依然存在，只是变得可见。若你希望更激进，需要先改铁律。
3. **文档分层是否现在做**？搬迁成本约半天，收益是把「改 plist 要同步改脚本」这类隐性约定从 900 行 README 里捞出来，避免下一个人（或下一轮 AI）踩。

---

## 7. 追问：网络层屏蔽规则对「SDK 规则」有什么用

结论：**不能拿来屏蔽（已下线且技术不可行），但可以拿来做 SDK 归因的第三维证据**。而且我们本来就有这份资产，只是它随着拦截下线变成了死代码。

### 7.1 现状：两张同构的表，从未连接

| 表 | 位置 | 知道什么 | 用途 |
|---|---|---|---|
| `FLEXingSDKGroups()` | `FLEXingAdSDKPresets.m:15` | 18 组 SDK 的**类前缀**（`GAD` / `BU`、`PAG`、`CSJ` / `GDT`…）+ **镜像关键词**（`GoogleMobileAds` / `BUAdSDK`…） | 运行时检测集成情况 |
| `FLEXingDefaultAdHostKeywords()` | `FLEXingNetworkAdBlocker.m:47` | 约 30 条**高置信广告域名**（`doubleclick.net` / `pgdt.gtimg.cn` / `pangolin-sdk-toutiao.com` / `pangle.io` / `sigmob.cn`…） | 域名拦截（**已下线**） |

两张表覆盖的是同一批广告平台（doubleclick→admob、gdt.qq.com→gdt、pangolin-sdk-toutiao→pangle、mobads.baidu→baidu、sigmob.cn→sigmob、mintegral.com→mintegral、applovin.com→applovin、chartboost/inmobi/vungle/unityads 一一对应），但代码里**没有任何交叉**：SDK 表不知道域名，域名表不知道 SDK，且域名表已无消费者。

### 7.2 域名能补的，正好是类前缀判不出来的三个盲区

现有置信度判定（`FLEXingAdSDKPresets.m:204-211`）：`classCount >= 2 && frameworkHit` → strong；`>= 2` → medium；`== 1` → weak。

| 盲区 | 现象 | 域名能否救 |
|---|---|---|
| 静态库合进主二进制 | `frameworkHints` 匹配的是镜像路径，`ld -all_load` / xcframework 静态链接后路径不含 SDK 名 → 永远最多 medium，类明明在 | **能**（抬到 strong） |
| 类名被混淆 / Swift 改名 | `classCount == 0`，前缀法全灭 | **能**，且是唯一能救的判据 |
| 残留 / 未启用的 SDK 类 | `classCount >= 2` 但从未发出该平台请求（OEM 预置、依赖未使用、他 SDK 内嵌未启用） | **能**（反向降级）——我们现在完全没有「负向证据」概念 |

### 7.3 唯一硬成本：今天没有采集点

`FLEXingAdBlockURLProtocol +canInitWithRequest:` 第一行即 `if (!gFLEXingAdBlockEnabled) return NO;`，而该协议**只在启用拦截时才 register**（`FLEXingUpdateAdBlockState`）。所以**当前没有任何代码观察过 host**，域名证据为零，且不能从历史推断。

三条路，代价递增：

- **(a) 读系统已有连接状态** — iOS 没有这类 API，拿不到历史请求。不可行。
- **(b) 常驻注册一个「永远 return NO 但先记 host」的只读协议** — 看似零成本，实为把**每一条请求**塞进一遍 OC 消息；这与当年「`NSURLProtocol` 拦掉后 App 闪退」「探测污染 customHosts」是同一批热路径，且 `canInitWithRequest:` 里做 I/O 直接拖首屏。**不建议**。
- **(c) 只在用户显式触发「SDK 指纹扫描」时，临时注册协议 → 采样 N 秒 → 立即注销** — 代价可控、可失败降级、与现有「探测/分析」交互一致。**推荐**，并必须标注「本次未采到 ≠ 未集成」。

### 7.4 不能整包用上游域名清单（会误判）

- **217heidai 的 5.8MB 是 DNS 拦截域**，混着统计、监测、CDN、挖矿域。用它判「集成了哪个广告 SDK」会系统性误判。
- **我们现有那张表本身也混了非 SDK 域**：`admaster.com.cn`（秒针）、`miaozhen.com`、`mmstat.com`（阿里统计）、`tanx.com`、`alimama.com`、`pos.baidu.com` / `cpro.baidu.com`（百度网盟位）、`ad.toutiao.com`。这些在**拦截**场景是合理的（它们确实是广告/监测请求），但在**指纹**场景会把「装了第三方监测」误判成「装了某广告 SDK」。→ **不能直连复用，必须另建一张「SDK 归因域」小表**。
- **app2smile / Biliverse 的 hostname 是内容接口域**（`app.bilibili.com`、`tiebac.baidu.com`、`grpc.biliapi.net`），属于「App 自己的广告接口」，不是 SDK 平台域 → 对 SDK 指纹零价值。

### 7.5 建议的落地形态

1. 新建 `sdkDomains` 段（每 SDK 2–5 条**独占域**，非通用监测域），进外部情报格式；总量约 60–100 条，可进 Lite 变体。
2. `FLEXingSDKGroups()` 每组补 `domainHints`，与 `classPrefixes` / `frameworkHints` 平权，形成三证据；置信度改为「至少两维命中且无一维矛盾」。
3. 采集走 7.3(c)，采样结果只进**本次检测报告**，不落盘、不进规则、不改 confidence 之外的任何状态。
4. **不做**「域名 → 自动生成该 SDK 的 selector 规则」——这是自动建规则，撞铁律。最多做「候选清单 + 用户显式采纳」。

### 7.6 一个额外收益

同一份采样还能反证规则有效性：若 App 装了 pangle 且已有 `BUAdSDK` 类规则，但采样窗口内仍在持续请求 pangle 广告域 → 说明规则只挡住了展示、没挡住拉取，可在规则检查页标「仅隐藏未阻断」（**只标注，不停用**）。

---

## 附：引用到的上游文件

| 仓库 | 文件 | 用途 |
|---|---|---|
| 217heidai/adblockfilters | `filter.py` / `resolver.py` / `blacklist.py` / `rules/`（25 种产物） | 合并、去重、DNS 剪枝、多产物 |
| hujiayucc/Fuck-AD | `CONTRIBUTING.zh_CN.md`、`hooker/app|sdk`、`autoskip/AutoSkipRuleMatcher.kt`、`AutoSkipHealth.kt`、`AutoSkipAtomicFile.kt` | 两级 Hooker、版本声明、加壳契约、跳过护栏 |
| app2smile/rules | `js/bilibili-json.js`、`js/tieba-json.js`、`module/tieba.sgmodule`、`rule/*.list` | 字段级判据、参数化、三端模板 |
| Biliverse/ADBlock | `README.md`、`AGENTS.md`、`src/function/fixHeaders.mjs`、`package.json` | 保留原字节、协议头自洽、规范分层、版本锚定 |
| ddgksf2013 | `README.md`（28KB 索引表） | 意图分类法、失效划线 |
