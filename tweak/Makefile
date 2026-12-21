include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MediaPulseSafari
MediaPulseSafari_FILES = Tweak.x ../Shared/MPSharedConfig.m
MediaPulseSafari_CFLAGS = -fobjc-arc -I../Shared -Wno-deprecated-declarations
MediaPulseSafari_FRAMEWORKS = UIKit Foundation WebKit AVFoundation CoreGraphics QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk
