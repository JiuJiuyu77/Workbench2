//
//  SPJITService.m
//

#import "SPJITService.h"
#import "SPToolchainInstaller.h"
#import "SPCompat.h"
#import "SPProcessGuard.h"
#import "SPSession.h"
#import <sys/socket.h>
#import <sys/un.h>
#import <unistd.h>
#import <spawn.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>

extern char **environ;

@interface SPJITService ()
@property (nonatomic, assign) SPJITServiceState state;
@property (nonatomic, assign) pid_t helperPid;
@property (nonatomic, assign) int socketFd;
@property (nonatomic, copy, nullable) NSString *socketPath;
@property (nonatomic, copy, nullable) NSMutableString *logBuffer;
@end

@implementation SPJITService

+ (instancetype)shared {
    static SPJITService *s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [SPJITService new];
        s.state = SPJITServiceStateStopped;
        s.socketFd = -1;
        s.helperPid = -1;
        s.logBuffer = [NSMutableString string];
    });
    return s;
}

- (BOOL)isRunning { return self.state == SPJITServiceStateRunning; }

- (NSString *)statusText {
    switch (self.state) {
        case SPJITServiceStateRunning: return @"运行中";
        case SPJITServiceStateStarting: return @"启动中…";
        case SPJITServiceStateFailed: return @"启动失败（已回退主进程 JIT）";
        default: return @"未启动";
    }
}

#pragma mark - helper 路径

- (NSString *)helperPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];

    // 1) App 包内 bin/
    NSString *bundleBin = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"bin/spark-jitd"];
    [candidates addObject:bundleBin];

    // 2) 工具链目录
    SPToolchainInstaller *inst = [SPToolchainInstaller shared];
    if (inst.isInstalled) {
        [candidates addObject:[inst.installRoot stringByAppendingPathComponent:@"bin/spark-jitd"]];
    }

    // 3) 常见放置位置
    [candidates addObjectsFromArray:@[
        @"/var/jb/usr/bin/spark-jitd",
        @"/usr/local/bin/spark-jitd",
    ]];

    for (NSString *p in candidates) {
        if ([fm isExecutableFileAtPath:p]) return p;
    }
    return nil;
}

#pragma mark - 启动

- (void)start {
    if (self.state == SPJITServiceStateRunning) return;

    NSString *helper = self.helperPath;
    if (!helper) {
        self.state = SPJITServiceStateFailed;
        SPLog(@"JIT 子进程：找不到 spark-jitd（可放到 Toolchain/bin）");
        return;
    }

    self.state = SPJITServiceStateStarting;
    // AF_UNIX 的 sun_path 只有 104 字节。App 沙盒 tmp 目录本身就占 ~89 字节，
    // 原来的 "spark-jit-<pid>.sock" 拼出来 108 字节，strncpy 会截断 → helper
    // bind 到截断名，主进程永远等不到 socket（日志显示「socket 未出现」）。
    // 这里把名字压到 "j<pid>.sock"，并在超长时退到 /tmp。
    NSString *sock = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"j%d.sock", getpid()]];
    const char *sockPath = sock.fileSystemRepresentation;
    if (!sockPath || strlen(sockPath) >= 104) {
        sock = [@"/tmp" stringByAppendingPathComponent:
                [NSString stringWithFormat:@"j%d.sock", getpid()]];
    }
    [[NSFileManager defaultManager] removeItemAtPath:sock error:NULL];
    self.socketPath = sock;
    SPLog(@"JIT 子进程 socket：%@（%lu 字节）", sock,
          (unsigned long)strlen(sock.fileSystemRepresentation ?: ""));

    // 起子进程：把 socket 路径作为参数传进去
    //
    // **不能用 /bin/sh**：iOS 沙盒里它不存在，
    // posix_spawn 会返回 ENOENT（errno=2），看起来像「文件找不到」，
    // 实际是解释器不在。用运行时自带的 bash（helpers/bash）。
    NSString *sh = [SPSession resolveShell];
    if (!sh.length) sh = @"/bin/sh";
    // helper 的 stderr 落到日志文件：socket 绑定失败时能看到真实 errno
    NSString *helperLog = [NSTemporaryDirectory() stringByAppendingPathComponent:@"spark-jitd.log"];
    NSString *cmd = [NSString stringWithFormat:@"exec %@ %@ 2>>%@",
                     [SPUtil shellQuote:helper], [SPUtil shellQuote:sock],
                     [SPUtil shellQuote:helperLog]];

    pid_t child = -1;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);

    const char *argv[] = { sh.fileSystemRepresentation, "-c", cmd.UTF8String, NULL };

    // helper 以当前身份（501）运行：TrollStore 非越狱下提权无意义，
    // dyld/AMFI 只认「签名与主 App 一致、entitlement 不更高」。
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF);
    posix_spawnattr_setpgroup(&attr, 0);
    int rc = posix_spawn(&child, sh.fileSystemRepresentation, &actions, &attr, (char **)argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);

    if (rc != 0) {
        self.state = SPJITServiceStateFailed;
        SPLog(@"JIT 子进程：posix_spawn 失败 rc=%d (%s) shell=%@ helper=%@",
              rc, strerror(rc), sh, helper);
        return;
    }
    self.helperPid = child;

    // 给 helper 一点时间 bind socket
    for (int i = 0; i < 30; i++) {
        usleep(100 * 1000);
        if ([[NSFileManager defaultManager] fileExistsAtPath:sock]) break;
    }

    if (![[NSFileManager defaultManager] fileExistsAtPath:sock]) {
        self.state = SPJITServiceStateFailed;
        NSString *detail = [NSString stringWithContentsOfFile:helperLog
                                                     encoding:NSUTF8StringEncoding error:NULL];
        if (detail.length > 1200) detail = [detail substringFromIndex:detail.length - 1200];
        int alive = (self.helperPid > 0 && kill(self.helperPid, 0) == 0) ? 1 : 0;
        SPLog(@"JIT 子进程：socket 未出现（pid=%d 存活=%d）\n%@",
              (int)self.helperPid, alive, detail.length ? detail : @"（helper 没有任何输出）");
        [self stop];
        return;
    }

    self.state = SPJITServiceStateRunning;
    self.logBuffer = [NSMutableString string];
    SPLog(@"JIT 子进程已启动 pid=%d sock=%@", (int)child, sock);
}

- (void)stop {
    if (self.helperPid > 0) {
        kill(self.helperPid, SIGTERM);
        usleep(200 * 1000);
        kill(self.helperPid, SIGKILL);
        self.helperPid = -1;
    }
    if (self.socketFd >= 0) {
        close(self.socketFd);
        self.socketFd = -1;
    }
    if (self.socketPath.length) {
        [[NSFileManager defaultManager] removeItemAtPath:self.socketPath error:NULL];
    }
    self.state = SPJITServiceStateStopped;
}

#pragma mark - 通信

- (NSString *)sendCommand:(NSString *)command error:(NSError **)error {
    if (self.state != SPJITServiceStateRunning) {
        if (error) *error = SPError(SPErrorCodeUnsupported, @"JIT 子进程未运行");
        return nil;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        if (error) *error = SPError(SPErrorCodeIO, @"创建 socket 失败");
        return nil;
    }

    // **必须有超时**：helper 若卡住（或 accept 后不回话），read() 会永远阻塞。
    // 这条链路跑在 JIT 探测的串行队列上，卡住一次就会让 _probePending 永远为 YES，
    // 之后整个进程里 JIT 状态再也不刷新（界面一直「检测中」）。
    struct timeval tv;
    tv.tv_sec = 3; tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, self.socketPath.fileSystemRepresentation, sizeof(addr.sun_path));

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        if (error) *error = SPError(SPErrorCodeIO,
            [NSString stringWithFormat:@"连接 helper 失败：%s", strerror(errno)]);
        self.state = SPJITServiceStateFailed;
        return nil;
    }

    NSString *line = [command stringByAppendingString:@"\n"];
    // write 可能只写一部分（SIGPIPE 会直接杀进程，这里已由 spawn 的 sigdefault 复位处理）
    const char *bytes = line.UTF8String;
    size_t remaining = strlen(bytes);
    size_t offset = 0;
    while (offset < remaining) {
        ssize_t n = write(fd, bytes + offset, remaining - offset);
        if (n > 0) { offset += (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        close(fd);
        if (error) *error = SPError(SPErrorCodeIO, @"向 helper 写入命令失败");
        return nil;
    }

    // 读回复（单行）
    NSMutableData *buffer = [NSMutableData data];
    char chunk[1024];
    BOOL timedOut = NO;
    while (buffer.length < 8192) {
        ssize_t n = read(fd, chunk, sizeof(chunk));
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) { timedOut = YES; break; }
        if (n <= 0) break;
        [buffer appendBytes:chunk length:(NSUInteger)n];
        if (memchr(chunk, '\n', (size_t)n)) break;
    }
    close(fd);
    if (timedOut && !buffer.length) {
        if (error) *error = SPError(SPErrorCodeTimeout, @"helper 3 秒内没有响应");
        self.state = SPJITServiceStateFailed;
        return nil;
    }

    NSString *reply = [[NSString alloc] initWithData:buffer encoding:NSUTF8StringEncoding] ?: @"";
    reply = [reply stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!reply.length) {
        if (error) *error = SPError(SPErrorCodeIO, @"helper 无响应");
        return nil;
    }
    return reply;
}

- (BOOL)verifyExecutableMemoryWithError:(NSError **)error {
    if (!self.isRunning) [self start];
    if (!self.isRunning) {
        if (error) *error = SPError(SPErrorCodeUnsupported, @"JIT helper 不可用");
        return NO;
    }
    NSString *reply = [self sendCommand:@"jit-check" error:error];
    return [reply.lowercaseString containsString:@"ok"];
}

@end
