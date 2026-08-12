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

# ---- 设置入口: 纯 plist 方案(无编译 Bundle, 不依赖 Preferences.framework) ----
# 对照 NoLockOnAC: 入口 plist 直接写 entry + items, PreferenceLoader 直接渲染开关, 100% 可靠。
# 之前编译型 Bundle 在 CI 的 iPhoneOS16.5.sdk 里找不到 Preferences.framework
# (FRAMEWORKS / PRIVATE_FRAMEWORKS 均报 framework not found), 故改为纯 plist。
# 入口文件: layout/Library/PreferenceLoader/Preferences/TrollGestureKiller/Preferences.plist

include $(THEOS_MAKE_PATH)/tweak.mk
