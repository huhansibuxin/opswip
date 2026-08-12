export TARGET = iphone:clang:latest:15.0
export ARCHS = arm64e
INSTALL_TARGET_PROCESSES = SpringBoard
export _THEOS_PLATFORM_DPKG_DEB_COMPRESSION = gzip
export THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

# ---- Tweak: 禁用浮窗手势 ----
TWEAK_NAME = TrollGestureKiller
TrollGestureKiller_FILES = Tweak.xm
TrollGestureKiller_CFLAGS = -fobjc-arc -w
TrollGestureKiller_FRAMEWORKS = UIKit

# ---- Preferences Bundle: 设置入口(必须有编译控制器类, 本机才识别) ----
# 必须真正链接 Preferences 私有框架(不能靠 -undefined dynamic_lookup):
# iOS16 arm64e 下 dynamic_lookup 会让 PSListController 父类符号懒绑定失败,
# 控制器能实例化但 loadSpecifiersFromPlistName: 解析 Root.plist 静默失败 -> 设置页空白。
# CI 的 theos SDK 缺 Preferences 框架二进制(其在 dyld shared cache), 这里用 vendor 里的
# 最小 .tbd 桩解析 OBJC_CLASS_$_PSListController, 运行时由 Settings 内真实框架提供实现。
BUNDLE_NAME = TrollGestureKillerPrefs
TrollGestureKillerPrefs_FILES = TrollGestureKillerPrefs.m
TrollGestureKillerPrefs_CFLAGS = -fobjc-arc -w -F$(THEOS_PROJECT_DIR)/vendor
TrollGestureKillerPrefs_FRAMEWORKS = UIKit
TrollGestureKillerPrefs_LDFLAGS = -F$(THEOS_PROJECT_DIR)/vendor -framework Preferences
TrollGestureKillerPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk
