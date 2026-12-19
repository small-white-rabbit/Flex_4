# FlexPatch

[![Build roothide DEB](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-roothide-deb.yml/badge.svg)](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-roothide-deb.yml)
[![Build rootless DEB](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-rootless-deb.yml/badge.svg)](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-rootless-deb.yml)
[![Platform](https://img.shields.io/badge/platform-iOS%2015%2B-blue)](#requirements)
[![Version](https://img.shields.io/badge/version-2.3.80-green)](https://github.com/small-white-rabbit/Flex_4/releases/latest)
[![License](https://img.shields.io/badge/license-BSD--3--Clause-lightgrey)](Licenses/FLEXing_LICENSE)

**FLEX4 UI inspection × Flex3-style runtime method hooks × ad blocking — a jailbroken iOS tweak with its own manager app.**
**FLEX4 UI 探查 × Flex3 式方法 Hook × 去广告 —— 越狱 iOS 插件 + 独立管理 App。**

[English](#english) · [中文简介](#中文简介) · [详细文档](#详细文档中文)

---

## English

### What it is

FlexPatch is a jailbreak tweak for iOS 15 and later. It injects into a target app only when you authorise it, and gives you three capabilities in one place:

1. **FLEX4 inspection** — the full FLEX debugger (view hierarchy, element picker, globals) inside the app you are debugging.
2. **Flex3-style runtime rules** — skip methods, override return values, rewrite arguments, hide views, filter ad arrays, collapse blank rows.
3. **An ad-blocking pipeline** — a scored global ad scout, launch-ad fallback skipping, feed-ad filtering at the data layer, and a placeholder healer that reclaims the empty rows ads leave behind.

Two products ship in one `.deb`: the injected tweak (`Tweak.xm`, `SpringBoard.xm`, `Patches/`, `Shared/`) and the standalone manager app **FLEXing** (home · test bench · import/export · settings), plus a share extension.

### Who it is for

Reverse engineers and app developers who need to inspect UI they own or are authorised to debug, and who want repeatable, file-backed rules instead of one-off debugging hacks.

### Highlights

| Area | What you get |
| --- | --- |
| FLEX integration | Three-finger long press (~0.5 s) to open, optional auto-show, four `FlexPatch` entries in FLEX Globals plus an `ads` button in the FLEX toolbar. Panel text, tint and bar appearance are normalised so the host app's `UIAppearance` cannot make the panel unreadable. |
| Rule engine | **21 actions across 3 layers** — method (skip / return value / set argument / call-orig-then-override), view (hide / alpha / disable interaction / remove / countdown to zero / activate skip control / collapse `contentView`), data (ad-array filtering / subview sweep / persistent hidden / WKWebView CSS hiding). Legacy layout actions are kept for compatibility only. |
| Conditions | Any rule can be gated on up to **8 conditions** (all-of / any-of): key paths on `self`, or the Nth argument itself or its properties, with equals / contains / prefix / suffix / greater / less / truthy / falsy / empty / non-empty / is-kind-of. |
| Global ad scout | One pass over every window, **14 weighted dimensions**, thresholds 30 / 60 / 80, optional 45-second deep observation window, one-tap clean-up persisted as per-app rules. |
| Launch ads | Opt-in fallback that recognises and taps skip controls within the first 10 seconds of a cold start, then remembers the normalised position and pre-fires it next launch — with validation, so a mis-tap is never persisted. |
| Feed ads | Data-layer filtering removes ad objects before the list builds a row; a view-layer fallback hides ad style subclasses that no rule sampled; the F6 placeholder healer reclaims the leftover height across four sizing channels. |
| AI analysis bundle | A single tree JSON (schema v3) with view tree, class index, evidence fusion, list structures, data flow, lifecycle diff and full-page ad slots — plus a validated rule round-trip. |
| Diagnostics | Injection trace, a few-KB identification report, a "hit ≠ effective" rule audit, a hook arbitration registry, and hot-path performance budgets. |
| Manager app | Per-app switches, rule CRUD / bulk edit, an app-wheel test bench, four import sources, three export channels, a share-extension inbox and per-app ad-family memory. |

### Design invariants

These are enforced by the code, not aspirations:

- **Admission first.** No `Applications` entry means no `dlopen` of libFLEX and no rule installation at all — an unauthorised process runs none of the rule chain.
- **No UIKit queries inside sizing hooks.** `cellForRowAtIndexPath:` / `visibleCells` there recurse into the main thread; the healer passes a thread-local re-entry gate before anything else.
- **Never touch reusable cells.** No `hidden` / `alpha` / `userInteractionEnabled` on a reusable cell class; only `contentView` may be collapsed, and only for confirmed ad cells.
- **No runtime class sweep on background threads.** Discovery uses `objc_getClassList` + `class_copyMethodList`, never `class_getInstanceMethod` over the full class table (it triggers `+initialize` / `resolveInstanceMethod:`).
- **Rules are never silently disabled or rewritten.** The rule schema stays at version 1, so older clients keep reading files written by newer builds.

### How it works

```text
FLEXingManager.app ──writes per-app rules──▶  target app container
        ▲                                              │
        │  scans containers for traces / rules         ▼
        └──────────────────────────── FLEXing.dylib (injected on demand)
                                        ├─ FLEX4 (loaded lazily)
                                        ├─ L1 method rules / L2 view rules
                                        ├─ ad scout + data-layer filter
                                        └─ F6 placeholder healer (sizing layer)
```

Rules live in each app's own container. The injected process never read-modify-writes shared preferences, so configuration written by the manager app is never clobbered.

### Requirements

- Jailbroken iOS 15.0+ device. Packages build for **roothide** (`iphoneos-arm64e`), **rootless** and **rootful**.
- [ellekit](https://github.com/evelyneee/ellekit) (Substrate-compatible layer).
- To build: [Theos](https://github.com/theos/theos) (roothide users: [roothide/theos](https://github.com/roothide/theos)) on macOS with Xcode clang — the roothide package needs the versioned ptrauth arm64e ABI.

### Install

```bash
apt install ./com.roothide.flexpatch_<version>_iphoneos-arm64e.deb
```

Respring, open **FLEXing**, add the target app, then **fully quit that app from the app switcher and relaunch it**. A background/foreground cycle does not reload the tweak.

### Build

```bash
git clone --recursive https://github.com/small-white-rabbit/Flex_4.git
cd Flex_4
export THEOS=/opt/theos

make clean package FINALPACKAGE=1                                           # rootless
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide ARCHS=arm64  # roothide
```

The Makefile applies three text patches to the vendored FLEX submodule (batch selection, snapshot nil guard, `ads` toolbar entry) and regenerates `FLEXing.plist` before packaging. If you change either, read the maintenance rules in [从源码构建](#从源码构建) first.

### Repository

The tweak is `Tweak.xm` + `Patches/` (rule engine, ad scout, healer, AI bundle) + `Shared/` (config, path search, share); the app is `FLEXingManager/` and its extension `FLEXingShare/`. 160 source files, about 69k lines (repo name `Flex_4`). FLEX and Reflex are vendored as git submodules.

### Disclaimer & license

For debugging apps you develop or are authorised to test. FlexPatch does not unlock paid tiers, memberships or VIP entitlements and will not be extended to do so. Licensed under **BSD-3-Clause**; third-party licences are in [Licenses](Licenses).

---

## 中文简介

FlexPatch 是面向 iOS 15 及以上越狱设备的插件：**按 App 授权注入**，把三件事放在同一个入口里。

1. **FLEX4 探查** —— 完整的 FLEX 调试器（视图层级、元素选取、Globals），只在你授权的 App 里加载。
2. **Flex3 式运行时规则** —— 跳过方法、覆盖返回值、改写参数、隐藏视图、过滤广告数组、坍陷空白行。
3. **去广告链路** —— 全局广告探索打分、启动广告备用跳过、信息流数据层过滤，以及把广告残留空白行收掉的占位自愈。

一个 `.deb` 里有两个产物：注入侧插件（`Tweak.xm`、`SpringBoard.xm`、`Patches/`、`Shared/`）和独立管理 App **FLEXing**（首页 · 测试台 · 导入导出 · 设置），另带一个分享扩展。

### 关键能力

| 分区 | 内容 |
| --- | --- |
| FLEX 集成 | 三指长按约 0.5 秒呼出，可配置进入即开；Globals 并列四个 `FlexPatch` 入口，工具栏新增 `ads`。面板字体、tint、导航栏外观统一写死，宿主 App 的 `UIAppearance` 改不动它。 |
| 规则引擎 | **三层 21 个动作**：方法层（跳过 / 覆盖返回值 / 改参数 / 先调原实现再覆盖）、视图层（隐藏 / 透明 / 禁交互 / 移出视图树 / 倒计时归零 / 触发跳过控件 / 坍陷 `contentView`）、数据层（广告数组过滤 / 子视图清扫 / 持久隐藏 / 网页 CSS 隐藏）。旧布局动作仅兼容保留。 |
| 命中条件 | 单条规则最多 **8 条条件**（全部满足 / 任一满足），可看 `self` 的键路径，也可看第 N 个参数本身或它的属性：等于 / 包含 / 开头 / 结尾 / 大于 / 小于 / 为真 / 为假 / 为空 / 非空 / 类型是。 |
| 全局广告探索 | 一次扫描全部窗口，**14 维组权重评分**，分档 30 / 60 / 80，可选 45 秒深度观察窗，一键清扫并落盘为按 App 隔离的持久规则。 |
| 启动广告 | 备用跳过只有单 App 开关：冷启动 10 秒窗口内识别并点掉跳过控件，成功后自动记录坐标并学习规律（稳定就记忆与识别交替，周期性移动就按周期预测，没规律只用识别）；坐标只有验证成功才落盘，点歪不固化。 |
| 信息流广告 | 数据层在建行之前就把广告对象剔掉；视图层兜底隐藏规则没采到的样式子类；F6 占位自愈在四条尺寸通道上收回残留行高。 |
| AI 分析包 | 单个树形 JSON（schema v3）：视图树、类索引、证据融合、列表结构、数据流、生命周期差异、整页广告位，外加校验过的规则回导。 |
| 诊断 | 注入 trace、几 KB 的识别诊断、「命中 ≠ 有效」的规则检查、钩子仲裁登记表、热路径性能预算。 |
| 管理 App | 按 App 开关、规则增删改与批量编辑、App 图标滚轮测试台、四种导入来源、三条导出通道、分享收件箱；广告类族记忆改为后台公共资料库，不再占设置入口。 |

### 五条不妥协的约定

- **先授权再注入**：`Applications` 里没有条目的 App，连 libFLEX 都不 `dlopen`，规则安装链一条都不跑。
- **尺寸钩子里不碰 UIKit**：`cellForRowAtIndexPath:` / `visibleCells` 在主线程会递归；自愈先过线程内重入闸。
- **可复用 Cell 绝不写 hidden / alpha / 交互**：只坍陷 `contentView`，且只对已确认的广告 cell。
- **后台线程不做全类表方法查找**：只用 `objc_getClassList` + `class_copyMethodList` 比对，避免 `+initialize` 抢跑。
- **规则只增不改**：升级不会自动停用或改写旧规则，schema 恒为 1，旧客户端仍能读新文件。

### 环境与安装

已越狱 iOS 15.0+，依赖 ellekit；构建用 Theos + macOS/Xcode clang。安装后 respring，在 **FLEXing** 里添加目标 App，再**从后台彻底退出该 App** 重新打开（仅切前后台不会重新加载）。

### 许可

BSD-3-Clause，第三方组件许可见 [Licenses](Licenses)。仅用于调试自己开发或已获授权的 App，不提供会员 / 付费权益绕过。

---

# 详细文档（中文）

版本号以 [control](control) 为单一来源；**逐版本更新内容随编译产物一起发布在 GitHub Releases**，本文件只描述项目本身。

## 外部情报库：默认空库，用户主动导入

插件源码默认不编译任何第三方 App 专属广告类、selector、开屏规则或数据层过滤规则。需要使用外部情报时，在目标 App 的「全局广告探索」页点击顶部的外部情报提示，选择「从文件导入 JSON / plist」。导入文件会复制到该 App 自己的 `Library/Preferences/flexing.externalrules.plist`，不会自动作用于其它 App。

支持两种格式：
- 原始提取格式：`FLEXing.ExternalAdRules/v2`。导入时只提取通用 SDK 类名、带「广告」标签且绑定 bundle 的类名、数据层过滤模板，以及红果专章中的广告类 / 广告配置键；不导入破解、会员、越狱检测和第三方插件开关，也不会把原始 selector 列表直接变成可执行规则。
- 归一化格式：`FLEXing.ExternalAdLexicon/v1`，字段包括 `version`、`sdkClasses`、`apps`、`splash`、`strong`、`filters`、`adConfigKeys`、`gates`。模板见 [`docs/FLEXing.ExternalAdLexicon-v1.template.json`](docs/FLEXing.ExternalAdLexicon-v1.template.json)。

外部情报只用于候选发现与草稿生成；由情报生成的规则始终以**停用状态**保存，需逐条人工核对。项目仍保留通用广告 SDK 识别预设（用于 SDK 指纹和方法签名校验），它们不是导入的 App 专属规则库。
近期重心是**全局广告探索**、**列表占位自愈**、**AI 分析包导出与回导**、**启动广告备用跳过 + 位置记忆抢跑**，以及**注入诊断与稳定性**：全局广告探索已升级到 14 维组权重评分（分档 30 / 60 / 80）、45 秒深度扫描观察窗与混合容器防误杀；广告被隐藏后残留的空白行由「列表占位自愈」（F6）在尺寸层收掉；网页广告改为纯 CSS 选择器隐藏，域名拦截入口已下线。

> **免责声明**：本项目仅用于调试自己开发或拥有授权的 App。项目不提供、也不支持会员 / VIP / 付费权益解锁等绕过付费的功能。请勿将本工具用于侵犯他人权益或违反当地法律法规的场景。

---

## 目录

- [English](#english)
- [中文简介](#中文简介)
- [外部情报库：默认空库，用户主动导入](#外部情报库默认空库用户主动导入)
- [功能特性](#功能特性)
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
- FLEX Globals 里并列注册四个入口：`FlexPatch 规则`、`FlexPatch — 导出AI分析包`、`FlexPatch — 识别诊断`、`FlexPatch — 规则检查`；FLEX 底部工具栏新增 `ads` 按钮进入全局广告探索。
- **统一外观（与宿主 App 解耦）**：FLEX 是注入进目标 App 的，宿主进程里的 `UIAppearance` 全局设置（`UILabel` 字体、`UIBarButtonItem` 前景色、全局 `tintColor`、透明导航栏 appearance）会把 FLEX 面板里的文字换成 App 的自定义字体，甚至让「全选 / 批量 / 全部 / 添加所选」这类按钮变成透明。现在这些按钮统一为固定系统字体（普通 15 medium / Done 15 semibold）+ 统一色板（与 `FLEXColor` 一致的系统蓝 / labelColor），并显式写死 normal / highlighted / disabled 等全状态 `titleTextAttributes`；导航栏与工具栏使用独立的 iOS 13+ `UINavigationBarAppearance` / `UIToolbarAppearance`（明确不透明底色），FLEX 窗口内文本再做字体族归一与透明色兜底，宿主 App 自身的 UI 一律不改动。实现集中在 `Shared/FLEXingUIStyle.h`（纯 `static inline` 头文件，零编译单元 / 零链接符号）；新增按钮时调用 `FLEXingStyleBarButtonItem(item, nil)`，新增页面时在 `viewDidLoad` / `viewWillAppear` 调用 `FLEXingApplyUniformAppearance(self)`。
- **提示与二次确认**：`Shared/FLEXingNoticePanel`（`FLEXingShowNotice` / `FLEXingShowConfirm`）用自绘不透明卡片 + 独立 `UIWindowLevelAlert + 100` 窗口，绕开「系统 `UIAlertController` 在 FLEX 透明窗口上只剩几个字」和「广告 SDK 悬浮窗层级更高盖住弹窗」两个问题；需要输入框的场景仍用系统 alert。

### 规则引擎

- **L1 方法层**：跳过方法、覆盖返回值、修改参数、先调用原实现再覆盖返回值。
- **L2 视图层**：隐藏、透明、禁用交互、移出视图树、倒计时归零、触发跳过控件、持久隐藏（抗 cell 复用）、坍陷信息流广告 cell 的 `contentView`（F5）。
- **L3 布局层（旧版，仅兼容保留）**：约束归零、frame 归零、列表行高归零 —— F6 已在尺寸层接管行高，新建规则不要再选，详见[动作复核](#f6-完善后动作还留着哪些1723-复核)。
- **条件拦截**：通过 `conditionKeyPath` / `conditionValue` 只在指定条件下生效，避免误伤；一条规则可带多条命中条件（最多 8 条，全部满足 / 任一满足），条件可以看 self 的属性、也可以看第 N 个参数本身或它的属性（等于 / 不等于 / 包含 / 开头 / 结尾 / 大于 / 小于 / 为真 / 为假 / 为空 / 非空 / 类型是）。看第 2 个以后参数、或第 1 个参数不是对象时，typed 包装拿不到参数，会自动改用转发引擎以兼容模式安装（较慢，无需任何开关）；旧版本管理 App 保存过的多条件规则会明确显示「条件丢失」而不是变成无条件生效。
- **规则管理**：启用/停用、置顶、搜索筛选、批量删除、批量设置动作、单条详情编辑、安装状态回显。

### 去广告

- **全局广告探索（ads）**：一次性扫描全部窗口的视图树，按 14 维组权重评分，只把高置信项列入清单，一键清扫并落盘为按 App 隔离的持久规则；详见 [全局广告探索](#全局广告探索)。
- **启动 / 插屏备用跳过**：只有单 App 开关的可选功能，冷启动 10 秒窗口内以事件钩子 + 有界扫描识别并触发跳过控件，成功后自动记录坐标并学习规律（稳定 / 周期 / 无规律分别处理），关闭开关即清除已学位置；详见 [启动广告备用跳过与位置记忆](#启动广告备用跳过与位置记忆)。
- **信息流广告**：广告标记 getter 覆盖（`isAd` / `isAdvertisement` / `isPromoted` 等）、数据层广告数组过滤（`FilterAdItems`，Swift 模型不支持 KVC 时按模型类名兜底）、共用 Cell 场景只坍陷 `contentView` 而不写 `hidden` / `alpha`，避免复用带走状态。
- **广告类族记忆（自动积累的跨 App 公共资料库）**：自动判定一定有判歪的时候，尤其是数据层删条目这种重动作，所以这套判定不是单向的。本 App 的「已经证实是广告的类」写在**目标 App 自己的容器**里（`Library/Preferences/…admemory.plist`，注入进程写自己的容器，不碰共享配置）：来源有三类——类名硬证据（数据层确实剔掉过广告条目）、全局清扫里用户逐条确认执行过的广告类、旧版本手动标记。**批量测试时加的规则不算证据**（那类规则常常连作用都不确定，拿它扩宽自动判定会把误判固化成长期结论）。管理 App 在启动 / 回前台时把所有 App 记忆里的**强标识类**（Swift 模块限定名、已知广告 SDK 类前缀、数据层类名硬证据）汇总进共享公共库 `com.github.devnoname120.flexing.adlibrary.plist`，注入 App 只读；短通用类名只留在本 App，避免跨 App 重名误伤。下次同一个广告位换样式子类（大图 / 竖图 / 视频 / 图集 / 各渠道变体）时，**按类族（父链）直接命中**，不再依赖类名词表。本 App 的白名单（「这不是广告」）优先级最高：自身或父层命中即否决，公共库也不能盖过它。这套记忆不再有显式设置分区或管理页，后台学习、后台生效。
- **识别诊断（几 KB 的判定证据）**：广告漏判时不用再导几十 MB 的分析包。FLEX → Globals →「FlexPatch — 识别诊断」会把这次运行的三件事打成一份小 JSON：哪些类被当成广告处理了（含祖先链）、数据出口接管了几个 / 剔掉几条 / 出口有没有「接管了却一条没剔」、以及**类名不含广告语义却被规则藏掉的类**（词表缺口最强的线索）。整份报告只有判定证据、不含完整视图树。
- **规则检查（命中 ≠ 有效）**：规则列表里的「命中 N 次」只说明钩子匹配上了，不代表广告真的消失。这一页在每次视图层命中后 0.6 秒回看一眼那个视图，给出三种结论：**有效**（看不见了、也没留空白）、**空白**（藏住了但列表行还占着高度——`hidden` 只影响绘制，行高由 delegate / layout 决定）、**无效**（命中后仍看得见，多半被列表复用重新显示）。判为空白 / 无效时会再等 2.4 秒复查一次，占位自愈把行收掉就改判有效，不会把已经修好的报成问题。只观察、不改视图；问题优先排序，点进去能看到这条规则到底做了什么、藏掉的是不是广告类。批量加过一堆说不清作用的规则时，用它把「真的在干活」和「什么都没改变」分开。FLEX 全局菜单第 5 个入口，管理 App「设置 → 数据与诊断 → 规则检查」可跨 App 看落盘结果。**2.3.23 增强**：列表直接合并各 App 容器 hits.json 的 `status`，显示每条规则的注入/装载状态（已安装 / 已装载·待触发 / 待安装 / 类未加载 / 方法不存在 / 签名不符 / 未装上 / 未上报），「全部 App」页以「规则库 ∪ 审计结果 ∪ 命中统计」并集展示（L1 方法规则不再消失）；可见性样本因滚动 / Cell 复用记为「未判定」时不再覆盖已有有效结论；只要命中过就徽标显示绿色「已命中」（方法层 / 非可见性动作命中即生效），概览单独统计「已命中(未采样可见性)」，排序为问题 → 有效 → 已命中 → 未装上 → 未命中 → 未上报。有两处判定会让结论反过来，现已修正：宿主行从视图**自身**开始找（`隐藏 XXCell` 这类规则原本会被误报「有效」，实际留着整行空白）；复查时若 cell 已复用成别的 indexPath，按「未判定」记，不再把复用后的可见当成「规则无效」。管理 App 的「清除」现在会真正删掉目标 App 容器里的落盘文件。**2.3.24 增强（方法层效果证据）**：方法层规则没有「某个视图不见了」的可见性样本，改为用三类证据判定——① 直接效果：`过滤广告条目` 实际移除的条数、`拦截广告插入点` 拦截次数、`自动清扫广告子视图` 清扫个数、`触发已验证的结束/跳过` 是否真的调用了结束方法；② 返回值对照：对 0 参数 BOOL 纯谓词（`is/has/should/can…`）抽样调一次原实现，比较「原返回值」与「规则改写值」是否不同（最多 3 次，不改原流程）；③ 屏幕旁证：命中后 0.6~2.4s 扫描窗口是否仍有可见的广告语义视图。据此方法层规则显示 有效 / 疑似有效（旁证）/ 疑似无效（返回值对照全同、数据层命中却零效果、命中后屏幕仍见广告类视图）/ 仅命中（钩子跑过但无效果证据），概览与排序同步区分；详情页给出逐项证据数字与解释，仍只观察、不改规则。
- **信息流广告数据层过滤**：比隐藏更彻底的一层——直接把「喂给列表的数组」里的广告条目剔掉，列表根本不会为它建行（也就没有空白占位、没有隐藏后被复用的时序问题）。不认具体 App 的类名，启动时在后台枚举运行时类，接管几类「返回数组」的列表数据出口：`IGListBindingSectionController` 的 `sectionController:viewModelsForObject:`（item 级）、`IGListAdapterDataSource` 的 `objectsForListAdapter:`（section 级）、以及业务列表适配器的 `generate*ListViewData:`（虎扑 `HPADBaseRowViewModelAdapter`）。判据只认硬证据：驼峰边界上的 `AD` 整词（`HCMainListADViewModel` / `GDTNativeAd`）与广告 SDK 前缀（`HCAD` / `GDT` / `BUAD` / `CSJ` / `Pangle` / `Noah` / `Sigmob` …），**刻意不用 `recommend` / `banner` / `sponsor` 这类宽松词**——那一层是「选锚点」，判错只影响一条规则；这里删对象，判宽了会把正常推荐条目整屏删光。返回非数组（或数组里没有广告）一律原样返回，保持对象身份。跟随「去广告 / Hook 规则」总开关，零常驻扫描。
- **信息流广告视图兜底隐藏**：规则锚点只能覆盖「采样到的那一种广告样式类」，同一广告位换个素材类型（大图 / 竖图 / 图集 / 视频）就换一个子类渲染，规则随之失效——表现为「大多数时候能屏蔽，偶尔又冒出来一个」。本模块不认具体类，启动时在后台枚举运行时类，只挑「类名带广告语义」且不是 Cell 的 `UIView` 子类族根，给 `didMoveToSuperview` 装类级钩子：这类视图一旦进入某个带 `contentView` 的 Cell 子树就 hidden 掉自己，行高由 F6 在尺寸层收掉（内容回来自动还原）。广告 Cell 类一律跳过（共用 Cell 被 `hidden` 后复用到普通行会整行消失，那是 F5 受控坍陷的职责）；全屏广告视图挂不到 Cell 上，不归本模块管。跟随「去广告 / Hook 规则」总开关，零常驻扫描。
- **列表占位自愈（F6）**：广告藏起来之后那块空白由它在**尺寸层**收掉——不识别广告、也不依赖规则，只看「整行确实什么都看不到却仍占高度」。四条尺寸通道：`preferredLayoutAttributesFittingAttributes:`（collection self-sizing）、`systemLayoutSizeFitting:`（UITableView 自适应行高）、`collectionView:layout:sizeForItemAtIndexPath:`（IGListKit `IGListCollectionViewLayout` / 固定尺寸 FlowLayout 这类**根本不问 cell 要尺寸**的布局）、`tableView:heightForRowAtIndexPath:`（delegate 直接给行高的 UITableView —— 此时 cell 的 self-sizing 完全不参与布局，只装 cell 钩子收不掉，必须接管 delegate）。后两条按列表实例 + indexPath 记账，确认后返回 0 高并主动让布局重排，数据快照变化时逐条验下标，宁可短暂还原也不误收真实内容。**隐藏即收**：规则 / 兜底隐藏亲手藏掉某行内容的瞬间，会直接把这一行登记成「已确认空白」（扫描只看可见 cell，被藏掉的行走完 3 次确认要 1.8s，滚过去就先看到一块空白），下一帧布局高度就归零（表格行也走这条，不再跳过 `UITableViewCell`）。绝不压 `contentView`；连续判空才收紧、内容一出现立刻还原，可重新播放/滚动不闪烁；启动后先按 0.2s 连扫 6 轮压缩首屏空窗；扫描按容器去抖、列表容器带弱引用缓存（不再每 0.6s 重走整棵视图树），重排请求也按列表去抖并延到下一 runloop，避免信息流滚动掉帧。默认开启，只有单 App 开关（没有全局总开关），在应用设置里开关。**整屏单页不碰**：照片浏览器 / 全屏翻页器刚弹出时，图片还在下载，内部 `scrollView` 尺寸为 0，这一行与「空白占位」长得一模一样；一旦被收成 0.01 高，图片加载完也没有机会再长回来（表现为「点开大图，全屏显示一秒后自己消失」）。所以这一行只要「高度接近整屏」或「所在列表是满屏横向翻页器（`pagingEnabled` + 横向 FlowLayout / 只有一屏内容）」就一律放行；cell 子树里带可缩放 `scrollView`（捏合放大）的也放行——空白只代表图片还没下载完。

  **F6 准入闸门与自锁修复**：「什么行不许收」收进唯一准入闸门，五条尺寸出口 + 三条记账入口一律先过它，避免判据散落多处、每加一条通道就漏复制。修掉「收成 0.01 后子视图被压成 0 高、判空把坍陷结果当成没内容、行再也长不回来」的自锁；行记录带 45 秒存活期 + cell 类名校验（下拉刷新 / 顶部插入导致 indexPath 错位时立刻撤销旧记录，不会把正常帖子收掉）；诊断包 `protectedBy` 写明这一轮被哪条判据放行了几次。尺寸来源钩子先登记记录再换 IMP，并校验方法参数个数，避免接管瞬间退到父类尺寸或 ABI 不匹配。

  **热路径性能护栏**：曾出现的卡顿根因是主线程定时器跑全类表扫描 + 批量替换第三方 SDK 的通用动词方法，叠加高频布局遍历且没有上限。现在给所有热路径加了预算与可观测性：单轮 F6 扫描超过 4ms 就自动跳过接下来 2 轮（快扫阶段不跳，首屏消闪不受影响），用户拖动 / 惯性滚动时绝不重走整棵视图树（沿用弱引用容器缓存），扫描抛异常只记账不把宿主 App 带崩；诊断包 `modules.placeholderHealer.perf` 输出 `lastTickMs` / `maxTickMs` / `overBudgetTicks` / `budgetSkips` / `scrollSkips` / `tickExceptions`。另有几处针对性优化：`PersistentHidden` 的类级 `layoutSubviews` 钩子把同一实例重复排队的占位回收合并成一个主队列任务；`AutoCleanAdSubviews` 与 `FilterAdItems` 的类名判定按「类名 + 关键词」缓存；Swift 模型 KVC 全失败的类确认一次后直接走类名兜底。整类枚举（视图兜底 / 数据层过滤）都在专用串行后台队列，不在主线程。

  **整链答案表与失效凭证**：像「2、9、1、0、3 比大小」比熟了一眼就能套答案 —— 只要数字没变就不必逐个重比。信息流数据层把判定结论按类名缓存，稳态下每个数组元素只剩一次缓存查询。答案表按「输入会不会变」拆成两层：
  - **第 1 层 · 纯类名硬证据**（自身 + 父类链 3 层）：输入只有类名，词表编译期写死、继承链运行时不变，答案**永不失效**、也**不跟随 App**（`HCADxxx` 在哪个 App 都像广告），任何时候都不清空。
  - **第 2 层 · 整链结论**（白名单 → 类名硬证据 → 记忆族兜底）：依赖本 App 的记忆快照，带「记忆版本号」。用户标记「这不是广告」/ 撤销白名单 / 插件新学到一个族根，版本号自增，旧答案整体作废重算；重算只重走白名单和记忆查表，第 1 层直接套用。只有**真的换了 bundle** 才清第 2 层：注入进程是一个进程一个 App，管理 App 是独立进程、不编译数据层，切换目标 App 不会碰到它；关掉再打开数据层开关属于同一个 App，答案原样保留。
  - **命中路径无锁、命中率可见**：三张表都用线程安全的 `NSCache`。类名硬证据与族根判定均按类缓存，新学到的族根对进程内已判过 NO 的类下一次判定即生效，无需等冷启动；F6 的「隐藏广告信号」类判定同样按类缓存。诊断里 `modules.feedAdDataFilter.answerTable`（`countLimit` / `hits` / `misses` / `hitRatePercent` / `memoryGeneration` / `nameAnswerHitRatePercent`）与 `modules.placeholderHealer.perf.classVerdictHits/Misses` 能看到命中率随使用上升。
  - **关于冷启动**：跨启动、按 App 落盘的「熟练度」是 `admemory.plist`（换 App 不清、撤销不加回），答案表只负责进程内不重复算；冷启动后要重算的只是每个类一次的类名分词，几百个类合计毫秒级，不值得为省这点开销再落盘一份结论、引入新的失效管理与文件权限处理。
  - **明确不做**：不把「规则检查判为无效」自动写成答案，不把 F6 的「这一行是空白」跨启动缓存，也不新增任何全类表扫描或常驻定时器 —— 热路径仍受 4ms 预算与滚动期护栏约束。

  **外部情报词库与详细类种子**：外部情报生成器读取词库顶层 App 专章，把人工复核过的 `adClasses` 并入 app 类名词库、`adConfigKeys` 并入数据层字段词库，不因标签写成「界面净化」而整段丢掉；词库诊断输出 `bundleAdConfigKeyCount`，容器热更新同样支持 `adConfigKeys`。学习型判据自动把这些配置键加入候选池，由分离轮次决定是否真正进入过滤。`FLEXingAIContextBuilder` 的详细类种子包含「外部词库 App 广告类 + 已有规则里的广告类」，即使当前页面没引用也不会被详细类上限裁掉，使数据层插入广告能进入智能识别与 AI 校验；数据模板只生成草稿 / AI 上下文，不自动加入行为引擎。

  **钩子仲裁、跨启动降级与防误伤**：`FLEXingHookRegistry` 做全局钩子仲裁 —— 以 `(class, selector, isClassMethod)` 为 key 记录 baseIMP 与 owner 栈，安装返回「安装前实现」保持链式调用，卸载只摘自己的 owner；不在链顶时先标记 revoked，绝不把别人的钩子覆盖成过期实现，诊断 `modules.hookRegistry.conflictCount` 可直接看到多模块踩同一 selector。开屏终结、整页广告位接管、数据层过滤三处已接入。整页广告位接管按「模块 + App + 版本」落盘 `disabledClasses` 与 pending/stable 状态，装钩后 8 秒内异常退出则下次冷启动停用该模块，版本升级后自动重试（主动 stop 不算崩溃）。S2 定时器 fire 前校验 action 语义（`countdown/tick/remain/left/time/timer` 白名单），并在屏上能看到倒计时时要求数字真的变小才继续，避免把埋点 / 轮询 / 心跳的 1 秒重复定时器连续触发。外部情报库支持容器热更新：`flexing.externalrules.plist` 的 version 高于内嵌表且 sdkClasses 为非空数组才覆盖，否则继续用内嵌兜底，诊断输出 `overrideLoaded / overrideVersion`。规则健康检查按 App 版本累计无效次数（`badRuns`），连续 2 版无效或单版本无效占多数时标「待复查 / 建议停用」，规则检查列表支持左滑一键停用；右上角「清理」支持自动停用 / 删除无效规则、清理已删除规则的残留记录、清空检查记录。数据层判据加线上影子采样：新判据 YES、旧判据 NO 的类按类名去重计数写入 `modules.feedAdDataFilter.shadowSamples`。

  **启动广告的时间层控制点**：`countdown / remainingTime / adTime / skipSeco / tick / timerFire` 等选择器进入方法控制点识别；setter 支持浮点参数置 0，getter 返回 0；`void` 的 tick / countDown 计时驱动不生成建议（跳过会把倒计时冻住、开屏永不结束），但 `skipCountdown / endCountdown` 这类「立刻结束」动作保留，对象型返回也不自动生成。根除层补充 `requestLaunch / loadLaunch / launchAdRequest / fetchAd / startRequest / shouldLaunchAd` 等请求 / 预加载命名。开屏类方法控制点统一抬权并排在最前（全局扫描有 120 条上限，避免开屏建议被信息流数据层建议截断），每个类多留 3 条建议以避免「倒计时」被 maxCount=3 截断。清扫时若存在真正的开屏根除点（倒计时归零 / 拦截请求 / 结束动作），启动广告不再写类级隐藏规则，改为自动并入这些方法级 L1 规则并落盘（只拦埋点、纯统计的 helper 不计入，仍保留隐藏兜底）。`FLEXingLaunchLifecycleAnalyzer` 覆盖 `timeUp / countdownEnd / countdownFinish / skipAd / closeAd` 等「倒计时走完即结束」落点。

  **开屏判定与候选分级**：开屏判定不绑死「独立窗口 / 高层级」—— 整屏（面积 ≥0.72、不在滚动列表、不在 Cell 内）且带跳过 / 倒计时，或类名命中开屏命名，即归为 `Launch`，主 window 里铺满整屏渲染的开屏也能出现在「启动广告」分组；开屏类名补充 `StartView / StartAD / StartPage / OpenAd / ColdStart` 等国内命名。广告 SDK 类 + 广告标识文本叠加会获得加成，消除临界分数抖动。只有几何 / 形态证据（横幅尺寸、悬浮小窗、贴边、大图、异构模板）而没有任何语义 / SDK / 文本 / 跳过证据的候选被钳制到推荐线以下，只留观察档。开屏候选不因「混合内容宿主 / 通用复用模板 / 广告与正文混排」被误扣分。

  **启动跳过的收尾与注入范围**：跳过窗口的最后一轮先 `disarm` 再继续把这一轮扫描 + 合成点击跑完，窗口结束立即 `return`，未武装时入口直接返回 `NO` —— 避免动作落在用户已经开始下滑的首页信息流上。关闭词 / 无文字右上角按钮 / 广告类名关闭方法 / OCR 坐标点击 / HID 只对「提升层级窗口 / 广告类名窗口 / 盖在主窗口上的铺满整屏开屏容器」生效，且任一滚动容器处于拖动 / 减速 / 跟踪时一律不注入，避免误点信息流里的横幅「×」。HID 兜底按公开签名构造事件（`IOHIDEventCreateDigitizerEvent` / `…FingerEventWithQuality` 的参数个数与 `IOHIDFloat` 在 64 位上的 `double` 类型），签名错位会造出坏事件、等于没点。

  **占位收回后不再「又出现」**：空白占位塌陷收回后再度出现，根因是 F6 行记录有三条会被瞬时状态误删的路径（删掉记录等于把刚收掉的行还原成空白、下一轮再收一次）：条目由多变少时不再整批清空，只删「新下标已越界」的记录；`reloadData` / 数据源重建 / 切频道读到 0 个分区这类瞬时空快照先跳过本轮校验，等非空快照再验；被规则藏掉的广告在素材刷新或 cell 复用重绑时闪现一帧可见，不再当成「内容回来了」，只有可见内容里出现广告类视图时才保留坍陷并刷新记录存活时间。

  **关闭开关立即还原规则效果**：撤销授权不只卸载规则表与还原方法 IMP，还遍历窗口树把已经写在视图实例上的 `hidden` / `alpha` / 交互状态按原值还原、并撤销占位坍陷（规则隐藏前记录原值，兜底隐藏模块同样登记）；否则仍留在屏幕上的旧视图继续保持被规则改过的样子。备用跳过是独立的单 App 开关（2.3.49 起已脱离 `PatchesEnabled` 闸门与首页总开关），只有该 App 的备用跳过开关关闭时才会停止扫描与合成点击。

  **首页总开关与网络遗留状态**：首页 App 开关是真正的总开关，同时写入 `Enabled`（FLEX UI）与 `PatchesEnabled`（规则），两者都开启才显示「已启用」；关闭后 FLEX 和规则都停止准入，有规则的 App 仍保留在首页便于重新开启。部分 App 曾因 FLEX 的 `+load` 读取宿主里遗留的 `com.flex.FLEXNetworkObserver.enableOnLaunch=YES` 而持续安装网络钩子导致无网络；现在在首次 `dlopen(libFLEX)` 前一次性清为 NO 并用独立标记保证只清一次，不删除 FLEX 网络功能，之后手动开关不受影响。

  **网络监控策略**：完整保留 FLEX 自带的 `Network History` / `FLEXNetworkObserver` 及其手动开关，只移除插件自己添加的启动自动开启链路（不调用 `setNetworkDebuggingEnabled:YES`，不读写相关偏好键），旧共享 `NetworkMonitoring` 键也不再读取。FLEX 自身功能与宿主网络行为不因插件被额外拦截或禁用。

  **首页排序、准入展示与首帧**：首页顺序是持久化的自定义顺序，不随 Updated / 异步刷新乱动；支持长按整行拖动，新 App 只追加末尾，纯排序不发 Darwin 热重载。首页展示为「有规则 ∪ 应用加载勾选」，`PatchesEnabled=NO` 只表示未启用、不从列表消失。滚轮 cell 在创建和 `willDisplayCell` 阶段就应用中心距离对应的缩放 / 透明度，避免首帧先大后小。智能识别中心不在后台线程遍历 UIView / CALayer、读取列表 delegate / dataSource 或对宿主对象执行 KVC，报告构建在主线程并延至 loading 首帧之后，避免 UIKit 竞态闪退。网络监控默认关闭且忽略旧自动开启值（见上）。

  **FLEX 符号冲突防护**：多个 App 曾出现主线程 `EXC_BAD_ACCESS / SIGBUS / KERN_PROTECTION_FAILURE`，栈顶是 `FLXWindowClass + 0`。根因是动态符号冲突：`FLXWindowClass` 为跨编译单元 `extern` 而声明成非 `static`，被导出进动态符号表；当 FLEX 已被其他 tweak 预先加载，`dlsym(RTLD_DEFAULT, "FLXWindowClass")` 会先命中本 dylib 自己的同名数据对象而非 libFLEX 的函数，把变量地址当函数指针调用即触发 NX 保护。修复是给 `FLXWindowClass` 加 `visibility("hidden")`，保留同 dylib 内跨编译单元链接但不导出，`dlsym` 只命中 libFLEX 真函数。

  **跨语言符号链接**：`.m`（C 链接）与 `.xm`（C++ 链接）跨编译单元引用自由函数时，声明与定义需要 `extern "C"` 包裹，否则名字修饰不一致导致 undefined symbols。已对 `FLEXingShowNotice` / `FLEXingShowConfirm`、`FLEXingSetPatchRulesActive`、`FLEXingFLEXUIDidBecomeAvailable`、`FLEXingInstallStatusBarEntryHooksOnce` 等跨语言引用统一处理，写法与 `FLEXingConfig.h` / `FLEXingAppConfig.h` 一致；`FLEXingProcessIdentity.h` 全是 `static inline`（不产生外部符号）。

  **采集页与诊断的几处修正**：采集页进度定时器用 `timerWithTimeInterval:`（不自动入 RunLoop）只手动加一次 CommonModes，避免 default 与滚动 tracking 下每周期触发两次让「已用时」走得飞快、20 秒上限提前命中。海报拦截 `shouldSuppressViewController` 装在 `UIViewController` 上、每次 present 都判，改用 `class_getName` 的 C 字符串做大小写不敏感子串匹配（类名是纯 ASCII），热路径零分配。启动诊断 trace 默认开启，写入各 App 容器供排查；管理 App「设置 → 数据与诊断 → 注入诊断」按每次冷启动显示启动结果（时间 / App / 是否成功 / 规则条数）。

  **注入范围、Hook 写法与越狱兼容**：`Tweak.xm` / `SpringBoard.xm` 的 `%hook` 全部收进 `%group`，`%ctor` 第一条语句判分享进程并直接返回，其余钩子只在通过准入门禁后由幂等的 `…HooksOnce` 函数 `%init`（重复 `%init` 会让 `%orig` 指向自身而无限递归），FLEX 延迟载入路径也走这些入口。WKWebView init 替换放在 `+initialize` 之后的 `armHooksIfAllowed`，进程范围（`.appex` / `PlugIns` / `.xpc` / 未授权 bundle）由 `Shared/FLEXingProcessIdentity.h` 统一判定，注入侧与管理侧共用语义。热重载与停机全部回主线程：规则重载后台只读盘 + 分类、主线程翻转钩子，`FLEXingPullPosterGuard` / `FLEXingPlaceholderHealer` / `FLEXingViewEngine` 的 stop / 还原钩子自动切主线程；钩子入口把原始 IMP 读进局部变量再调用，持久规则查表放进 `_lock`。注入进程绝不 read-modify-write 共享偏好：启动日志、元素选取消费、启动守卫状态都写本进程容器 `~/Library/Preferences/`，安全模式带 10 分钟自动过期（`safeModeEnteredAt`），避免沙盒里首次写失败被当成反复崩溃锁死。Hook 写法上，`OBJC_ASSOCIATION_ASSIGN` 裸挂视图改弱引用盒，`object_getIvar` 解引用改 KVC + `@try`，给类装方法先 `class_addMethod` 再替换、绝不改到父类，广告 SDK 预设校验用 `class_copyMethodList` 沿父链比对（不触发 `+initialize`），dyld 新镜像回调去抖 0.3 秒、挂起规则不设重试上限。越狱兼容上，`postinst` 优先 `uicache -p /Applications/FLEXingManager.app` 精确注册（失败才回退 `-a`），`lsd` / `SpringBoard` 用 SIGTERM 而非 `-9`，探测 `JBROOT`、每步失败原因打到 stderr；`Makefile` 打包前核对 `control` 的 `Architecture` 与 scheme 一致。

  **准入判据与 F6 护栏**：补丁只走 `Applications` 条目；历史 Force Open 勾选写入的 `Enabled` 仍走兜底准入。trace 的 `settings` 带 `admitReason=`（`granted:PatchesEnabled` / `denied:Enabled=NO` …），首页只列已准入的 App。F6 自愈在冷启动与热重载两条路径都改成有启用规则才启动、规则清空即 stop 并还原尺寸钩子，模块内部还有自己的规则闸（`_bundleHasEnabledRules`，启动时判一次、每 3s 复查）。判据上，加载中豁免（子树有 `UIActivityIndicatorView` / `UIRefreshControl`、正在运行的图层动画、或类名带 skeleton/shimmer/loading/placeholder 的行）一律放行 —— 这类「整行看不到内容」是内容还没到，收掉它会让分页阈值与插入记账错位；单容器坍陷上限 12 行；表格空更新在拖动 / 惯性期延后到停稳后重试，避免搅乱 UIKit 批量更新事务。诊断新增 `ruleGate`（`passed` / `stops`）与 `guards`（`loadingSkips` / `rowLimitHits` / `maxConfirmedRowsPerContainer`）。

  **统一停机与恢复路径**：撤销授权、安全模式、全部卸载三条路径共用一份 `_teardownAllModules` 清单（卸 L1/L2/L3、关网络层、停自愈 / 兜底隐藏 / 数据层过滤 / 海报拦截 / 命中统计、清 onViewAppear 队列）；安全模式先判先退、一个模块都不启动，热重载也判安全模式。视图层只做 `hidden`、被藏出来的高度只有 F6 会收，两者同门槛启动、同门槛停止、模块内部各有规则闸（`FLEXingRuleStore hasEnabledRulesForBundle:` 统一口径）。F6 的 stop / 卸载后要把收掉的行「长回去」，统一走 `_requestInvalidate:`（保证主线程 + 容器在窗口上，表格空更新滚动中延后 + `@try`），不从后台串行队列直接 `beginUpdates/endUpdates`／`invalidateLayout`。网页广告钩子的进程范围加闸：`.appex` / `PlugIns` / `Extensions` / `.xpc` / 未授权 bundle 一概不装。`flexpatchRulesActive` 按「授权 + 非安全模式 + 确有启用规则」三条件计算，并通过 weak 回调 `FLEXingSetPatchRulesActive(BOOL)` 在热重载 / 卸载时同步翻转。

  **整页广告位（结构性留白）**：小说翻页时某些页夹的全屏广告即使隐藏仍整页空白 —— 根源是广告独占一「页」，页槽位由 `pageDataSource` 决定，视图层 `hidden` 与 F6 的 cell 行高坍陷都碰不到它。分析包顶层 `fullPageAdSlots` 标出页容器 / 滚动容器 / 铺满整页的广告覆盖视图 / `bodyContainerCount` / `f6Applicable:false` / `remedy`，规则检查把落在整页广告位上的隐藏判为 `blank`。边界：插件不改 `contentOffset` 做自动跳页（翻页器有进度记账，强改偏移可能跳章或来回弹），真正解法是数据层把该页从页序列剔除；插件不提供通用整页跳过能力。另修了 FLEX `FLEXTabList` 转场中把 nil 快照塞进 `NSMutableArray` 导致的 `SIGABRT`（`flex-snapshot-nil-fix.patch` 给预览图与 tab 列表加双保险），采集页「一句话描述」的多行 `UITextView` 加了「完成」工具条、点空白 / 拖动收键盘、键盘高度补进 `contentInset`。

  **不做通用整页跳过（铁律）**：判断「这一页是广告页」只能靠 App 私有方法名 / getter 词表 / 广告类名猜（F6 能通用是因为它完全不认广告、不认 App，只判 UIKit 结构），整页广告两轮实测都没修好。更严重的是后台串行队列遍历 `objc_getClassList` 并逐类调 `class_getInstanceMethod` 会触发 `resolveInstanceMethod:` / `+initialize`，导致启动期 `EXC_BAD_ACCESS` 与 `dispatch_once` 互等的 watchdog 超时；该模块已彻底删除，只保留纯采集、无 hook 的 `fullPageAdSlots` 诊断及其「结构性留白」结论。**铁律**：后台线程绝不对全类表调 `class_getInstanceMethod`；安全替代是 `objc_getClassList` 只取类指针 + 字符串过滤 + `class_copyMethodList` 比对方法名。可行的只有两条不通用方向：针对具体 App 的页序列做定向数据层剔除，或停用「隐藏该整页广告视图」的规则让广告正常渲染（拿不掉页槽位时，显示广告至少比翻到整页空白好）；插件不自动停用或改写任何旧规则。

  **显式准入（规则侧 opt-in）**：`FLEXingIsPatchesEnabled` 对 `Applications` 里没有条目的 bundle 不再默认返回 `YES` —— 否则每个被注入的 UIKit 进程都会跑完整规则安装链（后台全类表扫描、hook、通知监听），哪怕用户从没勾选过它、也没有任何规则，这正是崩溃能波及多个 App 的根本放大器。`FLEXingIsBundleAdmittedForPatches` 的判据：`Applications` 无条目 = 拒绝 → 显式 `PatchesEnabled` 优先 → 否则看应用加载勾选 `Enabled` → 都没有则拒绝。`%ctor` 的 `currentBundleAllowsPatches`、`installForCurrentBundle`、`_performReloadRules`、`_flushOnViewAppearQueue`、`FLEXingPullPosterGuard` 五处统一改用它；未授权 App 在 `%ctor` 走 `skip.disabled` 直接 return，连 libFLEX 都不 dlopen。兼容上，管理 App 启动与首页刷新各做一次 `FLEXingRegisterBundlesForPatches` 迁移，把「有规则但 `Applications` 无条目」的 bundle 补登记为 `{Enabled:NO, AutoShow:NO, PatchesEnabled:YES}`（只补不覆盖、不改变 FLEX 面板行为），保证升级后旧规则不失效。勾选 = 用户显式授权；取消勾选会同时关掉 `PatchesEnabled`（无规则分支）彻底停用。首页右侧开关是「规则开关」，与应用加载页的 FLEX 面板开关是两回事。

- **下拉海报广告拦截**：下拉刷新越过阈值后弹出的全屏海报广告（虎扑推荐页 `HCADManager.HCPullPosterADV2ViewController`，自带「摇一摇」跳转）会被直接拦掉——刷新保留，广告不展示。两层拦截：类级把 `showFromViewWithSourceView:` 变成空实现，另有 `presentViewController:animated:completion:` 兜底，类还没加载也拦得住；拦下后调用广告自己的 `closeClosure`，让下拉头 / 刷新态正常复原。跟随「去广告 / Hook 规则」总开关，关掉补丁就不拦。
- **网页广告**：WKWebView DOM 坐标探测生成精确 CSS 选择器 + document-start UserScript / evaluate 双路径隐藏；**进程启动 3 秒内绝不调用 `evaluateJavaScript:`**（已验证的崩溃防护）。域名拦截动作与自定义域名设置入口已下线，只为兼容旧规则保留枚举与 API，不再注册任何拦截；详见 [网页广告](#网页广告)。
- **常见广告 SDK 一键预设**、按 App 归类规则与命中统计。

### AI 分析包

- FLEX 全局菜单【FlexPatch — 导出AI分析包】：导出**单个树形 JSON**，包含完整视图树、全部已加载类索引、关注类的完整方法与成员、ViewController 内部对象、规则规范 / 枚举 / 正反示例。
- **广告链路类会自动补全**：除关注类外，还会把关注类的**整个广告类族**（同一广告基类的全部样式子类：大图 / 竖图 / 图集 / 视频 / 各渠道变体）和关注类所在**广告模块的全部类**（自营广告 SDK 的 ViewModel / SectionController / Adapter / Presenter）一并以完整方法元数据导出，并在类索引里标 `inAdChain`。信息流广告换个素材类型就换一个视图子类，只导出「关注类」会看不到数据层、也无法覆盖同族样式。广告已被规则藏掉、页面上根本看不到广告视图时，还会按「模块广告密度」（模块内类名带广告语义的占比 ≥ 50%）自动挑出自营广告模块整体导出。
- 采集页只保留「关注目标 / 一句话描述 / 截图开关 / 脱敏开关」，分阶段采集、带进度 / 耗时 / 取消 / 超时，不联网、不上传。编辑描述时键盘上方有「完成」按钮，也可点空白 / 拖动收起；键盘高度会补进滚动区，底部导出按钮始终可滚动到。
- **schemaVersion 3：关系证据**（旧字段全部保留）。分析包不再只回答「页面上有什么」，还回答「广告数据从哪来、经过谁、在哪显示」：
  - `evidenceSummary` / `evidenceFusion`：由采集结果直接计数的证据概览，五个问题分开回答（是不是广告视图 / 广告数据模型 / 数据入口 / 显示位置 / 屏蔽是否误伤），`protectedNeighbors` 标出广告行相邻、必须保留的正常行，`recommendedNextCapture` 给出下一步该采什么。
  - `listStructures`：每个 `UITableView` / `UICollectionView` 的 dataSource / delegate / 宿主 VC / 分区行数，可见 Cell 的 indexPath、reuseIdentifier、绑定模型；视图树 Cell 节点带 `listCell`。
  - `dataFlow`：数据出口事件（首次出现 / 数量变化 / 新增对象及下标）、数组快照、过滤前后数量、Cell↔Model 绑定、对象关系（`relationKind` 区分 declaredReference / runtimeObservedReference / viewBinding / dataFlowEdge）。
  - `lifecycle`：与「基线快照」或上一次导出的差异（新增 / 消失的类、列表行数、Cell 换位）。`controlChains`：列表链是否真的被调用 + UIControl target/action。`ruleEffects`：规则命中、对列表 Cell 做视图层隐藏的规则警告、误伤嫌疑行、F6 放行原因、配置改写逐路径审计。
  - 详细类改为**分类别配额**（focus → 列表数据层 → 视图引用 → 广告链路 → 外部情报 → 其余），`coverage.classQuota` 记录每类请求 / 收录 / 丢弃。
- 采集页新增两个**多阶段采集**按钮（不是采集字段，不改变 intent）：「记录生命周期基线」（广告出现前点一次）与「列表运行时观察 30 秒」（对当前可见列表的 dataSource / delegate 装只读钩子，记录 indexPath → Cell → 模型、行数变化与点击，到期经 `FLEXingHookRegistry` 自动摘除）。
- `fullPageAdSlots` 会自动标出「广告独占翻页器一页」的结构（小说 / 漫画 / 图集常见）：给出页容器、滚动容器、铺满整页的广告覆盖视图与 `bodyContainerCount`，并注明 `f6Applicable:false`。这类结构隐藏广告后必然整页空白，视图层动作无效，别再堆隐藏 / 归零规则。
- 规则回导与 `FLEXingRules-*.json` 同构（顶层数组、数值枚举、schema=1）；导入时校验类 / 方法 / typeEncoding / 视图树节点，规则默认禁用、高风险动作逐条二次确认；详见 [AI 分析包与规则回导](#ai-分析包与规则回导)。

### 诊断与稳定性

- **注入诊断（每次冷启动的启动结果）**：`%ctor` 在启动链各退出点写 trace，trace 落在各 App 自己的沙盒容器（`Library/Preferences`，兜底容器 `tmp`）。管理 App「设置 → 数据与诊断 → 注入诊断」把每个 App 的每次冷启动汇总成一行结果：单行排版——**时间（精确到秒）· App 名 · 注入状态 · 成功数/总数**同一排紧挨排布（如 `14:05:32 高德地图 注入成功 3/3`；成功数加粗着色：全部装上为绿、有未装上为橙，`/总数` 为次要灰；跳过类显示 `已跳过 未授权` / `已暂停 安全模式` 等精简状态；空间不足时优先截断状态尾部、保住 App 名），顶部是今日概览（注入成功 / 跳过 / 中断），按天分组、全局按时间倒序；**已跳过默认折叠**（可一键展开）。点开一行看本次启动的 L1 成功 / 未装上、L2-L3 注册、规则总数以及按耗时排列的启动步骤（`ctor.reached` → `guard.process` → `settings` → `install.rules.loaded` → `install.l1.done` → `install.view.done` → `launch.summary` → `launch.result` → `install.stable`）。写入侧除旧 `launch.summary` 中文结论（原样保留以兼容旧日志）外，追加机器可读的 `launch.result` 行（`launch=<id> status=ok rules=3 l1_ok=2 l1_fail=0 l2l3=1 adskip=0`），并用同一条 `launch=<id>` 在 `ctor.reached` 里给本次启动打标；读侧优先用 `launch.result`，没有时回退解析旧 `launch.summary`；日志裁剪按记录条数封顶：单文件超过 **400 行**或 **256KB** 触发裁剪，按整行边界保留最近 **300 行**（留 100 行余量避免频繁重写）并在文件开头写 `trace.trimmed droppedLines= keptLines= droppedBytes= keptBytes=` 标记（读侧跳过标记行，不混进启动步骤）。仅开「开屏处理（备用跳过）」的 App 判为 `注入成功 · 仅开屏备用跳过`，不再误显示「未授权」。页尾「排查」页只给结构化摘要：概览（启动记录数 / trace 文件数与总大小）、精简路径自检（存在/可写/可新建，不再输出不存在的读错误）、按修改时间倒序的 trace 文件清单、最近 3 个文件末尾 30 行原始日志（其余省略并指路）。记录启动 trace 恒开（2.3.62 起不再有总开关，也不再读取历史偏好里的 `FLEXingDiagnosticsEnabled` 旧值，旧版关过也会恢复写入）。
- **路径诊断**：查看规则 / 偏好文件的实际落盘路径、容器规则文件自检、从目标 App 容器导入规则、清理或重建诊断文件。
- trace、规则、学习坐标都由注入进程写**本进程容器** `Library/Preferences/`，管理 App 扫描全部容器读取；不会 read-modify-write 共享 plist 覆盖管理 App 刚写的配置。
- 启动窗口统一使用 `FLEXingProcessElapsedSinceLaunch()`（`mach_absolute_time` + constructor 基准），不使用 `NSProcessInfo.systemUptime`（设备开机时长）。
- **方法候选规则联动**：智能识别中心的「全部方法候选」与首页方法候选同源同序，按当前 App 的规则去重键显示「✅已添加 / ⚠️已停用」，规则热重载后自动同步；概览已移除 14 维评分明细展开区，「列表与数据证据」分区也已移除。
- **控制链线索只读**：智能识别中心的广告控制链以只读方式枚举 UIControl 的 target/action，只有识别到候选时才显示该分区；候选需二次确认才进入规则编辑器，不执行 action、不模拟点击、不自动落规则，实际屏蔽由用户在规则编辑器确认目标、范围和动作。

### 独立管理 App「FLEXing」

固定四页：**首页 / 测试台 / 导入导出 / 设置**，规则导入导出只在第三页。

- **首页**：运行状态、应用统计、已添加应用列表（真实图标、名称、总开关），右上角「+」进入应用选择/搜索。
- **应用设置**：FLEX 状态、自动打开 FLEX、Hook 引擎策略、FLEX UI 加载时机、单 App 备用跳过开关（开启即自动学习位置，关闭即清除）、单 App 列表占位自愈开关、该应用全部规则、备注；右上角「+」直接启动目标 App。这两个开关没有全局总开关。
- **测试台**：顶部 App 图标滚轮只列出有规则的 App，首次进入停在最后一条规则所属的 App；**正中间的图标才是选中项**，App 多时首尾相接循环滚动，少时整组居中对称平铺；再点一次已选中的图标直接启动该 App。此后按**规则内容指纹**实时感知「哪个 App 的规则刚变过」并自动切过去（无论变动来自本页、应用设置页、导入还是目标 App 内新建），概况行会说明「已自动切到本 App」几秒；搜索中 / 多选编辑中不抢焦点。滚轮下方有可收起的 FLEX 快速开关（与首页的 FLEX 状态共用配置）。下方的规则列表只显示该 App 的规则，默认展开；导航栏搜索框常驻且只在当前选中 App 的规则内检索，切换 App 会清空关键词——**当前 App 0 命中但其它 App 有命中时**，空态会直接列出那些 App，点一行就切过去且保留当前关键词。每个 App 分组头右侧的「…」菜单可**收纳该组 / 倒序显示规则 / 删除该 App 未置顶规则（保留置顶规则）**：倒序时非置顶规则按添加倒序排列（最新加的排最前，置顶仍固定最上），带勾选态且自动记忆，下次进入沿用。左滑规则可**创建副本或删除**，置顶也在左滑菜单里（置顶行浅橙底），长按复制规则 JSON。多选沿用 iOS 原生交互（两指拖动 / 编辑态沿勾选框滑选）。
- **导入导出**：从剪贴板 / 文件（支持 `.json.gz`，自动解压）/ Flex3 补丁 plist / 目标 App 沙盒 / **分享收件箱**导入，导出为文件或复制 JSON 到剪贴板；导出统一为紧凑 JSON（省略与缺省值相同的字段、不缩进，读回值不变，约为完整字段 + 缩进的一半），导出范围选择页可开启 gzip 压缩输出 `.json.gz`（体积约 1/10，导入时按文件头自动解压）；导出后可走系统分享面板或「存储到文件」，见 [分享](#分享share-extension-与三通道导出)。
- **设置**：默认规则（Hook 引擎、FLEX UI 加载时机）、应用列表、数据与诊断（本地规则 / 偏好文件路径、**规则检查（含自动清理）**、**注入诊断（每次冷启动的启动结果与规则条数）**）、关于（版本、使用说明）。启动广告备用跳过 / 列表占位自愈不再有全局总开关，只在单 App 设置里开关；广告类族记忆不再有单独分区与入口（公共资料库自动积累）。

---

## 注入侧入口地图

| 入口 | 位置 | 用途 |
| --- | --- | --- |
| `FlexPatch 规则` | FLEX → Globals | 当前 App 的规则编辑器 |
| `FlexPatch — 导出AI分析包` | FLEX → Globals（与规则入口并列） | 导出分析树 / 导入 AI 规则 |
| `FlexPatch — 识别诊断` | FLEX → Globals | 几 KB 的判定证据（漏判排查） |
| `FlexPatch — 规则检查` | FLEX → Globals | 看每条规则命中后广告是否真的消失 |
| `ads` | FLEX 底部工具栏（views 之后） | 全局广告探索 |
| 智能识别中心 | 选中元素后 | 概览 / 元素地图 / 广告控制链（仅有识别结果时显示） / 方法候选（含规则联动） / 全局类 / 广告 SDK 一站式识别（另有 45 秒深度行为观察；列表与数据证据分区已移除） |
| 启动广告备用跳过 | 探索页右上 / 单 App 设置 | 无需手动操作，冷启动自动生效 |

---

## 规则引擎

| 层级 | 作用对象 | 常用动作 |
| --- | --- | --- |
| L1 | Objective-C 方法 | 跳过方法、覆盖返回值、修改参数、先调用原实现再覆盖、数组广告过滤、自动清扫广告子视图、持久隐藏、WKWebView CSS 隐藏（虚拟类 `FLEXingWebAdHider`） |
| L2 | UIView | 隐藏、透明、禁用交互、从视图树移除、倒计时归零、触发原生跳过控件、坍陷 `contentView`（F5） |
| L3 | Auto Layout / frame / 行高 | 约束归零、frame 归零、列表行高归零（**旧版，仅兼容保留**） |

L1 规则需要填写类名、selector、是否类方法，以及返回值类型（BOOL / 整数 / 小数 / 字符串 / 对象 / nil）。带条件的规则在不满足条件时会走原实现，适合「只处理某一种数据」的去广告场景。

### F6 完善后：动作还留着哪些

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
| | `Skip`（跳过原实现） | 只用于确认无副作用的广告专用方法；跳过 SDK 生命周期/析构方法会让状态机错乱并引发卡顿 |
| **保留，核心路径** | `Hidden` | 隐藏视图 + 顺带压掉非列表的专用槽位；列表行高交 F6 |
| | `FilterAdItems` / `SkipAdInsertion` / `AutoCleanAdSubviews` / `HideWebAd` | 数据层 / 清扫 / 网页 DOM，F6 完全不覆盖 |
| | `FinishCountdown` / `ActivateControl` / `InvokeAdFinish` / `DisableInteraction` / `RemoveFromSuperview` | 启动广告跳过、禁误触、摘视图，职责不重叠 |
| | `ReturnValue` / `SetArgument` / `CallOrigThenOverride` | 方法层基础能力 |

**兼容第一**：插件不会自动停用、改写或删除任何旧规则；规则检查页给这些行标「⚠ 旧动作」，点开有取舍建议，识别诊断包的 `modules.ruleAudit.supersededActions` 会逐条列出。想清理就自己停用/删除。

> `FLEXingRuleActionBlockAdHosts`（域名拦截）与自定义域名名单入口已下线：installer 每次都传空名单 + NO，保留 API 只为兼容旧规则 / 旧配置。**不要再向用户承诺域名拦截可用。**

---

## 全局广告探索

入口固定为 FLEX 底部工具栏 `ads` → `FLEXingRuleBridge` → `FLEXingGlobalAdScoutController`。

- **三块分区**：视图控制点 / 全局方法·数据控制点 / 潜在广告类（静态类名候选，默认不勾选、不参与顶部「全选清单」）。滚动到「潜在广告类」分区时左下角出现「全选潜在广告类」按钮，只勾本区尚未添加规则的候选，已有规则的类跳过；再点一次可取消本区全选。
- **14 维组权重评分**（`Patches/FLEXingAdEvidenceModel.h/.m`）：类名与 SDK 指纹、祖先链、内部元素配方、标准广告位尺寸、窗口层级、子树形态、兄弟复现、页面切换 / 生命周期时序、跨页面复现、文本、交互反射、采纳率历史，加 D14 保护闸门。分档阈值统一为 `FLEXingAdScoreThresholdSuspect/KeyPoint/Recommend` = **30 / 60 / 80**；业务正向词钳制 ≤40、保护名单精确类钳制 ≤15。
- **深度扫描**：右上角手动开启 45 秒有界观察窗（0.5 秒采样），采集宿主 VC 切换、生灭重载、倒计时递减、自动消失；关闭页面 / 手势下滑 / 点「停止观察」立即掐断，不常驻、不 swizzle。未覆盖 ≥2 个宿主页面时整组记「未采集」，绝不反向扣分。
- **防误杀**：宽内容宿主 / 通用容器 / 混合容器不进清单、不生成类级规则，改为下钻到最浅的广告子视图锚点重新打分；Cell 内锚点强制走 F5 折叠 `contentView`。共用 Cell 类不生成类级规则。
- **清单准入**：只收 ≥80（Recommend）、非冲突、非 Temporary / DataLayerOnly 的高置信项，默认全勾选；观察 / 可疑 / 冲突项不进清单。点「清扫选中」即时处理并落盘为按 bundleID 隔离的持久规则，备注 `[全局广告探索]`、名称前缀 `全局广告清扫 ·`。**撤销能力已移除**，需要回退请到管理 App 删除对应规则。
- **三类候选分区**（最后一个分区，只读、不参与全选 / 清扫）：视图 / 数据 / 配置分别计算置信度，14 维评分只用于视图类。数据类来自数据出口事件与快照、列表运行时观察的疑似广告行、可见 Cell 绑定的「像广告」模型（`isAd` 等字段为真或类名带广告语义）；配置类逐路径列出广告配置改写的原始值 / 改写值 / 命中次数，点一下即可按路径停用或恢复，做 A/B 验证。视图分组新增「类别」行，列表 Cell 组会提示优先改用数据层。
- 清扫采纳与删除规则会写入独立的 `outcome-history.json`（注入侧只写本进程容器，管理 App 扫容器合并），同一指纹样本 ≥2 次才参与后续评分。

---

## 启动广告备用跳过与位置记忆

- 开关 `AdSkipFallbackEnabled` 只保留 `Applications[bundleID]` 级（不再有 root 总开关；未设置时按外部情报库的开屏条目决定默认值），且不改落盘规则动作（启动 / 插屏仍是 `PersistentHidden`）。入口：探索页右上角「备用跳过」、单 App 设置「Hook 与加载」。只开此开关而关掉 FLEX / 规则时，`%ctor` 也会单独调度 installer，不加载 FLEX UI、不装规则。
- 冷启动 10 秒内：UILabel / UIButton 文字 setter 与 UIView `didMoveToWindow` 事件钩子（`method_setImplementation`，延迟到下一 runloop 等视图入窗）即时触发，另有每 0.3 秒一次的有界扫描兜底；文本采集覆盖 UIKit 属性、自定义组件 KVC、`CATextLayer.string`、accessibility 文案四条通道。触发手段包括合成触摸、WKWebView JS、Vision OCR（dlopen）、IOKit HID，均带进程内次数上限。
- 命中后进入 pending 验证：下一轮复核锚点是否真的消失，确认成功才收尾并换族重试，打偏一次不会永久停掉后续识别。**WKWebView 启动 3 秒内绝不 `evaluateJavaScript:`**，这段窗口靠 OCR + HID 覆盖。
- **自动学习 + 自动纠错**：开关打开期间每次验证成功都把坐标追加进历史（`hist`，归一化坐标 + 屏幕尺寸 + 方向，最多 12 个点），打偏坐标永不固化。下次冷启动按历史决定怎么走：位置几乎不变 → 记忆与识别交替（`mf` 连续 3 次记忆后强制 1 次纯识别核对）；位置隔几次变一次 → 在历史里找 2~4 的周期并预测下一点；找不到规律 → 只用识别，不按记忆盲点。识别通道始终全程兜底，新坐标自动追加，位置变化可自愈。每次抢跑会依次校验主点位 + 最近 2 个不重复的历史点位（多点位记忆，换开屏模板时也能命中）。
- 关闭这个 App 的开关会自动清除它已学习的位置（`FLEXingClearAdSkipLearnedPoint` 逐个容器文件删除该 bundle 的键），不再需要手动「清除已学习的位置」入口。诊断页 `adskip.learned.*` trace 可核对 decide / probe / unstable / tap / save / miss。
- **自研广告 SDK 开屏的跳过入口（2.3.51）**：七猫（`com.yueyou.cyreader`）开屏走自研 `QMAd`（`QMAd.YYSplashWindow` / `QMAd.YYSplashRootVC` / `QMAd.YYSkipTimerView`），跳过入口是 `QMAd.YYSkipTimerView - tapSkip`（0 参 void），而旧关闭方法白名单只有 `closeAd/skipAd` 一套命名，`tapSkip` 与 `JADSplashView - removeSplashView` 都命中不了，导致关闭方法通道完全失效。现在白名单补齐 `tapSkip / tapToSkip / skipTap / removeSplashView / skipSplashView / dismissSplashView / closeAdView / removeAdView / closeIconTap`，并沿父类链最多 4 层查找继承来的关闭方法；候选表对广告类名里带 skip / close 的视图（`QMAd.YYSkipTimerView` / `QMAd.YYAdCloseView` / `QMAd.CloseIconView`）不设 30 个候选上限。S1 评分在拥有者类本身命中开屏命名时也认可 `close/dismiss/finish/skip/remove/hide/end` 结束词（不再要求 selector 里也带 splash/ad）；S2 定时器 target 白名单加入 `*skiptimer* / *skipbutton* / *adclose* / *closeicon* / *splashbutton*`，action 白名单加入 `skip / count`，可快进 `tapSkip` 类倒计时定时器；S0 增加 `QMAdSDK.QMSplashAd / QMAd.YYQMSplashAd / QXMAdSDK.QMSplashAd / QMAd.YYSplashAdLoader / QMAd.YYSplashVirtuallyAdLoader / QXMAdSDK.QXMAdLoader / QMAppAd.YYAdLaunchBridge` 的 `loadAd / loadAdData / loadSplashAd` 探测（类或方法不存在自动跳过）。
- **OCR 像素兜底真正生效（2.3.52）**：七猫冷启动固定有两个 `UITextEffectsWindow`（层级高于 Normal），旧扫描把系统浮层窗口当提升层级广告窗口跑完三阶段，OCR 的 5 次进程内预算每轮被空烧 2 次，开屏出来时已经没 OCR 了；现在 `TrySkipVisibleLaunchAd` 跳过 `FLEXingScoutIsSystemOverlayWindow`（TextEffects / Keyboard / StatusBar / Shim / FLEX）。OCR 命中后的坐标此前被丢弃（把 `hitTest` 视图交给统一触发链，合成触摸与 HID 都落在 hitView 中心，自绘开屏的 hitView 是整屏画布，等于点在广告画面中央）；现在新增按坐标触发链 `FLEXingScoutRunSkipTriggerChainAtPoint`：命中点下可交互控件 target → 按 OCR 坐标合成触摸 → 关闭方法 → 按 OCR 坐标投 HID，学习点位也改记 OCR 文字坐标而不是 hitView 中心。阶段 3 门禁补上 `hasFullScreenAdOverlay`（主窗口铺满整屏的开屏容器没有可读文案时此前进不了 OCR），截图改 `afterScreenUpdates:YES`，OCR 上限 8 次并新增 `adskip.ocr.run` 诊断 trace。
- **消除备用跳过的时快时慢 / 偶发失效（2.3.53）**：`HasLaunchAdContext` 与位置记忆抢跑此前都没有跳过系统浮层窗口，`UITextEffectsWindow` 层级高于 Normal 且常驻全屏，导致「有开屏广告上下文」整个进程恒为 YES；一旦学习过坐标，0.12 秒抢跑会拿学习点打到系统浮层或首页右上角控件（`corner` 几何判定会把首页搜索 / 会员图标也当成跳过小按钮），抢跑失败/误点会占用 pending 轮次甚至把 watcher 提前确认收尾。现在两处都跳过 `FLEXingScoutIsSystemOverlayWindow`，且抢跑除跳过文案外还要求所在窗口是提升层级/广告类窗口，或命中视图（含 4 层父链）是广告/开屏类；`ValidatePendingSkip` 的 S3 判据补「铺满窗口 ≥70% 的广告/开屏类容器仍可见 → 开屏仍在」，避免锚点恰好是倒计时会重建的临时标签时被误判广告已消失而提前 disarm（下一次启动又正常的间歇性）。OCR 改为 0.5 秒间隔 + 窗口内 12 次上限，不再在开屏空白帧阶段把次数烧光导致稍后出现跳过文案时无 OCR 可用。
- **按识别结果排优先级 + 多点位/策略记忆 + 扩大 OCR 配额（2.3.54）**：触发顺序改为由识别结果决定——① 位置记忆（多点位校验后抢跑）；② 找到明确跳过 / 关闭组件 → 直接点（手势 target / 合成触摸 / 白名单关闭方法 / HID），不再让结束信号层在前 4 轮无条件抢先空转；③ 没点到组件时按「是否识别到倒计时 + 上次成功通道记忆」排结束信号层与 OCR 的先后；④ 跳过计时（S2）只统计真正让倒计时递减的 fire，打空不再虚报成功拖慢后续轮次。位置记忆除最新 / 周期预测点外，额外校验最近 2 个不重复历史点位，抢跑上限 2→3 次；成功通道写入 `ch` 作为下次的策略提示。OCR 配额从 12 次/0.5 秒间隔提升到 30 次/0.12 秒间隔（≈每个 0.3 秒轮次都允许 OCR）。
- **修复备用跳过的「频闪」与「5 秒倒计时后自动进入」（2.3.55）**：七猫每次冷启动竞价到的开屏模板不同（自研 QMSplashView / 第三方聚合 / 倒计时圆环），旧实现有三处会把成功拖成失败或把跳过打成闪烁：① `FLEXingScoutTriggerSkipTarget` 对 `UIControl` 同时 `sendActions` 又直接投 `touchesEnded`，手势分支也补投合成触摸——跳过被触发两次，第一次已开始退场、第二次落在退场动画/底层页面上，就是「广告频闪后进入」；② 触发后下一轮（0.3s 后）不等动画落定就立刻换下一族（target→touch→close→HID）或再调 S1/S2，退场动画被反复打断；现在加 0.45 秒效果等待期（扫描、事件钩子、S3 结束层统一遵守），退场期间不再叠加触发；③ 右上角跳过按钮只显示秒数（「5」/「5s」）没有「跳过/关闭」字样时，文本路径与 OCR 都不认；像素 OCR、候选排序与 `TryCloseAdObject` 都补上「广告上下文 + 右上角倒计时」判定。另外候选改为按「显式跳过文案 > 关闭文案 > 可交互角落按钮（含倒计时角标）> 广告类名关闭方法」排序，同分取面积更小者；整轮 6 次通道全失败过的锚点记入弱引用失败表，后续扫描换下一个候选（不再死磕排在前面的误判容器），全失败后再清空重来；阶段 2b 只在「本次看到可读倒计时且上次不是靠 OCR 成功」时让结束层优先，其余情况先 OCR；事件钩子增加开屏上下文校验（非提升层级/广告/开屏窗口、无广告祖先链且无广告上下文的「跳过」不触发）。诊断 trace 新增 `adskip.ocr.text ... cornerCountdown=`、`adskip.skiptext score=`、`adskip.failed.reset`。
- **兜底链路重构：让 OCR 与坐标记忆抢跑真正跑得起来（2.3.80）**：用户反馈 2.3.79 实测仍无效、且原本能跳的 UBiX 开屏也没用了，并质疑「不是有 OCR + 坐标记忆抢跑兜底吗」。新分析包 `FLEXingAIAnalysis-com.yueyou.cyreader-20261219-2127.json` 抓到的是 **UBiX 广告显示时**（928 节点 / 2 窗口 / 968 详细类）：`UBiXSplashAdView → UBiXSkipTextView (313,56,63,28) → UILabel("跳过 2")`，底部 `UILabel("UBIX广告")`；`UBiXSkipView` 实现 `touchesEnded:withEvent:`，`UBiXSplashAdView` 有 `callback_didSkip:`、`_createSkipViewWithStyle:duration:`，`QMAd.YYSplashWindow` 还 swizzle 了 `hitTest:withEvent:`。复核代码后确认**兜底是被系统性饿死，不是能力缺失**：① 直达通道在窗口循环最前，一登记 pending 就 `triggered=YES; break`，当轮 OCR / 组件 / HID 全不执行；效果等待期 0.32s 又大于 watcher 的 0.3s 轮间隔，下一轮开头直接 return，形成「每两轮才有一轮扫描」；② OCR 触发链与组件触发链**共用同一套通道族冷却与游标**，组件在广告正中打空一次后 OCR 拿到精确像素坐标也被判「本轮已试过」；③ `mayInject` 只认 `elevatedWindow || adClassWindow`，与总闸 / 直达通道的 `FLEXingScoutIsLaunchAdWindow` （含 splash 窗口类名与顶层开屏 VC）口径不一致，OCR / 组件 / HID / 结束信号层可能整窗被拒；④ 记忆抢跑返回 YES 时 watcher 整轮跳过 `FLEXingScoutTrySkipVisibleLaunchAd`，连开头的 pending 复核一起跳过，而确认又被 `FLEXingScoutSplashStillActive`（开屏窗口 / VC 常驻）拖住，`adskip.confirmed` 与 `FLEXingScoutPersistLearnedPoint` 迟迟不发生 → **学习坐标永不落盘**，下次冷启动 `FLEXingAdSkipLearnedPoint` 读不到记录，抢跑直接返回 NO；⑤ 两类模板共同的响应者错配：合成触摸把 `UITouch.view` 设成不可交互的文字标签（UILabel / GDTDLLabel），从它开始沿父链投递且 `withEvent:nil`，而真正实现 `touchesEnded:withEvent:` 的是 `UBiXSkipView` / `GDTDLRootView`，SDK 在回调里比对 touch.view / event 时不认这个外来 touch。修复：① `kFLEXingPendingGraceSeconds` 0.32→0.28（小于 0.3s 轮间隔），新增 `FLEXingScoutRunOCRFallbackPass` 放在窗口循环**之外**作为每轮独立兜底，不受直达通道 break / triggered 影响，自带独立节奏与仅 0.10s 同帧保护，OCR 进程内预算 30→60；② 通道族扩为 8 槽，组件族（0~3）与 OCR 坐标族（`ocr.*`，4~7）独立冷却、OCR 链固定顺序不再读写组件游标；③ `mayInject` 统一到 `FLEXingScoutIsLaunchAdWindow`，所有底层点击仍逐个过注入总闸；④ 新增 `FLEXingScoutValidateLaunchSkipPendingOnly`，记忆抢跑命中那一轮仍单独复核 pending，`validate` 增加 `contextConfirmedGone`（触发前见过广告文案、现在文案信号消失）跳过 S3 反复补信号，让确认与坐标落盘不再被常驻开屏窗口拖死；⑤ 新增 `FLEXingScoutTouchResponderAtPoint`，用 `class_copyMethodList` 从 hitTest 落点沿父链找第一个本类直接实现触摸回调的第三方视图，以它作为 `UITouch.view` 与投递起点，并给 UIView 父链传构造好的 `UIEvent`（此前恒 nil）；⑥ 诊断补 `adskip.touch.responder`、`adskip.fallback.*`、`adskip.validate.contextGone`，`adskip.scan.done` 增加 `inject=` / `ocrReady=`。全部改动不回退 2.3.74~2.3.79 的任何保护，不改写 / 不停用旧规则。
- **证据驱动修复优量汇 DL 模板开屏漏跳：自定义手势路径 + HID 成对点击（2.3.79）**：用户抓到广告**正在显示**时的分析包 `FLEXingAIAnalysis-com.yueyou.cyreader-20261219-2108.json`（927 视图节点 / 968 详细类 / 140 候选 selector），根因既不是「图层太高」也不是「窗口口径」，而是**所有点击通道都打不中 GDT DL 动态布局模板**。证据：广告在独立窗口 `QMAppAd.QMSplashWindow`（`accessibilityIdentifier=splash_ad`，继承 `QMAd.YYSplashWindow → UIWindow`）里，`GDTSplashDLView → GDTDLRootView → UIView → GDTDLLabel("跳过") / GDTDLLabel("2")` 全是自绘类；跳过区在右上角（绝对约 (330,88,30,27) 与 (368,88,10,27)），底部 `QMAd.YYAdLogoView` 的 `UILabel("优量汇广告")`；三条已有规则均 `enabled=false`、`hitsThisRun=0`，备用跳过是唯一手段。整棵树**没有 UIControl、没有 `GDTSplashSkipView`、没有 `UITapGestureRecognizer`、没有 tapSkip/skip/close 白名单方法**；唯一触摸入口是 `GDTDLRootView` 上的 `GDTSystemGestureRecognizer : UIGestureRecognizer`（只实现 touchesBegan/Moved/Ended/Cancelled），配合 `GDTCustomGestureRecognizerDelegate` 回调 `customGestureRecognizer:endedWithTouches:andEvent:` 分发 `GDTDLRootView -doAction:` 模板动作；`GDTSplashViewController` 的方法全是 `GDTfunction*` 混淆名，2.3.78 的 skip/close 词表、带 sender 入口与 S0 运行时发现（load/show/display/present/request/start）一个都命中不了。四道点击通道逐一对不上：① `FLEXingScoutSkipTarget` 沿父链拿到的是整屏 `GDTDLRootView`，`FLEXingScoutTriggerSkipTarget` 降级按 **target 中心**投合成触摸，一击落在广告画面正中而非右上角；② 合成触摸只沿 UIView 父链投 `touchesBegan:/touchesEnded:` 且 event=nil，**UIGestureRecognizer 根本收不到**，DL 手势的 delegate 回调永不发生；③ `_targets/_action` 手势通道只认 `UITapGestureRecognizer`，白名单关闭方法通道无匹配；④ HID 兜底只投一个 `touch=1` 的 digitizer 事件，只有「按下」没有「抬起」，`TouchUpInside`、手势结束回调、模板结束动作全不发生。修复：① 新增 `FLEXingScoutTriggerSkipTargetAtPoint`，触发链 target 族、OCR 坐标链与记忆抢跑统一使用**跳过文字的真实坐标**，不再用整屏画布中心；② 新增 `FLEXingScoutDeliverTouchesToCustomGestures` 与 `FLEXingScoutSyntheticEventForTouches`，合成触摸在 Began/Ended 两个相位把同一组 touches（含构造的 `UIEvent`）按真实顺序投给祖先链上的**第三方自定义 UIGestureRecognizer 子类**（排除系统手势与 `UITapGestureRecognizer`）；③ HID 补 `touch=0` 的抬手事件形成完整按下—抬起序列，trace 增加 `ended=`；④ `adskip.skiptext` 增加 `gest=`（父链自定义手势类名），新增 `adskip.dl.gesture` trace。所有新增投递仍受统一注入总闸、备用跳过武装窗口、通道族冷却与 `@try` 保护，**不回退** 2.3.74~2.3.78 的任何保护，不改写、不停用旧规则。
- **继续修复七猫优量汇开屏漏跳：统一口径 + 带参入口 + 运行时入口发现（2.3.78）**：2.3.77 实测依旧无效，复核后找到三处确定性的代码层缺口。① **口径不一致**：直达通道 `splashWindow` 认顶层开屏 VC（`launchVC`），而统一注入总闸 `FLEXingScoutIsLaunchAdWindow` 只认 `windowLevel` 与窗口类名；优量汇用「普通 `UIWindow` 类名 + Normal 层级 + `GDTSplashViewController` 等开屏 VC + 深视图树」的窗口，直达通道进得来，但其中每次方法调用、以及所有 target/touch/close/HID 通道都在最后一道总闸被 `adskip.guard.noSplash` 拒掉 —— 这正是「通道跑了却跳不过去」的直接原因。现在 `FLEXingScoutIsLaunchAdWindow` 补顶层 VC 开屏语义，与直达通道完全同口径；同时抽出 `FLEXingScoutIsDedicatedLaunchAdWindow`（只看 level / 窗口类名）专门决定是否放宽跳过词表，主窗口里 present 的开屏 VC 不因此重新允许 `>>` 弱符号，虎扑误点保护不回退；总闸的全放行分支也补上业务动作控件负面证据。② **只认零参**：`FLEXingScoutFindSdkSkipEntryMethod` / `FindZeroArgMethod` / `TryCloseAdObject` 一律要求零参，而第三方 SDK 的跳过 handler 普遍是 `-onSkipTapped:(id)sender` 这类带 1 个对象参数的方法，或挂在 `UITapGestureRecognizer` 的 target/action 上；新增 `FLEXingScoutFindSdkSenderEntryMethod`（mode 1，仅 1 个对象参数，启发式含 tap/click）、`FLEXingScoutInvokeSdkSkipEntry`（按真实签名调用，sender 传视图自身）与 `FLEXingScoutFireSkipGestureActions`（直接调 SDK 自己注册的手势 handler，绕开 `GDTAdViewClickWithAntiSpamChecker` 对合成 `UITouch` / `sendActions` 的校验，且不补投触摸避免频闪），接在跳过视图、包装对象 `InvokeWrapperEnd` 与角色视图识别上。③ **S0 固定方法名表全落空**：新增 `FLEXingLATInstallDiscoveredEntries`，用 `objc_getClassList` + `class_copyMethodList`（不碰 `class_getInstanceMethod`）在 `GDT*Splash*` / `*Preload*` 类上自动发现 load/show/display/present/request/start 语义的入口并装 kind=3，规模硬上限 40 类 / 每类 3 方法 / 共 24 hook，且在 0.4/1.2/2.5/4s 四个时点重新枚举以覆盖按需加载的动态 framework。④ 新增诊断 trace `adskip.direct.window`（窗口类名/level/splash/launchVC/adWindow/root/skipViews）与 `adskip.direct.methods`（每类跳过视图的真实方法清单含参数个数）、`launchterm.discover*` —— 后续漏跳可直接据 trace 定位，不再靠猜 selector。**不回退** 2.3.74 / 2.3.75 / 2.3.76 / 2.3.77，不改写、不停用任何旧规则。
- **修复七猫竞价到优量汇开屏时备用跳过失效（2.3.77）**：用户观察到「只要是优量汇（GDT）的广告就跳不过去」，怀疑图层太高无法触击。核对后**不是层级太高够不到**：窗口按 `windowLevel` 降序扫描，高层级窗口在注入总闸里本来就是全放行的独立开屏窗口。真正的缺口是开屏直达通道 `FLEXingScoutRunDirectSplashFunnel` 的 `splashWindow` 判据只看「窗口类名带广告/开屏语义 || 顶层 VC 类名带开屏语义 || 主窗口 ≤3 层浅探测」，**不看 windowLevel**；优量汇用普通 `UIWindow` 类名 + 很高的 `windowLevel` 承载开屏（GDT 侧有 `GDTSmartSplashWindowUtils` / `GDTSplashSkipView` / `GDTSplashViewController` / `GDTSplashAdPreloadManager`），窗口类名与 rootVC 都没有广告语义 → 直达通道直接 `return NO`，最可靠的「直接调 SDK 跳过/结束方法」路径完全不跑，只剩逻辑点击；而优量汇跳过视图是自绘 + 点击反作弊（`GDTAdViewClickWithAntiSpamChecker` / `GDTAdClickStateTracker`），`sendActions` / 合成 `UITouch` 常被判无效，HID 又只有 3 次进程内预算。另：S0 结束信号层此前只拦 `GDTSplashAd` 的 `loadAd*` 加载入口，聚合 App 预加载开屏（`GDTSplashAdPreloadManager`）后冷启动只调展示入口，广告照常出现。修复：① 直达通道与总闸 `FLEXingScoutIsLaunchAdWindow` 同口径，提升层级的独立窗口一律认作开屏窗口完整遍历；② 新增 `FLEXingScoutFindSdkSkipEntryMethod`，在已确认的开屏作用域内按方法名启发式补找第三方 SDK 的零参 skip / close / dismiss / end 入口（只走 `class_copyMethodList`，排除 setter / 生命周期 / 结构体返回），跳过角色视图、包装对象识别与 `InvokeWrapperEnd` 白名单同步泛化；③ S0 补 `GDTSplashAd / Imp / Mediator / PreloadManager / ViewController` 的 `showAd` / `showView` / `showSplashAd` / `loadSplash` 等展示与预加载入口，并支持 SDK 动态加载下的 4 次延迟重试安装（teardown 后不再装钩）；④ 已确认的开屏作用域内 HID 上限 3→6，主窗口整屏开屏容器子树内的 hitTest 落点不再额外要求自身跳过语义（虎扑主窗口无 overlay 仍被 `adskip.guard.noSplash` 拦死）。**不回退** 2.3.74 / 2.3.75 / 2.3.76 的任何保护，不改写、不停用旧规则。
- **举一反三：备用跳过不再「触击首页」误点业务按钮（2.3.76）**：虎扑 8.2.70 在 2.3.74/2.3.75 之后仍有一类残留 —— 开启备用跳过进入首页时会被合成触摸 / HID「触击首页」，并刚好点中「内容反馈」按钮弹出业务弹窗。根因是各注入通道（扫描组件、事件钩子、记忆抢跑、OCR 坐标、系统级 HID、WebView JS、直达通道、清扫即时动作）各自维护一套上下文启发式，只要有一条在主窗口漏过就会替用户点业务 UI；其中 `runComponents` 的 `score>=80` 分支不看 `mayInject`，主窗口没有整屏开屏容器时也会发起 target/touch/close/hid 触发链；`FLEXingScoutTextContainsAdSkipWord` 把 `>>` 当跳过词，首页信息流卡片右上的箭头 / 更多符号足以入选；HID / 合成触摸按坐标投递时命中测试还会把这一击交给坐标下的另一个业务控件。修复不再逐个通道打补丁，而是抽出**统一注入总闸** `FLEXingScoutInjectionScopeAllows`：① 独立开屏广告窗口（提升层级 / 广告类名窗口）按原有启发式全放开，七猫 `QMAppAd.QMSplashWindow` 不受影响；② 主窗口与首页共存时，必须存在「当前可见 + 位于最上层 + 铺满 ≥85% 整屏 + 带广告/开屏语义」的容器（≤3 层浅探测 + hitTest 落点校验），被点视图必须在该容器子树内，且不能是业务动作控件（反馈 / 举报 / 频道 / 分享 / 收藏 / 设置 / more… 文案与无障碍标签负面证据）；③ 点击类通道额外要求目标具备跳过语义（显式跳过词、广告类名带 skip/close、广告上下文中的关闭词 / × / 右上角可交互控件）。总闸接在**所有真正代点的底层函数**上：合成触摸、系统级 HID（按屏幕坐标 hitTest 复核实际落点）、统一触发链（scan./hook.）、OCR 坐标链、记忆抢跑、WebView JS（主窗口只注入开屏容器子树内的 WKWebView）、直达通道与清扫即时动作；拒绝记 `adskip.guard.noSplash / outside / business / semantics` 与 `adskip.learned.guard` trace。同时补齐两处判据：`runComponents` 组件通道要求 `mayInject`，主窗口候选与事件钩子 / 记忆抢跑不再认 `>>` 弱符号（独立广告窗口仍认），直达通道主窗口分支的 seeds 不再包含 window / rootVC / top 首页对象。**不改写、不停用任何旧规则**，2.3.74 的结构容器保护与 2.3.75 的开屏窗口放行均保留。
- **修复 2.3.74 误伤七猫开屏窗口隐藏规则（2.3.75）**：2.3.74 的结构容器保护把 `UIWindow` 也列进禁区，而七猫（`com.yueyou.cyreader` 8.11.20）开屏屏蔽靠的正是「隐藏 `QMAppAd.QMSplashWindow`」(action=4) 与「持久隐藏 `QMAppAd.QMSplashWindow`（仅此处）」(action=15) 两条规则 —— 该类继承 `QMAd.YYSplashWindow → UIWindow`，两条都被 `rule.guard.structural` 拒绝（分析包三条规则 `hitsThisRun=0`），开屏广告重新出现。现在把保护范围收窄到真正的病根「**主界面窗口里**的 VC 根视图 / UIKit 转场容器」：① `UIWindow` 自身一律放行（`window.hidden=YES` 让整窗退出 hitTest 链，不会留下吞触摸的隐形遮罩，是独立开屏窗口最干净的关闭手段）；② 视图所在窗口类名命中统一开屏判据 `FLEXingLaunchAdTerminatorClassLooksLaunch`（`QMAd.YYSplashWindow` / `QMAppAd.QMSplashWindow` 命中，`YYReader.YYAppWindow` / `HPNativeWebWindow` 不命中）时，窗口内部视图也不做结构保护 —— 主界面在另一个窗口，隐藏广告窗口里的任何一层都不会让主界面失去触摸。虎扑那条泛化 UIView 规则命中 `HPNativeWebWindow` 内 `HCClassicNavigationSortViewController` 根视图仍被拦，2.3.74 的修复不回退；规则生成端（RuleBridge / 全局清扫）共用 `+isProtectedInteractionContainer:` 同口径放行，用户可再次选中开屏窗口建规则。
- **修复开启「启动广告备用跳过」后个别 App 触控全部失效（2.3.74）**：根因是「备用跳过注入误触发 + 泛化 UIView 精准规则命中页面根视图」的连锁反应（虎扑 8.2.70 实测）。① 主窗口的「整屏开屏容器」判据原先只看尺寸与类名/文案，不看可见性与层级：首页里被规则藏掉的下拉海报 `HCADManager.HCPullPosterADView`（390×844、hidden=YES、y=-845）也能把主窗口判成「可注入」，于是首页右上角带 `UITapGestureRecognizer` 的频道按钮落在「跳过角落」几何里被当成跳过按钮点开，弹出「全部频道」面板；② 用户此前选中开屏容器存下的 L2 规则「隐藏 UIView（仅此处）」（`ancestorSignature=UITransitionView>HPNativeWebWindow`、`sameClassIndex=0`、`windowClass=HPNativeWebWindow`）的结构签名被之后弹出的 `HCClassicNavigationSortViewController` 根视图（同样是 `UITransitionView` 的第 0 个 `UIView` 子视图）复用，根视图被 `hidden=YES`，承载它的 `UITransitionView` 仍在窗口最上层参与 hitTest 并吞掉全部触摸 —— 画面停在首页但整页点不动，只有独立窗口的 FLEX 面板还能三指唤出。修复分两条防线（**不改写、不停用任何旧规则**）：① 规则运行时 `FLEXingViewEngine` 新增 `+isProtectedInteractionContainer:`，把 `UIViewController` 根视图与 UIKit 转场/容器（`UITransitionView` / `UIDropShadowView` / `UILayoutContainerView` / `UINavigationTransitionView` / `UIViewControllerWrapperView` / `UIWindow`）列为隐藏/透明/禁用交互/移除/持久隐藏的禁区，`_applyRuleCore` 拒绝并记 `rule.guard.structural` trace（异步动作入队后再核一次），类级 `layoutSubviews` 持久隐藏钩子同样拒绝；仅放行 `preciseTargeting=NO` 的类级持久隐藏（开屏宿主整页隐藏）。`FLEXingRuleBridge` 在快捷建规则 / 组合规则 / 批量建规则三个入口用同口径拦住并提示改选广告元素本身，`FLEXingGlobalAdScoutController` 的全局清扫不再为通用结构类生成泛化规则、锚点是结构容器时直接不落盘。② 备用跳过收紧注入范围：主窗口的开屏容器必须「可见 + hitTest 命中点在它子树内」，注入候选限定在该容器子树内（OCR 坐标同理，越界记 `adskip.ocr.outside`），直达通道的遍历根也从整窗改为容器本身；隐藏/透明子树不再贡献广告文本信号（首页被藏掉的「广告」角标此前让主窗口恒有 `windowAdSignal`），`HasLaunchAdContext` 同步跳过隐藏视图。
- **三点菜单恢复系统原生列表（2.3.73）**：2.3.71 起的自定义卡片菜单像弹窗、反而不如原来的系统菜单，现移除 `FLEXingActionMenu`，三点「…」恢复系统原生 `UIMenu`：字体 / 行高 / 图标由系统统一渲染，与系统菜单观感一致。仅做轻度优化：`…` 图标 18pt 半粗、各操作均为单行短标题避免截断、使用与功能匹配的 SF Symbol，操作项顺序不变；「停用无效规则（N）」仍仅在检测到重复规则或装不上（Hook 失败 / 方法不存在 / 签名不符等）时出现。2.3.72 的管理端设计 Token 与各页面风格统一保留。
- **管理端 UI 一致化：设计 Token + 三点菜单风格回正（2.3.72）**：新增 `FLEXingManager/FLEXingDesignSystem.h` 统一管理端色板 / 字体层级 / 圆角 / 遮罩 / 动效 Token（底色 systemGroupedBackground、卡片 secondarySystemGroupedBackground、弹窗 systemBackground；圆角 16 连续曲率；遮罩 0.45；面板 0.18s 淡入 + 1.03→1 缩放）；三点「…」菜单按提示面板 / 分享面板同一套语言重做：去掉彩色图标底座与大阴影弹跳，改为单色 SF Symbol（普通次要色 / 删除红 / 勾选蓝）+ 16pt 行标题 + 12pt 副标题 + 12pt 等宽数字角标（橙色 12% 底）+ 0.5pt 描边 + 轻微阴影（阴影 0.12），行高 44 / 54pt、圆角 16、遮罩 0.45、0.18s/0.16s 与其它面板一致；首页状态卡圆角 14→16 并统一指标字体；首页 / 测试台 / 单 App 设置 / 应用加载 / 数据 / 导入预览 / 导出 / 设置 / 使用说明 / 注入诊断 / AppDelegate 全部改用 Token（切换浅绿 0.15、浅红 0.12、浅橙 0.12 底色与分组头 13/12 字号统一）。
- **测试台「…」菜单改为精致卡片菜单（2.3.71）**：系统 UIMenu 的字体 / 行高 / 图标大小不可调，换成自定义卡片浮层（`FLEXingActionMenu`）：圆角 18 卡片 + 阴影、遮罩淡入与弹性缩放；标题区显示 App 图标 + 名称 + 「N 条规则 · 生效 M 条」；操作行统一 16pt 标题 + 12pt 副标题说明 + 30pt 着色圆角图标底座（15.5pt 符号，按操作着色：启用绿 / 关闭橙 / 定位紫 / 导出蓝 / 删除红）；「倒序」带勾选态、「停用无效规则」带右侧数字角标与动态明细副标题、分组间细分隔线；行高 46/56pt 自适应，内容超过屏幕高度时卡片内可滚动，点外部收起。菜单项顺序与功能不变，仍只在检测到重复 / 装不上时显示「停用无效规则」。
- **测试台「…」菜单直接停用无效规则（2.3.70）**：2.3.69 新增的「清理未成功规则」子页面取消，改为菜单项 **「停用无效规则（N）」**——不再是入口，而是直接生效的停用操作：仅在后端检测到重复规则或装不上（Hook 失败 / 方法不存在 / 签名不符等明确失败上报）时出现，点击后二次确认（显示「重复 X 条 · 装不上 Y 条」），确认即批量停用这两类规则；停用的规则保留在列表里可随时再启用，重启目标 App 后不再注入，界面按批量停用高亮与合并落盘刷新。`FLEXingRuleCleanupViewController` 与设置页残留的清理入口已删除。
- **清理入口移入测试台「…」菜单 + 清理页排版重做（2.3.69）**：① 移除 App 设置页里的「规则清理」分区行，入口改到**测试台**应用分组头右侧「…」菜单里的 **「清理未成功规则（N）」**；仅在后端检测到**重复规则**或**装不上**（Hook 失败 / 方法不存在 / 签名不符等明确失败上报）时才出现，N 为可清理条数；命中统计在后台加载完成后自动刷新各组菜单。② 清理页行样式统一为「圆角图标 + 15pt 标题 + 12pt 说明 + 右侧勾选圈」：图标 16pt 符号 / 28pt 底框按类别着色（重复橙、装不上红、等待中靛、无状态灰、待触发绿），标题单行优先、说明可换行，勾选圈 21pt，行高约 56pt 自适应；操作行带图标与副说明（停用蓝 / 删除红）。
- **清理默认勾选再收紧：只选重复 / 装不上（2.3.68）**：2.3.67 把「未装载」纳入默认勾选有问题——「未装载」实际是“没有任何安装状态”，目标 App 未启动过、或规则是上次启动后新增的，全部规则都会落到这一类，一进页面就默认全选。现在默认只勾选确定没有生效可能的两类：**重复规则**（同方法多条，多余副本永不生效）与**装不上**（有明确失败上报：方法不存在 / Hook 失败 / 签名不符等）。原「未装载」改名 **「无状态 / 未检测」** 且永不默认勾选（可能大量是有效规则）；「等待中」「已装载 · 待触发」同样默认不勾，需要时手动点选。设置页「可清理 N 条」同步只统计重复 + 装不上；概览摘要改为「默认勾选 N 条（重复 · 装不上）/ 默认不勾：无状态 · 等待中 · 已装载待触发」。
- **清理默认勾选收紧：只选没有生效可能的规则（2.3.67）**：清理页默认勾选改为只勾「重复规则」「装不上」「未装载」三类——这三类没有生效可能；「等待中」（类未加载 / 等页面出现 / 需重启 / 未校验）可能之后生效，「已装载 · 待触发」已装载成功，这两类**默认不勾选**（需要时可手动点选），避免把有效但暂未触发/尚未检测到的规则一并清掉。设置页「规则清理」行的「可清理 N 条」同步只统计这三类；概览摘要改为「默认勾选 N 条（重复 · 装不上 · 未装载）/ 默认不勾：等待中 · 已装载待触发」；分类名「未上报 / 待安装」改为「未装载」。
- **规则清理入口 + 重复规则识别（2.3.66）**：管理 App → 应用 → 选择 App → 「规则清理」新增「清理未成功规则」页（本地规则区上方）。① 按安装结果分类计数：**重复规则**（同一 L1 类 + selector + 是否类方法的多条记录引擎只装第一条，多出的副本永不生效；每组保留已安装的那条，没有则保留第一条）、**装不上**（方法不存在 / Hook 失败 / 签名不一致 / 签名不支持 等明确失败）、**等待中**（类未加载 / 等页面出现 / 需重启 / 未校验）、**未上报 / 待安装**（App 未运行过或未被当前 Hook 引擎装载）、**已装载 · 待触发**（不算失败）；点击分类行勾选，默认勾选前四类、已装载待触发默认不勾。② 底部「停用所选规则 / 删除所选规则」带数量与分类明细二次确认：停用只改 enabled 可随时恢复，删除为不可撤销（一次整表重写）；完成后回设置页自动刷新。③ 设置页「规则清理」行实时显示「可清理 N 条」，安装状态读取中不可点。
- **注入诊断列表排版优化：紧凑状态 + 成功数/总数（2.3.65）**：① 列表不再显示长文案「注入成功 · 规则 3 条」——规则进度改为「成功数/总数」（`rules - l1Fail` / `rules`），成功数 14pt semibold 着色（全部装上绿、有未装上橙），`/总数` 次要灰弱化；0 规则显示 `注入成功 暂无规则`，备用跳过显示 `备用跳过 未加载规则`，跳过类精简为 `已跳过 未授权 / 未启用 / 非 UI 进程 / 管理 App 自身`、`已暂停 安全模式`，长状态不再挤掉 App 名。② 行内布局从 UIStackView 改为 leading 链固定 8pt 间距（时间 → App → 状态）紧挨排布、行尾留弹性空白，修掉 App 名与状态被拉开、状态自动右移缩进不一致的问题；App 名压缩阻力（751）高于状态（750），空间不够时先截断状态尾部；三列基线对齐，行高约 45pt 自适应 Dynamic Type。
- **注入诊断列表单行排版 + 时间精确到秒（2.3.64）**：列表行由系统 subtitle 两行（`HH:mm App` / 结论）改为自定义单行 `FLEXingDiagSessionCell`——`14:05:32  高德地图  注入成功 · 规则 3 条` 同排展示；时间用等宽数字（13pt，次要色，固定不压缩），App 名半粗体（16pt semibold），结论 14pt medium 按状态着色（成功绿 / 中断橙 / 跳过灰），宽度不足时先截断 App 名以优先完整显示结论；行高 48pt 起自适应 Dynamic Type；复制列表与点开后的启动步骤同步显示到秒。
- **trace 按条数封顶 + 排查页精简（2.3.63）**：① trace 裁剪从「仅 >512KB 时按字节裁到 200KB」改为按记录条数封顶：每次追加前检查尾部窗口，超过 **400 行**或 **256KB** 即保留最后 400 行（整行边界）并在开头写 `trace.trimmed droppedLines= keptLines= droppedBytes= keptBytes=` 标记行，文件大小不再随启动次数持续增长；读侧解析跳过 `trace.trimmed` 行，裁剪标记不会再被当成某次启动的步骤。② 「排查」页重做：顶部刷新时间 + 概览（识别出的启动会话数、trace 文件数与合计大小）；路径自检改为每路径一行状态（存在·可写 / 不存在·可新建 / errno），不再对不存在的文件打印「读错误」，字节数改用 stat；容器发现合并为一行；新增按修改时间倒序的 trace 文件清单；原始日志从「每个文件整段 64KB 全贴」改为最近 3 个文件各末尾 30 行，其余省略并提示完整日志路径。
- **注入诊断 trace 改为恒开（2.3.62）**：真机实测「暂无启动记录」的根因是共享偏好 `FLEXingDiagnosticsEnabled=OFF`——1.7.32 的「注入诊断 trace」总开关在 2.3.0 重构设置页时连 UI 一起删除，但注入侧仍读该键，曾被关过的设备从此所有 App 一条 trace 都不写（诊断页底部「排查」显示 `诊断开关=OFF`、721 个候选容器 0 个 trace 文件，而页面没有入口再打开）。现在 `FLEXingTraceLaunch` 不再检查历史开关、`FLEXingDiagnosticsEnabled()` 恒返回 YES，删除 `FLEXingSetDiagnosticsEnabled`；旧的 `FLEXingDiagnosticsEnabled=OFF` 残留直接忽略，升级后冷启动目标 App 即有记录，无需任何手动操作；「排查」页自检文案改为 `诊断 trace=恒开（2.3.62 起忽略历史开关）`，占位说明同步修正。
- **注入诊断改造：启动结果页 + 结构化 `launch.result`（2.3.61）**：把注入诊断做成每次冷启动自动产出的启动结果页（不做独立观察项）——行样式 `14:05 高德地图 ✅ 注入成功 · 规则 3 条`，按打开后才看 L1 成功 / 未装上、L2-L3 注册与本次启动步骤。Phase 1（只改读侧，旧日志立即生效）：诊断页拆为独立 `FLEXingInjectionDiagnosticsViewController`，重新接回「设置 → 数据与诊断」；跨 App 全局按时间倒序、按天分组（今天 / 昨天 / MM-dd），默认折叠已跳过（顶部可展开并显示计数），顶部今日概览，原始日志与写入路径自检收进页尾「排查」；每容器只读尾部 64KB 按行对齐，不再把所有容器拼成一份再整体截断；多路径重复文件/重复行去重，旧 `launch.summary` 7 种文案全部兼容并可反解规则条数。Phase 2（写入侧，向后兼容）：`ctor.reached` 详情追加 `launch=<id>`；新增 `launch.result` 行（`status=ok/adskip/unauthorized/safemode/not_enabled/non_ui/manager` 与 `rules/l1_ok/l1_fail/l2l3/adskip`），旧 `launch.summary` 原样保留；仅开「开屏处理（备用跳过）」的 App 改判 `注入成功 · 仅开屏备用跳过`（不再误写「未授权」）；日志裁剪改按行边界并在开头写 `trace.trimmed`（丢弃字节数）标记行。读侧优先 `launch.result`、缺失时回退解析旧中文长句；不涉及规则 schema / 准入 / hook 改动。
- **导出 JSON 体积优化：紧凑字段 + 可选 gzip（2.3.60）**：2.3.16 的紧凑序列化此前只用于落盘，导出仍是完整字段 + `PrettyPrinted`（实测 2277 条规则 2.31MB）。现在所有规则导出（「导入导出」页的导出文件与复制到剪贴板、测试台分组菜单的单 App 导出）统一走 `FLEXingRuleExporter`：与落盘共用 `compactDictionary`（省略 `enabled` / `installPhase` / `scope` / `singleHookOwner` / `recoverable` / `isClassMethod` / `abiValidated` / `argumentIndex` / `sameClassIndex` / `needsVersionReview` / `adType` / `strategyRank` / `detectionConfidence` / `executionSafety` / `verificationResult` 等与 `fromDictionary` 缺省值相同的字段，读回值一致，旧客户端同样按缺省值还原）+ 不缩进、不转义斜杠，同一份 2277 条样本降到 1.20MB（-48%）。导出范围选择页新增「gzip 压缩（.json.gz）」开关：规则字段与全局探索写的中文说明重复度很高，gzip -9 后只有约 130KB（-94%）；导入端（从文件、用 FLEXing 打开、分享收件箱）按 gzip 魔数自动解压，并设 128MB 解压上限防压缩炸弹；普通 JSON 原样走原链路。单条「复制规则 JSON」保持完整字段 + 缩进，方便直接贴给 AI 当格式样例。
- **备用跳过与规则同时命中启动广告的仲裁 + 广告记忆改公共资料库（2.3.59）**：① 规则（隐藏 / 透明 / 移除 / 持久隐藏）命中开屏本体、顶层开屏 VC 或开屏窗口时打统一标记：备用跳过立即让路，不再点击、OCR 或按记忆抢跑，也不把规则的效果记成自己跳成功或固化坐标；只补一次 S1/S2 结束信号（规则只藏视图时 App 仍在等倒计时）。② 规则动作「触发结束（InvokeAdFinish）」与 S1 结束层共用已结束对象登记，同一对象只调一次结束方法，避免双 dismiss / 双回调。③ 开屏 S0 与 L1 规则钩到同一个方法时改走统一 `FLEXingHookRegistry` 安装与卸载，不再互相覆盖。④ 广告类族记忆改为跨 App 公共资料库：管理 App 启动 / 回前台把各 App 记忆里的强标识类（Swift 模块限定名 / 已知 SDK 前缀 / 数据层硬证据）汇总到共享 `adlibrary.plist`，注入 App 只读并与本地记忆合并判定，本 App 白名单始终优先；去掉了设置「记忆」分区与「广告类族记忆」管理页。
- **规则检查加入自动清理（2.3.58）**：规则检查页右上角新增「清理」菜单：①「自动清理无效规则（N）」汇总启用中且检查结果有足够反证的规则（连续多版本无效 / 无效占多数 / 方法层疑似无效 / 视图层无效占多数），确认框列出规则名与原因后可选择「仅停用（推荐）」或「删除规则」，并同步移除对应审核与命中记录；弃用的旧动作仍只标注不纳入自动清理。②「清理已删除规则的残留记录」按规则库有效 UUID 剔除孤儿记录。③「清空检查记录」清空当前范围（当前 App 或全部 App）的审核与命中数据，规则本身不变。设置「数据与诊断」去掉静态的「命中条件自检」与长期无变化的「注入诊断」入口，只保留规则/偏好设置文件路径与规则检查；底层启动 trace 写入保持不变。
- **开屏直达通道：直接调跳过视图 `tapSkip` / 包装对象 `timerEnd`（2.3.57）**：2.3.56 真机复测仍是「秒进 / 延迟 / 5 秒自然结束」三种表现并存，说明继续在「找候选 → 猜手势 / 合成触摸 / 等冷却」这条启发式链上微调治不了根：七猫每次冷启动竞价到的开屏模板不同（自研 `QMAd.YYSplashWindow + QMAd.YYSkipTimerView`、`QXMAdSDK.QMSkipTimerView`、`QMAppAd.QMSplashWindow`、美数 `MSSplashAd` 及 GDT / CSJ / KS / 百度 / 优量汇等聚合模板），旧链路有两个硬伤——① 常规扫描深度 ≤10 层、每窗 ≤400 节点、候选上限 30 个，深层 / 大树的第三方模板里真正的跳过控件根本进不了候选表；② 即便进了候选，也是先走 `target`（手势 action 可能校验 gesture.state）/ 合成触摸（直接沿 superview 投 `touchesBegan/Ended`，只能命中自己实现触摸的控件）/ HID，失败了再等 0.6~1.0 秒冷却换下一族，5 秒广告经不起几轮空试。另外开屏包装对象统一实现的 `timerEnd`（与倒计时归零同一条关闭路径）此前只有 S1 碰巧沿 delegate 找到才可能被调。现在新增「开屏直达通道」，每轮扫描在一切文本 / 几何 / OCR 启发式之前先跑：对开屏窗口（广告类窗口 / 开屏 VC / 主窗内铺满 ≥70% 的广告容器）做深度 ≤24、≤3000 节点的完整遍历，① 命中跳过角色视图（类名含 `skiptimer / skipbutton / skipview / adclose / closeicon` 等，或实现 `tapSkip`）就直接调它的 0 参 `tapSkip / skip / skipAd / skipSplash / close / dismiss` 等（按优先级，不依赖文案、几何、候选上限与手势 state）；② 从跳过视图 / 开屏容器 / 开屏 VC / 开屏窗口的对象 ivar 找到开屏包装对象（如 `QMAd.YYBaseSplashAd` 各 adapter 子类，响应 `timerEnd` / `skipClickWithTime:`），调 `timerEnd`（没有才退回按真实参数类型调用 `skipClickWithTime:`）。同一对象冷却 0.9 秒后才允许重调、进程内上限 24 次，并在每次调用后走原有 pending 验证流程；常规扫描深度同步放宽到 22 层、每窗 1600 节点、总 4000 节点、候选 60；等待期 0.45→0.32 秒、target/touch/close 冷却 1.0→0.6 秒、HID 2.8→1.6 秒、pending 尝试上限 6→10。诊断 trace 新增 `adskip.direct.skipview` 与 `adskip.direct.wrapper`。
- **5 秒开屏有跳过文字却仍等到倒计时结束的修复（2.3.56）**：补充实测——5 秒那种开屏右上角是有「跳过」文案的，失败原因不是没识别到，而是识别到之后反复点空且重试被锁死：① 开屏刚挂出时 `setText:` / 入窗事件钩子抢先触发，此时跳过按钮/手势/回调还没就绪，`SyntheticTapOnView` 仍返回「已触发」，而旧 `ChannelFamilyTried` 按 pending 的 channel 字符串把该族整轮锁死；一轮 6 次尝试每次触发后还要等 0.45 秒效果期，合计约 3.6~4.2 秒才重置，5 秒倒计时开屏等于只有第一拍机会；② HID 不参与换族去重，后续每轮重投 HID，1 秒多就把进程内 3 次 HID 预算全打在同一个点上；③ OCR / 结束层写在 `if (!componentTriggered)` 里，只要跳过文字候选每轮返回「已触发」（哪怕没效果），OCR 整轮不跑，等重置后再跑时其他族已标记试过、HID 也用完了，OCR 命中坐标同样点不动；④ 位置记忆抢跑只投原始 `touchesBegan/Ended`，对 `UIControl` addTarget / 手势 target 无效，还忽略 `RegisterPendingSkip` 返回值白占一轮。现在通道族改为 1.0 秒冷却（HID 2.8 秒）+ 轮转游标，不再整轮锁死、HID 预算分散到整个 10 秒窗口；上一击没生效的轮次先让 OCR 像素通道按坐标核对，再走组件重试与结束层；记忆抢跑改走 `TriggerSkipTarget`（`sendActions` / 手势 action）并尊重登记结果；关闭方法与原始触摸的祖先链回溯从 6 层放宽到 8 层。

---

## AI 分析包与规则回导

- 采集页字段固定为：关注目标（可选取当前页面 UI 或搜索添加类，写入 `focus.viewNodes`）、一句话描述、截图开关、文本脱敏开关、类引用开关。**不要再加其它字段**；「记录生命周期基线」「列表运行时观察」是独立动作按钮，不写入 intent。
- 输出为单个树形 JSON（`FlexPatchAIAnalysisTree`，schemaVersion 3，兼容 2），不是 ZIP；采集硬预算 + 分阶段可取消：绝不 `object_getIvar` 解引用任意 ivar、ivar 只声明式读取、集合递归有界、视图树分批让出主线程、JSON 紧凑序列化。
- **唯一例外**（schemaVersion 3）：Cell↔Model 绑定只解引用 Cell 类链上 **strong / copy 属性的后备 ivar**（Cell 存活期间必为有效对象），weak / assign / 无属性声明的 ivar 仍只记指针；模型上只读少量「广告语义」标量字段与 ≤40 字的字符串字段，不调用任何 getter。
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
- **崩溃可定位**：管理 App 启动即装 `NSSetUncaughtExceptionHandler`，异常名 / reason / 前 12 帧调用栈写进同一条启动 trace（`crash.exception`）；分享面板弹出 / 结束也各埋一条（`share.sheet.present` / `share.sheet.finish`）。「更多」闪退已按崩溃日志定点修掉（见 FAQ）：没有 GPU 的进程里由 `FLEXingCIContextGuard` 接管 `_MI_sharedIconCompositorContext` 并强制软件渲染，日志里会留下 `ci.iconctx` / `ci.guard` / `ci.guard.soft` 三条状态。
- 安装包带 `postinst`：优先 `uicache -p /Applications/FLEXingManager.app` 精确注册（不可用或失败才回退 `uicache -a`），再以 SIGTERM 重启 `lsd` / `SpringBoard`（不用 `killall -9`，避免打断 LaunchServices 写注册表），否则分享面板里发现不了新扩展。每一步的失败原因都打到 stderr，脚本整体仍以 0 退出（注册失败不该让 dpkg 判安装失败，按日志手动 `uicache -p` 即可）。

---

## 网页广告

- 解决方案：在 FLEX 里点选屏幕坐标 → `probeAdAtScreenPoint:` 只读 DOM 命中探测（返回精确 CSS 选择器、rect、outerHTML 片段，最长 3 秒兜底）→ 生成 `HideWebAd` 规则 → WKWebView CSS 注入隐藏。
- 稳定期保存 / 修改规则近乎即时生效；核心隐藏靠 `evaluateJavaScript:`，新 WebView 另挂 document-start UserScript。**启动 3 秒窗口内只登记延迟任务、窗口后才注入**；绝不全局 swizzle WKWebView 的 `initWithFrame:configuration:` / `loadRequest:` / `loadHTMLString:` / `loadFileURL:`。
- 域名探测与自定义拦截（`FLEXingDomainProbeURLProtocol` / `CustomBlockedHosts` / `CustomDomainBlockEnabled`）已从 Manager 设置与规则动作下线，installer 恒传 NO / 空名单，探测**绝不自动写名单或自动开拦截**。WKWebView 子资源本身也看不到主机名。

---

## 规则同步与全站搜索

- 规则保存在各 App 数据容器 + 共享目录，注入侧与管理 App 通过容器镜像双向同步；跨进程命中统计在规则列表展示「命中 N 次 · 多久之前」或「本次未命中」。
- 导入合并去重（同 UUID 或同目标），保留本地启停与置顶状态；支持导出为文件分享到微信 / QQ / AirDrop。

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
- 支持 **roothide**（`iphoneos-arm64e`）、rootless（`iphoneos-arm64`）与 rootful 三种包格式；三种包各装各的设备，本地 `make` 不带参数只出 rootless 包。
- 依赖 ellekit 提供的 Substrate 兼容层。

**构建**

- [Theos](https://github.com/theos/theos)（roothide 用户建议使用 [roothide/theos](https://github.com/roothide/theos)）。
- macOS + Xcode clang：roothide CI 固定用 Intel macOS runner，因为 Xcode clang 产出的 versioned ptrauth arm64e ABI 才能通过校验；Linux 的 clang 11 工具链会产出旧 ABI 并失败。
- Python 3（构建时只运行 `tools/flex4-autoflex-option-a.py` 生成 `FLEXing.plist`；历史兼容脚本已清理，效果已固化进源码）。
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
5. 可选：在单 App 设置（或目标 App 探索页右上角）打开这个 App 的「启动广告备用跳过」；它独立于 FLEX 与规则开关，开启后自动学习跳过位置，关闭即清除。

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

# 5. 或构建 rootful 包（scheme 置空走 Theos 经典布局，产物 iphoneos-arm64）
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME= ARCHS=arm64

# 注意：三种设备各装各的包：本地 make 不带参数只会出 rootless 包，装到 roothide 设备路径对不上。
#   control 里的 `Architecture: iphoneos-arm64` 只是 Theos 占位符，打包时按 scheme 覆盖成
#   iphoneos-arm64 / iphoneos-arm64e，不要手改它来切换包格式（打包日志会打印 scheme 与最终 Architecture）。

# 6. 模拟器构建（可选）
make clean package SIMULATOR=1
```

产物位于 `packages/`。Makefile 同时构建 tweak 与 `FLEXingManager` 两个目标，并在构建期自动：

- 对 FLEX 子模块应用三个文本补丁：`tools/flex-batch-add.patch`（批量选取）、`tools/flex-snapshot-nil-fix.patch`（快照空窗口 / 视图树选中高亮）、`tools/flex-global-ad-scout.patch`（底部工具栏 `ads` 入口）；
- 由 `tools/flex4-autoflex-option-a.py` 覆盖生成 `FLEXing.plist`（Filter 保持 `Bundles: UIKit / UIKitCore`）。构建期不再对 `Tweak.xm` / `Shared` 做文本注入：历史一次性兼容脚本已删除，它们注入的代码早已固化在源码里。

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
├── control                      # Debian 包信息（版本号单一来源）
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

仓库包含四个 GitHub Actions 工作流：

| 工作流 | 说明 |
| --- | --- |
| `build-roothide-deb.yml` | 构建 `iphoneos-arm64e` roothide 包，校验补丁已应用、App 与 entitlements、遗留设置面板已移除、arm64e ABI |
| `build-rootless-deb.yml` | 构建 rootless 包（`THEOS_PACKAGE_SCHEME=rootless`） |
| `build-rootful-deb.yml` | 构建 rootful 包（`THEOS_PACKAGE_SCHEME=` 置空，走 Theos 经典布局） |
| `build-all-debs.yml` | 仅手动触发：以可复用工作流依次构建 rootless / roothide / rootful，校验恰好三个 `.deb` 后合并发布同一个 Release |

推送代码或手动触发后会构建并上传 `.deb`，同时生成 `SHA256SUMS`。**roothide 工作流在每次 push 都会自动新建 Release**（tag `roothide-v<版本>-r<run 号>`，`make_latest: true`），手动触发由 `publish_release` 开关控制；artifact 保留 30 天。清理历史构建产物可用 `tools/cleanup-github-builds.sh`（默认 DRY-RUN，`APPLY=1` 才真正删除，需要已登录的 `gh`）。

---

## 诊断与常见问题

**修改后没有生效？**
插件在目标 App 启动时加载。请从后台彻底退出目标 App（上划关闭）再重新打开，仅切回前台不会重新加载。备用跳过也只在冷启动的 10 秒窗口内工作。

**某些 App（如淘宝、中国移动）里 FLEX 完全不出现，也没有任何报错？**
先检查越狱环境是否对该 App **关闭了 tweak 注入**：roothide 的 App 级「tweak 注入」开关一旦把目标 App 勾上（禁用 / 排除），注入器根本不会把任何 tweak 加载进该进程，`dlopen` 都不执行，所以不崩溃、不报错、也没有任何日志。这与 FLEX 面板、规则逻辑、`FLEXing.plist` 的 Filter 都无关，改插件侧配置无法解决，需要在 roothide 里取消对该 App 的勾选，再从后台彻底退出并重新打开 App。

**启动 trace 在哪里 / 怎么判定注入失败？**
打开「FLEXing → 设置 → 数据与诊断 → 注入诊断」，首屏就是每次冷启动的结果行（时间 · App · 注入成功·规则条数 / 已跳过 / 注入中断）。点开一行看本次启动步骤，最后停在 `ctor.reached` 说明启动链中途崩溃；列表里完全没有某个 App 的记录，说明 tweak 没进该进程，先查 roothide 是否对其关闭了 tweak 注入（或诊断总开关被关闭）；页面底部「排查」里有各容器最近 64KB 原始 trace、路径自检与日志位置。trace 文件位于各 App 容器 `Library/Preferences/com.github.devnoname120.flexing.launchtrace.log`（兜底容器 `tmp`）。

**备用跳过没生效 / 跳过位置不准？**
确认这个 App 的开关已打开、从后台彻底退出后冷启动；在启动 trace 日志里看 `adskip.config.*` / `adskip.hooks.*` / `adskip.scan.*` / `adskip.learned.*`。只有**确认广告消失**后才会记录坐标，打偏不会固化；位置记忆会自动学习与纠错（连续不稳定就退回只用识别），需要从头学时把开关关掉再打开即可（关闭即清除学习记录）。

**网页广告规则导致闪退？**
启动期 `evaluateJavaScript:` 是已验证的信号级崩溃源（`@catch` 拦不住）。当前实现保证进程启动 3 秒内绝不 evaluate，只登记延迟任务；3 秒内的 H5 开屏靠 OCR + HID 覆盖。若仍崩溃，请回传启动 trace 日志里的 `webad.*` / `adskip.*` trace。

**分享面板点「更多」就闪退？**
已定位到确切原因并修复。崩溃日志显示：点「更多」后系统要列出全部分享目标，每条都带 App 图标，于是第一次触发本进程的 MobileIcons 图标合成器 —— `+[CIContext _MI_sharedIconCompositorContext]` → `-[CIContext initWithOptions:]` → `CI::GLContext::GLContext()`，而管理 App 是 `platform-application` + `no-sandbox` 的非常规 App，`IOServiceOpen` 打开 IOAccelDevice 返回 `kIOReturnNotPermitted`（日志里 `No Metal renderer available.`），CoreImage 退回 EAGL 后在系统构造函数里调空指针（`pc=0`）直接段错误 —— 这段全在系统代码里，`@try` 抓不到。
现在的做法（`FLEXingManager/FLEXingCIContextGuard`）：进程拿不到 Metal 设备时，① 接管 `+[CIContext _MI_sharedIconCompositorContext]` 返回自建的软件渲染 CIContext；② 兜底给所有 `CIContext` 补 `kCIContextUseSoftwareRenderer`，不再走 EAGL。有 GPU 的进程两层都不生效，行为不变。
若仍闪退，查看容器内启动 trace 日志末尾，把 `ci.iconctx` / `ci.guard` 的 `state=` 与 `share.sheet.present` 之后有没有 `share.sheet.finish`、`crash.exception` 的 reason 发出来即可定位。日常仍可优先用「存储到文件」「拷贝到剪贴板」，不依赖系统面板。分享面板里看不到「分享到 FLEXing」时，确认安装后已重启 `SpringBoard`（包的 `postinst` 会执行 `uicache -p` 注册 App 并重启 `lsd` / `SpringBoard`）。

**找不到「自定义域名拦截」设置？**
已下线。域名拦截动作与名单入口不再注册拦截，网页广告改走 WKWebView CSS 选择器隐藏；旧规则 / 旧配置仅为兼容保留。

**规则显示「本次未命中 / 未上报」？**
先在目标 App 的实际界面里滑动或重新进入对应页面，让规则匹配到目标；再打开规则检查看「注入」状态：`未上报` = 目标 App 本次未运行、tweak 未注入或规则未装载；`类未加载 / 方法不存在 / 签名不符 / 不支持` = 规则装不上，看对应原因修正或停用；`已装载·待触发` = 规则已装上但对应界面还没出现。`仅命中` 表示钩子确实跑过，但不等于有效：方法层规则看效果证据——`有效` = 过滤/拦截/清扫到广告数据、结束方法调用成功或返回值与原实现对照不同；`疑似有效` = 仅屏幕旁证未见广告类视图；`疑似无效` = 返回值与原实现对照全相同 / 数据层动作命中却零效果 / 命中后屏幕仍见广告类视图；`仅命中` = 还没有任何效果证据（继续刷新/滚动让规则作用到广告数据，或改到数据源过滤 / 插入点拦截 / 结束流程上）。也确认目标应用已启用、Hook 引擎策略正确、规则条件满足；部分权益/数据由服务端校验，本地改动可能不会生效。

**提示没有权限写入 Preferences？**
管理 App 需要 `platform-application` 与 `com.apple.private.security.no-sandbox` 签名。请使用 Release 中的正式包，不要自行重签丢失 entitlements。

**FLEX 快照页闪退 / 视图树不选中的深色高亮？**
已由 `tools/flex-snapshot-nil-fix.patch` 在构建期修复；请确认使用最新构建，且 CI 的「Verify build-time patches were applied」步骤通过。

**如何排查规则保存位置？**
打开「FLEXing → 设置 → 数据与诊断」，可查看本地规则文件路径、偏好设置文件路径，并进入规则检查（含自动清理无效规则与残留记录）或注入诊断（每次冷启动的时间 / App / 是否成功 / 规则条数，点开看明细与步骤）。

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
