// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLog.m
//  NSLog 同时写进 Documents/wclab.log（+ 崩溃栈）。侧载版卡死/闪退时，事后唯一能看的东西。
//

#import "WCLog.h"

#import <Foundation/Foundation.h>
#import <os/lock.h>
#import <unistd.h>
#import <fcntl.h>
#import <pthread.h>
#import <dlfcn.h>

// NSLog 的底层入口是私有符号：用 dlsym 取，不在链接期依赖它。
typedef void (*WCLogCStringFunction)(const char *, unsigned, BOOL);

static void WCLogStringHandler(const char *string, unsigned length, BOOL withSyslogBanner);
static WCLogCStringFunction gLogHook;   // _NSSetLogCStringFunction，能拿到才装

/// 安装 NSLog 钩子，返回系统原来的实现（拿不到私有符号就返回 NULL，只靠异常栈）。
static WCLogCStringFunction WCInstallLogHook(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *foundation = dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", RTLD_LAZY);
        gLogHook = foundation ? (WCLogCStringFunction)dlsym(foundation, "_NSSetLogCStringFunction") : NULL;
    });
    if (!gLogHook) return NULL;
    return gLogHook(WCLogStringHandler);
}

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;   // 只保护小段的缓存变量
static pthread_mutex_t gFileLock = PTHREAD_MUTEX_INITIALIZER;
static NSString *gLogPath;
static unsigned long long gBytes;
static void (*gPreviousLog)(const char *, unsigned, BOOL);

static void WCAppend(NSString *line) {
    if (!line.length) return;
    pthread_mutex_lock(&gFileLock);
    if (!gLogPath) {
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        gLogPath = [documents stringByAppendingPathComponent:@"wclab.log"];
        NSDictionary *info = [NSFileManager.defaultManager attributesOfItemAtPath:gLogPath error:NULL];
        gBytes = info ? info.fileSize : 0;
    }
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length) {
        int fd = open(gLogPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) {
            ssize_t ignored = write(fd, data.bytes, data.length);
            (void)ignored;
            close(fd);
            gBytes += data.length;
        }
    }
    // 超过 1 MB 只保留最后一段，避免无限增长。
    if (gBytes > 1024 * 1024) {
        NSData *whole = [NSData dataWithContentsOfFile:gLogPath];
        NSUInteger keep = 256 * 1024;
        if (whole.length > keep) {
            NSData *tail = [whole subdataWithRange:NSMakeRange(whole.length - keep, keep)];
            [tail writeToFile:gLogPath atomically:YES];
            gBytes = keep;
        }
    }
    pthread_mutex_unlock(&gFileLock);
}

/// NSLog 的底层入口：拿到的已经带好时间戳/进程名。先落盘，再交给系统原来的实现。
static void WCLogStringHandler(const char *string, unsigned length, BOOL withSyslogBanner) {
    if (string && length) {
        NSString *text = [[NSString alloc] initWithBytes:string length:length encoding:NSUTF8StringEncoding];
        WCAppend(text ?: @"");
    }
    if (gPreviousLog) gPreviousLog(string, length, withSyslogBanner);
}

static NSUncaughtExceptionHandler *gPreviousExceptionHandler;

static void WCExceptionHandler(NSException *exception) {
    WCAppend([[NSString stringWithFormat:@"UNCAUGHT %@: %@\n%@\n",
               exception.name, exception.reason,
               [exception.callStackSymbols componentsJoinedByString:@"\n"]] mutableCopy]);
    if (gPreviousExceptionHandler) gPreviousExceptionHandler(exception);
}

void WCLogOpenSession(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *path = [documents stringByAppendingPathComponent:@"wclab.log"];
        // 每次启动追加一个分隔，方便看"这一次"从哪开始。
        NSFileManager *fm = NSFileManager.defaultManager;
        if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
        WCAppend([NSString stringWithFormat:@"\n==== %@  launch pid=%d ====\n",
                  [NSDate date], getpid()]);
        gPreviousLog = WCInstallLogHook();
        gPreviousExceptionHandler = NSGetUncaughtExceptionHandler();
        NSSetUncaughtExceptionHandler(WCExceptionHandler);
    });
}

void WCLogMark(NSString *stage) {
    WCAppend([NSString stringWithFormat:@"-- %@  %@\n", [NSDate date], stage ?: @"?"]);
}

NSString *WCLogFilePath(void) {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [documents stringByAppendingPathComponent:@"wclab.log"];
}

NSString *WCLogRead(void) {
    NSString *path = WCLogFilePath();
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return @"";
    NSUInteger keep = 128 * 1024;
    if (data.length > keep) data = [data subdataWithRange:NSMakeRange(data.length - keep, keep)];
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return text ?: @"";
}
