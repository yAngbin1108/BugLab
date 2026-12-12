//
//  worse_query.h
//  来自 https://github.com/forcequitOS/worse_query （GPL-3.0）
//  本工程原样引用，未做修改。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 返回 sandbox extension handle；失败返回负数错误码。
///   -1 consume 失败   -2 API 缺失   -3 query 创建失败
///   -4 符号链接失败   -5 query 被拒   -6 无 token   -255 目标不存在
int64_t worse_query(NSString *target, NSString *group, bool alt_flags, bool create_dir);

/// 释放 handle。
void worse_query_release(int64_t handle);

NS_ASSUME_NONNULL_END
