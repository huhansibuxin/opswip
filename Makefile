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
# 直接用 theos SDK 自带的 Preferences.framework(私有框架, SDK 里已有 .tbd 桩),
# 只需把 PrivateFrameworks 搜索路径加上让 -framework Preferences 找得到即可。
BUNDLE_NAME = TrollGestureKillerPrefs
TrollGestureKillerPrefs_FILES = TrollGestureKillerPrefs.m
TrollGestureKillerPrefs_CFLAGS = -fobjc-arc -w -F$(THEOS_SDK_PATH)/System/Library/PrivateFrameworks
TrollGestureKillerPrefs_FRAMEWORKS = UIKit Preferences
TrollGestureKillerPrefs_LDFLAGS = -F$(THEOS_SDK_PATH)/System/Library/PrivateFrameworks
TrollGestureKillerPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk
