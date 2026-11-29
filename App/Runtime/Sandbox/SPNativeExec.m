//
//  SPNativeExec.m
//  Workbench —— 原生优先执行：能用 arm64 原生二进制跑的命令不再进 iSH 模拟器。
//

#import "SPNativeExec.h"
#import "../../SPToolchainInstaller.h"
#import "../../SPSession.h"
#import "../../SPCompat.h"

/// 取命令的第一个 token（去掉前导空白与环境变量前缀）。
static NSString *SPNativeFirstToken(NSString *command) {
    if (![command isKindOfClass:NSString.class]) return nil;
    NSString *trimmed = [command stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return nil;
    NSRange space = [trimmed rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet];
    NSString *token = space.location == NSNotFound ? trimmed : [trimmed substringToIndex:space.location];
    // 去掉 VAR=value 前缀（首个 token 是赋值时不当作命令）
    if ([token containsString:@"="] && ![token hasPrefix:@"/"]) {
        NSRange after = [trimmed rangeOfString:@" "];
        if (after.location != NSNotFound) {
            return SPNativeFirstToken([trimmed substringFromIndex:after.location + 1]);
        }
    }
    return token;
}

@implementation SPNativeExec

+ (NSArray<NSString *> *)searchPaths {
    NSDictionary *env = [[SPToolchainInstaller shared] runtimeEnvironment];
    NSString *path = env[@"PATH"] ?: @"";
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    for (NSString *d in [path componentsSeparatedByString:@":"]) {
        if (d.length && ![dirs containsObject:d]) [dirs addObject:d];
    }
    return dirs;
}

+ (nullable NSString *)resolvedPathForCommand:(NSString *)command {
    NSString *token = SPNativeFirstToken(command);
    if (!token.length) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([token containsString:@"/"]) {
        NSString *p = token;
        if (![p hasPrefix:@"/"]) return nil;   // 相对路径交给 shell
        return [fm isExecutableFileAtPath:p] ? p : nil;
    }
    for (NSString *dir in [self searchPaths]) {
        NSString *p = [dir stringByAppendingPathComponent:token];
        if ([fm isExecutableFileAtPath:p]) return p;
    }
    return nil;
}

+ (BOOL)canRunNatively:(NSString *)command {
    return [self resolvedPathForCommand:command].length > 0;
}

+ (void)runShell:(NSString *)command
         timeout:(NSTimeInterval)timeout
          output:(void (^)(NSData *))output
      completion:(void (^)(NSDictionary *, NSError *))completion {
    NSDate *started = [NSDate date];
    SPSession *session = [[SPSession alloc] initWithEnvironment:[[SPToolchainInstaller shared] runtimeEnvironment]
                                              workingDirectory:NSHomeDirectory()];
    session.timeout = timeout;

    NSMutableData *buffer = [NSMutableData data];
    session.onLine = ^(NSString *line, SPLogLevel level) {
        if (!line.length) return;
        NSData *chunk = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
        if (!chunk) return;
        @synchronized (buffer) { [buffer appendData:chunk]; }
        if (output) output(chunk);
    };
    session.onFinish = ^(SPCommandResult *r) {
        NSString *text = nil;
        @synchronized (buffer) {
            text = [[NSString alloc] initWithData:buffer encoding:NSUTF8StringEncoding];
        }
        if (!text) text = r.stdoutText ?: @"";
        NSInteger code = r.exitCode;
        // 127 = 命令没找到：说明原生判断有偏差，交给调用方回退 iSH。
        NSDictionary *result = @{
            @"exit_code": @(code),
            @"output": text ?: @"",
            @"truncated": @NO,
            @"cancelled": @(r.cancelled),
            @"timed_out": @(r.timedOut),
            @"duration": @(-[started timeIntervalSinceNow]),
            @"environment": @"native_arm64",
            @"project_modified": @NO,
        };
        if (completion) completion(result, r.launchError);
    };
    [session runShell:command];
}

@end