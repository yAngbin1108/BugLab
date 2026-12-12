// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLabHotUpdate.m
//  纯数据层微信热更新文件管理（通过 worse_query 沙盒扩展访问 Moss/WCUpdate）
//

#import "WCLabHotUpdate.h"
#import "WCSandbox.h"
#import <CommonCrypto/CommonDigest.h>

@implementation WCLabHotUpdateStatus
@end

@implementation WCLabHotUpdate

static NSString *WCMossDir(NSString *containerPath) {
    return [containerPath stringByAppendingPathComponent:@"Library/Caches/Moss/WCUpdate"];
}

static NSString *WCHotUpdateBackupDir(void) {
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *dir = [docs stringByAppendingPathComponent:@"HotUpdateBackups"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *_Nullable WCShortMD5(NSData *data) {
    if (!data.length) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    uint8_t digest[CC_MD5_DIGEST_LENGTH];
    CC_MD5(data.bytes, (CC_LONG)data.length, digest);
#pragma clang diagnostic pop
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return [hex substringToIndex:10];
}

static NSString *_Nullable WCExtractVersionHex(NSString *fileName) {
    // 支持 "0x18005136_updateData.zip"、"0x18005136_abcdef1234_updateData.zip"、"0x18005136_update_file"
    NSRange under = [fileName rangeOfString:@"_"];
    if (under.location != NSNotFound && under.location > 2) {
        NSString *prefix = [fileName substringToIndex:under.location];
        if ([prefix.lowercaseString hasPrefix:@"0x"]) {
            return prefix;
        }
    }
    return nil;
}

+ (WCLabHotUpdateStatus *)inspectInContainer:(NSString *)containerPath {
    WCLabHotUpdateStatus *st = [WCLabHotUpdateStatus new];
    st.hasUpdate = NO;
    if (!containerPath.length) {
        st.log = NSLocalizedString(@"WeChat container not found", nil);
        return st;
    }

    NSString *method = nil;
    int64_t handle = WCGrantAccess(containerPath, &method);
    if (handle < 0) {
        st.log = [NSString stringWithFormat:NSLocalizedString(@"Container access failed: %@", nil), method ?: NSLocalizedString(@"unknown", nil)];
        return st;
    }

    NSString *mossDir = WCMossDir(containerPath);
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:mossDir isDirectory:&isDir] || !isDir) {
        WCReleaseAccess(handle);
        st.log = NSLocalizedString(@"No hot update files (Moss/WCUpdate doesn't exist)", nil);
        return st;
    }

    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:mossDir error:nil] ?: @[];
    NSString *zipName = nil;
    NSString *extractedVer = nil;
    for (NSString *name in items) {
        if ([name hasSuffix:@"_updateData.zip"]) {
            zipName = name;
        } else if ([name hasSuffix:@"_update_file"]) {
            st.hasExtractedDir = YES;
            extractedVer = WCExtractVersionHex(name);
        }
    }

    if (zipName) {
        NSString *zipPath = [mossDir stringByAppendingPathComponent:zipName];
        NSDictionary *attrs = [fm attributesOfItemAtPath:zipPath error:nil];
        NSData *zipData = [NSData dataWithContentsOfFile:zipPath];

        st.hasUpdate = YES;
        st.zipFileName = zipName;
        st.zipPath = zipPath;
        st.versionHex = WCExtractVersionHex(zipName) ?: extractedVer;
        st.zipSize = [attrs fileSize];
        st.modifiedDate = attrs[NSFileModificationDate];
        st.md5Short = WCShortMD5(zipData);
        st.log = [NSString stringWithFormat:NSLocalizedString(@"Hot update found: %@ (hash %@, %.1f KB)", nil),
                  st.versionHex ?: zipName, st.md5Short ?: @"-", st.zipSize / 1024.0];
    } else if (st.hasExtractedDir) {
        st.hasUpdate = YES;
        st.versionHex = extractedVer;
        st.log = [NSString stringWithFormat:NSLocalizedString(@"Extracted hot update folder found (%@)", nil), extractedVer ?: NSLocalizedString(@"unknown version", nil)];
    } else {
        st.log = NSLocalizedString(@"The Moss/WCUpdate folder is empty", nil);
    }

    WCReleaseAccess(handle);
    return st;
}

+ (BOOL)clearInContainer:(NSString *)containerPath error:(NSString * _Nullable * _Nullable)outError {
    if (!containerPath.length) {
        if (outError) *outError = NSLocalizedString(@"WeChat container not found", nil);
        return NO;
    }
    NSString *method = nil;
    int64_t handle = WCGrantAccess(containerPath, &method);
    if (handle < 0) {
        if (outError) *outError = [NSString stringWithFormat:NSLocalizedString(@"Container access failed: %@", nil), method ?: NSLocalizedString(@"unknown", nil)];
        return NO;
    }

    NSString *mossDir = WCMossDir(containerPath);
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL ok = YES;
    if ([fm fileExistsAtPath:mossDir]) {
        NSError *err = nil;
        ok = [fm removeItemAtPath:mossDir error:&err];
        if (!ok && outError) *outError = err.localizedDescription ?: NSLocalizedString(@"Delete failed", nil);
    }
    WCReleaseAccess(handle);
    return ok;
}

+ (NSString *)backupFromContainer:(NSString *)containerPath error:(NSString * _Nullable * _Nullable)outError {
    WCLabHotUpdateStatus *st = [self inspectInContainer:containerPath];
    if (!st.zipPath.length) {
        if (outError) *outError = NSLocalizedString(@"No hot update zip file to back up", nil);
        return nil;
    }

    NSString *method = nil;
    int64_t handle = WCGrantAccess(containerPath, &method);
    if (handle < 0) {
        if (outError) *outError = [NSString stringWithFormat:NSLocalizedString(@"Container access failed: %@", nil), method ?: NSLocalizedString(@"unknown", nil)];
        return nil;
    }

    NSData *zipData = [NSData dataWithContentsOfFile:st.zipPath];
    WCReleaseAccess(handle);

    if (!zipData.length) {
        if (outError) *outError = NSLocalizedString(@"Couldn't read the hot update zip", nil);
        return nil;
    }

    NSString *ver = st.versionHex ?: @"wechat";
    NSString *hash = st.md5Short ?: @"0000000000";
    NSString *backupName = [NSString stringWithFormat:@"%@_%@_updateData.zip", ver, hash];
    NSString *dest = [WCHotUpdateBackupDir() stringByAppendingPathComponent:backupName];
    if (![zipData writeToFile:dest atomically:YES]) {
        if (outError) *outError = NSLocalizedString(@"Couldn't write the backup file", nil);
        return nil;
    }
    return dest;
}

+ (BOOL)restoreZipAtPath:(NSString *)srcZipPath
             toContainer:(NSString *)containerPath
              versionHex:(NSString *)versionHex
                   error:(NSString * _Nullable * _Nullable)outError {
    if (!srcZipPath.length || !containerPath.length) {
        if (outError) *outError = NSLocalizedString(@"Missing parameters", nil);
        return NO;
    }

    NSData *zipData = [NSData dataWithContentsOfFile:srcZipPath];
    if (!zipData.length) {
        if (outError) *outError = NSLocalizedString(@"Couldn't read the selected zip file", nil);
        return NO;
    }

    // 推断目标版本号：优先传入值，其次文件名 0x 前缀，再次当前目录已有版本
    NSString *targetVer = versionHex.length ? versionHex : WCExtractVersionHex(srcZipPath.lastPathComponent);
    if (!targetVer.length) {
        WCLabHotUpdateStatus *cur = [self inspectInContainer:containerPath];
        targetVer = cur.versionHex;
    }
    if (!targetVer.length) {
        if (outError) *outError = NSLocalizedString(@"Can't tell the WeChat version (the file name must start with 0x<version>_, or enter the target version first)", nil);
        return NO;
    }

    NSString *method = nil;
    int64_t handle = WCGrantAccess(containerPath, &method);
    if (handle < 0) {
        if (outError) *outError = [NSString stringWithFormat:NSLocalizedString(@"Container access failed: %@", nil), method ?: NSLocalizedString(@"unknown", nil)];
        return NO;
    }

    NSString *mossDir = WCMossDir(containerPath);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *err = nil;
    [fm createDirectoryAtPath:mossDir withIntermediateDirectories:YES attributes:nil error:&err];

    NSString *destZip = [mossDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_updateData.zip", targetVer]];
    NSString *extractDir = [mossDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_update_file", targetVer]];
    [fm removeItemAtPath:extractDir error:nil];
    [fm removeItemAtPath:destZip error:nil];

    BOOL ok = [zipData writeToFile:destZip atomically:YES];
    if (!ok && outError) *outError = NSLocalizedString(@"Couldn't write the hot update file", nil);

    WCReleaseAccess(handle);
    return ok;
}

@end
