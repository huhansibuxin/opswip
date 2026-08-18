export TARGET = iphone:clang:latest:16.0
export ARCHS = arm64e
# ellekit 兼容从 MobileSubstrate/DynamicLibraries 加载 dylib（SnapVision 本体即此路径）。
# rootless 下实际路径 = /var/jb/Library/MobileSubstrate/DynamicLibraries/
SnapVision_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries
INSTALL_TARGET_PROCESSES = SpringBoard
export _THEOS_PLATFORM_DPKG_DEB_COMPRESSION = gzip
export THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

# ---- Tweak: SnapVision 长截图指示器 ----
TWEAK_NAME = SnapVision
SnapVision_FILES = Tweak.xm
SnapVision_CFLAGS = -fobjc-arc -w
SnapVision_FRAMEWORKS = UIKit

# ---- 设置入口: 纯 plist 方案 ----
# layout/Library/PreferenceLoader/Preferences/SnapVision/Preferences.plist

include $(THEOS_MAKE_PATH)/tweak.mk
