// Messenger X: notifications, in the app itself.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
//
// While Messenger runs in the background it sometimes posts its own copy of a message the push
// already showed. This skips that copy, and clears the silent placeholders the notification
// extension leaves behind when iOS suspends it before it can remove them itself.
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <stdatomic.h>
#import "FLHook.h"
#import "FLLog.h"
#import "FLSettings.h"
#import "MXTweak.h"

static IMP MXOrigAddRequest;
static atomic_bool gAppActive;
static atomic_long gCopiesSkipped;
static atomic_long gCopiesPosted;
static atomic_long gPlaceholdersCleared;

static BOOL MXSameMessage(UNNotificationContent *a, UNNotificationContent *b) {
    if (!a.body.length || ![a.body isEqualToString:b.body]) return NO;
    return MXSameChat(a, b);
}

/// Placeholders, Meta's backups and generic pushes aren't the message, so they never count as it.
static BOOL MXIsMessageText(UNNotificationContent *content) {
    NSDictionary *info = content.userInfo;
    return !([info[MXQuietKey] boolValue] || [info[MXBackupKey] boolValue] || [info[MXGenericKey] boolValue]);
}

static void MXAddRequest(UNUserNotificationCenter *self, SEL _cmd, UNNotificationRequest *request,
                         void (^completion)(NSError *)) {
    void (*original)(id, SEL, id, id) = (void (*)(id, SEL, id, id))MXOrigAddRequest;
    UNNotificationContent *content = request.content;
    if (!FLSettingBool(MXSettingFixNotifications, YES) || atomic_load(&gAppActive) || request.trigger ||
        !content.body.length) {
        original(self, _cmd, request, completion);
        return;
    }
    [self getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *delivered) {
        // A short window: an older notification with the same text is more likely an earlier
        // message ("OK", then "OK" again) than this one.
        NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-45];
        for (UNNotification *note in delivered) {
            if ([note.date compare:cutoff] == NSOrderedAscending) continue;
            if (!MXIsMessageText(note.request.content)) continue;
            if (MXSameMessage(note.request.content, content)) {
                atomic_fetch_add(&gCopiesSkipped, 1);
                FLLog(@"notifications: skipped the app's own copy of a message already on screen");
                if (completion) completion(nil);
                return;
            }
        }
        atomic_fetch_add(&gCopiesPosted, 1);
        original(self, _cmd, request, completion);
    }];
}

static void MXClearPlaceholders(NSString *when, BOOL logScreen) {
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    [center getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *delivered) {
        if (logScreen) {
            NSDate *recent = [NSDate dateWithTimeIntervalSinceNow:-120];
            for (UNNotification *note in delivered) {
                if ([note.date compare:recent] != NSOrderedAscending) {
                    FLLog(@"notifications: %@, %@", when, MXOnScreenSummary(delivered));
                    break;
                }
            }
        }
        NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
        for (UNNotification *note in delivered) {
            if ([note.request.content.userInfo[MXQuietKey] boolValue]) [identifiers addObject:note.request.identifier];
        }
        if (!identifiers.count) return;
        [center removeDeliveredNotificationsWithIdentifiers:identifiers];
        atomic_fetch_add(&gPlaceholdersCleared, (long)identifiers.count);
        FLLog(@"notifications: cleared %lu silent placeholder(s) %@", (unsigned long)identifiers.count, when);
    }];
}

void MXNotificationsStart(void) {
    FLHookInstanceMethod(UNUserNotificationCenter.class, @selector(addNotificationRequest:withCompletionHandler:),
                         (IMP)MXAddRequest, &MXOrigAddRequest);
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        atomic_store(&gAppActive, true);
        MXClearPlaceholders(@"when Messenger opened", YES);
    }];
    [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        atomic_store(&gAppActive, false);
    }];
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        MXClearPlaceholders(@"when Messenger went to the background", NO);
    }];
}

NSString *MXNotificationsReport(void) {
    return [NSString stringWithFormat:@"App's own copies skipped: %ld\nApp's own copies posted while in the background: %ld\nSilent placeholders cleared by the app: %ld\n",
            atomic_load(&gCopiesSkipped), atomic_load(&gCopiesPosted), atomic_load(&gPlaceholdersCleared)];
}
