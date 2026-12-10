# ads 全局广告探索完善方案（基于三方插件规则 v2）

> 依据：`三方去广告插件规则完整提取报告_v2.md` / `FLEXing_ExternalAdRules_v2.json`（4208 条去重规则、827 个被 hook 的广告类、1031 个广告 selector、36 条数据层过滤）  
> 对照代码：`Patches/FLEXingFeedAdDataFilter.m`、`FLEXingAdSDKPresets.m`、`FLEXingAdControlHeuristics.m`、`FLEXingMethodAnalyzer.m`、`FLEXingUnitEngine.m`、`FLEXingAdEvidenceModel.h`、`FLEXingGlobalAdScoutController.m`  
> 原则：**效果和通用性优先**，安全靠「分档 + 自动降级」保证，而不是靠不做。实现层面仍遵守 MEMORY 里与崩溃直接相关的铁律（不在后台对全类表调 `class_getInstanceMethod`、动 UIKit 走唯一入口、门禁五条路径同源、规则 schema 不改）。

---

## 一、先看量化缺口（用外部规则当"考卷"给现有判据打分）

把插件里**确认是广告、且真被 hook 过**的类/方法，逐个喂给 ads 现有的判定函数（Python 等价复刻），结果：

| 判定点 | 现状命中 | 改进后 | 新增误判（740 个"界面净化"类做对照）|
|---|---|---|---|
| 数据层类名判据 `FLEXingDFClassNameLooksLikeAd`（全部 827 个广告类）| 453（55%）| **616（74%）** | 0 |
| 　其中 App 自研广告类（538 个）| 270（50%）| **408（76%）** | 0 |
| SDK 分组前缀 `FLEXingSDKGroups`（338 个三方 SDK 类）| 201（59%）| **310（92%）** | 0 |
| 控制点 selector 词表 `selectorLooksLikeAdControl:`（按出现次数，1803 次）| 764（42%）| **1064（59%）** | — |

最大的几个漏点：

- **`isAdValid` 一个方法被 hook 了 195 次**（GDT / CSJ / BU / WH 聚合的 adapter 全靠它判广告是否可展示，插件统一返回 NO），现有 selector 词表**完全没覆盖**。
- **`TTAdManager`、`BBAdCardModel`、`CLLAdSdkBase`、`IGStoryAdsManager`、`XYFeedAdsCellViewModel`** 这类「大写前缀 + Ad/Ads」的类，数据层判据全部漏判（原因见 P0-1）。
- SDK 分组缺 **腾讯 QAD/Qad、京东 JAD、Sigmob 的 Wind\*、阿里 Tanx、聚合 WH/MS/ADJg/BeiZi/NAD/QS、GroMore 的 GM\***；百度只认 `BaiduMob`/`BDM`，漏了 `BDNC*Advertise*` 和 `BD*Adapter`。
- 反过来，**`KS` 前缀太宽**：外部规则里 `KSCrashOriginSystem`、`KSChildrenLockConfiguration`、`KSUnreadNumberView`、`KSUserVip` 都会被当成快手广告 SDK（KSCrash 是常见崩溃库）。

---

## 二、改进项（按优先级）

### P0｜小改动、大收益、零新增误判

#### P0-1 修数据层「AD 整词」边界判断（`FLEXingFeedAdDataFilter.m` · `FLEXingDFHasAdWord`）

现状：`A` 前一个字符必须是小写/数字/`_`/`.`/开头，所以 `TTAdManager` 里 `TAd` 的 `T` 是大写 → 不算边界 → 漏判。驼峰里「大写 + `Ad` + 小写 d」恰恰是新词起点。

改法（3 处，均为纯字符判断，不碰 runtime）：

```c
// beforeOK 增加：前一个是大写、且本词是 "Ad"（d 小写）→ 新词起点（TTAd / BBAd / CLLAd）
BOOL beforeOK = (prev == '\0' || prev == '.' || prev == '_' ||
                 (prev >= 'a' && prev <= 'z') || (prev >= '0' && prev <= '9') ||
                 ((prev >= 'A' && prev <= 'Z') && name[i + 1] == 'd'));
```

```c
// 新增复数 "Ads" 整词：前面任意字母/边界，后面大写/数字/边界（IGStoryAdsManager / XYFeedAdsCellViewModel）
```

```c
// kFLEXingDFStrongHints 增加 "advert"（覆盖 Advert/Advertise/Advertisement，无英文常用误伤词）
```

`Adapter` / `Address` / `Add` / `Adjust` 仍然因为「后一个字符是小写」而不命中，现有防误伤逻辑不变。

收益：数据层类名判据 453 → 616（+163 类），对照集 0 新增误判。这些答案走 `FLEXingDFNameAnswers` 进程内缓存，不涉及迁移。

#### P0-2 补全 / 收紧 SDK 分组前缀（`FLEXingAdSDKPresets.m` · `FLEXingSDKGroups`）

D11 的 SDK 指纹（`FLEXingAdClassFingerprints sdkNameForClassName:`）透传这张表，所以改一处，探索页评分、预设检测、AI 分析包一起受益。

| sdkKey | 动作 | 前缀 |
|---|---|---|
| gdt | 补 | `QAD` `Qad` `TGGDT`（腾讯视频 / QQ 内部 GDT 封装）|
| baidu | 补 | `BDNCAdvertise` `BDNCSplashAdvertise` `BDNCUIAdvertises` + 适配器精确名 `BDSplashAdapter` `BDNativeAdapter` `BDInterstitialAdapter` `BDRewardVideoAdapter` `BDFullVideoAdapter` `BDSplashAdLoader` `BDAdLoader` |
| jd（新）| 新增 | `JAD` + `JDSplashAdapter` `JDBannerAdapter` `JDInterstitialAdapter` `JDExpressFeedAdapter` |
| sigmob | 补 | `WindAd` `WindSplash` `WindReward` `WindInterstitial` `WindNative` `SMAd`（**不要用裸 `Wind`**，会命中 `Window*`）|
| tanx（新）| 新增 | `Tanx` `ALISplashAdapter` `ALIInterstitialAdapter` |
| gromore | 补 | `GMSplash` `GMNativeExpress` `GMReward` `GMInterstitial`（不要用裸 `GM`）|
| 聚合（新，可拆多组）| 新增 | `WHAD` `WHAd` `WH_BUAD` `WH_GM` `WH_HYAD` `WHBase` `WHTanx` · `MSAd` `MSSplash` `MSBD` `MSBU` · `ADJg` · `BeiZi` · `NADNative` `NADLaunch` `NADSplash` · `QSSplashAdapter` `QSFullVideoAdapter` `QSInterstitialAdapter` `QSRewardVideoAdapter` `QSNativeInterstitialAdapter` |
| ks | **收紧** | `KS` → `KSAd` `KSSplash` `KSFeedAd` `KSInterstitial` `KSRewardedVideo` `KSRewardVideo` `KSNativeExpress` `KSFullscreen` `KSDrawAd`（避开 KSCrash）|

收益：SDK 类覆盖 201 → 310 / 338，对照集 0 新增误判，且去掉了 KS 前缀的已知误判。

#### P0-3 一键预设补「外部已验证」条目（`FLEXingAdSDKPresets.m` · `allPresets`）

只收 0~2 个简单参数（符合文件头约束），每条标注「外部插件验证 N 次」：

| SDK | 类 | selector | 处理 | 外部验证 |
|---|---|---|---|---|
| gdt | `GDTSplashAd` `GDTRewardVideoAd` `GDTUnifiedInterstitialAd` `GDTNativeExpressAdView` 及 `*Adapter/*Mediator/*Imp` | `isAdValid` | 返回 NO | 4~10 次/类 |
| gdt | `GDTRewardVideoAd` `GDTSplashAd` `GDTUnifiedNativeAdImp` | `loadAd` | Skip | 3~4 |
| pangle | `CSJSplashAd` `CSJNativeAd` `CSJNativeExpressAdManager` `CSJNativeExpressBannerView` `CSJNativeExpressRewardedVideoAd` | `loadAdData` | Skip | 3 |
| pangle | `CSJSplashView` `BUSplashAdView` `BUNativeExpressSplashView` `CSJNativeExpress*VideoAd` | `isAdValid` | 返回 NO | 2~3 |
| pangle | `CSJAdSlot` | `setAdType:` | Skip | 8 |
| 聚合 | `WH*Adapter` / `WHBaseAd` | `isAdValid` / `adValid` | 返回 NO | 合计 190+ |

`isAdValid` 这类「无参 BOOL 判定」是外部插件里最常用、也是风险最低的 SDK 控制点，适合进预设；仍按现有流程走类型编码校验。

---

### P1｜判据扩展（中等改动）

#### P1-1 控制点 selector 词表补「判定类 / 计时类」（`FLEXingAdControlHeuristics.m`）

`selectorLooksLikeAdControl:` 的 hints 增加：

```
isadvalid advalid adtimeout loadtimeout refreshtimer ontimer
skipad closead skipaction setadmodel setadmanager setadinfo setsplash
canshowad needshowad isadshowing isnoad hasad
```

覆盖 764 → 1064 次。`FLEXingSuggestionSelectorUnsafe` 的黑名单（`init` / `shared` / `default` / `setDelegate` / `layoutSubviews`…）**保持不变**：外部插件里 `init`→nil 用了 209 次、`sharedInstance`→nil 用了 20 次，这些是"整类禁用"，崩溃面大，ads 不跟。

`FLEXingMethodAnalyzer.m` 的 `FLEXingSelectorIsAdMarkerGetter` 已有 `isad / ispromoted / issponsored` 等；建议**另起一类**「广告有效性判定」收 `isadvalid / advalid / isadshowing / canshowad / needshowad / shouldshowad`。它们与 marker getter 都是"返回 NO"，但语义不同（"这条广告无效" vs "这条不是广告"），说明文案分开。

#### P1-2 数据层：补「广告标记 getter」证据（`FLEXingFeedAdDataFilter.m` · `FLEXingDFItemLooksLikeAd`）

外部插件 36 条数据层过滤里，相当一部分**条目类本身不像广告**，只能看字段：

| App | 出口 | 判据 |
|---|---|---|
| Instagram | `IG*FeedViewController / IGMainFeedListAdapterDataSource -objectsForListAdapter:` | `IGFeedItem.isSponsored` |
| Twitter | `TFNItemsDataViewControllerBackingStore -_fillDataViewItems:items:forItems:` | `TFNTwitterStatus.isPromoted` / `promoted_id` |
| 今日头条 | `ExploreFetchListManager -items` 等 | `ExploreOrderedData._label == "广告"` |
| IT之家 | `RMNewsHomeFlowViewModel -dataSource` | `isAdvertise` |
| 豆瓣 | `DOUFrodoDoulistArray -objectArray` | `adInfo` |

Instagram 用的正是 ads 已接管的 `objectsForListAdapter:`，但 `IGFeedItem` 类名不像广告 → 现在一条都剔不掉。

改法：在白名单和类名判据之后，加第 3 步「严格 marker getter」：

1. 只认固定集合：`isSponsored` `isPromoted` `isAd` `isAdvertisement` `isAdvertise`；
2. 对**条目自身的具体类**（已初始化）查方法是否存在、0 参、返回类型 `B`/`c`，结果按类缓存（永久答案，进 `FLEXingDFNameAnswers` 同级的独立 NSCache）；
3. 有方法才逐条调用，YES 即剔除；`@try` 包住；
4. **marker 命中绝不调用 `FLEXingDFRemember`**：`IGFeedItem` 是通用条目类，写进记忆等于以后整列表都删。只有「类名硬证据」才写记忆，现有口径不变；
5. 诊断里单列 `markerDrops`，和 `nameDrops` / `memoryDrops` 分开统计。

#### P1-3 FilterAdItems 模板

`FLEXingUnitEngine.m` 的 `FLEXingAdFilterKeysForRule` 已支持 `key=value`（如 `_label=广告`）。空值默认键改为**可学习**，见第五节。另外：

- 规则编辑器 placeholder / 新建规则默认值，追加 `isSponsored,isPromoted,isAdvertise`；
- 探索页「数据层」新增「已知 App 模板」：按当前 bundle 从外部规则里取出口 + 判据（上表这类），生成 `FilterAdItems` 草稿规则，**默认禁用**，走现有的高风险确认与运行时校验。

#### P1-4 D11 方法级证据（`FLEXingAdEvidenceModel` · `sdkMethodEvidence`）

给候选视图算分时，对它的类和 ≤2 层父类，用 `class_copyMethodList`（具体类、主线程、按类缓存，符合 MEMORY §8 的安全口径）查是否实现了外部"已验证广告方法集"：

```
isAdValid adValid setAdModel: setAdSlot: setAdType: setAdManager: setNativeAd:
loadAdData loadAd showAd: skipAd closeAd setSplashView: setAdInfo:
```

- 类同时命中 SDK 前缀 → 设置 `sdkMethodEvidence = YES`（可豁免 D14 业务正向钳制，已有逻辑）；
- 只命中方法、不命中前缀 → 只给 D1 一个中等加分，不豁免钳制。

---

### P2｜外部情报库（新模块，结构性增强）

#### P2-1 `Shared/FLEXingExternalAdLexicon`（只读、编译期内嵌）

- 用 `tools/gen_external_ad_lexicon.py` 从 `FLEXing_ExternalAdRules_v2.json` 生成 `FLEXingExternalAdLexicon.inc`（C 字符串数组），**只取 `tags` 含「广告」的规则**，丢弃「会员/破解」「越狱检测」共 246 条。内嵌编译，注入进程不读盘，没有 rootless 路径问题。
- API（全部纯查表，按类名缓存）：
  - `FLEXingExternalLexiconIsKnownSDKClass(name)`：约 338 个 SDK 类精确名，比前缀更不会误判；
  - `FLEXingExternalLexiconAdClassesForBundle(bundleID)`：本 App 已知的广告类（185 个 App）；
  - `FLEXingExternalLexiconDataFilterTemplatesForBundle(bundleID)`：给 P1-3 用；
  - `FLEXingExternalLexiconPluginGate(bundleID)`：插件当初针对的版本（如 Instagram 277.0、B站 7.48.0），用于提示"外部规则可能过期"。
- 新 `.m` 同步 Makefile tweak 的 `_FILES`（Manager 侧如需展示也同步 `FLEXingManager_FILES`）。

#### P2-2 接入点

- **评分**：作为 `FLEXingAdClassFingerprintSource` 的新来源位（如 `External = 1 << 3`），进 D1/D11；默认查询子集不含它，保证现有判断零漂移，14 维新模型按 `All` 合并。
- **探索页**：顶部加一行「外部情报：本 App 已知广告类 N 个，当前在场 M 个」，点开列出在场类 + 外部处理方式，一键生成**禁用状态**的草稿规则。
- **记忆**：外部命中**不写** `FLEXingAdMemory`。用户在探索页确认后，才按「用户手动标记」口径写入。
- **诊断**：`FLEXingAdDiagnostics` 加 `externalLexicon` 模块（命中数、命中类前 20、未在场数），用于判断外部情报是否值得提高权重。
- **AI 分析包**：顶层加 `externalIntel`（当前 bundle 匹配到的外部规则摘要），给 AI 提供先验。

---

## 三、开屏广告：从「盖住它」改成「让它结束」

### 3.1 为什么一直是「广告没了、倒计时还在走」（对照代码）

开屏流程里，App 进首页靠的是**结束信号**，不是广告视图是否可见：

| App 等的信号 | 例子 | 隐藏/移除视图能否触发 |
|---|---|---|
| SDK 回调 delegate | `splashAdClosed:`、`splashAdDidClose:`、`splashAdFailToPresent:withError:` | 不能 |
| App 自己的倒计时定时器走完 | `onTimer` / `countdownTimerFired` → `enterMain` | 不能，定时器照走 |
| 展示接口的 completion / dismiss block | `showADViewInView:dismiss:` | 不能 |
| 超时兜底 | `setTimeout:` / `loadTimeout`（常见 3~5 秒） | 不能，只能等满 |

ads 现在的实现正好都落在「视图层」：

1. **判成功的标准错了**：`FLEXingScoutValidatePendingSkip` 只要锚点 hidden / alpha≈0 / 离开窗口 / 广告文案消失，就判「已跳过」并让 watcher 收尾。只要 ads 自己的 Hidden 规则、FeedAdHider 或 App 自身把容器藏了，watcher 就停了，而 App 还在等倒计时。
2. **关闭方法找错了对象**：`FLEXingScoutTryCloseAdObject` 只沿 **UIView 的 superview 链**找无参 `close/dismiss/skip`。但真正控制流程的通常是 VC、Manager、AppDelegate 这类**拥有者 / delegate**，它们不在视图链上。
3. **FinishCountdown 动作只是猜方法名**：`FLEXingViewEngine` 里只对视图自身试 4 个 selector（`finishCountdown/skipCountdown/closeAd/skipAd`），不碰定时器本身。
4. **点跳过按钮只是兜底**：按钮的 action 常常就是 App 的结束路径，所以点中了效果好；但只要识别不到，就只剩「盖住」。

外部插件的做法印证了这一点：810 条开屏规则里，判定层 104 条、请求层 124 条、对象创建 88 条、展示层 187 条，都在广告**出现之前**就处理掉了。真正需要收尾时（倒班、豆瓣、百度贴吧、微店），调用的都是 App **自己的结束路径**（`removeSplash`、`closeAd`、`dismiss`、`skipAdButtonClick:`），而不是隐藏视图。

### 3.2 新方案：四层逐层降级，每层都以「App 真的进了首页」为准

```
S0 预防层      广告还没拉 / 还没展示 → App 走自己的「无广告」分支，0 等待
S1 结束信号层  已在展示 → 替 SDK / App 发出「广告关闭了」的回调
S2 时间层      App 自己的倒计时 → 让它立刻走完（App 自己收尾）
S3 交互兜底    现有跳过按钮 / OCR / HID 点击链（保留）
```

#### S0 预防层（效果最好，外部插件的主力做法）

- 冷启动时，用 `objc_getClass` **按名字精确探测**本 App 在场的开屏 SDK 类和 App 开屏类（来源：SDK 预设 + 外部情报库的类名精确名单），不枚举全类表，符合 MEMORY §8。
- 对在场的类，做类型编码校验后装钩（全部是已有动作，规则 schema 不变）：

| 方法形态 | 动作 | 外部验证 |
|---|---|---|
| `isAdValid` / `isShowSplash` / `canShowSplashAd:` / `shouldShowSplashAtTime` / `isLaunchWithAD` / `needShowAd` | ReturnValue NO | 53+ 次 |
| `disableLaunchingAD:` / `isNeedSkipStartAd` / `isSplashShowClosed` / `isColdSplashFinished` | ReturnValue YES | 各 1~2 次，语义明确 |
| `loadAdData` / `loadAd` / `loadAndShowInWindow:` / `loadAdvertiseData*` | 拦截 + 失败回调（见下） | 30+ 次 |

- **关键改进：拦截 load 时立即回调 delegate 的失败方法**。只空实现 `loadAd` 的话，App 会一直等自己的超时（3~5 秒，看起来就是倒计时还在走）。改法：先取广告对象的 `delegate`（KVC，`@try`），用 `class_copyMethodList` 查它的**具体类**，匹配 `(splash|ad).*(fail|error)` 且参数全为对象（≤2 个）的方法，用 `(广告对象, NSError)` 调一次。App 收到「没有广告」就会立即进首页。这是按协议形态匹配，不依赖具体 App。
- 这些规则作为「开屏预设」生成：外部情报库里有记录的 App **默认启用**，其他 App 在探索页一键启用；每条都挂第六节的崩溃降级链。

#### S1 结束信号层（解决「倒计时还在走」的核心）

开屏被识别后（现有扫描已能识别窗口、容器、跳过按钮），不再隐藏，而是发出结束信号：

1. **找拥有者链**：广告视图 → `nextResponder` 上的 VC → VC 的 `presentingViewController`、所在 window 的 `rootViewController` → 这些对象的 `delegate` / `dataSource`（KVC 取值）→ `UIApplication.delegate`。只看活对象，主线程执行，深度 ≤6。
2. **找结束方法**：对每个拥有者的具体类做 `class_copyMethodList`，按优先级匹配：
   - SDK 协议回调形态：`(splash|launch|ad).*(did)?(close|dismiss|finish|skip|end)`，参数全为对象且 ≤2 个，用 `(广告对象, nil)` 调用；
   - App 结束方法：`removeSplash`、`closeAd`、`dismissSplash`、`skipAd*`、`enterMain*`、`finishLaunch*`、`launchAdDidFinish*`、`hideLaunch*` 等，无参或 1 个对象参数；
   - 现有 `FLEXingScoutCloseMethodNames` 里的成对语义名。
   - 保留禁用词（`will`/`should`/`can`/`layout`/`dealloc`），同一对象同一方法只调一次。
3. **dismiss block**：展示接口带 `dismiss:` / `completion:` block 参数的（如 DDMCLaunchAd `showADViewInView:dismiss:`），在 S0 拦截展示时**直接调用传进来的 block**（只调用，不改签名，符合 MEMORY §5）。

#### S2 时间层：让 App 自己的倒计时立刻走完

- 只在冷启动 10 秒窗口内（复用现有 `FLEXingScoutArmLaunchSkipHooks` 的武装/解除）记录 `NSTimer` 的创建：`scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:`、`timerWithTimeInterval:…` 和两个 block 版本。只登记「重复、间隔 ≤1.1 秒、target 类名带广告/开屏语义，或 target 在 S1 拥有者链里」的定时器（弱引用）。窗口结束立即解除钩子。
- 识别到开屏后，在一个 runloop 内对登记的定时器调 `-fire`，最多 15 次，每次后检查倒计时文字（D8 已有倒计时识别）。App 自己的 tick 走到 0 就会执行它的结束逻辑，进首页的路径完全是 App 原生的。
- 拿不到定时器时（GCD timer），回到 S1；对倒计时类 getter（`timeLeft` / `countdownTime` / `remainingTime` / `displayTime`）用 ReturnValue 0（外部插件 `displayTime`→0、`beizi_skipViewLeftTime:` 改参 0 是同一思路）。
- `FinishCountdown` 动作的实现同步升级为「S2 → S1」两步，旧规则直接受益，规则数据不变。

#### S3 交互兜底（保留现有通道，修判成功标准）

`FLEXingScoutValidatePendingSkip` 改成**三个条件同时满足**才算成功：

1. 广告锚点消失（现有判据）；
2. 之后 1.5 秒内不再看到倒计时文字递减，或开屏窗口（提升层级）已销毁 / hidden；
3. 主窗口成为 keyWindow，且顶层 VC 不再是开屏类。

另外，**ads 自己的 Hidden 规则造成的消失不算成功**：被规则隐藏的视图打标记，validate 时排除。条件不满足就继续走 S1/S2，而不是收尾。成功后 trace 记 `adskip.layer=S0/S1/S2/S3`，并写进本 App 的开屏案例（`FLEXingAdCaseStore` 已有 `strategyRank`），下次冷启动直接从生效层开始。

#### 开关口径

`AdSkipFallbackEnabled` 拆成「开屏处理」总开关：外部情报库有记录的 App 默认开，其余 App 仍默认关、在探索页一键开。三个入口保持不变。

---

## 四、整页广告位（翻页器里的整页广告）

MEMORY §6 记录的失败原因是「靠私有方法名猜」和「后台全类表扫描」导致的崩溃，并不说明整页广告不能通用处理。新方案只操作**已检测到的那一个活的翻页器**，判据基于对象，不基于命名：

1. **检测**：沿用 AI 分析包已有的 `fullPageAdSlots` 判据（近整屏 + ≥2 个等宽页 + 页内整页广告覆盖视图）。这部分是纯采集，已经稳定。
2. **UIPageViewController**：对它 `dataSource` 的**具体类** hook `pageViewController:viewControllerAfterViewController:` 和 `…Before…`。原实现返回的 VC 如果是广告页（view 子树含已确认广告类、SDK 类或外部情报类），就以它为参数再调一次原实现取下一页，最多连跳 2 次。不改 contentOffset，不碰 App 的记账。
3. **UICollectionView / 自定义分页列表**：取该列表的 `dataSource`，在它的具体类上用 `class_copyMethodList` 找「0 参、返回对象」的 getter，**只接受能证明身份的数组**：`count == numberOfItemsInSection`，且广告页对应位置的元素判为广告。证实后用 FeedAdDataFilter 现有的过滤 IMP 接管该 getter，再走唯一 UIKit 入口 `_requestInvalidate:` 触发 reload。数组身份对不上就放弃，不猜。
4. **无法证明数组身份时**：保留现有「整页广告位」诊断提示，引导生成 FilterAdItems 模板规则（第五节的学习机制会补上判据）。
5. 每个翻页器只接管一次，并挂第六节降级链：接管后 3 秒内出现白屏（页面无可见内容）就自动撤销并记录。

---

## 五、FilterAdItems 空值默认键：改为「学习型默认」

**口径**：规则**明确写了** `adFilterKeys` → 完全不动；**留空**的旧规则和新规则 → 进入学习模式。

1. **候选键池**（在原 7 个键基础上扩展）：
   - 布尔 / 存在类：`isAd isAdvertisement isAdv isAdvertising isAdvertise isAdvert is_ad isAD isSponsored isPromoted hasAd`
   - 对象类（非空即命中）：`adInfo adFlag adModel adData ad_info adInfoModel promoted_id promotedContent sponsorInfo`
   - 文案类（只接受精确值）：`label / _label / tag / tagName / typeName / badge ∈ {广告, 推广, 赞助, Sponsored, Promoted, Ad, AD}`（来自今日头条 `_label=广告`、`_title=广告推广` 等外部规则）
   - 枚举类：`adType` 保持原行为（非零命中）；新增的 `cardType / showType / itemType` 只接受 `=ad` / `=advert` 精确值。
2. **按条目类学习，分三种状态**：
   - **影子期**：新键先只统计、不剔除。同一条目类连续 3 次都能把数组里的条目分开（有命中也有未命中），且命中比例 ≤50%，才「转正」参与剔除；
   - **毒化**：任何键（包括原 7 个）在一次 ≥3 条的数组里命中 100%，或累计命中比例 >80%，就对该条目类停用。这也修正了旧行为：原来这种情况会把整个列表删空；
   - 原 7 个键首次就参与剔除（保持旧行为），只受毒化约束。
3. **落盘**：写本进程容器 `Library/Preferences/…flexing.adfilterkeys.plist`，按 `bundle → 条目类 → {键: 状态, 命中, 样本}` 记录；Manager 按 `MCMMetadataIdentifier` 读写（与 admemory 同口径）。**不写 FLEXingAdMemory**。
4. **可见、可固化**：诊断页新增 `filterKeyLearning`；规则编辑器显示「学到的键」，一键写入该规则的 `adFilterKeys`（字段本来就有，规则 schema 不变）。写入后规则变为「明确」，不再学习。
5. **性能**：KVC 失败结论按类缓存（现有 `FLEXingKVCFailureLoggedClasses`），学习表按类名查一次字典，数组遍历上限沿用现有预算。

---

## 六、原「明确不做」项的新口径：强力档 + 自动降级

一切以效果和通用性优先。危险手段不禁用，改为**分档 + 自动降级**：

| 手段 | 新口径 |
|---|---|
| `init` / `alloc` / `sharedInstance` 返回 nil（外部 250+ 次）| 列为**强力档**：只对外部情报库或用户确认过的**精确类名**生效，不对猜测出的类生效。由 `FLEXingLaunchGuard` 监护：装上后若下次冷启动异常退出，自动停用该条并降一档，探索页标「已自动降级」 |
| 开屏 / 整页跳过 | 见第三、四节 |
| 只隐藏不收行高 | 不单独使用，与 F6、数据层组合（已有机制） |
| 宽前缀 `KS` / `Wind` / `GM` / `BU` | 改为精确前缀（P0-2）：目的是判得准，不是少做 |
| FilterAdItems 空值默认键 | 见第五节学习型默认 |
| 会员 / 破解 / 越狱检测规则 | 与广告探索无关，生成器继续过滤；如需另做功能可单独评估 |
| 外部情报 / marker 命中写记忆 | 仍不写：写了会把通用条目类整族固化，反而降低效果 |

降级链统一复用 `FLEXingAdVerification downgradeActionForRank:` + `FLEXingAdCaseStore`：每次启用记下档位，验证 `Fail` / `Crashed` 自动退一档，`Pass` 记成案例，下次直接复用。

---

## 七、落地顺序与验证

| 批次 | 内容 | 工作量 | 验证 |
|---|---|---|---|
| 1 | P0-1 / P0-2：AD 整词边界、SDK 前缀 | 半天 | Python 回归：827 个广告类覆盖 ≥616、740 个净化类新增误判 0；设备看 `nameAnswerHitRatePercent` |
| 2 | **开屏 S3 判成功标准 + S1 结束信号层** | 1~2 天 | 选 3 个「广告没了倒计时还在走」的 App，trace 看 `adskip.layer`；指标：冷启动到首页可交互的耗时 |
| 3 | 开屏 S2 时间层 + FinishCountdown 升级 | 1 天 | 同上，记录 fire 次数与倒计时归零耗时 |
| 4 | 开屏 S0 预防层 + 失败回调 + 开屏预设 | 1~2 天 | 从外部情报库有记录的 App 抽 10 个；看首页出现时间、崩溃降级是否触发 |
| 5 | P0-3 / P1-1 / P1-2：isAdValid 预设、词表、marker 判据 | 1 天 | Instagram `markerDrops>0`、无空白行、IGListKit 无断言 |
| 6 | 第五节 FilterAdItems 学习型默认 | 1 天 | 诊断看 `filterKeyLearning`；任何列表都不出现整屏删空 |
| 7 | 第四节整页广告位接管 | 2 天 | UC 等有整页广告的 App；3 秒白屏自动撤销是否可靠 |
| 8 | P2 外部情报库 + 第六节强力档 / 降级链 | 2~3 天 | 强力档故意制造一次崩溃，确认下次启动自动降级 |

开屏放在第 2~4 批，并从 S3 / S1 开始：这两层改动最小，最直接解决「广告没了、倒计时还在走」。每批都可单独回退；所有新钩子都要过准入门禁（五条路径同源），由 `_teardownAllModules` 统一卸载（MEMORY §10）。
