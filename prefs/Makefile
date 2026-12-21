include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = MediaPulsePrefs
MediaPulsePrefs_FILES = MPRootListController.m ../Shared/MPSharedConfig.m
MediaPulsePrefs_CFLAGS = -fobjc-arc -I../Shared
MediaPulsePrefs_FRAMEWORKS = UIKit Foundation CoreFoundation
MediaPulsePrefs_PRIVATE_FRAMEWORKS = Preferences
MediaPulsePrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
