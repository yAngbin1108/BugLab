// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
// 移植自 GestaltX 的 GXLaunchServicesDatabase（同为 GPL-3.0），只保留 Bundle ID → 数据容器 的部分。
#import "WCLSDatabase.h"
#import "WCLSParser.h"
#import "WCSandbox.h"
#include <sys/stat.h>
#include <sys/mount.h>
#include <sys/fsgetpath.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>

static NSString *const kStorePathKey = @"wclab.launchServicesStore";
static NSString *const kAppsRoot = @"/private/var/mobile/Containers/Data/Application/";

@implementation WCLSApp
@end

static NSString *WCLSNormalized(NSString *path) {
    return [path hasPrefix:@"/var/"] ? [@"/private" stringByAppendingString:path] : path;
}

/// 数据库在 InternalDaemon/<UUID>/Library/Caches/com.apple.LaunchServices-*.csstore，返回它所在的容器。
static NSString *WCLSStoreContainer(NSString *path) {
    NSString *root = @"/private/var/mobile/Containers/Data/InternalDaemon/";
    if (![path isKindOfClass:NSString.class] || ![path hasPrefix:root]) return nil;
    NSArray *parts = [[path substringFromIndex:root.length] componentsSeparatedByString:@"/"];
    if (parts.count != 4 || ![[NSUUID alloc] initWithUUIDString:parts[0]] ||
        ![parts[1] isEqual:@"Library"] || ![parts[2] isEqual:@"Caches"] ||
        ![parts[3] hasPrefix:@"com.apple.LaunchServices-"] || ![parts[3] hasSuffix:@".csstore"]) return nil;
    return [root stringByAppendingString:parts[0]];
}

static NSData *WCLSRead(NSString *path, NSUInteger limit) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return nil;
    struct stat before, after;
    if (fstat(fd, &before) || !S_ISREG(before.st_mode) || before.st_size <= 0 || (uint64_t)before.st_size > limit) {
        close(fd);
        return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)before.st_size];
    size_t position = 0;
    while (position < data.length) {
        ssize_t n = read(fd, (uint8_t *)data.mutableBytes + position, data.length - position);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { close(fd); return nil; }
        position += (size_t)n;
    }
    // 读的过程中文件被改写就不要这份。
    BOOL unchanged = fstat(fd, &after) == 0 && before.st_ino == after.st_ino && before.st_size == after.st_size &&
        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec;
    close(fd);
    return unchanged ? data : nil;
}

/// 从新到旧按 inode 反查路径找数据库：装 App 会重写它，所以它通常在最新的 inode 附近。
static NSString *WCLSFindStore(void) {
    NSString *probe = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    int fd = open(probe.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0600);
    struct stat info;
    struct statfs volume;
    BOOL valid = fd >= 0 && fstat(fd, &info) == 0 && fstatfs(fd, &volume) == 0;
    if (fd >= 0) { close(fd); unlink(probe.fileSystemRepresentation); }
    if (!valid || (uint64_t)info.st_ino > UINT64_MAX - 100000) return nil;
    uint64_t upper = (uint64_t)info.st_ino + 100000;
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 20;
    char buffer[4096];
    for (uint64_t inode = upper; inode > 0; inode--) {
        if (!(inode % 1024) && CFAbsoluteTimeGetCurrent() > deadline) break;
        if (fsgetpath(buffer, sizeof(buffer), &volume.f_fsid, inode) <= 0) continue;
        const char *file = strrchr(buffer, '/');
        if (!file || strncmp(file + 1, "com.apple.LaunchServices-", 25)) continue;
        NSString *path = WCLSNormalized([NSString stringWithUTF8String:buffer]);
        if (WCLSStoreContainer(path)) return path;
    }
    return nil;
}

NSArray<WCLSApp *> *WCLaunchServicesApps(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *path = [defaults stringForKey:kStorePathKey];
    NSString *container = WCLSStoreContainer(path);
    if (!container) {
        path = WCLSFindStore();
        container = WCLSStoreContainer(path);
    }
    if (!container) return @[];

    int64_t token = WCGrantAccess(container, nil);
    NSData *data = WCLSRead(path, 64 * 1024 * 1024);
    if (token >= 0) WCReleaseAccess(token);
    WCLSSnapshot *snapshot = data ? [WCLSParser decode:data] : nil;
    if (!snapshot) {
        // 数据库换了位置（系统更新后会重建），下次重新找。
        [defaults removeObjectForKey:kStorePathKey];
        return @[];
    }
    [defaults setObject:path forKey:kStorePathKey];

    NSMutableArray<WCLSApp *> *apps = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    [snapshot.containers enumerateKeysAndObjectsUsingBlock:^(NSString *folder, NSString *bundleID, BOOL *stop) {
        NSString *normalized = WCLSNormalized(folder);
        if (![normalized hasPrefix:kAppsRoot] || [seen containsObject:bundleID]) return;
        // 重装、更新过的 App 在数据库里会留着旧容器的记录，跳过已经不存在的目录（GestaltX 同样这么做）。
        struct stat attributes;
        if (lstat(normalized.fileSystemRepresentation, &attributes) != 0 && errno == ENOENT) return;
        [seen addObject:bundleID];
        WCLSApp *app = [WCLSApp new];
        app.bundleID = bundleID;
        app.name = snapshot.displayNames[bundleID] ?: snapshot.names[bundleID] ?: bundleID;
        app.container = normalized;
        app.bundlePath = snapshot.bundles[bundleID] ? WCLSNormalized(snapshot.bundles[bundleID]) : nil;
        app.bundleName = snapshot.names[bundleID];
        [apps addObject:app];
    }];
    return apps;
}
