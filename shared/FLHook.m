// FLHook: replaces Objective-C methods through Apple's runtime. Part of Father Lab's tweaks.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
#import "FLHook.h"
#import "FLLog.h"
#import <objc/runtime.h>

BOOL FLHookInstanceMethod(Class cls, SEL selector, IMP replacement, IMP *original) {
    if (!cls) return NO;
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        FLLog(@"hook: %@ has no -%@", NSStringFromClass(cls), NSStringFromSelector(selector));
        return NO;
    }
    IMP inherited = method_getImplementation(method);
    if (class_addMethod(cls, selector, replacement, method_getTypeEncoding(method))) {
        // The class only inherited it: our copy now sits in front of the superclass's.
        *original = inherited;
    } else {
        *original = method_setImplementation(method, replacement);
    }
    return YES;
}

BOOL FLHookMethod(NSString *className, SEL selector, IMP replacement, IMP *original) {
    Class cls = NSClassFromString(className);
    if (!cls) {
        FLLog(@"hook: class %@ not found", className);
        return NO;
    }
    return FLHookInstanceMethod(cls, selector, replacement, original);
}

BOOL FLHookClassMethod(NSString *className, SEL selector, IMP replacement, IMP *original) {
    Class cls = NSClassFromString(className);
    if (!cls) {
        FLLog(@"hook: class %@ not found", className);
        return NO;
    }
    return FLHookInstanceMethod(object_getClass(cls), selector, replacement, original);
}
