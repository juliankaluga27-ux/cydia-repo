TARGET := iphone:clang:10.3:8.0
ARCHS = armv7

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = Straznik
Straznik_FILES = SZPrefs.m
Straznik_INSTALL_PATH = /Library/PreferenceBundles
Straznik_FRAMEWORKS = UIKit Security
Straznik_PRIVATE_FRAMEWORKS = Preferences
Straznik_CFLAGS = -fobjc-arc -Wno-deprecated-declarations

include $(THEOS_MAKE_PATH)/bundle.mk
