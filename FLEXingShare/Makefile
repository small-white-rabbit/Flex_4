# ─── FLEXingShare.appex（系统分享扩展）────────────────────────────────────────
# 作为 FLEXingManager.app 的子项目编译，安装进 App 的 PlugIns 目录。
# 注意：
#   · 必须用 -DFLEXING_MANAGER_APP=1 编译 —— 扩展也在 App 沙盒内，
#     硬链 libroothide.dylib 会和 P7 一样在启动瞬间 abort；
#   · 签名用 FLEXingShare.entitlements（platform-application + no-sandbox），
#     否则写不进 jbroot 下的分享收件箱。

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = FLEXingShare
FLEXingShare_FILES = FLEXingShareViewController.m \
	../Shared/FLEXingConfig.m \
	../Shared/FLEXingShareInbox.m
FLEXingShare_FRAMEWORKS = UIKit Foundation CoreFoundation
FLEXingShare_CFLAGS += -DFLEXING_MANAGER_APP=1 -fobjc-arc -w -I../Shared
FLEXingShare_CODESIGN_FLAGS = -S$(CURDIR)/../FLEXingShare.entitlements
FLEXingShare_INSTALL_PATH = /Applications/FLEXingManager.app/PlugIns
FLEXingShare_RESOURCE_DIRS = Resources
# 若 Theos 版本支持 BUNDLE_EXTENSION，直接产出 .appex；不支持的版本由根
# Makefile 的 before-package 兜底改名（两种都能落地，避免依赖特定 Theos 版本）。
BUNDLE_EXTENSION = appex

include $(THEOS_MAKE_PATH)/bundle.mk
