// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLabDynaCfg.h
//  读写微信的动态配置（服务端下发的 dynacfg）。
//
//  动态配置存在账号目录（mmexpt 的上一级，新版在 Library/WechatPrivate/<md5>）：
//    dynacfg.xml            <sysmsg><dynacfg><Item key="…">值</Item>…</dynacfg></sysmsg>
//    DynaCfg_split.archive  NSKeyedArchiver 归档的字典，加载时覆盖在 xml 上
//  微信启动时读这两个文件；服务端下发新配置时会整份重写。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface WCLabDynaCfg : NSObject
@property (nonatomic, copy) NSString *xmlPath;
@property (nonatomic, copy) NSString *splitPath;
@property (nonatomic) BOOL xmlExists;
@property (nonatomic) BOOL splitExists;
@property (nonatomic) BOOL locked;
/// xml 里的全部项，CDATA 已去掉。
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *xmlItems;
/// split 里值是字符串或数字的项。
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *splitItems;

/// 由账号的 mmexpt 目录推出动态配置所在的账号目录。
+ (nullable NSString *)accountDirectoryForExptDirectory:(NSString *)exptDir;

+ (nullable WCLabDynaCfg *)loadForExptDirectory:(NSString *)exptDir;

/// 改 xml 和 split 里的项，值为 NSNull 表示删掉这一项。
/// dynacfg.xml 不存在时新建一个；split 文件不存在时忽略 splitItems。
+ (BOOL)writeXmlItems:(NSDictionary<NSString *, id> *)xmlItems
           splitItems:(NSDictionary<NSString *, id> *)splitItems
     forExptDirectory:(NSString *)exptDir
                 lock:(BOOL)lock
                error:(NSString * _Nullable * _Nullable)outError;

/// 删掉 dynacfg.xml（还原“原本没有这个文件”）。
+ (BOOL)removeXmlForExptDirectory:(NSString *)exptDir error:(NSString * _Nullable * _Nullable)outError;

@end

NS_ASSUME_NONNULL_END
