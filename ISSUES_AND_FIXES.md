# FLEXing-Flex4-Roothide 项目：问题排查与修复记录

> 生成时间：2026-12-02 01:45 (Asia/Shanghai)
> 项目目录：C:\Users\YH\Downloads\Flex_4
> 本文档供切换到其它编码工具（Claude Code / Codex / Cursor / 手动修改等）时续接使用。

---

## 一、项目背景

在 `C:\Users\YH\Downloads\Flex_4` 基于 FLEX-4 现有代码（UI 识别/调试能力）+ 三份规格文档
（总规格、AdLayer 逆向分析、Flex3式动态Hook可行性评估），构建一个独立的 iOS 越狱插件：
- 支持 roothide 越狱模式
- 去广告（AdLayer 拦截/隐藏）能力
- Flex3 式动态 Hook 能力
- 独立 App（FLEXingManager，SpringBoard 图标）+ 注入 Tweak（FLEXing.dylib）双组件架构
- 规则订阅合并
- 快速添加/编辑规则的 UI

GitHub 仓库：`https://github.com/small-white-rabbit/Flex_4`（已配置远程，分支 `main`）

---

## 二、已完成的核心模块（阶段1）

全部文件位于 `Patches/` 和 `Shared/` 下：

| 模块 | 文件 | 职责 |
|---|---|---|
| 规则数据模型 | `Patches/FLEXingRuleModel.{h,m}` | 规则对象定义，序列化/反序列化 |
| 规则存储 | `Patches/FLEXingRuleStore.{h,m}` | JSON 持久化，Darwin 通知热重载 |
| L1 Hook 引擎 | `Patches/FLEXingUnitEngine.{h,m}` | `MSHookMessageEx` 方法层 Hook，运行时类型编码解析 |
| 类型编码工具 | `Patches/FLEXingTypeEncoding.{h,m}` | typeEncoding 解析/可读描述 |
| L2/L3 视图引擎 | `Patches/FLEXingViewEngine.{h,m}` | 视图隐藏/移除/约束归零等占位回收 |
| 构造期安装协调器 | `Patches/FLEXingRuleInstaller.{h,m}` | 8 步安装时序，HookEngine 过滤 |
| FLEX UI 延迟加载 | `Patches/FLEXingLazyLoadController.{h,m}` | 延迟 dlopen libFLEX，方案A/B切换 |
| 订阅源管理 | `Patches/FLEXingSubscriptionManager.{h,m}` | 远程规则订阅拉取、合并去重 |
| FLEX 接线/桥接 | `Patches/FLEXingRuleBridge.{h,m}` | FLEX 全局菜单注册，draft 规则生成入口 |
| 规则编辑器 UI | `Patches/FLEXingRuleEditorController.{h,m}` | 规则列表/编辑/订阅管理 UI |
| 方法选取器 | `Patches/FLEXingMethodPickerController.{h,m}` | "从 Explorer 选取方法"三级导航（类搜索→方法列表→快速确认） |
| 启动守卫 | `Patches/FLEXingLaunchGuard.{h,m}` | 崩溃兜底，连续启动失败后安全模式 |
| 按App统一配置 | `Shared/FLEXingAppConfig.{h,m}` | `PatchesEnabled`/`ExplorerEnabled`/`HookEngine`/`ExplorerLoadTrigger` |
| 独立App | `FLEXingManager/*.{h,m}` + `FLEXingManager/Resources/*` | SpringBoard 图标 App，复用 `FLEXingRuleEditorController` 作为规则管理界面 |

**关键决策：**
- 规则 JSON 路径：`ROOT_PATH_NS`，与现有 `.plist` 同目录
- 新包 ID：`com.roothide.flexpatch`（未复用原 `com.github.devnoname120.flexing`）
- UI 语言：中英混排（工具类中文，技术字段英文）
- FLEX-4 代码：直接复制进新工程，不用 submodule/subtree
- `HookEngine` 枚举：`0`=Flex3式(仅L1) / `1`=视图层优先(仅L2/L3) / `2`=全部（默认）
- `ExplorerLoadTrigger`：`0`=UIWindow就绪时延迟加载（默认） / `1`=首次手势触发时
- `FLEXingAppConfig` 放在 `Shared/`（Tweak 和 App 两侧都要用）

---

## 三、深度排查发现的问题清单（P1-P7）

这是针对"功能写了但没真正接通/生效"做的全面排查结果。**截至本文档生成时，P1-P6 已修复并
commit（但尚未push），P7 尚未开始修复**（卡在 Kiro 账号月度用量上限）。

### P1（🔴致命，已修复）：`currentBundleID` 为 nil 导致规则从不安装
- **位置**：`Patches/FLEXingRuleInstaller.m`
- **问题**：`Tweak.xm` 的 `%ctor` 通过 `FLEXingBootstrapNewModules()` 调用的是 `reloadRules`
  方法，但 `currentBundleID` 属性只在 `installForCurrentBundle` 方法内部被设置。因此从
  `%ctor` 路径启动时，`reloadRules` 一进来检查 `currentBundleID` 为 nil 就直接 `return`，
  **所有 Hook 规则根本不会被安装**。
- **修复**：把 `Tweak.xm` 里 `FLEXingBootstrapNewModules` 对 `FLEXingRuleInstaller` 的调用，
  从 `reloadRules` 改为 `installForCurrentBundle`，确保 `currentBundleID` 被正确赋值。

### P2（🔴致命，已修复）：两套并行的安装入口互相冲突
- **位置**：`Patches/FLEXingRuleInstaller.m`
- **问题**：文件末尾存在一个 `__attribute__((constructor))` 的独立函数
  `FLEXingPatchConstructor`，它会调用 `installForCurrentBundle`；与此同时
  `Tweak.xm` 的 `%ctor` 也通过 `FLEXingBootstrapNewModules` 调用安装逻辑。两条路径
  **同时执行**，存在重复安装、时序竞争的风险（`FLEXingPatchConstructor` 内部用
  `dispatch_async` 到主队列，执行时机可能晚于或早于 `%ctor`，难以预测）。
- **修复**：删除 `FLEXingRuleInstaller.m` 里的 `FLEXingPatchConstructor`（原约 L205-L212），
  只保留 `%ctor → FLEXingBootstrapNewModules → installForCurrentBundle` 这一条路径。

### P3（🔴致命，已修复）：LaunchGuard 永远无法标记"启动稳定"
- **位置**：`Patches/FLEXingLaunchGuard.m` + `Patches/FLEXingRuleInstaller.m`
- **问题**：`markStableForBundle:`（标记本次启动已稳定，清除"待确认崩溃"计数）只在
  `installForCurrentBundle` 方法内部的 `dispatch_after(2秒)` 回调里被调用。但 P1 发现
  `%ctor` 路径调的是 `reloadRules`，不会触发 `installForCurrentBundle`，所以
  `markStableForBundle:` **永远不会被调用**。效果是每次启动都停留在 `pending` 状态，
  累计 3 次启动后 `FLEXingLaunchGuard` 会误判为"连续崩溃"，自动进入安全模式，
  **禁用全部规则**。
- **修复**：此问题随 P1 的修复自动解决——因为 `%ctor` 改为调用 `installForCurrentBundle`，
  其内部的 `markStable` 逻辑现在会被正常触发。

### P4（🟠中等，已修复）：热重载路径不走 HookEngine 过滤
- **位置**：`Patches/FLEXingRuleInstaller.m` 的 `reloadRules` 方法；`Patches/FLEXingViewEngine.{h,m}`
- **问题**：`reloadRules`（用于订阅更新/规则变更后的 Darwin 通知热重载场景）原本不读取
  `FLEXingAppConfig` 的 `HookEngine` 设置，始终无差别安装 L1 规则——如果用户把某个 App
  的 `HookEngine` 设为"仅视图层"（模式1），热重载时依然会装 L1 方法 Hook，和设置不一致。
- **修复**：
  1. `reloadRules` 内部读取 `FLEXingGetHookEngine(bundleID)`，按 0/1/2 策略分拣 L1 和 L2/L3 规则。
  2. 热重载时先调用 `[viewEngine unregisterAllDeferredRules]` 清掉旧的 L2/L3 注册，再重新注册。
  3. `FLEXingViewEngine` 新增了 `unregisterAllDeferredRules` 方法（原来只有
     `unregisterDeferredRule:` 单条清除，没有批量清除）。

### P5（🟡低，已用方案B修复）：四条"快速生成规则"入口是死代码
- **位置**：`Patches/FLEXingRuleBridge.{h,m}`
- **问题**：`draftL2RuleFromView:`、`methodListForObject:`、`draftL1RuleFromClass:` 这几个
  方法本身写好了，但整个项目里**没有任何地方真正调用它们**。原计划是"FLEX 视图选择器选中
  视图/Heap Objects 选中实例对象"后自动触发规则创建流程，但排查发现 `libFLEX` 的公开 API
  （`FLEXExplorerViewControllerDelegate`）只有一个 `explorerViewControllerDidFinish:`
  （FLEX 面板关闭时触发），**没有暴露"视图被选中"的委托方法或通知**。
- **方案评估**：
  | 方案 | 说明 | 可行性 |
  |---|---|---|
  | A. hook `FLEXExplorerViewController` 的私有方法（如 `-selectView:`） | 侵入私有 API | 耦合度高，FLEX 升级即失效，不推荐 |
  | **B. 在 FLEX globals 面板新增"对当前视图创建规则"入口** | 用户先在 FLEX 里手动选好视图，再点击这个新菜单项触发 draft 流程 | ✅ 只用公开 API，稳定可靠，已采用 |
  | C. 自定义 FLEX 工具栏按钮 | 需要改 FLEX 源码本身 | 不推荐 |
- **修复**：在 `FLEXingRuleBridge.registerFLEXEntryIfNeeded:` 里新增第二个 globals 入口
  "FlexPatch — 对当前视图创建规则"。点击后通过 `UIApplication.sharedApplication.keyWindow`
  递归查找最顶层非 FLEX 视图，调用 `draftL2RuleFromView:` 生成 L2 规则草稿，推入
  `FLEXingRuleDetailController` 供用户确认/编辑/保存。
- **遗留说明**："Heap Objects 实例选中后自动生成规则"这条自动化路径仍未实现（只是改为
  需要用户先选中视图，手动点新菜单项）；"从 Explorer 选取方法"（即 L1 方法 Hook 规则的
  快捷生成）走的是另一条独立实现好的路径——`FLEXingMethodPickerController`，不受此问题影响。

### P6（🟡低，已修复）：订阅源没有定期自动更新机制
- **位置**：`Patches/FLEXingSubscriptionManager.{h,m}`
- **问题**：网络拉取逻辑（带 ETag 条件请求）和合并去重算法（本地规则优先级高于订阅规则，
  以 `ruleUUID` 或 `className+selector+layer` 去重）本身实现正确，但原来只有用户点击
  "手动刷新"按钮才会拉取更新，**没有任何定时器/周期性触发逻辑**。
- **修复**：改为监听 `UIApplicationDidBecomeActiveNotification`（App 进入前台），每次前台
  时调用 `refreshIfStaleWithInterval:`（默认 24 小时间隔，超过才真正发起网络请求）。
  **不使用常驻后台 `NSTimer`**，这样 App 被杀死后不会继续占用资源，设计上更节省电量。

### P7（🔴致命，**尚未修复** —— 这是当前最需要接续处理的部分）
- **位置**：`FLEXingManager/` 的 `Makefile` 构建段（`FLEXingManager_LDFLAGS` 目前为空，
  还没有加任何链接声明）
- **问题根源**：
  - 项目的规则存储路径统一通过 `ROOT_PATH_NS()`（定义在 `Shared/FLEXingConfig.m`）解析，
    在 roothide 越狱环境下它内部调用 `jbroot()` 函数，把路径重写到越狱根目录下的实际随机
    路径（例如 `/var/jb/var/mobile/Library/Preferences/...`，而不是传统的
    `/var/mobile/Library/Preferences/...`）。
  - `jbroot()` 是由 roothide 提供的 `libroot.dylib` 实现的。**只有被 MobileSubstrate/ElleKit
    注入的进程**（比如被 Tweak 注入的目标 App、SpringBoard）才会自动链接这个库并让
    `jbroot()` 正确工作。
  - `FLEXingManager.app` 是一个**普通的独立 App 进程**，不经过任何注入机制启动，它内部调用
    `ROOT_PATH_NS()`/`jbroot()` 时，由于没有链接 `libroot.dylib`，**极大概率会 fallback 到
    原始未重写的路径**，解析结果与被注入进程（Tweak dylib 侧）完全不同。
  - **后果**：用户在 `FLEXingManager` App 里（通过复用的 `FLEXingRuleEditorController`）
    添加/编辑的规则，写入的是一个文件路径；而目标 App 被注入的 `FLEXing.dylib` 在读取规则
    时，读的是另一个路径下的文件——**两边永远读写不到同一份数据，独立 App 里做的所有规则
    编辑操作实际上完全不会影响到任何目标 App 的 Hook 行为**。这是独立App方案里最核心、
    最致命的一处断链，必须在打包测试前修复，否则这个 App 做出来是"假生效"的。
- **待办的修复步骤**（供切换到其它工具时参照执行）：
  1. **确认 roothide SDK 正确的链接方式**，不要瞎猜 flag 名字。排查方向：
     - 检查 `libflex/Makefile`、`libreflex/Makefile`、项目主 `Makefile` 里 Tweak 本身
       （`TWEAK_NAME = FLEXing`）是怎么在 roothide 下工作的——Tweak 作为注入的 dylib，
       本身不需要显式链接 `libroot.dylib`（因为注入过程本身由 roothide 的注入器处理），
       所以**可能没有现成的"链接 libroot"参考代码**，需要去查 roothide 官方 SDK/文档，
       找到"一个独立 App 想要正确解析 `jbroot()` 路径应该怎么链接"的正确做法（可能是
       `-lroot`，也可能需要链接完整路径如 `$(THEOS)/roothide/libroot.dylib`，或者需要
       `#import` 一个特定头文件 + 链接特定 `.tbd`/`.dylib`，需要实际查阅 roothide 官方资料
       或在 roothide 社区/GitHub 找类似"roothide 独立 App 读取 jbroot 路径"的现成例子）。
     - 也可以检查 `C:\Users\YH\Downloads\FLEX-4`（原项目）里是否有类似的独立 App 或其他
       roothide 相关 App target 作为参照。
  2. 在 `FLEXingManager` 的 Makefile 段（当前在主 `Makefile` 文件里，大约在
     `APPLICATION_NAME = FLEXingManager` 那一段，`FLEXingManager_LDFLAGS` 目前未设置任何值）
     加入正确的链接声明。
  3. 如果没有真机测试条件验证两侧路径解析结果是否真的一致，至少确保代码层面的链接方式
     正确，并在代码里（比如 `FLEXingManager/FLEXingAppDelegate.m` 或相关文件顶部）用注释
     明确标注"此处 jbroot 路径一致性未经过真机验证，需要用户在实机上安装后，分别在
     FLEXingManager App 和被注入的目标 App 里打印 `ROOT_PATH_NS(...)` 的实际解析结果，
     确认两者完全一致"。
  4. 一个更稳妥的备选方案（如果链接 `libroot.dylib` 在 Theos/roothide 环境下有兼容性问题）：
     让 `FLEXingManager` App 不直接调用 `ROOT_PATH_NS()`，而是通过某种 IPC 机制（比如写入一个
     **固定的、不经过 jbroot 重写的路径**，再让 Tweak 侧的 `FLEXingRuleStore` 同时检查这个
     固定路径和 jbroot 路径两处），或者用 Darwin 通知 + XPC 之类的方式让 App 侧的写入请求
     实际上由注入侧的进程代为执行。这个备选方案架构改动更大，优先尝试方案1（正确链接
     libroot）。

---

## 四、构建相关信息

- **目标仓库**：`https://github.com/small-white-rabbit/Flex_4`，分支 `main`
- **CI**：`.github/workflows/build-roothide-deb.yml`（主要）+ `build-deb.yml` +
  `build-rootless-deb.yml`，使用 `macos-15-intel` runner，构建命令大致为：
  `make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide ARCHS=arm64`
- **本机（Windows）无法做真正的 Theos 交叉编译**：没有 clang/make/Theos，WSL 存在但未安装
  Linux 发行版。真正的构建验证必须依赖 GitHub Actions 的 macOS runner。
- **App 图标**：已生成并接入，`FLEXingManager/Resources/AppIcon-*.png`（9个尺寸），
  `Info.plist` 用传统 `CFBundleIcons → CFBundlePrimaryIcon → CFBundleIconFiles` 方式声明
  （项目未使用 xcassets，保持一致）。
- **当前 git 状态（写文档时）**：`HEAD` 在本地 commit `bd32da5`附近（P1-P6 的修复应已包含在
  最新的本地 commit 里，但**尚未 push 到远程**——建议切换工具后先确认本地未push的commit
  内容，确保 P1-P6 的修复不会丢失，再继续处理 P7）。

---

## 五、建议的后续步骤（供新工具接续）

1. **优先验证/确认 P1-P6 的修复是否已正确保存在本地 git 历史里**（`git log`、`git status`、
   `git diff HEAD~1` 等），避免因为 Kiro 中断导致修改丢失或只改了一半。
2. **重点攻克 P7**：这是上线前必须解决的架构级问题，核心是确认 roothide 下独立 App 如何
   正确链接到 `jbroot()` 的实现库。建议直接查阅 roothide 官方 GitHub 仓库/文档（搜索关键词
   "roothide jbroot standalone app" 或 "roothide libroot link"）。
3. P7 修复并验证（至少代码层面）后，`git commit` + `push`，触发 GitHub Actions 重新构建，
   下载产出的 `.deb` 在 roothide 设备上实机安装测试，重点验证：
   - 独立 App（FLEXingManager）里编辑一条规则后，目标 App 重启是否真的生效（去广告/Hook是否触发）
   - LaunchGuard 连续启动是否不再误判进入安全模式
   - FLEX 面板能否看到"FlexPatch 规则"入口和"对当前视图创建规则"入口
4. 阶段2待办（非本次必须）：`reclaimDataSource`/`reclaimIntrinsic`（结构体/浮点返回值支持）、
   规则导入导出、诊断面板、"Heap Objects 实例选中自动生成规则"的真正自动化（目前是P5方案B的
   手动触发版本）。

---

*本文档由 AWS Quick 根据与 Kiro 编码助手的完整协作记录整理生成，用于在 Kiro 额度受限期间
切换到其他编码工具继续开发。*
