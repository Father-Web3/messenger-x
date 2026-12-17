// FLSideload: keeps Meta's apps working after Feather re-signs them.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
//
// A re-signed app gets your certificate's team ID and only the keychain groups and app groups
// your certificate allows, but Meta's code still asks for its own (T84QZS65DQ.platformFamily,
// group.com.facebook.Messenger, ...). Keychain requests go to the app's default keychain group
// unless the signature lists the group exactly. App groups become folders inside the app group
// the certificate has. So logins are kept and the app and its extensions share data.
#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Installs the keychain and app-group fixes. Call once, as early as possible.
void FLSideloadStart(void);

/// YES when running inside an app extension (.appex), NO in the app itself.
BOOL FLInAppExtension(void);

/// A folder shared by the app and its extensions (inside an app group), or nil when the
/// certificate gives the app no app group at all.
NSURL *_Nullable FLSharedDirectory(void);

/// A value from this process's entitlements, or nil.
id _Nullable FLEntitlement(NSString *key);

/// One-line verdicts for the settings screen.
NSString *FLSideloadKeychainSummary(void);
NSString *FLSideloadAppGroupSummary(void);

/// The full report for Share Diagnostics. No keychain contents, only group names and counts.
NSString *FLSideloadReport(void);

NS_ASSUME_NONNULL_END
