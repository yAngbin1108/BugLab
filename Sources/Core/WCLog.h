// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLog.h
//  启动时调用 WCLogOpenSession()，之后所有 NSLog 都会同时写进 Documents/wclab.log，
//  未捕获异常和几个关键阶段（WCLogMark）也在里面。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 安装日志捕获，并在文件里写一条启动分隔。重复调用无害。
void WCLogOpenSession(void);

/// 手动记一行阶段标记（用于定位卡在哪一步）。
void WCLogMark(NSString *stage);

/// Documents/wclab.log 的路径，用来在 App 里导出。
NSString *WCLogFilePath(void);

/// 读日志（最多最后 128 KB），给 App 里的「运行日志」用。
NSString *WCLogRead(void);

NS_ASSUME_NONNULL_END
