TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AndroidBack

AndroidBack_FILES = Tweak.xm
AndroidBack_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
AndroidBack_FRAMEWORKS = UIKit WebKit QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk
