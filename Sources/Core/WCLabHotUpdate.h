// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLabHotUpdate.h
//  从 WCCC 迁移的纯数据层微信热更新文件管理（Library/Caches/Moss/WCUpdate）
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface WCLabHotUpdateStatus : NSObject
@property (nonatomic) BOOL hasUpdate;
@property (nonatomic, copy, nullable) NSString *versionHex;
@property (nonatomic, copy, nullable) NSString *md5Short;
@property (nonatomic, copy, nullable) NSString *zipFileName;
@property (nonatomic, copy, nullable) NSString *zipPath;
@property (nonatomic) unsigned long long zipSize;
@property (nonatomic, copy, nullable) NSDate *modifiedDate;
@property (nonatomic) BOOL hasExtractedDir;
@property (nonatomic, copy) NSString *log;
@end

@interface WCLabHotUpdate : NSObject

/// 检测微信容器下 Library/Caches/Moss/WCUpdate 中的热更新状态。
+ (WCLabHotUpdateStatus *)inspectInContainer:(NSString *)containerPath;

/// 清空 Library/Caches/Moss/WCUpdate 目录。
+ (BOOL)clearInContainer:(NSString *)containerPath error:(NSString * _Nullable * _Nullable)outError;

/// 将当前热更新 zip 备份到 App Documents/HotUpdateBackups，返回备份文件路径。
+ (nullable NSString *)backupFromContainer:(NSString *)containerPath
                                     error:(NSString * _Nullable * _Nullable)outError;

/// 将外部选择的 zip 文件恢复到 Library/Caches/Moss/WCUpdate，同时删除旧解压目录。
+ (BOOL)restoreZipAtPath:(NSString *)srcZipPath
             toContainer:(NSString *)containerPath
              versionHex:(nullable NSString *)versionHex
                   error:(NSString * _Nullable * _Nullable)outError;

@end

NS_ASSUME_NONNULL_END
