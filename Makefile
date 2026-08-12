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
# Preferences 是私有框架, 必须用 PRIVATE_FRAMEWORKS(让 theos 去 SDK 的 PrivateFrameworks 找 .tbd 桩),
# 不能走 FRAMEWORKS(只搜公开路径, 会 framework not found) 也不能走 -undefined,dynamic_lookup
# (iOS16 arm64e 下 PSListController 父类符号懒绑定静默失败 -> 点进去没开关)。
# 对照 axon-iOS16 / AutoRotate 两个可用开源插件的写法, 二者均用 PRIVATE_FRAMEWORKS = Preferences。
BUNDLE_NAME = TrollGestureKillerPrefs
TrollGestureKillerPrefs_FILES = TrollGestureKillerPrefs.m
TrollGestureKillerPrefs_CFLAGS = -fobjc-arc -w
TrollGestureKillerPrefs_FRAMEWORKS = UIKit
TrollGestureKillerPrefs_PRIVATE_FRAMEWORKS = Preferences
TrollGestureKillerPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk
