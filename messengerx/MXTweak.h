// Messenger X. Made by Father Lab.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
#pragma once
#import <Foundation/Foundation.h>
#import <UserNotifications/UserNotifications.h>

#define MXVersion @"2.0.4"

// Switches (shared with the notification extension).
#define MXSettingFixNotifications @"fixNotifications"
#define MXSettingOpenLinks @"openLinksInFacebookX"
#define MXSettingKeepCallsAwake @"keepCallsAwake"
#define MXSettingFixCallReports @"fixRepeatedCallReports"

// Marks a push that the notification extension handed back only to take it away again.
#define MXQuietKey @"dev.fatherlab.quiet"
// Marks Meta's "Sent a message." backup when Messenger X lets it through.
#define MXBackupKey @"dev.fatherlab.backup"
// Marks a push Meta's extension showed with the push's own text, unchanged.
#define MXGenericKey @"dev.fatherlab.generic"

NS_ASSUME_NONNULL_BEGIN

void MXLinksStart(void);
void MXNotificationsStart(void);
void MXCallsStart(void);

NSURL *_Nullable MXFacebookXLink(NSURL *url, BOOL universalLinksOnly);
NSString *MXNotificationsReport(void);
NSString *MXCallsReport(void);

// MXOnScreen.m, built into the app and the notification extension.
/// The chat a notification belongs to: its thread identifier, or its title when it has none.
NSString *_Nullable MXChatKey(UNNotificationContent *content);
/// Same chat: equal thread identifiers when both have one, otherwise equal non-empty titles.
BOOL MXSameChat(UNNotificationContent *a, UNNotificationContent *b);
/// One line describing what's on screen from the last two minutes, without any text or names.
NSString *MXOnScreenSummary(NSArray<UNNotification *> *delivered);

NS_ASSUME_NONNULL_END
