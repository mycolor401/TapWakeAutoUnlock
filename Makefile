THEOS ?= /var/mobile/theos

TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e

INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TapWakeAutoUnlock

TapWakeAutoUnlock_FILES = Tweak.x
TapWakeAutoUnlock_CFLAGS = -fobjc-arc -Wno-undeclared-selector -Wno-deprecated-declarations -Wno-objc-method-access
TapWakeAutoUnlock_FRAMEWORKS = Foundation UIKit AudioToolbox MediaPlayer

SUBPROJECTS = prefs

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/aggregate.mk
