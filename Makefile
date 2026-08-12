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
# 不链接 Preferences.framework(CI 的 theos SDK 缺失该私有框架, 但运行时 Settings 已加载它)
# 用 -undefined dynamic_lookup 让 PSListController 父类符号运行时解析
BUNDLE_NAME = TrollGestureKillerPrefs
TrollGestureKillerPrefs_FILES = TrollGestureKillerPrefs.m
TrollGestureKillerPrefs_CFLAGS = -fobjc-arc -w
TrollGestureKillerPrefs_FRAMEWORKS = UIKit
TrollGestureKillerPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup
TrollGestureKillerPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk
