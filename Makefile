export TARGET = iphone:clang:latest:16.0
export ARCHS = arm64e
# NathanLR + ElleKit 从 /var/jb/usr/lib/TweakInject/ 加载 tweak(不扫 MobileSubstrate/DynamicLibraries/)。
# 必须把 dylib + plist 装到那里, 否则 tweak 永不加载(这是之前一直不生效的真正根因)。
TrollGestureKiller_INSTALL_PATH = /usr/lib/TweakInject
INSTALL_TARGET_PROCESSES = SpringBoard
export _THEOS_PLATFORM_DPKG_DEB_COMPRESSION = gzip
# v1.0.65: 支持 CI 出 rootless/roothide 双变体。
# ?= 尊重 CI 环境变量(roothide job 传 THEOS_PACKAGE_SCHEME=roothide)；
# 普通赋值/export 会覆盖环境变量导致 roothide job 白跑(airpods-volume v1.9.88 同款坑)。
# 本地无环境变量时仍默认 rootless。
THEOS_PACKAGE_SCHEME ?= rootless
export THEOS_PACKAGE_SCHEME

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
