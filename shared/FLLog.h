// FLLog: a small diagnostics log for Father Lab's tweaks.
// Lines never contain message text, names, tokens or links' query values; only what the tweak did.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Names this process's log ("app", "notify"). Call first.
void FLLogSetName(NSString *name);

/// Adds one line to this process's log.
void FLLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

/// The text of a process's log, read from the shared folder (or this app's own folder).
NSString *FLLogContents(NSString *name);

/// Removes every log this app can reach.
void FLLogClear(void);

NS_ASSUME_NONNULL_END
