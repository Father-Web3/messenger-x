// FLSideload: keeps Meta's apps working after Feather re-signs them.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
//
// Keychain: iOS only accepts a keychain group the app's signature lists word for word. A
// certificate entry such as "ABCDE12345.*" is a pattern for the signing step, not a group iOS will
// match at run time. So every group Meta asks for that isn't listed exactly is sent to the app's
// default group: the one iOS itself uses when no group is given. It's found at launch by saving a
// test item without a group and reading back where it landed.
//
// App groups: each of Meta's groups (group.com.facebook.Messenger, ...) gets a folder of the same
// name inside the first app group the certificate does have, so the app and its extensions still
// share them. A named app-group settings suite (NSUserDefaults) is stored in its group's folder.
// This is the layout earlier Messenger X builds used, so data they left behind is found again.
#import "FLSideload.h"
#import "FLHook.h"
#import "FLLog.h"
#import "FLRebind.h"
#import <Security/Security.h>
#import <dlfcn.h>
#import <os/lock.h>

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;

static NSString *gTeamID;
static NSString *gApplicationID;
static NSArray<NSString *> *gKeychainEntitlement;   // the list as signed, patterns included
static NSArray<NSString *> *gKeychainExact;         // names iOS accepts as they are
static NSString *gDefaultKeychainGroup;             // nil: unknown, so the group is left out of queries
static NSString *gDefaultKeychainSource;
static NSMutableDictionary<NSString *, NSString *> *gKeychainMap;     // requested -> used
static NSMutableDictionary<NSString *, NSNumber *> *gKeychainUses;    // requested -> calls
static NSMutableDictionary<NSString *, NSNumber *> *gKeychainErrors;  // "call group status" -> count

static NSArray<NSString *> *gAppGroups;             // what the certificate allows
static NSMutableDictionary<NSString *, NSString *> *gAppGroupPaths;   // requested -> folder used
static NSMutableDictionary<NSString *, NSString *> *gAppGroupHow;     // requested -> explanation
static NSMutableDictionary<NSString *, NSString *> *gSuites;          // suite -> where its settings live

static NSString *const FLTokenGroup = @"com.apple.token";
static NSString *const FLNoGroup = @"(no group: iOS picks the default)";

#pragma mark - Entitlements

typedef CFTypeRef (*FLSecTaskCreateFromSelfFn)(CFAllocatorRef);
typedef CFTypeRef (*FLSecTaskCopyValueFn)(CFTypeRef, CFStringRef, CFErrorRef *);

id FLEntitlement(NSString *key) {
    static FLSecTaskCreateFromSelfFn createTask;
    static FLSecTaskCopyValueFn copyValue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        createTask = (FLSecTaskCreateFromSelfFn)dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
        copyValue = (FLSecTaskCopyValueFn)dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
    });
    if (!createTask || !copyValue) return nil;
    CFTypeRef task = createTask(kCFAllocatorDefault);
    if (!task) return nil;
    CFTypeRef value = copyValue(task, (__bridge CFStringRef)key, NULL);
    CFRelease(task);
    return CFBridgingRelease(value);
}

static NSArray<NSString *> *FLStringArray(id value) {
    if (![value isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (id item in value) {
        if ([item isKindOfClass:NSString.class]) [out addObject:item];
    }
    return out;
}

static NSString *FLTeamPrefix(NSString *identifier) {
    NSRange dot = [identifier rangeOfString:@"."];
    return dot.location == NSNotFound ? nil : [identifier substringToIndex:dot.location];
}

static BOOL FLIsPattern(NSString *group) {
    return [group containsString:@"*"];
}

#pragma mark - Keychain

static OSStatus (*FLOrigSecItemAdd)(CFDictionaryRef, CFTypeRef *);
static OSStatus (*FLOrigSecItemCopyMatching)(CFDictionaryRef, CFTypeRef *);
static OSStatus (*FLOrigSecItemUpdate)(CFDictionaryRef, CFDictionaryRef);
static OSStatus (*FLOrigSecItemDelete)(CFDictionaryRef);
static SecKeyRef (*FLOrigSecKeyCreateRandomKey)(CFDictionaryRef, CFErrorRef *);

/// Saves a test item without a group and reads back the group iOS put it in. Runs before the
/// rebinding, so these calls go straight to iOS.
static NSString *FLProbeDefaultKeychainGroup(OSStatus *outStatus) {
    NSDictionary *item = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"dev.fatherlab.keychain-probe",
        (__bridge id)kSecAttrAccount: @"probe",
    };
    NSMutableDictionary *add = [item mutableCopy];
    add[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    add[(__bridge id)kSecValueData] = [@"probe" dataUsingEncoding:NSUTF8StringEncoding];
    add[(__bridge id)kSecReturnAttributes] = @YES;
    CFTypeRef result = NULL;
    OSStatus status = SecItemAdd((__bridge CFDictionaryRef)add, &result);
    if (status == errSecDuplicateItem) {
        NSMutableDictionary *find = [item mutableCopy];
        find[(__bridge id)kSecReturnAttributes] = @YES;
        find[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
        status = SecItemCopyMatching((__bridge CFDictionaryRef)find, &result);
    }
    NSDictionary *attributes = CFBridgingRelease(result);
    SecItemDelete((__bridge CFDictionaryRef)item);
    if (outStatus) *outStatus = status;
    id group = status == errSecSuccess && [attributes isKindOfClass:NSDictionary.class]
        ? attributes[(__bridge id)kSecAttrAccessGroup] : nil;
    if (![group isKindOfClass:NSString.class] || [group length] == 0 || [group isEqualToString:FLTokenGroup]) return nil;
    return group;
}

/// Where the default group is remembered, for launches where the keychain is still locked.
static NSString *const FLSavedDefaultGroupKey = @"FatherLab.defaultKeychainGroup";

static void FLFindDefaultKeychainGroup(void) {
    OSStatus status = errSecSuccess;
    NSString *probed = FLProbeDefaultKeychainGroup(&status);
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (probed) {
        gDefaultKeychainGroup = probed;
        gDefaultKeychainSource = @"test item";
        if (![[defaults stringForKey:FLSavedDefaultGroupKey] isEqualToString:probed]) {
            [defaults setObject:probed forKey:FLSavedDefaultGroupKey];
        }
        return;
    }
    NSString *saved = [defaults stringForKey:FLSavedDefaultGroupKey];
    if (saved.length) {
        gDefaultKeychainGroup = saved;
        gDefaultKeychainSource = [NSString stringWithFormat:@"saved earlier (test item failed: %d)", (int)status];
        return;
    }
    gDefaultKeychainGroup = nil;
    gDefaultKeychainSource = [NSString stringWithFormat:@"unknown (test item failed: %d), group left out of queries", (int)status];
}

/// The group to use instead of `group`, or nil to leave the group out so iOS uses the default.
static NSString *FLChooseKeychainGroup(NSString *group) {
    if ([gKeychainExact containsObject:group]) return group;
    // The same name under this certificate's team, but only if the signature lists it exactly.
    NSRange dot = [group rangeOfString:@"."];
    if (dot.location != NSNotFound && gTeamID) {
        NSString *sameName = [gTeamID stringByAppendingString:[group substringFromIndex:dot.location]];
        if ([gKeychainExact containsObject:sameName]) return sameName;
    }
    return gDefaultKeychainGroup;
}

static NSString *FLMapKeychainGroup(NSString *group, BOOL *remove) {
    *remove = NO;
    if (![group isKindOfClass:NSString.class] || group.length == 0) return group;
    BOOL isNew = NO;
    os_unfair_lock_lock(&gLock);
    NSString *mapped = gKeychainMap[group];
    if (!mapped) {
        mapped = FLChooseKeychainGroup(group) ?: FLNoGroup;
        gKeychainMap[group] = mapped;
        isNew = YES;
    }
    gKeychainUses[group] = @(gKeychainUses[group].integerValue + 1);
    os_unfair_lock_unlock(&gLock);
    if (isNew && ![mapped isEqualToString:group]) FLLog(@"keychain: %@ -> %@", group, mapped);
    if ([mapped isEqualToString:FLNoGroup]) {
        *remove = YES;
        return nil;
    }
    return mapped;
}

static NSDictionary *FLRewriteKeychainQuery(NSDictionary *query) {
    if (![query isKindOfClass:NSDictionary.class]) return query;
    NSMutableDictionary *copy = nil;
    id group = query[(__bridge id)kSecAttrAccessGroup];
    if ([group isKindOfClass:NSString.class]) {
        BOOL remove = NO;
        NSString *mapped = FLMapKeychainGroup(group, &remove);
        if (remove || ![mapped isEqualToString:group]) {
            copy = [query mutableCopy];
            copy[(__bridge id)kSecAttrAccessGroup] = remove ? nil : mapped;
        }
    }
    // Keys created with SecKeyCreateRandomKey carry their group one level down.
    for (id key in @[ (__bridge id)kSecPrivateKeyAttrs, (__bridge id)kSecPublicKeyAttrs ]) {
        NSDictionary *inner = query[key];
        if (![inner isKindOfClass:NSDictionary.class]) continue;
        id innerGroup = inner[(__bridge id)kSecAttrAccessGroup];
        if (![innerGroup isKindOfClass:NSString.class]) continue;
        BOOL remove = NO;
        NSString *mapped = FLMapKeychainGroup(innerGroup, &remove);
        if (!remove && [mapped isEqualToString:innerGroup]) continue;
        if (!copy) copy = [query mutableCopy];
        NSMutableDictionary *innerCopy = [inner mutableCopy];
        innerCopy[(__bridge id)kSecAttrAccessGroup] = remove ? nil : mapped;
        copy[key] = innerCopy;
    }
    return copy ?: query;
}

static void FLNoteKeychainResult(const char *call, NSDictionary *query, OSStatus status) {
    // Not found, duplicate and "device locked" are ordinary answers, not problems.
    if (status == errSecSuccess || status == errSecItemNotFound || status == errSecDuplicateItem ||
        status == errSecInteractionNotAllowed) return;
    id group = [query isKindOfClass:NSDictionary.class] ? query[(__bridge id)kSecAttrAccessGroup] : nil;
    NSString *key = [NSString stringWithFormat:@"%s in %@: %d", call,
                     [group isKindOfClass:NSString.class] ? group : @"default group", (int)status];
    os_unfair_lock_lock(&gLock);
    NSInteger count = gKeychainErrors[key].integerValue + 1;
    gKeychainErrors[key] = @(count);
    os_unfair_lock_unlock(&gLock);
    if (count == 1) FLLog(@"keychain error: %@", key);
}

static OSStatus FLSecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    @autoreleasepool {
        NSDictionary *query = FLRewriteKeychainQuery((__bridge NSDictionary *)attributes);
        OSStatus status = FLOrigSecItemAdd((__bridge CFDictionaryRef)query, result);
        FLNoteKeychainResult("add", query, status);
        return status;
    }
}

static OSStatus FLSecItemCopyMatching(CFDictionaryRef q, CFTypeRef *result) {
    @autoreleasepool {
        NSDictionary *query = FLRewriteKeychainQuery((__bridge NSDictionary *)q);
        OSStatus status = FLOrigSecItemCopyMatching((__bridge CFDictionaryRef)query, result);
        FLNoteKeychainResult("read", query, status);
        return status;
    }
}

static OSStatus FLSecItemUpdate(CFDictionaryRef q, CFDictionaryRef changes) {
    @autoreleasepool {
        NSDictionary *query = FLRewriteKeychainQuery((__bridge NSDictionary *)q);
        NSDictionary *update = FLRewriteKeychainQuery((__bridge NSDictionary *)changes);
        OSStatus status = FLOrigSecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)update);
        FLNoteKeychainResult("update", query, status);
        return status;
    }
}

static OSStatus FLSecItemDelete(CFDictionaryRef q) {
    @autoreleasepool {
        NSDictionary *query = FLRewriteKeychainQuery((__bridge NSDictionary *)q);
        OSStatus status = FLOrigSecItemDelete((__bridge CFDictionaryRef)query);
        FLNoteKeychainResult("delete", query, status);
        return status;
    }
}

static SecKeyRef FLSecKeyCreateRandomKey(CFDictionaryRef parameters, CFErrorRef *error) {
    @autoreleasepool {
        NSDictionary *query = FLRewriteKeychainQuery((__bridge NSDictionary *)parameters);
        CFErrorRef localError = NULL;
        SecKeyRef key = FLOrigSecKeyCreateRandomKey((__bridge CFDictionaryRef)query, &localError);
        if (!key && localError) {
            FLNoteKeychainResult("create key", query, (OSStatus)CFErrorGetCode(localError));
        }
        if (error) {
            *error = localError;
        } else if (localError) {
            CFRelease(localError);
        }
        return key;
    }
}

#pragma mark - App groups

static IMP FLOrigContainerURL;
static IMP FLOrigInitWithSuite;
static IMP FLOrigInitWithSuiteContainer;

static NSURL *FLOriginalContainer(NSString *group) {
    NSFileManager *manager = NSFileManager.defaultManager;
    SEL selector = @selector(containerURLForSecurityApplicationGroupIdentifier:);
    if (FLOrigContainerURL) return ((NSURL *(*)(id, SEL, NSString *))FLOrigContainerURL)(manager, selector, group);
    return [manager containerURLForSecurityApplicationGroupIdentifier:group];
}

/// Gives a folder the layout of an app group container, which Meta's code expects.
static void FLPrepareContainer(NSURL *folder) {
    NSFileManager *manager = NSFileManager.defaultManager;
    for (NSString *sub in @[ @"Library/Caches", @"Library/Preferences" ]) {
        [manager createDirectoryAtURL:[folder URLByAppendingPathComponent:sub isDirectory:YES]
          withIntermediateDirectories:YES attributes:nil error:nil];
    }
}

/// The app group this app really has that Meta's groups are kept in: the first one in plain
/// alphabetical order whose folder iOS gives us, leaving out any with Meta's own names.
static NSURL *FLHomeGroup(NSString **name) {
    static NSURL *home;
    static NSString *homeName;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        for (NSString *group in gAppGroups) {
            if ([group hasPrefix:@"group.com.facebook."] || [group hasPrefix:@"group.com.metaplatforms."]) continue;
            [candidates addObject:group];
        }
        NSArray<NSString *> *sorted = [candidates sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [a compare:b options:NSLiteralSearch];
        }];
        for (NSString *group in sorted) {
            NSURL *url = FLOriginalContainer(group);
            if (url) {
                home = url;
                homeName = group;
                break;
            }
        }
    });
    if (name) *name = homeName;
    return home;
}

static NSURL *FLMappedContainer(NSString *group) {
    os_unfair_lock_lock(&gLock);
    NSString *known = gAppGroupPaths[group];
    os_unfair_lock_unlock(&gLock);
    if (known) return [NSURL fileURLWithPath:known isDirectory:YES];

    NSURL *folder = nil;
    NSString *how = nil;
    // 1. Some signers give each group a longer name of their own: use that one.
    NSString *prefix = [group stringByAppendingString:@"."];
    for (NSString *allowed in gAppGroups) {
        if (![allowed hasPrefix:prefix]) continue;
        NSURL *url = FLOriginalContainer(allowed);
        if (url) {
            folder = url;
            how = allowed;
            break;
        }
    }
    // 2. A folder named after the group inside the app group the certificate does have. The app
    //    and its extensions all land here, so they still share their data.
    if (!folder) {
        NSString *homeName = nil;
        NSURL *home = FLHomeGroup(&homeName);
        if (home) {
            folder = [home URLByAppendingPathComponent:group isDirectory:YES];
            how = [NSString stringWithFormat:@"a folder in %@", homeName];
        }
    }
    // 3. No app group at all: a folder in this app's own Library. Works, but isn't shared.
    if (!folder) {
        NSURL *library = [NSFileManager.defaultManager URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
        folder = [library URLByAppendingPathComponent:[@"FatherLab/Groups/" stringByAppendingString:group] isDirectory:YES];
        how = @"this process's own folder (not shared)";
    }
    FLPrepareContainer(folder);
    os_unfair_lock_lock(&gLock);
    gAppGroupPaths[group] = folder.path;
    gAppGroupHow[group] = how;
    os_unfair_lock_unlock(&gLock);
    FLLog(@"app group %@ -> %@", group, how);
    return folder;
}

static NSURL *FLContainerURL(NSFileManager *self, SEL _cmd, NSString *group) {
    NSURL *url = ((NSURL *(*)(id, SEL, NSString *))FLOrigContainerURL)(self, _cmd, group);
    if (url || ![group isKindOfClass:NSString.class] || group.length == 0) return url;
    return FLMappedContainer(group);
}

static void FLNoteSuite(NSString *suite, NSString *where) {
    BOOL isNew = NO;
    os_unfair_lock_lock(&gLock);
    if (!gSuites[suite]) {
        gSuites[suite] = where;
        isNew = YES;
    }
    os_unfair_lock_unlock(&gLock);
    if (isNew) FLLog(@"settings suite %@ -> %@", suite, where);
}

/// Foundation's own initializer for named settings, with the folder they're stored in. A suite
/// named after an app group this app doesn't have is stored in the group it was sent to instead.
static id FLInitWithSuiteContainer(NSUserDefaults *self, SEL _cmd, NSString *suite, NSURL *container) {
    if (!container && [suite isKindOfClass:NSString.class] && [suite hasPrefix:@"group."]) {
        if (FLOriginalContainer(suite)) {
            FLNoteSuite(suite, @"its own app group");
        } else {
            container = FLMappedContainer(suite);
            NSString *how = nil;
            os_unfair_lock_lock(&gLock);
            how = gAppGroupHow[suite];
            os_unfair_lock_unlock(&gLock);
            FLNoteSuite(suite, how ?: @"?");
        }
    }
    return ((id(*)(id, SEL, NSString *, NSURL *))FLOrigInitWithSuiteContainer)(self, _cmd, suite, container);
}

/// Used only when Foundation has no initializer that takes a folder: then suites are just noted.
static id FLInitWithSuite(NSUserDefaults *self, SEL _cmd, NSString *suite) {
    if ([suite isKindOfClass:NSString.class] && [suite hasPrefix:@"group."]) {
        FLNoteSuite(suite, FLOriginalContainer(suite) ? @"its own app group" : @"not redirected (iOS decides)");
    }
    return ((id(*)(id, SEL, NSString *))FLOrigInitWithSuite)(self, _cmd, suite);
}

NSURL *FLSharedDirectory(void) {
    static NSURL *folder;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURL *home = FLHomeGroup(NULL);
        if (!home) return;
        NSURL *url = [home URLByAppendingPathComponent:@"FatherLab" isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:url withIntermediateDirectories:YES attributes:nil error:nil];
        folder = url;
    });
    return folder;
}

#pragma mark - Start

BOOL FLInAppExtension(void) {
    return [NSBundle.mainBundle.bundlePath.pathExtension isEqualToString:@"appex"];
}

void FLSideloadStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gKeychainMap = [NSMutableDictionary dictionary];
        gKeychainUses = [NSMutableDictionary dictionary];
        gKeychainErrors = [NSMutableDictionary dictionary];
        gAppGroupPaths = [NSMutableDictionary dictionary];
        gAppGroupHow = [NSMutableDictionary dictionary];
        gSuites = [NSMutableDictionary dictionary];

        id appID = FLEntitlement(@"application-identifier");
        gApplicationID = [appID isKindOfClass:NSString.class] ? appID : nil;
        gKeychainEntitlement = FLStringArray(FLEntitlement(@"keychain-access-groups"));
        NSMutableArray<NSString *> *exact = [NSMutableArray array];
        for (NSString *group in gKeychainEntitlement) {
            if (!FLIsPattern(group)) [exact addObject:group];
        }
        gKeychainExact = exact;
        gTeamID = FLTeamPrefix(gApplicationID ?: @"");
        gAppGroups = FLStringArray(FLEntitlement(@"com.apple.security.application-groups"));
        FLFindDefaultKeychainGroup();

        FLLog(@"sideload: team %@, keychain entitlement [%@], default keychain group %@ (%@), app groups %@",
              gTeamID ?: @"?", [gKeychainEntitlement componentsJoinedByString:@", "], gDefaultKeychainGroup ?: @"unknown",
              gDefaultKeychainSource, gAppGroups.count ? [gAppGroups componentsJoinedByString:@", "] : @"none");

        FLRebinding rebindings[] = {
            { "SecItemAdd", (void *)FLSecItemAdd, (void **)&FLOrigSecItemAdd },
            { "SecItemCopyMatching", (void *)FLSecItemCopyMatching, (void **)&FLOrigSecItemCopyMatching },
            { "SecItemUpdate", (void *)FLSecItemUpdate, (void **)&FLOrigSecItemUpdate },
            { "SecItemDelete", (void *)FLSecItemDelete, (void **)&FLOrigSecItemDelete },
            { "SecKeyCreateRandomKey", (void *)FLSecKeyCreateRandomKey, (void **)&FLOrigSecKeyCreateRandomKey },
        };
        FLRebindSymbols(rebindings, sizeof(rebindings) / sizeof(rebindings[0]));

        FLHookInstanceMethod(NSFileManager.class, @selector(containerURLForSecurityApplicationGroupIdentifier:),
                             (IMP)FLContainerURL, &FLOrigContainerURL);
        SEL withContainer = NSSelectorFromString(@"_initWithSuiteName:container:");
        if ([NSUserDefaults instancesRespondToSelector:withContainer]) {
            FLHookInstanceMethod(NSUserDefaults.class, withContainer, (IMP)FLInitWithSuiteContainer, &FLOrigInitWithSuiteContainer);
        } else {
            FLLog(@"sideload: this iOS has no settings initializer with a folder, app-group settings stay where iOS puts them");
            FLHookInstanceMethod(NSUserDefaults.class, @selector(initWithSuiteName:), (IMP)FLInitWithSuite, &FLOrigInitWithSuite);
        }
    });
}

#pragma mark - Reports

NSString *FLSideloadKeychainSummary(void) {
    os_unfair_lock_lock(&gLock);
    NSUInteger errors = 0;
    for (NSNumber *count in gKeychainErrors.allValues) errors += count.unsignedIntegerValue;
    NSUInteger redirected = 0;
    for (NSString *group in gKeychainMap) {
        if (![gKeychainMap[group] isEqualToString:group]) redirected++;
    }
    os_unfair_lock_unlock(&gLock);
    if (errors) return [NSString stringWithFormat:@"%lu error%@, see diagnostics", (unsigned long)errors, errors == 1 ? @"" : @"s"];
    if (!gDefaultKeychainGroup) return @"Default group unknown, see diagnostics";
    if (redirected) return [NSString stringWithFormat:@"Working, %lu group%@ redirected", (unsigned long)redirected, redirected == 1 ? @"" : @"s"];
    return @"Working";
}

NSString *FLSideloadAppGroupSummary(void) {
    NSString *home = nil;
    FLHomeGroup(&home);
    if (home) return @"Shared with the extensions";
    if (gAppGroups.count == 0) return @"Not shared: the certificate has no app group";
    return @"Not shared: no app group is usable";
}

/// Top-level contents of the shared app group, so a report shows whether Messenger's data is
/// there. Long numbers (account IDs) are replaced by #.
static NSString *FLSharedContents(void) {
    NSURL *home = FLHomeGroup(NULL);
    if (!home) return @"  (no app group)\n";
    NSFileManager *manager = NSFileManager.defaultManager;
    NSArray<NSURL *> *items = [manager contentsOfDirectoryAtURL:home includingPropertiesForKeys:@[ NSURLIsDirectoryKey, NSURLFileSizeKey ]
                                                        options:0 error:nil];
    if (!items.count) return @"  (empty)\n";
    NSRegularExpression *digits = [NSRegularExpression regularExpressionWithPattern:@"[0-9]{5,}" options:0 error:nil];
    NSMutableString *out = [NSMutableString string];
    NSArray *sorted = [items sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent compare:b.lastPathComponent];
    }];
    NSUInteger shown = 0;
    for (NSURL *item in sorted) {
        if (++shown > 40) {
            [out appendFormat:@"  ... and %lu more\n", (unsigned long)(sorted.count - 40)];
            break;
        }
        NSString *name = item.lastPathComponent;
        name = [digits stringByReplacingMatchesInString:name options:0 range:NSMakeRange(0, name.length) withTemplate:@"#"];
        NSNumber *isDirectory = nil, *size = nil;
        [item getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
        [item getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        if (isDirectory.boolValue) {
            NSUInteger count = [manager contentsOfDirectoryAtPath:item.path error:nil].count;
            [out appendFormat:@"  %@/ (%lu items)\n", name, (unsigned long)count];
        } else {
            [out appendFormat:@"  %@ (%@)\n", name, [NSByteCountFormatter stringFromByteCount:size.longLongValue
                                                                                   countStyle:NSByteCountFormatterCountStyleFile]];
        }
    }
    return out;
}

NSString *FLSideloadReport(void) {
    NSMutableString *report = [NSMutableString string];
    [report appendFormat:@"Team ID: %@\n", gTeamID ?: @"unknown"];
    [report appendFormat:@"Application identifier: %@\n", gApplicationID ?: @"unknown"];
    id aps = FLEntitlement(@"aps-environment");
    [report appendFormat:@"Push (aps-environment): %@\n", aps ?: @"missing"];
    [report appendFormat:@"Keychain entitlement: %@\n",
     gKeychainEntitlement.count ? [gKeychainEntitlement componentsJoinedByString:@", "] : @"none"];
    [report appendFormat:@"Default keychain group: %@ (%@)\n", gDefaultKeychainGroup ?: @"unknown", gDefaultKeychainSource ?: @"?"];
    [report appendString:@"App groups:\n"];
    if (gAppGroups.count == 0) [report appendString:@"  none\n"];
    NSString *home = nil;
    FLHomeGroup(&home);
    for (NSString *group in gAppGroups) {
        [report appendFormat:@"  %@: %@%@\n", group, FLOriginalContainer(group) ? @"usable" : @"not usable",
         [group isEqualToString:home] ? @" (Meta's groups are kept here)" : @""];
    }
    os_unfair_lock_lock(&gLock);
    NSDictionary *map = [gKeychainMap copy], *uses = [gKeychainUses copy], *errors = [gKeychainErrors copy];
    NSDictionary *how = [gAppGroupHow copy], *suites = [gSuites copy];
    os_unfair_lock_unlock(&gLock);
    [report appendString:@"Keychain groups Meta's code asked for:\n"];
    if (map.count == 0) [report appendString:@"  none yet\n"];
    for (NSString *group in [map.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        [report appendFormat:@"  %@ -> %@ (%@ calls)\n", group, map[group], uses[group] ?: @0];
    }
    [report appendString:@"Keychain errors:\n"];
    if (errors.count == 0) [report appendString:@"  none\n"];
    for (NSString *key in [errors.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        [report appendFormat:@"  %@ (x%@)\n", key, errors[key]];
    }
    [report appendString:@"App groups Meta's code asked for that the certificate doesn't have:\n"];
    if (how.count == 0) [report appendString:@"  none yet\n"];
    for (NSString *group in [how.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        [report appendFormat:@"  %@ -> %@\n", group, how[group]];
    }
    [report appendString:@"App-group settings suites:\n"];
    if (suites.count == 0) [report appendString:@"  none yet\n"];
    for (NSString *suite in [suites.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        [report appendFormat:@"  %@ -> %@\n", suite, suites[suite]];
    }
    [report appendFormat:@"Shared app group contents:\n%@", FLSharedContents()];
    return report;
}
