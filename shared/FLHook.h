// FLHook: replaces Objective-C methods through Apple's runtime. Part of Father Lab's tweaks.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Replaces an instance method. If the class only inherits the method, the replacement is added
/// to this class, so the superclass and its other subclasses keep the original. Returns NO, and
/// leaves *original untouched, if the class or method doesn't exist.
BOOL FLHookInstanceMethod(Class _Nullable cls, SEL selector, IMP replacement, IMP _Nullable * _Nonnull original);

/// Same as FLHookInstanceMethod, by class name.
BOOL FLHookMethod(NSString *className, SEL selector, IMP replacement, IMP _Nullable * _Nonnull original);

/// Replaces a class method.
BOOL FLHookClassMethod(NSString *className, SEL selector, IMP replacement, IMP _Nullable * _Nonnull original);

NS_ASSUME_NONNULL_END
