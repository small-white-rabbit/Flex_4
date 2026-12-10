#!/usr/bin/env python3
"""Generate final deliverables: JSON rule pack + Markdown report."""
import os, re, json, collections, datetime

BASE = r"C:/Users/YH/Downloads/Flex_4/资料/_reverse"
OUT  = r"C:/Users/YH/Downloads/Flex_4/资料"
ARCHIVE = r"C:/Users/YH/Downloads/Flex_4/资料/_reverse/archive"
os.makedirs(OUT, exist_ok=True)
os.makedirs(ARCHIVE, exist_ok=True)
fr = json.load(open(os.path.join(BASE,"final_rules.json"),encoding="utf-8"))

# ---------------- SDK family classification ----------------
FAMILY_RULES = [
    ("腾讯广点通 GDT", r"^(GDT|Qad|QAD)"),
    ("字节穿山甲 CSJ/Pangle", r"^(CSJ|BU[A-Z]|ABU|Pangle|Gromore)"),
    ("百度联盟", r"^(BaiduMob|BD[A-Z]|BDNCS|BDSplash|BDReward|BDInter|BDNative|BDFull)"),
    ("京东", r"^(JD[A-Z]|JAD)"),
    ("快手联盟", r"^KS(Ad|Splash|Reward|Native|Inter|Feed)"),
    ("Sigmob", r"^(Sigmob|Wind)"),
    ("Inmobi", r"^(Inmobi|IM[A-Z])"),
    ("Mintegral", r"^(MTG|Mintegral)"),
    ("Unity/Vungle/AppLovin", r"^(UnityAds|Vungle|AppLovin|AL[A-Z])"),
    ("爱奇艺/阿里/恒雅", r"^(AQY|ALI|HY)"),
    ("WH 聚合/其他 adapter", r"^(WH|QS|GM|NAD|NML|MS[A-Z]|SS[A-Z])"),
    ("App 自研广告类", r".*(Ad|Ads|Splash|Banner|Reward|Inter|Native|Feed|Draw|FullVideo|Express|Advertise|Flotage|Incentive).*"),
]
def family_of(cls):
    for name,pat in FAMILY_RULES:
        flags = 0 if name not in ("App 自研广告类",) else re.I
        if re.search(pat, cls, flags): return name
    return "其他"

# obvious non-class junk (type-encoding fragments, plain property words) to drop
JUNK = re.compile(r"^(button|buttons|hash|superclass|description|debugDescription|view|title|id|url|image|label|text|color|delegate|frame|bounds|hidden|alpha|tag|layer|data|name|value|key|count|index|time|date|error|result|object|string|array|dict|number|bool|int|float|double|long|void|null|nil|self|super|class)$", re.I)
def clean_classes(entries):
    return [e for e in entries if not JUNK.match(e["class"]) and re.match(r"^[A-Z]", e["class"])]

# ---------------- JSON rule pack ----------------
pack = {
    "schema": "flexing-external-ad-rules",
    "version": 1,
    "generated": datetime.datetime.now().isoformat(timespec="seconds"),
    "source": {
        "packages": [
            {"id":"byg.iosios.net.hongguofn.helper","version":"2.2.6","arch":"arm64","name":"红果净化","kind":"native-settings-purify"},
            {"id":"byg.iosios.net.advertisement","version":"3.0","arch":"arm64","name":"广告终结者-Rootless","kind":"per-app-hook-collection"},
            {"id":"byg.iosios.net.advertisement.hide","version":"2.3.1","arch":"arm64e","name":"广告终结者-RootHide","kind":"per-app-hook-collection"},
        ],
        "method": "static analysis of FAT Mach-O dylibs: __cstring/__objc_classname/__objc_methname sections + filter plists; no runtime execution",
        "caveat": "These are heuristic blocklists/selector sets extracted from compiled binaries. Not all are verified ad classes; some are SDK infrastructure. Validate against FLEXingAdDimensionEvidence before promoting to default rules."
    },
    "summary": fr["summary"],
    "globalClassBlocklist": [
        {"className": e["class"], "family": family_of(e["class"]),
         "dylibCount": e["dylib_count"], "apps": e["apps"]}
        for e in clean_classes(fr["global_ad_classes"])
    ],
    "globalSelectorBlocklist": [
        {"selector": e["selector"], "dylibCount": e["dylib_count"], "apps": e["apps"]}
        for e in fr["global_hook_selectors"]
    ],
    "classFamilySummary": None,
    "perAppRules": [
        {
            "name": e["name"],
            "bundleIdentifiers": e["bundles"],
            "adClasses": e["ad_classes"],
            "hookSelectors": e["hook_selectors"],
            "chineseStrings": e["chinese"],
            "urls": e["urls"],
        }
        for e in fr["per_dylib"]
    ],
}
fam=collections.Counter(e["family"] for e in pack["globalClassBlocklist"])
pack["classFamilySummary"]=dict(fam.most_common())
pack["summary"]["global_ad_classes_cleaned"]=len(pack["globalClassBlocklist"])
json.dump(pack, open(os.path.join(ARCHIVE,"FLEXing_ExternalAdRules.json"),"w",encoding="utf-8"), ensure_ascii=False, indent=1)
print("wrote JSON rule pack, class families:",dict(fam))

# ---------------- Markdown report ----------------
L=[]
def w(s=""): L.append(s)
w("# 三方去广告插件逆向规则提取报告")
w()
w("> 生成时间："+datetime.datetime.now().strftime("%Y-%m-%d %H:%M")+"  ")
w("> 用途：为 Flex_4 全局广告探索（ads / FLEXingGlobalAdScout）补充**类名证据词库**与 **hook selector 词库**。  ")
w("> 方法：静态解析 FAT Mach-O（`__cstring` / `__objc_classname` / `__objc_methname`）与过滤 plist，未运行任何插件代码。")
w()
w("---")
w()
w("## 一、样本与来源")
w()
w("| 包名 | 版本 | 架构 | 名称 | 形态 | dylib 数 |")
w("|---|---|---|---|---|---|")
w("| byg.iosios.net.hongguofn.helper | 2.2.6 | arm64 | 红果净化 | 单 dylib + 原生设置（8.3 MB） | 1 |")
w("| byg.iosios.net.advertisement | 3.0 | arm64 | 广告终结者 Rootless | 按 App 的 dylib 集合 | 209 |")
w("| byg.iosios.net.advertisement.hide | 2.3.1 | arm64e | 广告终结者 RootHide | 按 App 的 dylib 集合 | 128 |")
w()
s=fr["summary"]
w(f"- 去重后 **{s['dylibs_total']} 个 dylib**，覆盖 **{s['unique_bundles']} 个 Bundle ID**。")
w(f"- 汇总 **{len(pack['globalClassBlocklist'])} 个广告相关类名**（清洗后；原始提取 {s['global_ad_classes']} 个）、**{s['global_hook_selectors']} 个 hook selector**。")
w("- 每个 dylib 通过同名 `.plist` 的 `Filter.Bundles` 注入对应 App；小体积 dylib 共享同一套广告 SDK 类名清单，靠 plist 区分目标 App。")
w()
w("### 工作机制（逆向结论）")
w()
w("1. **广告 SDK 类名黑名单**：`__cstring` 里硬编码 GDT/CSJ/BU/ABU/WH/JAD 等 SDK 及各 App 自研广告类名，配合 `NSClassFromString` / `objc_getClass` 做命中。")
w("2. **方法级 hook**：对开屏/激励/插屏/信息流广告的展示与跳过方法下钩子（见第四节 selector 词库），典型：`loadAd:` `showAd:` `setAdModel:` `setSplashView:` `skipAdButtonClick:`。")
w("3. **视图隐藏**：命中广告视图后 `hidden` / `removeFromSuperview`，行高问题在本样本中普遍未处理（正是我们 F6 占位自愈能补的点）。")
w("4. **红果净化**不同：走原生设置开关（`HGPurify.*` NSUserDefaults）+ 倍速控制 + 界面元素移除，不做通用类名黑名单。")
w()
w("---")
w()
w("## 二、全局广告类名词库（按 SDK 家族）")
w()
w("> 这些类名可直接作为 `FLEXingAdDimensionEvidence` 的**类名硬证据**候选、探索页 ad-looking 种子、数据层 `FLEXingDFNameAnswers` 词表补充。")
w()
for famname,_ in FAMILY_RULES:
    items=[e for e in pack["globalClassBlocklist"] if e["family"]==famname]
    other=[e for e in pack["globalClassBlocklist"] if e["family"]==famname and e["family"]=="其他"]
    if not items: continue
    w(f"### {famname}（{len(items)} 类）")
    w()
    names=", ".join(f"`{e['className']}`" for e in items[:120])
    w(names)
    if len(items)>120: w(f"\n_（其余 {len(items)-120} 个见 JSON 包 `globalClassBlocklist`）_")
    w()
w("---")
w()
w("## 三、按 App 的规则清单")
w()
w("> 每个 App 对应的广告类名与 hook selector。Bundle ID 可直接用于 `FLEXingRuleModel.bundleIdentifier`。")
w()
apps_entries=[e for e in fr["per_dylib"] if e["bundles"] and (e["ad_classes"] or e["hook_selectors"])]
apps_entries.sort(key=lambda x:(x["bundles"][0] if x["bundles"] else ""))
w(f"共 {len(apps_entries)} 个有效条目。")
w()
w("| App / dylib | Bundle ID | 广告类数 | Hook 数 |")
w("|---|---|---|---|")
for e in apps_entries:
    b=", ".join(f"`{x}`" for x in e["bundles"][:3])
    w(f"| {e['name']} | {b} | {len(e['ad_classes'])} | {len(e['hook_selectors'])} |")
w()
w("---")
w()
w("## 四、Hook selector 词库（广告控制语义）")
w()
w("> 可作为 `InvokeAdFinish` / `ActivateControl` 的跳过 selector 候选，以及探索页「广告相关方法」判据。")
w()
sem=re.compile(r"(skip|close|dismiss|countdown|countDown|Finish|finish|hide|Hidden|remove|removeFrom|canShow|shouldShow|showAd|showSplash|playAd|reward|Reward|click|Click|tap|Tap|present|Present|setAd|setSplash|setSkip|loadAd|AdDetail|Advertise|splashViewDismiss)",re.I)
sel=[e for e in pack["globalSelectorBlocklist"] if sem.search(e["selector"])]
w(f"广告控制语义 selector 共 **{len(sel)}** 个，按出现频次：")
w()
for e in sel[:140]:
    w(f"- `{e['selector']}` — {e['dylibCount']} 个 dylib")
if len(sel)>140: w(f"\n_（其余 {len(sel)-140} 个见 JSON 包 `globalSelectorBlocklist`）_")
w()
w("---")
w()
w("## 五、红果净化（hongguofn）原生设置规则")
w()
w("该插件 8.3 MB，为「红果短剧」专用，采用原生设置面板 + 界面净化，非通用类名黑名单。核心配置键：")
w()
hg_keys=[
 "HGPurify.enabled","HGPurify.top.hidden","HGPurify.bottom.hidden","HGPurify.startupTab","HGPurify.startupTop",
 "HGPurify.defaultSpeed","HGPurify.leftLongPressSpeed","HGPurify.rightLongPressSpeed","HGPurify.lockResolution",
 "HGPurify.glass.tintStrength","HGPurify.glass.tintBrightness","HGPurify.glass.selectionBrightness",
 "HGPurify.glass.feedBackgroundEnabled","HGPurify.glass.customTabTextEnabled","HGPurify.glass.tabTitleSize",
 "HGPurify.glass.tabTextLightRGB","HGPurify.glass.tabTextDarkRGB","HGPurify.glass.tabTextSelectedRGB",
 "HGPurify.glass.feedBackgroundBlurStart","HGPurify.glass.feedBackgroundBlurEnd","HGPurify.glass.feedAppearance",
 "HGPurify.glass.tone","HGPurify.glass.clearTransparency","HGPurify.glass.standardTransparency",
 "HGPurify.glass.innerRefraction","HGPurify.glass.edgeRefraction","HGPurify.glass.backgroundBlur",
 "HGPurify.glass.legacyBlurStrength","HGPurify.glass.legacyTransparency","HGPurify.glass.legacySaturation",
 "HGPurify.glass.selectionStrength","HGPurify.glass.selectionTint","HGPurify.glass.selectionOpacity",
 "HGPurify.glass.selectionBlurStrength","HGPurify.homeGlassMaterial.changed","HGPurify.homeGlassSelection.changed",
]
for k in hg_keys: w(f"- `{k}`")
w()
w("原生类（hook/视图）：")
w()
hg_cls=["HGConfigFileOperation","HGIncentiveFlow","FNWeakPlaybackOwner","HGInlineSpeedSlider","HGSpeedControls",
 "FNGlassSettingsCard","FNGlassPreviewView","FNGlassColorRow","HGManualSpeedState","HGPlaybackRefreshState",
 "FNBackdropActionDelegate","FNLegacyGlassView","FNLegacyLensGestureHandler","FNNativeHomeTabBar","FNNativeTabBarBridge",
 "HGFeedPureBlurView","HGFeedFrostState","HGWechatRewardSaver","HGAboutFooterLink"]
w(", ".join(f"`{c}`" for c in hg_cls))
w()
w("界面文案（功能项，印证「移除类」规则）：")
w()
for s in ["移除我的页面无用视图","关闭菜单","移除底部打车","移除右上角通知图层反馈","退出程序","移除底部附近",
 "主视图","移除首页搜索无用视图","顶层视图","移除底部消息","深色模式","移除扫一扫按钮"]:
    w(f"- {s}")
w()
w("> 迁移价值：`HGIncentiveFlow`、`HGWechatRewardSaver`、`HGFeedPureBlurView` 等自研广告/激励类名，可补充短剧类 App 的广告族种子；`HGPurify.*` 开关思路可作为「原生净化开关」参考，但我们不做 UI 皮肤类功能。")
w()
w("---")
w()
w("## 六、迁移到全局广告探索 ads 的建议")
w()
w("按我们既有的**证据口径**与**铁律**，建议如下落地（务必分级，不要直接全量默认启用）：")
w()
w("1. **类名硬证据词库**（高价值、低风险）")
w("   - 把第二节 SDK 家族类名（尤其 GDT/CSJ/BU/ABU/WH/JAD）并入 `FLEXingAdDimensionEvidence` 的类名判据与探索页 ad-looking 种子。")
w("   - SDK 前缀类属于「类名硬证据」，走 `FLEXingDFNameAnswers` NSCache 永久口径（不随 App 清），命中即提升 `totalScore`。")
w("2. **自研广告类种子**（中风险）")
w("   - 第三节里**非 SDK 前缀**、含 `AdView/Splash/Banner/Reward/Flotage` 的 App 自研类（如 `QMAd.YYSplashView`、`HCADManager.HCPullPosterADView`、`TBCLaunchADViewController`）作为**候选种子**，须经 14 维评分与人工确认后再入 `FLEXingAdMemory`。")
w("   - 遵循铁律：白名单优先、父层命中否决；**规则安装绝不写记忆**。")
w("3. **跳过 selector 词库**（高价值、需运行时校验）")
w("   - 第四节的 `skip*/close*/setAutoSkipTime:/FinishCountdown` 类 selector 作为 `InvokeAdFinish` / `ActivateControl` 候选，运行时必须 ABI 校验 + 高风险确认，符合 AI 规则默认禁用策略。")
w("4. **不采纳项 / 警惕项**")
w("   - **绝不做**整页广告页跳过：样本里的开屏页隐藏思路，等价于我们已彻底下线的 `FLEXingPageSlotHealer`（猜测式翻页，触发 watchdog 崩溃）。")
w("   - 视图层只 hidden 不收行高的做法，正好由我们 F6 占位自愈 + `feedAdDataFilter` 数据层剔除补足，不要照搬。")
w("   - URL/域名拦截：样本里几乎无有效广告域名规则（多为仓库/统计域名），`FLEXingNetworkAdBlocker` 维持现状即可。")
w("5. **落地路径**")
w("   - 先把 `FLEXing_ExternalAdRules.json` 作为离线词库，在探索页「类名判据」与评分维度中加只读引用；")
w("   - 通过 `FLEXingAdDiagnostics` 观察命中率（`answerTable.hitRatePercent` / `nameAnswerHitRatePercent`）后再决定是否提升权重。")
w()
w("---")
w()
w("## 附：机器可读规则包")
w()
w("- `FLEXing_ExternalAdRules.json` — 完整结构化数据：`globalClassBlocklist`（含家族/命中 dylib/App）、`globalSelectorBlocklist`、`perAppRules`、`classFamilySummary`。")
w("- 本文所有词表均可在该 JSON 中按字段精确检索。")
w()

mdpath=os.path.join(ARCHIVE,"三方去广告插件规则提取报告.md")
open(mdpath,"w",encoding="utf-8").write("\n".join(L))
print("wrote markdown:",mdpath,"lines",len(L))
