// Messenger X: calls.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
//
// An incoming call wakes Messenger in the background; it tells iOS about the call and is then
// often suspended while the phone is still ringing. If the caller hangs up, Messenger only finds
// out when it's woken again, so the lock screen keeps ringing and the call shows as missed.
// This keeps Messenger awake while a call rings (up to 90 seconds, and 3 seconds after the call
// connects or ends) so those updates reach iOS on time.
#import <CallKit/CallKit.h>
#import <UIKit/UIKit.h>
#import "FLHook.h"
#import "FLLog.h"
#import "FLSettings.h"
#import "MXTweak.h"

static IMP MXOrigReportIncoming;
static IMP MXOrigReportEnded;
static NSMutableDictionary<NSUUID *, NSNumber *> *gRinging;   // call -> background task
static NSInteger gCallsSeen, gCallsRefused;

@interface MXCallWatcher : NSObject <CXCallObserverDelegate>
@property (nonatomic, strong) CXCallObserver *observer;
@end

static NSString *MXShortID(NSUUID *uuid) {
    return [uuid.UUIDString substringToIndex:8];
}

static void MXStopRinging(NSUUID *uuid, NSTimeInterval delay, NSString *why) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSNumber *task = gRinging[uuid];
        if (!task) return;
        [gRinging removeObjectForKey:uuid];
        [UIApplication.sharedApplication endBackgroundTask:task.unsignedIntegerValue];
        FLLog(@"calls: %@ %@, Messenger may sleep again", MXShortID(uuid), why);
    });
}

static void MXStartRinging(NSUUID *uuid) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gRinging[uuid]) return;
        UIBackgroundTaskIdentifier task =
            [UIApplication.sharedApplication beginBackgroundTaskWithName:@"Messenger X: incoming call" expirationHandler:^{
                MXStopRinging(uuid, 0, @"background time ran out");
            }];
        if (task == UIBackgroundTaskInvalid) {
            FLLog(@"calls: %@ ringing, but iOS gave no background time", MXShortID(uuid));
            return;
        }
        gRinging[uuid] = @(task);
        FLLog(@"calls: %@ ringing, keeping Messenger awake", MXShortID(uuid));
        MXStopRinging(uuid, 90, @"stopped waiting after 90 s");
    });
}

static void MXReportIncoming(CXProvider *self, SEL _cmd, NSUUID *uuid, CXCallUpdate *update, void (^completion)(NSError *)) {
    gCallsSeen++;
    BOOL keepAwake = FLSettingBool(MXSettingKeepCallsAwake, YES);
    if (keepAwake) MXStartRinging(uuid);
    ((void (*)(id, SEL, id, id, id))MXOrigReportIncoming)(self, _cmd, uuid, update, ^(NSError *error) {
        if (error) {
            gCallsRefused++;
            FLLog(@"calls: %@ iOS refused the call (%@ %ld)", MXShortID(uuid), error.domain, (long)error.code);
            MXStopRinging(uuid, 0, @"refused");
        }
        if (completion) completion(error);
    });
}

static void MXReportEnded(CXProvider *self, SEL _cmd, NSUUID *uuid, NSDate *date, CXCallEndedReason reason) {
    FLLog(@"calls: %@ Messenger reported the call ended (reason %ld)", MXShortID(uuid), (long)reason);
    MXStopRinging(uuid, 3, @"ended");
    ((void (*)(id, SEL, id, id, CXCallEndedReason))MXOrigReportEnded)(self, _cmd, uuid, date, reason);
}

@implementation MXCallWatcher
- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call {
    if (call.hasEnded) {
        MXStopRinging(call.UUID, 3, @"ended on the phone");
    } else if (call.hasConnected) {
        MXStopRinging(call.UUID, 3, @"connected");
    }
}
@end

void MXCallsStart(void) {
    gRinging = [NSMutableDictionary dictionary];
    FLHookInstanceMethod(CXProvider.class, @selector(reportNewIncomingCallWithUUID:update:completion:),
                         (IMP)MXReportIncoming, &MXOrigReportIncoming);
    FLHookInstanceMethod(CXProvider.class, @selector(reportCallWithUUID:endedAtDate:reason:), (IMP)MXReportEnded,
                         &MXOrigReportEnded);
    dispatch_async(dispatch_get_main_queue(), ^{
        static MXCallWatcher *watcher;
        watcher = [MXCallWatcher new];
        watcher.observer = [CXCallObserver new];
        [watcher.observer setDelegate:watcher queue:dispatch_get_main_queue()];
    });
}

NSString *MXCallsReport(void) {
    return [NSString stringWithFormat:@"Incoming calls seen: %ld\nRefused by iOS: %ld\n", (long)gCallsSeen, (long)gCallsRefused];
}
