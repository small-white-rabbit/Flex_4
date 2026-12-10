# FlexPatch（Flex_4）

[![Build roothide DEB](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-roothide-deb.yml/badge.svg)](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-roothide-deb.yml)
[![Build rootless DEB](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-rootless-deb.yml/badge.svg)](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-rootless-deb.yml)
[![Platform](https://img.shields.io/badge/platform-iOS%2015%2B-blue)](#环境要求)
[![Version](https://img.shields.io/badge/version-1.8.10-green)](control)
[![License](https://img.shields.io/badge/license-BSD--3--Clause-lightgrey)](Licenses/FLEXing_LICENSE)

FlexPatch = **FLEX4 UI 探查 × Flex3 式方法 Hook × 去广告**，附带一个独立的图形化管理 App `FLEXing`。

项目由两部分组成：注入到目标进程的越狱插件（tweak）和独立的管理 App。你可以按 App 启用 FLEX 面板、查看视图层级、选取元素、创建并管理 Hook / 隐藏 / 去广告规则，也可以在管理 App 里批量维护规则、查看命中统计、导入导出与订阅规则。

当前版本 **1.8.10**（版本号以 [control](control) 为单一来源）。

**1.8.10 规则倒序入口移入分组菜单**：按反馈移除测试台列表上方的顺序切换条，改为分组头「…」菜单内「删除该应用全部规则」上方的「倒序」项（带勾选态，选中即显示对号），点击立即倒序显示规则（最新添加的排最前，置顶规则仍固定最上）并自动记忆，下次进入测试台沿用上次选择。

**1.8.8 ads 页批量选择回归原生交互**：全局广告探索清单的批量选择与其它页面（方法选择器 / 管理 App 规则列表 / FLEX 探查器）统一为 iOS 13+ 原生多选交互——两指拖动、长按行拖动连续选择，编辑态下按住左侧勾选框单指滑选，轻点逐行单选；移除上一版引入的自定义长按手势（它会抢占系统的 MultipleSelectionInteraction，导致滑选失效）。

**1.8.7 广告扫描闪退修复与相册式拖选**：修复全局广告探索在扫描结束时把 `FLEXingRuleSnapshot` 当成 `NSArray` 直接快速枚举导致的 SIGSEGV（UCWEB 等有广告结果的 App 必现）——`_refreshAppliedState`、外部情报草稿、清扫落盘三处统一改为读取 `snapshot.rules`；ads 页清单的批量选择手势由「两指 Pan」（会被 UITableView 滚动手势抢走识别权，实际收不到）改为相册式单指长按 0.2s 后拖动：快速滑动仍是滚动、轻点仍是单选、长按拖动连续勾选/取消，拖到列表上下边缘自动滚动，可跨屏连续选择。

**1.8.6 配置改写条件化与数据出口观察**：广告配置键支持结构化条目（JSON 路径 + 预期类型 + 替换值），扁平键只改布尔/数字/开关字符串，避免同名字段误伤；`adFilterKeys` 新增 `ALL:` 组合条件语法（全部字段命中才判广告）；新增只读 `FLEXingDataFlowAnalyzer`，记录列表数据出口 selector → 条目类 → 反射字段名，ads 页外部情报菜单可查看，用于定位广告数据从哪个方法、哪个模型进入页面。

**1.8.5 插入式广告识别与配置层拦截**：新增 `FLEXingAdConfigRewriter`，对导入过外部情报配置键的 App（如红果短剧）把服务端广告开关置 0，覆盖剧集自然插入广告 / 直播间 / 商品卡；外部情报导入放宽到广告语义类名（原来只认「广告」tag，红果 136 条规则只剩 1 条）；全局方法扫描补充广告管理器插入点、数据数组 getter 增加短剧/章节/系列词；数据层过滤器支持动态注册情报 selector；控制链分析器补充列表 delegate 只读点击链（插入式广告不产生 UIControl 链）。配置改写开关在 ads 页「外部情报」菜单内，可随时关闭。

**1.8.4 广告探索规则状态同步**：全局广告探索页监听规则热重载通知，规则页 / 方法选择器 / 独立管理 App 增删启停规则后立即刷新「已添加」标记、已添加方法数与 14 维评分缓存，并保留用户当前勾选；页面重新出现时再兜底同步一次。清扫生成的精准结构规则现在标记为「已添加（仅此位置）」，不再误显示未添加，同时不影响默认勾选判断。

**1.8.3 全局广告探索批量选择手势**：全局广告探索清单新增两指拖动批量选择，与 FLEX 方法选择器一致——起始行的反向状态决定整段「选中 / 取消选中」，快速划动按行区间补齐不漏选；单指滚动与单点勾选保持不变，拖选期间抑制逐行按钮刷新、结束后统一刷新「清扫选中」计数。

**1.8.2 编译修复**：修复 `FLEXingGlobalAdScoutController` 的 ARC 指针转换错误（`calloc` 结果显式转为 `__unsafe_unretained Class *`），并补齐缺失的 `externalIntelClassNames` 属性，扫描时按 App 载入外部情报类名用于候选先验加分。

**1.8.1 编译修复**：修正 `FLEXingElementScorer` 中系统 UI 高度判定误把 `CGSize` 传给 `CGRectGetHeight` 的编译错误，改为直接读取 `size.height`。

**1.8.0 智能识别控制链与行为观测整合**：① 新增 `FLEXingAdControlChainAnalyzer`，只读枚举 `UIControl` 的文本、Target 类与 Action selector，并在智能识别中心增加「广告控制链」列表；候选需用户二次确认后才进入规则编辑器，不调用 action、不模拟点击、不自动落规则。② 补齐 D9 严格跨页面判定：宿主 `UIViewController` 类必须互不构成继承关系，才计为跨页面复现。③ 智能识别中心新增 45 秒深度行为观察入口，结束后自动重建报告，让 D7/D8/D9 行为证据参与当前元素及子树评分，退出页面即停止采样。④ 全局广告探索继续强化开屏、整屏遮罩、跳过/倒计时、横幅、插屏、悬浮与信息流配方信号；仅凭静态类名的候选最高为人工复核档。⑤ 规则联动继续校验精准规则的真实祖先链 / 窗口 / 同类序号，混合内容宿主不生成整类规则。control / 两个 Info.plist / README 同步升版 1.8.0。

**1.7.46 智能识别与全局广告探索整合修订**：① 智能识别中心把 D1–D13 计分维度与 D14 保护闸门真正展示出来，补齐评分明细、D12 只读 target/action 线索与元素地图摘要；当前目标不再无条件计入关键点。② 规则联动统一回退到类级 L2 索引，并校验精准规则的真实祖先链 / 窗口 / 同类序号，避免类级规则漏标或精准规则误挂。③ 删除规则不再自动记为「误判」；只有用户在智能识别中心明确确认后才写入 D13 负样本，避免把过期、重复、无效规则删除误当成误判。④ 外部情报库改为**默认空库**，清空编译期第三方 App 专属规则表和 per-SDK selector Hook 预设（SDK 类 / Framework 指纹仅用于识别，不执行动作）；全局广告探索页支持用户主动导入 JSON / plist（支持原始 `FLEXing.ExternalAdRules/v2` 提取格式），只提取广告类与数据层模板，不导入越狱检测、破解、会员开关或未经确认的可执行方法规则；由情报生成的规则仍默认停用。⑤ 外部情报索引读写加同步保护，扫描进度栏不再每批重复读取情报文件；取消 1.7.45 曾有的外部数据模板自动加入 UnitEngine 行为，数据模板只生成草稿 / AI 上下文。


### 外部情报库：默认空库，用户主动导入

插件源码默认不编译任何第三方 App 专属广告类、selector、开屏规则或数据层过滤规则。需要使用外部情报时，在目标 App 的「全局广告探索」页点击顶部的外部情报提示，选择「从文件导入 JSON / plist」。导入文件会复制到该 App 自己的 `Library/Preferences/flexing.externalrules.plist`，不会自动作用于其它 App。

支持两种格式：
- 原始提取格式：`FLEXing.ExternalAdRules/v2`。导入时只提取通用 SDK 类名、带「广告」标签且绑定 bundle 的类名、数据层过滤模板，以及红果专章中的广告类 / 广告配置键；不导入破解、会员、越狱检测和第三方插件开关，也不会把原始 selector 列表直接变成可执行规则。
- 归一化格式：`FLEXing.ExternalAdLexicon/v1`，字段包括 `version`、`sdkClasses`、`apps`、`splash`、`strong`、`filters`、`adConfigKeys`、`gates`。模板见 [`docs/FLEXing.ExternalAdLexicon-v1.template.json`](docs/FLEXing.ExternalAdLexicon-v1.template.json)。

外部情报只用于候选发现与草稿生成；由情报生成的规则始终以**停用状态**保存，需逐条人工核对。项目仍保留通用广告 SDK 识别预设（用于 SDK 指纹和方法签名校验），它们不是导入的 App 专属规则库。
近期重心是**全局广告探索**、**列表占位自愈**、**AI 分析包导出与回导**、**启动广告备用跳过 + 位置记忆抢跑**，以及**注入诊断与稳定性**：全局广告探索已升级到 14 维组权重评分（分档 30 / 60 / 80）、45 秒深度扫描观察窗与混合容器防误杀；广告被隐藏后残留的空白行由「列表占位自愈」（F6）在尺寸层收掉；网页广告改为纯 CSS 选择器隐藏，域名拦截入口已下线。

> **免责声明**：本项目仅用于调试自己开发或拥有授权的 App。项目不提供、也不支持会员 / VIP / 付费权益解锁等绕过付费的功能。请勿将本工具用于侵犯他人权益或违反当地法律法规的场景。

---

## 目录

- [功能特性](#功能特性)
- [外部情报库：默认空库，用户主动导入](#外部情报库默认空库用户主动导入)
- [注入侧入口地图](#注入侧入口地图)
- [规则引擎](#规则引擎)
- [全局广告探索](#全局广告探索)
- [启动广告备用跳过与位置记忆](#启动广告备用跳过与位置记忆)
- [AI 分析包与规则回导](#ai-分析包与规则回导)
- [分享（Share Extension 与三通道导出）](#分享share-extension-与三通道导出)
- [网页广告](#网页广告)
- [规则同步与全站搜索](#规则同步与全站搜索)
- [独立管理 App「FLEXing」](#独立管理-appflexing)
- [环境要求](#环境要求)
- [安装](#安装)
- [快速上手](#快速上手)
- [从源码构建](#从源码构建)
- [项目结构](#项目结构)
- [持续集成](#持续集成)
- [诊断与常见问题](#诊断与常见问题)
- [贡献](#贡献)
- [许可证与致谢](#许可证与致谢)

---

## 功能特性

### FLEX UI 集成

- 内置 FLEX4（基于 [FLEXTool/FLEX](https://github.com/FLEXTool/FLEX)），按 App 决定是否加载，支持窗口就绪 / 首次手势两种 UI 加载时机。
- 三指长按屏幕约 0.5 秒呼出 FLEX 面板；也可以配置为进入 App 自动打开。
- 可直接在 FLEX 面板中查看视图层级、选取元素、创建规则；视图树选中高亮与快照空窗口崩溃修复由构建期补丁提供。
- FLEX Globals 里并列注册五个入口：`FlexPatch 规则`、`FlexPatch — 导出AI分析包`、`FlexPatch — 对当前视图创建规则`、`FlexPatch — 识别诊断`、`FlexPatch — 规则检查`；FLEX 底部工具栏新增 `ads` 按钮进入全局广告探索。
- **统一外观（与宿主 App 解耦）**：FLEX 是注入进目标 App 的，宿主进程里的 `UIAppearance` 全局设置（`UILabel` 字体、`UIBarButtonItem` 前景色、全局 `tintColor`、透明导航栏 appearance）会把 FLEX 面板里的文字换成 App 的自定义字体，甚至让「全选 / 批量 / 全部 / 添加所选」这类按钮变成透明。现在这些按钮统一为固定系统字体（普通 15 medium / Done 15 semibold）+ 统一色板（与 `FLEXColor` 一致的系统蓝 / labelColor），并显式写死 normal / highlighted / disabled 等全状态 `titleTextAttributes`；导航栏与工具栏使用独立的 iOS 13+ `UINavigationBarAppearance` / `UIToolbarAppearance`（明确不透明底色），FLEX 窗口内文本再做字体族归一与透明色兜底，宿主 App 自身的 UI 一律不改动。实现集中在 `Shared/FLEXingUIStyle.h`（纯 `static inline` 头文件，零编译单元 / 零链接符号）；新增按钮时调用 `FLEXingStyleBarButtonItem(item, nil)`，新增页面时在 `viewDidLoad` / `viewWillAppear` 调用 `FLEXingApplyUniformAppearance(self)`。
- **提示与二次确认**：`Shared/FLEXingNoticePanel`（`FLEXingShowNotice` / `FLEXingShowConfirm`）用自绘不透明卡片 + 独立 `UIWindowLevelAlert + 100` 窗口，绕开「系统 `UIAlertController` 在 FLEX 透明窗口上只剩几个字」和「广告 SDK 悬浮窗层级更高盖住弹窗」两个问题；需要输入框的场景仍用系统 alert。

### 规则引擎

- **L1 方法层**：跳过方法、覆盖返回值、修改参数、先调用原实现再覆盖返回值。
- **L2 视图层**：隐藏、透明、禁用交互、移出视图树、倒计时归零、触发跳过控件、持久隐藏（抗 cell 复用）、坍陷信息流广告 cell 的 `contentView`（F5）。
- **L3 布局层（旧版，仅兼容保留）**：约束归零、frame 归零、列表行高归零 —— F6 已在尺寸层接管行高，新建规则不要再选，详见[动作复核](#f6-完善后动作还留着哪些1723-复核)。
- **条件拦截**：通过 `conditionKeyPath` / `conditionValue` 只在指定条件下生效，避免误伤。
- **规则管理**：启用/停用、置顶、搜索筛选、批量删除、批量设置动作、单条详情编辑、安装状态回显。

### 去广告

- **全局广告探索（ads）**：一次性扫描全部窗口的视图树，按 14 维组权重评分，只把高置信项列入清单，一键清扫并落盘为按 App 隔离的持久规则；详见 [全局广告探索](#全局广告探索)。
- **启动 / 插屏备用跳过**：默认关闭的可选开关，冷启动 10 秒窗口内以事件钩子 + 有界扫描识别并触发跳过控件，成功后记住坐标供下次抢跑；详见 [启动广告备用跳过与位置记忆](#启动广告备用跳过与位置记忆)。
- **信息流广告**：广告标记 getter 覆盖（`isAd` / `isAdvertisement` / `isPromoted` 等）、数据层广告数组过滤（`FilterAdItems`，Swift 模型不支持 KVC 时按模型类名兜底）、共用 Cell 场景只坍陷 `contentView` 而不写 `hidden` / `alpha`，避免复用带走状态。
- **广告类族记忆（自学习 + 可撤销）**：自动判定一定会有判歪的时候，尤其是数据层删条目这种重动作，所以这套判定不是单向的。插件把「已经证实是广告的类」写在**目标 App 自己的容器**里（`Library/Preferences/…admemory.plist`，注入进程写自己的容器，不碰共享配置）：来源只有两类——类名硬证据（数据层确实剔掉过广告条目）、或你在这页手动标记。**批量测试时加的规则不算证据**（那类规则常常连作用都不确定，拿它扩宽自动判定会把误判固化成长期结论）。下次同一个广告位换样式子类（大图 / 竖图 / 视频 / 图集 / 各渠道变体）时，**按类族（父链）直接命中**，不再依赖类名词表。反向的白名单优先级最高：单 App 设置「Hook 与加载 → 广告类族记忆」里可以把任何一族标为「这不是广告」，之后视图层与数据层都不再碰它，撤销即时生效、可再撤销。
- **识别诊断（几 KB 的判定证据）**：广告漏判时不用再导几十 MB 的分析包。FLEX → Globals →「FlexPatch — 识别诊断」会把这次运行的三件事打成一份小 JSON：哪些类被当成广告处理了（含祖先链）、数据出口接管了几个 / 剔掉几条 / 出口有没有「接管了却一条没剔」、以及**类名不含广告语义却被规则藏掉的类**（词表缺口最强的线索）。整份报告只有判定证据、不含完整视图树。
- **规则检查（命中 ≠ 有效）**：规则列表里的「命中 N 次」只说明钩子匹配上了，不代表广告真的消失。这一页在每次视图层命中后 0.6 秒回看一眼那个视图，给出三种结论：**有效**（看不见了、也没留空白）、**空白**（藏住了但列表行还占着高度——`hidden` 只影响绘制，行高由 delegate / layout 决定）、**无效**（命中后仍看得见，多半被列表复用重新显示）。判为空白 / 无效时会再等 2.4 秒复查一次，占位自愈把行收掉就改判有效，不会把已经修好的报成问题。只观察、不改视图；问题优先排序，点进去能看到这条规则到底做了什么、藏掉的是不是广告类。批量加过一堆说不清作用的规则时，用它把「真的在干活」和「什么都没改变」分开。FLEX 全局菜单第 5 个入口，管理 App「设置 → 数据与诊断 → 规则检查」可跨 App 看落盘结果。1.7.22 修了两处会让结论反过来的判定：宿主行现在从视图**自身**开始找（`隐藏 XXCell` 这类规则原本会被误报「有效」，实际留着整行空白）；复查时若 cell 已复用成别的 indexPath，按「未判定」记，不再把复用后的可见当成「规则无效」。管理 App 的「清除」现在会真正删掉目标 App 容器里的落盘文件。
- **信息流广告数据层过滤**：比隐藏更彻底的一层——直接把「喂给列表的数组」里的广告条目剔掉，列表根本不会为它建行（也就没有空白占位、没有隐藏后被复用的时序问题）。不认具体 App 的类名，启动时在后台枚举运行时类，接管几类「返回数组」的列表数据出口：`IGListBindingSectionController` 的 `sectionController:viewModelsForObject:`（item 级）、`IGListAdapterDataSource` 的 `objectsForListAdapter:`（section 级）、以及业务列表适配器的 `generate*ListViewData:`（虎扑 `HPADBaseRowViewModelAdapter`）。判据只认硬证据：驼峰边界上的 `AD` 整词（`HCMainListADViewModel` / `GDTNativeAd`）与广告 SDK 前缀（`HCAD` / `GDT` / `BUAD` / `CSJ` / `Pangle` / `Noah` / `Sigmob` …），**刻意不用 `recommend` / `banner` / `sponsor` 这类宽松词**——那一层是「选锚点」，判错只影响一条规则；这里删对象，判宽了会把正常推荐条目整屏删光。返回非数组（或数组里没有广告）一律原样返回，保持对象身份。跟随「去广告 / Hook 规则」总开关，零常驻扫描。
- **信息流广告视图兜底隐藏**：规则锚点只能覆盖「采样到的那一种广告样式类」，同一广告位换个素材类型（大图 / 竖图 / 图集 / 视频）就换一个子类渲染，规则随之失效——表现为「大多数时候能屏蔽，偶尔又冒出来一个」。本模块不认具体类，启动时在后台枚举运行时类，只挑「类名带广告语义」且不是 Cell 的 `UIView` 子类族根，给 `didMoveToSuperview` 装类级钩子：这类视图一旦进入某个带 `contentView` 的 Cell 子树就 hidden 掉自己，行高由 F6 在尺寸层收掉（内容回来自动还原）。广告 Cell 类一律跳过（共用 Cell 被 `hidden` 后复用到普通行会整行消失，那是 F5 受控坍陷的职责）；全屏广告视图挂不到 Cell 上，不归本模块管。跟随「去广告 / Hook 规则」总开关，零常驻扫描。
- **列表占位自愈（F6）**：广告藏起来之后那块空白由它在**尺寸层**收掉——不识别广告、也不依赖规则，只看「整行确实什么都看不到却仍占高度」。四条尺寸通道：`preferredLayoutAttributesFittingAttributes:`（collection self-sizing）、`systemLayoutSizeFitting:`（UITableView 自适应行高）、`collectionView:layout:sizeForItemAtIndexPath:`（IGListKit `IGListCollectionViewLayout` / 固定尺寸 FlowLayout 这类**根本不问 cell 要尺寸**的布局）、`tableView:heightForRowAtIndexPath:`（delegate 直接给行高的 UITableView —— 此时 cell 的 self-sizing 完全不参与布局，只装 cell 钩子收不掉，必须接管 delegate）。后两条按列表实例 + indexPath 记账，确认后返回 0 高并主动让布局重排，数据快照变化时逐条验下标，宁可短暂还原也不误收真实内容。**隐藏即收**：规则 / 兜底隐藏亲手藏掉某行内容的瞬间，会直接把这一行登记成「已确认空白」（扫描只看可见 cell，被藏掉的行走完 3 次确认要 1.8s，滚过去就先看到一块空白），下一帧布局高度就归零（1.7.21 起表格行也走这条，之前遇到 `UITableViewCell` 会直接跳过，白等一轮扫描）。绝不压 `contentView`；连续判空才收紧、内容一出现立刻还原，可重新播放/滚动不闪烁；启动后先按 0.2s 连扫 6 轮压缩首屏空窗；扫描按容器去抖、列表容器带弱引用缓存（不再每 0.6s 重走整棵视图树），重排请求也按列表去抖并延到下一 runloop，避免信息流滚动掉帧。默认开启，总开关在「设置 → 默认规则」，单 App 可在应用设置里覆盖。**整屏单页不碰**：照片浏览器 / 全屏翻页器刚弹出时，图片还在下载，内部 `scrollView` 尺寸为 0，这一行与「空白占位」长得一模一样；一旦被收成 0.01 高，图片加载完也没有机会再长回来（表现为「点开大图，全屏显示一秒后自己消失」）。所以这一行只要「高度接近整屏」或「所在列表是满屏横向翻页器（`pagingEnabled` + 横向 FlowLayout / 只有一屏内容）」就一律放行；cell 子树里带可缩放 `scrollView`（捏合放大）的也放行——空白只代表图片还没下载完。

  **1.7.22 严密性收敛**：把「什么行不许收」收进**唯一准入闸门**，五条尺寸出口 + 三条记账入口一律先过它（此前判据散在八处，每加一条通道都可能漏复制，1.7.20 的照片浏览器误收就是这么来的）；修掉「收成 0.01 后子视图被压成 0 高、判空把坍陷结果当成没内容、行再也长不回来」的自锁；行记录补 45 秒存活期 + cell 类名校验（下拉刷新 / 顶部插入导致 indexPath 错位时立刻撤销旧记录，不会把正常帖子收掉）；诊断包新增 `protectedBy`，写明这一轮被哪条判据放行了几次。尺寸来源钩子改为先登记记录再换 IMP，并校验方法参数个数，避免接管瞬间退到父类尺寸或 ABI 不匹配。

  **1.7.23 性能护栏（针对 1.7.7~1.7.10 那类「影响 App 使用」的卡顿）**：那次的根因是主线程定时器跑全类表扫描 + 批量替换第三方 SDK 的通用动词方法，叠加高频布局遍历，且**没有任何上限**，只能靠用户反馈发现。现在给所有热路径加了预算与可观测性：单轮 F6 扫描超过 4ms 就自动跳过接下来 2 轮（快扫阶段不跳，首屏消闪不受影响），用户正在拖动/惯性滚动时绝不重走整棵视图树（沿用弱引用容器缓存），扫描抛异常只记账不把宿主 App 带崩；诊断包 `modules.placeholderHealer.perf` 输出 `lastTickMs` / `maxTickMs` / `overBudgetTicks` / `budgetSkips` / `scrollSkips` / `tickExceptions`。另外三处纯性能修复：`PersistentHidden` 的类级 `layoutSubviews` 钩子把同一实例重复排队的占位回收合并成一个主队列任务（滚动时每秒几十次 layout 不再堆满相同 block）；`AutoCleanAdSubviews` 与 `FilterAdItems` 的类名判定按「类名 + 关键词」缓存（原来每次布局对上千子视图重复做 `NSStringFromClass` + 分词）；Swift 模型 KVC 全失败的类确认一次后直接走类名兜底，不再为每个条目连抛 7 个 `NSException`。整类枚举（视图兜底 / 数据层过滤）本来就在专用串行后台队列，不在主线程。

  **1.7.24 越用越顺手：整链答案表 + 失效凭证**：像「2、9、1、0、3 比大小」比熟了一眼就能套答案 —— 只要数字没变，就不必逐个重比。插件里「列表每次刷新都把整个数组重新判一遍」正是这种情况：信息流数据层把判定结论按类名缓存，稳态下每个数组元素只剩一次缓存查询。答案表按「输入会不会变」拆成两层：
  - **第 1 层 · 纯类名硬证据**（自身 + 父类链 3 层）：输入只有类名，词表编译期写死、继承链运行时不变，答案**永不失效**、也**不跟随 App**（`HCADxxx` 在哪个 App 都像广告），任何时候都不清空。
  - **第 2 层 · 整链结论**（白名单 → 类名硬证据 → 记忆族兜底）：依赖本 App 的记忆快照，带「记忆版本号」。用户标记「这不是广告」/ 撤销白名单 / 插件新学到一个族根，版本号自增，旧答案整体作废重算；重算只重走白名单和记忆查表，第 1 层直接套用，不重复做 `NSStringFromClass`、驼峰分词和父链遍历。只有**真的换了 bundle** 才清第 2 层：注入进程是「一个进程一个 App」，管理 App 是独立进程、不编译数据层，所以在管理 App 里切换目标 App 不会碰到它；关掉再打开数据层开关属于同一个 App，答案**原样保留**，不会因为开关就把攒下的效果丢掉。

  顺带修掉一个真实缺陷 —— 旧版内层类名缓存永不过期，新学到的族根对「已经判过一次 NO 的类」要等冷启动才生效（那是越用越固化，不是越用越顺手）。F6 的「隐藏广告信号」类判定同样按类缓存（同第 1 层：真·不变输入）。诊断里 `modules.feedAdDataFilter.answerTable`（`countLimit` / `hits` / `misses` / `hitRatePercent` / `memoryGeneration` / `nameAnswerHitRatePercent`）与 `modules.placeholderHealer.perf.classVerdictHits/Misses` 能直接看到命中率随使用上升。三张表都用线程安全的 `NSCache`，命中路径完全无锁。

  **关于冷启动**：跨启动、按 App 落盘的「熟练度」是 `admemory.plist`（广告类族记忆，换 App 不清、撤销不加回），它已经持久化了；答案表只负责进程内不重复算。冷启动后要重算的只是「每个类一次」的类名分词，而类名硬证据为 YES 的类早已写进记忆，剩下 NO 结论是纯 C 字符串比较 —— 几百个类合计毫秒级一次性开销。为省这点开销再落盘一份结论，就得引入新的失效管理与文件权限处理，反而增加「点歪」的面，不划算。

  **明确不做**：不把「规则检查判为无效」自动写成答案（会把批量测试规则的误判固化，证据口径仍然只有类名硬证据 + 用户手动标记），不把 F6 的「这一行是空白」跨启动缓存（它的输入是运行时状态，不是不变的数字），也不新增任何全类表扫描或常驻定时器 —— 热路径仍受 1.7.23 的 4ms 预算与滚动期护栏约束。

  **1.7.45 外部情报接入红果专章 + 详细类广告种子通用化**（其中「外部数据模板自动加入 UnitEngine」行为已在 1.7.46 取消，改为只生成草稿 / AI 上下文）：① 生成器改为读取 v2 顶层 App 专章（如 `hongguofn`），把人工复核过的 `adClasses`（红果 26 个，含 `SSBizAdConfigHelper`、`BDADStoryAdManager`、`SSShortVideoMUnionAdService` 等）并入 app 词库，把 `adConfigKeys`（76 个，如 `enableHomePageFeedAd`、`shortVideoAdEnable`、`is_global_ad_available`）并入数据层字段词库；不再因为标签写成「界面净化」而整段丢掉。② 新增 `FLEXingExternalLexiconAdConfigKeysForBundle`，词库诊断输出 `bundleAdConfigKeyCount`，容器热更新同样支持 `adConfigKeys`。③ 学习型判据自动把这些配置键加入候选池，由分离轮次决定是否真正进入过滤。④ `FLEXingAIContextBuilder` 的详细类种子新增「外部词库 App 广告类 + 已有规则里的广告类」，即使当前页面没引用也不会被 900 上限裁掉——红果这类数据层插入广告（`BDADShortVideoCommonAdManager` / `adItemGap` / `isAdShowing`）现在能进入智能识别与 AI 校验。control / 两个 Info.plist / README 同步升版 1.7.45。

  **1.7.43 审查闭环：钩子仲裁、跨启动降级与防误伤**：① 新增 `FLEXingHookRegistry` 全局钩子仲裁——以 `(class, selector, isClassMethod)` 为 key 记录 baseIMP 与 owner 栈，安装返回「安装前实现」保持链式调用，卸载只摘自己的 owner；不在链顶时先标记 revoked，绝不把别人的钩子覆盖成过期实现，诊断 `modules.hookRegistry.conflictCount` 可直接看到多模块踩同一 selector。开屏终结、整页广告位接管、数据层过滤三处已接入。② 整页广告位接管补跨启动降级：按「模块 + App + 版本」落盘 `disabledClasses` 与 pending/stable 状态，装钩后 8 秒内异常退出则下次冷启动停用该模块，版本升级后自动重试；主动 stop 不算崩溃。③ S2 定时器 fire 前校验 action 语义（`countdown/tick/remain/left/time/timer` 白名单），并在屏上能看到倒计时时要求数字真的变小才继续，避免把埋点 / 轮询 / 心跳的 1 秒重复定时器连着点 15 次。④ 外部情报库支持容器热更新：`Library/Preferences/flexing.externalrules.plist` 的 version 高于内嵌表且 sdkClasses 为非空数组才覆盖，否则继续用内嵌兜底，诊断输出 `overrideLoaded / overrideVersion`。⑤ 规则健康检查：按 App 版本累计无效次数（`badRuns`），连续 2 版无效或单版本无效占多数时标「待复查 / 建议停用」，规则检查列表支持左滑一键停用，诊断包新增 `retireCandidates`。⑥ 数据层判据加线上影子采样：新判据 YES、旧判据 NO 的类按类名去重计数，写入 `modules.feedAdDataFilter.shadowSamples`，用于判断新增判据在实际 App 里的覆盖是否值得维持。control / 两个 Info.plist / README 同步升版 1.7.43。

  **1.7.42 启动广告从「盖住画面」升级为「时间失效 / 不启动」**：① 新增时间层控制点——`countdown / remainingTime / adTime / skipSeco / tick / timerFire` 等选择器进入方法控制点识别；setter 支持浮点参数置 0，getter 返回 0，`void` 的 tick / countDown 计时驱动**不生成建议**（跳过会把倒计时冻住、开屏永不结束），但 `skipCountdown / endCountdown` 这类「立刻结束」动作保留；对象型返回也不自动生成。② 根除层补充 `requestLaunch / loadLaunch / launchAdRequest / fetchAd / startRequest / shouldLaunchAd` 等请求/预加载命名。③ 开屏类方法控制点统一抬权到 92+ 并排在最前（全局扫描有 120 条上限，旧逻辑会把开屏建议排在几十条信息流数据层建议之后直接截掉）；开屏类每个类多留 3 条建议，避免「倒计时」被 maxCount=3 截断。④ 清扫时若存在真正的开屏根除点（倒计时归零 / 拦截请求 / 结束动作），**启动广告不再写类级隐藏规则**，改为自动并入这些方法级 L1 规则并落盘——只拦埋点、纯统计的 helper 不计入，仍保留隐藏兜底。⑤ `FLEXingLaunchLifecycleAnalyzer` 增加 `timeUp / countdownEnd / countdownFinish / skipAd / closeAd` 等「倒计时走完即结束」落点。control / 两个 Info.plist / README 同步升版 1.7.42。

  **1.7.41 全局广告探索：开屏与明显广告优先，模糊候选降档**：① 开屏判定不再绑死「独立窗口 / 高层级」——整屏（面积 ≥0.72、不在滚动列表、不在 Cell 内）且带跳过 / 倒计时，或类名命中开屏命名，即归为 `Launch`，主 window 里铺满整屏渲染的开屏也能出现在「启动广告」分组；开屏类名补充 `StartView / StartAD / StartPage / OpenAd / ColdStart` 等国内命名。② 明显广告加成：广告 SDK 类 + 广告标识文本叠加 +6，消除 78 分卡在推荐线附近的抖动。③ 模糊候选降档：只有几何 / 形态证据（横幅尺寸、悬浮小窗、贴边、大图、异构模板）而没有任何语义 / SDK / 文本 / 跳过证据的候选钳制到 59 分以下，只留观察档，不再给推荐。④ 开屏候选不再被「混合内容宿主 / 通用复用模板 / 广告与正文混排」误扣分（主窗口整屏开屏同样满足大面积 + 含大图）。control / 两个 Info.plist / README 同步升版 1.7.41。

  **1.7.40 启动跳过收尾即停 + 只对开屏窗口注入**：修复「中国移动首页信息流下滑闪退」与「启动广告跳过没用」两件互相纠缠的事。① **收尾仍在注入**：33 轮窗口的最后一轮先 `disarm` 再继续把这一轮扫描 + 合成点击跑完（`FLEXingScoutTrySkipVisibleLaunchAd` 也完全不看是否已武装），时间正好落在启动后约 10.5 秒——用户此时正在下滑首页信息流；现在窗口结束立即 `return`，未武装时入口直接返回 `NO`。② **注入范围过宽**：关闭词 / 无文字右上角按钮 / 广告类名关闭方法 / OCR 坐标点击 / HID 此前对所有窗口生效，首页信息流里的横幅「×」也会被点，等于替用户在滚动列表里乱点；现在注入类通道只允许在「提升层级窗口 / 广告类名窗口 / 盖在主窗口上的铺满整屏开屏容器」，且任一滚动容器处于拖动 / 减速 / 跟踪时一律不注入。③ **HID 兜底签名错误**：`IOHIDEventCreateDigitizerEvent` 按 12 参数、`…FingerEventWithQuality` 按 float 且多塞一个 eventRef 声明，与真实公开签名（15 / 19 个参数、`IOHIDFloat` 在 64 位上是 `double`）不符，寄存器错位后造出来的是坏事件，HID 通道等于没点；现已按公开签名改正。control / 两个 Info.plist / README 同步升版 1.7.40。

  **1.7.39 占位收回后不再「又出现」**：修复用户反馈的「空白占位塌陷收回后再度出现空白占位」（UC 首页信息流偶发，停留观察即可看到收回后又弹回，重启后不一定复现）。F6 的行记录有三条会被瞬时状态误删的路径，删掉记录就等于把刚收掉的行还原成空白，下一轮再收一次：① **条目变少就整批删** —— 信息流翻页时宿主常裁掉屏幕外的旧行（行数由多减少），旧逻辑 `newCount < oldCount` 直接清空该列表全部记录，所有已收掉的空白行一次性弹回；现在只删「新下标已越界」的记录，仍在范围内的下标继续保留。② **瞬时空快照** —— `reloadData` / 数据源重建 / 切频道中间态会短暂读到 0 个分区，旧逻辑据此判定所有记录失效；现在遇到空快照先跳过这一轮校验，等非空快照再验。③ **广告重新可见被当成「内容回来了」** —— 视频广告刷新素材或 cell 复用重绑时，被规则藏掉的广告会闪现一帧可见，旧逻辑立刻撤销记录；现在只有「可见内容里出现广告类视图」时保留坍陷并刷新记录存活时间，非广告的真实内容才还原。control / 两个 Info.plist / README 同步升版 1.7.39。

  **1.7.38 关闭开关立即还原规则效果**：修复「首页关掉开关后规则看起来仍在生效，且不同 App 表现不一致」。根因是撤销授权只卸载规则表与还原方法 IMP，没有撤销**已经写在视图实例上**的 `hidden` / `alpha` / 交互状态与占位坍陷：仍留在屏幕上的旧视图继续保持被规则改过的样子（看起来没关），而重新创建的视图正常（看起来关了）。现在规则隐藏前记录原值，兜底隐藏模块同样登记，卸载全部规则的最后一步遍历窗口树按原值还原外观并撤销占位回收；备用跳过也纳入 `PatchesEnabled` 闸门，总开关关闭后不再扫描或合成点击。control / 两个 Info.plist / README 同步升版 1.7.38。

  **1.7.37 首页总开关与单 App 网络遗留状态修复**：① 首页 App 开关改为真正的总开关：同时写入 `Enabled`（FLEX UI）与 `PatchesEnabled`（规则），只有两者都开启才显示“已启用”；关闭后 FLEX 和规则都会停止准入，有规则的 App 仍保留在首页便于重新开启。② 修复个别 App 持续无网络：旧版自动开启通过 FLEX setter 将 `com.flex.FLEXNetworkObserver.enableOnLaunch=YES` 写入宿主自己的 `NSUserDefaults`，所以即使删除 FlexPatch 自动调用，FLEX `+load` 仍会读取该遗留值并安装网络钩子。升级后在首次 `dlopen(libFLEX)` 前一次性清为 NO，并用独立标记保证只清理一次；不删除 FLEX 网络功能，之后手动开关不受影响。control / 两个 Info.plist / README 同步升版 1.7.37。

  **1.7.36 剔除自研网络监控自动开启逻辑**：按用户确认，完整保留 FLEX 自带的 `Network History` / `FLEXNetworkObserver` 及其手动开关，只删除 FlexPatch 自己添加的启动自动开启链路：移除 `Tweak.xm` 的 `enableNetworkMonitoringIfPossible` 与初始化调用、`Shared` 的 `FLEXingNetworkMonitoringEnabled` 和 `NetworkMonitoringExplicit` 偏好，不再由插件主动调用 `setNetworkDebuggingEnabled:YES`。旧共享 `NetworkMonitoring` 键也不再读取；FLEX 自身功能与宿主网络行为不因本次改动被额外拦截或禁用。control / 两个 Info.plist / README 同步升版 1.7.36。

  **1.7.35 首页排序 / 准入展示 / 滚轮首帧与网络稳定性**：① 首页顺序改为持久化自定义顺序，不再随 Updated / 异步刷新乱动；支持长按整行拖动，新 App 只追加末尾，纯排序不发 Darwin 热重载。② 首页展示恢复为「有规则 ∪ 应用加载勾选」，`PatchesEnabled=NO` 只表示未启用、不再从列表消失，可直接重新打开。③ 滚轮 cell 在创建和 `willDisplayCell` 阶段即应用中心距离对应的缩放 / 透明度，修掉首帧 1.0 → 0.84 的先大后小。④ 修复插件导致部分 App 无网络：旧版默认开启并自动落盘 FLEX 网络监控，向宿主注册 `NSURLProtocol` / swizzle `NSURLSession`；现默认关闭并忽略旧自动开启值，只有 `NetworkMonitoringExplicit=YES` 才启用，带证书固定 / 网络防护的 App 不再被初始化副作用断网。⑤ 智能识别中心不再在后台线程遍历 UIView / CALayer、读取列表 delegate / dataSource 或对宿主对象执行 KVC；报告构建改到主线程并延至 loading 首帧之后，修掉部分 App 因 UIKit 竞态打开即闪退的问题。control / 两个 Info.plist / README 同步升版 1.7.35。

  **1.7.34 多 App 主线程闪退修复（FLEX 符号冲突）**：用户反馈多个 App 闪退，崩溃日志（UC 浏览器等）主线程 `EXC_BAD_ACCESS / SIGBUS / KERN_PROTECTION_FAILURE`，栈顶 `FLXWindowClass + 0` ← `FLEXingAttachEntryGestureToWindowIfNeeded` ← `FLEXingFLEXUIDidBecomeAvailable`。根因是**动态符号冲突**：`Tweak.xm` 的 `FLXWindowClass` 为能被 `FLEXingLazyLoadController` 跨编译单元 `extern` 而声明成非 `static`，随之被导出进动态符号表；当 FLEX 已被其他 tweak 预先加载时，`%ctor` 的 `flexAlreadyLoaded` 分支与 LazyLoad 的 `alreadyLoaded` 分支都以 `dlsym(RTLD_DEFAULT, "FLXWindowClass")`（`handle==NULL` 时等价）解析符号，全局搜索**先命中本 dylib 自己的同名变量（数据对象）而非 libFLEX 的函数**，把变量地址当函数指针，调用即跳到数据页触发 NX 保护。`FLXGetManager`/`FLXRevealSEL` 因是 `static` 不导出而幸免（故 `manager`/`show` 正常、未先崩）。修复：给 `FLXWindowClass` 加 `__attribute__((visibility("hidden")))`——保留同 dylib 内跨编译单元链接，但不导出，`dlsym` 只会命中 libFLEX 真函数；改一处，`%ctor` 与 LazyLoad 两条路径同时根治。control / 两个 Info.plist / README 同步升版 1.7.34。

  **1.7.33 CI 链接修复（.m/.xm 跨语言符号）**：1.7.32 推送后 arm64 链接失败，4 个 undefined symbols 全是 `.m`（C 链接）与 `.xm`（C++ 链接）跨编译单元引用自由函数、声明/定义缺 `extern "C"` 导致名字修饰不一致（链接器对 `FLEXingShowNotice` 已明确提示 "declaration possibly missing extern C"）。修复：① `Shared/FLEXingNoticePanel.h` 的 `FLEXingShowNotice` / `FLEXingShowConfirm` 声明加 `extern "C"` 包裹（`Tweak.xm` 以 C++ 引用、`FLEXingNoticePanel.m` 以 C 定义）；② `Patches/FLEXingRuleInstaller.h` 的 `FLEXingSetPatchRulesActive`（weak）声明加 `extern "C"`（定义在 `Tweak.xm`，被 `FLEXingRuleInstaller.m` 以 weak 引用）；③ `Tweak.xm` 中 `FLEXingFLEXUIDidBecomeAvailable` 定义、④ `SpringBoard.xm` 中 `FLEXingInstallStatusBarEntryHooksOnce` 定义加 `extern "C"`（两者均被 `FLEXingLazyLoadController.m` 以裸 `extern` 引用，无公共头）。写法对齐项目已有的 `FLEXingConfig.h` / `FLEXingAppConfig.h`。其余被 `Tweak.xm` 引入的头（UIStyle / RuleBridge / RuleStore / LaunchGuard / LazyLoadController / ViewEngine）经核查无顶层自由函数声明，`FLEXingProcessIdentity.h` 全是 `static inline`（不产生外部符号），故无同类隐患。control / 两个 Info.plist / README 同步升版 1.7.33。

  **1.7.32 审查收尾（验证 + 补完未修复项）**：复核审查报告第 6 节标记的「已修」项均已真实落地（F1-1 / F1-2 / F1-3 / F1-5 / F1-7 / F1-8、F2-1～F2-11、F3-1～F3-3），补完三处此前未修复的问题。① **采集页进度定时器双触发（F2-15）**：`scheduledTimerWithTimeInterval:` 已把定时器加进 default mode，再 `addTimer:forMode:NSRunLoopCommonModes` 会让它在 default 下每周期触发两次——「已用时」走得飞快、20 秒上限提前命中。改用 `timerWithTimeInterval:`（不自动入 RunLoop）只手动加一次 CommonModes，default 与滚动 tracking 都能触发且每周期只触发一次。② **海报拦截 present 热路径零分配（F2-14）**：`shouldSuppressViewController` 装在 `UIViewController` 上、每次 present 都判一次，原用 `NSStringFromClass` + `lowercaseString` + `containsString` 每周期分配两个临时 NSString；类名是纯 ASCII，改为拿 `class_getName` 的 C 字符串做大小写不敏感子串匹配，行为不变、零分配。③ **注入诊断 trace 总开关（F1-4）**：此前设置 / 信息等每个被注入的 UIKit 进程（含未准入）都会往自己容器写启动 trace；新增 `FLEXingDiagnosticsEnabled`（默认开、进程内缓存、运行中切换下次冷启动生效；沙盒 App 读不到共享偏好时按默认开），`FLEXingTraceLaunch` 关闭时零 IO 直接返回，设置页「数据与诊断」末尾加对应开关。control / 两个 Info.plist / README 同步升版 1.7.32。

  **1.7.31 全量代码审查修复（注入范围 / Hook 写法 / 越狱兼容）**：按审查报告的严重度逐条处理。① **Logos 钩子分组**：`Tweak.xm` / `SpringBoard.xm` 的 `%hook` 全部收进 `%group`，不再在 `%ctor` 之前就装进进程；`%ctor` 第一条语句就是 `FLEX4BetaIsShareServiceProcess()` 判定并直接返回，其余钩子只在通过准入门禁后由幂等的 `…HooksOnce` 函数 `%init`（重复 `%init` 会让 `%orig` 指向自身而无限递归），FLEX 延迟载入的路径同样走这几个入口。② **网页广告钩子不再在 `+load` 里装**：`FLEXingNetworkAdBlocker` 的 WKWebView init 替换移到 `+initialize` 之后的 `armHooksIfAllowed`，进程范围（`.appex` / `PlugIns` / `.xpc` / 未授权 bundle）统一由 `Shared/FLEXingProcessIdentity.h` 判定，注入侧与管理侧共用一份语义。③ **热重载 / 停机全部回主线程**：规则重载改为「后台队列只读盘 + 分类，主线程做钩子翻转」，`FLEXingPullPosterGuard` / `FLEXingPlaceholderHealer` / `FLEXingViewEngine` 的 `stop` / 还原钩子自动切主线程；钩子入口把原始 IMP 读进局部变量再调用，持久规则的查表放进 `_lock`。④ **注入进程绝不 read-modify-write 共享偏好**：Force Open 启动日志、元素选取消费标记、启动守卫状态全部改写本进程容器 `~/Library/Preferences/`，管理 App 通过容器镜像读取；安全模式带 10 分钟自动过期（`safeModeEnteredAt`），避免沙盒里首次写失败被当成「反复崩溃」锁死。⑤ **Hook 写法**：`OBJC_ASSOCIATION_ASSIGN` 裸挂视图改为弱引用盒；`object_getIvar` 解引用改为 KVC + `@try`；给类装方法先 `class_addMethod` 再替换，绝不改到父类；广告 SDK 预设校验用 `class_copyMethodList` 沿父链比对，不再触发 `+initialize`；dyld 新镜像回调去抖 0.3 秒，挂起规则不再有「最大重试次数」上限。⑥ **越狱兼容**：`postinst` 优先 `uicache -p /Applications/FLEXingManager.app` 精确注册（失败才回退 `-a`），`lsd` / `SpringBoard` 用 SIGTERM 而非 `-9`，探测 `JBROOT`、每步失败原因打到 stderr；`Makefile` 在打包前核对 `control` 的 `Architecture` 与 scheme 一致。

  **1.7.30 控制范围回到开关 + F6 三道护栏**（用户实测：中国移动「插件开关关着、零规则」仍跑起了列表占位自愈，空白被收回后继续下滑即闪退）：两个独立缺陷。**一是准入**：`FLEXingIsBundleAdmittedForPatches` 把 `Force Open` 当成补丁授权直接 `return YES`，于是在 Force Open 列表里点过一次的 App 永久准入 —— 之后再关开关也照旧注入；现在 Force Open 只负责「把 FLEX 面板压进去」，补丁必须走 `Applications` 条目（`FLEX4BetaSetForceOpenBundle(YES)` 本身会写 `Enabled=YES`，所以 Force Open 过又没动过开关的 App 仍走 `Enabled` 兜底被准入）；trace 的 `settings` 增加 `admitReason=`（`granted:PatchesEnabled` / `denied:Enabled=NO` …），下次「开关关着还在注入」不用再猜是哪道闸门开的。首页列表改为**只列已准入的 App**（`Enabled=NO` 且 `PatchesEnabled=NO` 的不再出现在「已添加应用」里，规则仍在磁盘上，重新勾选即恢复）。**二是 F6 的启动时序**：自愈原先在「规则快照」之前启动，注释写的是「没有规则不该由自愈去猜测」，代码却把调用放在了 `snapshot.rules.count == 0` 早退之前。现在冷启动与热重载两条路径都改成**有启用规则才启动、规则清空即 `stop` 并还原尺寸钩子**；自愈内部再加一道自己的规则闸（`_bundleHasEnabledRules`，启动时判一次、每 3s 复查），调用方漏了也跑不起来。**三是自愈判据**：① **加载中豁免** —— 子树里有 `UIActivityIndicatorView` / `UIRefreshControl`、有正在运行的图层动画（shimmer 扫光）、或类名带 skeleton/shimmer/loading/placeholder 的行一律放行，收到就撤销旧记录。这类「整行看不到内容」是内容还没到，不是广告被藏出来的空位，收掉它等于骗宿主「这行没人要」，分页阈值与插入记账随之错位，正是「空白收掉了、继续下滑就崩」的成因；② **单容器坍陷上限 12 行** —— 撞到上限说明判据已经把正常内容当空白，此时停手而不是继续收；③ **表格空更新不再在滚动中执行** —— `beginUpdates/endUpdates` 与宿主分页插入交错会搅乱 UIKit 的批量更新事务（`@try` 只能兜住异常、兜不住被污染的更新状态），现在拖动/惯性期一律延后到停稳后重试。诊断新增 `ruleGate`（`passed` / `stops`）与 `guards`（`loadingSkips` / `rowLimitHits` / `maxConfirmedRowsPerContainer`）。

  **1.7.30 同轮排查（举一反三：同构缺陷一共 6 处，一起收掉）**：修完上面两条后按同一套判据把整个注入链过了一遍 ——「门禁只做在一条路径上」「改了宿主状态却没人负责收尾」「在非主线程 / 非窗口 / 批量更新中动 UIKit」。① **门禁顺序**：兜底隐藏、数据层过滤、海报拦截三处启动排在「启动守卫检查」**之前**，于是安全模式的语义（暂停该 App 全部规则）刚判出来就 `return`，三个模块已经武装完毕 —— 进安全模式照样藏广告、照样删列表条目。现在安全模式先判先退，模块一个都不启动。② **停机清单只有一份**：抽出 `_teardownAllModules`（卸 L1/L2/L3、关网络层、停自愈 / 兜底隐藏 / 数据层过滤 / 海报拦截 / 命中统计、清 onViewAppear 队列），撤销授权、安全模式、全部卸载三条路径共用；此前撤销授权忘了停海报拦截，安全模式根本没停过任何模块，零规则时忘了停兜底隐藏。③ **热重载也判安全模式**：原来只有冷启动判，运行中任意一次 Darwin 通知（保存规则 / 切订阅 / 改设置）都会把规则整套装回去，等于进安全模式后随手改条规则就回到「可能继续崩」。④ **兜底隐藏与 F6 同生共死**：视图层只做 `hidden`，被藏出来的高度**只有 F6 会收**；F6 一旦按「有规则才启动」收紧，零规则 App 里就会「广告没了、位置还在」留一个永久空白洞（视口高度变了，宿主懒加载阈值照样错位）。现在两者同门槛启动、同门槛停止，模块内部也各有一道同样的规则闸（`FLEXingRuleStore hasEnabledRulesForBundle:` 统一口径）。⑤ **F6 的恢复路径**：`stop` / 卸载后要把收掉的行「长回去」，原实现直接对每个容器 `beginUpdates/endUpdates`／`invalidateLayout` —— 而 `stop` 常常从**后台串行队列**进来（热重载、撤授权），容器可能已离开窗口、宿主可能正在分页插入、手指可能正在拖。这与「收行把宿主弄崩」完全同源，现在统一改走 `_requestInvalidate:`（入口即保证主线程 + 容器在窗口上，表格空更新滚动中延后 + `@try`）。⑥ **网页广告钩子的进程范围**：`FLEXingNetworkAdBlocker +load` 无条件替换 `WKWebView` 的两个 init IMP，**任何**被注入进程都动到宿主 WebView 创建路径，哪怕未授权、一条网页规则都没有。加进程闸（`.appex` / `PlugIns` / `Extensions` / `.xpc` / 未授权 bundle 一概不装）。⑦ **`flexpatchRulesActive` 不再是「走到这里就 YES」**：改为「授权 + 非安全模式 + 确有启用规则」三条件计算，并新增 weak 回调 `FLEXingSetPatchRulesActive(BOOL)` 供 installer 在热重载 / 卸载时同步翻转（否则零规则启动的进程在运行中加规则后，L2/L3 要等重启才生效）。诊断与日志口径不变，`admitReason=` / `ruleGate` / `guards` 继续可用。

  **1.7.25 整页广告位 + 两处稳定性修复**：UC 小说翻页时某些页夹全屏广告，即使隐藏广告仍整页空白。分析包给出的证据是 `NBSmoothTurningViewController` 的 `containerScrollView` 用 ~60000pt 超宽 contentSize + 3 个复用页容器（x=58890 / 59278 / 59670）做虚拟无限翻页；中间那页 `NBContentPageView` 的正文容器是空的，整页由 `UCNBExtendTouchAdView`（390×696）+ `NANativeTemplateView` 穿山甲素材铺满，`NBContentViewController.isFullAdOrCommentPage` / `isContentFullPageModel` 也在旁佐证。**根源是广告独占一「页」，不是列表里的一「行」**：页槽位由 `pageDataSource` 决定，视图层 `hidden` 与 F6 的 cell 行高坍陷都碰不到它，所以隐藏广告必然留下空白页。为此新增**整页广告位索引**：分析包顶层 `fullPageAdSlots`（页容器 / 滚动容器 / 广告覆盖视图 / `bodyContainerCount` / `f6Applicable:false` / `remedy`），`coverage.recommendations` 直接写明「不要再为此加隐藏 / 归零规则」；规则检查把落在整页广告位上的隐藏判为 `blank`（结构性留白，不再误报「有效」），详情页与识别诊断同步说明。**明确的边界**：插件不改 `contentOffset` 做自动跳页 —— UC 翻页器有 `itemBeginPoint` / `resetScrollViewContentSize` 等进度记账，强改偏移可能跳章或来回弹，收益不抵风险；真正解法是数据层把该页从页序列剔除；插件不提供通用整页跳过能力，目前只能逐 App 定向分析或让用户自行使用 App 内「免广告」。另修两处稳定性：FLEX 的 `FLEXTabList` 在转场中把 nil 快照塞进 `NSMutableArray`（`replaceObjectAtIndex:withObject:`）导致 UCWEB 的 `SIGABRT` —— `flex-snapshot-nil-fix.patch` 补上 `FLEXUtility.previewImageForView:` 与 `FLEXTabList` 双保险（含 index 越界）；采集页「一句话描述」是多行 `UITextView`、键盘没有收起入口，底部导出按钮被遮住，现加「完成」工具条、点空白 / 拖动收键盘、键盘高度补进 `contentInset`。

  **1.7.29 死代码清理：移除整页广告页跳过**：1.7.26 / 1.7.27 试做的「整页广告页跳过」不是通用能力 —— 判断「这一页是广告页」只能靠 App 私有方法名 / getter 词表 / 广告类名猜（F6 能通用是因为它完全不认广告、不认 App，只判 UIKit 结构），UC 空白页两轮实测都没修好。更严重的是它在后台串行队列遍历 `objc_getClassList` 全类表并逐类调 `class_getInstanceMethod`，会触发 `resolveInstanceMethod:` / `+initialize`，导致静听 / 茄子启动期 `EXC_BAD_ACCESS`、菜鸟 `_LSDefaults` 的 `dispatch_once` 与主线程互等 → 20s watchdog `0x8BADF00D`（三份 `.ips` 里同一个 `FLEXing.dylib` UUID、队列 `com.flexpatch.pageslot.healer`）。1.7.28 先熔断下线，本版把模块文件、开关与偏好键、诊断字段、全局 / 单 App 设置页入口、启动链与热重载调用、相关文案全部删除，代码里不再留任何空转桩。保留的只有纯采集、无 hook 的 `fullPageAdSlots` 诊断及其「结构性留白」结论。**铁律**：后台线程绝不对全类表调 `class_getInstanceMethod`；安全替代是 `objc_getClassList` 只取类指针 + 字符串过滤 + `class_copyMethodList` 比对方法名。

  **整页空白页的可行方向（都不通用）**：① 针对该 App 的页序列方法做定向数据层剔除；② 停用「隐藏该整页广告视图」的规则，让广告正常渲染 —— 拿不掉页槽位时，显示广告至少比翻到整页空白好。仍建议手动停用 `pageDataSource` / `dataSource` 上的 `FilterAdItems`（空转，返回单个对象不是数组）与 `pageTurningEnd` / `timerFunc` / `addTimer` 上的 `InvokeAdFinish`（干扰翻页器生命周期）。插件不自动停用或改写任何旧规则。
  **同轮死代码清理（1.7.29）**：删除 `Tweak.xm` 里 550 多行已无人调用的旧版「FLEX 4 Beta」浏览器 UI 及其唯一入口；删除 15 个只在构建期往源码里注入文本的历史一次性补丁脚本（`tools/flex4-force-open-*.py` / `fix-*.py` 等，注入结果早已固化在源码里），Makefile 只保留 `flex4-autoflex-option-a.py`（生成 plist）与三个 FLEX patch，CI 的标记断言同步收敛；另清掉两个无实现的骨架头文件、8 个零调用的公共函数、5 个未使用的静态函数与 2 处无用 `#import`。**保留**：纯采集的 `fullPageAdSlots` 诊断、旧规则动作的兼容枚举与 API（`兼容第一`，插件绝不自动改写旧规则）、F6 等仍在使用的模块。

  **1.7.28 显式准入 + 首页按勾选项展示**（用户要求「别又再出现影响没有开启规则的 App」「只要在应用加载内勾选，无论有没有规则都出现在首页」）：查下去发现这才是崩溃能波及菜鸟 / 静听 / 茄子 / 微信的**根本放大器** —— `FLEXingIsPatchesEnabled` 对 `Applications` 里**没有条目**的 bundle 默认返回 `YES`，于是每个被注入的 UIKit 进程都会跑完整规则安装链（后台全类表扫描、hook、通知监听），哪怕用户从没在「应用加载」里勾选过它、也没有任何规则。它们不是「被新模块误伤」，而是**从一开始就默认被放行**；`FLEXingIsBundleEnabled`（FLEX 面板）早已是 opt-in，只有规则侧留了默认放行。

  **修复**：① 新增 `FLEXingIsBundleAdmittedForPatches`（`Shared/FLEXingAppConfig`）：`ForceOpen` 例外 → `Applications` 里无条目 = 拒绝 → 显式 `PatchesEnabled` 优先 → 否则看应用加载勾选 `Enabled` → 都没有则拒绝。`%ctor` 的 `currentBundleAllowsPatches`、`installForCurrentBundle`、`_performReloadRules`、`_flushOnViewAppearQueue`、`FLEXingPullPosterGuard` 五处运行时门禁统一改用它；未授权 App 在 `%ctor` 走 `skip.disabled` 直接 return，连 libFLEX 都不 dlopen；trace 新增 `admitted=` 便于核对。`FLEXingIsPatchesEnabled` **保持默认 YES 不变**（它是 UI 显示值，改动会波及设置页 / 规则编辑器）。SpringBoard 仍可显示 FLEX 面板，但不再装规则。② **兼容第一**：管理 App 启动（`FLEXingAppDelegate`）与首页刷新各做一次 `FLEXingRegisterBundlesForPatches` 迁移，把「有规则但 `Applications` 无条目」的 bundle 补登记为 `{Enabled:NO, AutoShow:NO, PatchesEnabled:YES}` —— 只补不覆盖、不改变 FLEX 面板行为，保证升级后旧规则不失效；用户不打开 Manager 直接开目标 App 也能生效。③ 首页 `refreshData` 改为 **应用加载勾选项（`Enabled=YES`，按 `Updated` 首次添加顺序）∪ 有规则的 bundle**，勾选项 0 规则也显示；每行改为「已启用 / 未启用 · N 条规则（M 启用）· bundleID」，0 规则显示「尚未添加规则」；状态卡片 caption 改「已授权 App」且数字与列表口径一致；右上角 + 空态文案与使用说明同步。④ 运行中在应用加载里勾选授权后走热重载分支，补上 F6 与下拉海报拦截的启动（原来只有冷启动链有）。

  **口径说明**：勾选 = 用户显式授权，此后该 App 允许注入、可随时加规则；从未勾选且没有规则的 App 完全惰性。取消勾选会同时关掉 `PatchesEnabled`（无规则分支），彻底停用。首页右侧开关是「规则开关」，与应用加载页的 FLEX 面板开关是两回事。

- **下拉海报广告拦截**：下拉刷新越过阈值后弹出的全屏海报广告（虎扑推荐页 `HCADManager.HCPullPosterADV2ViewController`，自带「摇一摇」跳转）会被直接拦掉——刷新保留，广告不展示。两层拦截：类级把 `showFromViewWithSourceView:` 变成空实现，另有 `presentViewController:animated:completion:` 兜底，类还没加载也拦得住；拦下后调用广告自己的 `closeClosure`，让下拉头 / 刷新态正常复原。跟随「去广告 / Hook 规则」总开关，关掉补丁就不拦。
- **网页广告**：WKWebView DOM 坐标探测生成精确 CSS 选择器 + document-start UserScript / evaluate 双路径隐藏；**进程启动 3 秒内绝不调用 `evaluateJavaScript:`**（已验证的崩溃防护）。域名拦截动作与自定义域名设置入口已下线，只为兼容旧规则保留枚举与 API，不再注册任何拦截；详见 [网页广告](#网页广告)。
- **常见广告 SDK 一键预设**、按 App 归类规则与命中统计。

### AI 分析包

- FLEX 全局菜单【FlexPatch — 导出AI分析包】：导出**单个树形 JSON**，包含完整视图树、全部已加载类索引、关注类的完整方法与成员、ViewController 内部对象、规则规范 / 枚举 / 正反示例。
- **广告链路类会自动补全**：除关注类外，还会把关注类的**整个广告类族**（同一广告基类的全部样式子类：大图 / 竖图 / 图集 / 视频 / 各渠道变体）和关注类所在**广告模块的全部类**（自营广告 SDK 的 ViewModel / SectionController / Adapter / Presenter）一并以完整方法元数据导出，并在类索引里标 `inAdChain`。信息流广告换个素材类型就换一个视图子类，只导出「关注类」会看不到数据层、也无法覆盖同族样式。广告已被规则藏掉、页面上根本看不到广告视图时，还会按「模块广告密度」（模块内类名带广告语义的占比 ≥ 50%）自动挑出自营广告模块整体导出。
- 采集页只保留「关注目标 / 一句话描述 / 截图开关 / 脱敏开关」，分阶段采集、带进度 / 耗时 / 取消 / 超时，不联网、不上传。编辑描述时键盘上方有「完成」按钮，也可点空白 / 拖动收起；键盘高度会补进滚动区，底部导出按钮始终可滚动到。
- `fullPageAdSlots` 会自动标出「广告独占翻页器一页」的结构（小说 / 漫画 / 图集常见）：给出页容器、滚动容器、铺满整页的广告覆盖视图与 `bodyContainerCount`，并注明 `f6Applicable:false`。这类结构隐藏广告后必然整页空白，视图层动作无效，别再堆隐藏 / 归零规则。
- 规则回导与 `FLEXingRules-*.json` 同构（顶层数组、数值枚举、schema=1）；导入时校验类 / 方法 / typeEncoding / 视图树节点，规则默认禁用、高风险动作逐条二次确认；详见 [AI 分析包与规则回导](#ai-分析包与规则回导)。

### 诊断与稳定性

- **注入诊断**：`%ctor` 在启动链各退出点写 trace，管理 App 扫全部 App 数据容器读取；页面先给「写入路径自检」，再按 `ctor.reached` / `skip.*` / `adskip.*` 判定，避免把「日志写不进去」误判成「tweak 没注入」。
- **路径诊断**：查看规则 / 偏好文件的实际落盘路径、容器规则文件自检、从目标 App 容器导入规则、清理或重建诊断文件。
- trace、规则、学习坐标都由注入进程写**本进程容器** `Library/Preferences/`，管理 App 扫描全部容器读取；不会 read-modify-write 共享 plist 覆盖管理 App 刚写的配置。
- 启动窗口统一使用 `FLEXingProcessElapsedSinceLaunch()`（`mach_absolute_time` + constructor 基准），不使用 `NSProcessInfo.systemUptime`（设备开机时长）。

### 独立管理 App「FLEXing」

固定四页：**首页 / 测试台 / 导入导出 / 设置**，订阅与规则导入导出只在第三页。

- **首页**：运行状态、应用统计、已添加应用列表（真实图标、名称、总开关），右上角「+」进入应用选择/搜索。
- **应用设置**：FLEX 状态、自动打开 FLEX、Hook 引擎策略、FLEX UI 加载时机、单 App 备用跳过开关与「清除本 App 跳过位置」、单 App 列表占位自愈开关、该应用全部规则、备注；右上角「+」直接启动目标 App。
- **测试台**：顶部 App 图标滚轮只列出有规则的 App，首次进入停在最后一条规则所属的 App；**正中间的图标才是选中项**，App 多时首尾相接循环滚动，少时整组居中对称平铺；再点一次已选中的图标直接启动该 App。此后按**规则内容指纹**实时感知「哪个 App 的规则刚变过」并自动切过去（无论变动来自本页、应用设置页、导入还是目标 App 内新建），概况行会说明「已自动切到本 App」几秒；搜索中 / 多选编辑中不抢焦点。滚轮下方有可收起的 FLEX 快速开关（与首页的 FLEX 状态共用配置）。下方的规则列表只显示该 App 的规则，默认展开；导航栏搜索框常驻且只在当前选中 App 的规则内检索，切换 App 会清空关键词——**当前 App 0 命中但其它 App 有命中时**，空态会直接列出那些 App，点一行就切过去且保留当前关键词。每个 App 分组头右侧的「…」菜单可**收纳该组 / 倒序显示规则 / 删除该 App 全部规则**：倒序时非置顶规则按添加倒序排列（最新加的排最前，置顶仍固定最上），带勾选态且自动记忆，下次进入沿用。左滑规则可**创建副本或删除**，置顶也在左滑菜单里（置顶行浅橙底），长按复制规则 JSON。多选沿用 iOS 原生交互（两指拖动 / 编辑态沿勾选框滑选）。
- **导入导出**：HTTPS 订阅源管理、从剪贴板 / 文件 / Flex3 补丁 plist / 目标 App 沙盒 / **分享收件箱**导入，导出为文件或复制 JSON 到剪贴板；导出后可走系统分享面板或「存储到文件」，见 [分享](#分享share-extension-与三通道导出)。
- **设置**：默认规则（Hook 引擎、FLEX UI 加载时机、启动广告备用跳过、清除已学习的跳过位置、列表占位自愈）、应用列表、数据与诊断（规则数量、从目标 App 导入、路径诊断、本地规则 / 偏好文件路径、注入诊断、**规则检查**、**注入诊断 trace 总开关**）、关于（版本、GitHub、使用说明）。

---

## 注入侧入口地图

| 入口 | 位置 | 用途 |
| --- | --- | --- |
| `FlexPatch 规则` | FLEX → Globals | 当前 App 的规则编辑器 |
| `FlexPatch — 导出AI分析包` | FLEX → Globals（与规则入口并列） | 导出分析树 / 导入 AI 规则 |
| `FlexPatch — 对当前视图创建规则` | FLEX → Globals | 抓取前台视图直接起草规则 |
| `FlexPatch — 识别诊断` | FLEX → Globals | 几 KB 的判定证据（漏判排查） |
| `FlexPatch — 规则检查` | FLEX → Globals | 看每条规则命中后广告是否真的消失 |
| `ads` | FLEX 底部工具栏（views 之后） | 全局广告探索 |
| 智能识别中心 | 选中元素后 | 概览 / 元素地图 / 广告控制链 / 方法候选 / 全局类 / 广告 SDK 一站式识别（另有 45 秒深度行为观察） |
| 启动广告备用跳过 | 探索页右上 / 管理 App 两个设置页 | 无需手动操作，冷启动自动生效 |

---

## 规则引擎

| 层级 | 作用对象 | 常用动作 |
| --- | --- | --- |
| L1 | Objective-C 方法 | 跳过方法、覆盖返回值、修改参数、先调用原实现再覆盖、数组广告过滤、自动清扫广告子视图、持久隐藏、WKWebView CSS 隐藏（虚拟类 `FLEXingWebAdHider`） |
| L2 | UIView | 隐藏、透明、禁用交互、从视图树移除、倒计时归零、触发原生跳过控件、坍陷 `contentView`（F5） |
| L3 | Auto Layout / frame / 行高 | 约束归零、frame 归零、列表行高归零（**旧版，仅兼容保留**） |

L1 规则需要填写类名、selector、是否类方法，以及返回值类型（BOOL / 整数 / 小数 / 字符串 / 对象 / nil）。带条件的规则在不满足条件时会走原实现，适合「只处理某一种数据」的去广告场景。

### F6 完善后：动作还留着哪些（1.7.23 复核）

F6 接管的是「**已看不见的行，把行高收掉**」，它不负责隐藏视图、不删数据、不拦方法。所以只有**同样在争行高**的旧动作失去意义，其余照旧。判定口径统一放在 `FLEXingRuleModel.h` 的两个内联函数里（`FLEXingRuleActionIsSuperseded` / `FLEXingRuleActionAdvisory`），编辑器、规则检查、识别诊断包三处共用，不会出现一处说弃用、另一处还在推荐。

| 结论 | 动作 | 理由 |
| --- | --- | --- |
| **弃用，仅兼容旧规则** | `ReclaimFrame`（frame 归零） | 实现就是 `FLEXingCollapseSpaceForViewDepth` + `layoutIfNeeded`，与「隐藏元素」自带的占位回收**完全重复** |
| | `ReclaimConstraints`（约束归零） | F6 已在尺寸层收行高；它还会改 App 自己的约束并同步布局，对可复用 cell 风险更高 |
| | `ReclaimRowHeight`（行高归零） | 配对的 L1 规则与 F6 的 `tableView:heightForRowAtIndexPath:` **抢同一个方法**，会互相覆盖 IMP；且它把所有行返回 0，F6 只收已确认空白行 |
| | `BlockAdHosts`（域名拦截） | 本就下线，installer 恒传空名单 + NO |
| **保留，但有限定** | `PersistentHidden`（隐藏抗复用） | F6 不隐藏视图，抗复用仍需要；**绝不能装在可复用 Cell 类上**（类级钩子每帧写 hidden，复用到普通行会整行消失） |
| | `CollapseAdCell`（F5） | 只对 `UITableView` 有效；`UICollectionView` / IGListKit 由 layout 决定尺寸，结构性无效，交给 F6 |
| | `AlphaZero` | `alpha=0` 被 F6 判为内容不可见，现在会**连带收掉行高**，不再「保留占位」 |
| | `Skip`（跳过原实现） | 只用于确认无副作用的广告专用方法；跳过 SDK 生命周期/析构方法会让状态机错乱（1.7.8 卡顿根因） |
| **保留，核心路径** | `Hidden` | 隐藏视图 + 顺带压掉非列表的专用槽位；列表行高交 F6 |
| | `FilterAdItems` / `SkipAdInsertion` / `AutoCleanAdSubviews` / `HideWebAd` | 数据层 / 清扫 / 网页 DOM，F6 完全不覆盖 |
| | `FinishCountdown` / `ActivateControl` / `InvokeAdFinish` / `DisableInteraction` / `RemoveFromSuperview` | 启动广告跳过、禁误触、摘视图，职责不重叠 |
| | `ReturnValue` / `SetArgument` / `CallOrigThenOverride` | 方法层基础能力 |

**兼容第一**：插件不会自动停用、改写或删除任何旧规则；规则检查页给这些行标「⚠ 旧动作」，点开有取舍建议，识别诊断包的 `modules.ruleAudit.supersededActions` 会逐条列出。想清理就自己停用/删除。快捷菜单「对当前视图创建规则」的「隐藏 + 回收第 N 层占位」组合已降级为「旧版（不推荐）」入口，默认只提交一条 `Hidden`，不再批量制造冗余的 L3 规则。

> `FLEXingRuleActionBlockAdHosts`（域名拦截）与自定义域名名单入口已下线：installer 每次都传空名单 + NO，保留 API 只为兼容旧规则 / 旧配置。**不要再向用户承诺域名拦截可用。**

---

## 全局广告探索

入口固定为 FLEX 底部工具栏 `ads` → `FLEXingRuleBridge` → `FLEXingGlobalAdScoutController`。

- **两块分区**：视图控制点 / 全局方法·数据控制点；「潜在广告类」静态分区已停用。
- **14 维组权重评分**（`Patches/FLEXingAdEvidenceModel.h/.m`）：类名与 SDK 指纹、祖先链、内部元素配方、标准广告位尺寸、窗口层级、子树形态、兄弟复现、页面切换 / 生命周期时序、跨页面复现、文本、交互反射、采纳率历史，加 D14 保护闸门。分档阈值统一为 `FLEXingAdScoreThresholdSuspect/KeyPoint/Recommend` = **30 / 60 / 80**；业务正向词钳制 ≤40、保护名单精确类钳制 ≤15。
- **深度扫描**：右上角手动开启 45 秒有界观察窗（0.5 秒采样），采集宿主 VC 切换、生灭重载、倒计时递减、自动消失；关闭页面 / 手势下滑 / 点「停止观察」立即掐断，不常驻、不 swizzle。未覆盖 ≥2 个宿主页面时整组记「未采集」，绝不反向扣分。
- **防误杀**：宽内容宿主 / 通用容器 / 混合容器不进清单、不生成类级规则，改为下钻到最浅的广告子视图锚点重新打分；Cell 内锚点强制走 F5 折叠 `contentView`。共用 Cell 类不生成类级规则。
- **清单准入**：只收 ≥80（Recommend）、非冲突、非 Temporary / DataLayerOnly 的高置信项，默认全勾选；观察 / 可疑 / 冲突项不进清单。点「清扫选中」即时处理并落盘为按 bundleID 隔离的持久规则，备注 `[全局广告探索]`、名称前缀 `全局广告清扫 ·`。**撤销能力已移除**，需要回退请到管理 App 删除对应规则。
- 清扫采纳与删除规则会写入独立的 `outcome-history.json`（注入侧只写本进程容器，管理 App 扫容器合并），同一指纹样本 ≥2 次才参与后续评分。

---

## 启动广告备用跳过与位置记忆

- 开关 `AdSkipFallbackEnabled`（root 总开关 + `Applications[bundleID]` 覆盖，App > 全局 > NO）；**默认关闭**，且不改落盘规则动作（启动 / 插屏仍是 `PersistentHidden`）。三个入口：探索页右上角「备用跳过」、管理 App「设置 → 默认规则」、单 App 设置「Hook 与加载」。只开此开关而关掉 FLEX / 规则时，`%ctor` 也会单独调度 installer，不加载 FLEX UI、不装规则。
- 冷启动 10 秒内：UILabel / UIButton 文字 setter 与 UIView `didMoveToWindow` 事件钩子（`method_setImplementation`，延迟到下一 runloop 等视图入窗）即时触发，另有每 0.3 秒一次的有界扫描兜底；文本采集覆盖 UIKit 属性、自定义组件 KVC、`CATextLayer.string`、accessibility 文案四条通道。触发手段包括合成触摸、WKWebView JS、Vision OCR（dlopen）、IOKit HID，均带进程内次数上限。
- 命中后进入 pending 验证：下一轮复核锚点是否真的消失，确认成功才收尾并换族重试，打偏一次不会永久停掉后续识别。**WKWebView 启动 3 秒内绝不 `evaluateJavaScript:`**，这段窗口靠 OCR + HID 覆盖。
- **位置记忆 = 记忆抢跑 + 识别保底 + 成功自动校准**：只有验证成功后才把坐标写入目标 App 容器（归一化坐标 + 屏幕尺寸 + 方向），打偏坐标永不固化；下次冷启动在广告刚出现时按记忆精确坐标抢跑点一次（3 秒窗口 / 最多 2 次 / 尺寸方向校验 / 命中视图须右上角小按钮或含跳过词），识别通道仍全程兜底，成功后自动校准，位置变化可自愈。
- 位置变动后可在全局设置「清除已学习的跳过位置」或单 App 设置「清除本 App 跳过位置」重置；清除用时间戳令牌实现，不跨容器删文件、不依赖注入进程读共享配置。诊断页 `adskip.learned.*` trace 可核对 tap / save / stale / miss。

---

## AI 分析包与规则回导

- 采集页字段固定为：关注目标（可选取当前页面 UI 或搜索添加类，写入 `focus.viewNodes`）、一句话描述、截图开关、文本脱敏开关。**不要再加其它字段**。
- 输出为单个树形 JSON（`FlexPatchAIAnalysisTree`），不是 ZIP；采集硬预算 + 分阶段可取消：绝不 `object_getIvar` 解引用任意 ivar、ivar 只声明式读取、集合递归有界、视图树分批让出主线程、JSON 紧凑序列化。
- 回导入口在采集页右上「导入规则」，必须基于本页刚导出的分析树；AI 输出与 `FLEXingRules-*.json` 同构：顶层数组、数值枚举、`FLEXingRule -toDictionary` 固定字段、schema=1，**禁止旧 envelope / 字符串枚举 / methodRef / targetRef / evidence / confidence / risk**。
- `FLEXingAIRuleValidator` 运行时重校验类 / 方法 / typeEncoding / 视图树节点 / 规则字段；AI 规则一律默认禁用、高风险动作逐条二次确认，需真机验证后手动启用。普通规则导出保持原 JSON 与系统分享交互，不改成 ZIP。

---

## 分享（Share Extension 与三通道导出）

管理 App 里所有「分享」都走统一出口 `Shared/FLEXingShareCenter`，不再各页面裸调 `UIActivityViewController`：

| 通道 | 实现 | 适用 |
| --- | --- | --- |
| 系统分享面板 | `UIActivityViewController` | 微信 / QQ / AirDrop / 拷贝 |
| 存储到「文件」App | `UIDocumentPickerViewController`（ExportToService） | 20–28 MB 的 AI 分析包、规则 JSON 落盘到本机或网盘 |
| 拷贝到剪贴板 | `UIPasteboard` | 规则 JSON、路径报告、使用说明这种文本 |

- **为什么不是只有系统面板**：点开后的「更多」一层由系统 ShareSheetUI 自己渲染，是本机最容易崩的一层（管理 App 是 `platform-application` + `no-sandbox` 的非常规 App，没有沙盒容器也没有 Scene 清单）。所以分享改成先出一个自绘的不透明菜单（`FLEXingPresentShareMenu`），把三条通道都摆出来；菜单窗口完全收起后才 `dispatch_async` 去弹系统面板，避免两层窗口同时转场。面板弹不出来时用 `FLEXingShowNotice` 明确告知并给出替代通道，不静默失败。
- **分享进（Share Extension）**：`FLEXingShare.appex` 编进 `FLEXingManager.app/PlugIns/`，`NSExtensionPointIdentifier = com.apple.share-services`，接受文件 / 图片 / 视频 / 文本 / 网页链接。其它 App 里「分享 → 更多 → 分享到 FLEXing」后，内容落进 `<jbroot>/var/mobile/Library/Preferences/FLEXingShareInbox`，管理 App「导入导出 → 分享收件箱」列出文件、逐条预览导入（复用现成的 JSON / Flex3 plist 导入链路），也可一键清空。
- **扩展与 App 写同一份数据**：扩展用 `FLEXingShare.entitlements`（`platform-application` + `no-sandbox`）签名，并且用 `-DFLEXING_MANAGER_APP=1` 编译——扩展也在 App 包里，硬链 `libroothide.dylib` 会和 P7 一样在启动瞬间 abort；jbroot 由 `FLEXingResolveRootPath` 运行时解析（解析器已支持剥离 `/PlugIns/` 一层）。
- **注入侧不再碰分享进程**：`%ctor` 在 `isLikelyUIProcess()` 之前先跑 `FLEX4BetaIsShareServiceProcess()`（`.appex` / `/PlugIns/` / `.xpc` / `com.apple.share*` / `com.apple.ShareSheet*` / `com.apple.UIKit.activityviewservice` / `com.apple.FileProvider*` 等）直接返回，不读共享偏好、不写 trace、不 `dlopen` FLEX。Logos 的 `%hook` 全部收进 `%group`，只在 `%ctor` 通过上述判定与准入门禁之后由幂等的 `…HooksOnce` 函数 `%init` —— 分享进程里一个钩子都不会装；其余钩子也都有 `initialized` / `flexpatchRulesActive` 门禁。
- **崩溃可定位**：管理 App 启动即装 `NSSetUncaughtExceptionHandler`，异常名 / reason / 前 12 帧调用栈写进「设置 → 注入诊断」同一条 trace（`crash.exception`）；分享面板弹出 / 结束也各埋一条（`share.sheet.present` / `share.sheet.finish`）。「更多」闪退已按崩溃日志定点修掉（见 FAQ）：没有 GPU 的进程里由 `FLEXingCIContextGuard` 接管 `_MI_sharedIconCompositorContext` 并强制软件渲染，日志里会留下 `ci.iconctx` / `ci.guard` / `ci.guard.soft` 三条状态。
- 安装包带 `postinst`：优先 `uicache -p /Applications/FLEXingManager.app` 精确注册（不可用或失败才回退 `uicache -a`），再以 SIGTERM 重启 `lsd` / `SpringBoard`（不用 `killall -9`，避免打断 LaunchServices 写注册表），否则分享面板里发现不了新扩展。每一步的失败原因都打到 stderr，脚本整体仍以 0 退出（注册失败不该让 dpkg 判安装失败，按日志手动 `uicache -p` 即可）。

---

## 网页广告

- 解决方案：在 FLEX 里点选屏幕坐标 → `probeAdAtScreenPoint:` 只读 DOM 命中探测（返回精确 CSS 选择器、rect、outerHTML 片段，最长 3 秒兜底）→ 生成 `HideWebAd` 规则 → WKWebView CSS 注入隐藏。
- 稳定期保存 / 修改规则近乎即时生效；核心隐藏靠 `evaluateJavaScript:`，新 WebView 另挂 document-start UserScript。**启动 3 秒窗口内只登记延迟任务、窗口后才注入**；绝不全局 swizzle WKWebView 的 `initWithFrame:configuration:` / `loadRequest:` / `loadHTMLString:` / `loadFileURL:`。
- 域名探测与自定义拦截（`FLEXingDomainProbeURLProtocol` / `CustomBlockedHosts` / `CustomDomainBlockEnabled`）已从 Manager 设置与规则动作下线，installer 恒传 NO / 空名单，探测**绝不自动写名单或自动开拦截**。WKWebView 子资源本身也看不到主机名。

---

## 规则同步与全站搜索

- 规则保存在各 App 数据容器 + 共享目录，注入侧与管理 App 通过容器镜像双向同步；跨进程命中统计在规则列表展示「命中 N 次 · 多久之前」或「本次未命中」。
- 导入合并去重（同 UUID 或同目标），保留本地启停与置顶状态；支持导出为文件分享到微信 / QQ / AirDrop；HTTPS 订阅源拉取与缓存。

所有 FLEXing 自研搜索框（测试台、应用选择、导出范围、类/方法选择器、全局类扫描、AI 关注目标）共用 `Shared/FLEXingPathSearch`：

- 用**空格**分隔多个词，按顺序对应不同层级，语义类似 XPath 的 `//a//b//c`：`feed table` = 上层含 `feed`、其后层含 `table`；`a b c` 即三级。
- **允许跳级**（层级不必相邻），但**不允许倒序**；同一行内的多个词也按出现顺序命中。
- `>` 同样视为分隔符，可直接粘贴 `ancestorSignature` 的 `A>B>C` 路径来搜。
- 大小写不敏感；只输入一个词时与原来的子串搜索完全一致。
- 各页层级定义：规则 = 窗口 → 祖先链各级 → 类 → 方法 → 名称 / 备注 / 动作；应用 = 名称 → Bundle ID → 可执行文件名；AI 关注目标 = 视图树祖先链 → 当前类。
- 并列字段较多的「全局类扫描」额外保留「不限顺序的 AND」兜底；测试台搜索严格限定在**当前选中 App 已添加的规则**内，切换 App 会自动清空关键词。

> `libflex/FLEX` 是 vendored 上游库，其自带浏览器（对象/网络/文件等）的搜索未接入本匹配器。

---

## 环境要求

**设备**

- 已越狱的 iOS 15.0 及以上设备。
- 支持 **roothide**（`iphoneos-arm64e`）与 rootless（`iphoneos-arm64`）两种包格式。
- 依赖 ellekit 提供的 Substrate 兼容层。

**构建**

- [Theos](https://github.com/theos/theos)（roothide 用户建议使用 [roothide/theos](https://github.com/roothide/theos)）。
- macOS + Xcode clang：roothide CI 固定用 Intel macOS runner，因为 Xcode clang 产出的 versioned ptrauth arm64e ABI 才能通过校验；Linux 的 clang 11 工具链会产出旧 ABI 并失败。
- Python 3（构建时只运行 `tools/flex4-autoflex-option-a.py` 生成 `FLEXing.plist`；历史兼容脚本已在 1.7.29 清理，效果已固化进源码）。
- Git 子模块：[FLEX](https://github.com/FLEXTool/FLEX)、[Reflex](https://github.com/FLEXTool/Reflex)。

---

## 安装

从 [Releases](https://github.com/small-white-rabbit/Flex_4/releases) 下载 `.deb`：

1. 使用 Sileo / Zebra / Filza 安装，或执行：

   ```bash
   apt install ./com.roothide.flexpatch_<version>_iphoneos-arm64e.deb
   ```

2. 安装完成后 respring。
3. 打开桌面上的 **FLEXing** App，在首页右上角「+」添加需要加载 FLEX 的应用。
4. **从后台彻底退出目标 App** 再重新打开（仅切后台不会重新加载插件）。
5. 可选：在「设置 → 默认规则」打开「启动广告备用跳过」（默认关闭）；它独立于 FLEX 与规则开关。

> 安装前建议使用 Release 中的 `SHA256SUMS` 校验文件。

---

## 快速上手

1. **添加应用**：首页右上角「+」→ 搜索或点击应用。
2. **启用 FLEX**：进入应用设置，打开「FLEX 状态」；需要进入即弹面板时再打开「自动打开 FLEX」。
3. **呼出面板**：在目标 App 中三指长按约 0.5 秒。
4. **创建规则**：在 FLEX 面板中选取元素，用智能识别中心或快捷添加；也可以从 FLEX Globals 的 `FlexPatch 规则` 进入编辑器。
5. **一键探广告（推荐）**：点 FLEX 底部工具栏 `ads` → 等基础扫描结束 → 需要时开「深度扫描」观察 45 秒 → 核对清单 → 「清扫选中」落盘为持久规则。
6. **验证效果**：彻底退出并重开目标 App；规则列表会显示命中次数与最近命中时间。
7. **维护规则**：支持行内开关、左滑删除、左滑置顶、点击进入详情；置顶规则排在列表最前。

---

## 从源码构建

```bash
# 1. 克隆（包含子模块）
git clone --recursive https://github.com/small-white-rabbit/Flex_4.git
cd Flex_4

# 如果之前没有递归克隆
git submodule update --init --recursive

# 2. 指向你的 Theos
export THEOS=/opt/theos

# 3. 构建 rootless 包（Makefile 默认 scheme，产物 iphoneos-arm64，安装到 /var/jb）
make clean package FINALPACKAGE=1

# 4. 或构建 roothide 包（必须显式传 scheme，产物 iphoneos-arm64e，装到 roothide 设备用这个）
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide ARCHS=arm64

# 注意：两种设备各装各的包：本地 make 不带参数只会出 rootless 包，装到 roothide 设备路径对不上。
#   control 里的 `Architecture: iphoneos-arm64` 只是 Theos 占位符，打包时按 scheme 覆盖成
#   iphoneos-arm64 / iphoneos-arm64e，不要手改它来切换包格式（打包日志会打印 scheme 与最终 Architecture）。

# 5. 模拟器构建（可选）
make clean package SIMULATOR=1
```

产物位于 `packages/`。Makefile 同时构建 tweak 与 `FLEXingManager` 两个目标，并在构建期自动：

- 对 FLEX 子模块应用三个文本补丁：`tools/flex-batch-add.patch`（批量选取）、`tools/flex-snapshot-nil-fix.patch`（快照空窗口 / 视图树选中高亮）、`tools/flex-global-ad-scout.patch`（底部工具栏 `ads` 入口）；
- 由 `tools/flex4-autoflex-option-a.py` 覆盖生成 `FLEXing.plist`（Filter 保持 `Bundles: UIKit / UIKitCore`）。1.7.29 起构建期不再对 `Tweak.xm` / `Shared` 做文本注入：历史一次性兼容脚本已删除，它们注入的代码早已固化在源码里。

维护约定（踩过坑，改代码前请先看）：

- **改 `FLEXing.plist` 必须同步改构建脚本里的 `plist_text`**，否则下次 `make` 会被覆盖回去。
- **改 `libflex/FLEX` 源文件必须同步重生成对应 patch**：CI 拉的是干净子模块，本地 gitlink 改动不会进 CI，靠 `git apply` 三个 patch 复现。
- **新增 `.m` 必须加进 Makefile 对应编译清单**：tweak 用 `$(TWEAK_NAME)_FILES`（`TWEAK_NAME = FLEXing`），管理 App 用 `FLEXingManager_FILES`；新增文件还要显式 `git add`（`git add -u` 不含未跟踪文件），否则 CI 链接失败。
- **版本号只改 `control`**，打包时会同步写入 `FLEXingManager/Resources/Info.plist`。
- 所有「启动后 N 秒」判定用 `FLEXingProcessElapsedSinceLaunch()` 或自记武装时刻的差值，绝不用 `NSProcessInfo.systemUptime`。

---

## 项目结构

```text
Flex_4/
├── Tweak.xm                     # 注入侧主逻辑（%ctor 门禁、启动链、诊断埋点）
├── SpringBoard.xm               # SpringBoard 相关注入
├── Interfaces.h                 # 私有接口声明
├── FLEXing.plist                # 构建期由 tools/flex4-autoflex-option-a.py 生成
├── control                      # Debian 包信息（版本号单一来源，当前 1.7.29）
├── Makefile                     # tweak + FLEXingManager 双目标构建
├── Patches/                     # 规则引擎、安装器、命中统计、广告探索与评分
│   ├── FLEXingGlobalAdScoutController.m   # 全局广告探索（扫描 / 清单 / 清扫 / 深度扫描）
│   ├── FLEXingAdEvidenceModel.h/.m        # 14 维组权重评分、观察窗、采纳率历史
│   ├── FLEXingPlaceholderHealer.h/.m      # F6 列表占位自愈（尺寸层收紧空白行）
│   ├── FLEXingRuleAudit.h/.m              # 规则检查（命中后回看：有效 / 空白 / 无效）
│   ├── FLEXingRuleBridge.m                # FLEX 全局菜单与 ads 入口桥接
│   ├── FLEXingAICapture*.m / FLEXingAI*  # AI 分析包采集、上下文、规则规范与校验
│   └── FLEXingNetworkAdBlocker.m          # WKWebView CSS 隐藏 + DOM 只读探测
├── Shared/                      # tweak 与管理 App 共用配置 / 枚举 / 路径搜索
│   ├── FLEXingAppConfig.h/.m   # 按 App 配置、备用跳过开关、学习坐标与容器读取
│   ├── FLEXingConfig.h/.m      # 路径、trace 落盘、进程启动单调时钟
│   ├── FLEXingNoticePanel.h/.m # 自绘提示 / 二次确认面板（不透明、独立高层级窗口）
│   ├── FLEXingShareCenter.h/.m # 统一分享出口：自绘三通道菜单 + 系统面板 + 文档导出
│   ├── FLEXingShareInbox.h/.m  # 分享收件箱（扩展写入 / 管理 App 读取）
│   └── FLEXingPathSearch.h/.m  # 全站空格分层搜索匹配器
├── FLEXingManager/              # 独立管理 App（首页/测试台/导入导出/设置）
│   ├── FLEXingUsageViewController.m       # 设置 → 使用说明（App 内文档）
│   ├── FLEXingAppWheelView.m              # 测试台 App 图标滚轮
│   └── Resources/               # App 图标与 Info.plist
├── FLEXingShare/                # 分享扩展（FLEXingManager.app/PlugIns/FLEXingShare.appex）
│   ├── FLEXingShareViewController.m       # 「分享到 FLEXing」落盘 UI
│   └── Resources/Info.plist     # NSExtension（com.apple.share-services）
├── postinst                     # 安装后注册扩展：uicache -p（回退 -a）+ SIGTERM 重启 lsd / SpringBoard
├── tools/                       # 三个 FLEX .patch、plist 生成脚本、CI 辅助
├── libflex/                     # FLEX 子模块（vendored）
├── libreflex/                   # Reflex 子模块
├── Licenses/                    # 第三方许可证
├── 资料/                        # 逆向资料：报告 / 规则 json / 解包脚本与备份源码
│   ├── reports/                 # 广告探索方案、三方插件规则报告、打分标准
│   ├── rules/                   # 规则样本与外部广告规则库
│   └── _reverse/                # 解包脚本、分析数据、备份快照（extracted/ 二进制不入库）
├── _reverse/                    # 顶层解包 / 规则生成脚本
└── .github/workflows/           # CI：roothide / rootless / 通用 deb 构建
```

---

## 持续集成

仓库包含三个 GitHub Actions 工作流：

| 工作流 | 说明 |
| --- | --- |
| `build-roothide-deb.yml` | 构建 `iphoneos-arm64e` roothide 包，校验补丁已应用、App 与 entitlements、遗留设置面板已移除、arm64e ABI |
| `build-rootless-deb.yml` | 构建 rootless 包 |
| `build-deb.yml` | 通用 `.deb` 构建 |

推送代码或手动触发后会构建并上传 `.deb`，同时生成 `SHA256SUMS`。**roothide 工作流在每次 push 都会自动新建 Release**（tag `roothide-v<版本>-r<run 号>`，`make_latest: true`），手动触发由 `publish_release` 开关控制；artifact 保留 30 天。清理历史构建产物可用 `tools/cleanup-github-builds.sh`（默认 DRY-RUN，`APPLY=1` 才真正删除，需要已登录的 `gh`）。

---

## 诊断与常见问题

**修改后没有生效？**
插件在目标 App 启动时加载。请从后台彻底退出目标 App（上划关闭）再重新打开，仅切回前台不会重新加载。备用跳过也只在冷启动的 10 秒窗口内工作。

**某些 App（如淘宝、中国移动）里 FLEX 完全不出现，也没有任何报错？**
先检查越狱环境是否对该 App **关闭了 tweak 注入**：roothide 的 App 级「tweak 注入」开关一旦把目标 App 勾上（禁用 / 排除），注入器根本不会把任何 tweak 加载进该进程，`dlopen` 都不执行，所以不崩溃、不报错、也没有任何日志。这与 FLEX 面板、规则逻辑、`FLEXing.plist` 的 Filter 都无关，改插件侧配置无法解决，需要在 roothide 里取消对该 App 的勾选，再从后台彻底退出并重新打开 App。

**注入诊断空白 / 没有任何记录？**
打开「FLEXing → 设置 → 注入诊断」，点「清空」后彻底退出目标 App、重新打开，再回本页刷新。**先看「写入路径自检」**：

- 各路径均「可写=NO」= trace 落盘失败（沙盒拒绝写共享目录），不代表 tweak 没进进程；把 errno 一并复制出来；
- 「可写=YES 却仍无 `ctor.reached`」才考虑注入器层被拒（roothide App 级开关 / 反注入 / `__RESTRICT`）；
- 有 `ctor.reached` 但出现 `skip.*` = tweak 已进进程，按日志里的原因处理（如 `skip.disabled` 表示未在管理 App 启用）；
- 有 `ctor.done` 且 `initialized=YES` = FLEX 已加载，问题只在三指手势或自动显示。

**备用跳过没生效 / 跳过位置显示未学习？**
确认总开关或单 App 覆盖已打开、从后台彻底退出后冷启动；在注入诊断里看 `adskip.config.*` / `adskip.hooks.*` / `adskip.scan.*` / `adskip.learned.*`。只有**确认广告消失**后才会记录坐标，打偏不会固化；按钮位置彻底变了可在全局设置或单 App 设置里「清除已学习的跳过位置」，下次冷启动重新学习。

**网页广告规则导致闪退？**
启动期 `evaluateJavaScript:` 是已验证的信号级崩溃源（`@catch` 拦不住）。当前实现保证进程启动 3 秒内绝不 evaluate，只登记延迟任务；3 秒内的 H5 开屏靠 OCR + HID 覆盖。若仍崩溃，请回传注入诊断的 `webad.*` / `adskip.*` trace。

**分享面板点「更多」就闪退？**
已定位到确切原因（1.7.17 起修复）。崩溃日志显示：点「更多」后系统要列出全部分享目标，每条都带 App 图标，于是第一次触发本进程的 MobileIcons 图标合成器 —— `+[CIContext _MI_sharedIconCompositorContext]` → `-[CIContext initWithOptions:]` → `CI::GLContext::GLContext()`，而管理 App 是 `platform-application` + `no-sandbox` 的非常规 App，`IOServiceOpen` 打开 IOAccelDevice 返回 `kIOReturnNotPermitted`（日志里 `No Metal renderer available.`），CoreImage 退回 EAGL 后在系统构造函数里调空指针（`pc=0`）直接段错误 —— 这段全在系统代码里，`@try` 抓不到。
现在的做法（`FLEXingManager/FLEXingCIContextGuard`）：进程拿不到 Metal 设备时，① 接管 `+[CIContext _MI_sharedIconCompositorContext]` 返回自建的软件渲染 CIContext；② 兜底给所有 `CIContext` 补 `kCIContextUseSoftwareRenderer`，不再走 EAGL。有 GPU 的进程两层都不生效，行为不变。
若仍闪退，打开「设置 → 注入诊断」拉到末尾，把 `ci.iconctx` / `ci.guard` 的 `state=` 与 `share.sheet.present` 之后有没有 `share.sheet.finish`、`crash.exception` 的 reason 发出来即可定位。日常仍可优先用「存储到文件」「拷贝到剪贴板」，不依赖系统面板。分享面板里看不到「分享到 FLEXing」时，确认安装后已重启 `SpringBoard`（包的 `postinst` 会执行 `uicache -p` 注册 App 并重启 `lsd` / `SpringBoard`）。

**找不到「自定义域名拦截」设置？**
已下线。域名拦截动作与名单入口不再注册拦截，网页广告改走 WKWebView CSS 选择器隐藏；旧规则 / 旧配置仅为兼容保留。

**规则显示「本次未命中」？**
确认目标应用已启用、Hook 引擎策略正确、规则条件满足；部分权益/数据由服务端校验，本地改动可能不会生效。

**提示没有权限写入 Preferences？**
管理 App 需要 `platform-application` 与 `com.apple.private.security.no-sandbox` 签名。请使用 Release 中的正式包，不要自行重签丢失 entitlements。

**FLEX 快照页闪退 / 视图树不选中的深色高亮？**
已由 `tools/flex-snapshot-nil-fix.patch` 在构建期修复；请确认使用最新构建，且 CI 的「Verify build-time patches were applied」步骤通过。

**如何排查规则保存位置？**
打开「FLEXing → 设置 → 数据与诊断 → 路径诊断」，可查看共享路径写测试、各容器规则文件自检、从目标 App 容器导入结果，并清理或重建诊断文件。

---

## 贡献

- 提交问题前请先搜索已有 [Issues](https://github.com/small-white-rabbit/Flex_4/issues)。
- 提交 PR 时请说明复现步骤、目标 iOS 版本与设备架构（roothide / rootless）。
- 代码风格保持与现有文件一致；修改版本号请只改 `control`。
- 涉及 `libflex/FLEX` 的改动请同步重生成 `tools/*.patch`；新增源文件请同步 Makefile 编译清单并显式 `git add`。
- 本机若没有 iOS SDK / Theos，请以 CI 编译结果为准，并注明尚未真机验证。

---

## 许可证与致谢

本项目代码使用 **BSD-3-Clause** 许可证，详见 [Licenses/FLEXing_LICENSE](Licenses/FLEXing_LICENSE)。第三方组件许可证见 [Licenses](Licenses) 目录。

特别感谢：

- [FLEXTool/FLEX](https://github.com/FLEXTool/FLEX) 与 [FLEXTool/Reflex](https://github.com/FLEXTool/Reflex)
- [Theos](https://github.com/theos/theos) 与 [roothide/theos](https://github.com/roothide/theos)
- [ellekit](https://github.com/evelyneee/ellekit) 及所有开源越狱社区贡献者

## 2026-12-09 智能识别与广告控制链整合

本版在既有 14 维证据模型、全局广告探索和元素地图基础上，完成以下整合：

- 智能识别中心新增 45 秒深度行为观察入口，使用与全局广告探索相同的 `FLEXingNavigationObservationSession`；观察结束后自动重建报告，将 D7/D8/D9 行为证据纳入当前元素与子树评分。页面退出时立即停止观察。
- 智能识别中心新增「广告控制链」分区，按只读方式枚举 `UIControl` 的 `target/action`，显示控件 → Target 类 → Action selector 关系。选择候选后必须再次确认，才进入原有规则编辑流程；不会模拟点击或自动创建规则。
- D9 跨页面复现改为严格检查宿主 UIViewController 类之间是否互不构成继承关系，避免把父子页面类误算成跨页面复现。
- `FLEXingExternalAdLexicon.inc` 保持空内嵌数据；外部情报仅在用户主动导入后可用，执行型规则仍需显式启用。运行时识别不依赖随插件分发的第三方 App 专属 selector / Hook 规则。

### 安全边界

控制链结果是定位线索，不等于已验证的广告行为。所有新候选只读采集，不执行 action、不触发私有方法、不自动写入规则。实际屏蔽仍由用户在规则编辑器中确认目标、范围和动作。

