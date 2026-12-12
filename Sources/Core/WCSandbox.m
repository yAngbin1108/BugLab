// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCSandbox.m
//  沙盒扩展获取 + 微信数据容器定位。
//
//  App Group 的选择与授权流程对齐 GestaltX 的可用实现：
//    1. 先取「生效签名」里的 App Group（SecTask），取不到就解析 Mach-O 内嵌签名；
//    2. 逐个 Group、逐个 flag 组合去试，而不是押注在第一个上；
//    3. -4（软链没建起来）时补建 Library/Caches 再重试；
//    4. 记住成功的 Group，后续授权直接复用。
//

#import "WCSandbox.h"
#import "WCLSDatabase.h"
#import "worse_query.h"
#import "WCHotd0g.h"

#include <dlfcn.h>
#include <objc/message.h>
#include <sys/stat.h>
#include <sys/fsgetpath.h>
#include <sys/syscall.h>
#include <sys/mount.h>
#include <sys/sysctl.h>
#include <dirent.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/fat.h>
#include <libkern/OSByteOrder.h>

static NSString *const kOverrideKey = @"wclab.appGroupOverride";
static NSString *const kAppsRoot = @"/private/var/mobile/Containers/Data/Application";

static NSString *WCLastGoodGroup;   // 只在授权串行调用里读写
static NSString *WCPreferredContainerPath;   // 多开时选中的微信容器
NSString *WCPreferredContainer(void);

static void WCSandboxLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void WCSandboxLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSLog(@"[WCSandbox] %@", message);
    [[NSNotificationCenter defaultCenter] postNotificationName:@"WCLab.sandbox.log"
                                                        object:nil
                                                      userInfo:@{@"message": message}];
}

#pragma mark - 生效签名里的 App Group

static id WCCopyEntitlement(NSString *key) {
    void *security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
    if (!security) return nil;
    typedef void *(*create_fn)(CFAllocatorRef);
    typedef CFTypeRef (*copy_fn)(void *, CFStringRef, CFErrorRef *);
    create_fn createTask = (create_fn)dlsym(security, "SecTaskCreateFromSelf");
    copy_fn copyValue = (copy_fn)dlsym(security, "SecTaskCopyValueForEntitlement");
    id value = nil;
    if (createTask && copyValue) {
        void *task = createTask(kCFAllocatorDefault);
        if (task) {
            CFTypeRef raw = copyValue(task, (__bridge CFStringRef)key, NULL);
            value = CFBridgingRelease(raw);
            CFRelease(task);
        }
    }
    dlclose(security);
    return value;
}

static NSArray<NSString *> *WCStringsFromEntitlement(id value) {
    NSMutableArray<NSString *> *groups = [NSMutableArray array];
    if ([value isKindOfClass:NSString.class]) [groups addObject:value];
    if ([value isKindOfClass:NSArray.class]) {
        for (id item in value) {
            if ([item isKindOfClass:NSString.class] && [item length]) [groups addObject:item];
        }
    }
    return groups;
}

NSArray<NSString *> *WCEntitledAppGroups(void) {
    return WCStringsFromEntitlement(WCCopyEntitlement(@"com.apple.security.application-groups"));
}

#pragma mark - Mach-O 内嵌签名解析（SecTask 取不到时的兜底）

static BOOL WCRange(NSUInteger offset, NSUInteger length, NSUInteger size) {
    return offset <= size && length <= size - offset;
}
static uint32_t WCRead32(const uint8_t *p, NSUInteger offset) {
    uint32_t value; memcpy(&value, p + offset, sizeof(value)); return value;
}
static uint64_t WCRead64(const uint8_t *p, NSUInteger offset) {
    uint64_t value; memcpy(&value, p + offset, sizeof(value)); return value;
}

static NSDictionary *WCSignatureEntitlements(const uint8_t *bytes, NSUInteger size) {
    if (size < 12 || OSSwapBigToHostInt32(WCRead32(bytes, 0)) != 0xfade0cc0) return nil;
    NSUInteger total = OSSwapBigToHostInt32(WCRead32(bytes, 4));
    NSUInteger count = OSSwapBigToHostInt32(WCRead32(bytes, 8));
    if (total < 12 || total > size || count > (total - 12) / 8) return nil;
    for (NSUInteger i = 0; i < count; i++) {
        NSUInteger offset = OSSwapBigToHostInt32(WCRead32(bytes, 12 + i * 8 + 4));
        if (!WCRange(offset, 8, total)) continue;
        uint32_t magic = OSSwapBigToHostInt32(WCRead32(bytes, offset));
        NSUInteger length = OSSwapBigToHostInt32(WCRead32(bytes, offset + 4));
        if (magic != 0xfade7171 || length < 8 || !WCRange(offset, length, total)) continue;
        NSData *plist = [NSData dataWithBytes:bytes + offset + 8 length:length - 8];
        id value = [NSPropertyListSerialization propertyListWithData:plist
                                                             options:NSPropertyListImmutable
                                                              format:NULL
                                                               error:nil];
        if ([value isKindOfClass:NSDictionary.class]) return value;
    }
    return nil;
}

static NSDictionary *WCThinEntitlements(const uint8_t *bytes, NSUInteger size) {
    if (size < sizeof(struct mach_header)) return nil;
    uint32_t magic = WCRead32(bytes, 0);
    BOOL is64 = magic == MH_MAGIC_64;
    if (!is64 && magic != MH_MAGIC) return nil;
    NSUInteger headerSize = is64 ? sizeof(struct mach_header_64) : sizeof(struct mach_header);
    if (size < headerSize) return nil;
    uint32_t count = WCRead32(bytes, 16), commandBytes = WCRead32(bytes, 20);
    if (!WCRange(headerSize, commandBytes, size) || count > commandBytes / sizeof(struct load_command)) return nil;
    NSUInteger cursor = headerSize, end = headerSize + commandBytes;
    for (uint32_t i = 0; i < count; i++) {
        if (!WCRange(cursor, sizeof(struct load_command), end)) return nil;
        uint32_t command = WCRead32(bytes, cursor), length = WCRead32(bytes, cursor + 4);
        if (length < sizeof(struct load_command) || !WCRange(cursor, length, end)) return nil;
        if (command == LC_CODE_SIGNATURE) {
            if (length < sizeof(struct linkedit_data_command)) return nil;
            NSUInteger offset = WCRead32(bytes, cursor + 8), signatureSize = WCRead32(bytes, cursor + 12);
            if (!WCRange(offset, signatureSize, size)) return nil;
            return WCSignatureEntitlements(bytes + offset, signatureSize);
        }
        cursor += length;
    }
    return nil;
}

static NSDictionary *WCEntitlementsInMachOData(NSData *data) {
    const uint8_t *bytes = data.bytes;
    NSUInteger size = data.length;
    if (size < sizeof(struct fat_header)) return nil;
    NSDictionary *thin = WCThinEntitlements(bytes, size);
    if (thin) return thin;
    uint32_t magic = OSSwapBigToHostInt32(WCRead32(bytes, 0));
    BOOL is64 = magic == FAT_MAGIC_64;
    if (!is64 && magic != FAT_MAGIC) return nil;
    NSUInteger count = OSSwapBigToHostInt32(WCRead32(bytes, 4));
    NSUInteger stride = is64 ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
    if (count > (size - sizeof(struct fat_header)) / stride) return nil;
    const struct mach_header *loaded = _dyld_get_image_header(0);
    for (NSUInteger i = 0; i < count; i++) {
        NSUInteger item = sizeof(struct fat_header) + i * stride;
        cpu_type_t cpu = (cpu_type_t)OSSwapBigToHostInt32(WCRead32(bytes, item));
        cpu_subtype_t subtype = (cpu_subtype_t)OSSwapBigToHostInt32(WCRead32(bytes, item + 4));
        if (loaded && (cpu != loaded->cputype ||
                       (subtype & ~CPU_SUBTYPE_MASK) != (loaded->cpusubtype & ~CPU_SUBTYPE_MASK))) continue;
        uint64_t offset = is64 ? OSSwapBigToHostInt64(WCRead64(bytes, item + 8))
                               : OSSwapBigToHostInt32(WCRead32(bytes, item + 8));
        uint64_t length = is64 ? OSSwapBigToHostInt64(WCRead64(bytes, item + 16))
                               : OSSwapBigToHostInt32(WCRead32(bytes, item + 12));
        if (offset > NSUIntegerMax || length > NSUIntegerMax ||
            !WCRange((NSUInteger)offset, (NSUInteger)length, size)) continue;
        NSDictionary *value = WCThinEntitlements(bytes + offset, (NSUInteger)length);
        if (value) return value;
    }
    return nil;
}

static NSArray<NSString *> *WCSignedAppGroupsFallback(void) {
    const char *mainImage = _dyld_get_image_name(0);
    NSString *path = mainImage ? [NSString stringWithUTF8String:mainImage] : NSBundle.mainBundle.executablePath;
    NSData *binary = path ? [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil] : nil;
    NSDictionary *entitlements = binary ? WCEntitlementsInMachOData(binary) : nil;
    return WCStringsFromEntitlement(entitlements[@"com.apple.security.application-groups"]);
}

#pragma mark - 候选 Group

NSString *WCAppGroupOverride(void) {
    NSString *value = [NSUserDefaults.standardUserDefaults stringForKey:kOverrideKey];
    value = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return value.length ? value : nil;
}

void WCSetAppGroupOverride(NSString *_Nullable group) {
    NSString *value = [group stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (value.length) {
        [NSUserDefaults.standardUserDefaults setObject:value forKey:kOverrideKey];
    } else {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kOverrideKey];
    }
    WCLastGoodGroup = nil;
}

NSArray<NSString *> *WCAppGroupCandidates(void) {
    NSMutableOrderedSet<NSString *> *ordered = [NSMutableOrderedSet orderedSet];
    NSString *override = WCAppGroupOverride();
    if (override) [ordered addObject:override];
    if (WCLastGoodGroup) [ordered addObject:WCLastGoodGroup];

    // 只用签名里真实存在的 Group：不内置任何 group 名字，也不按 bundle id 编一个出来。
    // 自签名没有 Group 时这里就是空的——hotd0g 通道本来也不需要 Group。
    NSMutableArray<NSString *> *signedGroups = [NSMutableArray array];
    [signedGroups addObjectsFromArray:WCEntitledAppGroups()];
    if (!signedGroups.count) [signedGroups addObjectsFromArray:WCSignedAppGroupsFallback()];
    for (NSString *group in signedGroups) [ordered addObject:group];

    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (NSString *group in ordered) {
        if (group.length && ![result containsObject:group]) [result addObject:group];
    }
    return result;
}

NSArray<NSString *> *WCUsableAppGroups(void) {
    NSMutableArray<NSString *> *usable = [NSMutableArray array];
    for (NSString *group in WCAppGroupCandidates()) {
        if ([NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group]) {
            [usable addObject:group];
        }
    }
    return usable;
}

NSString *WCResolvedAppGroup(void) {
    if (WCLastGoodGroup) return WCLastGoodGroup;
    NSString *override = WCAppGroupOverride();
    if (override && [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:override]) {
        return override;
    }
    return WCUsableAppGroups().firstObject;
}

#pragma mark - 授权

static NSString *WCDescribe(int64_t code) {
    switch (code) {
        case -1: return @"group unavailable";
        case -2: return @"API missing";
        case -3: return @"query create failed";
        case -4: return @"symlink failed";
        case -5: return @"query rejected";
        case -6: return @"no token";
        case -8: return @"token does not open target";
        case -255: return @"target missing";
        default: return [NSString stringWithFormat:@"%lld", code];
    }
}

static BOOL WCEnsureGroupCaches(NSString *group) {
    NSURL *root = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
    if (!root) return NO;
    NSURL *caches = [root URLByAppendingPathComponent:@"Library/Caches"];
    return [NSFileManager.defaultManager createDirectoryAtURL:caches
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:nil];
}

static BOOL WCTargetOpens(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd >= 0) { close(fd); return YES; }
    return errno != EPERM;
}

/// 巨魔装包签了 no-sandbox 这类越沙盒 entitlement 后，进程不走沙盒扩展
/// 也能直接读写别的容器。这个哨兵 handle 表示「本来就有权限，没有扩展可释放」。
#define WC_DIRECT_HANDLE INT64_MAX

/// 目标路径现在是不是就能直接打开。能打开说明已在沙盒之外（巨魔越沙盒装包）；
/// 自签名下跨容器会 EPERM，返回 NO 让上层回退到 worse_query 逃逸。只认真正成功，
/// 不像 WCTargetOpens 那样把非 EPERM 的失败也当成放行。
static BOOL WCDirectlyAccessible(NSString *path) {
    if (!path.length) return NO;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd >= 0) { close(fd); return YES; }
    if (errno == ENOTDIR) return access(path.fileSystemRepresentation, R_OK) == 0;
    return NO;
}

/// hotd0g 通道：不需要 App Group。能到 /private/var/mobile/{Containers,Media}，
/// 微信容器就在里面，所以自签名没有 Group、或者 worse_query 被修掉的系统上靠它。
static int64_t WCGrantViaHotd0g(NSString *path, NSMutableArray<NSString *> *attempts) {
    if (!WCHotd0gCanReach(path)) return -1;
    NSString *method = nil;
    int64_t handle = WCHotd0gGrant(path, &method);
    if (handle >= 0 && WCTargetOpens(path)) {
        if (attempts) [attempts insertObject:@"hotd0g: ok" atIndex:0];
        return handle;
    }
    if (handle >= 0) {
        WCHotd0gRelease(handle);
        method = @"token does not open target";
    }
    if (attempts) [attempts addObject:[NSString stringWithFormat:@"hotd0g: %@", method ?: @"failed"]];
    return -1;
}

static NSString *const kEscaperKey = @"wclab.escaper";

WCEscaperMethod WCEscaperMethodSelected(void) {
    NSNumber *stored = [NSUserDefaults.standardUserDefaults objectForKey:kEscaperKey];
    // 没设置过就是 hotd0g：它不需要 App Group，自签名也能跑。
    return stored.integerValue == WCEscaperMethodWorseQuery ? WCEscaperMethodWorseQuery : WCEscaperMethodHotd0g;
}

void WCSetEscaperMethod(WCEscaperMethod method) {
    [NSUserDefaults.standardUserDefaults setInteger:(method == WCEscaperMethodWorseQuery
                                                    ? WCEscaperMethodWorseQuery : WCEscaperMethodHotd0g)
                                             forKey:kEscaperKey];
    // 换通道时把上一条通道的连接/载体清掉。
    WCHotd0gReset();
    WCLastGoodGroup = nil;
}

NSString *WCEscaperMethodName(WCEscaperMethod method) {
    return method == WCEscaperMethodWorseQuery ? @"worse_query" : @"hotd0g";
}

/// 逐个 Group / flag 组合尝试，返回第一个真正能打开 target 的 handle。
static int64_t WCGrantViaGroups(NSString *path, NSMutableArray<NSString *> *attempts) {
    NSArray<NSString *> *usable = WCUsableAppGroups();
    if (!usable.count) {
        // 选的是 hotd0g 时这条通道根本不需要 Group，别把它报成错误。
        if (attempts) {
            [attempts addObject:WCEscaperMethodSelected() == WCEscaperMethodHotd0g
                ? NSLocalizedString(@"App Group unavailable (not needed by hotd0g)", nil)
                : NSLocalizedString(@"No usable App Group (none in the signature, or its container doesn't exist)", nil)];
        }
        return -1;
    }
    for (NSString *group in usable) {
        for (int pass = 0; pass < 2; ++pass) {
            BOOL alt = (pass == 1);
            NSString *label = [NSString stringWithFormat:@"%@/%@", group, alt ? @"alt" : @"std"];
            int64_t handle = worse_query(path, group, alt, false);
            if (handle == -4) {
                // 软链建不起来通常是 Group 容器里还没有 Library/Caches。
                WCEnsureGroupCaches(group);
                handle = worse_query(path, group, alt, false);
            }
            if (handle >= 0) {
                if (WCTargetOpens(path)) {
                    WCLastGoodGroup = group;
                    if (attempts) [attempts insertObject:[NSString stringWithFormat:@"%@: ok", label] atIndex:0];
                    return handle;
                }
                worse_query_release(handle);
                handle = -8;
            }
            if (attempts) [attempts addObject:[NSString stringWithFormat:@"%@: %@", label, WCDescribe(handle)]];
            if (handle == -2) break; // 系统没有这套 API，换 flag 也没用
        }
    }
    return -1;
}

static int64_t WCGrantAccessVerbose(NSString *path, NSMutableArray<NSString *> *attempts) {
    if (WCDirectlyAccessible(path)) {
        if (attempts) [attempts insertObject:NSLocalizedString(@"direct: ok (outside the sandbox, no extension needed)", nil) atIndex:0];
        return WC_DIRECT_HANDLE;
    }
    // 选中的通道先试；失败再试另一条，不把用户锁死在一条坏路上。
    BOOL hotd0gFirst = WCEscaperMethodSelected() == WCEscaperMethodHotd0g;
    if (hotd0gFirst) {
        int64_t hot = WCGrantViaHotd0g(path, attempts);
        if (hot >= 0) return hot;
    }
    int64_t viaGroups = WCGrantViaGroups(path, attempts);
    if (viaGroups >= 0) return viaGroups;
    if (!hotd0gFirst) {
        int64_t hot = WCGrantViaHotd0g(path, attempts);
        if (hot >= 0) return hot;
    }
    return -1;
}

int64_t WCGrantAccess(NSString *path, NSString *_Nullable *_Nullable method) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0 && errno == ENOENT) {
        if (method) *method = WCDescribe(-255);
        return -1;
    }
    NSMutableArray<NSString *> *attempts = [NSMutableArray array];
    int64_t handle = WCGrantAccessVerbose(path, attempts);
    if (method) *method = [attempts componentsJoinedByString:@"; "];
    return handle;
}

void WCReleaseAccess(int64_t handle) {
    if (handle == WC_DIRECT_HANDLE) return; // 直接访问没有扩展可放
    worse_query_release(handle);
}

BOOL WCSetCacheFilesLocked(NSString *dir, BOOL locked) {
    if (!dir.length) return NO;
    BOOL ok = YES;
    for (NSString *name in @[@"exptappkey.cache", @"exptappitem.cache"]) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        struct stat info;
        if (lstat(path.fileSystemRepresentation, &info) != 0) { ok = NO; continue; }
        u_int32_t flags = locked ? (info.st_flags | UF_IMMUTABLE) : (info.st_flags & ~UF_IMMUTABLE);
        if (flags != info.st_flags && chflags(path.fileSystemRepresentation, flags) != 0) ok = NO;
    }
    return ok;
}

BOOL WCCacheFilesLocked(NSString *dir) {
    if (!dir.length) return NO;
    NSString *path = [dir stringByAppendingPathComponent:@"exptappkey.cache"];
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) != 0) return NO;
    return (info.st_flags & UF_IMMUTABLE) != 0;
}

BOOL WCProcessIsRunning(NSString *name) {
    if (!name.length) return NO;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return NO;
    NSMutableData *buffer = [NSMutableData dataWithLength:size];
    if (sysctl(mib, 4, buffer.mutableBytes, &size, NULL, 0) != 0) return NO;
    struct kinfo_proc *procs = (struct kinfo_proc *)buffer.mutableBytes;
    size_t count = size / sizeof(struct kinfo_proc);
    const char *target = name.UTF8String;
    for (size_t i = 0; i < count; i++) {
        const char *comm = procs[i].kp_proc.p_comm;
        if (comm && strcmp(comm, target) == 0) return YES;
    }
    return NO;
}

#pragma mark - 诊断

NSString *WCAppGroupDiagnostics(void) {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"Bundle ID: %@\n", NSBundle.mainBundle.bundleIdentifier ?: @"?"];
    NSString *override = WCAppGroupOverride();
    [out appendFormat:NSLocalizedString(@"Set manually: %@\n", nil), override ?: NSLocalizedString(@"(none)", nil)];
    [out appendFormat:NSLocalizedString(@"Worked before: %@\n", nil), WCLastGoodGroup ?: NSLocalizedString(@"(none)", nil)];

    NSArray<NSString *> *effective = WCEntitledAppGroups();
    NSArray<NSString *> *embedded = WCSignedAppGroupsFallback();
    [out appendFormat:NSLocalizedString(@"Groups in effective signature (%lu): %@\n", nil), (unsigned long)effective.count,
     effective.count ? [effective componentsJoinedByString:@", "] : NSLocalizedString(@"empty", nil)];
    [out appendFormat:NSLocalizedString(@"Groups in embedded signature (%lu): %@\n", nil), (unsigned long)embedded.count,
     embedded.count ? [embedded componentsJoinedByString:@", "] : NSLocalizedString(@"empty", nil)];

    [out appendString:NSLocalizedString(@"\nCandidates and containers:\n", nil)];
    for (NSString *group in WCAppGroupCandidates()) {
        NSURL *url = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
        [out appendFormat:@"  %@ %@\n", url ? @"✓" : @"✗", group];
        if (url) [out appendFormat:@"      %@\n", url.path];
    }

    NSMutableArray<NSString *> *attempts = [NSMutableArray array];
    int64_t handle = WCGrantAccessVerbose(@"/private/var/mobile/Library", attempts);
    if (handle >= 0) WCReleaseAccess(handle);
    [out appendFormat:NSLocalizedString(@"\nAccess to /private/var/mobile/Library: %@\n", nil), handle >= 0 ? NSLocalizedString(@"succeeded", nil) : NSLocalizedString(@"failed", nil)];
    for (NSString *line in attempts) [out appendFormat:@"  %@\n", line];

    [attempts removeAllObjects];
    NSString *container = nil;
    handle = -1;
    NSString *probe = WCPreferredContainer();
    if (probe) {
        handle = WCGrantAccessVerbose(probe, attempts);
        container = probe;
    }
    [out appendFormat:NSLocalizedString(@"\nWeChat container: %@\n", nil), container ?: NSLocalizedString(@"Not Found", nil)];
    for (NSString *line in attempts) [out appendFormat:@"  %@\n", line];
    if (handle >= 0) WCReleaseAccess(handle);

    NSFileManager *files = NSFileManager.defaultManager;
    for (NSString *group in WCUsableAppGroups()) {
        NSURL *root = [files containerURLForSecurityApplicationGroupIdentifier:group];
        NSURL *caches = [root URLByAppendingPathComponent:@"Library/Caches"];
        struct stat info;
        if (lstat(caches.fileSystemRepresentation, &info) == 0) {
            [out appendFormat:NSLocalizedString(@"\nLibrary/Caches of %@: %@\n", nil), group,
             S_ISLNK(info.st_mode) ? NSLocalizedString(@"symlink (not cleaned up last time)", nil) : (S_ISDIR(info.st_mode) ? NSLocalizedString(@"folder", nil) : NSLocalizedString(@"other type", nil))];
        } else {
            [out appendFormat:NSLocalizedString(@"\nLibrary/Caches of %@: missing\n", nil), group];
        }
    }
    // 侧载版真正断在哪一步只有这里看得见：连接 → 控制调用 → 载体 → 各条路由。
    [out appendFormat:@"\n%@\n%@", WCHotd0gDiagnostics(), WCHotd0gSelfTest()];
    return out;
}

#pragma mark - 递归查找 mmexpt

typedef struct {
    NSMutableArray<NSString *> *exptDirs;
    NSMutableArray<NSString *> *exptish;
    NSMutableString *tree;
    NSUInteger treeLines;
    NSUInteger budget;
    NSUInteger visited;
    NSUInteger dirs;
    NSUInteger openFailed;
    NSUInteger depthLimited;
    NSTimeInterval deadline;
    BOOL timedOut;
    BOOL budgetHit;
} WCTreeScan;

static const NSUInteger kTreeLineLimit = 400;
static const int kMaxDepth = 12;

/// 读容器自己的 metadata，确认这个 UUID 到底属于谁。
/// 用 open/read 而不是 NSData 映射，绕开带点前缀文件的读取限制。
static NSString *WCContainerIdentity(NSString *container) {
    NSString *meta = [container stringByAppendingPathComponent:
                      @".com.apple.mobile_container_manager.metadata.plist"];
    int fd = open(meta.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return [NSString stringWithFormat:NSLocalizedString(@"(can't open metadata, errno=%d %s)", nil), errno, strerror(errno)];
    uint8_t buffer[65536];
    ssize_t got = read(fd, buffer, sizeof(buffer));
    close(fd);
    if (got <= 0) return NSLocalizedString(@"(can't read metadata)", nil);
    NSData *data = [NSData dataWithBytes:buffer length:(NSUInteger)got];
    NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:data
                                                                   options:NSPropertyListImmutable
                                                                    format:NULL
                                                                     error:nil];
    NSString *identifier = [plist isKindOfClass:NSDictionary.class] ? plist[@"MCMMetadataIdentifier"] : nil;
    return identifier.length ? identifier : NSLocalizedString(@"(no identifier)", nil);
}

/// 列出一层目录里的文件（名字+大小），用于确认实验目录里还有哪些落盘文件。
static NSString *WCFileListing(NSString *dir, NSUInteger limit) {
    DIR *stream = opendir(dir.fileSystemRepresentation);
    if (!stream) return [NSString stringWithFormat:NSLocalizedString(@"can't open, errno=%d", nil), errno];
    NSMutableArray<NSString *> *items = [NSMutableArray array];
    struct dirent *entry;
    while ((entry = readdir(stream)) != NULL && items.count < limit) {
        const char *raw = entry->d_name;
        if (raw[0] == '.') continue;
        NSString *name = [NSString stringWithUTF8String:raw];
        if (!name.length) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        struct stat info;
        if (lstat(full.fileSystemRepresentation, &info) == 0 && S_ISREG(info.st_mode)) {
            [items addObject:[NSString stringWithFormat:@"%@(%lldB)", name, (long long)info.st_size]];
        } else if (S_ISDIR(info.st_mode)) {
            [items addObject:[name stringByAppendingString:@"/"]];
        }
    }
    closedir(stream);
    return items.count ? [items componentsJoinedByString:@", "] : NSLocalizedString(@"(empty)", nil);
}

static BOOL WCNameHasExpt(NSString *name) {
    return [name rangeOfString:@"expt" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

/// 列一层目录，用于确认我们到底进到了谁的容器。
static NSString *WCRootListing(NSString *dir, NSUInteger limit) {
    DIR *d = opendir(dir.fileSystemRepresentation);
    if (!d) return [NSString stringWithFormat:NSLocalizedString(@"opendir failed, errno=%d (%s)", nil), errno, strerror(errno)];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    struct dirent *entry;
    while ((entry = readdir(d)) != NULL && names.count < limit) {
        NSString *name = [NSString stringWithUTF8String:entry->d_name];
        if (name.length) [names addObject:entry->d_type == DT_DIR ? [name stringByAppendingString:@"/"] : name];
    }
    closedir(d);
    return names.count ? [names componentsJoinedByString:@", "] : NSLocalizedString(@"(empty folder)", nil);
}

static void WCScanTree(WCTreeScan *s, NSString *dir, int depth) {
    if (s->timedOut || s->budgetHit) return;
    if (depth > kMaxDepth) { s->depthLimited++; return; }

    DIR *d = opendir(dir.fileSystemRepresentation);
    if (!d) {
        s->openFailed++;
        if (depth <= 1) {
            [s->tree appendFormat:@"%@opendir failed, errno=%d (%s)\n",
             [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0],
             errno, strerror(errno)];
        }
        return;
    }
    s->dirs++;

    struct dirent *entry;
    while ((entry = readdir(d)) != NULL) {
        if (s->timedOut || s->budgetHit) break;
        const char *raw = entry->d_name;
        if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;

        if (s->budget == 0) { s->budgetHit = YES; break; }
        s->budget--;
        s->visited++;
        if ((s->visited & 2047) == 0 &&
            NSProcessInfo.processInfo.systemUptime > s->deadline) {
            s->timedOut = YES;
            break;
        }

        NSString *name = [NSString stringWithUTF8String:raw];
        if (!name.length) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];

        BOOL isDir = NO, isLink = NO;
        if (entry->d_type == DT_DIR) {
            isDir = YES;
        } else if (entry->d_type == DT_LNK) {
            isLink = YES;
        } else if (entry->d_type == DT_UNKNOWN) {
            struct stat st;
            if (lstat(full.fileSystemRepresentation, &st) == 0) {
                isDir = S_ISDIR(st.st_mode);
                isLink = S_ISLNK(st.st_mode);
            }
        }

        if (isDir && [name isEqualToString:@"mmexpt"]) {
            [s->exptDirs addObject:full];
            [s->tree appendFormat:@"%@★ %@  ← experiment folder\n",
             [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0], name];
            s->treeLines++;
            continue;
        }

        if (WCNameHasExpt(name)) {
            [s->exptish addObject:full];
            if (s->exptish.count > 200) [s->exptish removeObjectAtIndex:0];
        }

        if (depth <= 2 && s->treeLines < kTreeLineLimit) {
            [s->tree appendFormat:@"%@%@%@\n",
             [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0],
             name, isDir ? @"/" : (isLink ? @" →" : @"")];
            s->treeLines++;
        }

        if (isDir && !isLink) WCScanTree(s, full, depth + 1);
    }
    closedir(d);
}

static BOOL WCEntryIsDir(NSString *full, struct dirent *entry) {
    if (entry->d_type == DT_DIR) return YES;
    if (entry->d_type == DT_LNK || entry->d_type == DT_REG) return NO;
    struct stat st;
    return lstat(full.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode);
}

/// 微信的实验缓存在 <容器>/Library/Caches/<账号哈希>/mmexpt/。
/// 这里按这个结构定点找：先看账号目录下的 mmexpt，再看一层里有没有 mmexpt
/// （个别版本会再套一层），全程只读目录项，不碰文件内容。
static BOOL WCDirExists(NSString *path) {
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode);
}

/// account 本身带 mmexpt 就返回它；否则再往下看一层，返回所有 <子目录>/mmexpt。
/// 新版微信是 Library/WechatPrivate/<账号哈希>/mmexpt，多账号时这一层下面有多个哈希目录，要全部收集。
static NSArray<NSString *> *WCExptInAccountDir(NSString *account, NSUInteger *budget) {
    if (WCDirExists([account stringByAppendingPathComponent:@"mmexpt"])) {
        return @[[account stringByAppendingPathComponent:@"mmexpt"]];
    }
    if (*budget == 0) return @[];
    DIR *dir = opendir(account.fileSystemRepresentation);
    if (!dir) return @[];
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    struct dirent *entry;
    NSUInteger seen = 0;
    while ((entry = readdir(dir)) != NULL && seen < 200) {
        const char *raw = entry->d_name;
        if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;
        seen++;
        NSString *name = [NSString stringWithUTF8String:raw];
        if (!name.length) continue;
        NSString *child = [account stringByAppendingPathComponent:name];
        if (!WCEntryIsDir(child, entry)) continue;
        (*budget)--;
        if (WCDirExists([child stringByAppendingPathComponent:@"mmexpt"])) {
            [found addObject:[child stringByAppendingPathComponent:@"mmexpt"]];
        }
        if (*budget == 0) break;
    }
    closedir(dir);
    return found;
}

static NSArray<NSString *> *WCTargetedExptSearch(NSString *container, NSMutableString *log) {
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    NSArray<NSString *> *bases = @[@"Library/Caches", @"Documents", @"Library", @"SystemData", @"tmp"];
    NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
    NSUInteger budget = 800;

    for (NSString *relative in bases) {
        NSString *base = [container stringByAppendingPathComponent:relative];
        DIR *dir = opendir(base.fileSystemRepresentation);
        if (!dir) {
            [log appendFormat:@"Targeted search %@: can't open, errno=%d (%s)\n", relative, errno, strerror(errno)];
            continue;
        }
        NSUInteger seen = 0, hits = 0;
        NSMutableArray<NSString *> *childNames = [NSMutableArray array];
        struct dirent *entry;
        while ((entry = readdir(dir)) != NULL && seen < 8000) {
            const char *raw = entry->d_name;
            if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;
            seen++;
            NSString *name = [NSString stringWithUTF8String:raw];
            if (!name.length) continue;
            NSString *full = [base stringByAppendingPathComponent:name];
            if (!WCEntryIsDir(full, entry)) continue;
            if (childNames.count < 10) [childNames addObject:name];

            if ([name isEqualToString:@"mmexpt"]) {
                if (![found containsObject:full]) [found addObject:full];
                hits++;
                continue;
            }
            for (NSString *nested in WCExptInAccountDir(full, &budget)) {
                if ([found containsObject:nested]) continue;
                [found addObject:nested];
                hits++;
            }
        }
        closedir(dir);
        [log appendFormat:@"Targeted search %@: %lu entries checked, %lu hits\n",
         relative, (unsigned long)seen, (unsigned long)hits];
        if (!hits && childNames.count) {
            [log appendFormat:@"  Sample subfolders: %@\n", [childNames componentsJoinedByString:@", "]];
            if ([relative isEqualToString:@"Library/Caches"]) {
                WCSandboxLog(NSLocalizedString(@"Library/Caches subfolders: %@", nil), [childNames componentsJoinedByString:@", "]);
            }
        }
    }
    [log appendFormat:@"Targeted search took %.2fs\n", NSProcessInfo.processInfo.systemUptime - began];
    return found;
}


#pragma mark - 多开：枚举所有微信

@implementation WCWeChatApp
@end

void WCSetPreferredContainer(NSString *path) {
    WCPreferredContainerPath = [path copy];
}

NSString *WCPreferredContainer(void) {
    return WCPreferredContainerPath;
}

static NSString *WCProxyString(id proxy, NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!proxy || ![proxy respondsToSelector:sel]) return nil;
    id value = ((id (*)(id, SEL))objc_msgSend)(proxy, sel);
    if ([value isKindOfClass:NSURL.class]) return ((NSURL *)value).path;
    if ([value isKindOfClass:NSString.class]) return value;
    return nil;
}

static NSString *WCNormalizedPath(NSString *path) {
    return [path hasPrefix:@"/var/"] ? [@"/private" stringByAppendingString:path] : path;
}

/// 按安装包认微信：目录是 WeChat.app 或可执行文件叫 WeChat。不看 Bundle ID 和名字，
/// 改了 ID 的多开也认得出，微信输入法、企业微信、WCLab 自己不会混进来。
static BOOL WCIsWeChatPackage(NSString *bundlePath, NSString *executable) {
    return [bundlePath.lastPathComponent isEqualToString:@"WeChat.app"] || [executable isEqualToString:@"WeChat"];
}

/// 数据容器或安装包有一个已经不存在，就当已删除（数据库和 proxy 都可能还留着记录）。
static BOOL WCPathGone(NSString *path) {
    struct stat info;
    return path.length && lstat(path.fileSystemRepresentation, &info) != 0 && errno == ENOENT;
}

/// 能不能直接把这个目录列出来。沙盒里列别的 App 容器根会被拦（返回 nil），
/// 巨魔越沙盒装包能列全部容器——用它判断走不走直接枚举。
static BOOL WCCanListDirectly(NSString *dir) {
    return [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL].count > 0;
}

/// 容器根的元数据 plist 里 MCMMetadataIdentifier 就是对应的 bundle id。
static NSString *WCContainerBundleID(NSString *containerPath) {
    NSString *plist = [containerPath stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
    id ident = [NSDictionary dictionaryWithContentsOfFile:plist][@"MCMMetadataIdentifier"];
    return [ident isKindOfClass:NSString.class] ? ident : nil;
}

/// 依次用 LaunchServices 列举、SpringBoardServices 取 Bundle ID、直接读 LaunchServices 数据库找微信，
/// 前一种拿不到才用下一种（不同签名下能用的接口不一样）。
/// 侧载版在枚举之前先拿到整棵容器树：没有它 LaunchServices / SpringBoardServices
/// 都返回 0，微信当然找不到。hotd0g 一条 grant 就够（/private/var/mobile/Containers），
/// 拿到后整个子树都能直接 stat。
static NSString *WCLastEscapeStatus;   // 最近一次容器树逃逸的结果，弹窗和日志里直接用

NSString *WCSandboxLastReason(void) {
    return WCLastEscapeStatus ?: NSLocalizedString(@"No sandbox probe has run yet", nil);
}

/// 拿到整棵容器树的访问权。2.0.3 用 dispatch_once 把失败也钉死了：第一次（往往是
/// App 刚启动、微信还没扫到）失败之后，整个进程再也不试第二次，用户点重试也没用。
/// 现在每次调用都能重新尝试，成功一次就记下来不再花钱。
static BOOL WCEnsureContainerEscape(void) {
    static BOOL escaped;
    if (escaped) return YES;
    if (WCEscaperMethodSelected() != WCEscaperMethodHotd0g) {
        WCLastEscapeStatus = NSLocalizedString(@"Escape method is worse_query (needs an App Group)", nil);
        return NO;
    }
    // 巨魔版本来就能直接列容器，别为它去连守护进程。
    if (WCCanListDirectly(@"/private/var/mobile/Containers/Data/Application")) {
        escaped = YES;
        WCLastEscapeStatus = NSLocalizedString(@"direct: already outside the sandbox", nil);
        return YES;
    }
    NSString *reason = nil;
    int64_t handle = WCHotd0gGrant(@"/private/var/mobile/Containers", &reason);
    escaped = handle >= 0;
    WCLastEscapeStatus = escaped ? NSLocalizedString(@"hotd0g: container tree opened", nil)
                                 : [NSString stringWithFormat:@"hotd0g: %@", reason ?: @"failed"];
    WCSandboxLog(NSLocalizedString(@"Container tree escape: %@", nil), WCLastEscapeStatus);
    return escaped;
}

NSArray<WCWeChatApp *> *WCWeChatApps(void) {
    NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
    dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY | RTLD_LOCAL);
    NSMutableArray<WCWeChatApp *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    BOOL (^add)(NSString *, NSString *, NSString *, NSString *, NSString *) =
        ^BOOL(NSString *bundleID, NSString *name, NSString *container, NSString *bundlePath, NSString *executable) {
        container = WCNormalizedPath(container);
        bundlePath = WCNormalizedPath(bundlePath);
        if (!bundleID.length || !container.length || [seen containsObject:container]) return NO;
        if (!WCIsWeChatPackage(bundlePath, executable)) return NO;
        if (WCPathGone(container) || WCPathGone(bundlePath)) return NO;
        [seen addObject:container];
        WCWeChatApp *app = [WCWeChatApp new];
        app.bundleID = bundleID;
        app.displayName = name ?: bundleID;
        app.containerPath = container;
        [result addObject:app];
        WCSandboxLog(NSLocalizedString(@"WeChat %@ → %@", nil), bundleID, container.lastPathComponent);
        return YES;
    };
    BOOL (^addProxy)(id) = ^BOOL(id proxy) {
        return add(WCProxyString(proxy, @"bundleIdentifier") ?: WCProxyString(proxy, @"applicationIdentifier"),
                   WCProxyString(proxy, @"localizedName"),
                   WCProxyString(proxy, @"dataContainerURL"),
                   WCProxyString(proxy, @"bundleURL"),
                   WCProxyString(proxy, @"bundleExecutable"));
    };

    NSString *dataRoot = @"/private/var/mobile/Containers/Data/Application";
    NSString *bundleRoot = @"/private/var/containers/Bundle/Application";

    // 直接枚举容器目录：越沙盒安装能列，或者兜底拿到容器树逃逸之后也能列。
    // 不返回，结果写进 result/seen，由调用方决定什么时候用。
    NSArray<WCWeChatApp *> *(^directScan)(void) = ^NSArray<WCWeChatApp *> *{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSMutableDictionary<NSString *, NSString *> *dataByID = [NSMutableDictionary dictionary];
        for (NSString *uuid in [fm contentsOfDirectoryAtPath:dataRoot error:NULL] ?: @[]) {
            NSString *container = [dataRoot stringByAppendingPathComponent:uuid];
            NSString *bid = WCContainerBundleID(container);
            if (bid.length && !dataByID[bid]) dataByID[bid] = container;
        }
        // 安装包根在 /private/var/containers 下，hotd0g 到不了；这种情况下只按数据
            // 容器的 metadata 认微信——容器本身已经读得到了。
            if (!WCCanListDirectly(bundleRoot)) {
                // 别的容器的 metadata plist 读不到（沙盒只放行目录列举），所以按微信自己
                // 的特征目录认容器：新版是 Library/WechatPrivate，旧版是 Documents/mmdatastorage。
                for (NSString *uuid in [fm contentsOfDirectoryAtPath:dataRoot error:NULL] ?: @[]) {
                    NSString *container = [dataRoot stringByAppendingPathComponent:uuid];
                    struct stat info;
                    BOOL isWeChat =
                        lstat([[container stringByAppendingPathComponent:@"Library/WechatPrivate"] fileSystemRepresentation], &info) == 0 ||
                        lstat([[container stringByAppendingPathComponent:@"Documents/mmdatastorage"] fileSystemRepresentation], &info) == 0;
                    if (!isWeChat || [seen containsObject:container]) continue;
                    NSString *bid = WCContainerBundleID(container);
                    if (!bid.length) {
                        for (NSString *candidate in dataByID) {
                            if ([dataByID[candidate] isEqualToString:container]) { bid = candidate; break; }
                        }
                    }
                    if (!bid.length) bid = @"com.tencent.xin";
                    [seen addObject:container];
                    WCWeChatApp *app = [WCWeChatApp new];
                    app.bundleID = bid;
                    app.displayName = bid;
                    app.containerPath = container;
                    [result addObject:app];
                    WCSandboxLog(NSLocalizedString(@"WeChat %@ → %@ (by container marker)", nil), bid, container.lastPathComponent);
                }
                WCSandboxLog(NSLocalizedString(@"Containers matched by marker: %lu WeChat", nil), (unsigned long)result.count);
                [result sortUsingComparator:^NSComparisonResult(WCWeChatApp *a, WCWeChatApp *b) {
                    return [a.bundleID compare:b.bundleID];
                }];
                return result;
            }
            // 遍历安装包容器，挑出微信的 .app，配上它的数据容器。
            for (NSString *uuid in [fm contentsOfDirectoryAtPath:bundleRoot error:NULL] ?: @[]) {
                NSString *bundleContainer = [bundleRoot stringByAppendingPathComponent:uuid];
                NSString *appPath = nil, *executable = nil, *name = nil;
                NSString *bid = WCContainerBundleID(bundleContainer);
                for (NSString *entry in [fm contentsOfDirectoryAtPath:bundleContainer error:NULL] ?: @[]) {
                    if (![entry.pathExtension isEqualToString:@"app"]) continue;
                    appPath = [bundleContainer stringByAppendingPathComponent:entry];
                    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                                          [appPath stringByAppendingPathComponent:@"Info.plist"]];
                    executable = info[@"CFBundleExecutable"];
                    name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
                    if (!bid.length) bid = info[@"CFBundleIdentifier"];
                    break;
                }
                if (!WCIsWeChatPackage(appPath, executable)) continue;
                add(bid, name, bid.length ? dataByID[bid] : nil, appPath, executable);
            }
            WCSandboxLog(NSLocalizedString(@"Containers listed directly: %lu WeChat (TrollStore, outside the sandbox)", nil), (unsigned long)result.count);
            [result sortUsingComparator:^NSComparisonResult(WCWeChatApp *a, WCWeChatApp *b) {
                return [a.bundleID compare:b.bundleID];
            }];
        return result;
    };

    // 2.0 的顺序优先：能直接列就直接列（巨魔），否则先走 LaunchServices /
    // SpringBoardServices / LS 数据库；三条都空才去申请容器树逃逸兜底。
    if (WCCanListDirectly(dataRoot)) {
        directScan();
        WCSandboxLog(NSLocalizedString(@"Listing took %.2fs", nil),
                     NSProcessInfo.processInfo.systemUptime - began);
        return result;
    }

    // 1. LaunchServices 列出全部已装 App。
    NSArray *proxies = nil;
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    id workspace = workspaceClass ? ((id (*)(id, SEL))objc_msgSend)(workspaceClass, NSSelectorFromString(@"defaultWorkspace")) : nil;
    for (NSString *name in @[@"allInstalledApplications", @"allApplications"]) {
        SEL sel = NSSelectorFromString(name);
        if (workspace && [workspace respondsToSelector:sel]) {
            proxies = ((id (*)(id, SEL))objc_msgSend)(workspace, sel);
            if (proxies.count > 1) break;
        }
    }
    if (proxies.count > 1) {
        for (id proxy in proxies) addProxy(proxy);
    }
    WCSandboxLog(NSLocalizedString(@"LaunchServices listed %lu apps, %lu of them WeChat", nil), (unsigned long)proxies.count, (unsigned long)result.count);

    // 2. 列不出来时用 SpringBoardServices 拿桌面上所有 Bundle ID，再逐个要 proxy。删掉的 App 不在桌面上。
    if (proxies.count <= 1) {
        void *sbs = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY | RTLD_LOCAL);
        CFArrayRef (*copyIDs)(BOOL, BOOL) = sbs ? (CFArrayRef (*)(BOOL, BOOL))dlsym(sbs, "SBSCopyApplicationDisplayIdentifiers") : NULL;
        NSArray *identifiers = copyIDs ? CFBridgingRelease(copyIDs(NO, NO)) : nil;
        Class proxyClass = NSClassFromString(@"LSApplicationProxy");
        SEL sel = NSSelectorFromString(@"applicationProxyForIdentifier:");
        NSUInteger before = result.count;
        if ([identifiers isKindOfClass:NSArray.class] && proxyClass && [proxyClass respondsToSelector:sel]) {
            for (NSString *identifier in identifiers) {
                if (![identifier isKindOfClass:NSString.class]) continue;
                addProxy(((id (*)(id, SEL, NSString *))objc_msgSend)(proxyClass, sel, identifier));
            }
        }
        WCSandboxLog(NSLocalizedString(@"SpringBoardServices listed %lu bundle IDs, %lu of them WeChat", nil),
                     (unsigned long)([identifiers isKindOfClass:NSArray.class] ? identifiers.count : 0),
                     (unsigned long)(result.count - before));
    }

    // 3. 前两种都拿不到时，直接读 LaunchServices 数据库（GestaltX 的做法）。
    if (!result.count) {
        NSArray<WCLSApp *> *database = WCLaunchServicesApps();
        for (WCLSApp *app in database) add(app.bundleID, app.name, app.container, app.bundlePath, app.bundleName);
        WCSandboxLog(NSLocalizedString(@"LaunchServices database: %lu apps, %lu of them WeChat", nil), (unsigned long)database.count, (unsigned long)result.count);
    }

    [result sortUsingComparator:^NSComparisonResult(WCWeChatApp *a, WCWeChatApp *b) {
        return [a.bundleID compare:b.bundleID];
    }];
    // 三条枚举路都不行就走容器树逃逸，再直接扫一遍。侧载版能不能用，基本就看这一步。
    if (!result.count && WCEnsureContainerEscape()) {
        if (WCCanListDirectly(dataRoot)) {
            [seen removeAllObjects];
            [result removeAllObjects];
            directScan();
        }
    }
    [result sortUsingComparator:^NSComparisonResult(WCWeChatApp *a, WCWeChatApp *b) {
        return [a.bundleID compare:b.bundleID];
    }];
    WCSandboxLog(NSLocalizedString(@"Listing took %.2fs", nil),
                 NSProcessInfo.processInfo.systemUptime - began);
    return result;
}

NSArray<NSString *> *WCExptDirectoriesInContainer(NSString *container, NSString **diagnostic) {
    NSMutableString *log = [NSMutableString string];
    if (!container.length) {
        if (diagnostic) *diagnostic = @"No WeChat container specified";
        return @[];
    }

    NSString *method = nil;
    int64_t token = WCGrantAccess(container, &method);
    [log appendFormat:@"Access to container root %@\n  → %@\n", container, method ?: @"(nil)"];
    WCSandboxLog(NSLocalizedString(@"Container %@ access: %@", nil), container, token >= 0 ? NSLocalizedString(@"succeeded", nil) : (method ?: NSLocalizedString(@"failed", nil)));
    if (token < 0) {
        if (diagnostic) *diagnostic = log;
        return @[];
    }
    WCSandboxLog(NSLocalizedString(@"Container root entries: %@", nil), WCRootListing(container, 14));
    WCSandboxLog(NSLocalizedString(@"Library contents: %@", nil), WCRootListing([container stringByAppendingPathComponent:@"Library"], 12));

    // 用几个微信特有的路径确认这个容器确实是微信的。
    NSMutableArray<NSString *> *known = [NSMutableArray array];
    for (NSString *relative in @[@"Library/WeChatPrivate", @"Documents/mmdatastorage",
                                 @"Library/Preferences/com.tencent.xin.plist",
                                 @"Library/Caches/com.tencent.xin"]) {
        struct stat info;
        NSString *probe = [container stringByAppendingPathComponent:relative];
        if (lstat(probe.fileSystemRepresentation, &info) == 0) [known addObject:relative];
    }
    WCSandboxLog(NSLocalizedString(@"WeChat marker paths: %@", nil), known.count ? [known componentsJoinedByString:@", "] : NSLocalizedString(@"none matched", nil));

    // 扩展是否覆盖整棵子树、这个容器到底属于谁，直接测出来。
    NSString *library = [container stringByAppendingPathComponent:@"Library"];
    int libFD = open(library.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    int libErrno = errno;
    if (libFD >= 0) close(libFD);
    WCSandboxLog(NSLocalizedString(@"Container identity: %@; Library folder %@", nil), WCContainerIdentity(container),
                 libFD >= 0 ? NSLocalizedString(@"accessible", nil) : [NSString stringWithFormat:NSLocalizedString(@"can't open, errno=%d (%s)", nil), libErrno, strerror(libErrno)]);

    // 先按微信的实际结构定点找：<容器>/Library/Caches/<账号哈希>/mmexpt。
    NSArray<NSString *> *targeted = WCTargetedExptSearch(container, log);
    if (targeted.count) {
        NSArray<NSString *> *sorted = [targeted sortedArrayUsingSelector:@selector(compare:)];
        WCSandboxLog(NSLocalizedString(@"Targeted search found %lu mmexpt: %@", nil), (unsigned long)sorted.count,
                     [sorted componentsJoinedByString:@", "]);
        for (NSString *dir in sorted) {
            WCSandboxLog(NSLocalizedString(@"Experiment folder %@ contents: %@", nil), dir.lastPathComponent, WCFileListing(dir, 20));
        }
        [log appendFormat:@"\n── Targeted search hits (%lu) ──\n", (unsigned long)sorted.count];
        for (NSString *path in sorted) [log appendFormat:@"  %@\n", path];
        WCReleaseAccess(token);
        if (diagnostic) *diagnostic = log;
        return sorted;
    }

    WCTreeScan scan;
    scan.exptDirs = [NSMutableArray array];
    scan.exptish = [NSMutableArray array];
    scan.tree = [NSMutableString string];
    scan.treeLines = 0;
    scan.budget = 2500000;
    scan.visited = 0;
    scan.dirs = 0;
    scan.openFailed = 0;
    scan.depthLimited = 0;
    scan.timedOut = NO;
    scan.budgetHit = NO;
    NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
    scan.deadline = began + 25.0;

    WCScanTree(&scan, container, 0);

    [log appendString:@"\n── Container tree (depth ≤ 2, up to 400 lines) ──\n"];
    [log appendString:scan.tree];
    if (scan.treeLines >= kTreeLineLimit) [log appendString:@"… (tree output limit reached)\n"];

    [log appendFormat:@"\n── Traversal stats ──\n"
                       @"Entries visited %lu, folders entered %lu, opendir failures %lu, "
                       @"skipped at depth limit %lu\nTook %.2fs%@%@\n",
     (unsigned long)scan.visited, (unsigned long)scan.dirs,
     (unsigned long)scan.openFailed, (unsigned long)scan.depthLimited,
     NSProcessInfo.processInfo.systemUptime - began,
     scan.timedOut ? @" (timed out, results may be incomplete)" : @"",
     scan.budgetHit ? @" (entry budget used up, results may be incomplete)" : @""];

    if (scan.exptish.count) {
        [log appendFormat:@"\n── Entries with expt in the name (%lu, up to 40 shown) ──\n",
         (unsigned long)scan.exptish.count];
        NSUInteger shown = 0;
        for (NSString *path in scan.exptish) {
            if (shown++ >= 40) break;
            [log appendFormat:@"  %@\n", path];
        }
    }

    NSArray<NSString *> *result = [scan.exptDirs sortedArrayUsingSelector:@selector(compare:)];
    WCSandboxLog(NSLocalizedString(@"Scan done: %lu entries, %lu folders, %lu opendir failures, %lu mmexpt%@%@", nil),
                 (unsigned long)scan.visited, (unsigned long)scan.dirs,
                 (unsigned long)scan.openFailed, (unsigned long)result.count,
                 scan.timedOut ? NSLocalizedString(@" (timed out)", nil) : @"", scan.budgetHit ? NSLocalizedString(@" (budget used up)", nil) : @"");
    if (!result.count && scan.exptish.count) {
        NSArray *sample = [scan.exptish subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)5, scan.exptish.count))];
        WCSandboxLog(NSLocalizedString(@"Sample entries with expt in the name: %@", nil), [sample componentsJoinedByString:@" | "]);
    }
    if (result.count) {
        [log appendFormat:@"\n── mmexpt found (%lu) ──\n", (unsigned long)result.count];
        for (NSString *path in result) [log appendFormat:@"  %@\n", path];
    } else {
        [log appendString:@"\nNo folder named mmexpt anywhere in the container tree.\n"];
    }

    WCReleaseAccess(token);
    if (diagnostic) *diagnostic = log;
    return result;
}



#pragma mark - 无头自检（WC_TEST=1）

// 给设备上的验证用：启动 1.5s 后自己找微信容器、申请扩展、定位 mmexpt，把结果写进
// Documents/wclab-test.txt 并打到 NSLog。正常使用不会触发。
static void WCTestEmit(NSMutableString *report, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
static void WCTestEmit(NSMutableString *report, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [report appendFormat:@"%@\n", line];
    NSLog(@"[wctest] %@", line);
}

__attribute__((constructor)) static void WCTestBoot(void) {
    const char *flag = getenv("WC_TEST");
    if (!flag || !*flag) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableString *report = [NSMutableString string];
#define emit(...) WCTestEmit(report, __VA_ARGS__)
        emit(@"bundle=%@ version=%@", NSBundle.mainBundle.bundleIdentifier, NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"]);
        emit(@"groups=%@", WCEntitledAppGroups() ?: @[]);
        emit(@"hotd0g diagnostics:\n%@", WCHotd0gDiagnostics());

        NSArray<WCWeChatApp *> *apps = WCWeChatApps();
        emit(@"wechat apps=%lu", (unsigned long)apps.count);
        for (WCWeChatApp *app in apps) emit(@"  %@ → %@", app.bundleID, app.containerPath);

        WCWeChatApp *first = apps.firstObject;
        if (first) {
            NSString *container = first.containerPath;
            emit(@"target container=%@", container);
            NSString *method = nil;
            int64_t handle = WCGrantAccess(container, &method);
            emit(@"grant=%@ handle=%lld method=%@", handle >= 0 ? @"ok" : @"FAILED", (long long)handle, method ?: @"-");
            if (handle >= 0) {
                emit(@"container listing=%@", [[NSFileManager defaultManager] contentsOfDirectoryAtPath:container error:NULL]);
                // 真正能写吗：在 mmexpt 里开一个已有缓存文件的 O_RDWR（不写一个字节）。
                NSArray *dirs = WCExptDirectoriesInContainer(container, NULL);
                emit(@"mmexpt dirs=%lu", (unsigned long)dirs.count);
                for (NSString *dir in dirs) {
                    emit(@"  %@ → %@", dir.lastPathComponent,
                         [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL]);
                    for (NSString *name in @[@"exptappkey.cache", @"exptappitem.cache"]) {
                        NSString *file = [dir stringByAppendingPathComponent:name];
                        errno = 0;
                        int fd = open(file.fileSystemRepresentation, O_RDWR | O_CLOEXEC);
                        emit(@"    %@ O_RDWR=%d errno=%d", name, fd, fd >= 0 ? 0 : errno);
                        if (fd >= 0) close(fd);
                    }
                    break;
                }
                WCReleaseAccess(handle);
            } else {
                WCSetAppGroupOverride(nil);
                NSString *diag = nil;
                NSArray *dirs = WCExptDirectoriesInContainer(container, &diag);
                emit(@"direct scan returned %lu dirs; diag head:\n%@", (unsigned long)dirs.count,
                     [diag substringToIndex:MIN((NSUInteger)1200, diag.length)]);
            }
        }
        NSString *out = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/wclab-test.txt"];
        [[report dataUsingEncoding:NSUTF8StringEncoding] writeToFile:out atomically:YES];
        NSLog(@"[wctest] report → %@", out);
    });
}
