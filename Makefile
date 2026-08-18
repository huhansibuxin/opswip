export TARGET = iphone:clang:latest:16.0
export ARCHS = arm64e
# 独立指示器插件：dylib 叫 SnapIndicator（避免与 SnapVision 长截图本体
# com.charlieleung.snapvision 的 SnapVision.dylib 同名冲突）。
# ellekit 兼容从 MobileSubstrate/DynamicLibraries 加载。
# rootless 下实际路径 = /var/jb/Library/MobileSubstrate/DynamicLibraries/
SnapIndicator_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries
INSTALL_TARGET_PROCESSES = SpringBoard
export _THEOS_PLATFORM_DPKG_DEB_COMPRESSION = gzip
export THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

# ---- Tweak: SnapIndicator 长截图指示器 ----
TWEAK_NAME = SnapIndicator
SnapIndicator_FILES = Tweak.xm
SnapIndicator_CFLAGS = -fobjc-arc -w
SnapIndicator_FRAMEWORKS = UIKit

# ---- 设置入口: 纯 plist 方案 ----
# layout/Library/PreferenceLoader/Preferences/SnapIndicator/Preferences.plist

include $(THEOS_MAKE_PATH)/tweak.mk
