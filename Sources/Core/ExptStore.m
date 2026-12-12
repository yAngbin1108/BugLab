// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  ExptStore.m
//

#import "ExptStore.h"
#import "WCSandbox.h"

#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <errno.h>

static const NSUInteger kMaxFileSize = 64 * 1024 * 1024;

NSString *const WCExptBackupSourceFile = @"source.txt";

@implementation WCExptStore

#pragma mark - 读写

+ (NSData *)readFile:(NSString *)path diagnostic:(NSString **)diag {
    NSString *dir = path.stringByDeletingLastPathComponent;
    NSString *name = path.lastPathComponent;
    NSString *method = nil;
    int64_t token = WCGrantAccess(dir, &method);
    if (token < 0) {
        if (diag) *diag = method;
        return nil;
    }
    int dfd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dfd < 0) {
        WCReleaseAccess(token);
        if (diag) *diag = [NSString stringWithFormat:NSLocalizedString(@"Couldn't open the folder, errno=%d", nil), errno];
        return nil;
    }
    NSData *data = nil;
    int fd = openat(dfd, name.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (diag) *diag = [NSString stringWithFormat:NSLocalizedString(@"Couldn't open the file, errno=%d", nil), errno];
    } else {
        NSMutableData *buffer = [NSMutableData data];
        char chunk[65536];
        ssize_t n;
        BOOL ok = YES;
        while ((n = read(fd, chunk, sizeof(chunk))) > 0) {
            [buffer appendBytes:chunk length:(NSUInteger)n];
            if (buffer.length > kMaxFileSize) { ok = NO; break; }
        }
        if (n < 0) ok = NO;
        if (ok) data = buffer;
        else if (diag) *diag = NSLocalizedString(@"Read failed or the file is too large", nil);
        close(fd);
    }
    close(dfd);
    WCReleaseAccess(token);
    return data;
}

+ (BOOL)writeData:(NSData *)data toPath:(NSString *)path diagnostic:(NSString **)diag {
    NSString *dir = path.stringByDeletingLastPathComponent;
    NSString *name = path.lastPathComponent;
    NSString *method = nil;
    int64_t token = WCGrantAccess(dir, &method);
    if (token < 0) {
        if (diag) *diag = method;
        return NO;
    }
    int dfd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dfd < 0) {
        WCReleaseAccess(token);
        if (diag) *diag = [NSString stringWithFormat:NSLocalizedString(@"Couldn't open the folder, errno=%d", nil), errno];
        return NO;
    }
    BOOL ok = NO;
    int fd = openat(dfd, name.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd < 0) {
        if (diag) *diag = [NSString stringWithFormat:NSLocalizedString(@"Couldn't open for writing, errno=%d", nil), errno];
    } else {
        const uint8_t *p = (const uint8_t *)data.bytes;
        NSUInteger remaining = data.length;
        ok = YES;
        while (remaining > 0) {
            ssize_t w = write(fd, p, remaining);
            if (w < 0) {
                if (errno == EINTR) continue;
                ok = NO;
                break;
            }
            if (w == 0) { ok = NO; break; }
            p += w;
            remaining -= (NSUInteger)w;
        }
        if (ok && fsync(fd) != 0) ok = NO;
        close(fd);
        if (!ok && diag) *diag = NSLocalizedString(@"Write failed", nil);
    }
    close(dfd);
    WCReleaseAccess(token);
    return ok;
}

#pragma mark - 备份

+ (NSString *)backupRoot {
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *root = [docs stringByAppendingPathComponent:@"Backups"];
    [NSFileManager.defaultManager createDirectoryAtPath:root
                            withIntermediateDirectories:YES attributes:nil error:nil];
    return root;
}

+ (NSArray<NSString *> *)listBackups {
    NSArray<NSString *> *names = [NSFileManager.defaultManager
                                  contentsOfDirectoryAtPath:[self backupRoot] error:nil];
    return [names sortedArrayUsingSelector:@selector(compare:)].reverseObjectEnumerator.allObjects;
}

+ (NSString *)sourceDirectoryOfBackup:(NSString *)backupName {
    NSString *path = [[[self backupRoot] stringByAppendingPathComponent:backupName]
                      stringByAppendingPathComponent:WCExptBackupSourceFile];
    NSString *dir = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    return dir.length ? dir : nil;
}

+ (BOOL)restoreFromBackup:(NSString *)backupName toDirectory:(NSString *)dir diagnostic:(NSString **)diag {
    NSMutableString *log = [NSMutableString string];
    NSString *folder = [[self backupRoot] stringByAppendingPathComponent:backupName];
    NSFileManager *files = NSFileManager.defaultManager;
    NSArray<NSString *> *names = [[files contentsOfDirectoryAtPath:folder error:nil]
        filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"self ENDSWITH '.cache'"]];
    if (!names.count) {
        if (diag) *diag = NSLocalizedString(@"This backup is empty or doesn't exist", nil);
        return NO;
    }
    BOOL all = YES;
    for (NSString *name in names) {
        NSData *data = [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:name]];
        if (!data) { [log appendFormat:NSLocalizedString(@"%@: couldn't read the backup\n", nil), name]; all = NO; continue; }
        NSString *writeDiag = nil;
        NSString *target = [dir stringByAppendingPathComponent:name];
        if ([self writeData:data toPath:target diagnostic:&writeDiag]) {
            [log appendFormat:NSLocalizedString(@"%@: restored\n", nil), name];
        } else {
            [log appendFormat:NSLocalizedString(@"%@: restore failed (%@)\n", nil), name, writeDiag ?: NSLocalizedString(@"unknown", nil)];
            all = NO;
        }
    }
    if (diag) *diag = log;
    return all;
}

@end
