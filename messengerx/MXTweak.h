// Messenger X. Made by Father Lab.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
#pragma once
#import <Foundation/Foundation.h>

#define MXVersion @"2.0.2"

// Switches (shared with the notification extension).
#define MXSettingFixNotifications @"fixNotifications"
#define MXSettingOpenLinks @"openLinksInFacebookX"
#define MXSettingKeepCallsAwake @"keepCallsAwake"

// Marks a push that the notification extension handed back only to take it away again.
#define MXQuietKey @"dev.fatherlab.quiet"

NS_ASSUME_NONNULL_BEGIN

void MXLinksStart(void);
void MXNotificationsStart(void);
void MXCallsStart(void);

NSURL *_Nullable MXFacebookXLink(NSURL *url, BOOL universalLinksOnly);
NSString *MXNotificationsReport(void);
NSString *MXCallsReport(void);

NS_ASSUME_NONNULL_END
