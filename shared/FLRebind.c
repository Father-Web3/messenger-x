// FLRebind: points an app's calls to imported C functions at a replacement.
// Part of Father Lab's tweaks.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
//
// How it works: each image (an executable or a framework) calls functions from other libraries
// through a table of pointers in its __DATA or __DATA_CONST segment (__got and
// __la_symbol_ptr). dyld fills those pointers in when the image loads. The image's indirect
// symbol table says which imported symbol each pointer belongs to, so after loading we look up
// the slots for the functions we want and write our replacement's address into them.

#include "FLRebind.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static FLRebinding *gRebindings;
static size_t gRebindingCount;
static const struct mach_header *gOwnImage;
static char gAppRoot[1024];
static size_t gAppRootLength;
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;

static void FLWriteSlot(void **slot, void *value, int readOnly) {
    if (!readOnly) {
        *slot = value;
        return;
    }
    vm_address_t page = (vm_address_t)slot & ~((vm_address_t)vm_page_size - 1);
    if (vm_protect(mach_task_self(), page, vm_page_size, FALSE,
                   VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) {
        return;
    }
    *slot = value;
    vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ);
}

static void FLPatchSection(const struct section_64 *section, intptr_t slide, int readOnly,
                           const struct nlist_64 *symbols, const char *strings,
                           const uint32_t *indirect) {
    uint32_t type = section->flags & SECTION_TYPE;
    if (type != S_LAZY_SYMBOL_POINTERS && type != S_NON_LAZY_SYMBOL_POINTERS) return;
    void **slots = (void **)((uintptr_t)slide + section->addr);
    size_t count = (size_t)(section->size / sizeof(void *));
    const uint32_t *indexes = indirect + section->reserved1;
    for (size_t i = 0; i < count; i++) {
        uint32_t index = indexes[i];
        if (index & (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) continue;
        const char *name = strings + symbols[index].n_un.n_strx;
        if (name[0] != '_') continue;
        for (size_t r = 0; r < gRebindingCount; r++) {
            if (strcmp(name + 1, gRebindings[r].name) != 0) continue;
            if (slots[i] != gRebindings[r].replacement) {
                FLWriteSlot(&slots[i], gRebindings[r].replacement, readOnly);
            }
            break;
        }
    }
}

static void FLRebindImage(const struct mach_header *header, intptr_t slide) {
    const struct mach_header_64 *mh = (const struct mach_header_64 *)header;
    if (mh->magic != MH_MAGIC_64) return;

    const struct segment_command_64 *linkedit = NULL;
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    uintptr_t cursor = (uintptr_t)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *segment = (const struct segment_command_64 *)lc;
            if (strcmp(segment->segname, SEG_LINKEDIT) == 0) linkedit = segment;
        } else if (lc->cmd == LC_SYMTAB) {
            symtab = (const struct symtab_command *)lc;
        } else if (lc->cmd == LC_DYSYMTAB) {
            dysymtab = (const struct dysymtab_command *)lc;
        }
        cursor += lc->cmdsize;
    }
    if (!linkedit || !symtab || !dysymtab || dysymtab->nindirectsyms == 0) return;

    uintptr_t linkeditBase = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    const struct nlist_64 *symbols = (const struct nlist_64 *)(linkeditBase + symtab->symoff);
    const char *strings = (const char *)(linkeditBase + symtab->stroff);
    const uint32_t *indirect = (const uint32_t *)(linkeditBase + dysymtab->indirectsymoff);

    cursor = (uintptr_t)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        cursor += lc->cmdsize;
        if (lc->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *segment = (const struct segment_command_64 *)lc;
        int readOnly;
        if (strcmp(segment->segname, "__DATA") == 0 || strcmp(segment->segname, "__AUTH") == 0) {
            readOnly = 0;
        } else if (strcmp(segment->segname, "__DATA_CONST") == 0 ||
                   strcmp(segment->segname, "__AUTH_CONST") == 0) {
            readOnly = 1;
        } else {
            continue;
        }
        const struct section_64 *sections = (const struct section_64 *)(segment + 1);
        for (uint32_t s = 0; s < segment->nsects; s++) {
            FLPatchSection(&sections[s], slide, readOnly, symbols, strings, indirect);
        }
    }
}

static int FLImageIsInApp(const struct mach_header *header) {
    Dl_info info;
    if (!gAppRootLength || !dladdr(header, &info) || !info.dli_fname) return 0;
    return strncmp(info.dli_fname, gAppRoot, gAppRootLength) == 0;
}

static void FLImageAdded(const struct mach_header *header, intptr_t slide) {
    if (header == gOwnImage || !FLImageIsInApp(header)) return;
    pthread_mutex_lock(&gLock);
    FLRebindImage(header, slide);
    pthread_mutex_unlock(&gLock);
}

void FLRebindSymbols(const FLRebinding *rebindings, size_t count) {
    static int started = 0;
    if (started || count == 0) return;
    started = 1;

    gRebindings = calloc(count, sizeof(FLRebinding));
    if (!gRebindings) return;
    memcpy(gRebindings, rebindings, count * sizeof(FLRebinding));
    gRebindingCount = count;
    for (size_t i = 0; i < count; i++) {
        if (gRebindings[i].original) *gRebindings[i].original = dlsym(RTLD_DEFAULT, gRebindings[i].name);
    }

    Dl_info own;
    if (dladdr((const void *)FLRebindSymbols, &own)) gOwnImage = (const struct mach_header *)own.dli_fbase;

    // The app bundle: everything up to and including the first "<name>.app/" in the main
    // executable's path. In an extension that is the containing app, so the app's own
    // frameworks are covered too.
    const char *executable = _dyld_get_image_name(0);
    const char *app = executable ? strstr(executable, ".app/") : NULL;
    if (app) {
        size_t length = (size_t)(app - executable) + 5;
        if (length < sizeof(gAppRoot)) {
            memcpy(gAppRoot, executable, length);
            gAppRoot[length] = 0;
            gAppRootLength = length;
        }
    }

    // Also runs at once for every image already loaded.
    _dyld_register_func_for_add_image(FLImageAdded);
}
