//
//  SPSession.m
//

#import "SPSession.h"
#import "SPAOJIT.h"
#import "SPCompat.h"
#import "SPProcessGuard.h"
#import "SPToolchainInstaller.h"
#import <spawn.h>
#import <sys/stat.h>
#import <signal.h>
#import <sys/wait.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>

extern char **environ;

#pragma mark - SPCommandResult

@implementation SPCommandResult
- (BOOL)ok { return self.exitCode == 0 && !self.cancelled && !self.timedOut && !self.launchError; }
@end

#pragma mark - SPSession

/// 记录所有活着的子进程 pid，App 退出时统一清理。
///
/// 线程安全：这个集合会被三处并发访问
///   · launch: 在调用方线程登记 pid
///   · 读线程结束后回收 pid
///   · applicationWillTerminate 在主线程遍历清理
/// 直接用 NSMutableSet 会出现「边遍历边修改」的异常
/// （Collection was mutated while being enumerated），
/// 也可能丢 pid 导致子进程清理不干净（App 退了 clang 还在跑）。
/// 所有访问都必须走下面三个带锁的入口。
static NSMutableSet<NSNumber *> *SPSessionPidSet(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

static void SPSessionPidAdd(pid_t pid) {
    if (pid <= 0) return;
    NSMutableSet *set = SPSessionPidSet();
    @synchronized (set) { [set addObject:@(pid)]; }
}

static void SPSessionPidRemove(pid_t pid) {
    NSMutableSet *set = SPSessionPidSet();
    @synchronized (set) { [set removeObject:@(pid)]; }
}

/// 取快照（遍历时用这个，不要在持锁状态下 kill）
static NSArray<NSNumber *> *SPSessionPidSnapshot(void) {
    NSMutableSet *set = SPSessionPidSet();
    @synchronized (set) { return set.allObjects; }
}

/// 在 applicationWillTerminate / 进入后台超时时调用：
/// 杀掉所有我们自己起的子进程组，避免 App 被杀后 clang/make 还在跑
void SPSessionReapAllChildren(void) {
    NSArray *pids = SPSessionPidSnapshot();
    for (NSNumber *n in pids) {
        pid_t p = (pid_t)n.intValue;
        kill(-p, SIGKILL);
        kill(p, SIGKILL);
    }
    @synchronized (SPSessionPidSet()) { [SPSessionPidSet() removeAllObjects]; }
    SPLog(@"已清理 %lu 个残留子进程", (unsigned long)pids.count);
}

@interface SPSession ()
@property (nonatomic, assign) pid_t pid;
@property (nonatomic, assign) int outFd;
@property (nonatomic, assign) int errFd;
@property (nonatomic, strong) NSMutableString *outBuf;
@property (nonatomic, strong) NSMutableString *errBuf;
@property (nonatomic, strong) NSDate *startTime;
@property (nonatomic, assign) BOOL cancelRequested;
@property (nonatomic, assign) BOOL timedOut;
// 必须是 strong 而不是 copy：
// SPCommandResult 没有实现 NSCopying，用 copy 会发送 copyWithZone:
// → 找不到方法 → _copyDescription → 转发异常 → abort。
// 这就是从 v1.0.0 一直存在的「构建时闪退」的真正根因。
@property (nonatomic, strong) SPCommandResult *result;
@property (nonatomic, strong) dispatch_queue_t readQueue;
@property (nonatomic, assign) BOOL finished;
// 同步调用使用独立完成信号，不依赖主队列。
@property (nonatomic, copy) void (^internalCompletion)(SPCommandResult *);
/// 运行期间自持有：调用方通常不保存 session，内部回调又是 weak，
/// 不加这个引用会让对象在 runShell 返回后立刻释放，回调永远不触发。
@property (nonatomic, strong) SPSession *keepAlive;
/// AOJIT 试跑用：启动失败时不要通知完成（否则信号量提前释放，回退就废了）
@property (nonatomic, assign) BOOL suppressLaunchFailureNotify;
/// runShell 写出的临时脚本：会话结束时统一删除。
/// 不包装 onFinish —— 调用方在 runShell 之后设置 onFinish 会把包装覆盖掉，
/// 那些临时脚本就永远留在 tmp 里了（每构建一次留一个）。
@property (nonatomic, strong) NSMutableArray<NSString *> *cleanupPaths;
@end

@implementation SPSession

/// 环境变量只保留 NSString 值：其它类型（NSNull/NSNumber/嵌套）一律转成字符串，
/// 否则 copy 时会在 -forwardingTargetForSelector: 上抛异常直接 abort。
static NSDictionary<NSString *, NSString *> *SPSanitizeEnvironment(NSDictionary *env) {
    if (![env isKindOfClass:NSDictionary.class]) return @{};
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (id key in env) {
        if (![key isKindOfClass:NSString.class]) continue;
        id value = env[key];
        if ([value isKindOfClass:NSString.class]) {
            out[key] = value;
        } else if ([value isKindOfClass:NSNumber.class]) {
            out[key] = [value stringValue];
        } else if (value == nil || [value isKindOfClass:NSNull.class]) {
            out[key] = @"";
        } else {
            out[key] = [value description] ?: @"";
        }
    }
    return [out copy];
}

/// 只读文件头判断是不是 #! 脚本（沙盒里这种文件不能直接 exec，
/// 但可以用包内 bash 当解释器跑）。打开失败一律按非脚本处理。
static BOOL SPFileLooksLikeScript(NSString *path) {
    if (!path.length) return NO;
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    char magic[2] = {0, 0};
    ssize_t n = read(fd, magic, 2);
    close(fd);
    return n == 2 && magic[0] == '#' && magic[1] == '!';
}

- (instancetype)initWithEnvironment:(NSDictionary<NSString *, NSString *> *)env
                   workingDirectory:(NSString *)cwd {
    if ((self = [super init])) {
        _environment = SPSanitizeEnvironment(env);
        _workingDirectory = [cwd isKindOfClass:NSString.class] ? [cwd copy] : nil;
        _outBuf = [NSMutableString string];
        _errBuf = [NSMutableString string];
        _readQueue = dispatch_queue_create("spark.session.read", DISPATCH_QUEUE_CONCURRENT);
        _cleanupPaths = [NSMutableArray array];
        _pid = -1; _outFd = -1; _errFd = -1;
    }
    return self;
}

- (BOOL)isRunning { return self.pid > 0 && !self.finished; }

- (void)setEnvironment:(NSDictionary<NSString *, NSString *> *)environment {
    _environment = SPSanitizeEnvironment(environment);
}

#pragma mark 环境组装

- (NSArray<NSString *> *)environmentStrings {
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    for (char **e = environ; e && *e; e++) {
        NSString *kv = [NSString stringWithUTF8String:*e];
        NSRange r = [kv rangeOfString:@"="]; if (r.location == NSNotFound) continue;
        merged[[kv substringToIndex:r.location]] = [kv substringFromIndex:r.location + 1];
    }
    [merged addEntriesFromDictionary:SPSanitizeEnvironment(self.environment)];
    if (!merged[@"HOME"]) merged[@"HOME"] = NSHomeDirectory();
    if (!merged[@"LANG"]) merged[@"LANG"] = @"en_US.UTF-8";
    if (!merged[@"TERM"]) merged[@"TERM"] = @"dumb";
    // 逐个确认是 NSString —— 只要有一个非字符串，setenv/strdup 就会崩
    NSMutableDictionary *safe = [NSMutableDictionary dictionary];
    for (id k in merged) {
        if (![k isKindOfClass:NSString.class]) continue;
        id v = merged[k];
        if ([v isKindOfClass:NSString.class]) safe[k] = v;
        else if ([v isKindOfClass:NSNumber.class]) safe[k] = [v stringValue];
        else safe[k] = @"";
    }
    return [SPUtil envPairsFromDictionary:safe];
}

#pragma mark 启动

- (int)launch:(NSString *)exe args:(NSArray<NSString *> *)args {
    if (self.isRunning) return -1;
    // 裸命令名（不含 "/"）先按 PATH 解析成绝对路径：
    // posix_spawn 不做 PATH 搜索，直接传 "clang" 会 ENOENT，
    // 而调用方（AOJIT 直连、脚本包装）经常传裸名。
    if (exe.length && ![exe containsString:@"/"]) {
        NSString *resolved = [SPUtil findExecutable:@[exe] searchDirs:
                              [self.environment[@"PATH"] componentsSeparatedByString:@":"]];
        if (resolved.length) exe = resolved;
    }

    // 必须初始化成 -1：pipe(pfd) 自己失败时数组里是未初始化的栈内容，
    // 下面的失败清理会 close() 到任意 fd（可能关掉 App 自己的 socket / 文件句柄，
    // 表现为随后网络或文件操作莫名其妙失败）。
    int pfd[2] = {-1, -1}, efd[2] = {-1, -1};
    // pipe 失败必须走完成回调：否则调用方（构建流程）会一直等 onFinish，
    // 表现就是「点了构建没反应」。
    if (pipe(pfd) != 0 || pipe(efd) != 0) {
        if (pfd[0] >= 0) { close(pfd[0]); close(pfd[1]); }
        if (efd[0] >= 0) { close(efd[0]); close(efd[1]); }
        SPLog(@"[!] 创建管道失败：errno=%d (%s)", errno, strerror(errno));
        SPCommandResult *fail = [SPCommandResult new];
        fail.exitCode = -1;
        fail.launchError = SPError(SPErrorCodeLaunchFailed, @"无法创建子进程管道");
        self.result = fail;
        [self finishNotifying];
        return -1;
    }

    pid_t child = -1;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, pfd[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, efd[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, pfd[0]);
    posix_spawn_file_actions_addclose(&actions, efd[0]);
    // 注意：posix_spawn_file_actions_addchdir_np 在 iOS 上不可用（SDK 标记为 unavailable），
    // 所以工作目录统一在 runShell 里用 `cd` 完成，这里不再处理。

    // 会话独立，方便整组 kill
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF);
    posix_spawnattr_setpgroup(&attr, 0);
    sigset_t defs; sigemptyset(&defs); sigaddset(&defs, SIGPIPE);
    posix_spawnattr_setsigdefault(&attr, &defs);

    // 子进程身份：请求 root persona 时才动属性。
    // 失败不影响启动 —— 继续用继承身份跑，只是没有 root 权限。
    if (self.childIdentity == SPChildIdentityRootPersona) {
        [[SPProcessGuard shared] applyRootPersonaToAttr:&attr];
    }

    // argv
    NSMutableArray *argvArr = [NSMutableArray arrayWithObject:exe];
    [argvArr addObjectsFromArray:args];
    char **argv = calloc(argvArr.count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < argvArr.count; i++) {
        id a = argvArr[i];
        const char *cstr = [a isKindOfClass:NSString.class] ? [(NSString *)a UTF8String] : "";
        argv[i] = strdup(cstr ? cstr : "");
    }
    argv[argvArr.count] = NULL;

    NSArray *envArr = [self environmentStrings];
    char **envp = calloc(envArr.count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < envArr.count; i++) {
        id a = envArr[i];
        const char *cstr = [a isKindOfClass:NSString.class] ? [(NSString *)a UTF8String] : "";
        envp[i] = strdup(cstr ? cstr : "");
    }
    envp[envArr.count] = NULL;

    int rc = posix_spawn(&child, exe.fileSystemRepresentation, &actions, &attr, argv, envp);
    int savedErrno = rc; // posix_spawn 直接返回错误码，不保证设置 errno

    // persona 兜底重试：有些设备上符号存在但签名没带 persona-mgmt，
    // 打了 persona 属性反而让 spawn 直接失败（通常是 EPERM/EINVAL）。
    // 这时必须退回「不带 persona」再起一次，否则本来能跑的编译会莫名其妙起不来。
    // 只重试一次，且只在确实请求了 persona 时。
    if (rc != 0 && self.childIdentity == SPChildIdentityRootPersona) {
        posix_spawnattr_t plain;
        posix_spawnattr_init(&plain);
        posix_spawnattr_setflags(&plain, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF);
        posix_spawnattr_setpgroup(&plain, 0);
        sigset_t d2; sigemptyset(&d2); sigaddset(&d2, SIGPIPE);
        posix_spawnattr_setsigdefault(&plain, &d2);

        int rc2 = posix_spawn(&child, exe.fileSystemRepresentation, &actions, &plain, argv, envp);
        posix_spawnattr_destroy(&plain);

        SPLog(@"[!] persona spawn 失败(%d)，已退回继承身份重试：%d", rc, rc2);
        if (rc2 == 0) {
            rc = 0;
        } else {
            savedErrno = rc2;
        }
    }

    // 深度根治 spawn 稳定性：
    // 若指定路径（helpers/bash、脚本、工具链二进制）因沙盒、无执行位、架构不匹配等
    // 起不来，按降级链重试：/bin/sh → /var/jb/bin/sh → /bin/bash。
    //
    // **不能把原来的 argv 原样交给 sh**：sh 会把 argv[1] 当脚本文件。
    //   · 原 argv[1] 是命令参数时 → 参数被当成脚本去执行（语法错误）
    //   · 没有参数时 → sh 去读 stdin，EOF 后 exit 0 —— 明明没跑起来的命令变成「成功」
    // 正确构造分三种：
    //   · #! 脚本       → sh <脚本> <原参数…>
    //   · shell 本身    → sh <原参数…>（原参数里就是脚本路径）
    //   · 普通二进制    → sh -c 'exec "$0" "$@"' <二进制> <原参数…>
    //     （exec 失败时 sh 会打印真实 errno 并以 126/127 退出，不再静默成功）
    if (rc != 0) {
        NSArray<NSString *> *callArgs = args ?: @[];
        BOOL isScript = SPFileLooksLikeScript(exe);
        BOOL exeIsShell = [@[@"sh", @"bash", @"zsh", @"dash", @"ksh"]
                           containsObject:exe.lastPathComponent];
        NSArray<NSString *> *fallbacks = @[@"/bin/sh", @"/var/jb/bin/sh", @"/bin/bash"];
        for (NSString *fb in fallbacks) {
            if ([fb isEqualToString:exe]) continue;
            if (![[NSFileManager defaultManager] isExecutableFileAtPath:fb]) continue;

            NSMutableArray<NSString *> *fbList = [NSMutableArray arrayWithObject:fb];
            if (isScript) {
                [fbList addObject:exe];
                [fbList addObjectsFromArray:callArgs];
            } else if (exeIsShell) {
                [fbList addObjectsFromArray:callArgs];
            } else {
                [fbList addObjectsFromArray:@[@"-c", @"exec \"$0\" \"$@\"", exe]];
                [fbList addObjectsFromArray:callArgs];
            }

            char **fbArgv = calloc(fbList.count + 1, sizeof(char *));
            if (!fbArgv) continue;
            for (NSUInteger i = 0; i < fbList.count; i++) {
                id a = fbList[i];
                const char *cstr = [a isKindOfClass:NSString.class] ? [(NSString *)a UTF8String] : "";
                fbArgv[i] = strdup(cstr ? cstr : "");
            }
            fbArgv[fbList.count] = NULL;

            posix_spawnattr_t fbAttr;
            posix_spawnattr_init(&fbAttr);
            posix_spawnattr_setflags(&fbAttr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF);
            posix_spawnattr_setpgroup(&fbAttr, 0);
            sigset_t fds; sigemptyset(&fds); sigaddset(&fds, SIGPIPE);
            posix_spawnattr_setsigdefault(&fbAttr, &fds);

            int rcFb = posix_spawn(&child, fb.fileSystemRepresentation, &actions, &fbAttr, fbArgv, envp);
            posix_spawnattr_destroy(&fbAttr);
            SPLog(@"[!] 尝试启动 %@ 失败(%d)，降级使用 %@ 结果：%d", exe, rc, fb, rcFb);
            for (NSUInteger i = 0; i < fbList.count; i++) free(fbArgv[i]);
            free(fbArgv);
            if (rcFb == 0) {
                rc = 0;
                break;
            } else {
                savedErrno = rcFb;
            }
        }
    }

    for (NSUInteger i = 0; i < argvArr.count; i++) free(argv[i]);
    free(argv);
    for (NSUInteger i = 0; i < envArr.count; i++) free(envp[i]);
    free(envp);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);

    close(pfd[1]); close(efd[1]);

    if (rc != 0) {
        SPLog(@"[!] 子进程启动失败：%@（errno %d: %s）",
              exe, savedErrno, strerror(savedErrno));
        close(pfd[0]); close(efd[0]);
        SPCommandResult *r = [SPCommandResult new];
        r.exitCode = -1;
        r.launchError = SPError(SPErrorCodeLaunchFailed,
            [NSString stringWithFormat:@"无法启动 %@：%s", exe.lastPathComponent, strerror(savedErrno)]);
        self.result = r;
        if (self.suppressLaunchFailureNotify) return -1;   // AOJIT 试跑：交给调用方回退
        [self finishNotifying];
        return -1;
    }

    self.pid = child;
    self.keepAlive = self;    // 见 keepAlive 注释：运行期间必须保活
    SPSessionPidAdd(child);   // 登记，供退出时清理
    self.outFd = pfd[0];
    self.errFd = efd[0];
    self.startTime = [NSDate date];
    self.finished = NO;
    [self.outBuf setString:@""];
    [self.errBuf setString:@""];

    [self beginReading];
    return child;
}

- (void)beginReading {
    __weak typeof(self) weakSelf = self;
    dispatch_group_t group = dispatch_group_create();

    dispatch_group_async(group, self.readQueue, ^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        [self pumpFd:self.outFd level:SPLogLevelOut buffer:self.outBuf];
    });
    dispatch_group_async(group, self.readQueue, ^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        [self pumpFd:self.errFd level:SPLogLevelErr buffer:self.errBuf];
    });

    dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        int status = 0;
        pid_t w = 0;
        // 子进程可能还没退出（读端 EOF ≈ 进程已关闭 fd，通常已退出）
        do { w = waitpid(self.pid, &status, 0); } while (w < 0 && errno == EINTR);
        int code = -1;
        if (w == self.pid) {
            if (WIFEXITED(status)) code = WEXITSTATUS(status);
            else if (WIFSIGNALED(status)) code = 128 + WTERMSIG(status);
        }
        SPSessionPidRemove(self.pid);
        self.pid = -1;
        [self completeWithExitCode:code];
    });

    // 超时处理
    if (self.timeout > 0) {
        NSTimeInterval t = self.timeout;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self && self.isRunning) { self.timedOut = YES; [self cancel]; }
        });
    }
}

- (void)pumpFd:(int)fd level:(SPLogLevel)level buffer:(NSMutableString *)buffer {
    char chunk[4096];
    NSMutableData *pending = [NSMutableData data];
    for (;;) {
        ssize_t n = read(fd, chunk, sizeof(chunk));
        if (n > 0) {
            [pending appendBytes:chunk length:(NSUInteger)n];
            // 按行切分
            const char *bytes = pending.bytes;
            NSUInteger start = 0;
            for (NSUInteger i = 0; i < pending.length; i++) {
                if (bytes[i] == '\n') {
                    NSData *lineData = [pending subdataWithRange:NSMakeRange(start, i - start)];
                    NSString *line = [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding];
                    if (!line) line = [[NSString alloc] initWithData:lineData encoding:NSISOLatin1StringEncoding];
                    [self emitLine:line ?: @"" level:level buffer:buffer];
                    start = i + 1;
                }
            }
            if (start > 0) [pending replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
            continue;
        }
        if (n == 0) break;
        if (errno == EINTR) continue;
        break;
    }
    if (pending.length) {
        NSString *tail = [[NSString alloc] initWithData:pending encoding:NSUTF8StringEncoding];
        if (!tail) tail = [[NSString alloc] initWithData:pending encoding:NSISOLatin1StringEncoding];
        [self emitLine:tail ?: @"" level:level buffer:buffer];
    }
    close(fd);
    if (fd == self.outFd) self.outFd = -1; else if (fd == self.errFd) self.errFd = -1;
}

- (void)emitLine:(NSString *)line level:(SPLogLevel)level buffer:(NSMutableString *)buffer {
    @synchronized (buffer) {
        [buffer appendString:line]; [buffer appendString:@"\n"];
        if (buffer.length > 4 * 1024 * 1024) { // 防止超大输出吃光内存
            [buffer deleteCharactersInRange:NSMakeRange(0, buffer.length - 2 * 1024 * 1024)];
        }
    }
    void (^cb)(NSString *, SPLogLevel) = self.onLine;
    if (cb) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // 主队列 block 里抛的异常无法被外层捕获：
            // libdispatch 会直接 std::terminate → abort，栈里只有
            // libdispatch/_ZSt9terminatev，完全看不出是谁抛的。
            // 这里兜住并落盘，至少能知道异常名与原因。
            @try {
                cb(line, level);
            } @catch (NSException *e) {
                SPLog(@"[!] onLine 回调异常 %@: %@\n%@", e.name, e.reason,
                      [e.callStackSymbols componentsJoinedByString:@"\n"]);
            }
        });
    }
}

- (void)completeWithExitCode:(int)code {
    if (self.finished) return;
    self.finished = YES;
    SPCommandResult *r = self.result ?: [SPCommandResult new];
    r.exitCode = code;
    r.elapsed = -[self.startTime timeIntervalSinceNow];
    @synchronized (self.outBuf) { r.stdoutText = [self.outBuf copy]; }
    @synchronized (self.errBuf) { r.stderrText = [self.errBuf copy]; }
    r.cancelled = self.cancelRequested;
    r.timedOut = self.timedOut;
    // 非零退出不当作启动错误：launchError 只在真正起不来时设置，这里不用动它。
    // （原来的 r.launchError = nil 是空操作，还会触发 nonnull 告警）
    // 被信号杀掉的进程常常一行输出都没有（iOS 对未签名/无执行权限的二进制
    // 直接 SIGKILL），只看到「退出码 137、日志为空」根本没法排查，这里补一句。
    if (code >= 129 && code <= 159) {
        int sig = code - 128;
        NSString *note = [NSString stringWithFormat:
            @"\n[workbench] 进程被信号 %d 终止（SIGKILL=9；常见原因：二进制未签名或无执行权限）", sig];
        if (r.stderrText.length < 60000) {
            r.stderrText = [(r.stderrText ?: @"") stringByAppendingString:note];
        }
        SPLog(@"[!] 子进程被信号 %d 终止（exit=%d）", sig, code);
    }
    self.result = r;
    [self finishNotifying];
    // 回调已经派发出去，这里解除自持有（若调用方也没保存，对象在此释放）。
    self.keepAlive = nil;
}

- (void)finishNotifying {
    // 会话结束（成功/失败/启动失败）都走这里：删除 runShell 写出的临时脚本。
    // 只删一次：清空后后续调用不会重复处理。
    NSArray<NSString *> *cleanup = nil;
    @synchronized (self.cleanupPaths) {
        if (self.cleanupPaths.count) {
            cleanup = [self.cleanupPaths copy];
            [self.cleanupPaths removeAllObjects];
        }
    }
    for (NSString *p in cleanup) [[NSFileManager defaultManager] removeItemAtPath:p error:NULL];

    void (^internal)(SPCommandResult *) = self.internalCompletion;
    self.internalCompletion = nil;
    if (internal) internal(self.result);
    void (^cb)(SPCommandResult *) = self.onFinish;
    SPCommandResult *r = self.result;
    if (cb) {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                cb(r);
            } @catch (NSException *e) {
                // 同上：主队列里抛异常会直接 abort，这里是唯一能记下来的地方
                SPLog(@"[!] onFinish 回调异常 %@: %@\n%@", e.name, e.reason,
                      [e.callStackSymbols componentsJoinedByString:@"\n"]);
            }
        });
    }
}

#pragma mark 公开入口

/// 找一个能真正执行的 shell —— 这是「退出码 -1」最常见的原因。
///
/// iOS 沙盒里 /bin/sh 往往 isExecutableFileAtPath 返回 YES 但 posix_spawn
/// 仍失败（沙盒规则拦截 /bin 下的系统二进制），于是子进程根本没起来，
/// 退出码就是 -1、耗时 0 秒 —— 与「编译失败」看起来完全一样。
///
/// 优先级：
///   1. 运行时自带的 bash（tools/helpers/bash 或 usr/bin/bash）
///   2. 运行时 usr/bin 下的 bash / sh
///   3. /var/jb/bin/sh（越狱）
///   4. /bin/sh（最后才试）
+ (BOOL)validateShellCandidate:(NSString *)p {
    if (!p.length) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm isExecutableFileAtPath:p]) return NO;
    NSDictionary *attr = [fm attributesOfItemAtPath:p error:NULL];
    long long size = [attr[NSFileSize] longLongValue];
    if (size < 4096) {
        SPLog(@"[shell] %@ 体积异常(%lld)，跳过", p, size);
        return NO;
    }
    char magic[2] = {0, 0};
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:p];
    NSData *head = [fh readDataOfLength:2];
    [fh closeFile];
    if (head.length == 2) [head getBytes:magic length:2];
    if (magic[0] == '#' && magic[1] == '!') {
        // 脚本：#! 的解释器在沙盒里通常不存在（没有 /bin/sh）→ spawn 直接 ENOENT，
        // 报错还只说「无法启动 sh」，极难定位。这里直接跳过。
        SPLog(@"[shell] %@ 是 #! 脚本，沙盒内无法执行，跳过", p);
        return NO;
    }
    return YES;
}

+ (NSString *)resolveShell {
    static NSString *cached;
    static NSLock *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lock = [NSLock new]; });

    [lock lock];
    // 缓存值失效（App 更新后路径变了、或被清理）时重新解析
    if (cached.length && ![NSFileManager.defaultManager isExecutableFileAtPath:cached]) {
        cached = nil;
    }
    // 没找到时不要把「每次 spawn 都全盘扫一遍」变成常态：2 秒内只扫一次。
    static NSTimeInterval lastScan = 0;
    BOOL mayScan = YES;
    if (!cached.length && lastScan > 0 &&
        [NSDate timeIntervalSinceReferenceDate] - lastScan < 2.0) {
        mayScan = NO;
    }
    if (!cached.length && mayScan) {
        lastScan = [NSDate timeIntervalSinceReferenceDate];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSMutableArray<NSString *> *cands = [NSMutableArray array];

        // App 包内的 helpers。
        // **平铺布局优先**（与 Rein 一致）：Workbench.app/helpers/bash。
        // 旧布局是 Workbench.app/Toolchain/helpers/bash，一并保留兼容。
        NSString *bundle = [[NSBundle mainBundle] bundlePath];
        [cands addObject:[bundle stringByAppendingPathComponent:@"helpers/bash"]];
        [cands addObject:[bundle stringByAppendingPathComponent:@"helpers/sh"]];
        [cands addObject:[bundle stringByAppendingPathComponent:@"Toolchain/helpers/bash"]];
        [cands addObject:[bundle stringByAppendingPathComponent:@"Toolchain/helpers/sh"]];
        [cands addObject:[bundle stringByAppendingPathComponent:@"theos-root/usr/bin/bash"]];

        // 工具链安装目录
        SPToolchainInstaller *inst = [SPToolchainInstaller shared];
        NSString *root = inst.installRoot;
        [cands addObject:[root stringByAppendingPathComponent:@"helpers/bash"]];
        [cands addObject:[root stringByAppendingPathComponent:@"usr/bin/bash"]];
        [cands addObject:[root stringByAppendingPathComponent:@"bin/bash"]];
        [cands addObject:[root stringByAppendingPathComponent:@"helpers/sh"]];
        [cands addObject:[root stringByAppendingPathComponent:@"usr/bin/sh"]];
        [cands addObject:[root stringByAppendingPathComponent:@"theos-root/usr/bin/bash"]];
        [cands addObject:[root stringByAppendingPathComponent:@"theos-root/bin/bash"]];
        [cands addObject:[root stringByAppendingPathComponent:@"ios-tools/usr/bin/bash"]];
        [cands addObject:[root stringByAppendingPathComponent:@"ios-tools/bin/bash"]];

        // 越狱 / 系统兜底
        [cands addObject:@"/var/jb/bin/sh"];
        [cands addObject:@"/bin/sh"];
        [cands addObject:@"/usr/bin/sh"];

        for (NSString *c in cands) {
            if ([SPSession validateShellCandidate:c]) { cached = c; break; }
        }
        // **不能用 dispatch_once 记住「没找到」**：首次调用常常发生在工具链还没
        // 展开的时候，once 一旦执行完，之后即使 bash 已经落盘也永远不会再扫，
        // 整个进程都回退 /bin/sh（沙盒里不存在 → 每次构建都 ENOENT）。
        // 现在按「没找到就下次再扫」处理，只缓存成功的路径。
        if (!cached) {
            SPLog(@"[!] 没有找到可用的包内 shell，本次回退 /bin/sh（不缓存，下次重扫）");
        } else {
            SPLog(@"使用 shell：%@", cached);
        }
    }
    NSString *result = cached.length ? cached : @"/bin/sh";
    [lock unlock];
    return result;
}

- (int)runShell:(NSString *)script {
    NSString *sh = [SPSession resolveShell];

    // posix_spawn 在 iOS 上没有可用的 chdir，改在脚本前面拼一句 cd；
    // exec 失败时 cd 也失败，脚本会立刻以非 0 退出，语义一样。
    NSString *body = script ?: @"";
    if (self.workingDirectory.length) {
        NSString *quoted = [self.workingDirectory stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
        body = [NSString stringWithFormat:@"cd '%@' || exit 200\n%@", quoted, body];
    }
    // AOJIT：无工作目录的「单行简单命令」跳过 /bin/sh 直接 exec。
    // 命中才走；任何可疑语法或解析失败都会返回 nil，自动回落 sh（语义不变）。
    if (!self.workingDirectory.length) {
        NSArray<NSArray<NSString *> *> *stages =
            [[SPAOJIT shared] directStagesForScript:body environment:self.environment];
        if (stages.count) {
            if (stages.count == 1) {
                // 单命令：走 launch:（失败可回退）
                NSArray<NSString *> *argv = stages.firstObject;
                NSArray<NSString *> *rest = argv.count > 1
                    ? [argv subarrayWithRange:NSMakeRange(1, argv.count - 1)]
                    : @[];
                self.suppressLaunchFailureNotify = YES;
                int rc = [self launch:argv[0] args:rest];
                self.suppressLaunchFailureNotify = NO;
                if (rc > 0) {
                    [[SPAOJIT shared] noteDirectSpawn];
                    return rc;
                }
                self.finished = NO;
                self.result = nil;
            } else {
                // 管道：多进程直连，省掉 sh 的逐段解析
                int rc = [self runPipeline:stages];
                if (rc > 0) {
                    [[SPAOJIT shared] noteDirectSpawn];
                    return rc;
                }
                self.finished = NO;
                self.result = nil;
                self.pid = -1;
            }
        }
    }

    // 文件名必须唯一：timestampSlug 只精确到秒，构建与探测如果是同一秒发起，
    // 两个会话会写同一个文件、互相覆盖脚本（表现为随机失败、日志对不上）。
    static NSUInteger wbScriptSeq = 0;
    NSUInteger seq = ++wbScriptSeq;
    NSString *tmpScript = [NSTemporaryDirectory() stringByAppendingPathComponent:
                           [NSString stringWithFormat:@"wb-exec-%d-%lu-%@.sh",
                            (int)getpid(), (unsigned long)seq, [SPUtil timestampSlug]]];
    NSError *writeErr = nil;
    [body writeToFile:tmpScript atomically:YES encoding:NSUTF8StringEncoding error:&writeErr];
    if (writeErr) {
        SPLog(@"[!] 写入临时脚本失败：%@，回退 -c 传参", writeErr.localizedDescription);
        return [self launch:sh args:@[@"-c", body]];
    }

    chmod(tmpScript.fileSystemRepresentation, 0755);

    // **不要用固定延时删除**：系统负载高时子进程可能 5 秒后才真正读到脚本，
    // 文件没了就会报 "No such file or directory"，看起来像构建脚本本身有错。
    // 改为：登记到 cleanupPaths，由 finishNotifying 在会话结束时统一删除。
    @synchronized (self.cleanupPaths) { [self.cleanupPaths addObject:tmpScript]; }
    return [self launch:sh args:@[tmpScript]];
}

- (int)runExecutable:(NSString *)exe arguments:(NSArray<NSString *> *)args {
    return [self launch:exe args:args ?: @[]];
}

#pragma mark - 管道直执行（AOJIT 用）

- (int)runPipeline:(NSArray<NSArray<NSString *> *> *)stages {
    if (self.isRunning) return -1;
    if (!stages.count) return -1;

    NSUInteger n = stages.count;
    NSMutableArray<NSNumber *> *pids = [NSMutableArray array];

    int outPipe[2] = {-1, -1}, errPipe[2] = {-1, -1};
    if (pipe(outPipe) != 0) return -1;
    if (pipe(errPipe) != 0) { close(outPipe[0]); close(outPipe[1]); return -1; }

    int prevRead = -1;   // 上一段的读端（作为本段 stdin）
    int rc = 0;

    for (NSUInteger i = 0; i < n; i++) {
        NSArray<NSString *> *argvList = stages[i];
        if (!argvList.count) { rc = -1; break; }

        int nextPipe[2] = {-1, -1};
        BOOL isLast = (i == n - 1);
        if (!isLast && pipe(nextPipe) != 0) { rc = -1; break; }

        posix_spawn_file_actions_t actions;
        posix_spawn_file_actions_init(&actions);

        // stdin
        if (prevRead >= 0) {
            posix_spawn_file_actions_adddup2(&actions, prevRead, STDIN_FILENO);
            posix_spawn_file_actions_addclose(&actions, prevRead);
        }
        // stdout
        if (isLast) {
            posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO);
        } else {
            posix_spawn_file_actions_adddup2(&actions, nextPipe[1], STDOUT_FILENO);
            posix_spawn_file_actions_addclose(&actions, nextPipe[0]);
        }
        if (!isLast) posix_spawn_file_actions_addclose(&actions, nextPipe[1]);
        posix_spawn_file_actions_addclose(&actions, outPipe[0]);
        posix_spawn_file_actions_addclose(&actions, errPipe[0]);
        // stderr：所有段共用
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO);
        posix_spawn_file_actions_addclose(&actions, errPipe[1]);

        posix_spawnattr_t attr;
        posix_spawnattr_init(&attr);
        posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF);
        posix_spawnattr_setpgroup(&attr, 0);
        sigset_t defs; sigemptyset(&defs); sigaddset(&defs, SIGPIPE);
        posix_spawnattr_setsigdefault(&attr, &defs);
        if (self.childIdentity == SPChildIdentityRootPersona) {
            [[SPProcessGuard shared] applyRootPersonaToAttr:&attr];
        }

        char **argv = calloc(argvList.count + 1, sizeof(char *));
        for (NSUInteger k = 0; k < argvList.count; k++) {
            NSString *a = argvList[k];
            argv[k] = strdup([a isKindOfClass:NSString.class] ? a.UTF8String : "");
        }
        argv[argvList.count] = NULL;

        NSArray *envArr = [self environmentStrings];
        char **envp = calloc(envArr.count + 1, sizeof(char *));
        for (NSUInteger k = 0; k < envArr.count; k++) {
            NSString *a = envArr[k];
            envp[k] = strdup([a isKindOfClass:NSString.class] ? a.UTF8String : "");
        }
        envp[envArr.count] = NULL;

        pid_t child = -1;
        NSString *exe = argvList[0];
        rc = posix_spawn(&child, exe.fileSystemRepresentation, &actions, &attr, argv, envp);

        for (NSUInteger k = 0; k < argvList.count; k++) free(argv[k]);
        free(argv);
        for (NSUInteger k = 0; k < envArr.count; k++) free(envp[k]);
        free(envp);
        posix_spawn_file_actions_destroy(&actions);
        posix_spawnattr_destroy(&attr);

        if (prevRead >= 0) close(prevRead);
        if (!isLast) close(nextPipe[1]);
        prevRead = isLast ? -1 : nextPipe[0];

        if (rc != 0) { break; }
        [pids addObject:@(child)];
        SPSessionPidAdd(child);
    }

    close(outPipe[1]);
    close(errPipe[1]);
    if (prevRead >= 0) close(prevRead);

    if (rc != 0 || !pids.count) {
        for (NSNumber *p in pids) {
            kill(-p.intValue, SIGKILL); kill(p.intValue, SIGKILL);
            SPSessionPidRemove(p.intValue);
        }
        close(outPipe[0]); close(errPipe[0]);
        return -1;
    }

    self.pid = pids.lastObject.intValue;
    self.outFd = outPipe[0];
    self.errFd = errPipe[0];
    self.startTime = [NSDate date];
    self.finished = NO;
    [self.outBuf setString:@""];
    [self.errBuf setString:@""];

    __weak typeof(self) weakSelf = self;
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, self.readQueue, ^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        [self pumpFd:self.outFd level:SPLogLevelOut buffer:self.outBuf];
    });
    dispatch_group_async(group, self.readQueue, ^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        [self pumpFd:self.errFd level:SPLogLevelErr buffer:self.errBuf];
    });

    NSArray<NSNumber *> *allPids = [pids copy];
    dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        int lastCode = -1;
        for (NSNumber *p in allPids) {
            int status = 0; pid_t w = 0;
            do { w = waitpid(p.intValue, &status, 0); } while (w < 0 && errno == EINTR);
            if (w == p.intValue) {
                if (WIFEXITED(status)) lastCode = WEXITSTATUS(status);
                else if (WIFSIGNALED(status)) lastCode = 128 + WTERMSIG(status);
            }
            SPSessionPidRemove(p.intValue);
        }
        self.pid = -1;
        [self completeWithExitCode:lastCode];
    });

    if (self.timeout > 0) {
        NSTimeInterval t = self.timeout;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (self && self.isRunning) { self.timedOut = YES; [self cancel]; }
        });
    }

    return self.pid;
}

- (void)cancel {
    self.cancelRequested = YES;
    pid_t p = self.pid;
    if (p <= 0) return;
    // 整组终止：先 TERM 再 KILL
    kill(-p, SIGTERM);
    kill(p, SIGTERM);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        if (p > 0) { kill(-p, SIGKILL); kill(p, SIGKILL); }
    });
}

#pragma mark 同步便捷

+ (SPCommandResult *)runSyncShell:(NSString *)script
                      environment:(NSDictionary<NSString *, NSString *> *)env
                              cwd:(NSString *)cwd
                          timeout:(NSTimeInterval)timeout {
    // **主线程防护**
    // 这个方法会同步等待子进程结束（超时最长 180 秒）。
    // 从主线程调用会直接把界面卡死 —— 表现为「点了没反应 / 像崩溃」。
    // 与挂载模块的 sync* 系列保持同一策略：主线程调用直接拒绝，
    // 而不是让 App 假死。
    if ([NSThread isMainThread]) {
        SPLog(@"[!] runSyncShell 在主线程调用，已拒绝（会卡死界面）：%.60s",
              script.UTF8String ?: "");
        SPCommandResult *r = [SPCommandResult new];
        r.exitCode = -1;
        r.stderrText = @"内部错误：同步 Shell 不能在主线程调用";
        return r;
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block SPCommandResult *res = nil;
    SPSession *s = [[SPSession alloc] initWithEnvironment:env workingDirectory:cwd];
    s.timeout = timeout;
    // internalCompletion 不走主队列（见 startReading / finishNotifying），
    // 所以这里等信号量不会和主队列互相等待。
    s.internalCompletion = ^(SPCommandResult *r) { res = r; dispatch_semaphore_signal(sem); };
    [s runShell:script];

    // 主线程上同步等待依然会卡界面（虽然不会死锁）。
    // 调用方应放到后台队列；这里给一条明确警告，方便排查「界面卡住」。
    if (NSThread.isMainThread) {
        SPLog(@"[!] runSyncShell 在主线程上执行（最长 %.0fs），界面会卡住。"
              @"调用方应改到后台队列。", timeout > 0 ? timeout : 60);
    }

    // 不能永久等待：
    // 如果进程启动失败、或 onFinish 因为任何原因没被调用，
    // DISPATCH_TIME_FOREVER 会让调用线程（通常是主线程）永久卡死。
    // 这里给一个「超时 + 10 秒」的硬上限，超时就返回失败结果并杀掉会话。
    NSTimeInterval cap = (timeout > 0 ? timeout : 60) + 10;
    long waited = dispatch_semaphore_wait(sem,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(cap * NSEC_PER_SEC)));

    if (waited != 0) {
        SPLog(@"[!] runSyncShell 等待超时（%.0fs），强制取消", cap);
        [s cancel];
        SPCommandResult *r = [SPCommandResult new];
        r.exitCode = -1;
        r.timedOut = YES;
        r.launchError = SPError(SPErrorCodeTimeout,
            [NSString stringWithFormat:@"命令 %.0f 秒内未完成", cap]);
        return r;
    }
    return res ?: [SPCommandResult new];
}

@end
