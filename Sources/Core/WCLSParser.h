// SPDX-License-Identifier: GPL-3.0-only
// 移植自 GestaltX 的 GXLaunchServicesParser（同为 GPL-3.0），只改了类名前缀。
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface WCLSSnapshot : NSObject
@property(nonatomic,copy) NSDictionary<NSString *,NSString *> *displayNames;
@property(nonatomic,copy) NSDictionary<NSString *,NSString *> *names;
@property(nonatomic,copy) NSDictionary<NSString *,NSString *> *containers;
@property(nonatomic,copy) NSDictionary<NSString *,NSString *> *bundles;
@property(nonatomic,copy) NSDictionary<NSString *,NSData *> *records;
@property(nonatomic,copy) NSDictionary<NSString *,NSDictionary<NSString *,NSString *> *> *groupContainers;
@end
@interface WCLSParser : NSObject
+ (nullable WCLSSnapshot *)decode:(NSData *)data;
@end
NS_ASSUME_NONNULL_END
