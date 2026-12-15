TARGET := iphone:clang:10.3:8.0
ARCHS = armv7
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Straznik
Straznik_FILES = Tweak.x
Straznik_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
Straznik_FRAMEWORKS = UIKit QuartzCore Security

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
