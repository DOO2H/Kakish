include $(THEOS)/makefiles/common.mk

TOOL_NAME = mediapulsed
mediapulsed_FILES = main.m MPDaemonEngine.m ../Shared/MPSharedConfig.m
mediapulsed_CFLAGS = -fobjc-arc -I../Shared -Wno-deprecated-declarations
mediapulsed_FRAMEWORKS = Foundation CoreFoundation Security
mediapulsed_CODESIGN_FLAGS = -Sentitlements.plist
mediapulsed_INSTALL_PATH = /usr/bin

include $(THEOS_MAKE_PATH)/tool.mk
