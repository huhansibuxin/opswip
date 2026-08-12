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
# 用 -undefined,dynamic_lookup 让 ld 容忍未定义的 PSListController 符号, 运行时由 Settings 已加载的
# 真实 Preferences.framework 提供实现(其符号在进程内已存在, 正常解析)。
# 说明: 之前手写 .tbd 桩被 CI 的 ld 判 unknown file type 无法解析, 且 theos SDK 也不含该框架,
# 故走 dynamic_lookup。之前"黄色方块+无开关"是 128 字节坏图标导致 bundle 加载失败, 与 linkage 无关, 图标已重做。
BUNDLE_NAME = TrollGestureKillerPrefs
TrollGestureKillerPrefs_FILES = TrollGestureKillerPrefs.m
TrollGestureKillerPrefs_CFLAGS = -fobjc-arc -w
TrollGestureKillerPrefs_FRAMEWORKS = UIKit
TrollGestureKillerPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup
TrollGestureKillerPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk
