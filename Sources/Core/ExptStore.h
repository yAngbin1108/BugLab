// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  ExptStore.h
//  微信 mmexpt 实验缓存文件的读写、备份目录与还原。
//
//  目标路径（由微信 8.0.81 反汇编确认）：
//    <微信 Data 容器>/Library/Caches/<MD5(用户名)>/mmexpt/
//      exptappkey.cache   NSDictionary<NSString, NSString>  key -> exptId
//      exptappitem.cache  NSDictionary<NSString, MMExptItem> exptId -> item  （值在 exptArgs）
//
//  所有读写都在沙盒扩展保护下进行：每次操作先为 mmexpt 目录申请扩展，结束即释放。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 备份目录里记录来源账号目录的文件名。
extern NSString *const WCExptBackupSourceFile;

@interface WCExptStore : NSObject

/// 读取文件内容。
+ (nullable NSData *)readFile:(NSString *)path diagnostic:(NSString *_Nullable *_Nullable)diag;

/// 写入文件内容（整文件覆盖）。
+ (BOOL)writeData:(NSData *)data toPath:(NSString *)path diagnostic:(NSString *_Nullable *_Nullable)diag;

/// 备份根目录（App 沙盒 Documents/Backups，可用「文件」App 或 iTunes 导出）。
+ (NSString *)backupRoot;

/// 列出已有备份（按时间倒序）。
+ (NSArray<NSString *> *)listBackups;

/// 备份来自哪个账号目录；旧备份没有记录时返回 nil。
+ (nullable NSString *)sourceDirectoryOfBackup:(NSString *)backupName;

/// 从指定备份还原到 mmexpt 目录，只写回两个缓存文件。
+ (BOOL)restoreFromBackup:(NSString *)backupName toDirectory:(NSString *)dir diagnostic:(NSString *_Nullable *_Nullable)diag;

@end

NS_ASSUME_NONNULL_END
