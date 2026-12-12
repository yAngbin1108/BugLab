// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLabExptEngine.h
//  WCLab 多键值 / 批量 PBCoder 实验缓存引擎
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// WCLab 分配的合成 exptId 起始值（正 32 位整数，与微信服务端下发 ID 隔离）。
extern const uint32_t WCLabSyntheticExptIdBase;

@interface WCLabExptEntry : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *value;
@property (nonatomic, copy) NSString *exptId;
@property (nonatomic) BOOL isLabManaged;
@end

@interface WCLabExptSnapshot : NSObject
@property (nonatomic) BOOL ok;
@property (nonatomic, copy) NSArray<WCLabExptEntry *> *entries;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *keyValues;
@property (nonatomic) NSUInteger keyCount;
@property (nonatomic) NSUInteger itemCount;
@property (nonatomic) NSUInteger keyFileSize;
@property (nonatomic) NSUInteger itemFileSize;
@property (nonatomic, copy) NSString *log;
@end

@interface WCLabKeyState : NSObject
@property (nonatomic) BOOL exists;
@property (nonatomic, copy, nullable) NSString *exptId;
@property (nonatomic, copy, nullable) NSData *itemBytes;
@property (nonatomic, copy, nullable) NSString *value;
@property (nonatomic, copy) NSString *log;
@end

@interface WCLabWriteResult : NSObject
@property (nonatomic) BOOL ok;
@property (nonatomic) NSUInteger addedCount;
@property (nonatomic) NSUInteger updatedCount;
@property (nonatomic) NSUInteger removedCount;
@property (nonatomic, copy, nullable) NSString *backupName;
@property (nonatomic, copy) NSString *log;
/// 本次新增 key 用的写入策略（复用已有 item / 新建合成 item），便于界面直接提示。
@property (nonatomic, copy, nullable) NSString *strategy;
@end

@interface WCLabExptEngine : NSObject

#pragma mark - 读取

/// 单次扫描读取 mmexpt 下全部有效 key -> value（O(N) 哈希匹配）。
+ (WCLabExptSnapshot *)readAllInDirectory:(NSString *)dir;

/// 查询单个 key 的当前状态（含原始 item 字节，便于关闭开关时精确还原）。
+ (WCLabKeyState *)stateForKey:(NSString *)key inDirectory:(NSString *)dir;

#pragma mark - 写入 / 还原 / 批量应用

/// 幂等写入单个 key=value：
/// - 若 key 已存在，仅修改其所属 MMExptItem 的 exptArgs 中该 key，保留同 item 内的其他兄弟 key；
/// - 若 key 不存在，分配一个新的不冲突合成 exptId (>= WCLabSyntheticExptIdBase) 并写入两个缓存文件。
+ (WCLabWriteResult *)writeKey:(NSString *)key
                         value:(NSString *)value
                   inDirectory:(NSString *)dir;

/// 还原单个 key：
/// - itemBytes 为 nil 表示原本不存在，从两个 map 中安全移除（若 item 中还有兄弟 key 则只删该 key）；
/// - itemBytes 非 nil 则把 item 恢复为原始字节并确保 key 映射存在。
+ (WCLabWriteResult *)restoreKey:(NSString *)key
                          exptId:(nullable NSString *)exptId
                       itemBytes:(nullable NSData *)itemBytes
                     inDirectory:(NSString *)dir;

/// 原子批量写入多个 key=value（支持数千条配置单次写入，自动备份与回读校验）。
/// - replaceAll = NO：覆写模式（保留原缓存，更新同名项，新增缺失项）；
/// - replaceAll = YES：替换模式（以 entries 全量重建两个缓存文件）。
+ (WCLabWriteResult *)applyBatch:(NSDictionary<NSString *, NSString *> *)entries
                      replaceAll:(BOOL)replaceAll
                     inDirectory:(NSString *)dir;

/// 手动创建一份 mmexpt 备份，返回备份目录名（失败返回 nil）。
+ (nullable NSString *)createManualBackupForDirectory:(NSString *)dir
                                                  log:(NSString * _Nullable * _Nullable)outLog;

#pragma mark - 校验与诊断

/// 校验单个 key 的两表映射与 MMExptItem 字段有效性。
+ (NSString *)verifyKey:(NSString *)key inDirectory:(NSString *)dir;

#pragma mark - 纯内存编解码（便于单元测试）

+ (NSData *)encodeItemWithExptId:(uint32_t)exptId
                             key:(NSString *)key
                           value:(NSString *)value;

+ (BOOL)applyBatchInMemory:(NSDictionary<NSString *, NSString *> *)entries
                replaceAll:(BOOL)replaceAll
                   keyData:(NSData *)keyData
                  itemData:(NSData *)itemData
                outKeyData:(NSData * _Nullable * _Nonnull)outKeyData
               outItemData:(NSData * _Nullable * _Nonnull)outItemData
                     added:(nullable NSUInteger *)outAdded
                   updated:(nullable NSUInteger *)outUpdated
                  strategy:(NSString * _Nullable * _Nullable)outStrategy
                     error:(NSString * _Nullable * _Nullable)outError;

@end

NS_ASSUME_NONNULL_END
