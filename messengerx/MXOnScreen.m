// Messenger X: what's on screen, for the diagnostics log. Built into the app and the notification
// extension. Counts only: no text, names or chat identifiers leave this file.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
#import "MXTweak.h"

NSString *MXChatKey(UNNotificationContent *content) {
    if (content.threadIdentifier.length) return [@"t:" stringByAppendingString:content.threadIdentifier];
    if (content.title.length) return [@"n:" stringByAppendingString:content.title];
    return nil;
}

BOOL MXSameChat(UNNotificationContent *a, UNNotificationContent *b) {
    if (a.threadIdentifier.length && b.threadIdentifier.length) return [a.threadIdentifier isEqualToString:b.threadIdentifier];
    return a.title.length && [a.title isEqualToString:b.title];
}

typedef NS_ENUM(NSInteger, MXKind) { MXKindText, MXKindGeneric, MXKindBackup, MXKindPlaceholder };

static MXKind MXKindOf(UNNotificationContent *content) {
    NSDictionary *info = content.userInfo;
    if ([info[MXQuietKey] boolValue]) return MXKindPlaceholder;
    if ([info[MXBackupKey] boolValue]) return MXKindBackup;
    if ([info[MXGenericKey] boolValue]) return MXKindGeneric;
    return MXKindText;
}

NSString *MXOnScreenSummary(NSArray<UNNotification *> *delivered) {
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-120];
    NSUInteger counts[4] = { 0, 0, 0, 0 }, older = 0;
    NSMutableDictionary<NSString *, NSMutableArray<UNNotification *> *> *chats = [NSMutableDictionary dictionary];
    for (UNNotification *note in delivered) {
        if ([note.date compare:cutoff] == NSOrderedAscending) {
            older++;
            continue;
        }
        MXKind kind = MXKindOf(note.request.content);
        counts[kind]++;
        if (kind == MXKindPlaceholder) continue;
        NSString *chat = MXChatKey(note.request.content) ?: note.request.identifier;
        if (!chats[chat]) chats[chat] = [NSMutableArray array];
        [chats[chat] addObject:note];
    }
    NSUInteger crowded = 0, repeats = 0, withGeneric = 0, withBackup = 0;
    for (NSArray<UNNotification *> *notes in chats.allValues) {
        if (notes.count < 2) continue;
        crowded++;
        BOOL text = NO, generic = NO, backup = NO;
        NSMutableSet<NSString *> *bodies = [NSMutableSet set];
        for (UNNotification *note in notes) {
            MXKind kind = MXKindOf(note.request.content);
            text |= kind == MXKindText;
            generic |= kind == MXKindGeneric;
            backup |= kind == MXKindBackup;
            NSString *body = note.request.content.body ?: @"";
            if ([bodies containsObject:body]) repeats++;
            [bodies addObject:body];
        }
        if (text && generic) withGeneric++;
        if (text && backup) withBackup++;
    }
    return [NSString stringWithFormat:@"on screen from the last 2 min: %lu with text, %lu generic, %lu Meta backup(s), %lu placeholder(s) (%lu older); chats with 2+: %lu, exact repeats: %lu, text+generic in one chat: %lu, text+backup in one chat: %lu",
            (unsigned long)counts[MXKindText], (unsigned long)counts[MXKindGeneric], (unsigned long)counts[MXKindBackup],
            (unsigned long)counts[MXKindPlaceholder], (unsigned long)older, (unsigned long)crowded, (unsigned long)repeats,
            (unsigned long)withGeneric, (unsigned long)withBackup];
}
