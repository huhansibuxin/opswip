include $(THEOS)/makefiles/common.mk

TARGET = iphone:clang:latest:16.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = rootless
# rootless 下 ElleKit/NathanLR 的 TweakInject 路径是 /var/jb/usr/lib/TweakInject/
TWEAK_INSTALL_PATH = /usr/lib/TweakInject
TWEAK_NAME = TrollGestureKiller
TrollGestureKiller_FILES = Tweak.xm
TrollGestureKiller_CFLAGS = -fobjc-arc -w
TrollGestureKiller_FRAMEWORKS = UIKit
include $(THEOS_MAKE_PATH)/tweak.mk
