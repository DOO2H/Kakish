include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MediaPulseSafari
MediaPulseSafari_FILES = Tweak.x ../Shared/MPSharedConfig.m
MediaPulseSafari_CFLAGS = -fobjc-arc -I../Shared
MediaPulseSafari_FRAMEWORKS = UIKit Foundation WebKit CoreGraphics QuartzCore UserNotifications AVFoundation Photos

include $(THEOS_MAKE_PATH)/tweak.mk
