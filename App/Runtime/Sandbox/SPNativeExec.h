#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 原生优先执行：命令的首个 token 能在工具链 PATH 里找到原生 arm64 可执行文件时，
/// 直接用 SPSession 跑，不再进 iSH 模拟器（iSH 是 x86 解释执行，慢一个量级）。
@interface SPNativeExec : NSObject

/// 命令是否能由原生二进制执行（只看首个 token 是否可解析）。
+ (BOOL)canRunNatively:(NSString *)command;

/// 解析出的可执行文件路径（找不到返回 nil）。
+ (nullable NSString *)resolvedPathForCommand:(NSString *)command;

/// 原生执行；output 逐块回调、completion 在主线程。
/// 返回字典与 iSH 执行结果同构（exit_code / output / … / environment=native_arm64）。
+ (void)runShell:(NSString *)command
         timeout:(NSTimeInterval)timeout
          output:(nullable void (^)(NSData *chunk))output
      completion:(void (^)(NSDictionary *_Nullable result, NSError *_Nullable error))completion;

@end

NS_ASSUME_NONNULL_END