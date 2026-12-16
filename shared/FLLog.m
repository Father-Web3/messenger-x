// FLLog: a small diagnostics log for Father Lab's tweaks.
// Copyright (C) 2026 Father Lab. SPDX-License-Identifier: GPL-3.0-only
#import "FLLog.h"
#import "FLSideload.h"

static NSString *gName = @"app";
static const unsigned long long FLLogMaxBytes = 400 * 1024;
static const unsigned long long FLLogKeepBytes = 200 * 1024;

static dispatch_queue_t FLLogQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("dev.fatherlab.log", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static NSArray<NSURL *> *FLLogFolders(void) {
    NSMutableArray<NSURL *> *folders = [NSMutableArray array];
    NSURL *shared = FLSharedDirectory();
    if (shared) [folders addObject:[shared URLByAppendingPathComponent:@"Logs" isDirectory:YES]];
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    if (caches) [folders addObject:[caches URLByAppendingPathComponent:@"FatherLab/Logs" isDirectory:YES]];
    return folders;
}

static NSURL *FLLogFile(NSString *name, BOOL create) {
    for (NSURL *folder in FLLogFolders()) {
        NSURL *file = [folder URLByAppendingPathComponent:[name stringByAppendingPathExtension:@"log"]];
        if (!create) {
            if ([NSFileManager.defaultManager fileExistsAtPath:file.path]) return file;
            continue;
        }
        if ([NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil]) {
            return file;
        }
    }
    return nil;
}

void FLLogSetName(NSString *name) {
    gName = [name copy];
}

void FLLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSDate *now = [NSDate date];
    NSString *name = gName;
    dispatch_async(FLLogQueue(), ^{
        static NSDateFormatter *formatter;
        if (!formatter) {
            formatter = [NSDateFormatter new];
            formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
        }
        NSString *line = [NSString stringWithFormat:@"%@ [%@] %@\n", [formatter stringFromDate:now], name, message];
        NSURL *file = FLLogFile(name, YES);
        if (!file) return;
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingToURL:file error:nil];
        if (!handle) {
            [data writeToURL:file atomically:NO];
            return;
        }
        unsigned long long size = [handle seekToEndOfFile];
        if (size > FLLogMaxBytes) {
            [handle closeFile];
            NSData *old = [NSData dataWithContentsOfURL:file];
            NSMutableData *trimmed = [[old subdataWithRange:NSMakeRange((NSUInteger)(old.length - FLLogKeepBytes), (NSUInteger)FLLogKeepBytes)] mutableCopy];
            [trimmed appendData:data];
            [trimmed writeToURL:file atomically:YES];
            return;
        }
        [handle writeData:data];
        [handle closeFile];
    });
}

NSString *FLLogContents(NSString *name) {
    __block NSString *text = @"";
    dispatch_sync(FLLogQueue(), ^{
        NSURL *file = FLLogFile(name, NO);
        if (file) text = [NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:nil] ?: @"";
    });
    return text;
}

void FLLogClear(void) {
    dispatch_sync(FLLogQueue(), ^{
        for (NSURL *folder in FLLogFolders()) {
            [NSFileManager.defaultManager removeItemAtURL:folder error:nil];
        }
    });
}
