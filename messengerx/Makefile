# Messenger X: the library loaded into Messenger. Made by Father Lab.
# Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
TARGET := iphone:clang:16.5:15.0
ARCHS = arm64
include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = MessengerX
MessengerX_FILES = MXTweak.m MXLinks.m MXNotifications.m MXCalls.m MXOnScreen.m \
	../shared/FLHook.m ../shared/FLLog.m ../shared/FLRebind.c ../shared/FLSideload.m ../shared/FLSettings.m
MessengerX_CFLAGS = -fobjc-arc -I../shared -Wall -Wextra -Wno-unused-parameter -Werror
MessengerX_FRAMEWORKS = Foundation UIKit Security UserNotifications CallKit
MessengerX_LDFLAGS = -install_name @rpath/MessengerX.dylib
MessengerX_INSTALL_PATH = /Library/MessengerX

include $(THEOS_MAKE_PATH)/library.mk
