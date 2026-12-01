ifeq ($(SIMULATOR),1)
	export ARCHS = arm64 x86_64
	export TARGET = simulator:clang::15.0
else
	THEOS_PACKAGE_SCHEME ?= rootless
	export THEOS_PACKAGE_SCHEME
	export ARCHS = arm64 arm64e
	export TARGET = iphone:latest:15.0
endif

ifneq ($(wildcard tools/flex4-app-injection-fix.py),)
$(shell python3 tools/flex4-app-injection-fix.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/flex4-autoflex-option-a.py),)
$(shell python3 tools/flex4-autoflex-option-a.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/add-setter-value-search.py),)
$(shell python3 tools/add-setter-value-search.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/flex4-global-autoshow-default.py),)
$(shell python3 tools/flex4-global-autoshow-default.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/flex4-beta-polish.py),)
$(shell python3 tools/flex4-beta-polish.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/flex4-force-open-apps.py),)
$(shell python3 tools/flex4-force-open-apps.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/fix-force-open-reload.py),)
$(shell python3 tools/fix-force-open-reload.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/fix-force-open-duplicate-block.py),)
$(shell python3 tools/fix-force-open-duplicate-block.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/flex4-force-open-logs.py),)
$(shell python3 tools/flex4-force-open-logs.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/fix-force-open-logs-row-registration.py),)
$(shell python3 tools/fix-force-open-logs-row-registration.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/fix-force-open-logs-newline.py),)
$(shell python3 tools/fix-force-open-logs-newline.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/fix-force-open-logs-runtime.py),)
$(shell python3 tools/fix-force-open-logs-runtime.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/fix-force-open-logs-duplicate-block.py),)
$(shell python3 tools/fix-force-open-logs-duplicate-block.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/fix-force-open-early-constructor-log.py),)
$(shell python3 tools/fix-force-open-early-constructor-log.py >/dev/null 2>&1 || true)
endif

ifneq ($(wildcard tools/fix-override-message-newline.py),)
$(shell python3 tools/fix-override-message-newline.py >/dev/null 2>&1 || true)
endif

INSTALL_TARGET_PROCESSES = SpringBoard
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FLEXing
$(TWEAK_NAME)_GENERATOR = internal
$(TWEAK_NAME)_FILES = Tweak.xm SpringBoard.xm Shared/FLEXingConfig.m \
	Shared/FLEXingAppConfig.m \
	Patches/FLEXingRuleModel.m \
	Patches/FLEXingTypeEncoding.m \
	Patches/FLEXingRuleStore.m \
	Patches/FLEXingUnitEngine.m \
	Patches/FLEXingViewEngine.m \
	Patches/FLEXingLaunchGuard.m \
	Patches/FLEXingRuleInstaller.m \
	Patches/FLEXingLazyLoadController.m \
	Patches/FLEXingSubscriptionManager.m \
	Patches/FLEXingRuleBridge.m \
	Patches/FLEXingRuleEditorController.m \
	Patches/FLEXingMethodPickerController.m
$(TWEAK_NAME)_FRAMEWORKS = UIKit Foundation CoreFoundation
$(TWEAK_NAME)_CFLAGS += -fobjc-arc -w -IShared -IPatches
# Link against libsubstrate (provided by ellekit on roothide) for MSHookMessageEx
$(TWEAK_NAME)_LDFLAGS += -lsubstrate

include $(THEOS_MAKE_PATH)/tweak.mk

# ─── FLEXingManager.app（独立 App，SpringBoard 图标）────────────────────────
APPLICATION_NAME = FLEXingManager
FLEXingManager_FILES = \
	FLEXingManager/main.m \
	FLEXingManager/FLEXingAppDelegate.m \
	FLEXingManager/FLEXingRootViewController.m \
	FLEXingManager/FLEXingAppSettingsViewController.m \
	Shared/FLEXingConfig.m \
	Shared/FLEXingAppConfig.m \
	Patches/FLEXingRuleModel.m \
	Patches/FLEXingTypeEncoding.m \
	Patches/FLEXingRuleStore.m \
	Patches/FLEXingSubscriptionManager.m \
	Patches/FLEXingRuleEditorController.m \
	Patches/FLEXingMethodPickerController.m
FLEXingManager_FRAMEWORKS = UIKit Foundation CoreFoundation
FLEXingManager_CFLAGS += -DFLEXING_MANAGER_APP=1 -fobjc-arc -w -IShared -IPatches -IFLEXingManager
FLEXingManager_INSTALL_PATH = /Applications
FLEXingManager_RESOURCE_DIRS = FLEXingManager/Resources

include $(THEOS_MAKE_PATH)/application.mk

before-stage::
	find . -name ".DS_Store" -delete

# PreferenceLoader reads pane definitions from its own directory, so the entry
# plist cannot live inside the bundle and has to be staged explicitly.
after-stage::
	mkdir -p "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences"
	cp FLEXingPrefs/entry.plist "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/FLEXingPrefs.plist"

# For printing variables from the makefile
print-%  : ; @echo $* = $($*)

SUBPROJECTS += libflex FLEXingPrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
