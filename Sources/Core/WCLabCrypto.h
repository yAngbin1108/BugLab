// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface WCLabCrypto : NSObject

+ (nullable NSData *)encrypt:(NSData *)plain;
+ (nullable NSData *)decrypt:(NSData *)cipher;

@end

NS_ASSUME_NONNULL_END
