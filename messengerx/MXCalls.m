// Messenger X: calls.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
//
// An incoming call wakes Messenger in the background; it tells iOS about the call and is then
// often suspended while the phone is still ringing. If the caller hangs up, Messenger only finds
// out when it's woken again, so the lock screen keeps ringing and the call shows as missed.
// This keeps Messenger awake while a call rings (up to 90 seconds, 3 seconds after the call
// connects or Messenger ends it, and 10 seconds after it's ended on the phone, so a Decline
// reaches Meta) so those updates reach iOS on time.
//
// Messenger often tells iOS about the same call twice (once from the VoIP push, once from its own
// connection). iOS refuses the second report because it already shows the call. 2.0.3 treated that
// refusal as the end of the call and let Messenger sleep while it was still ringing. Now the
// refusal leaves the call alone, and Messenger is told the repeat report went through, since iOS
// really is showing that call. Every step is logged, without names or numbers.
#import <CallKit/CallKit.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import "FLHook.h"
#import "FLLog.h"
#import "FLSettings.h"
#import "MXTweak.h"

static IMP MXOrigReportIncoming;
static IMP MXOrigReportEnded;
static IMP MXOrigSetDelegate;
static IMP MXOrigRequestTransaction;
static IMP MXOrigRequestActions;
static IMP MXOrigRequestAction;

static NSMutableDictionary<NSUUID *, NSNumber *> *gRinging;   // main queue: call -> background task
static NSDate *gLastCallActivity;                              // main queue

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSUUID *, NSNumber *> *gReports;   // reports Messenger made per call
static NSMutableSet<NSUUID *> *gShown;                         // calls iOS accepted and hasn't ended
static NSMutableSet<NSUUID *> *gEndedByMessenger;
static NSMutableSet<NSUUID *> *gEndRequested;                  // calls Messenger asked iOS to end
static NSMutableDictionary<NSString *, NSValue *> *gDelegateOriginals;   // "Class selector" -> IMP
static NSInteger gCallsSeen, gCallsRefused, gRepeats, gRepeatsSmoothed, gAnswers, gEnds;

@interface MXCallWatcher : NSObject <CXCallObserverDelegate>
@property (nonatomic, strong) CXCallObserver *observer;
@end

static NSString *MXShortID(NSUUID *uuid) {
    return uuid ? [uuid.UUIDString substringToIndex:8] : @"--------";
}

static void MXLocked(void (^block)(void)) {
    os_unfair_lock_lock(&gLock);
    block();
    os_unfair_lock_unlock(&gLock);
}

/// Main queue only.
static NSString *MXAppState(void) {
    switch (UIApplication.sharedApplication.applicationState) {
        case UIApplicationStateActive: return @"Messenger in front";
        case UIApplicationStateInactive: return @"Messenger in front, inactive";
        default: return @"Messenger in the background";
    }
}

static void MXNoteActivity(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        gLastCallActivity = [NSDate date];
    });
}

#pragma mark - Keeping Messenger awake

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
        gLastCallActivity = [NSDate date];
        if (gRinging[uuid]) return;
        UIBackgroundTaskIdentifier task =
            [UIApplication.sharedApplication beginBackgroundTaskWithName:@"Messenger X: incoming call" expirationHandler:^{
                MXStopRinging(uuid, 0, @"background time ran out");
            }];
        if (task == UIBackgroundTaskInvalid) {
            FLLog(@"calls: %@ ringing, but iOS gave no background time (%@)", MXShortID(uuid), MXAppState());
            return;
        }
        gRinging[uuid] = @(task);
        FLLog(@"calls: %@ ringing, keeping Messenger awake (%@)", MXShortID(uuid), MXAppState());
        MXStopRinging(uuid, 90, @"stopped waiting after 90 s");
    });
}

#pragma mark - Messenger's reports to iOS

static void MXReportIncoming(CXProvider *self, SEL _cmd, NSUUID *uuid, CXCallUpdate *update, void (^completion)(NSError *)) {
    __block NSInteger report = 0;
    __block BOOL shown = NO;
    MXLocked(^{
        report = gReports[uuid].integerValue + 1;
        gReports[uuid] = @(report);
        shown = [gShown containsObject:uuid];
        if (report == 1) gCallsSeen++;
        else gRepeats++;
    });
    if (report > 1) {
        FLLog(@"calls: %@ Messenger reported the call again (report %ld)%@", MXShortID(uuid), (long)report,
              shown ? @"; iOS already shows it" : @"");
    }
    if (FLSettingBool(MXSettingKeepCallsAwake, YES)) MXStartRinging(uuid);
    BOOL fixRepeats = FLSettingBool(MXSettingFixCallReports, YES);
    CXProvider *provider = self;
    ((void (*)(id, SEL, id, id, id))MXOrigReportIncoming)(self, _cmd, uuid, update, ^(NSError *error) {
        if (!error) {
            MXLocked(^{
                [gShown addObject:uuid];
            });
            FLLog(@"calls: %@ iOS accepted the call (report %ld)", MXShortID(uuid), (long)report);
            if (completion) completion(nil);
            return;
        }
        BOOL already = [error.domain isEqualToString:CXErrorDomainIncomingCall] &&
                       error.code == CXErrorCodeIncomingCallErrorCallUUIDAlreadyExists;
        if (already) {
            __block BOOL live = NO;
            MXLocked(^{
                live = [gShown containsObject:uuid];
                gCallsRefused++;
                if (live && fixRepeats) gRepeatsSmoothed++;
            });
            if (live && fixRepeats) {
                // iOS is showing this very call (same ID, accepted earlier and not ended), so the
                // repeat report changed nothing. Messenger is told it went through, and iOS gets
                // the newer details, instead of Messenger treating the call as one iOS refused.
                FLLog(@"calls: %@ iOS refused the repeat report because it already shows this call; Messenger is told it went through", MXShortID(uuid));
                [provider reportCallWithUUID:uuid updated:update];
                if (completion) completion(nil);
                return;
            }
            // The call is still ringing: its background time belongs to the earlier report and stays.
            FLLog(@"calls: %@ iOS refused the repeat report because it already shows this call%@", MXShortID(uuid),
                  live ? @" (passed on to Messenger: the fix is switched off)" : @" (passed on to Messenger: no accepted report was seen)");
            if (completion) completion(error);
            return;
        }
        MXLocked(^{
            gCallsRefused++;
        });
        FLLog(@"calls: %@ iOS refused the call (%@ %ld, report %ld)", MXShortID(uuid), error.domain, (long)error.code, (long)report);
        if (report == 1) MXStopRinging(uuid, 0, @"refused");
        if (completion) completion(error);
    });
}

static void MXReportEnded(CXProvider *self, SEL _cmd, NSUUID *uuid, NSDate *date, CXCallEndedReason reason) {
    MXLocked(^{
        [gShown removeObject:uuid];
        [gEndedByMessenger addObject:uuid];
    });
    MXNoteActivity();
    FLLog(@"calls: %@ Messenger reported the call ended (reason %ld)", MXShortID(uuid), (long)reason);
    MXStopRinging(uuid, 3, @"ended");
    ((void (*)(id, SEL, id, id, CXCallEndedReason))MXOrigReportEnded)(self, _cmd, uuid, date, reason);
}

#pragma mark - What iOS asks of Messenger

static IMP MXDelegateOriginal(id object, SEL selector) {
    __block IMP found = NULL;
    NSString *name = NSStringFromSelector(selector);
    MXLocked(^{
        for (Class cls = object_getClass(object); cls && !found; cls = class_getSuperclass(cls)) {
            found = (IMP)gDelegateOriginals[[NSString stringWithFormat:@"%s %@", class_getName(cls), name]].pointerValue;
        }
    });
    return found;
}

/// Logs it if Messenger still hasn't finished what iOS asked a few seconds later. Asks the
/// provider for its unfinished actions (2.0.4 read the action's own "complete" flag, which stays
/// NO even after Messenger finishes, so every call logged a false "still hasn't finished").
static void MXCheckAction(CXProvider *provider, Class actionClass, NSUUID *uuid, NSString *what, NSTimeInterval delay) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if ([provider pendingCallActionsOfClass:actionClass withCallUUID:uuid].count) {
            FLLog(@"calls: %@ Messenger still hasn't finished %@ after %.0f s", MXShortID(uuid), what, delay);
        }
    });
}

static void MXDelegateAnswer(id self, SEL _cmd, CXProvider *provider, CXAnswerCallAction *action) {
    NSUUID *uuid = action.callUUID;
    MXLocked(^{
        gAnswers++;
    });
    MXNoteActivity();
    FLLog(@"calls: %@ iOS passed Answer to Messenger", MXShortID(uuid));
    MXCheckAction(provider, CXAnswerCallAction.class, uuid, @"the Answer", 5);
    IMP original = MXDelegateOriginal(self, _cmd);
    if (original) ((void (*)(id, SEL, id, id))original)(self, _cmd, provider, action);
}

static void MXDelegateEnd(id self, SEL _cmd, CXProvider *provider, CXEndCallAction *action) {
    NSUUID *uuid = action.callUUID;
    MXLocked(^{
        gEnds++;
    });
    MXNoteActivity();
    FLLog(@"calls: %@ iOS passed Decline/End to Messenger", MXShortID(uuid));
    MXCheckAction(provider, CXEndCallAction.class, uuid, @"the Decline/End", 4);
    IMP original = MXDelegateOriginal(self, _cmd);
    if (original) ((void (*)(id, SEL, id, id))original)(self, _cmd, provider, action);
}

static void MXDelegateTimedOut(id self, SEL _cmd, CXProvider *provider, CXAction *action) {
    NSUUID *uuid = [action isKindOfClass:CXCallAction.class] ? ((CXCallAction *)action).callUUID : nil;
    FLLog(@"calls: %@ iOS stopped waiting for Messenger to finish %@", MXShortID(uuid), NSStringFromClass(action.class));
    IMP original = MXDelegateOriginal(self, _cmd);
    if (original) ((void (*)(id, SEL, id, id))original)(self, _cmd, provider, action);
}

static void MXDelegateReset(id self, SEL _cmd, CXProvider *provider) {
    FLLog(@"calls: iOS reset Messenger's calls");
    MXLocked(^{
        [gShown removeAllObjects];
    });
    IMP original = MXDelegateOriginal(self, _cmd);
    if (original) ((void (*)(id, SEL, id))original)(self, _cmd, provider);
}

/// Watches Messenger's CallKit delegate. Only methods the delegate already has are touched.
static void MXWatchDelegate(id delegate) {
    if (!delegate) return;
    Class cls = object_getClass(delegate);
    struct { SEL selector; IMP replacement; } methods[] = {
        { @selector(provider:performAnswerCallAction:), (IMP)MXDelegateAnswer },
        { @selector(provider:performEndCallAction:), (IMP)MXDelegateEnd },
        { @selector(provider:timedOutPerformingAction:), (IMP)MXDelegateTimedOut },
        { @selector(providerDidReset:), (IMP)MXDelegateReset },
    };
    NSUInteger watched = 0;
    for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        NSString *key = [NSString stringWithFormat:@"%s %@", class_getName(cls), NSStringFromSelector(methods[i].selector)];
        __block BOOL done = NO;
        MXLocked(^{
            done = gDelegateOriginals[key] != nil;
        });
        if (done || !class_getInstanceMethod(cls, methods[i].selector)) continue;
        IMP original = NULL;
        if (FLHookInstanceMethod(cls, methods[i].selector, methods[i].replacement, &original) && original) {
            MXLocked(^{
                gDelegateOriginals[key] = [NSValue valueWithPointer:(const void *)original];
            });
            watched++;
        }
    }
    if (watched) FLLog(@"calls: watching %lu of Messenger's CallKit answers", (unsigned long)watched);
}

static void MXSetDelegate(CXProvider *self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    MXWatchDelegate(delegate);
    ((void (*)(id, SEL, id, id))MXOrigSetDelegate)(self, _cmd, delegate, queue);
}

#pragma mark - What Messenger asks of iOS

static NSString *MXActionName(CXAction *action) {
    if ([action isKindOfClass:CXEndCallAction.class]) return @"End";
    if ([action isKindOfClass:CXAnswerCallAction.class]) return @"Answer";
    if ([action isKindOfClass:CXStartCallAction.class]) return @"Start";
    if ([action isKindOfClass:CXSetHeldCallAction.class]) return @"Hold";
    if ([action isKindOfClass:CXSetMutedCallAction.class]) return @"Mute";
    return NSStringFromClass(action.class);
}

/// Called with Messenger's actions. Notes the calls Messenger itself ends.
static NSString *MXDescribeRequest(NSArray<CXAction *> *actions) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (CXAction *action in actions) {
        NSUUID *uuid = [action isKindOfClass:CXCallAction.class] ? ((CXCallAction *)action).callUUID : nil;
        if (uuid && [action isKindOfClass:CXEndCallAction.class]) {
            MXLocked(^{
                [gEndRequested addObject:uuid];
            });
        }
        [parts addObject:[NSString stringWithFormat:@"%@ %@", MXActionName(action), MXShortID(uuid)]];
    }
    return [parts componentsJoinedByString:@", "];
}

// The convenience requests may call requestTransaction: themselves; only the outermost one logs.
static __thread int gRequestDepth;

static void (^MXWrapRequest(NSString *what, void (^completion)(NSError *)))(NSError *) {
    return ^(NSError *error) {
        if (error) FLLog(@"calls: iOS refused Messenger's request (%@): %@ %ld", what, error.domain, (long)error.code);
        if (completion) completion(error);
    };
}

static void MXRequestTransaction(CXCallController *self, SEL _cmd, CXTransaction *transaction, void (^completion)(NSError *)) {
    void (^done)(NSError *) = completion;
    if (!gRequestDepth) {
        NSString *what = MXDescribeRequest(transaction.actions);
        MXNoteActivity();
        FLLog(@"calls: Messenger asked iOS: %@", what);
        done = MXWrapRequest(what, completion);
    }
    gRequestDepth++;
    ((void (*)(id, SEL, id, id))MXOrigRequestTransaction)(self, _cmd, transaction, done);
    gRequestDepth--;
}

static void MXRequestActions(CXCallController *self, SEL _cmd, NSArray<CXAction *> *actions, void (^completion)(NSError *)) {
    void (^done)(NSError *) = completion;
    if (!gRequestDepth) {
        NSString *what = MXDescribeRequest(actions);
        MXNoteActivity();
        FLLog(@"calls: Messenger asked iOS: %@", what);
        done = MXWrapRequest(what, completion);
    }
    gRequestDepth++;
    ((void (*)(id, SEL, id, id))MXOrigRequestActions)(self, _cmd, actions, done);
    gRequestDepth--;
}

static void MXRequestAction(CXCallController *self, SEL _cmd, CXAction *action, void (^completion)(NSError *)) {
    void (^done)(NSError *) = completion;
    if (!gRequestDepth && action) {
        NSString *what = MXDescribeRequest(@[ action ]);
        MXNoteActivity();
        FLLog(@"calls: Messenger asked iOS: %@", what);
        done = MXWrapRequest(what, completion);
    }
    gRequestDepth++;
    ((void (*)(id, SEL, id, id))MXOrigRequestAction)(self, _cmd, action, done);
    gRequestDepth--;
}

#pragma mark - What iOS shows

@implementation MXCallWatcher
- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call {
    NSUUID *uuid = call.UUID;
    gLastCallActivity = [NSDate date];
    if (call.hasEnded) {
        __block BOOL byMessenger = NO, asked = NO, known = NO;
        MXLocked(^{
            known = gReports[uuid] != nil;
            byMessenger = [gEndedByMessenger containsObject:uuid];
            asked = [gEndRequested containsObject:uuid];
            [gShown removeObject:uuid];
        });
        if (byMessenger) {
            MXStopRinging(uuid, 3, @"ended");
        } else {
            if (known) FLLog(@"calls: %@ ended %@", MXShortID(uuid), asked ? @"(Messenger asked iOS to end it)" : @"on the phone");
            MXStopRinging(uuid, 10, @"10 s after it ended");
        }
    } else if (call.hasConnected) {
        __block BOOL known = NO;
        MXLocked(^{
            known = gReports[uuid] != nil;
        });
        if (known) FLLog(@"calls: %@ connected", MXShortID(uuid));
        MXStopRinging(uuid, 3, @"connected");
    }
}
@end

void MXCallsStart(void) {
    gRinging = [NSMutableDictionary dictionary];
    gReports = [NSMutableDictionary dictionary];
    gShown = [NSMutableSet set];
    gEndedByMessenger = [NSMutableSet set];
    gEndRequested = [NSMutableSet set];
    gDelegateOriginals = [NSMutableDictionary dictionary];
    FLHookInstanceMethod(CXProvider.class, @selector(reportNewIncomingCallWithUUID:update:completion:),
                         (IMP)MXReportIncoming, &MXOrigReportIncoming);
    FLHookInstanceMethod(CXProvider.class, @selector(reportCallWithUUID:endedAtDate:reason:), (IMP)MXReportEnded,
                         &MXOrigReportEnded);
    FLHookInstanceMethod(CXProvider.class, @selector(setDelegate:queue:), (IMP)MXSetDelegate, &MXOrigSetDelegate);
    FLHookInstanceMethod(CXCallController.class, @selector(requestTransaction:completion:), (IMP)MXRequestTransaction,
                         &MXOrigRequestTransaction);
    FLHookInstanceMethod(CXCallController.class, @selector(requestTransactionWithActions:completion:), (IMP)MXRequestActions,
                         &MXOrigRequestActions);
    FLHookInstanceMethod(CXCallController.class, @selector(requestTransactionWithAction:completion:), (IMP)MXRequestAction,
                         &MXOrigRequestAction);
    dispatch_async(dispatch_get_main_queue(), ^{
        static MXCallWatcher *watcher;
        watcher = [MXCallWatcher new];
        watcher.observer = [CXCallObserver new];
        [watcher.observer setDelegate:watcher queue:dispatch_get_main_queue()];
    });
    // Whether Messenger was in front matters for which call screen shows, so it's logged while
    // a call is ringing and for a minute after.
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    NSDictionary<NSString *, NSString *> *moments = @{
        UIApplicationDidBecomeActiveNotification: @"Messenger came to the front",
        UIApplicationDidEnterBackgroundNotification: @"Messenger went to the background",
    };
    [moments enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *what, BOOL *stop) {
        [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (!gRinging.count && (!gLastCallActivity || gLastCallActivity.timeIntervalSinceNow < -60)) return;
            FLLog(@"calls: %@", what);
        }];
    }];
}

NSString *MXCallsReport(void) {
    __block NSString *report;
    MXLocked(^{
        report = [NSString stringWithFormat:@"Incoming calls seen: %ld\nRepeat reports by Messenger: %ld\nRefused by iOS: %ld\nRepeats Messenger was told went through: %ld\nAnswers iOS passed to Messenger: %ld\nDeclines/ends iOS passed to Messenger: %ld\n",
                  (long)gCallsSeen, (long)gRepeats, (long)gCallsRefused, (long)gRepeatsSmoothed, (long)gAnswers, (long)gEnds];
    });
    return report;
}
