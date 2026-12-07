TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = TapWakeAutoUnlockPrefs

TapWakeAutoUnlockPrefs_FILES = TapWakeAutoUnlockRootListController.m
TapWakeAutoUnlockPrefs_INSTALL_PATH = /Library/PreferenceBundles
TapWakeAutoUnlockPrefs_FRAMEWORKS = UIKit
TapWakeAutoUnlockPrefs_PRIVATE_FRAMEWORKS = Preferences
TapWakeAutoUnlockPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences"$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/TapWakeAutoUnlockPrefs.plist"$(ECHO_END)
