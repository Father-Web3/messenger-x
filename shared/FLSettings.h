// FLSettings: switches shared by the app and its extensions, and a settings screen.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
#pragma once
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// A switch's value. Stored in the shared folder when there is one, so extensions see it too.
BOOL FLSettingBool(NSString *key, BOOL fallback);
void FLSetSettingBool(NSString *key, BOOL value);

@interface FLSettingsRow : NSObject
+ (instancetype)switchRow:(NSString *)title key:(NSString *)key fallback:(BOOL)fallback;
+ (instancetype)infoRow:(NSString *)title value:(NSString *(^)(void))value;
+ (instancetype)actionRow:(NSString *)title action:(void (^)(UIViewController *controller, UIView *sourceView))action;
@end

@interface FLSettingsSection : NSObject
+ (instancetype)sectionWithTitle:(nullable NSString *)title footer:(nullable NSString *)footer rows:(NSArray<FLSettingsRow *> *)rows;
@end

/// The last section of every Father Lab settings screen: a "Support Father Lab" row that opens
/// fatherlab.dev/donate in Safari, and a line saying `appName` is free.
FLSettingsSection *FLSupportSection(NSString *appName);

@interface FLSettingsViewController : UITableViewController
- (instancetype)initWithTitle:(NSString *)title sections:(NSArray<FLSettingsSection *> *)sections;
@end

/// Opens the screen made by `make` when someone presses and holds the last tab of the app's
/// bottom tab bar (Menu), or anywhere with two fingers. It opens in a window of its own, above
/// whatever the app shows.
void FLInstallSettingsGesture(UIViewController *(^make)(void));

/// Closes the settings window (the Done button does this).
void FLCloseSettings(void);

/// Writes `text` to the app's Documents folder, which the Files app shows when the app allows
/// it. Returns the file, or nil.
NSURL *_Nullable FLSaveTextToDocuments(NSString *text, NSString *fileName);

/// Writes `text` to a file named `fileName` and opens the share sheet for it.
void FLShareText(NSString *text, NSString *fileName, UIViewController *from, UIView *sourceView);

/// "iPhone15,2, iOS 18.1.0" and similar. Safe on any thread.
NSString *FLDeviceDescription(void);

NS_ASSUME_NONNULL_END
