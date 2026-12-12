// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLabDynaCfg.m
//

#import "WCLabDynaCfg.h"
#import "ExptStore.h"
#import "WCSandbox.h"

#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>

@implementation WCLabDynaCfg

/// 微信的 +[CUtility GetLibraryCachePath] 返回的是 Library/WechatPrivate，不是 Library/Caches，
/// 所以动态配置和 mmexpt 在同一个账号目录下。
+ (NSString *)accountDirectoryForExptDirectory:(NSString *)exptDir {
    NSString *dir = exptDir.stringByDeletingLastPathComponent;
    return dir.lastPathComponent.length >= 16 ? dir : nil;
}

#pragma mark - xml

static NSString *const kItemPattern = @"<Item\\s+key\\s*=\\s*\"%@\"\\s*>([\\s\\S]*?)</Item>";

static NSRegularExpression *WCItemRegex(NSString *key) {
    NSString *pattern = [NSString stringWithFormat:kItemPattern, key ? [NSRegularExpression escapedPatternForString:key] : @"([^\"]*)"];
    return [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
}

static NSString *WCStripCDATA(NSString *text) {
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([trimmed hasPrefix:@"<![CDATA["] && [trimmed hasSuffix:@"]]>"]) {
        trimmed = [trimmed substringWithRange:NSMakeRange(9, trimmed.length - 12)];
    }
    return trimmed;
}

static NSDictionary<NSString *, NSString *> *WCXmlItems(NSString *xml) {
    NSMutableDictionary *items = [NSMutableDictionary dictionary];
    for (NSTextCheckingResult *match in [WCItemRegex(nil) matchesInString:xml options:0 range:NSMakeRange(0, xml.length)]) {
        NSString *key = [xml substringWithRange:[match rangeAtIndex:1]];
        items[key] = WCStripCDATA([xml substringWithRange:[match rangeAtIndex:2]]);
    }
    return items;
}

/// 改 xml 里一项；value 为 nil 时删掉。没有这一项时插到 </dynacfg> 前面。值里有标签时包成 CDATA。
static NSString *WCXmlSettingItem(NSString *xml, NSString *key, NSString *value) {
    if (value && ([value containsString:@"<"] || [value containsString:@"&"])) {
        value = [NSString stringWithFormat:@"<![CDATA[%@]]>", value];
    }
    NSTextCheckingResult *match = [WCItemRegex(key) firstMatchInString:xml options:0 range:NSMakeRange(0, xml.length)];
    if (match) {
        if (!value) return [xml stringByReplacingCharactersInRange:match.range withString:@""];
        return [xml stringByReplacingCharactersInRange:[match rangeAtIndex:1] withString:value];
    }
    if (!value) return xml;
    NSRange end = [xml rangeOfString:@"</dynacfg>" options:NSBackwardsSearch];
    if (end.location == NSNotFound) return nil;
    NSString *item = [NSString stringWithFormat:@"<Item key=\"%@\">%@</Item>", key, value];
    return [xml stringByReplacingCharactersInRange:NSMakeRange(end.location, 0) withString:item];
}

#pragma mark - split archive

static NSDictionary *WCUnarchiveSplit(NSData *data) {
    if (!data.length) return nil;
    NSError *error = nil;
    NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:&error];
    if (!unarchiver) return nil;
    unarchiver.requiresSecureCoding = NO;
    id root = nil;
    @try {
        root = [unarchiver decodeObjectForKey:NSKeyedArchiveRootObjectKey];
    } @catch (__unused NSException *exception) {
        root = nil;
    }
    [unarchiver finishDecoding];
    return [root isKindOfClass:NSDictionary.class] ? root : nil;
}

static NSDictionary<NSString *, NSString *> *WCSplitItems(NSDictionary *dict) {
    NSMutableDictionary *items = [NSMutableDictionary dictionary];
    [dict enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        if (![key isKindOfClass:NSString.class]) return;
        if ([value isKindOfClass:NSString.class]) items[key] = value;
        else if ([value isKindOfClass:NSNumber.class]) items[key] = [value stringValue];
    }];
    return items;
}

#pragma mark - 锁定

static BOOL WCPathExists(NSString *path) {
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) == 0;
}

static BOOL WCPathLocked(NSString *path) {
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) == 0 && (info.st_flags & UF_IMMUTABLE) != 0;
}

static void WCSetPathLocked(NSString *path, BOOL locked) {
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) != 0) return;
    u_int32_t flags = locked ? (info.st_flags | UF_IMMUTABLE) : (info.st_flags & ~UF_IMMUTABLE);
    if (flags != info.st_flags) chflags(path.fileSystemRepresentation, flags);
}

#pragma mark -

+ (BOOL)removeXmlForExptDirectory:(NSString *)exptDir error:(NSString **)outError {
    NSString *dir = [self accountDirectoryForExptDirectory:exptDir];
    if (!dir) return YES;
    NSString *path = [dir stringByAppendingPathComponent:@"dynacfg.xml"];
    int64_t token = WCGrantAccess(dir, nil);
    WCSetPathLocked(path, NO);
    BOOL ok = unlink(path.fileSystemRepresentation) == 0 || errno == ENOENT;
    int err = errno;
    if (token >= 0) WCReleaseAccess(token);
    if (!ok && outError) *outError = [NSString stringWithFormat:NSLocalizedString(@"Couldn't delete dynacfg.xml, errno=%d", nil), err];
    return ok;
}

+ (WCLabDynaCfg *)loadForExptDirectory:(NSString *)exptDir {
    NSString *dir = [self accountDirectoryForExptDirectory:exptDir];
    if (!dir) return nil;
    WCLabDynaCfg *cfg = [WCLabDynaCfg new];
    cfg.xmlPath = [dir stringByAppendingPathComponent:@"dynacfg.xml"];
    cfg.splitPath = [dir stringByAppendingPathComponent:@"DynaCfg_split.archive"];
    cfg.xmlItems = @{};
    cfg.splitItems = @{};

    int64_t token = WCGrantAccess(dir, nil);
    cfg.xmlExists = WCPathExists(cfg.xmlPath);
    cfg.splitExists = WCPathExists(cfg.splitPath);
    cfg.locked = WCPathLocked(cfg.xmlPath);
    if (token >= 0) WCReleaseAccess(token);

    if (cfg.xmlExists) {
        NSData *data = [WCExptStore readFile:cfg.xmlPath diagnostic:nil];
        NSString *xml = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (xml) cfg.xmlItems = WCXmlItems(xml);
    }
    if (cfg.splitExists) {
        cfg.splitItems = WCSplitItems(WCUnarchiveSplit([WCExptStore readFile:cfg.splitPath diagnostic:nil]));
    }
    return cfg;
}

+ (BOOL)writeXmlItems:(NSDictionary<NSString *, id> *)xmlItems
           splitItems:(NSDictionary<NSString *, id> *)splitItems
     forExptDirectory:(NSString *)exptDir
                 lock:(BOOL)lock
                error:(NSString **)outError {
    WCLabDynaCfg *cfg = [self loadForExptDirectory:exptDir];
    if (!cfg) {
        if (outError) *outError = NSLocalizedString(@"Account directory not found", nil);
        return NO;
    }
    NSString *dir = cfg.xmlPath.stringByDeletingLastPathComponent;
    int64_t token = WCGrantAccess(dir, nil);
    WCSetPathLocked(cfg.xmlPath, NO);
    WCSetPathLocked(cfg.splitPath, NO);
    if (token >= 0) WCReleaseAccess(token);

    NSString *diag = nil;
    NSString *xml = nil;
    if (cfg.xmlExists) {
        NSData *xmlData = [WCExptStore readFile:cfg.xmlPath diagnostic:&diag];
        xml = xmlData ? [[NSString alloc] initWithData:xmlData encoding:NSUTF8StringEncoding] : nil;
        if (!xml) {
            if (outError) *outError = diag ?: NSLocalizedString(@"Couldn't read dynacfg.xml", nil);
            return NO;
        }
    } else {
        // 没收到过服务端动态配置时没有这个文件，新建一个；微信启动时会读它。
        xml = @"<sysmsg><dynacfg></dynacfg></sysmsg>";
    }
    NSString *newXml = xml;
    for (NSString *key in xmlItems) {
        id value = xmlItems[key];
        newXml = WCXmlSettingItem(newXml, key, [value isKindOfClass:NSString.class] ? value : nil);
        if (!newXml) {
            if (outError) *outError = NSLocalizedString(@"dynacfg.xml has no </dynacfg>. Unrecognized format", nil);
            return NO;
        }
    }
    // 原本没有文件、也没有要写的项时不新建。
    BOOL xmlChanged = ![newXml isEqualToString:xml] && (cfg.xmlExists || WCXmlItems(newXml).count > 0);
    if (xmlChanged &&
        ![WCExptStore writeData:[newXml dataUsingEncoding:NSUTF8StringEncoding] toPath:cfg.xmlPath diagnostic:&diag]) {
        if (outError) *outError = [NSString stringWithFormat:NSLocalizedString(@"Couldn't write dynacfg.xml: %@", nil), diag ?: NSLocalizedString(@"unknown", nil)];
        return NO;
    }

    // split 在 xml 之后加载，有同名键时不改会把 xml 的值盖掉。
    if (cfg.splitExists && splitItems.count) {
        NSDictionary *split = WCUnarchiveSplit([WCExptStore readFile:cfg.splitPath diagnostic:nil]);
        NSMutableDictionary *updated = [split mutableCopy];
        for (NSString *key in splitItems) {
            id value = splitItems[key];
            if ([value isKindOfClass:NSString.class]) updated[key] = value;
            else [updated removeObjectForKey:key];
        }
        if (split && ![updated isEqualToDictionary:split]) {
            NSData *archived = [NSKeyedArchiver archivedDataWithRootObject:updated requiringSecureCoding:NO error:nil];
            if (!archived || ![WCExptStore writeData:archived toPath:cfg.splitPath diagnostic:&diag]) {
                if (outError) *outError = [NSString stringWithFormat:NSLocalizedString(@"Couldn't write DynaCfg_split.archive: %@", nil), diag ?: NSLocalizedString(@"archiving failed", nil)];
                return NO;
            }
        }
    }

    if (lock) {
        token = WCGrantAccess(dir, nil);
        WCSetPathLocked(cfg.xmlPath, YES);
        WCSetPathLocked(cfg.splitPath, YES);
        if (token >= 0) WCReleaseAccess(token);
    }
    return YES;
}

@end
