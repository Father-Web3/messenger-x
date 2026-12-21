# Messenger X: the library loaded into Messenger's notification extension. Made by Father Lab.
# Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
TARGET := iphone:clang:16.5:15.0
ARCHS = arm64
include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = MessengerXNotify
MessengerXNotify_FILES = MXNotify.m ../messengerx/MXOnScreen.m \
	../shared/FLHook.m ../shared/FLLog.m ../shared/FLRebind.c ../shared/FLSideload.m ../shared/FLSettings.m
MessengerXNotify_CFLAGS = -fobjc-arc -I../shared -Wall -Wextra -Wno-unused-parameter -Werror
MessengerXNotify_FRAMEWORKS = Foundation UIKit Security UserNotifications
MessengerXNotify_LDFLAGS = -install_name @executable_path/MessengerXNotify.dylib
MessengerXNotify_INSTALL_PATH = /Library/MessengerX

include $(THEOS_MAKE_PATH)/library.mk
