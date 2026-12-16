// FLRebind: points an app's calls to imported C functions (such as SecItemAdd) at a replacement.
// Part of Father Lab's tweaks.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const char *name;   // C name without the leading underscore, e.g. "SecItemAdd"
    void *replacement;  // the function to call instead
    void **original;    // receives the real function
} FLRebinding;

/// Rebinds the given functions in every image loaded from inside the app bundle (the main
/// executable, its frameworks and, in an extension, the app's frameworks), now and for images
/// loaded later. System libraries and this tweak's own image are left alone. Call once.
void FLRebindSymbols(const FLRebinding *rebindings, size_t count);

#ifdef __cplusplus
}
#endif
