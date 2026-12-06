# FlexPatch（Flex_4）

[![Build roothide DEB](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-roothide-deb.yml/badge.svg)](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-roothide-deb.yml)
[![Build rootless DEB](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-rootless-deb.yml/badge.svg)](https://github.com/small-white-rabbit/Flex_4/actions/workflows/build-rootless-deb.yml)
[![Platform](https://img.shields.io/badge/platform-iOS%2015%2B-blue)](#环境要求)
[![Version](https://img.shields.io/badge/version-1.1.54-green)](control)
[![License](https://img.shields.io/badge/license-BSD--3--Clause-lightgrey)](Licenses/FLEXing_LICENSE)

FlexPatch = **FLEX4 UI 探查 × Flex3 式方法 Hook × 去广告**，附带一个独立的图形化管理 App `FLEXing`。

项目由两部分组成：注入到目标进程的越狱插件（tweak）和独立的管理 App。你可以按 App 启用 FLEX 面板、查看视图层级、选取元素、创建并管理 Hook / 隐藏 / 去广告规则，也可以在管理 App 里批量维护规则、查看命中统计、导入导出与订阅规则。

> **免责声明**：本项目仅用于调试自己开发或拥有授权的 App。项目不提供、也不支持会员 / VIP / 付费权益解锁等绕过付费的功能。请勿将本工具用于侵犯他人权益或违反当地法律法规的场景。

---

## 目录

- [功能特性](#功能特性)
- [规则引擎](#规则引擎)
- [环境要求](#环境要求)
- [安装](#安装)
- [快速上手](#快速上手)
- [从源码构建](#从源码构建)
- [项目结构](#项目结构)
- [持续集成](#持续集成)
- [常见问题](#常见问题)
- [贡献](#贡献)
- [许可证与致谢](#许可证与致谢)

---

## 功能特性

### FLEX UI 集成

- 内置 FLEX4（基于 [FLEXTool/FLEX](https://github.com/FLEXTool/FLEX)），按 App 决定是否加载。
- 三指长按屏幕约 0.5 秒呼出 FLEX 面板；也可以配置为进入 App 自动打开。
- 可直接在 FLEX 面板中查看视图层级、选取元素、创建规则。

### 规则引擎

- **L1 方法层**：跳过方法、覆盖返回值、修改参数、先调用原实现再覆盖返回值。
- **L2 视图层**：隐藏、透明、禁用交互、移出视图树、倒计时归零、触发跳过控件。
- **L3 布局层**：约束归零、frame 归零、列表行高归零。
- **条件拦截**：通过 `conditionKeyPath` / `conditionValue` 只在指定条件下生效，避免误伤。
- **规则管理**：启用/停用、置顶、搜索筛选、批量删除、批量设置动作、单条详情编辑。

### 去广告

- 广告标记 getter 覆盖（`isAd`、`isAdvertisement`、`isPromoted` 等）。
- 数据层广告数组过滤（`FilterAdItems`）。
- 视图层广告自动清扫与持久隐藏（抗 cell 复用）。
- 网络层按域名拦截广告请求，实验性 H5 注入。
- 常见广告 SDK 一键预设。
- 信息流随机插入广告的条件拦截与自动清扫。

### 规则同步与统计

- 规则保存在共享目录，注入侧与管理 App 双向同步。
- 跨进程命中统计：规则列表展示「命中 N 次 · 多久之前」或「本次未命中」。
- 导入合并去重；支持导出为文件分享到微信 / QQ / AirDrop。
- 订阅源拉取与缓存。

### 搜索语法（全站统一）

所有 FLEXing 自研搜索框（测试台、应用选择、导出范围、类/方法选择器、全局类扫描、AI 关注目标）共用 `Shared/FLEXingPathSearch`：

- 用**空格**分隔多个词，按顺序对应不同层级，语义类似 XPath 的 `//a//b//c`：`feed table` = 上层含 `feed`、其后层含 `table`；`a b c` 即三级。
- **允许跳级**（层级不必相邻），但**不允许倒序**；同一行内的多个词也按出现顺序命中。
- `>` 同样视为分隔符，可直接粘贴 `ancestorSignature` 的 `A>B>C` 路径来搜。
- 大小写不敏感；只输入一个词时与原来的子串搜索完全一致。
- 各页层级定义：规则 = 窗口 → 祖先链各级 → 类 → 方法 → 名称 / 备注 / 动作；应用 = 名称 → Bundle ID → 可执行文件名；AI 关注目标 = 视图树祖先链 → 当前类。
- 并列字段较多的「全局类扫描」额外保留「不限顺序的 AND」兜底，避免按界面文字顺序输入被字段排列卡住。
- 测试台搜索仍严格限定在**当前选中 App 已添加的规则**内，切换 App 会自动清空关键词。

> `libflex/FLEX` 是 vendored 上游库，其自带浏览器（对象/网络/文件等）的搜索未接入本匹配器。

### 独立管理 App「FLEXing」

- **首页**：运行状态、应用统计、已添加应用列表（真实图标、名称、总开关），右上角「+」进入应用选择/搜索。
- **应用设置**：FLEX 状态、自动打开 FLEX、Hook 引擎策略、FLEX UI 加载时机、该应用全部规则（开关 / 删除 / 置顶 / 详情）、备注；右上角「+」直接启动目标 App。
- **测试台**：顶部 App 图标滚轮只列出有规则的 App，默认停在最近添加规则的 App；**正中间的图标才是选中项**，左右两侧始终有图标、以选中项为中心对称。App 数量足以占满一屏时首尾相接循环滚动、永远滚不到头；数量不足以占满一屏时不循环（避免同屏重复），改为整组水平居中、左右留白相等的对称平铺，点选即切换；**再点一次当前已选中的图标直接启动该 App**，滑选本身不会误触。滚轮下方有可收起的 **FLEX 快速开关**，切换 App 自动同步，状态与「首页 → 点 App → 基本控制」的三段式 FLEX 状态共用配置、双向联动。下方只显示该 App 的规则（应用名 + 已启用/总数 + 箭头），默认展开不收纳。导航栏搜索框常驻且**只在当前选中 App 已添加的规则内检索**（支持空格分层的「祖先 → 类 → 方法」匹配），切换 App 会清空关键词；支持置顶、多选批量操作、命中统计。滚轮图标改为后台加载、可见 cell 局部刷新，重复刷新不再整组重排。
- **导入导出**：订阅源管理，规则从剪贴板 / 文件 / 目标 App 沙盒导入，导出为文件、复制 JSON 到剪贴板。
- **设置页**：默认 Hook 引擎、应用列表管理、数据与诊断（路径诊断、清理/重建）、使用说明文档。

---

## 规则引擎

| 层级 | 作用对象 | 常用动作 |
| --- | --- | --- |
| L1 | Objective-C 方法 | 跳过方法、覆盖返回值、修改参数、先调用原实现再覆盖、数组广告过滤、自动清扫广告子视图、持久隐藏、域名拦截 |
| L2 | UIView | 隐藏、透明、禁用交互、从视图树移除、倒计时归零、触发原生跳过控件 |
| L3 | Auto Layout / frame / 行高 | 约束归零、frame 归零、列表行高归零 |

L1 规则需要填写类名、selector、是否类方法，以及返回值类型（BOOL / 整数 / 小数 / 字符串 / 对象 / nil）。带条件的规则在不满足条件时会走原实现，适合「只处理某一种数据」的去广告场景。

---

## 环境要求

**设备**

- 已越狱的 iOS 15.0 及以上设备。
- 支持 **roothide**（`iphoneos-arm64e`）与 rootless（`iphoneos-arm64`）两种包格式。
- 依赖 ellekit 提供的 Substrate 兼容层。

**构建**

- [Theos](https://github.com/theos/theos)（roothide 用户建议使用 [roothide/theos](https://github.com/roothide/theos)）。
- macOS + Xcode clang（推荐）；Linux 下可使用 Theos 自带的 clang 11 工具链。
- Python 3（构建时会自动应用 `tools/` 下的兼容补丁）。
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

> 安装前建议使用 Release 中的 `SHA256SUMS` 校验文件。

---

## 快速上手

1. **添加应用**：首页右上角「+」→ 搜索或点击应用。
2. **启用 FLEX**：进入应用设置，打开「FLEX 状态」；需要进入即弹面板时再打开「自动打开 FLEX」。
3. **呼出面板**：在目标 App 中三指长按约 0.5 秒。
4. **创建规则**：在 FLEX 面板中选取元素，按提示添加到规则；也可以从测试台右上角「+」进入应用选择后，在目标 App 内选取。
5. **验证效果**：彻底退出并重开目标 App；规则列表会显示命中次数与最近命中时间。
6. **维护规则**：支持行内开关、左滑删除、左滑置顶、点击进入详情；置顶规则会排在列表最前。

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

# 3. 构建 rootless 包（默认）
make clean package FINALPACKAGE=1

# 4. 或构建 roothide 包
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide ARCHS=arm64

# 5. 模拟器构建（可选）
make clean package SIMULATOR=1
```

产物位于 `packages/`。

构建过程中 Makefile 会自动对 FLEX 子模块应用本地补丁（批量选取、快照空窗口崩溃修复等），无需手动处理。

版本号以 [control](control) 为单一来源，打包时会同步写入 `FLEXingManager/Resources/Info.plist`。

---

## 项目结构

```text
Flex_4/
├── Tweak.xm                     # 注入侧主逻辑
├── SpringBoard.xm               # SpringBoard 相关注入
├── Interfaces.h                 # 私有接口声明
├── control                      # Debian 包信息（版本号单一来源）
├── Makefile                     # tweak + App 双目标构建
├── Patches/                     # 规则引擎、安装器、命中统计、网络拦截等
├── Shared/                      # tweak 与管理 App 共用配置/枚举
├── FLEXingManager/              # 独立管理 App（首页/测试台/导入导出/设置）
│   └── Resources/               # App 图标与 Info.plist
├── tools/                       # 构建期补丁与辅助脚本
├── libflex/                     # FLEX 子模块
├── libreflex/                   # Reflex 子模块
├── Licenses/                    # 第三方许可证
└── .github/workflows/           # CI：roothide / rootless / 通用 deb 构建
```

---

## 持续集成

仓库包含三个 GitHub Actions 工作流：

| 工作流 | 说明 |
| --- | --- |
| `build-roothide-deb.yml` | 构建 `iphoneos-arm64e` roothide 包，并校验 App、entitlements 与遗留设置面板 |
| `build-rootless-deb.yml` | 构建 rootless 包 |
| `build-deb.yml` | 通用 `.deb` 构建 |

推送代码或手动触发后会构建并上传 `.deb`，同时生成 `SHA256SUMS`。roothide 工作流默认发布到 GitHub Release。

---

## 常见问题

**修改后没有生效？**
插件在目标 App 启动时加载。请从后台彻底退出目标 App（上划关闭）再重新打开，仅切回前台不会重新加载。

**某些 App（如淘宝、中国移动）里 FLEX 完全不出现，也没有任何报错？**
先检查越狱环境是否对该 App **关闭了 tweak 注入**：roothide 的 App 级「tweak 注入」开关一旦把目标 App 勾上（禁用 / 排除），注入器根本不会把任何 tweak 加载进该进程，`dlopen` 都不执行，所以不崩溃、不报错、也没有任何日志。这与 FLEX 面板、规则逻辑、`FLEXing.plist` 的 Filter 都无关，改插件侧配置无法解决，需要在 roothide 里取消对该 App 的勾选，再从后台彻底退出并重新打开 App。

排查请打开「FLEXing → 设置 → 注入诊断」，点「清空」后从后台彻底退出目标 App、重新打开，再回本页刷新：
- 目标 App **没有任何记录** = tweak 根本没进进程，优先检查 roothide 的注入开关，其次才是 `plist` Filter / 反注入 / `__RESTRICT`；
- 有 `ctor.reached` 但出现 `skip.*` = tweak 已进进程，按日志里的原因处理（如 `skip.disabled` 表示未在管理 App 启用）；
- 有 `ctor.done` 且 `initialized=YES` = FLEX 已加载，问题只在三指手势或自动显示。

**规则显示「本次未命中」？**
确认目标应用已启用、Hook 引擎策略正确、规则条件满足；部分权益/数据由服务端校验，本地改动可能不会生效。

**提示没有权限写入 Preferences？**
管理 App 需要 `platform-application` 与 `com.apple.private.security.no-sandbox` 签名。请使用 Release 中的正式包，不要自行重签丢失 entitlements。

**FLEX 快照页闪退？**
已在构建期应用 `tools/flex-snapshot-nil-fix.patch` 修复空窗口场景；请确认使用最新构建。

**如何排查规则保存位置？**
打开「FLEXing → 设置 → 数据与诊断」，可查看路径诊断、清理或重建诊断文件。

---

## 贡献

- 提交问题前请先搜索已有 [Issues](https://github.com/small-white-rabbit/Flex_4/issues)。
- 提交 PR 时请说明复现步骤、目标 iOS 版本与设备架构（roothide / rootless）。
- 代码风格保持与现有文件一致；修改版本号请只改 `control`。

---

## 许可证与致谢

本项目代码使用 **BSD-3-Clause** 许可证，详见 [Licenses/FLEXing_LICENSE](Licenses/FLEXing_LICENSE)。第三方组件许可证见 [Licenses](Licenses) 目录。

特别感谢：

- [FLEXTool/FLEX](https://github.com/FLEXTool/FLEX) 与 [FLEXTool/Reflex](https://github.com/FLEXTool/Reflex)
- [Theos](https://github.com/theos/theos) 与 [roothide/theos](https://github.com/roothide/theos)
- [ellekit](https://github.com/evelyneee/ellekit) 及所有开源越狱社区贡献者
