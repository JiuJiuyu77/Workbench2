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
    if ([self isShellScriptInvocation:command]) return YES;
    return [self resolvedPathForCommand:command].length > 0;
}

/// 判断是不是「跑一个 .sh 脚本」的调用：
///   ./build.sh …  /  ../x.sh …  /  sh build.sh …  /  bash build.sh …  /  source x.sh
/// 这类不依赖 PATH 里有没有脚本名，直接用包内 bash 执行。
+ (BOOL)isShellScriptInvocation:(NSString *)command {
    NSString *trimmed = [command stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return NO;
    NSArray<NSString *> *tokens = [trimmed componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (NSString *t in tokens) if (t.length) [words addObject:t];
    if (!words.count) return NO;
    NSString *first = words[0];
    if ([@[@"sh", @"bash", @"zsh"] containsObject:first.lastPathComponent] && words.count > 1) {
        return [words[1].lowercaseString hasSuffix:@".sh"];
    }
    return [first.lowercaseString hasSuffix:@".sh"];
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
    NSString *effective = command;
    if ([self isShellScriptInvocation:command]) {
        // 用包内 bash 显式执行脚本：`./x.sh` 没有执行位也能跑，
        // `sh x.sh` 也不会落到沙盒里不一定可用的 /bin/sh。
        NSString *bash = [SPUtil shellQuote:[SPSession resolveShell]];
        NSString *trimmed = [command stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *first = [trimmed componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet].firstObject ?: @"";
        if ([@[@"sh", @"bash", @"zsh"] containsObject:first.lastPathComponent]) {
            NSString *rest = [trimmed substringFromIndex:MIN(trimmed.length, first.length)];
            effective = [bash stringByAppendingString:rest];
        } else {
            effective = [bash stringByAppendingFormat:@" %@", trimmed];
        }
    }
    [session runShell:effective];
}

@end