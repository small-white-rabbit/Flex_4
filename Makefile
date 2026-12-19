ifeq ($(SIMULATOR),1)
	export ARCHS = arm64 x86_64
	export TARGET = simulator:clang::15.0
else
	# 1.7.31（审查 F3-3）：本地 `make package` 默认出 rootless 包（/var/jb）。要装到 roothide
	# 设备必须显式传 THEOS_PACKAGE_SCHEME=roothide（两个 CI 都显式传参，不受这里影响）。
	# 注意 control 里的 `Architecture: iphoneos-arm64` 只是占位符：Theos 打包时按 scheme
	# 覆盖成 iphoneos-arm64 / iphoneos-arm64e / iphoneos-arm，不要手改它来切换包格式
	# （见下方 before-package 核对）。
	THEOS_PACKAGE_SCHEME ?= rootless
	export THEOS_PACKAGE_SCHEME
	export ARCHS = arm64 arm64e
	export TARGET = iphone:latest:15.0
endif

# FLEX 子模块的本地改动（元素详情页批量选取条目）无法推到上游 FLEXTool/FLEX，
# 子模块指针固定在上游可拉取的 dac6130，构建时用 patch 补回来。
# --check 保证幂等：已应用过就跳过。
FLEX_LOCAL_PATCH := $(CURDIR)/tools/flex-batch-add.patch
ifneq ($(wildcard $(FLEX_LOCAL_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_LOCAL_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_LOCAL_PATCH) >/dev/null 2>&1 || true)
endif

# 快照页空窗口崩溃修复：view.window == nil 时不要 NSParameterAssert / push nil。
# 单独一个 patch，保证 CI 拉取干净子模块后也能带上这个修复。
FLEX_SNAPSHOT_FIX_PATCH := $(CURDIR)/tools/flex-snapshot-nil-fix.patch
ifneq ($(wildcard $(FLEX_SNAPSHOT_FIX_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_SNAPSHOT_FIX_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_SNAPSHOT_FIX_PATCH) >/dev/null 2>&1 || true)
endif

# 层级树页：searchBar 原生 scope bar 会撑高导航栏，iOS 15 下表格前几行被压在
# scope bar 下面。改用 FLEX 自带 carousel（表头）承载 Full Hierarchy / Views at Tap，
# 并修正深层级缩进为负宽度时文字互相压住的问题。
FLEX_HIERARCHY_LAYOUT_PATCH := $(CURDIR)/tools/flex-hierarchy-layout.patch
ifneq ($(wildcard $(FLEX_HIERARCHY_LAYOUT_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_HIERARCHY_LAYOUT_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_HIERARCHY_LAYOUT_PATCH) >/dev/null 2>&1 || true)
endif

# 3D 层级页：超宽视图截图超过 Metal 纹理上限（16384px）导致 SceneKit 断言闪退，
# 截图倍率按最长边 4096px 收敛；同时把该页工具栏「…」菜单汉化。
FLEX_SNAPSHOT_TEXTURE_PATCH := $(CURDIR)/tools/flex-snapshot-texture-i18n.patch
ifneq ($(wildcard $(FLEX_SNAPSHOT_TEXTURE_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_SNAPSHOT_TEXTURE_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_SNAPSHOT_TEXTURE_PATCH) >/dev/null 2>&1 || true)
endif

# 全局广告探索入口：在 FLEX 底部工具栏 views 后插入「ads」按钮（第六个 item，
# 重新均分宽度），点击后桥接注入侧的 FLEXingGlobalAdScoutController。
FLEX_GLOBAL_AD_PATCH := $(CURDIR)/tools/flex-global-ad-scout.patch
ifneq ($(wildcard $(FLEX_GLOBAL_AD_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_GLOBAL_AD_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_GLOBAL_AD_PATCH) >/dev/null 2>&1 || true)
endif

# 多级页面手势：左缘右滑返回（对象浏览器原本的左右滑切类层级会抢走边缘手势）
# + 导航栏下滑直接关闭 FLEX 弹窗（sheet 有中/大两档时系统下滑只会先收窄）。
FLEX_SWIPE_BACK_PATCH := $(CURDIR)/tools/flex-swipe-back.patch
ifneq ($(wildcard $(FLEX_SWIPE_BACK_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_SWIPE_BACK_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_SWIPE_BACK_PATCH) >/dev/null 2>&1 || true)
endif

# 对象探索器列表里的 Value Preview 默认关闭：副标题预览会用 NSInvocation 真调用
# 被探索对象的 getter，宿主某个 getter 不返回（自旋/阻塞）就会把主线程永久挂住
# （威锋长列表滚动卡死，不闪退）。用户仍可在 Options 里手动打开。
FLEX_PREVIEW_SAFETY_PATCH := $(CURDIR)/tools/flex-preview-safety.patch
ifneq ($(wildcard $(FLEX_PREVIEW_SAFETY_PATCH)),)
$(shell git -C $(CURDIR)/libflex/FLEX apply --check $(FLEX_PREVIEW_SAFETY_PATCH) >/dev/null 2>&1 && git -C $(CURDIR)/libflex/FLEX apply $(FLEX_PREVIEW_SAFETY_PATCH) >/dev/null 2>&1 || true)
endif

# 只保留 plist 生成脚本：其余历史兼容脚本的效果已固化进源码，
# 构建期不再对 Tweak.xm / Shared 做文本注入（1.7.29 清理）。
ifneq ($(wildcard tools/flex4-autoflex-option-a.py),)
$(shell python3 tools/flex4-autoflex-option-a.py >/dev/null 2>&1 || true)
endif

INSTALL_TARGET_PROCESSES = SpringBoard
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FLEXing
$(TWEAK_NAME)_GENERATOR = internal
$(TWEAK_NAME)_FILES = Tweak.xm SpringBoard.xm Shared/FLEXingConfig.m \
	Shared/FLEXingAppConfig.m \
	Shared/FLEXingNavigationController.m \
	Shared/FLEXingPathSearch.m \
	Shared/FLEXingNoticePanel.m \
	Shared/FLEXingShareCenter.m \
	Shared/FLEXingAdMemory.m \
	Shared/FLEXingExternalAdLexicon.m \
	Shared/FLEXingRuleDisplayCell.m \
	Patches/FLEXingRuleModel.m \
	Patches/FLEXingTypeEncoding.m \
	Patches/FLEXingRuleStore.m \
	Patches/FLEXingUnitEngine.m \
	Patches/FLEXingViewEngine.m \
	Patches/FLEXingPlaceholderHealer.m \
	Patches/FLEXingFeedAdHider.m \
	Patches/FLEXingFeedAdDataFilter.m \
	Patches/FLEXingHookRegistry.m \
	Patches/FLEXingForwardEngine.m \
	Patches/FLEXingLaunchAdTerminator.m \
	Patches/FLEXingPageAdSlotTakeover.m \
	Patches/FLEXingAdDiagnostics.m \
	Patches/FLEXingRuleAudit.m \
	Patches/FLEXingPullPosterGuard.m \
	Patches/FLEXingLaunchGuard.m \
	Patches/FLEXingRuleInstaller.m \
	Patches/FLEXingLazyLoadController.m \
	Patches/FLEXingRuleBridge.m \
	Patches/FLEXingRuleEditorController.m \
	Patches/FLEXingMethodPickerController.m \
	Patches/FLEXingElementPriors.m \
	Patches/FLEXingOcclusionAnalyzer.m \
	Patches/FLEXingElementScorer.m \
	Patches/FLEXingAdEvidenceModel.m \
	Patches/FLEXingAdControlChainAnalyzer.m \
	Patches/FLEXingMethodAnalyzer.m \
	Patches/FLEXingAdSDKPresets.m \
	Patches/FLEXingSmartReport.m \
	Patches/FLEXingSmartCenterController.m \
	Patches/FLEXingGlobalClassPickerController.m \
	Patches/FLEXingGlobalAdScoutController.m \
	Patches/FLEXingAdControlHeuristics.m \
	Patches/FLEXingLaunchLifecycleAnalyzer.m \
	Patches/FLEXingFeedStructureAnalyzer.m \
	Patches/FLEXingAdCandidate.m \
	Patches/FLEXingAdVerification.m \
	Patches/FLEXingAdCaseStore.m \
	Patches/FLEXingNetworkAdBlocker.m \
	Patches/FLEXingAdConfigRewriter.m \
	Patches/FLEXingDataFlowAnalyzer.m \
	Patches/FLEXingHitStats.m \
	Patches/FLEXingHitReporter.m \
	Patches/FLEXingAICaptureIntent.m \
	Patches/FLEXingAIRuleSpec.m \
	Patches/FLEXingAIContextBuilder.m \
	Patches/FLEXingAIRuleValidator.m \
	Patches/FLEXingAITargetPickerController.m \
	Patches/FLEXingAICaptureViewController.m
$(TWEAK_NAME)_FRAMEWORKS = UIKit Foundation CoreFoundation WebKit
$(TWEAK_NAME)_CFLAGS += -fobjc-arc -w -IShared -IPatches
# Link against libsubstrate (provided by ellekit on roothide) for MSHookMessageEx
$(TWEAK_NAME)_LDFLAGS += -lsubstrate

include $(THEOS_MAKE_PATH)/tweak.mk

# ─── FLEXingManager.app（独立 App，SpringBoard 图标）────────────────────────
APPLICATION_NAME = FLEXingManager
FLEXingManager_FILES = \
	FLEXingManager/main.m \
	FLEXingManager/FLEXingAppDelegate.m \
	FLEXingManager/FLEXingCIContextGuard.m \
	FLEXingManager/FLEXingTabBarController.m \
	FLEXingManager/FLEXingHomeViewController.m \
	FLEXingManager/FLEXingAppIconLoader.m \
	FLEXingManager/FLEXingAppWheelView.m \
	FLEXingManager/FLEXingPatchListViewController.m \
	FLEXingManager/FLEXingDataViewController.m \
	FLEXingManager/FLEXingRuleExportViewController.m \
	FLEXingManager/FLEXingRuleExporter.m \
	FLEXingManager/FLEXingImportPreviewViewController.m \
	FLEXingManager/FLEXingSettingsViewController.m \
	FLEXingManager/FLEXingInjectionDiagnosticsViewController.m \
	FLEXingManager/FLEXingAppsViewController.m \
	FLEXingManager/FLEXingAppSettingsViewController.m \
	FLEXingManager/FLEXingRuleCleanupViewController.m \
	FLEXingManager/FLEXingUsageViewController.m \
	Shared/FLEXingConfig.m \
	Shared/FLEXingAppConfig.m \
	Shared/FLEXingNavigationController.m \
	Shared/FLEXingPathSearch.m \
	Shared/FLEXingAppEnumerator.m \
	Shared/FLEXingNoticePanel.m \
	Shared/FLEXingShareCenter.m \
	Shared/FLEXingShareInbox.m \
	Shared/FLEXingAdMemory.m \
	Shared/FLEXingExternalAdLexicon.m \
	Shared/FLEXingRuleDisplayCell.m \
	Patches/FLEXingRuleModel.m \
	Patches/FLEXingTypeEncoding.m \
	Patches/FLEXingRuleStore.m \
	Patches/FLEXingHitStats.m \
	Patches/FLEXingRuleAudit.m \
	Patches/FLEXingRuleEditorController.m \
	Patches/FLEXingMethodPickerController.m
# CoreImage：FLEXingCIContextGuard 需要 kCIContextUseSoftwareRenderer 常量与
# CIContext 类符号（分享面板「更多」闪退修复）。系统公共框架，全机型可用。
FLEXingManager_FRAMEWORKS = UIKit Foundation CoreFoundation CoreImage
# zlib：导出 gzip 压缩（.json.gz）与导入自动解压（FLEXingRuleExporter）。
FLEXingManager_LDFLAGS += -lz
FLEXingManager_CFLAGS += -DFLEXING_MANAGER_APP=1 -fobjc-arc -w -IShared -IPatches -IFLEXingManager
FLEXingManager_INSTALL_PATH = /Applications
FLEXingManager_RESOURCE_DIRS = FLEXingManager/Resources
# 独立 App 需要写 jbroot 下的共享规则/偏好文件；普通沙盒 App 会被拒绝。
# 以 platform-application + no-sandbox 签名，才能与注入侧读写同一份数据。
FLEXingManager_CODESIGN_FLAGS = -SFLEXingManager.entitlements
# P7（roothide 独立 App 路径一致性 & 启动崩溃修复）：
#   真机证实：FLEXingManager 若在编译期通过 clang module autolink 硬链
#   libroothide.dylib，会在启动瞬间闪退（崩溃日志 bug_type 309 / DYLD
#   Library missing）。其 install_name 为
#   @loader_path/.jbroot/usr/lib/libroothide.dylib，而独立 App 的沙盒容器内
#   并无此文件，dyld 找不到即 abort。注入侧 FLEXing.dylib 不崩，是因为
#   roothide loader 在宿主进程启动时预载了 libroothide——独立 App 没有这个预载。
#   修复：用 -DFLEXING_MANAGER_APP=1（见上行 CFLAGS）区分 App / tweak 编译：
#     · App 侧：Shared/FLEXingConfig.h 的 FLEXING_ROOT_PATH_NS 宏展开为运行时
#       FLEXingResolveRootPath，从 [NSBundle mainBundle] 上溯两级推算 jbroot，
#       dlopen 系统 <jbroot>/usr/lib/libroothide.dylib 调真 jbroot()，失败则回退
#       字符串拼接。不硬链 → 不崩；且与注入侧走同一个 jbroot → 读写同一份规则。
#     · tweak 侧：仍直接 #import <rootless.h>，编译期链接，宿主进程已有预载。
#   before-package 的 otool 校验保证 App 二进制不会再次硬链 libroothide（防回归）。

include $(THEOS_MAKE_PATH)/application.mk

before-stage::
	find . -name ".DS_Store" -delete

# 设置项已合并进 FLEXingManager.app，不再安装 PreferenceLoader 面板
# （FLEXingPrefs.bundle 与 /Library/PreferenceLoader/Preferences/FLEXingPrefs.plist）。

# ─── 分享扩展落位（FLEXingManager.app/PlugIns/FLEXingShare.appex）──────────────
# 不同 Theos 版本对 BUNDLE_EXTENSION 支持不一致：可能产出 FLEXingShare.bundle。
# 这里统一规范化：挪进 PlugIns、补 Info.plist、校验扩展声明、用扩展自己的
# entitlements 重签；任何一步缺失都直接让构建失败（否则装上去也没有分享入口，
# 用户只会看到「分享面板里没有 FLEXing」）。
before-package::
	@app="$$(find "$(THEOS_STAGING_DIR)" -maxdepth 6 -type d -name 'FLEXingManager.app' | head -n1)"; \
	if [ -z "$$app" ]; then echo "ERROR: 暂存目录里找不到 FLEXingManager.app"; exit 1; fi; \
	mkdir -p "$$app/PlugIns"; \
	if [ ! -d "$$app/PlugIns/FLEXingShare.appex" ]; then \
		src="$$(find "$(THEOS_STAGING_DIR)" -maxdepth 8 -type d -name 'FLEXingShare.bundle' | head -n1)"; \
		if [ -z "$$src" ]; then src="$$(find "$(THEOS_STAGING_DIR)" -maxdepth 8 -type d -name 'FLEXingShare.appex' | head -n1)"; fi; \
		if [ -n "$$src" ]; then mv "$$src" "$$app/PlugIns/FLEXingShare.appex" && echo "OK: $$src -> PlugIns/FLEXingShare.appex"; fi; \
	fi; \
	appex="$$app/PlugIns/FLEXingShare.appex"; \
	if [ ! -d "$$appex" ]; then echo "ERROR: FLEXingShare.appex 未生成（分享扩展会缺失）"; exit 1; fi; \
	if [ ! -f "$$appex/Info.plist" ]; then cp "$(CURDIR)/FLEXingShare/Resources/Info.plist" "$$appex/Info.plist" && echo "OK: 补入 FLEXingShare Info.plist"; fi; \
	version=$$(grep '^Version:' "$(CURDIR)/control" | awk '{print $$2}'); \
	python3 -c "import plistlib,sys; p=sys.argv[1]; v=sys.argv[2]; d=plistlib.load(open(p,'rb')); \
ext=d.get('NSExtension') or {}; \
assert ext.get('NSExtensionPointIdentifier')=='com.apple.share-services', 'NSExtensionPointIdentifier 必须是 com.apple.share-services'; \
assert d.get('CFBundlePackageType')=='XPC!', 'appex 的 CFBundlePackageType 必须是 XPC!'; \
assert ext.get('NSExtensionPrincipalClass'), '缺少 NSExtensionPrincipalClass'; \
d['CFBundleShortVersionString']=v; d['CFBundleVersion']=v; plistlib.dump(d,open(p,'wb')); \
print('OK: FLEXingShare.appex validated, version -> '+v)" "$$appex/Info.plist" "$$version"; \
	binary="$$appex/FLEXingShare"; \
	LDID_BIN="$$(command -v ldid 2>/dev/null || true)"; \
	if [ -z "$$LDID_BIN" ] && [ -x "$(THEOS)/toolchain/linux/iphone/bin/ldid" ]; then LDID_BIN="$(THEOS)/toolchain/linux/iphone/bin/ldid"; fi; \
	if [ -f "$$binary" ] && [ -f "$(CURDIR)/FLEXingShare.entitlements" ]; then \
		if [ -n "$$LDID_BIN" ]; then "$$LDID_BIN" -S"$(CURDIR)/FLEXingShare.entitlements" "$$binary" && echo "OK: FLEXingShare.appex entitlements applied"; \
		else echo "WARNING: 找不到 ldid，FLEXingShare.appex 未按专门 entitlements 签名"; fi; \
	else echo "ERROR: 分享扩展可执行文件缺失或有误"; exit 1; fi

before-package::
	@if [ -f "$(THEOS_STAGING_DIR)/DEBIAN/postinst" ]; then \
		chmod 0755 "$(THEOS_STAGING_DIR)/DEBIAN/postinst"; \
		echo "OK: DEBIAN/postinst chmod 0755"; \
	fi

# 防回归：独立 App 二进制绝不能硬链 libroothide（install_name 指向沙盒内不存在的
# @loader_path/.jbroot/...，会致 dyld 启动阶段 abort）。检出则构建失败。
before-package::
	@if otool -L "$(THEOS_STAGING_DIR)/Applications/FLEXingManager.app/FLEXingManager" 2>/dev/null | grep -q 'libroothide'; then \
		echo "ERROR: FLEXingManager binary hard-links libroothide (would crash at launch on roothide)"; \
		exit 1; \
	fi

# 防回归（1.7.31，审查 F3-3）：control 的 Architecture 是 Theos 占位符，打包时按
# scheme 改写。这里核对暂存区 control 与本次 scheme 一致，本地 make 出错格式的包时
# 至少能在构建日志里看到。只告警不失败：不同 Theos 分支生成 DEBIAN/control 的时机略有差异。
before-package::
	@ctrl="$(THEOS_STAGING_DIR)/DEBIAN/control"; \
	if [ -f "$$ctrl" ]; then \
		arch=$$(awk -F': *' '/^Architecture:/ {print $$2}' "$$ctrl"); \
		case "$(THEOS_PACKAGE_SCHEME)" in \
			roothide) want=iphoneos-arm64e ;; \
			"") want=iphoneos-arm ;; \
			*) want=iphoneos-arm64 ;; \
		esac; \
		if [ "$$arch" = "$$want" ]; then \
			echo "OK: scheme=$(THEOS_PACKAGE_SCHEME), DEBIAN/control Architecture=$$arch"; \
		else \
			echo "WARNING: DEBIAN/control Architecture='$$arch' but scheme=$(THEOS_PACKAGE_SCHEME) expects '$$want'"; \
		fi; \
	fi

# 版本号单一来源：control 的 Version 必须同步到 App 的 Info.plist，
# 否则「关于 → 版本」会停留在旧值。以后只改 control 一处即可。
before-package::
	@version=$$(grep '^Version:' "$(CURDIR)/control" | awk '{print $$2}'); \
	plist="$(THEOS_STAGING_DIR)/Applications/FLEXingManager.app/Info.plist"; \
	if [ -n "$$version" ] && [ -f "$$plist" ]; then \
		python3 -c "import plistlib,sys; d=plistlib.loads(open(sys.argv[1],'rb').read().lstrip(b'\xef\xbb\xbf')); d['CFBundleShortVersionString']=sys.argv[2]; d['CFBundleVersion']=sys.argv[2]; plistlib.dump(d,open(sys.argv[1],'wb'))" "$$plist" "$$version" \
			&& echo "OK: Info.plist version -> $$version"; \
	fi

# 版本号防漂移：README 顶部版本徽章是 shields.io 静态徽章，不会自动跟随 control，
# 忘了改就会一直显示旧版本（GitHub 首页看着像没发版）。只告警不失败。
before-package::
	@version=$$(grep '^Version:' "$(CURDIR)/control" | awk '{print $$2}'); \
	badge=$$(grep -o 'badge/version-[0-9A-Za-z._-]*' "$(CURDIR)/README.md" 2>/dev/null | head -1 | sed 's#badge/version-##'); \
	if [ -n "$$version" ] && [ -n "$$badge" ] && [ "$$badge" != "$$version" ]; then \
		echo "WARNING: README 版本徽章是 $$badge，但 control 是 $$version；请把 README 第 6 行改为 $$version"; \
	fi

# 兜底：若 roothide 修改版 Theos 没有把 CODESIGN_FLAGS 带进 App 的链接/签名步骤，
# App 会以普通沙盒身份运行，写 jbroot 下 Preferences 必然失败。打包前再签一次，
# 确保 platform-application / no-sandbox 一定写进二进制（CI 会用 ldid -e 校验）。
before-package::
	@binary="$(THEOS_STAGING_DIR)/Applications/FLEXingManager.app/FLEXingManager"; \
	if [ -f "$$binary" ] && [ -f "$(CURDIR)/FLEXingManager.entitlements" ]; then \
		LDID_BIN="$$(command -v ldid 2>/dev/null || true)"; \
		if [ -z "$$LDID_BIN" ] && [ -x "$(THEOS)/toolchain/linux/iphone/bin/ldid" ]; then \
			LDID_BIN="$(THEOS)/toolchain/linux/iphone/bin/ldid"; \
		fi; \
		if [ -n "$$LDID_BIN" ]; then \
			"$$LDID_BIN" -S"$(CURDIR)/FLEXingManager.entitlements" "$$binary" \
				&& echo "OK: FLEXingManager entitlements applied"; \
		else \
			echo "WARNING: ldid not found; skip FLEXingManager entitlement signing"; \
		fi; \
	fi

# For printing variables from the makefile
print-%  : ; @echo $* = $($*)

SUBPROJECTS += libflex
# 分享扩展（appex）必须在 FLEXingManager.app 之后落位，才能被放进它的 PlugIns。
SUBPROJECTS += FLEXingShare
include $(THEOS_MAKE_PATH)/aggregate.mk
