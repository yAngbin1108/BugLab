// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLabExptEngine.m
//  WCLab 多键值 / 批量 PBCoder 实验缓存引擎
//

#import "WCLabExptEngine.h"
#import "ExptStore.h"

#include <stdint.h>
#include <string.h>

const uint32_t WCLabSyntheticExptIdBase = 0x7F000001u;

static NSString *const kKeyCacheName  = @"exptappkey.cache";
static NSString *const kItemCacheName = @"exptappitem.cache";
static const NSUInteger kMaxContainerSize = 64 * 1024 * 1024;
static const NSUInteger kMaxBackups = 15;

@implementation WCLabExptEntry
@end

@implementation WCLabExptSnapshot
@end

@implementation WCLabKeyState
@end

@implementation WCLabWriteResult
@end

#pragma mark - Protobuf / PBCoder 基础原语

static inline void WCPBAppendVarint(NSMutableData *out, uint64_t value) {
    uint8_t buf[10];
    NSUInteger n = 0;
    do {
        uint8_t byte = (uint8_t)(value & 0x7F);
        value >>= 7;
        if (value) byte |= 0x80;
        buf[n++] = byte;
    } while (value);
    [out appendBytes:buf length:n];
}

static inline void WCPBAppendTag(NSMutableData *out, uint32_t field, uint32_t wireType) {
    WCPBAppendVarint(out, ((uint64_t)field << 3) | wireType);
}

static inline void WCPBAppendVarintField(NSMutableData *out, uint32_t field, uint64_t value) {
    WCPBAppendTag(out, field, 0);
    WCPBAppendVarint(out, value);
}

static inline void WCPBAppendBytesField(NSMutableData *out, uint32_t field, NSData *payload) {
    WCPBAppendTag(out, field, 2);
    WCPBAppendVarint(out, (uint64_t)payload.length);
    [out appendData:payload];
}

static inline void WCPBAppendBareElement(NSMutableData *out, NSData *payload) {
    WCPBAppendVarint(out, (uint64_t)payload.length);
    [out appendData:payload];
}

static BOOL WCReadVarint(const uint8_t *b, NSUInteger len, NSUInteger *off, uint64_t *out) {
    uint64_t value = 0;
    int shift = 0;
    while (*off < len) {
        uint8_t byte = b[(*off)++];
        value |= (uint64_t)(byte & 0x7F) << shift;
        if ((byte & 0x80) == 0) {
            *out = value;
            return YES;
        }
        shift += 7;
        if (shift > 63) return NO;
    }
    return NO;
}

static BOOL WCReadBareElement(const uint8_t *b, NSUInteger len, NSUInteger *off, NSData **payload) {
    uint64_t size = 0;
    if (!WCReadVarint(b, len, off, &size)) return NO;
    if (size > len || *off + (NSUInteger)size > len) return NO;
    if (payload) {
        *payload = [NSData dataWithBytes:(b + *off) length:(NSUInteger)size];
    }
    *off += (NSUInteger)size;
    return YES;
}

typedef struct {
    BOOL hasHeader;
    uint64_t headerValue;
    NSUInteger headerLength;
} WCLabContainerHeader;

static BOOL WCParsePairs(const uint8_t *b,
                         NSUInteger len,
                         NSUInteger off,
                         NSMutableArray<NSData *> *_Nullable keys,
                         NSMutableArray<NSData *> *_Nullable values,
                         NSUInteger *_Nullable failOffset) {
    NSUInteger count = 0;
    while (off < len) {
        NSData *k = nil;
        NSData *v = nil;
        NSUInteger before = off;
        if (!WCReadBareElement(b, len, &off, keys ? &k : NULL)) {
            if (failOffset) *failOffset = before;
            return NO;
        }
        before = off;
        if (!WCReadBareElement(b, len, &off, values ? &v : NULL)) {
            if (failOffset) *failOffset = before;
            return NO;
        }
        if (keys && k) [keys addObject:k];
        if (values && v) [values addObject:v];
        count++;
        if (count > 500000) {
            if (failOffset) *failOffset = off;
            return NO;
        }
    }
    if (off != len) {
        if (failOffset) *failOffset = off;
        return NO;
    }
    return YES;
}

static NSString *WCHexPreview(NSData *data, NSUInteger maxBytes) {
    NSUInteger n = MIN(data.length, maxBytes);
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSMutableString *hex = [NSMutableString string];
    NSMutableString *ascii = [NSMutableString string];
    for (NSUInteger i = 0; i < n; i++) {
        [hex appendFormat:@"%02x ", b[i]];
        uint8_t c = b[i];
        [ascii appendFormat:@"%c", (c >= 0x20 && c < 0x7f) ? (char)c : '.'];
    }
    return [NSString stringWithFormat:@"%@| %@", hex, ascii];
}

static BOOL WCParseContainer(NSData *data,
                             NSMutableArray<NSData *> *_Nullable keys,
                             NSMutableArray<NSData *> *_Nullable values,
                             WCLabContainerHeader *_Nullable header,
                             NSString *_Nullable *_Nullable error) {
    if (!data) {
        if (error) *error = NSLocalizedString(@"Data is empty", nil);
        return NO;
    }
    if (data.length > kMaxContainerSize) {
        if (error) *error = NSLocalizedString(@"The file is larger than the 64 MB limit", nil);
        return NO;
    }
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    WCLabContainerHeader h = {NO, 0, 0};

    if (len == 0) {
        h.hasHeader = YES;
        if (header) *header = h;
        return YES;
    }

    NSMutableArray<NSData *> *ks = keys ? [NSMutableArray array] : nil;
    NSMutableArray<NSData *> *vs = values ? [NSMutableArray array] : nil;
    NSUInteger failA = 0, failB = 0;

    // 变体 A：开头有容器长度头（微信实际格式）
    NSUInteger off = 0;
    uint64_t hv = 0;
    if (WCReadVarint(b, len, &off, &hv) && WCParsePairs(b, len, off, ks, vs, &failA)) {
        h.hasHeader = YES;
        h.headerValue = hv;
        h.headerLength = off;
        if (keys && ks) [keys addObjectsFromArray:ks];
        if (values && vs) [values addObjectsFromArray:vs];
        if (header) *header = h;
        return YES;
    }

    // 变体 B：无头纯裸序列（兼容模式）
    [ks removeAllObjects];
    [vs removeAllObjects];
    if (WCParsePairs(b, len, 0, ks, vs, &failB)) {
        if (keys && ks) [keys addObjectsFromArray:ks];
        if (values && vs) [values addObjectsFromArray:vs];
        if (header) *header = h;
        return YES;
    }

    if (error) {
        *error = [NSString stringWithFormat:
                  NSLocalizedString(@"Container structure check failed (with header: stopped at offset %lu; without header: stopped at offset %lu), file %lu bytes, header: %@", nil),
                  (unsigned long)failA, (unsigned long)failB, (unsigned long)len, WCHexPreview(data, 32)];
    }
    return NO;
}

static NSData *WCEncodeContainer(NSArray<NSData *> *keys,
                                 NSArray<NSData *> *values,
                                 BOOL withHeader) {
    NSMutableData *body = [NSMutableData dataWithCapacity:keys.count * 32];
    NSUInteger n = MIN(keys.count, values.count);
    for (NSUInteger i = 0; i < n; i++) {
        WCPBAppendBareElement(body, keys[i]);
        WCPBAppendBareElement(body, values[i]);
    }
    if (!withHeader) return body;
    NSMutableData *out = [NSMutableData dataWithCapacity:body.length + 10];
    WCPBAppendVarint(out, (uint64_t)body.length);
    [out appendData:body];
    return out;
}

#pragma mark - MMExptItem 解析与原地字段补丁

/// 解析 exptArgs（field 6 payload）为字典（key -> value）。
static NSDictionary<NSString *, NSString *> *WCParseExptArgsDict(NSData *argsPayload) {
    if (!argsPayload.length) return @{};
    const uint8_t *b = (const uint8_t *)argsPayload.bytes;
    NSUInteger len = argsPayload.length;
    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *vs = [NSMutableArray array];
    if (!WCParsePairs(b, len, 0, ks, vs, NULL)) {
        [ks removeAllObjects];
        [vs removeAllObjects];
        NSUInteger off = 0;
        uint64_t hv = 0;
        if (!WCReadVarint(b, len, &off, &hv) || !WCParsePairs(b, len, off, ks, vs, NULL)) {
            return @{};
        }
    }
    NSMutableDictionary<NSString *, NSString *> *dict = [NSMutableDictionary dictionaryWithCapacity:ks.count];
    for (NSUInteger i = 0; i < ks.count; i++) {
        NSString *k = [[NSString alloc] initWithData:ks[i] encoding:NSUTF8StringEncoding];
        NSString *v = [[NSString alloc] initWithData:vs[i] encoding:NSUTF8StringEncoding];
        if (k) dict[k] = v ?: @"";
    }
    return dict;
}

static NSData *_Nullable WCExtractField6FromItem(NSData *item) {
    if (!item.length) return nil;
    const uint8_t *b = (const uint8_t *)item.bytes;
    NSUInteger len = item.length;
    NSUInteger off = 0;
    while (off < len) {
        uint64_t tag = 0;
        if (!WCReadVarint(b, len, &off, &tag)) return nil;
        uint32_t field = (uint32_t)(tag >> 3);
        uint32_t wire = (uint32_t)(tag & 7);
        if (wire == 0) {
            uint64_t v = 0;
            if (!WCReadVarint(b, len, &off, &v)) return nil;
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!WCReadVarint(b, len, &off, &size)) return nil;
            if (size > len || off + (NSUInteger)size > len) return nil;
            if (field == 6) {
                return [NSData dataWithBytes:(b + off) length:(NSUInteger)size];
            }
            off += (NSUInteger)size;
        } else if (wire == 5) {
            if (off + 4 > len) return nil;
            off += 4;
        } else if (wire == 1) {
            if (off + 8 > len) return nil;
            off += 8;
        } else {
            return nil;
        }
    }
    return nil;
}

/// 仅更新 MMExptItem 的 field 6 (exptArgs) 中单个 key（value == nil 表示删除该 key），
/// 同时保留同一 item 内的其它兄弟 key 及所有其它 protobuf 字段；
/// 若原有 startTimeSec/endTimeSec 导致实验过期且处于写入模式，则重置为 0 保证立即可用。
/// 取 item 的 exptId（field 1）与 endTimeSec（field 5），用于挑选可复用的真实 item。
static BOOL WCItemInfo(NSData *item, uint32_t *outExptId, uint64_t *outEndTime) {
    if (!item.length) return NO;
    const uint8_t *b = (const uint8_t *)item.bytes;
    NSUInteger len = item.length, off = 0;
    uint32_t exptId = 0;
    uint64_t endTime = 0;
    BOOL sawId = NO;
    while (off < len) {
        uint64_t tag = 0;
        if (!WCReadVarint(b, len, &off, &tag)) return NO;
        uint32_t field = (uint32_t)(tag >> 3), wire = (uint32_t)(tag & 7);
        if (wire == 0) {
            uint64_t v = 0;
            if (!WCReadVarint(b, len, &off, &v)) return NO;
            if (field == 1) { exptId = (uint32_t)v; sawId = YES; }
            else if (field == 5) { endTime = v; }
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!WCReadVarint(b, len, &off, &size)) return NO;
            if (size > len || off + (NSUInteger)size > len) return NO;
            off += (NSUInteger)size;
        } else if (wire == 5) {
            if (off + 4 > len) return NO;
            off += 4;
        } else if (wire == 1) {
            if (off + 8 > len) return NO;
            off += 8;
        } else {
            return NO;
        }
    }
    if (outExptId) *outExptId = exptId;
    if (outEndTime) *outEndTime = endTime;
    return sawId;
}

/// resetTimes：写自己的键时把 start/endTimeSec 清零，保证实验不过期；借用别人的 item 时不能动它的有效期。
static NSData *_Nullable WCPatchItemExptArgs(NSData *item, NSString *targetKey, NSString *_Nullable newValue, BOOL resetTimes, BOOL *outArgsEmpty) {
    if (!item.length || !targetKey.length) return nil;
    const uint8_t *b = (const uint8_t *)item.bytes;
    NSUInteger len = item.length;
    NSUInteger off = 0;

    NSMutableData *rebuilt = [NSMutableData dataWithCapacity:item.length + 64];
    BOOL sawField6 = NO;
    BOOL argsEmpty = NO;
    NSData *targetKeyBytes = [targetKey dataUsingEncoding:NSUTF8StringEncoding];
    NSData *newValBytes = newValue ? [newValue dataUsingEncoding:NSUTF8StringEncoding] : nil;

    while (off < len) {
        NSUInteger fieldStart = off;
        uint64_t tag = 0;
        if (!WCReadVarint(b, len, &off, &tag)) return nil;
        uint32_t field = (uint32_t)(tag >> 3);
        uint32_t wire = (uint32_t)(tag & 7);

        if (wire == 0) {
            uint64_t v = 0;
            if (!WCReadVarint(b, len, &off, &v)) return nil;
            if (newValue != nil && resetTimes && (field == 4 || field == 5)) {
                // 写入时强制 startTimeSec = 0, endTimeSec = 0，避免旧过期实验不生效
                WCPBAppendVarintField(rebuilt, field, 0);
            } else {
                [rebuilt appendBytes:(b + fieldStart) length:(off - fieldStart)];
            }
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!WCReadVarint(b, len, &off, &size)) return nil;
            if (size > len || off + (NSUInteger)size > len) return nil;
            NSData *payload = [NSData dataWithBytes:(b + off) length:(NSUInteger)size];
            off += (NSUInteger)size;

            if (field == 6) {
                sawField6 = YES;
                NSMutableArray<NSData *> *ks = [NSMutableArray array];
                NSMutableArray<NSData *> *vs = [NSMutableArray array];
                BOOL hasInnerHeader = NO;
                if (!WCParsePairs((const uint8_t *)payload.bytes, payload.length, 0, ks, vs, NULL)) {
                    [ks removeAllObjects];
                    [vs removeAllObjects];
                    NSUInteger innerOff = 0;
                    uint64_t hv = 0;
                    if (WCReadVarint((const uint8_t *)payload.bytes, payload.length, &innerOff, &hv) &&
                        WCParsePairs((const uint8_t *)payload.bytes, payload.length, innerOff, ks, vs, NULL)) {
                        hasInnerHeader = YES;
                    } else {
                        return nil;
                    }
                }

                BOOL found = NO;
                for (NSInteger i = (NSInteger)ks.count - 1; i >= 0; i--) {
                    if ([ks[(NSUInteger)i] isEqualToData:targetKeyBytes]) {
                        if (newValBytes != nil) {
                            vs[(NSUInteger)i] = newValBytes;
                            found = YES;
                        } else {
                            [ks removeObjectAtIndex:(NSUInteger)i];
                            [vs removeObjectAtIndex:(NSUInteger)i];
                        }
                    }
                }
                if (newValBytes != nil && !found) {
                    [ks addObject:targetKeyBytes];
                    [vs addObject:newValBytes];
                }
                argsEmpty = (ks.count == 0);
                NSData *newArgs = WCEncodeContainer(ks, vs, hasInnerHeader);
                WCPBAppendBytesField(rebuilt, 6, newArgs);
            } else {
                [rebuilt appendBytes:(b + fieldStart) length:(off - fieldStart)];
            }
        } else if (wire == 5) {
            if (off + 4 > len) return nil;
            off += 4;
            [rebuilt appendBytes:(b + fieldStart) length:(off - fieldStart)];
        } else if (wire == 1) {
            if (off + 8 > len) return nil;
            off += 8;
            [rebuilt appendBytes:(b + fieldStart) length:(off - fieldStart)];
        } else {
            return nil;
        }
    }

    if (!sawField6 && newValBytes != nil) {
        NSMutableData *args = [NSMutableData data];
        WCPBAppendBareElement(args, targetKeyBytes);
        WCPBAppendBareElement(args, newValBytes);
        WCPBAppendBytesField(rebuilt, 6, args);
        argsEmpty = NO;
    }

    if (outArgsEmpty) *outArgsEmpty = argsEmpty;
    return rebuilt;
}

#pragma mark - 诊断辅助



#pragma mark - 备份与安全落盘

/// 备份目录里另存一份来源账号目录（WCExptBackupSourceFile），多账号时还原能写回原账号。
static NSString *_Nullable WCLabBackupFiles(NSString *dir, NSData *keyData, NSData *itemData, NSMutableString *log) {
    NSString *root = [WCExptStore backupRoot];
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *baseStamp = [fmt stringFromDate:[NSDate date]];
    NSFileManager *fm = NSFileManager.defaultManager;

    NSString *stamp = baseStamp;
    NSString *folder = [root stringByAppendingPathComponent:stamp];
    int suffix = 1;
    while ([fm fileExistsAtPath:folder]) {
        stamp = [NSString stringWithFormat:@"%@-%d", baseStamp, suffix++];
        folder = [root stringByAppendingPathComponent:stamp];
    }

    if (![fm createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil]) {
        [log appendString:NSLocalizedString(@"Couldn't create the backup folder\n", nil)];
        return nil;
    }

    NSString *keyBackup = [folder stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemBackup = [folder stringByAppendingPathComponent:kItemCacheName];
    if (![keyData writeToFile:keyBackup atomically:YES] ||
        ![itemData writeToFile:itemBackup atomically:YES]) {
        [log appendString:NSLocalizedString(@"Couldn't write the backup files\n", nil)];
        return nil;
    }
    [dir writeToFile:[folder stringByAppendingPathComponent:WCExptBackupSourceFile]
          atomically:YES encoding:NSUTF8StringEncoding error:nil];

    // 清理过旧备份，保留最近 kMaxBackups 份
    NSArray<NSString *> *all = [[fm contentsOfDirectoryAtPath:root error:nil]
                                sortedArrayUsingSelector:@selector(compare:)];
    for (NSUInteger i = 0; i + kMaxBackups < all.count; i++) {
        [fm removeItemAtPath:[root stringByAppendingPathComponent:all[i]] error:nil];
    }

    [log appendFormat:NSLocalizedString(@"Backed up the original cache to Backups/%@\n", nil), stamp];
    return stamp;
}

static BOOL WCLabAtomicWritePair(NSString *dir,
                                 NSData *origKeyData,
                                 NSData *origItemData,
                                 NSData *_Nullable newKeyData,
                                 NSData *_Nullable newItemData,
                                 NSString *_Nullable *_Nullable outBackupName,
                                 NSMutableString *log) {
    NSString *stamp = WCLabBackupFiles(dir, origKeyData, origItemData, log);
    if (!stamp) return NO;
    if (outBackupName) *outBackupName = stamp;

    NSString *keyPath = [dir stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemPath = [dir stringByAppendingPathComponent:kItemCacheName];

    // 先写 item 再写 key，防止 key 悬空引用
    if (newItemData) {
        NSString *diag = nil;
        if (![WCExptStore writeData:newItemData toPath:itemPath diagnostic:&diag]) {
            [log appendFormat:NSLocalizedString(@"Couldn't write %@: %@\n", nil), kItemCacheName, diag ?: NSLocalizedString(@"unknown", nil)];
            return NO;
        }
        NSData *check = [WCExptStore readFile:itemPath diagnostic:nil];
        if (![check isEqualToData:newItemData]) {
            [log appendFormat:NSLocalizedString(@"%@ failed read-back verification and was rolled back\n", nil), kItemCacheName];
            [WCExptStore writeData:origItemData toPath:itemPath diagnostic:nil];
            return NO;
        }
        [log appendFormat:NSLocalizedString(@"%@ written and verified (%lu → %lu B)\n", nil),
         kItemCacheName, (unsigned long)origItemData.length, (unsigned long)newItemData.length];
    }

    if (newKeyData) {
        NSString *diag = nil;
        if (![WCExptStore writeData:newKeyData toPath:keyPath diagnostic:&diag]) {
            [log appendFormat:NSLocalizedString(@"Couldn't write %@: %@. Rolling back item\n", nil), kKeyCacheName, diag ?: NSLocalizedString(@"unknown", nil)];
            if (newItemData) [WCExptStore writeData:origItemData toPath:itemPath diagnostic:nil];
            return NO;
        }
        NSData *check = [WCExptStore readFile:keyPath diagnostic:nil];
        if (![check isEqualToData:newKeyData]) {
            [log appendFormat:NSLocalizedString(@"%@ failed read-back verification. Both tables were rolled back\n", nil), kKeyCacheName];
            [WCExptStore writeData:origKeyData toPath:keyPath diagnostic:nil];
            if (newItemData) [WCExptStore writeData:origItemData toPath:itemPath diagnostic:nil];
            return NO;
        }
        [log appendFormat:NSLocalizedString(@"%@ written and verified (%lu → %lu B)\n", nil),
         kKeyCacheName, (unsigned long)origKeyData.length, (unsigned long)newKeyData.length];
    }

    return YES;
}

#pragma mark - WCLabExptEngine 实现

@implementation WCLabExptEngine

+ (NSData *)encodeItemWithExptId:(uint32_t)exptId
                             key:(NSString *)key
                           value:(NSString *)value {
    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSData *valBytes = [value dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];

    NSMutableData *args = [NSMutableData dataWithCapacity:keyBytes.length + valBytes.length + 8];
    WCPBAppendBareElement(args, keyBytes);
    WCPBAppendBareElement(args, valBytes);

    NSMutableData *item = [NSMutableData dataWithCapacity:args.length + 32];
    WCPBAppendVarintField(item, 1, exptId); // exptId
    WCPBAppendVarintField(item, 2, 0);      // groupId
    WCPBAppendVarintField(item, 3, 0);      // exptSeq
    WCPBAppendVarintField(item, 4, 0);      // startTimeSec = 0
    WCPBAppendVarintField(item, 5, 0);      // endTimeSec = 0
    WCPBAppendBytesField(item, 6, args);    // exptArgs
    WCPBAppendVarintField(item, 7, 0);      // exptType
    WCPBAppendVarintField(item, 8, 0);      // subType
    WCPBAppendVarintField(item, 10, 0);     // fromSystem = 0
    WCPBAppendVarintField(item, 11, 0);     // bucketSrc
    WCPBAppendVarintField(item, 13, 0);     // useFlag = 0
    return item;
}

+ (BOOL)applyBatchInMemory:(NSDictionary<NSString *, NSString *> *)entries
                replaceAll:(BOOL)replaceAll
                   keyData:(NSData *)keyData
                  itemData:(NSData *)itemData
                outKeyData:(NSData * _Nullable * _Nonnull)outKeyData
               outItemData:(NSData * _Nullable * _Nonnull)outItemData
                     added:(NSUInteger *)outAdded
                   updated:(NSUInteger *)outUpdated
                  strategy:(NSString * _Nullable * _Nullable)outStrategy
                     error:(NSString * _Nullable * _Nullable)outError {
    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *kvs = [NSMutableArray array];
    NSMutableArray<NSData *> *iks = [NSMutableArray array];
    NSMutableArray<NSData *> *ivs = [NSMutableArray array];
    WCLabContainerHeader kh = {YES, 0, 0};
    WCLabContainerHeader ih = {YES, 0, 0};

    if (!replaceAll) {
        NSString *err = nil;
        if (!WCParseContainer(keyData, ks, kvs, &kh, &err)) {
            if (outError) *outError = [NSString stringWithFormat:@"%@: %@", kKeyCacheName, err];
            return NO;
        }
        if (!WCParseContainer(itemData, iks, ivs, &ih, &err)) {
            if (outError) *outError = [NSString stringWithFormat:@"%@: %@", kItemCacheName, err];
            return NO;
        }
    }

    // 建 O(1) 索引表
    NSMutableDictionary<NSString *, NSNumber *> *keyIdxMap = [NSMutableDictionary dictionaryWithCapacity:ks.count + entries.count];
    for (NSUInteger i = 0; i < ks.count; i++) {
        NSString *k = [[NSString alloc] initWithData:ks[i] encoding:NSUTF8StringEncoding];
        if (k.length) keyIdxMap[k] = @(i);
    }

    NSMutableDictionary<NSString *, NSNumber *> *itemIdxMap = [NSMutableDictionary dictionaryWithCapacity:iks.count + entries.count];
    uint32_t nextSyntheticId = WCLabSyntheticExptIdBase;
    for (NSUInteger i = 0; i < iks.count; i++) {
        NSString *eid = [[NSString alloc] initWithData:iks[i] encoding:NSUTF8StringEncoding];
        if (eid.length) {
            itemIdxMap[eid] = @(i);
            unsigned long long num = strtoull(eid.UTF8String, NULL, 10);
            if (num >= nextSyntheticId && num < 0x7FFFFFFEu) {
                nextSyntheticId = (uint32_t)num + 1;
            }
        }
    }

    NSUInteger added = 0;
    NSUInteger updated = 0;
    NSArray<NSString *> *sortedKeys = [[entries allKeys] sortedArrayUsingSelector:@selector(compare:)];

    for (NSString *key in sortedKeys) {
        NSString *val = entries[key];
        if (!key.length || ![val isKindOfClass:NSString.class]) continue;

        NSNumber *existingKeyIdx = keyIdxMap[key];
        if (existingKeyIdx != nil) {
            NSUInteger kIdx = existingKeyIdx.unsignedIntegerValue;
            NSString *eid = [[NSString alloc] initWithData:kvs[kIdx] encoding:NSUTF8StringEncoding];
            NSNumber *existingItemIdx = eid.length ? itemIdxMap[eid] : nil;

            if (existingItemIdx != nil) {
                NSUInteger iIdx = existingItemIdx.unsignedIntegerValue;
                NSData *patched = WCPatchItemExptArgs(ivs[iIdx], key, val, YES, NULL);
                if (!patched) {
                    // 解析不了就整批放弃：重建 item 会丢掉同一 item 里其它实验的参数。
                    if (outError) *outError = [NSString stringWithFormat:NSLocalizedString(@"Can't parse the experiment entry for %@ (exptId=%@). Nothing was written", nil), key, eid];
                    return NO;
                }
                ivs[iIdx] = patched;
            } else {
                // key 存在但 item 缺失，重新补回 item
                uint32_t eidNum = eid.length ? (uint32_t)strtoul(eid.UTF8String, NULL, 10) : 0;
                if (eidNum == 0) {
                    while (itemIdxMap[[NSString stringWithFormat:@"%u", nextSyntheticId]] != nil) {
                        nextSyntheticId++;
                    }
                    eidNum = nextSyntheticId++;
                    eid = [NSString stringWithFormat:@"%u", eidNum];
                    kvs[kIdx] = [eid dataUsingEncoding:NSUTF8StringEncoding];
                }
                NSData *newItem = [self encodeItemWithExptId:eidNum key:key value:val];
                itemIdxMap[eid] = @(iks.count);
                [iks addObject:[eid dataUsingEncoding:NSUTF8StringEncoding]];
                [ivs addObject:newItem];
            }
            updated++;
        } else {
            // 新 key：优先把参数挂到一条微信已经认可的 item 上（真实 exptId + 其它字段原样），
            // 微信若按 exptId 过滤未知实验，合成 ID 会被丢掉；复用现有 item 可以绕过这一点。
            BOOL reused = NO;
            if (entries.count == 1) {
                uint64_t now = (uint64_t)[NSDate date].timeIntervalSince1970;
                for (NSUInteger i = 0; i < ivs.count && !reused; i++) {
                    uint32_t donorId = 0;
                    uint64_t donorEnd = 0;
                    if (!WCItemInfo(ivs[i], &donorId, &donorEnd) || donorId == 0) continue;
                    if (donorEnd != 0 && donorEnd < now) continue;
                    NSString *donorEid = [[NSString alloc] initWithData:iks[i] encoding:NSUTF8StringEncoding];
                    if (!donorEid.length) continue;
                    NSData *patched = WCPatchItemExptArgs(ivs[i], key, val, NO, NULL);
                    if (!patched) continue;
                    ivs[i] = patched;
                    keyIdxMap[key] = @(ks.count);
                    [ks addObject:[key dataUsingEncoding:NSUTF8StringEncoding]];
                    [kvs addObject:[donorEid dataUsingEncoding:NSUTF8StringEncoding]];
                    if (outStrategy) *outStrategy = [NSString stringWithFormat:NSLocalizedString(@"reused existing item (exptId=%@)", nil), donorEid];
                    reused = YES;
                    added++;
                }
            }
            if (reused) continue;

            // 没有可复用的 item：分配唯一合成 exptId
            NSString *eid = [NSString stringWithFormat:@"%u", nextSyntheticId];
            while (itemIdxMap[eid] != nil) {
                nextSyntheticId++;
                eid = [NSString stringWithFormat:@"%u", nextSyntheticId];
            }
            uint32_t allocated = nextSyntheticId++;
            if (outStrategy && !*outStrategy) {
                *outStrategy = [NSString stringWithFormat:@"新建合成 item（exptId=%@）", eid];
            }
            NSData *eidBytes = [eid dataUsingEncoding:NSUTF8StringEncoding];
            NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding];
            NSData *itemBytes = [self encodeItemWithExptId:allocated key:key value:val];

            keyIdxMap[key] = @(ks.count);
            [ks addObject:keyBytes];
            [kvs addObject:eidBytes];

            itemIdxMap[eid] = @(iks.count);
            [iks addObject:eidBytes];
            [ivs addObject:itemBytes];
            added++;
        }
    }

    *outKeyData = WCEncodeContainer(ks, kvs, kh.hasHeader);
    *outItemData = WCEncodeContainer(iks, ivs, ih.hasHeader);
    if (outAdded) *outAdded = added;
    if (outUpdated) *outUpdated = updated;
    return YES;
}

#pragma mark - 磁盘操作

+ (WCLabExptSnapshot *)readAllInDirectory:(NSString *)dir {
    WCLabExptSnapshot *snap = [WCLabExptSnapshot new];
    snap.entries = @[];
    snap.keyValues = @{};
    snap.ok = NO;

    if (!dir.length) {
        snap.log = NSLocalizedString(@"The mmexpt directory path is empty", nil);
        return snap;
    }

    NSString *keyPath = [dir stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemPath = [dir stringByAppendingPathComponent:kItemCacheName];
    NSString *kDiag = nil, *iDiag = nil;
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:&kDiag];
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:&iDiag];
    if (!keyData || !itemData) {
        snap.log = [NSString stringWithFormat:NSLocalizedString(@"Couldn't read the cache (key: %@, item: %@)", nil),
                    kDiag ?: @"OK", iDiag ?: @"OK"];
        return snap;
    }

    snap.keyFileSize = keyData.length;
    snap.itemFileSize = itemData.length;

    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *kvs = [NSMutableArray array];
    NSMutableArray<NSData *> *iks = [NSMutableArray array];
    NSMutableArray<NSData *> *ivs = [NSMutableArray array];
    NSString *err = nil;
    if (!WCParseContainer(keyData, ks, kvs, NULL, &err)) {
        snap.log = [NSString stringWithFormat:NSLocalizedString(@"Couldn't parse %@: %@", nil), kKeyCacheName, err];
        return snap;
    }
    if (!WCParseContainer(itemData, iks, ivs, NULL, &err)) {
        snap.log = [NSString stringWithFormat:NSLocalizedString(@"Couldn't parse %@: %@", nil), kItemCacheName, err];
        return snap;
    }

    NSMutableDictionary<NSString *, NSData *> *itemById = [NSMutableDictionary dictionaryWithCapacity:iks.count];
    for (NSUInteger i = 0; i < iks.count; i++) {
        NSString *eid = [[NSString alloc] initWithData:iks[i] encoding:NSUTF8StringEncoding];
        if (eid.length) itemById[eid] = ivs[i];
    }

    NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *argsCache =
        [NSMutableDictionary dictionaryWithCapacity:iks.count];
    NSMutableArray<WCLabExptEntry *> *entries = [NSMutableArray arrayWithCapacity:ks.count];
    NSMutableDictionary<NSString *, NSString *> *kv = [NSMutableDictionary dictionaryWithCapacity:ks.count];

    for (NSUInteger i = 0; i < ks.count; i++) {
        NSString *key = [[NSString alloc] initWithData:ks[i] encoding:NSUTF8StringEncoding];
        NSString *eid = [[NSString alloc] initWithData:kvs[i] encoding:NSUTF8StringEncoding];
        if (!key.length || !eid.length) continue;

        NSDictionary<NSString *, NSString *> *args = argsCache[eid];
        if (!args) {
            NSData *rawItem = itemById[eid];
            NSData *f6 = rawItem ? WCExtractField6FromItem(rawItem) : nil;
            args = f6 ? WCParseExptArgsDict(f6) : @{};
            argsCache[eid] = args;
        }
        NSString *val = args[key];
        if (val == nil) continue;

        kv[key] = val;
        WCLabExptEntry *entry = [WCLabExptEntry new];
        entry.key = key;
        entry.value = val;
        entry.exptId = eid;
        unsigned long long eidNum = strtoull(eid.UTF8String, NULL, 10);
        entry.isLabManaged = (eidNum >= (unsigned long long)WCLabSyntheticExptIdBase);
        [entries addObject:entry];
    }

    [entries sortUsingComparator:^NSComparisonResult(WCLabExptEntry *a, WCLabExptEntry *b) {
        return [a.key compare:b.key];
    }];

    snap.ok = YES;
    snap.entries = entries;
    snap.keyValues = kv;
    snap.keyCount = entries.count;
    snap.itemCount = iks.count;
    snap.log = [NSString stringWithFormat:NSLocalizedString(@"Read OK: %lu valid keys, %lu items (key %.1f KB / item %.1f KB)", nil),
                (unsigned long)entries.count, (unsigned long)iks.count,
                keyData.length / 1024.0, itemData.length / 1024.0];
    return snap;
}

+ (WCLabKeyState *)stateForKey:(NSString *)key inDirectory:(NSString *)dir {
    WCLabKeyState *state = [WCLabKeyState new];
    NSMutableString *log = [NSMutableString string];
    if (!key.length || !dir.length) {
        state.log = NSLocalizedString(@"Missing parameters", nil);
        return state;
    }

    NSString *keyPath = [dir stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemPath = [dir stringByAppendingPathComponent:kItemCacheName];
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:nil];
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:nil];
    if (!keyData || !itemData) {
        state.log = NSLocalizedString(@"Couldn't read the cache files", nil);
        return state;
    }

    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *kvs = [NSMutableArray array];
    NSMutableArray<NSData *> *iks = [NSMutableArray array];
    NSMutableArray<NSData *> *ivs = [NSMutableArray array];
    NSString *err = nil;
    if (!WCParseContainer(keyData, ks, kvs, NULL, &err) ||
        !WCParseContainer(itemData, iks, ivs, NULL, &err)) {
        state.log = [NSString stringWithFormat:NSLocalizedString(@"Couldn't parse the container: %@", nil), err ?: NSLocalizedString(@"unknown", nil)];
        return state;
    }

    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding];
    NSData *eidBytes = nil;
    for (NSUInteger i = 0; i < ks.count; i++) {
        if ([ks[i] isEqualToData:keyBytes]) {
            state.exists = YES;
            eidBytes = kvs[i];
            state.exptId = [[NSString alloc] initWithData:eidBytes encoding:NSUTF8StringEncoding];
            break;
        }
    }
    if (!state.exists) {
        [log appendFormat:NSLocalizedString(@"%@ isn't in the local cache", nil), key];
        state.log = log;
        return state;
    }

    for (NSUInteger i = 0; i < iks.count; i++) {
        if ([iks[i] isEqualToData:eidBytes]) {
            state.itemBytes = ivs[i];
            break;
        }
    }
    if (state.itemBytes) {
        NSData *f6 = WCExtractField6FromItem(state.itemBytes);
        if (f6) {
            state.value = WCParseExptArgsDict(f6)[key];
        }
    }
    [log appendFormat:@"%@ → exptId=%@, value=%@", key, state.exptId ?: @"?", state.value ?: @"(nil)"];
    state.log = log;
    return state;
}

+ (WCLabWriteResult *)writeKey:(NSString *)key
                         value:(NSString *)value
                   inDirectory:(NSString *)dir {
    if (!key.length || !value.length || !dir.length) {
        WCLabWriteResult *r = [WCLabWriteResult new];
        r.ok = NO;
        r.log = NSLocalizedString(@"Missing parameters", nil);
        return r;
    }
    return [self applyBatch:@{ key: value } replaceAll:NO inDirectory:dir];
}

+ (WCLabWriteResult *)restoreKey:(NSString *)key
                          exptId:(NSString *)exptId
                       itemBytes:(NSData *)itemBytes
                     inDirectory:(NSString *)dir {
    WCLabWriteResult *result = [WCLabWriteResult new];
    NSMutableString *log = [NSMutableString string];
    result.ok = NO;

    if (!key.length || !dir.length) {
        result.log = NSLocalizedString(@"Missing parameters", nil);
        return result;
    }

    NSString *keyPath = [dir stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemPath = [dir stringByAppendingPathComponent:kItemCacheName];
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:nil];
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:nil];
    if (!keyData || !itemData) {
        result.log = NSLocalizedString(@"Couldn't read the cache files", nil);
        return result;
    }

    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *kvs = [NSMutableArray array];
    NSMutableArray<NSData *> *iks = [NSMutableArray array];
    NSMutableArray<NSData *> *ivs = [NSMutableArray array];
    WCLabContainerHeader kh = {YES, 0, 0}, ih = {YES, 0, 0};
    NSString *err = nil;
    if (!WCParseContainer(keyData, ks, kvs, &kh, &err) ||
        !WCParseContainer(itemData, iks, ivs, &ih, &err)) {
        result.log = [NSString stringWithFormat:NSLocalizedString(@"Structure check failed. The operation was refused: %@", nil), err ?: NSLocalizedString(@"unknown", nil)];
        return result;
    }

    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding];
    NSData *resolvedEidBytes = exptId.length ? [exptId dataUsingEncoding:NSUTF8StringEncoding] : nil;

    // 若未传入 exptId，则从当前 key 表中查找
    if (!resolvedEidBytes) {
        for (NSUInteger i = 0; i < ks.count; i++) {
            if ([ks[i] isEqualToData:keyBytes]) {
                resolvedEidBytes = kvs[i];
                break;
            }
        }
    }

    NSData *newKeyData = nil;
    NSData *newItemData = nil;

    if (itemBytes == nil) {
        // 移除该 key
        NSUInteger removedKeys = 0;
        for (NSInteger i = (NSInteger)ks.count - 1; i >= 0; i--) {
            if ([ks[(NSUInteger)i] isEqualToData:keyBytes]) {
                [ks removeObjectAtIndex:(NSUInteger)i];
                [kvs removeObjectAtIndex:(NSUInteger)i];
                removedKeys++;
            }
        }
        // 检查是否还有其它 key 引用同一个 exptId
        BOOL eidStillReferenced = NO;
        if (resolvedEidBytes) {
            for (NSUInteger i = 0; i < kvs.count; i++) {
                if ([kvs[i] isEqualToData:resolvedEidBytes]) {
                    eidStillReferenced = YES;
                    break;
                }
            }
        }
        NSUInteger removedItems = 0;
        if (resolvedEidBytes) {
            for (NSInteger i = (NSInteger)iks.count - 1; i >= 0; i--) {
                if ([iks[(NSUInteger)i] isEqualToData:resolvedEidBytes]) {
                    if (eidStillReferenced) {
                        BOOL empty = NO;
                        NSData *patched = WCPatchItemExptArgs(ivs[(NSUInteger)i], key, nil, NO, &empty);
                        if (patched && !empty) {
                            ivs[(NSUInteger)i] = patched;
                        }
                    } else {
                        [iks removeObjectAtIndex:(NSUInteger)i];
                        [ivs removeObjectAtIndex:(NSUInteger)i];
                        removedItems++;
                    }
                }
            }
        }
        if (removedKeys == 0 && removedItems == 0) {
            result.ok = YES;
            result.log = [NSString stringWithFormat:NSLocalizedString(@"%@ is no longer in the cache. Nothing to restore", nil), key];
            return result;
        }
        result.removedCount = removedKeys;
        [log appendFormat:NSLocalizedString(@"Removed %@ (%lu from the key table, %lu from the item table)\n", nil),
         key, (unsigned long)removedKeys, (unsigned long)removedItems];
        newKeyData = WCEncodeContainer(ks, kvs, kh.hasHeader);
        newItemData = WCEncodeContainer(iks, ivs, ih.hasHeader);
    } else {
        if (!resolvedEidBytes.length) {
            result.log = NSLocalizedString(@"Restore failed: the original exptId is missing", nil);
            return result;
        }
        NSUInteger itemIdx = NSNotFound;
        for (NSUInteger i = 0; i < iks.count; i++) {
            if ([iks[i] isEqualToData:resolvedEidBytes]) { itemIdx = i; break; }
        }
        if (itemIdx == NSNotFound) {
            [iks addObject:resolvedEidBytes];
            [ivs addObject:itemBytes];
        } else {
            ivs[itemIdx] = itemBytes;
        }
        newItemData = WCEncodeContainer(iks, ivs, ih.hasHeader);

        BOOL keyFound = NO;
        for (NSUInteger i = 0; i < ks.count; i++) {
            if ([ks[i] isEqualToData:keyBytes]) {
                kvs[i] = resolvedEidBytes;
                keyFound = YES;
                break;
            }
        }
        if (!keyFound) {
            [ks addObject:keyBytes];
            [kvs addObject:resolvedEidBytes];
        }
        newKeyData = WCEncodeContainer(ks, kvs, kh.hasHeader);
        result.updatedCount = 1;
        [log appendFormat:NSLocalizedString(@"Restored %@ to the original item (%lu bytes)\n", nil), key, (unsigned long)itemBytes.length];
    }

    NSString *backupName = nil;
    if (!WCLabAtomicWritePair(dir, keyData, itemData, newKeyData, newItemData, &backupName, log)) {
        result.log = log;
        return result;
    }

    result.ok = YES;
    result.backupName = backupName;
    result.log = log;
    return result;
}

+ (WCLabWriteResult *)applyBatch:(NSDictionary<NSString *, NSString *> *)entries
                      replaceAll:(BOOL)replaceAll
                     inDirectory:(NSString *)dir {
    WCLabWriteResult *result = [WCLabWriteResult new];
    NSMutableString *log = [NSMutableString string];
    result.ok = NO;

    if (!dir.length || entries.count == 0) {
        result.log = NSLocalizedString(@"No directory or nothing to write", nil);
        return result;
    }

    NSString *keyPath = [dir stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemPath = [dir stringByAppendingPathComponent:kItemCacheName];
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:nil] ?: [NSData data];
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:nil] ?: [NSData data];

    NSData *newKeyData = nil;
    NSData *newItemData = nil;
    NSUInteger added = 0, updated = 0;
    NSString *err = nil;
    NSString *strategy = nil;
    if (![self applyBatchInMemory:entries
                       replaceAll:replaceAll
                          keyData:keyData
                         itemData:itemData
                       outKeyData:&newKeyData
                      outItemData:&newItemData
                            added:&added
                          updated:&updated
                         strategy:&strategy
                            error:&err]) {
        result.log = err ?: NSLocalizedString(@"Batch encoding failed", nil);
        return result;
    }

    [log appendFormat:NSLocalizedString(@"Mode: %@, %lu entries to write (%lu new / %lu overwritten)\n", nil),
     replaceAll ? NSLocalizedString(@"Replace", nil) : NSLocalizedString(@"Merge", nil), (unsigned long)entries.count,
     (unsigned long)added, (unsigned long)updated];
    if (strategy.length) [log appendFormat:NSLocalizedString(@"Write method: %@\n", nil), strategy];

    NSString *backupName = nil;
    if (!WCLabAtomicWritePair(dir, keyData, itemData, newKeyData, newItemData, &backupName, log)) {
        result.log = log;
        return result;
    }

    result.ok = YES;
    result.addedCount = added;
    result.updatedCount = updated;
    result.strategy = strategy;
    result.backupName = backupName;
    result.log = log;
    return result;
}

+ (NSString *)createManualBackupForDirectory:(NSString *)dir log:(NSString * _Nullable * _Nullable)outLog {
    NSMutableString *log = [NSMutableString string];
    NSString *keyPath = [dir stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemPath = [dir stringByAppendingPathComponent:kItemCacheName];
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:nil];
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:nil];
    if (!keyData || !itemData) {
        if (outLog) *outLog = NSLocalizedString(@"Can't read exptappkey.cache or exptappitem.cache", nil);
        return nil;
    }
    NSString *stamp = WCLabBackupFiles(dir, keyData, itemData, log);
    if (outLog) *outLog = log;
    return stamp;
}

#pragma mark - 校验与诊断

+ (NSString *)verifyKey:(NSString *)key inDirectory:(NSString *)dir {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:NSLocalizedString(@"Verifying key: %@\nDirectory: %@\n\n", nil), key, dir];

    WCLabKeyState *state = [self stateForKey:key inDirectory:dir];
    if (!state.exists) {
        [out appendFormat:NSLocalizedString(@"[FAIL] Key not found in %@\n", nil), kKeyCacheName];
        return out;
    }
    [out appendFormat:NSLocalizedString(@"[OK] Found in the key table → exptId = %@\n", nil), state.exptId ?: @"?"];

    if (!state.itemBytes.length) {
        [out appendFormat:NSLocalizedString(@"[FAIL] The matching item is missing in %@ (broken mapping)\n", nil), kItemCacheName];
        return out;
    }
    [out appendFormat:NSLocalizedString(@"[OK] Found in the item table (%lu bytes)\n", nil), (unsigned long)state.itemBytes.length];

    // 解析 MMExptItem 关键字段
    const uint8_t *b = (const uint8_t *)state.itemBytes.bytes;
    NSUInteger len = state.itemBytes.length, off = 0;
    uint64_t fExptId = 0, fStart = 0, fEnd = 0, fFromSystem = 0, fUseFlag = 0;
    BOOL hasArgs = NO;
    while (off < len) {
        uint64_t tag = 0;
        if (!WCReadVarint(b, len, &off, &tag)) break;
        uint32_t field = (uint32_t)(tag >> 3), wire = (uint32_t)(tag & 7);
        if (wire == 0) {
            uint64_t v = 0;
            if (!WCReadVarint(b, len, &off, &v)) break;
            if (field == 1) fExptId = v;
            else if (field == 4) fStart = v;
            else if (field == 5) fEnd = v;
            else if (field == 10) fFromSystem = v;
            else if (field == 13) fUseFlag = v;
        } else if (wire == 2) {
            uint64_t sz = 0;
            if (!WCReadVarint(b, len, &off, &sz) || off + (NSUInteger)sz > len) break;
            if (field == 6) hasArgs = YES;
            off += (NSUInteger)sz;
        } else if (wire == 5) { if (off + 4 > len) break; off += 4; }
        else if (wire == 1) { if (off + 8 > len) break; off += 8; }
        else break;
    }

    uint32_t now = (uint32_t)[[NSDate date] timeIntervalSince1970];
    unsigned long long parsedEid = state.exptId.length ? strtoull(state.exptId.UTF8String, NULL, 10) : 0;

    [out appendFormat:NSLocalizedString(@"  exptId is non-zero: %@ (%llu)\n", nil), fExptId != 0 ? NSLocalizedString(@"pass", nil) : NSLocalizedString(@"fail", nil), (unsigned long long)fExptId];
    [out appendFormat:NSLocalizedString(@"  IDs match in both tables: %@\n", nil), parsedEid == fExptId ? NSLocalizedString(@"pass", nil) : NSLocalizedString(@"fail", nil)];
    [out appendFormat:NSLocalizedString(@"  isReady validity: %@ (start=%llu, end=%llu)\n", nil),
     (fStart <= now && (fEnd == 0 || fEnd >= now)) ? NSLocalizedString(@"valid", nil) : NSLocalizedString(@"not started/expired", nil),
     (unsigned long long)fStart, (unsigned long long)fEnd];
    [out appendFormat:NSLocalizedString(@"  exptArgs present: %@, value read = \"%@\"\n", nil),
     hasArgs ? NSLocalizedString(@"pass", nil) : NSLocalizedString(@"fail", nil), state.value ?: @"(nil)"];
    [out appendFormat:@"  fromSystem = %llu, useFlag = %llu\n",
     (unsigned long long)fFromSystem, (unsigned long long)fUseFlag];

    return out;
}

@end
