// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 一个 App 在 LaunchServices 数据库里的记录。
@interface WCLSApp : NSObject
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *container;
/// .app 的安装路径，可能拿不到。
@property (nonatomic, copy, nullable) NSString *bundlePath;
/// Info.plist 里的 CFBundleName，可能拿不到。
@property (nonatomic, copy, nullable) NSString *bundleName;
@end

/// 直接读系统 LaunchServices 数据库（.csstore）拿 Bundle ID 和数据容器的对应关系。
/// 列 App 的接口在某些签名下全部返回空，这是最后的办法。做法移植自 GestaltX 的 GXLaunchServicesDatabase。
NSArray<WCLSApp *> *WCLaunchServicesApps(void);

NS_ASSUME_NONNULL_END
