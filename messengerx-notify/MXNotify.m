// Messenger X: the notification extension. Made by Father Lab.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
//
// Messenger's notification extension decrypts each message and posts it as its own
// notification, then asks iOS to hide the push that woke it by handing back empty content.
// Only the App Store Messenger may hide pushes (Apple's notification-filtering permission), so on
// a sideloaded Messenger iOS shows those pushes anyway: "Sent a message." or just a name next to
// the real message. This makes the extension behave like the official one:
//   - A push Meta wants hidden is handed back silently (no sound, no banner, lowest relevance)
//     and removed a moment later.
//   - Meta's backup ("Sent a message." 32 seconds later) is dropped when the real message was
//     posted, and kept when it wasn't.
//   - Everything Meta does show passes through untouched.
#import <UserNotifications/UserNotifications.h>
#import <os/lock.h>
#import "FLHook.h"
#import "FLLog.h"
#import "FLSettings.h"
#import "FLSideload.h"
#import "../messengerx/MXTweak.h"

static IMP MXOrigDidReceive;
static IMP MXOrigAddRequest;

@interface MXPush : NSObject
@property (nonatomic, strong) UNNotificationRequest *request;
@property (nonatomic) BOOL posted;       // Meta posted the message as its own notification
@property (nonatomic, strong) NSMutableArray<UNNotificationRequest *> *backups;   // held until we know
@property (nonatomic) BOOL finished;
@end

@implementation MXPush
@end

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static MXPush *gCurrent;

static MXPush *MXCurrentPush(void) {
    os_unfair_lock_lock(&gLock);
    MXPush *push = gCurrent.finished ? nil : gCurrent;
    os_unfair_lock_unlock(&gLock);
    return push;
}

static BOOL MXIsEmpty(UNNotificationContent *content) {
    return !content || (!content.title.length && !content.subtitle.length && !content.body.length && !content.attachments.count);
}

static NSString *MXDescribe(UNNotificationContent *content) {
    return [NSString stringWithFormat:@"%@, title %lu, body %lu chars%@", content.categoryIdentifier.length ? content.categoryIdentifier : @"no category",
            (unsigned long)content.title.length, (unsigned long)content.body.length, content.threadIdentifier.length ? @", in a chat" : @""];
}

static void MXRemoveIfQuiet(NSString *identifier) {
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    [center getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *delivered) {
        for (UNNotification *note in delivered) {
            if ([note.request.identifier isEqualToString:identifier] && [note.request.content.userInfo[MXQuietKey] boolValue]) {
                [center removeDeliveredNotificationsWithIdentifiers:@[ identifier ]];
                return;
            }
        }
    }];
}

/// Placeholders a previous run couldn't remove before iOS suspended the extension.
static void MXSweepQuiet(void) {
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    [center getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *delivered) {
        NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
        for (UNNotification *note in delivered) {
            if ([note.request.content.userInfo[MXQuietKey] boolValue]) [identifiers addObject:note.request.identifier];
        }
        if (identifiers.count) {
            [center removeDeliveredNotificationsWithIdentifiers:identifiers];
            FLLog(@"swept %lu leftover placeholder(s)", (unsigned long)identifiers.count);
        }
    }];
}

/// The nearest a re-signed extension gets to "don't show this push".
static void MXHandBackQuietly(UNNotificationRequest *push, void (^handler)(UNNotificationContent *)) {
    UNMutableNotificationContent *quiet = [push.content mutableCopy];
    quiet.sound = nil;
    if (@available(iOS 15.0, *)) {
        quiet.interruptionLevel = UNNotificationInterruptionLevelPassive;
        quiet.relevanceScore = 0;
    }
    NSMutableDictionary *info = [quiet.userInfo mutableCopy] ?: [NSMutableDictionary dictionary];
    info[MXQuietKey] = @YES;
    quiet.userInfo = info;
    handler(quiet);
    NSString *identifier = push.identifier;
    for (NSNumber *delay in @[ @0.2, @0.6, @1.5, @4.0 ]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            MXRemoveIfQuiet(identifier);
        });
    }
}

static void MXScheduleBackups(MXPush *push) {
    for (UNNotificationRequest *request in push.backups) {
        ((void (*)(id, SEL, id, id))MXOrigAddRequest)(UNUserNotificationCenter.currentNotificationCenter,
                                                      @selector(addNotificationRequest:withCompletionHandler:), request, nil);
    }
}

static void MXFinish(MXPush *push, UNNotificationContent *content, void (^handler)(UNNotificationContent *)) {
    os_unfair_lock_lock(&gLock);
    BOOL already = push.finished;
    push.finished = YES;
    os_unfair_lock_unlock(&gLock);
    if (already) return;

    if (!MXIsEmpty(content)) {
        FLLog(@"push (%@): Meta showed it with its own text%@", MXDescribe(push.request.content),
              push.backups.count ? @", backup dropped" : @"");
        handler(content);
        return;
    }
    if (push.posted) {
        FLLog(@"push (%@): message posted, push removed%@", MXDescribe(push.request.content),
              push.backups.count ? @", backup dropped" : @"");
    } else if (push.backups.count) {
        FLLog(@"push (%@): no message posted, push removed, Meta's backup kept", MXDescribe(push.request.content));
        MXScheduleBackups(push);
    } else {
        FLLog(@"push (%@): already shown, push removed", MXDescribe(push.request.content));
    }
    MXHandBackQuietly(push.request, handler);
}

static void MXDidReceive(UNNotificationServiceExtension *self, SEL _cmd, UNNotificationRequest *request,
                         void (^handler)(UNNotificationContent *)) {
    void (*original)(id, SEL, id, id) = (void (*)(id, SEL, id, id))MXOrigDidReceive;
    if (!FLSettingBool(MXSettingFixNotifications, YES)) {
        original(self, _cmd, request, handler);
        return;
    }
    MXSweepQuiet();
    MXPush *push = [MXPush new];
    push.request = request;
    push.backups = [NSMutableArray array];
    os_unfair_lock_lock(&gLock);
    gCurrent = push;
    os_unfair_lock_unlock(&gLock);
    original(self, _cmd, request, ^(UNNotificationContent *content) {
        MXFinish(push, content, handler);
    });
}

static void MXAddRequest(UNUserNotificationCenter *self, SEL _cmd, UNNotificationRequest *request,
                         void (^completion)(NSError *)) {
    MXPush *push = MXCurrentPush();
    UNNotificationTrigger *trigger = request.trigger;
    if (push && [trigger isKindOfClass:UNTimeIntervalNotificationTrigger.class] && !trigger.repeats) {
        NSTimeInterval interval = ((UNTimeIntervalNotificationTrigger *)trigger).timeInterval;
        if (interval >= 5 && interval <= 120) {
            // Meta's backup in case the message can't be shown. Held until we know; Meta's code is
            // told at once that it was scheduled, so it carries on as usual.
            os_unfair_lock_lock(&gLock);
            [push.backups addObject:request];
            os_unfair_lock_unlock(&gLock);
            if (completion) completion(nil);
            return;
        }
    }
    if (push && !trigger) push.posted = YES;
    ((void (*)(id, SEL, id, id))MXOrigAddRequest)(self, _cmd, request, completion);
}

__attribute__((constructor)) static void MXNotifyStart(void) {
    @autoreleasepool {
        FLLogSetName(@"notify");
        if (!FLInAppExtension()) {
            FLLog(@"notification helper was loaded into the app; it only works in the notification extension, so it stays off");
            return;
        }
        FLSideloadStart();
        FLHookMethod(@"FBNotificationService", @selector(didReceiveNotificationRequest:withContentHandler:),
                     (IMP)MXDidReceive, &MXOrigDidReceive);
        FLHookInstanceMethod(UNUserNotificationCenter.class, @selector(addNotificationRequest:withCompletionHandler:),
                             (IMP)MXAddRequest, &MXOrigAddRequest);
        FLLog(@"Messenger X %@ notification extension started", MXVersion);
    }
}
