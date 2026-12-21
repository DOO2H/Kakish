export TARGET := iphone:clang:latest:15.0
export ARCHS := arm64 arm64e
export THEOS_PACKAGE_SCHEME := rootless

include $(THEOS)/makefiles/common.mk

SUBPROJECTS += daemon ctl tweak prefs

include $(THEOS_MAKE_PATH)/aggregate.mk
