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
//   - Meta's backup ("Sent a message." 32 seconds later) is dropped when the chat's message was
//     posted, by this push or another one, and kept when it wasn't.
//   - A push Meta shows with the server's generic text is hidden when the chat's message is
//     already on screen, and removed when the message arrives just after it.
//   - Everything else Meta shows passes through untouched.
//
// iOS can run several pushes in one extension process at once, so each push is tracked on its
// own (2.0.3 kept only the newest, and a message could be credited to the wrong push).
#import <UserNotifications/UserNotifications.h>
#import <os/lock.h>
#import <stdatomic.h>
#import "FLHook.h"
#import "FLLog.h"
#import "FLSettings.h"
#import "FLSideload.h"
#import "../messengerx/MXTweak.h"

static IMP MXOrigDidReceive;
static IMP MXOrigAddRequest;

static const NSTimeInterval MXBackupWindow = 60;    // a chat's message this recent makes its backup redundant
static const NSTimeInterval MXGenericWindow = 20;   // and its generic push
static const NSTimeInterval MXPostWait = 2;         // how long a hidden push waits for its own message

@interface MXPush : NSObject
@property (nonatomic, strong) UNNotificationRequest *request;
@property (nonatomic, strong) NSSet<NSString *> *ids;      // distinctive values from the push's payload
@property (nonatomic, strong) NSMutableArray<UNNotificationRequest *> *backups;   // held until we know
@property (nonatomic) NSInteger postsPending, postsConfirmed, postsFailed;
@property (nonatomic) BOOL finished;                       // Meta called the content handler
@property (nonatomic, copy) void (^whenPostsSettle)(void); // set while a hidden push waits for its message
@end

@implementation MXPush
@end

@interface MXPost : NSObject
@property (nonatomic, strong) UNNotificationContent *content;
@property (nonatomic, strong) NSDate *date;
@end

@implementation MXPost
@end

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<MXPush *> *gInFlight;   // oldest first
static NSMutableArray<MXPost *> *gRecentPosts; // Meta's messages iOS confirmed, last 2 minutes
static NSMutableSet<NSString *> *gKeysLogged;

#pragma mark - Helpers

static BOOL MXIsEmpty(UNNotificationContent *content) {
    return !content || (!content.title.length && !content.subtitle.length && !content.body.length && !content.attachments.count);
}

static NSString *MXDescribe(UNNotificationContent *content) {
    return [NSString stringWithFormat:@"%@, title %lu, body %lu chars%@", content.categoryIdentifier.length ? content.categoryIdentifier : @"no category",
            (unsigned long)content.title.length, (unsigned long)content.body.length, content.threadIdentifier.length ? @", in a chat" : @""];
}

static void MXCollectIds(id value, NSMutableSet<NSString *> *ids, int depth) {
    if (ids.count >= 200 || depth > 4) return;
    if ([value isKindOfClass:NSString.class]) {
        NSUInteger length = ((NSString *)value).length;
        if (length >= 6 && length <= 200) [ids addObject:value];
    } else if ([value isKindOfClass:NSNumber.class]) {
        NSString *text = ((NSNumber *)value).stringValue;
        if (text.length >= 6) [ids addObject:text];
    } else if ([value isKindOfClass:NSDictionary.class]) {
        for (id inner in ((NSDictionary *)value).allValues) MXCollectIds(inner, ids, depth + 1);
    } else if ([value isKindOfClass:NSArray.class]) {
        for (id inner in (NSArray *)value) MXCollectIds(inner, ids, depth + 1);
    }
}

static NSSet<NSString *> *MXIds(NSDictionary *info) {
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    MXCollectIds(info, ids, 0);
    return ids;
}

/// Logs the names (never the values) of a payload's keys, once per kind per process, so the
/// report shows what a push and Meta's own notification have in common.
static void MXLogKeysOnce(NSString *what, UNNotificationContent *content) {
    NSString *kind = [NSString stringWithFormat:@"%@ (%@)", what, content.categoryIdentifier.length ? content.categoryIdentifier : @"no category"];
    os_unfair_lock_lock(&gLock);
    BOOL first = ![gKeysLogged containsObject:kind];
    [gKeysLogged addObject:kind];
    os_unfair_lock_unlock(&gLock);
    if (!first) return;
    NSArray<NSString *> *keys = [[content.userInfo.allKeys valueForKey:@"description"] sortedArrayUsingSelector:@selector(compare:)];
    FLLog(@"keys in %@: %@", kind, keys.count ? [keys componentsJoinedByString:@", "] : @"none");
}

static BOOL MXIsMessageText(UNNotificationContent *content) {
    NSDictionary *info = content.userInfo;
    return !([info[MXQuietKey] boolValue] || [info[MXBackupKey] boolValue] || [info[MXGenericKey] boolValue]);
}

/// Meta's backup and its message may name the chat differently, so for a backup the sender's
/// name alone is enough.
static BOOL MXBackupMatches(UNNotificationContent *backup, UNNotificationContent *message) {
    return MXSameChat(backup, message) || (backup.title.length && [backup.title isEqualToString:message.title]);
}

/// A message Meta posted (and iOS confirmed) for the same chat since `since`, in this process.
static BOOL MXRecentlyPosted(UNNotificationContent *content, NSDate *since, BOOL forBackup) {
    BOOL found = NO;
    os_unfair_lock_lock(&gLock);
    for (MXPost *post in gRecentPosts) {
        if ([post.date compare:since] == NSOrderedAscending) continue;
        if (forBackup ? MXBackupMatches(content, post.content) : MXSameChat(post.content, content)) {
            found = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&gLock);
    return found;
}

/// The same, among notifications on screen (posted by any process).
static BOOL MXOnScreenForChat(NSArray<UNNotification *> *delivered, UNNotificationContent *content, NSDate *since, BOOL forBackup) {
    for (UNNotification *note in delivered) {
        if ([note.date compare:since] == NSOrderedAscending) continue;
        if (!MXIsMessageText(note.request.content)) continue;
        if (forBackup ? MXBackupMatches(content, note.request.content) : MXSameChat(note.request.content, content)) return YES;
    }
    return NO;
}

#pragma mark - Taking pushes away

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

/// When Meta's message arrives just after a generic push for the same chat, the generic one goes.
static void MXRemoveGenericFor(UNNotificationContent *content) {
    if (!MXChatKey(content)) return;
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    NSDate *since = [NSDate dateWithTimeIntervalSinceNow:-MXGenericWindow];
    [center getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *delivered) {
        NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
        for (UNNotification *note in delivered) {
            if (![note.request.content.userInfo[MXGenericKey] boolValue]) continue;
            if ([note.date compare:since] == NSOrderedAscending) continue;
            if (MXSameChat(note.request.content, content)) [identifiers addObject:note.request.identifier];
        }
        if (!identifiers.count) return;
        [center removeDeliveredNotificationsWithIdentifiers:identifiers];
        FLLog(@"removed %lu generic notification(s) for a chat whose message just arrived", (unsigned long)identifiers.count);
    }];
}

/// A backup Messenger X let through is cancelled if the chat's message arrives before it fires.
static void MXCancelBackupsFor(UNNotificationContent *content) {
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    [center getPendingNotificationRequestsWithCompletionHandler:^(NSArray<UNNotificationRequest *> *pending) {
        NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
        for (UNNotificationRequest *request in pending) {
            if ([request.content.userInfo[MXBackupKey] boolValue] && MXBackupMatches(request.content, content)) {
                [identifiers addObject:request.identifier];
            }
        }
        if (!identifiers.count) return;
        [center removePendingNotificationRequestsWithIdentifiers:identifiers];
        FLLog(@"cancelled %lu waiting Meta backup(s): the chat's message arrived", (unsigned long)identifiers.count);
    }];
}

static void MXScheduleBackups(NSArray<UNNotificationRequest *> *backups) {
    for (UNNotificationRequest *request in backups) {
        UNMutableNotificationContent *content = [request.content mutableCopy];
        NSMutableDictionary *info = [content.userInfo mutableCopy] ?: [NSMutableDictionary dictionary];
        info[MXBackupKey] = @YES;
        content.userInfo = info;
        UNNotificationRequest *tagged = [UNNotificationRequest requestWithIdentifier:request.identifier content:content trigger:request.trigger];
        ((void (*)(id, SEL, id, id))MXOrigAddRequest)(UNUserNotificationCenter.currentNotificationCenter,
                                                      @selector(addNotificationRequest:withCompletionHandler:), tagged, nil);
    }
}

#pragma mark - What's on screen

static atomic_bool gSnapshotPending;
static NSString *gLastSnapshot;

/// A count of what's on screen a moment after a push, logged when it changed.
static void MXSnapshotSoon(void) {
    if (atomic_exchange(&gSnapshotPending, true)) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [UNUserNotificationCenter.currentNotificationCenter getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *delivered) {
            atomic_store(&gSnapshotPending, false);
            NSString *summary = MXOnScreenSummary(delivered);
            os_unfair_lock_lock(&gLock);
            BOOL changed = ![summary isEqualToString:gLastSnapshot];
            gLastSnapshot = summary;
            os_unfair_lock_unlock(&gLock);
            if (changed) FLLog(@"%@", summary);
        }];
    });
}

#pragma mark - Which push a notification belongs to

/// Called with gLock held. Picks the push in progress that Meta's notification belongs to.
static MXPush *MXPushForRequest(UNNotificationRequest *request, BOOL backup, NSString **how) {
    NSMutableArray<MXPush *> *open = [NSMutableArray array];
    for (MXPush *push in gInFlight) {
        if (!push.finished) [open addObject:push];
    }
    *how = nil;
    if (open.count <= 1) return open.firstObject;

    // A value from Meta's notification that only one of the pushes carries.
    NSSet<NSString *> *ids = MXIds(request.content.userInfo);
    if (ids.count) {
        NSMutableSet<NSString *> *common = [open.firstObject.ids mutableCopy];
        for (MXPush *push in open) [common intersectSet:push.ids];
        NSMutableArray<MXPush *> *hits = [NSMutableArray array];
        for (MXPush *push in open) {
            NSMutableSet<NSString *> *shared = [push.ids mutableCopy];
            [shared intersectSet:ids];
            [shared minusSet:common];
            if (shared.count) [hits addObject:push];
        }
        if (hits.count == 1) {
            *how = @"matched by an id in both";
            return hits.firstObject;
        }
    }
    if (backup) {
        // Meta schedules the backup as soon as it starts on a push.
        for (MXPush *push in open.reverseObjectEnumerator) {
            if (!push.backups.count) {
                *how = @"the newest push without a backup";
                return push;
            }
        }
        *how = @"the newest push";
        return open.lastObject;
    }
    // A message: the oldest push still waiting for one, preferring those Meta made a backup for.
    for (MXPush *push in open) {
        if (push.backups.count && !push.postsPending && !push.postsConfirmed) {
            *how = @"the oldest push with a backup and no message yet";
            return push;
        }
    }
    for (MXPush *push in open) {
        if (!push.postsPending && !push.postsConfirmed) {
            *how = @"the oldest push without a message yet";
            return push;
        }
    }
    *how = @"the newest push";
    return open.lastObject;
}

#pragma mark - Meta's notifications

static void MXPostSettled(MXPush *push, UNNotificationRequest *request, NSError *error) {
    void (^settle)(void) = nil;
    os_unfair_lock_lock(&gLock);
    if (!error) {
        MXPost *post = [MXPost new];
        post.content = request.content;
        post.date = [NSDate date];
        [gRecentPosts addObject:post];
        NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-120];
        while (gRecentPosts.count && [gRecentPosts.firstObject.date compare:cutoff] == NSOrderedAscending) [gRecentPosts removeObjectAtIndex:0];
    }
    if (push) {
        push.postsPending--;
        if (error) push.postsFailed++;
        else push.postsConfirmed++;
        if (!push.postsPending && push.whenPostsSettle) {
            settle = push.whenPostsSettle;
            push.whenPostsSettle = nil;
        }
    }
    os_unfair_lock_unlock(&gLock);
    if (error) {
        FLLog(@"iOS refused Meta's message notification (%@ %ld)", error.domain, (long)error.code);
    } else {
        MXRemoveGenericFor(request.content);
        MXCancelBackupsFor(request.content);
    }
    if (settle) settle();
}

static void MXAddRequest(UNUserNotificationCenter *self, SEL _cmd, UNNotificationRequest *request,
                         void (^completion)(NSError *)) {
    void (*original)(id, SEL, id, id) = (void (*)(id, SEL, id, id))MXOrigAddRequest;
    UNNotificationTrigger *trigger = request.trigger;
    BOOL backup = NO;
    if ([trigger isKindOfClass:UNTimeIntervalNotificationTrigger.class] && !trigger.repeats) {
        NSTimeInterval interval = ((UNTimeIntervalNotificationTrigger *)trigger).timeInterval;
        backup = interval >= 5 && interval <= 120;
    }
    BOOL post = !trigger && !MXIsEmpty(request.content);
    if (!backup && !post) {
        original(self, _cmd, request, completion);
        return;
    }
    if (post) MXLogKeysOnce(@"Meta's message", request.content);

    NSString *how = nil;
    os_unfair_lock_lock(&gLock);
    MXPush *push = MXPushForRequest(request, backup, &how);
    NSUInteger open = 0;
    for (MXPush *other in gInFlight) open += !other.finished;
    if (push && backup) [push.backups addObject:request];
    if (push && post) push.postsPending++;
    os_unfair_lock_unlock(&gLock);
    if (how) {
        FLLog(@"%@ went to %@ (%lu in progress)", backup ? @"Meta's backup" : @"Meta's message", how, (unsigned long)open);
    }

    if (backup) {
        if (!push) {
            original(self, _cmd, request, completion);   // no push in progress: not ours to judge
            return;
        }
        // Held until we know whether the chat's message was shown. Meta's code is told at once
        // that it was scheduled, so it carries on as usual.
        if (completion) completion(nil);
        return;
    }
    original(self, _cmd, request, ^(NSError *error) {
        MXPostSettled(push, request, error);
        if (completion) completion(error);
    });
}

#pragma mark - Finishing a push

static void MXFinishHidden(MXPush *push, void (^handler)(UNNotificationContent *)) {
    os_unfair_lock_lock(&gLock);
    NSArray<UNNotificationRequest *> *backups = [push.backups copy];
    NSInteger confirmed = push.postsConfirmed, failed = push.postsFailed, pending = push.postsPending;
    os_unfair_lock_unlock(&gLock);
    NSString *what = MXDescribe(push.request.content);

    if (confirmed) {
        FLLog(@"push (%@): Meta posted its message (iOS confirmed), push hidden%@", what, backups.count ? @", backup dropped" : @"");
        MXHandBackQuietly(push.request, handler);
        return;
    }
    if (!backups.count) {
        FLLog(@"push (%@): Meta asked to hide it and posted nothing new, push hidden%@", what,
              failed ? @" (iOS refused its message)" : pending ? @" (its message wasn't confirmed in time)" : @"");
        MXHandBackQuietly(push.request, handler);
        return;
    }

    // A backup and no message from this push. Another push for the same chat may have posted it.
    NSDate *since = [NSDate dateWithTimeIntervalSinceNow:-MXBackupWindow];
    NSMutableArray<UNNotificationRequest *> *keep = [NSMutableArray array];
    for (UNNotificationRequest *backup in backups) {
        if (!MXRecentlyPosted(backup.content, since, YES)) [keep addObject:backup];
    }
    if (!keep.count) {
        FLLog(@"push (%@): this push posted nothing, but the chat's message was posted moments ago by another push; Meta's backup dropped, push hidden", what);
        MXHandBackQuietly(push.request, handler);
        return;
    }
    [UNUserNotificationCenter.currentNotificationCenter getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *delivered) {
        NSMutableArray<UNNotificationRequest *> *schedule = [NSMutableArray array];
        for (UNNotificationRequest *backup in keep) {
            if (!MXOnScreenForChat(delivered, backup.content, since, YES)) [schedule addObject:backup];
        }
        if (!schedule.count) {
            FLLog(@"push (%@): this push posted nothing, but the chat's message is already on screen; Meta's backup dropped, push hidden", what);
        } else {
            FLLog(@"push (%@): no message posted for this chat, Meta's backup kept%@", what,
                  failed ? @" (iOS refused Meta's message)" : pending ? @" (Meta's message wasn't confirmed in time)" : @"");
            MXScheduleBackups(schedule);
        }
        MXHandBackQuietly(push.request, handler);
    }];
}

static void MXFinishShown(MXPush *push, UNNotificationContent *content, void (^handler)(UNNotificationContent *)) {
    UNNotificationContent *original = push.request.content;
    os_unfair_lock_lock(&gLock);
    NSUInteger backups = push.backups.count;
    os_unfair_lock_unlock(&gLock);
    NSString *what = MXDescribe(original);
    NSString *dropped = backups ? @", backup dropped" : @"";
    BOOL unchanged = [content.title ?: @"" isEqualToString:original.title ?: @""] && [content.body ?: @"" isEqualToString:original.body ?: @""];
    if (!unchanged) {
        FLLog(@"push (%@): Meta showed it with its own message (title %lu, body %lu chars)%@", what,
              (unsigned long)content.title.length, (unsigned long)content.body.length, dropped);
        handler(content);
        return;
    }
    // The push's own text. Without a title, that's the generic text Meta's servers send for a
    // message (a missed-call notice is left alone).
    NSString *category = content.categoryIdentifier ?: @"";
    BOOL generic = !content.title.length && content.threadIdentifier.length &&
                   (!category.length || [category isEqualToString:@"reply_mute"]);
    if (!generic) {
        FLLog(@"push (%@): Meta showed the push's own text%@", what, dropped);
        handler(content);
        return;
    }
    NSDate *since = [NSDate dateWithTimeIntervalSinceNow:-MXGenericWindow];
    if (MXRecentlyPosted(content, since, NO)) {
        FLLog(@"push (%@): generic text for a chat whose message was just posted; push hidden", what);
        MXHandBackQuietly(push.request, handler);
        return;
    }
    [UNUserNotificationCenter.currentNotificationCenter getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *delivered) {
        if (MXOnScreenForChat(delivered, content, since, NO)) {
            FLLog(@"push (%@): generic text for a chat whose message is already on screen; push hidden", what);
            MXHandBackQuietly(push.request, handler);
            return;
        }
        FLLog(@"push (%@): Meta showed the generic text; nothing else from this chat is on screen, so it stays", what);
        UNMutableNotificationContent *tagged = [content mutableCopy];
        NSMutableDictionary *info = [tagged.userInfo mutableCopy] ?: [NSMutableDictionary dictionary];
        info[MXGenericKey] = @YES;
        tagged.userInfo = info;
        handler(tagged);
    }];
}

static void MXFinish(MXPush *push, UNNotificationContent *content, void (^handler)(UNNotificationContent *)) {
    os_unfair_lock_lock(&gLock);
    BOOL already = push.finished;
    push.finished = YES;
    [gInFlight removeObject:push];
    os_unfair_lock_unlock(&gLock);
    if (already) return;
    MXSnapshotSoon();

    if (!MXIsEmpty(content)) {
        MXFinishShown(push, content, handler);
        return;
    }
    // Meta asked to hide the push. If its own message is still on its way to iOS, wait for the
    // answer before deciding about the backup.
    void (^decide)(void) = ^{
        MXFinishHidden(push, handler);
    };
    os_unfair_lock_lock(&gLock);
    BOOL wait = push.postsPending > 0;
    if (wait) push.whenPostsSettle = decide;
    os_unfair_lock_unlock(&gLock);
    if (!wait) {
        decide();
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MXPostWait * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        os_unfair_lock_lock(&gLock);
        void (^settle)(void) = push.whenPostsSettle;
        push.whenPostsSettle = nil;
        os_unfair_lock_unlock(&gLock);
        if (settle) settle();
    });
}

static void MXDidReceive(UNNotificationServiceExtension *self, SEL _cmd, UNNotificationRequest *request,
                         void (^handler)(UNNotificationContent *)) {
    void (*original)(id, SEL, id, id) = (void (*)(id, SEL, id, id))MXOrigDidReceive;
    if (!FLSettingBool(MXSettingFixNotifications, YES)) {
        original(self, _cmd, request, handler);
        return;
    }
    MXSweepQuiet();
    MXLogKeysOnce(@"a push", request.content);
    MXPush *push = [MXPush new];
    push.request = request;
    push.ids = MXIds(request.content.userInfo);
    push.backups = [NSMutableArray array];
    os_unfair_lock_lock(&gLock);
    NSUInteger others = gInFlight.count;
    [gInFlight addObject:push];
    os_unfair_lock_unlock(&gLock);
    if (others) FLLog(@"push (%@) arrived while %lu other(s) were in progress", MXDescribe(request.content), (unsigned long)others);
    original(self, _cmd, request, ^(UNNotificationContent *content) {
        MXFinish(push, content, handler);
    });
}

__attribute__((constructor)) static void MXNotifyStart(void) {
    @autoreleasepool {
        FLLogSetName(@"notify");
        if (!FLInAppExtension()) {
            FLLog(@"notification helper was loaded into the app; it only works in the notification extension, so it stays off");
            return;
        }
        gInFlight = [NSMutableArray array];
        gRecentPosts = [NSMutableArray array];
        gKeysLogged = [NSMutableSet set];
        FLSideloadStart();
        FLHookMethod(@"FBNotificationService", @selector(didReceiveNotificationRequest:withContentHandler:),
                     (IMP)MXDidReceive, &MXOrigDidReceive);
        FLHookInstanceMethod(UNUserNotificationCenter.class, @selector(addNotificationRequest:withCompletionHandler:),
                             (IMP)MXAddRequest, &MXOrigAddRequest);
        FLLog(@"Messenger X %@ notification extension started", MXVersion);
    }
}
