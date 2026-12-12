// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
#import "WCLabCrypto.h"
#import <CommonCrypto/CommonCryptor.h>

@implementation WCLabCrypto

// 固定 key + iv（用字节数组避免明显字符串特征）
static const unsigned char kKey[16] = {
    0x7a, 0x4c, 0x12, 0xe9, 0x8b, 0x31, 0xff, 0x52,
    0x0a, 0xd7, 0x66, 0x19, 0xc3, 0x8e, 0x24, 0xb0
};
static const unsigned char kIV[16] = {
    0x3e, 0x91, 0x57, 0x02, 0xbc, 0x4f, 0x8a, 0x6d,
    0x13, 0xe7, 0x28, 0xa5, 0x70, 0x5c, 0xd9, 0x44
};

+ (NSData *)_crypt:(CCOperation)op data:(NSData *)data {
    if (!data.length) return nil;
    size_t outLen = data.length + kCCBlockSizeAES128;
    NSMutableData *out = [NSMutableData dataWithLength:outLen];
    size_t moved = 0;
    CCCryptorStatus s = CCCrypt(op,
        kCCAlgorithmAES128, kCCOptionPKCS7Padding,
        kKey, sizeof(kKey), kIV,
        data.bytes, data.length,
        out.mutableBytes, outLen, &moved);
    if (s != kCCSuccess) return nil;
    out.length = moved;
    return out;
}

+ (NSData *)encrypt:(NSData *)plain  { return [self _crypt:kCCEncrypt data:plain]; }
+ (NSData *)decrypt:(NSData *)cipher { return [self _crypt:kCCDecrypt data:cipher]; }

@end
