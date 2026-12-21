// Messenger X. Made by Father Lab.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
#import <UIKit/UIKit.h>
#import "FLLog.h"
#import "FLSettings.h"
#import "FLSideload.h"
#import "MXTweak.h"

static NSString *MXAppVersion(void) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    return [NSString stringWithFormat:@"%@ (%@)", info[@"CFBundleShortVersionString"] ?: @"?", info[@"CFBundleVersion"] ?: @"?"];
}

static NSString *MXDiagnostics(void) {
    NSMutableString *text = [NSMutableString string];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss ZZZZ";
    [text appendFormat:@"Messenger X %@ diagnostics\nMessenger %@\n%@\nCreated %@\n", MXVersion, MXAppVersion(),
     FLDeviceDescription(), [formatter stringFromDate:[NSDate date]]];
    [text appendString:@"No message text, names or links are included.\n\n== Settings ==\n"];
    for (NSString *key in @[ MXSettingFixNotifications, MXSettingOpenLinks, MXSettingKeepCallsAwake, MXSettingFixCallReports ]) {
        [text appendFormat:@"%@: %@\n", key, FLSettingBool(key, YES) ? @"on" : @"off"];
    }
    [text appendFormat:@"\n== Sideload fix (app) ==\n%@", FLSideloadReport()];
    [text appendFormat:@"\n== Notifications (app) ==\n%@", MXNotificationsReport()];
    [text appendFormat:@"\n== Calls ==\n%@", MXCallsReport()];
    [text appendFormat:@"\n== App log ==\n%@", FLLogContents(@"app")];
    NSString *extension = FLLogContents(@"notify");
    [text appendFormat:@"\n== Notification extension log ==\n%@",
     extension.length ? extension : (FLSharedDirectory() ? @"empty so far\n" : @"not readable: the certificate gives no shared app group\n")];
    return text;
}

// A copy of the report is kept in Messenger's Documents folder, which the Files app shows under
// On My iPhone > Messenger X, so it can be read even when Messenger itself won't open.
static NSString *const MXDiagnosticsFileName = @"Messenger X Diagnostics.txt";

static void MXSaveDiagnosticsFile(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("dev.fatherlab.diagnostics-file", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(queue, ^{
        @autoreleasepool {
            FLSaveTextToDocuments(MXDiagnostics(), MXDiagnosticsFileName);
        }
    });
}

static void MXDiagnosticsFileTick(void) {
    MXSaveDiagnosticsFile();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MXDiagnosticsFileTick();
    });
}

static UIViewController *MXMakeSettings(void) {
    NSArray<FLSettingsSection *> *sections = @[
        [FLSettingsSection sectionWithTitle:nil footer:@"Press and hold the Menu tab at the bottom right to open this screen. Holding anywhere with two fingers works too."
                                       rows:@[ [FLSettingsRow infoRow:@"Version" value:^NSString *{
            return [NSString stringWithFormat:@"%@ · Messenger %@", MXVersion,
                    NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?"];
        }] ]],
        [FLSettingsSection sectionWithTitle:@"Notifications"
                                     footer:@"Shows each message once. Meta's servers send extra pushes that only the App Store Messenger is allowed to hide, so Messenger X removes them as soon as they arrive."
                                       rows:@[ [FLSettingsRow switchRow:@"Fix duplicate notifications" key:MXSettingFixNotifications fallback:YES] ]],
        [FLSettingsSection sectionWithTitle:@"Links"
                                     footer:@"Reels, posts and videos you tap in a chat open in Facebook X."
                                       rows:@[ [FLSettingsRow switchRow:@"Open Facebook links in Facebook X" key:MXSettingOpenLinks fallback:YES] ]],
        [FLSettingsSection sectionWithTitle:@"Calls"
                                     footer:@"Keeps Messenger awake while a call rings, so answering and hanging up reach iOS in time.\n\nMessenger often tells iOS about the same call twice, and iOS refuses the second time because it's already showing the call. With the second switch on, Messenger hears that the call is showing, instead of treating it as refused."
                                       rows:@[
            [FLSettingsRow switchRow:@"Keep Messenger awake while ringing" key:MXSettingKeepCallsAwake fallback:YES],
            [FLSettingsRow switchRow:@"Fix repeated call reports" key:MXSettingFixCallReports fallback:YES],
        ]],
        [FLSettingsSection sectionWithTitle:@"Sideload fix"
                                     footer:@"Keeps you logged in and lets the notification extension read your messages after Feather re-signs Messenger."
                                       rows:@[
            [FLSettingsRow infoRow:@"Keychain" value:^NSString *{ return FLSideloadKeychainSummary(); }],
            [FLSettingsRow infoRow:@"App groups" value:^NSString *{ return FLSideloadAppGroupSummary(); }],
        ]],
        [FLSettingsSection sectionWithTitle:@"Diagnostics"
                                     footer:@"The report shows what Messenger X did. It contains no message text, names or links. A copy is also kept in the Files app, under On My iPhone > Messenger X.\n\nMessenger X is made by Father Lab."
                                       rows:@[
            [FLSettingsRow actionRow:@"Share Diagnostics" action:^(UIViewController *controller, UIView *source) {
                NSDateFormatter *formatter = [NSDateFormatter new];
                formatter.dateFormat = @"yyyy-MM-dd-HHmm";
                NSString *name = [NSString stringWithFormat:@"MessengerX-diagnostics-%@.txt", [formatter stringFromDate:[NSDate date]]];
                FLShareText(MXDiagnostics(), name, controller, source);
            }],
            [FLSettingsRow actionRow:@"Clear Diagnostics" action:^(UIViewController *controller, UIView *source) {
                FLLogClear();
                FLLog(@"diagnostics cleared");
            }],
        ]],
        FLSupportSection(@"Messenger X"),
    ];
    return [[FLSettingsViewController alloc] initWithTitle:@"Messenger X" sections:sections];
}

__attribute__((constructor)) static void MXStart(void) {
    @autoreleasepool {
        FLLogSetName(@"app");
        if (FLInAppExtension()) {
            FLLog(@"Messenger X was loaded into an app extension; it only runs in the app, so it stays off there");
            return;
        }
        FLSideloadStart();
        MXLinksStart();
        MXNotificationsStart();
        MXCallsStart();
        FLInstallSettingsGesture(^UIViewController *{
            return MXMakeSettings();
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MXDiagnosticsFileTick();
        });
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
                                                    usingBlock:^(NSNotification *note) {
            MXSaveDiagnosticsFile();
        }];
        FLLog(@"Messenger X %@ started in Messenger %@", MXVersion, MXAppVersion());
    }
}
