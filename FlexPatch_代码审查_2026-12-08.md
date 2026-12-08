# FlexPatch 代码与工程配置审查（2026-12-08）

审查范围：当前工作区（含 1.7.30 第二轮未提交改动）。重点覆盖 `Tweak.xm`、`SpringBoard.xm`、`FLEXing.plist` 生成脚本、`Makefile`/`control`/`postinst`/entitlements、`Shared/FLEXingConfig.*`、`Shared/FLEXingAppConfig.m`，以及注入侧全部装钩子的模块（UnitEngine / ViewEngine / PlaceholderHealer / FeedAdHider / FeedAdDataFilter / NetworkAdBlocker / PullPosterGuard / LaunchGuard / RuleInstaller / GlobalAdScout 启动跳过钩子）。UI 类文件（RuleBridge、编辑器、Manager 页面）只做模式扫描，未逐行审读。

严重度：**P0** = 可致 SpringBoard/宿主崩溃或核心保护失效；**P1** = 明确的崩溃/竞态/功能失效风险；**P2** = 性能、可维护性、兼容性隐患。

---

## 0. 结论速览

| 维度 | 现状 | 评价 |
|---|---|---|
| 进程过滤 | 框架过滤（UIKit/UIKitCore）→ 运行时守卫（`isLikelyUIProcess`）→ 显式准入（`FLEXingIsBundleAdmittedForPatches`）三层 | 业务层准入做得严密；但 **Logos 钩子与 `+load` 先于一切守卫**装进所有 UIKit 进程，SpringBoard 侧有一处可致 respring 循环的私有 KVC |
| Hook 写法 | 签名白名单、只钩本类方法、族根钩子、F6 锁与记录先登记后换 IMP 等做法扎实 | **热重载在后台队列卸钩子与主线程钩子无锁读表**是最大的崩溃面；pending 重试预算在启动瞬间耗尽；LaunchGuard 安全模式对沙盒 App 实际失效 |
| 越狱兼容 | roothide/rootless 双路径、Manager 运行时解析 jbroot、CI 校验 entitlements 与架构 | 主路径稳；postinst 过重、两套"扩展进程"判据并存、默认 scheme 与发布包不一致、LaunchGuard 等首个写者仍踩 roothide `jbroot()` 语义 |

---

## 1. 进程 / Bundle 过滤

### P0

**F1-1 SpringBoard 私有类钩子无保护 → respring 循环风险** — `SpringBoard.xm:21-34`
- `%hook SBMainDisplaySceneLayoutStatusBarView _addStatusBarIfNeeded` 在所有 iOS 13+ 进程里 `%init(iOS13StatusBar)`（实际只在 SpringBoard 命中该类）。
- `[self valueForKey:@"_statusBar"]` 无 `@try`：ivar/访问器随 iOS 版本消失时抛 `NSUnknownKeyException`，SpringBoard 崩溃 → 连续 respring，用户只能进安全模式修。
- `[self _statusBarTapped:recognizer type:]` 无 `respondsToSelector:`。
- 每次调用都 `addGestureRecognizer:`，多次调用会累积多个识别器。
- 修复：`@try/@catch` + `class_getInstanceVariable` 预检 + `respondsToSelector:`；识别器只加一次（关联对象标记）；最好只在 SpringBoard 且 `Enabled=YES` 时才 `%init`。

**F1-2 Logos 钩子与 `+load` 先于所有守卫** — `Tweak.xm:737-831, 1092-1130`、`SpringBoard.xm:58-66`、`Patches/FLEXingNetworkAdBlocker.m:701-711`
- 未分组的 `%hook`（`UIWindow`/`UIStatusBarWindow`/`_UISheetPresentationController`/`FLEXManager`/`UIView`）由 Logos 自动 `%init`，在用户 `%ctor` 之前装入**每一个** UIKit 进程：SpringBoard、设置/信息等系统 App、分享面板宿主。目前靠 `initialized` / `flexpatchRulesActive` 惰性短路，但钩子函数本身的任何崩溃都会波及全系统。
- `FLEXingNetworkAdBlocker +load` 更早于 `%ctor`，在任何 UIKit 进程里读偏好 plist（`FLEXingIsBundleAdmittedForPatches`）。
- 修复：把所有 `%hook` 放进 `%group(FLEXingCore)`，`%ctor` 内通过 share-service / manager / 准入判定后再 `%init(FLEXingCore)`；`+load` 只记时间戳不读盘，钩子安装推迟到 `setWebAdSelectors:`（已有路径）。

### P1

**F1-3 share-service 判定不是第一道检查** — `Tweak.xm:833-851`
- `%ctor` 开头先执行 `FLEX4BetaIsForceOpenBundle`（读共享 plist）与 `FLEX4BetaAppendForceOpenLaunchLog`（对共享 plist 做 read-modify-write），之后才 `FLEX4BetaIsShareServiceProcess()`。与 MEMORY「`%ctor` 先跑 share 判定」不符，也违反「注入进程绝不 read-modify-write 共享 plist」铁律。
- 同类：`FLEX4BetaSetForceOpenBundle`（`Tweak.xm:454`，进程内 Force Open 菜单）、`FLEXingConsumeElementPickRequestForBundle`（`Shared/FLEXingConfig.m:609-611`）都在注入进程写共享 plist。沙盒 App 里写失败被吞、UI 无反馈；在 SpringBoard 等**非沙盒**进程里会与 Manager 并发写同一文件 → 丢更新。
- 修复：share 判定移到 `%ctor` 第一行；注入侧所有"写共享 plist"改为只读或写本进程容器，由 Manager 轮询/消费。

**F1-4 trace 在未准入进程也落盘** — `Tweak.xm:853` 起、`Shared/FLEXingConfig.m:165-192`
- `FLEXingTraceLaunch` 在准入判定之前就调用，每次尝试 4 个候选路径（含共享 Preferences 与 `/tmp` 的 `open()`），%ctor 内约 10 次。结果是设置、信息等每个 UIKit App 的容器里都多出一个 trace 文件。
- 修复：未准入进程只写一条 `ctor.reached`（放在 manager/skip 判定之后），或由 Manager 下发"诊断模式"开关。

**F1-5 tweak 被注入 FLEXingManager 自身** — `Tweak.xm:86-88, 859-863`
- Manager 是 UIKit App，`+load`、Logos 自动 init、`%ctor` 都会跑，直到 `isFLEXingManagerProcess()` 才返回。若用户在 App 列表勾选了 Manager 自身，`FLEXingWebAdHooksAllowedInThisProcess`（`+load`）会在 Manager 内装 WKWebView 钩子。
- 修复：把 `com.github.devnoname120.flexing.manager` 与 `.manager.share` 加进 `FLEX4BetaBundleIdentifierLooksUnsafe` 顶部，让 `+load` 与 `%ctor` 两条路径同时生效；Manager 作为"救援控制台"应尽量零注入副作用。

### P2

- **F1-6** `libflex/libFLEX.plist` 的 `Bundles = ()` 依赖注入器"空列表 = 不注入"的隐含语义。建议把 `libFLEX.dylib` 安装到 `/usr/lib`（tweak 侧 `standardPath` 同步改），彻底不依赖该语义。
- **F1-7** `isLikelyUIProcess` 兜底（`Tweak.xm:229-232`）把所有非 `com.apple.` 且带 UIKit 的进程视为 UI 进程，排除完全依赖 `FLEX4BetaBundleIdentifierLooksUnsafe` 黑名单。有显式准入兜底，可接受；建议补 `com.apple.UIKit.`、`com.apple.quicklook.`、`com.apple.textinput.`、`com.apple.PersistentUI` 等远程视图/输入宿主前缀。
- **F1-8** `%ctor` 中 `if (handle || flexAlreadyLoaded())`（`Tweak.xm:1014`）不受 `currentBundleAllowsFLEX` 约束：用户只开了补丁、关了 FLEX UI，但宿主被别的 tweak 加载过 libFLEX 时，本 tweak 照样初始化 FLEX manager、注册手势、开网络监控。建议补 `&& currentBundleAllowsFLEX`。

---

## 2. Hook 写法（崩溃 / 泄漏 / 线程 / 死循环）

### P0

**F2-1 热重载在后台队列卸钩子，与主线程钩子无锁读表竞争** — 多处
- `Patches/FLEXingViewEngine.m:207-213, 261-268`：`layoutSubviews` 钩子在主线程直接读 `FLEXingCollapseCellMap()` / `FLEXingPersistentHideMap()`（普通 NSMutableDictionary），而 `uninstallAllPersistentRules`（`:1164-1169`）在 `FLEXingRuleReloadQueue`（后台）`removeAllObjects` → 并发读写字典可崩溃。
- `Patches/FLEXingPullPosterGuard.m:359-375`：`revertAllHooks` 后台遍历并清空 `gPPRecords`，主线程定时器 `resolveOnce`（`:237-261`）同时 `addObject:` → `NSGenericException: Collection was mutated while being enumerated`。
- `FLEXingPPPresentViewController`（`:151-166`）在调用点才读全局 `gPPPresentOriginal`；`revertAllHooks` 后台置 NULL 后主线程解引用 NULL IMP。
- `FLEXingPullPosterGuard stop`（`:215`）、`FLEXingPlaceholderHealer stop`（`Patches/FLEXingPlaceholderHealer.m:1194`）在后台线程 `invalidate` 主线程 RunLoop 的 NSTimer（文档要求在安装线程 invalidate）。
- 修复：`_teardownAllModules` / `stop` / `_revertAllHooks` / `uninstallAll*` 统一切到主线程执行（`dispatch_async(main)`，主线程同步调用处改为延迟）；钩子函数入口先把 `orig` 读到局部变量再判空；映射表读取要么加锁（F6 `FLEXingHealerRecordForClass` 已是正确做法）要么换成不可变快照（atomic property 持有 NSDictionary）。

### P1

**F2-2 pending 规则重试预算在启动瞬间耗尽** — `Patches/FLEXingRuleInstaller.m:29-34, 646-648`、`Patches/FLEXingUnitEngine.m:1345-1372`
- `_dyld_register_func_for_add_image` 会对**已加载的每个 image** 立即同步回调（数百次），每次 `dispatch_async` 到并发全局队列；`rescanPendingRules` 在锁外 `p.retryCount++`，`kMaxRescanRetries = 5` 在目标类尚未加载时就被烧完 → 规则被标"未生效（超过最大重试次数）"并从 pending 删除，之后类加载也不再装。`[_pending removeAllObjects]; addObjectsFromArray:` 的并发重建也会互相覆盖。
- 修复：回调只做去抖（`dispatch_after 0.3s` 合并一轮）；重试计数在锁内修改；或干脆改为"类加载后无上限重试，直到稳定点"。

**F2-3 后台线程对具体类调 `class_getInstanceMethod`/`class_getClassMethod`** — `Patches/FLEXingAdSDKPresets.m:294-322`
- `_validatedPreset` 由 `FLEXingSmartCenterController.m:105-109`、`FLEXingSmartReportBuilder` 在后台队列调用，对每个 SDK 预设类查方法。注释称"直接查方法列表"，实际调用的是会触发 `+initialize` / `resolveInstanceMethod:` 的 API，与 §8 铁律（静听/茄子/菜鸟 watchdog 事故根因）冲突。
- 修复：`class_copyMethodList` 比对 + `class_getSuperclass` 上溯，不调用任何 `class_get*Method`。

**F2-4 LaunchGuard 安全模式对沙盒 App 实际失效** — `Patches/FLEXingLaunchGuard.m:21-36`
- 状态文件写到 jbroot 共享 Preferences（`ROOT_PATH_NS("/var/mobile/Library/Preferences/…guard.<bundle>.plist")`），`writeToFile:` 返回值被忽略。注入进程（沙盒）写不进去；roothide 下文件不存在时 `jbroot()` 还会原样返回真实 `/var/mobile/...` 路径。结果：`pending` 永远读不到 → `unstableCount` 永不递增 → "连续 3 次未稳定进入安全模式"只对 SpringBoard 这类非沙盒进程有效。
- 修复：改用与 RuleStore 相同的本进程容器镜像；写失败记录 errno。

**F2-5 `uninstallAllRules` 字符串反解 idempotentKey** — `Patches/FLEXingUnitEngine.m:1305-1323`
- 用 `rangeOfString:@"+"` / `@"-"` 拆 `className±selector`；选择器含 `+`/`-`（`set-frame:`、`foo+bar:`）时解析错位 → `objc_getClass` 失败 → 钩子未还原但记录已清空，热重载后旧钩子残留。
- 修复：记录里直接保存 `className` / `selector` / `isClassMethod`，不要反解。

**F2-6 `_UISheetPresentationController` 钩子无 @try** — `Tweak.xm:800-820`
- `respondsToSelector:@selector(_presentsAtStandardHalfHeight)` 检查的是 getter，实际发的是 `_setPresentsAtStandardHalfHeight:`；兜底分支 `@[[%c(_UISheetDetent) _mediumDetent], …]` 在类不存在时 `@[nil]` 直接抛异常；`_setIndexOfCurrentDetent:` 等私有 setter 随 iOS 版本可能消失。每次 FLEX 以 sheet 弹出都会走这里。
- 修复：@try 包裹 + 对每个 setter 单独 `respondsToSelector:`；或改用 iOS 15 公开 API `sheetPresentationController.detents`。

**F2-7 `OBJC_ASSOCIATION_ASSIGN` 持有 UIView\*** — `Patches/FLEXingViewEngine.m:532-533, 542`
- `kFLEXingCollapsedContainerKey` 以 ASSIGN 关联容器视图，容器先于 view 释放即成悬垂指针，`FLEXingRestoreCollapsedSpace` 对其发消息 → use-after-free。
- 修复：用带 `__weak` ivar 的小盒子对象，或 `OBJC_ASSOCIATION_WEAK_NONATOMIC`（iOS 17+，低版本回退盒子）。

**F2-8 `FLEXingInstallExplorerQuickAddHook` 可能改到父类** — `Tweak.xm:1250-1259`
- `class_getInstanceMethod` 可能返回父类 Method；FLEX 升级后若 `FLEXExplorerViewController` 不再自己实现 `setSelectedView:`，`method_setImplementation` 会改到 `UIViewController` 一级。
- 修复：先 `class_addMethod`，成功即新增；失败再 `method_setImplementation`。

**F2-9 `object_getIvar` 解引用仍存在 2 处** — `Patches/FLEXingLaunchLifecycleAnalyzer.m:54`、`Patches/FLEXingSmartReport.m:580`
- 只筛 `@` 类型 ivar，但 weak / 未初始化 ivar 会 SIGSEGV，`@try` 拦不住；与 AI 分析包"绝不 object_getIvar 解引用"铁律不一致。
- 修复：改 KVC（@try）或只记类名不解引用。

### P2

- **F2-10** `FLEXingNetworkAdBlocker +initialize`（`:713-729`）在**未准入**进程里也会被 `_teardownAllModules → setEnabled:NO` 触发，3 秒后执行 `FLEXingCleanupLegacyProbeHostsIfNeeded`：读 NSUserDefaults、读规则库、可能 `saveLocalRules`（写规则文件）。建议迁到 Manager 侧或加准入判定。
- **F2-11** `gFLEXingWebAdHooksInstalled` 非原子且 `FLEXingInstallWebAdHooks` 无 once 保护（`FLEXingNetworkAdBlocker.m:447-469`）：`+load` 与后台触发的 `+initialize` 竞争可能双重安装，第二次 `gFLEXingOrig*` 捕获到自己的钩子 → 无限递归。改 `dispatch_once`。另 `FLEXingWebAdHooksAllowedInThisProcess` 的 `dispatch_once` 缓存使"运行中授权"永远装不上 WKWebView 钩子，需写进已知限制。
- **F2-12** 主线程定时 IO：`FLEXingPlaceholderHealer _tickBody`（`:1238`）每次 tick（0.6–1.8s，常驻）调 `FLEXingIsPlaceholderHealEnabledForBundle` → `FLEXingLoadPreferences` → `NSDictionary dictionaryWithContentsOfFile`（最多 2 次磁盘读）；`%ctor` 内 `FLEX4BetaIsForceOpenBundle` / `FLEXingIsBundleEnabled` / `FLEXingIsBundleAdmittedForPatches` 被调 10+ 次，每次重读 plist。建议进程内偏好缓存，由已有的 `FLEXingPreferencesChangedNotification` 监听器失效。
- **F2-13** `FLEXingFeedAdDataFilter` 后台全类表扫描（`:515-531`）：对每个类 `class_copyMethodList` + 每个方法 `NSStringFromSelector`（7 万类 / 百万级 NSString），共 4 轮（0/1/3/7s）。`FLEXingUnitEngine AutoClean` 每次布局对每个子视图 `stringWithFormat` 拼缓存 key（`:777-780`，注释称已缓存但 key 本身每次分配，预算 1200/次）。建议先 `sel_getName` / `class_getName` 做 C 字符串预筛再转 NSString。
- **F2-14** `FLEXingPullPosterGuard` 对所有准入 App 无条件 hook `-[UIViewController presentViewController:animated:completion:]`（`:225-234`），而目标类只有虎扑 `HCADManager.*`；`shouldSuppressViewController` 每次 present 做 ≤4 次 `NSStringFromClass` + `lowercaseString` + `containsString`。建议先确认目标类存在（dyld 回调或 `NSClassFromString`）再装 present 钩子；类名判定用 `class_getName` + C 字符串。另 `FLEXingPPShowFromView` 等空实现钩子按猜的 selector 签名替换，若实际方法有返回值/不同参数会返回垃圾值，建议复用 F6 的 `FLEXingHealerSignatureOK` 校验。
- **F2-15** `FLEXingAICaptureViewController.m:485-499`：`scheduledTimerWithTimeInterval` 已加入 default mode，又 `addTimer:forMode:NSRunLoopCommonModes` → default mode 下每周期触发两次。
- **F2-16** `imp_implementationWithBlock` 的 IMP 永不释放，每次热重载为每条规则新建 block，小额泄漏；可接受，建议热重载时复用未变化规则的 IMP。
- **F2-17** IOKit HID 私有符号（`Patches/FLEXingGlobalAdScoutController.m:936-999`）：`IOHIDEventCreateDigitizerFingerEventWithQuality` 19 参数签名靠猜、`UIApplication _handleHIDEvent:` 私有。已有限次（≤3）且开关默认关，可接受；README 应标注 iOS 版本敏感性。
- **F2-18** `FLEXingSetArgument` 的对象参数值永远是 NSString（`FLEXingUnitEngine.m:558-563`）：`setModel:` 类方法被替换后会向原实现传字符串，宿主可能 unrecognized selector。属用户配置风险，建议 AIRuleValidator / 规则检查对此标"⚠ 高风险"。

---

## 3. 越狱环境兼容性

### P1

**F3-1 postinst 过重** — `postinst:14-27`
- `uicache -a` 全量扫描 + `killall -9 lsd` + `killall -9 SpringBoard`，每次安装/升级强制 respring；`-9` 杀 lsd 时若 LaunchServices 正在写注册表可能丢扩展注册。`killall` 依赖 PATH。
- 修复：roothide 推荐 `uicache -p /path/to/FLEXingManager.app` 精确注册；`killall` 显式探测 `/usr/bin/killall`；lsd 只在 `uicache` 失败时再杀；失败原因至少打印（当前 `exit 0` 全吞）。

**F3-2 两套"扩展/服务进程"判据并存** — `Tweak.xm:164-196` vs `Patches/FLEXingNetworkAdBlocker.m:681-697`
- 后者多了 `/Extensions/`、`/XPCServices/`，少了 bundle id 黑名单。同一语义两份实现，后续改一处漏一处（1.7.30 刚因同类问题修过 `+load`）。
- 修复：抽成 `Shared/FLEXingProcessIdentity.h` 单一实现，两处共用。

**F3-3 默认 scheme 与发布包不一致** — `Makefile:4`、`libflex/Makefile:3`、`control:5`
- 两个 Makefile 默认 `THEOS_PACKAGE_SCHEME ?= rootless`，发布包用 roothide；`control` 写死 `Architecture: iphoneos-arm64`，roothide 流程靠 deb.mk 改写成 arm64e。本地 `make package` 默认产出 rootless（`/var/jb`）包，误装到 roothide 设备路径不一致。
- 修复：control 不写死 Architecture 交给 theos，或 README 醒目标注两种构建命令。

### P2

- **F3-4** roothide "文件不存在 → `jbroot()` 返回真实路径"语义只在 Manager 侧处理（`FLEXingBundleJBRootPath`）；注入侧 `LaunchGuard`、`FLEXingLaunchTracePath`、`FLEX4BetaSetForceOpenBundle` 等首个写者仍会写到真实 `/var/mobile` 被沙盒拒绝。统一改走容器镜像。
- **F3-5** `FLEXingShare.appex` 带 `platform-application` + `no-sandbox`：任何 App 的分享面板都会拉起一个无沙盒的扩展进程，攻击面大于必要。可考虑 appex 只保留 `AppDataContainers` + `AppBundles`，收件箱改写到 Manager 可读位置或经 URL scheme 转交。
- **F3-6** `_dyld_register_func_for_add_image` / `_dyld_image_count` / `_dyld_get_image_name`（`FLEXingRuleInstaller.m:647`、`FLEXingAdSDKPresets.m:123-125`）为下划线弃用版本，`-w` 压掉了警告；部署目标已是 15.0，可直接切到 `dyld_register_func_for_add_image` 等无下划线版本。`@available` 检查只用到 iOS 13/14/15，与 `Pre-Depends: firmware (>= 15.0)` 一致；`_UISheetPresentationController` / `_UISheetDetent` / `SBMainDisplaySceneLayoutStatusBarView` 等私有类仅 15+ 存在，符合部署目标但有随 iOS 版本消失的风险（见 F1-1、F2-6）。
- **F3-7** `libreflex` 不在 `SUBPROJECTS`，但 `%ctor` 仍会在 `libreflex.dylib` 存在时 `dlopen(RTLD_NOW)`（`Tweak.xm:996-998`）；`libreflex/Makefile` 的 `TARGET = iphone:latest:13.0` 与主工程 15.0 不一致。要么删掉遗留加载，要么同步部署目标。
- **F3-8** `INSTALL_TARGET_PROCESSES = SpringBoard` 只影响 `make install`，但配合 F1-1 会让人误以为 SpringBoard 是受支持目标；建议在 README 明确 SpringBoard 仅在用户显式勾选时加载。
- **F3-9** Manager / Share 的 entitlements 依赖 `before-package` 里手工 `ldid -S` 重签（`Makefile:222-245`），绕过了 Theos roothide 分支的签名步骤；CI 已用 `ldid -e` 校验 key 存在，但未校验 trustcache 是否接受。建议 CI 增加 `jbroot` 侧 `ldid -e` 对比或真机冒烟。

---

## 4. 做得好的部分（保持）

- 显式准入 `FLEXingIsBundleAdmittedForPatches` 五处统一；`_teardownAllModules` 单一停机清单；安全模式在冷启动与热重载两条路径都先判。
- `FLEXingUnitEngine` 只钩本类方法（`class_copyMethodList`，不走继承链）、返回类型白名单 + 运行时二次校验、`SkipAdInsertion` / `AutoClean` 拒绝系统类与 `/System/Library/` 镜像、`__thread` 防重入。
- `FLEXingPlaceholderHealer` 记录先登记后换 IMP、`FLEXingHealerRecordForClass` 加锁、签名校验、`FLEXingHealerRowIsProtected` 单一准入闸门。
- `FLEXingFeedAdHider` 只装族根避免 `[super didMoveToSuperview]` 递归；`stop` 不清记录表。
- `FLEXingScoutDisarmLaunchSkipHooks` 只在"当前 IMP 仍是我们的"时还原，避免覆盖其他 tweak。
- WKWebView 导航代理用 `forwardingTargetForSelector` 透明转发，`proxy.target` 为 weak。
- Makefile `before-package` 对 appex Info.plist / entitlements / 版本号 / `libroothide` 硬链的构建期断言；Manager 运行时 `dlopen` libroothide 避免启动 abort。

---

## 5. 建议修复顺序

1. **F1-1**（SpringBoard KVC @try + respondsToSelector）、**F2-1**（stop/revert 全部切主线程 + 钩子入口局部变量）—— 两个 P0，改动小、收益最大。
2. **F1-2 / F1-3**（`%group` 化 Logos 钩子、share 判定前置、注入侧不再写共享 plist）。
3. **F2-2**（dyld 回调去抖）、**F2-3**（预设校验改 `class_copyMethodList`）、**F2-4**（LaunchGuard 容器镜像）。
4. **F2-5 ~ F2-9**、**F3-1 ~ F3-3**。
5. 其余 P2 按顺手程度处理。

> 注：本机无 Theos/iOS SDK，以上均为静态审读结论，未经编译与真机验证；F2-1 / F2-2 的触发窗口较窄，建议在真机用「运行中撤销授权」「延迟加载类 + 保存规则」两组操作复现。

---

## 6. 修复结果（1.7.31，按第 5 节顺序）

| 项 | 状态 | 落点 |
|---|---|---|
| F1-1 SpringBoard 私有 KVC | 已修 | `SpringBoard.xm`：两组 `%group`；`class_getInstanceVariable` + `respondsToSelector:` + `@try` KVC + UIView 类型校验 + 手势只装一次 |
| F2-1 主线程 /局部变量 / 加锁查表 | 已修 | `FLEXingRuleInstaller.m`（后台读盘分类 → `_applyReloadedRulesOnMainWithBundleID:` 主线程翻转、`_teardownAllModulesOnMain`）；`FLEXingPullPosterGuard.m` / `FLEXingPlaceholderHealer.m` / `FLEXingViewEngine.m`（stop/revert 主线程，钩子入口 IMP 局部变量，`_matchedPersistentRecordForClass:` 在 `_lock` 内查） |
| F1-2 Logos 分组 + share 前置 | 已修 | `Tweak.xm` / `SpringBoard.xm` 全部 `%hook` 归组，只在 `%ctor` 判定后由 `…HooksOnce` 幂等 `%init`；`FLEXingLazyLoadController.m` 覆盖延迟载入路径 |
| F1-3 注入侧不写共享 plist | 已修 | `Shared/FLEXingConfig.m`（Force Open 日志、元素选取消费标记写本进程容器）；`FLEXingNetworkAdBlocker.m` 的 `+load` 不再装 hook |
| F2-2 dyld 去抖 | 已修 | `FLEXingRuleInstaller.m`：NSLock + `dispatch_after(0.3s)`；`FLEXingUnitEngine.m` 取消挂起规则重试上限 |
| F2-3 预设校验 | 已修 | `FLEXingAdSDKPresets.m`：改用 `class_copyMethodList` + 父链比对 |
| F2-4 LaunchGuard 容器 | 已修 | `FLEXingLaunchGuard.m`：本进程容器镜像 + 旧路径只读回退 + 安全模式 10 分钟自动过期 |
| F2-5 ~ F2-9 | 已修 | `FLEXingUnitEngine.m` 按记录还原；`F2-6` 半高 detent setter 空值校验；`F2-7` 弱引用盒；`F2-8` `class_addMethod` 优先；`F2-9` KVC + `@try` 替代 `object_getIvar` |
| F3-1 postinst | 已修 | `uicache -p` 优先 / `-a` 回退，SIGTERM 重启，探测 JBROOT，失败写 stderr，整体 `exit 0` |
| F3-2 进程判定共用 | 已修 | 新增 `Shared/FLEXingProcessIdentity.h`，Tweak / NetworkAdBlocker 共用 |
| F3-3 scheme / Architecture | 已修 | `Makefile` 注释 + `before-package` 核对 scheme 与 DEBIAN/control 的 Architecture；README 两种构建命令醒目标注（`control` 的 `Architecture:` 是 Theos 占位符，不手改） |

**未采纳（取舍说明）**：

- F3-6（改用无下划线 dyld API）：iOS 18 SDK 的 `mach-o/dyld.h` 仍只声明 `_dyld_*` 版本，而部署目标是 iOS 15；在无法编译验证的环境下强行替换反而可能链接失败，保留现状。
- F3-7（libreflex 部署目标 13.0）：`libreflex` 不在 `SUBPROJECTS`，它是外部预编译 dylib，仅当设备上已存在时才 `dlopen`；改 Makefile 不会改变已发布二进制，留待单独重新构建 Reflex 处理。
- F3-4 / F3-5 / F3-8 / F3-9（P2 建议项）：属于行为与架构调整（扩展权限收窄、SpringBoard 文案、CI 签名校验），不在本轮稳定性修复范围内。

**验证**：本机无 Theos / iOS SDK，只做了静态检查 —— `sh -n postinst` 通过；模拟两种 scheme 的 DEBIAN/control 核对逻辑分别输出 `iphoneos-arm64` / `iphoneos-arm64e` 一致；`%hook` 全部处于 `%group` 内并只在幂等安装函数中 `%init`。**尚未编译或真机验证**，真机需重点复现：运行中撤销授权、延迟加载类 + 保存规则、延迟加载的 FLEX UI、状态栏入口、Force Open 日志页、安全模式冷却。
