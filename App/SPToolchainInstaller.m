//
//  SPToolchainInstaller.m
//

#import "SPToolchainInstaller.h"
#import "SPCompat.h"
#import "ArchiveImport.h"
#import "SPSession.h"
#import "../Vendor/libarchive-headers/archive.h"
#import "../Vendor/libarchive-headers/archive_entry.h"
#import <dlfcn.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/stat.h>
#import <spawn.h>
#import <sys/wait.h>
#import <signal.h>
#import <string.h>
#import <errno.h>

extern char **environ;

static NSString *const kInstalledVersionKey = @"Workbench.toolchainVersion";

@interface SPToolchainInstaller ()
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) BOOL installing;
/// 最近一次 shell 执行检查的失败原因（rc + 输出首行），给工具链页展示。
@property (nonatomic, copy, nullable) NSString *lastShellError;
@end

@implementation SPToolchainInstaller

+ (instancetype)shared {
    static SPToolchainInstaller *i; static dispatch_once_t once;
    dispatch_once(&once, ^{
        i = [SPToolchainInstaller new];
        i.queue = dispatch_queue_create("com.huging.spark.toolchain", DISPATCH_QUEUE_SERIAL);
    });
    return i;
}

#pragma mark - 路径

- (NSString *)installRoot {
    // **优先直接用 App 包内的运行时，不复制。**
    //
    // 之前一律复制到 Documents：511MB 的内容在首次启动时拷一遍，
    // 既慢（十几秒到几十秒）又占双倍空间（包内 511M + Documents 511M）。
    // 而运行时是只读的，包内路径完全够用。
    //
    // 只有当包里**没有**目录版工具链时（例如只带了 Toolchain.tar.gz，
    // 或 CI 没合并工具链），才退回 Documents 里那份解包 / 导入的运行时。
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Workbench/Toolchain"];
    NSFileManager *fm = NSFileManager.defaultManager;

    // **包内目录优先。**
    //
    // 设备实测：解包到 Documents 的二进制即使补了 ad-hoc 签名，posix_spawn 仍返回
    // 85 (EBADEXEC)；只有随 app bundle 在安装时被 TrollStore 签名的那份能执行。
    // 所以只要包里带着目录版工具链，就永远用它；Documents 只作为「导入运行时」的
    // 可写目录（下载组件仍写在那里）。
    NSString *bundled = self.bundledRoot;
    BOOL bundledIsDirectory = NO;
    if (bundled.length && [fm fileExistsAtPath:bundled isDirectory:&bundledIsDirectory] && bundledIsDirectory) {
        return bundled;
    }

    BOOL docsReady = [fm fileExistsAtPath:[docs stringByAppendingPathComponent:@".installed"]];
    if (docsReady) return docs;

    return docs;
}

- (NSString *)bundledRoot {
    // 新版：运行时**平铺在 .app 根目录**（与 Rein 一致）
    //   Workbench.app/theos-root/  helpers/  sdks/
    NSString *bundle = [NSBundle mainBundle].bundlePath;
    NSString *flatMarker = [bundle stringByAppendingPathComponent:@"theos-full/makefiles/common.mk"];
    if ([NSFileManager.defaultManager fileExistsAtPath:flatMarker]) return bundle;

    // 兼容旧版：Resources/Toolchain 作为 folder reference 拷进 .app
    NSString *p = [[NSBundle mainBundle] pathForResource:@"Toolchain" ofType:nil];
    if (p) return p;
    p = [bundle stringByAppendingPathComponent:@"Toolchain"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return p;
    // 有些包只带压缩包（体积更小）：交给 libarchive 展开，不依赖设备 tar/zstd。
    for (NSString *name in @[@"Toolchain.tar.gz", @"Toolchain.zip", @"Toolchain.tar.xz"]) {
        NSString *archive = [bundle stringByAppendingPathComponent:name];
        if ([[NSFileManager defaultManager] fileExistsAtPath:archive]) return archive;
    }
    return nil;
}

- (BOOL)hasBundledToolchain { return self.bundledRoot != nil; }

/// 运行时结构有两种，统一在这里判定：
///   A. Rein 对齐包（当前使用）：theos-root/{usr/bin,usr/lib}
///                               + theos-full/{makefiles,sdks}
///   B. 早期/CodexApp 形态：     usr/bin + usr/lib + theos/
/// 判错任何一个都会导致「工具链显示就绪但编译失败」。
- (NSString *)binDir {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *rel in @[@"usr/bin", @"theos-root/usr/bin", @"bin"]) {
        NSString *p = [self.installRoot stringByAppendingPathComponent:rel];
        if ([fm fileExistsAtPath:p]) return p;
    }
    return [self.installRoot stringByAppendingPathComponent:@"bin"];
}
- (NSString *)libDir {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *rel in @[@"usr/lib", @"theos-root/usr/lib", @"lib"]) {
        NSString *p = [self.installRoot stringByAppendingPathComponent:rel];
        if ([fm fileExistsAtPath:p]) return p;
    }
    return [self.installRoot stringByAppendingPathComponent:@"lib"];
}
- (NSString *)writableRoot {
    NSString *root = [[NSHomeDirectory() stringByAppendingPathComponent:@"Documents"]
                      stringByAppendingPathComponent:@"Workbench/Toolchain"];
    [NSFileManager.defaultManager createDirectoryAtPath:root
                            withIntermediateDirectories:YES attributes:nil error:NULL];
    return root;
}

/// 文件是否像「文本脚本」（以 #! 开头、体积很小）。
/// 只用来决定 theos-full/bin 里的东西是复制（可改 shebang）还是软链。
static BOOL SPLooksLikeScript(NSString *path) {
    NSDictionary *attr = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    if (!attr || [attr[NSFileType] isEqual:NSFileTypeDirectory]) return NO;
    if ([attr[NSFileSize] unsignedLongLongValue] > 2 * 1024 * 1024) return NO;
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    char magic[2] = {0, 0};
    ssize_t n = read(fd, magic, 2);
    close(fd);
    return n == 2 && magic[0] == '#' && magic[1] == '!';
}

/// 把脚本首行的解释器改成 perlPath（只处理 perl / sh 两种 shebang）。
/// 返回 YES 表示真的改了。
/// 解释器路径必须短：XNU 对 shebang 解释器路径的长度上限很小（实测 127 字节的
/// bundle 路径会被截断，报 “bad interpreter: Operation not permitted”）。
/// 在 App 沙盒根目录建一个短软链（~85 字节）当解释器，脚本 shebang 指向它。
static NSString *SPShortToolLink(NSString *realPath) {
    if (!realPath.length) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@".wb"];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *link = [dir stringByAppendingPathComponent:realPath.lastPathComponent];
    NSString *existing = [fm destinationOfSymbolicLinkAtPath:link error:NULL];
    if (![existing isEqualToString:realPath]) {
        [fm removeItemAtPath:link error:NULL];
        [fm createSymbolicLinkAtPath:link withDestinationPath:realPath error:NULL];
    }
    if (link.length >= 120) return nil;   // 还是太长就不用，避免必然的 EPERM
    return link;
}

static BOOL SPFixScriptShebang(NSString *path, NSString *perlPath, NSString *bashPath) {
    if (!perlPath.length && !bashPath.length) return NO;
    NSString *txt = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!txt.length || ![txt hasPrefix:@"#!"]) return NO;
    NSRange nl = [txt rangeOfString:@"\n"];
    if (nl.location == NSNotFound || nl.location > 300) return NO;
    NSString *first = [txt substringToIndex:nl.location];

    // 解析 shebang：#!<interp> [args] 或 #!/usr/bin/env <interp> [args]
    NSString *after = [first substringFromIndex:2];
    after = [after stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    for (NSString *raw in [after componentsSeparatedByString:@" "]) {
        NSString *t = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (t.length) [tokens addObject:t];
    }
    if (!tokens.count) return NO;
    if ([[tokens firstObject] hasSuffix:@"/env"]) [tokens removeObjectAtIndex:0];
    if (!tokens.count) return NO;
    NSString *interp = tokens.firstObject;
    [tokens removeObjectAtIndex:0];
    // 旧版本改写留下的残留参数：`#!<perl> perl`（把 env 后的命令名当成了参数）。
    NSString *flags = [tokens componentsJoinedByString:@" "];
    if ([interp containsString:@"perl"]) {
        NSMutableArray<NSString *> *clean = [NSMutableArray array];
        for (NSString *t in tokens) {
            if ([t isEqualToString:@"perl"] || [t hasSuffix:@"/perl"]) continue;
            [clean addObject:t];
        }
        flags = [clean componentsJoinedByString:@" "];
    }

    NSString *target = nil;
    if ([interp containsString:@"perl"]) {
        target = SPShortToolLink(perlPath) ?: perlPath;
    } else if ([interp hasSuffix:@"/sh"] || [interp hasSuffix:@"/bash"] ||
               [interp isEqualToString:@"sh"] || [interp isEqualToString:@"bash"]) {
        if ([NSFileManager.defaultManager isExecutableFileAtPath:@"/bin/sh"]) {
            target = @"/bin/sh";
        } else if (bashPath.length) {
            // 设备上没有 /bin/sh：改用工具链的 bash（同样走短路径软链）
            target = SPShortToolLink(bashPath) ?: bashPath;
        }
    }
    if (!target.length) return NO;

    NSString *replacement = flags.length
        ? [NSString stringWithFormat:@"#!%@ %@", target, flags]
        : [@"#!" stringByAppendingString:target];
    if ([replacement isEqualToString:first]) return NO;

    NSString *updated = [replacement stringByAppendingString:[txt substringFromIndex:nl.location]];
    return [updated writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

/// 工具链里真实可执行的 perl（用于改写脚本 shebang）。
/// 工具链里真实可执行的 bash（/bin/sh 不存在时给 sh 脚本用）。
- (NSString *)realBashPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *rel in @[@"helpers/bash", @"theos-root/usr/bin/bash", @"bin/bash"]) {
        NSString *p = [self.installRoot stringByAppendingPathComponent:rel];
        if ([fm isExecutableFileAtPath:p]) return p;
    }
    return nil;
}

- (NSString *)realPerlPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *rel in @[@"theos-root/usr/bin/perl", @"ios-tools/usr/bin/perl",
                            @"usr/bin/perl", @"helpers/perl"]) {
        NSString *p = [self.installRoot stringByAppendingPathComponent:rel];
        if ([fm isExecutableFileAtPath:p]) return p;
    }
    return nil;
}

- (NSString *)theosBinSource {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *rel in @[@"theos-full/bin", @"theos/bin", @"theos-root/theos/bin"]) {
        NSString *p = [self.installRoot stringByAppendingPathComponent:rel];
        if ([fm fileExistsAtPath:p]) return p;
    }
    return nil;
}

/// 把 Theos 的 bin 目录「镜像」到可写层：
///   · 脚本（logos.pl / dm.pl …）复制一份 —— 它们的 shebang 常常写死
///     `#!/usr/bin/perl`，沙盒里没有这个路径，必须改写成本机 perl 的绝对路径；
///     包内是只读的，只能改这份副本；
///   · 其余文件仍然软链到包内，不占空间。
- (void)mirrorTheosBin:(NSString *)dst from:(NSString *)src {
    if (!src.length) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    BOOL exists = [fm fileExistsAtPath:dst isDirectory:&isDir];
    // 老版本把 bin 做成了软链：删掉重建，否则永远改不了 shebang。
    if ([fm destinationOfSymbolicLinkAtPath:dst error:NULL].length || (exists && !isDir)) {
        [fm removeItemAtPath:dst error:NULL];
        exists = NO;
    }
    if (!exists) [fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *perl = [self realPerlPath];
    NSString *bash = [self realBashPath];
    for (NSString *name in [fm contentsOfDirectoryAtPath:src error:NULL] ?: @[]) {
        NSString *from = [src stringByAppendingPathComponent:name];
        NSString *to = [dst stringByAppendingPathComponent:name];
        if ([fm destinationOfSymbolicLinkAtPath:to error:NULL].length) continue;
        if ([fm fileExistsAtPath:to]) {
            // 之前版本复制过来的脚本：shebang 可能还指着 /usr/bin/perl，补改一次。
            if (SPLooksLikeScript(to)) SPFixScriptShebang(to, perl, bash);
            continue;
        }
        if (SPLooksLikeScript(from)) {
            if ([fm copyItemAtPath:from toPath:to error:NULL]) {
                [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:to error:NULL];
                // 复制完立刻改 shebang：不依赖自检是否被触发（升级后自检不一定跑）。
                SPFixScriptShebang(to, perl, bash);
            }
        } else {
            [fm createSymbolicLinkAtPath:to withDestinationPath:from error:NULL];
        }
    }
}

/// 可写的 $THEOS 视图（Documents/Workbench/Toolchain/theos-runtime）。
///
/// 包内 theos-full 是只读的，而 Theos 构建要往 `$THEOS/sdks` 写 SDK，
/// bin 里的 perl 脚本还要改 shebang。这里用「软链 + 一个真实 bin + 一个真实 sdks」
/// 拼出可写视图：makefiles / include / lib 等仍软链到包内，
/// bin 里脚本是副本（可改 shebang）、其余软链，sdks 是真目录（下载的 SDK 落这里）。
///
/// App 重装后包路径的 UUID 会变，旧链接会失效 —— 检测到 marker 不存在就重建；
/// 重建时保留 `sdks/`（可能包含用户下载的 SDK）。
- (NSString *)writableTheosPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *overlay = [self.writableRoot stringByAppendingPathComponent:@"theos-runtime"];
    NSString *marker = [overlay stringByAppendingPathComponent:@"makefiles/common.mk"];
    // bin 必须是真实目录（脚本副本），否则 shebang 改不了——
    // 老覆盖层的 bin 是软链，这里检测到就重建一次。
    NSString *binPath = [overlay stringByAppendingPathComponent:@"bin"];
    BOOL binIsReal = NO;
    if ([fm fileExistsAtPath:marker]) {
        if ([fm destinationOfSymbolicLinkAtPath:binPath error:NULL].length) {
            [fm removeItemAtPath:binPath error:NULL];
        }
        if ([fm fileExistsAtPath:binPath isDirectory:&binIsReal] && binIsReal
            && [fm fileExistsAtPath:[overlay stringByAppendingPathComponent:@"sdks"]]) {
            [self mirrorTheosBin:binPath from:[self theosBinSource]];
            return overlay;
        }
    }

    NSString *bundled = self.bundledRoot;
    BOOL isDir = NO;
    if (!bundled.length || ![fm fileExistsAtPath:bundled isDirectory:&isDir] || !isDir) return nil;

    NSString *source = nil;
    for (NSString *rel in @[@"theos-full", @"theos", @"theos-root/theos"]) {
        NSString *p = [bundled stringByAppendingPathComponent:rel];
        if ([fm fileExistsAtPath:[p stringByAppendingPathComponent:@"makefiles/common.mk"]]) { source = p; break; }
    }
    if (!source.length) return nil;

    // 重建覆盖层：旧内容（含上一版包路径的失效软链、旧脚本副本）必须清掉，
    // 但 overlay/sdks 里可能有用户下载的 SDK，保留。
    if (![fm fileExistsAtPath:marker]) {
        for (NSString *name in [fm contentsOfDirectoryAtPath:overlay error:NULL] ?: @[]) {
            if ([name isEqualToString:@"sdks"]) continue;
            [fm removeItemAtPath:[overlay stringByAppendingPathComponent:name] error:NULL];
        }
    }
    [fm createDirectoryAtPath:overlay withIntermediateDirectories:YES attributes:nil error:NULL];
    for (NSString *name in [fm contentsOfDirectoryAtPath:source error:NULL] ?: @[]) {
        if ([name isEqualToString:@"sdks"]) continue;   // sdks 必须是真实目录
        NSString *linkPath = [overlay stringByAppendingPathComponent:name];
        NSString *target = [source stringByAppendingPathComponent:name];
        if ([name isEqualToString:@"bin"]) {
            // 脚本复制、其余软链，理由见 mirrorTheosBin:
            [self mirrorTheosBin:linkPath from:target];
            continue;
        }
        NSString *existing = [fm destinationOfSymbolicLinkAtPath:linkPath error:NULL];
        if (existing.length) {
            if ([existing isEqualToString:target]) continue;
            [fm removeItemAtPath:linkPath error:NULL];   // 旧包路径失效，重建
        } else if ([fm fileExistsAtPath:linkPath]) {
            continue;
        }
        [fm createSymbolicLinkAtPath:linkPath withDestinationPath:target error:NULL];
    }

    NSString *sdks = [overlay stringByAppendingPathComponent:@"sdks"];
    [fm createDirectoryAtPath:sdks withIntermediateDirectories:YES attributes:nil error:NULL];
    for (NSString *dir in @[[bundled stringByAppendingPathComponent:@"sdks"],
                            [source stringByAppendingPathComponent:@"sdks"]]) {
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
            if (![name hasSuffix:@".sdk"]) continue;
            NSString *linkPath = [sdks stringByAppendingPathComponent:name];
            NSString *target = [dir stringByAppendingPathComponent:name];
            if ([fm fileExistsAtPath:linkPath]) continue;   // 下载的 SDK 是真目录
            [fm createSymbolicLinkAtPath:linkPath withDestinationPath:target error:NULL];
        }
    }
    return [fm fileExistsAtPath:marker] ? overlay : nil;
}

- (NSString *)theosPath {
    // 优先可写覆盖层（Theos 需要往 $THEOS/sdks 写）
    NSString *writable = [self writableTheosPath];
    if (writable.length) return writable;
    NSFileManager *fm = NSFileManager.defaultManager;
    // 顺序与判定都很关键：
    //   · theos-full 优先 —— Rein 对齐包里只有它带真实 SDK
    //   · theos-root/theos 的 sdks 里可能只有 .keep（空目录），
    //     只判 common.mk 存在会选中它，然后在编译时报「找不到 SDK」
    NSArray *cands = @[@"theos", @"theos-full", @"theos-root/theos",
                       @"TheosRuntime/theos", @"theos-min"];

    // SDK 可能在 theos/sdks，也可能独立在顶层 sdks/（Rein 的布局就是这样），
    // 两处都要看，否则会误判「没有可用 SDK」。
    NSArray *sdkDirs = @[
        @"sdks",
        @"theos-full/sdks",
        @"theos/sdks",
        @"theos-root/theos/sdks",
    ];
    BOOL (^hasSDKIn)(NSString *) = ^BOOL(NSString *root) {
        for (NSString *rel in sdkDirs) {
            NSString *dir = [root stringByAppendingPathComponent:rel];
            for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
                if (![name hasPrefix:@"iPhoneOS"] || ![name hasSuffix:@".sdk"]) continue;
                NSString *settings = [[dir stringByAppendingPathComponent:name]
                                      stringByAppendingPathComponent:@"SDKSettings.json"];
                if ([fm fileExistsAtPath:settings]) return YES;
            }
        }
        return NO;
    };

    // 判定顺序：先看**这个候选自己**带不带 SDK，再看整体。
    // 之前只判 hasSDKIn(installRoot)，而 theos-full 的 SDK 在
    // theos-full/sdks 下，不在 installRoot 的任何一个 sdkDirs 里，
    // 于是 theos-full 也被跳过 → 最终报「找不到 SDK」。
    for (NSString *rel in cands) {
        NSString *p = [self.installRoot stringByAppendingPathComponent:rel];
        if (![fm fileExistsAtPath:[p stringByAppendingPathComponent:@"makefiles/common.mk"]]) continue;

        // ① 该 THEOS 自带 sdks/
        NSString *own = [p stringByAppendingPathComponent:@"sdks"];
        for (NSString *name in [fm contentsOfDirectoryAtPath:own error:NULL] ?: @[]) {
            if (![name hasPrefix:@"iPhoneOS"] || ![name hasSuffix:@".sdk"]) continue;
            if ([fm fileExistsAtPath:[[own stringByAppendingPathComponent:name]
                    stringByAppendingPathComponent:@"SDKSettings.json"]]) return p;
        }
        // ② 全局位置（顶层 sdks / theos-full/sdks 等）
        if (hasSDKIn(self.installRoot)) return p;
    }
    // 都不可用：退回第一个有 makefiles 的（让上层报出具体缺什么）
    for (NSString *rel in cands) {
        NSString *p = [self.installRoot stringByAppendingPathComponent:rel];
        if ([fm fileExistsAtPath:[p stringByAppendingPathComponent:@"makefiles/common.mk"]]) return p;
    }
    return [self.installRoot stringByAppendingPathComponent:@"theos"];
}
- (NSString *)baseBinDir    { return [self.installRoot stringByAppendingPathComponent:@"bin"]; }
- (NSString *)perl5Dir      { return [[self libDir] stringByAppendingPathComponent:@"perl5"]; }
- (NSString *)ollvmRoot     { return [self.installRoot stringByAppendingPathComponent:@"ollvm"]; }
- (NSString *)reverseBinDir { return [self.installRoot stringByAppendingPathComponent:@"reverse/bin"]; }



#pragma mark - 子进程环境

/// 把存在的目录按顺序拼进 PATH。
/// 顺序有意义：llvm-16/bin 必须最前（Theos 调 `clang` / `clang++`，
/// 而 usr/bin 里只有 clang-16）。
/// 读 runtime-manifest.json 里某个组件的 pathEntries。
/// 读不到返回空数组，调用方自行兜底。结果缓存，避免每次拼 PATH 都解析 JSON。
static NSArray<NSString *> *SPComponentPathEntries(NSString *componentId) {
    static NSDictionary<NSString *, NSArray<NSString *> *> *map;
    static dispatch_once_t entriesOnce;
    dispatch_once(&entriesOnce, ^{
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        NSString *path = [[NSBundle mainBundle] pathForResource:@"runtime-manifest" ofType:@"json"];
        if (!path.length) {
            path = [[[NSBundle mainBundle] bundlePath]
                    stringByAppendingPathComponent:@"runtime-manifest.json"];
        }
        NSData *d = path.length ? [NSData dataWithContentsOfFile:path] : nil;
        id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
        id comps = [j isKindOfClass:NSDictionary.class] ? ((NSDictionary *)j)[@"components"] : nil;
        if ([comps isKindOfClass:NSArray.class]) {
            for (id c in comps) {
                if (![c isKindOfClass:NSDictionary.class]) continue;
                NSString *cid = ((NSDictionary *)c)[@"id"];
                id entries = ((NSDictionary *)c)[@"pathEntries"];
                if ([cid isKindOfClass:NSString.class] && [entries isKindOfClass:NSArray.class]) {
                    NSMutableArray *list = [NSMutableArray array];
                    for (id e in entries) {
                        if ([e isKindOfClass:NSString.class]) [list addObject:e];
                    }
                    out[cid] = [list copy];
                }
            }
        }
        map = [out copy];
    });
    return map[componentId] ?: @[];
}

- (NSDictionary<NSString *, NSString *> *)runtimeEnvironment {
    NSMutableArray<NSString *> *pathDirs = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;

    void (^addDir)(NSString *) = ^(NSString *p) {
        if (!p.length) return;
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:p isDirectory:&isDir] && isDir) {
            if (![pathDirs containsObject:p]) [pathDirs addObject:p];
        }
    };

    NSString *root = self.installRoot;
    // 优先用 Swift 6.x 自带的 clang-21（更新的 C/C++/ObjC 前端）；
    // 没有时回落到 theos-root 的 clang-16。
    // **OLLVM clang 23 优先**：swift-toolchain 里那份 clang 在设备上会因
    // 「Library not loaded: /usr/lib/libSystem.B.dylib」跑不起来，而 make 里
    // 只要 PATH 上叫 clang 就会用它 —— 所以把 ollvm/bin 排在 swift-toolchain 前面。
    addDir([root stringByAppendingPathComponent:@"bin-lld"]);
    addDir([root stringByAppendingPathComponent:@"ollvm/bin"]);
    addDir([root stringByAppendingPathComponent:@"swift-toolchain/usr/bin"]);
    // 从 iOS 软件源补进来的新版 perl / make / dpkg / cctools / tapi（存在才生效）
    addDir([root stringByAppendingPathComponent:@"ios-tools/usr/bin"]);
    addDir([root stringByAppendingPathComponent:@"ios-tools/usr/sbin"]);
    // 真实 clang / clang++ 所在
    addDir([root stringByAppendingPathComponent:@"usr/lib/llvm-16/bin"]);
    addDir([root stringByAppendingPathComponent:@"theos-root/usr/lib/llvm-16/bin"]);
    // Darwin 工具集
    addDir(self.binDir);
    addDir([root stringByAppendingPathComponent:@"theos-root/usr/bin"]);
    addDir(self.baseBinDir);
    // 基础命令（cat / cp / awk / head / uname / df …）
    addDir([root stringByAppendingPathComponent:@"helpers"]);
    addDir([root stringByAppendingPathComponent:@"bin"]);

    // 按需下载的运行时组件。
    // 每个包内部结构不一致（多数是 bin/，python 的可执行直接在包顶层），
    // 所以按 runtime-manifest.json 的 pathEntries 注入，而不是猜。
    // 目录不存在时 addDir 自动跳过，没装组件无副作用。
    // 顺序放在工具链之后：组件里的命令不应盖掉 clang / ld64 / ldid。
    for (NSString *cid in @[@"coretools", @"reverse", @"node", @"buildtools", @"python", @"ollvm"]) {
        NSString *croot = [root stringByAppendingPathComponent:cid];
        for (NSString *rel in SPComponentPathEntries(cid)) {
            if ([rel isEqualToString:@"."]) {
                addDir(croot);          // 包顶层（python 的 python3 在这）
            } else {
                addDir([croot stringByAppendingPathComponent:rel]);
            }
        }
        // 兜底：清单里没写或读不到时，两个常见位置都试
        if (!SPComponentPathEntries(cid).count) {
            addDir([croot stringByAppendingPathComponent:@"usr/bin"]);
            addDir([croot stringByAppendingPathComponent:@"bin"]);
        }
    }
    // 用户下载的运行时（Documents/Workbench/Toolchain/<id>）
    NSString *writable = [self writableRoot];
    for (NSString *cid in @[@"coretools", @"reverse", @"ollvm", @"swift-toolchain", @"ios-tools"]) {
        NSString *croot = [writable stringByAppendingPathComponent:cid];
        addDir([croot stringByAppendingPathComponent:@"bin"]);
        addDir([croot stringByAppendingPathComponent:@"usr/bin"]);
        addDir([croot stringByAppendingPathComponent:@"usr/lib/llvm-16/bin"]);
    }
    // 包内平铺布局
    NSString *bundle = [NSBundle mainBundle].bundlePath;
    addDir([bundle stringByAppendingPathComponent:@"helpers"]);
    addDir([bundle stringByAppendingPathComponent:@"bin"]);
    // Theos 自己的 bin（logos.pl / ldid 等）
    NSString *theos = self.theosPath;
    if (theos.length) addDir([theos stringByAppendingPathComponent:@"bin"]);
    // 兜底：系统目录（有就用，没有也不报错）
    // rootless 越狱（Dopamine / XinaA15 / 巨魔）把 Sileo/Cydia 装的东西放在 /var/jb，
    // Theos 安装脚本推荐的 swift / com.kabiroberai.swift-toolchain 也在这里，
    // 不加入 PATH 就会报 "swiftc: command not found"。
    addDir(@"/var/jb/usr/local/bin");
    addDir(@"/var/jb/usr/bin");
    // 按需下载的 Swift 工具链（SPComponentSwift）解在 installRoot/swift-toolchain，
    // swiftc 与标准库都在这里；Theos 的 swift-support 靠 PATH 找 swiftc。
    NSString *swiftRoot = [self.installRoot stringByAppendingPathComponent:@"swift-toolchain"];
    // Swift 编译器自己的运行时（@rpath/libSwiftDriverExecution.dylib 等）在这里，
    // 不放进 DYLD 路径就会 dyld: Library not loaded。
    addDir([swiftRoot stringByAppendingPathComponent:@"usr/lib/swift/host"]);
    addDir([swiftRoot stringByAppendingPathComponent:@"usr/bin"]);
    addDir([swiftRoot stringByAppendingPathComponent:@"usr/lib/swift"]);
    [pathDirs addObject:@"/usr/local/bin"];
    [pathDirs addObject:@"/usr/bin"];
    [pathDirs addObject:@"/bin"];
    [pathDirs addObject:@"/usr/sbin"];
    [pathDirs addObject:@"/sbin"];

    NSMutableDictionary *env = [NSMutableDictionary dictionary];
    env[@"PATH"] = [pathDirs componentsJoinedByString:@":"];
    // HOME 指向 App 沙盒：基础命令有时会往 $HOME 写缓存
    env[@"HOME"] = NSHomeDirectory();
    env[@"TMPDIR"] = NSTemporaryDirectory();
    // 设备上没有 en_US.UTF-8 的 locale 定义，设了以后 bash 每次启动都会打印
    // 「setlocale: LC_ALL: cannot change locale (en_US.UTF-8): No such file or directory」。
    // 这条噪音会混进每条命令的 stderr，把真正的报错淹掉。
    // 用 C 最稳：工具输出仍是 UTF-8 字节，不受影响。
    env[@"LC_ALL"] = @"C";
    env[@"LANG"] = @"C";
    env[@"TERM"] = @"dumb";

    // 动态库：clang / ld64 都是自带的 dylib，必须能查到
    NSMutableArray<NSString *> *libs = [NSMutableArray array];
    NSMutableArray *libCands = [NSMutableArray arrayWithArray:@[self.libDir,
                          [root stringByAppendingPathComponent:@"theos-root/usr/lib"],
                          [root stringByAppendingPathComponent:@"usr/lib/llvm-16/lib"]]];
    // 组件自带的 dylib（node / python 运行时必需）
    for (NSString *cid in @[@"node", @"python", @"reverse", @"coretools"]) {
        NSString *croot = [root stringByAppendingPathComponent:cid];
        [libCands addObject:[croot stringByAppendingPathComponent:@"usr/lib"]];
        [libCands addObject:[croot stringByAppendingPathComponent:@"lib"]];
    }
    for (NSString *d in libCands) {
        if (!d.length) continue;
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:d isDirectory:&isDir] && isDir && ![libs containsObject:d]) {
            [libs addObject:d];
        }
    }
    // Swift 编译器运行时（macOS 版在 usr/lib/swift/macosx，iOS 原生版在 usr/lib/swift/host）
    for (NSString *rel in @[@"swift-toolchain/usr/lib/swift/host",
                            @"swift-toolchain/usr/lib/swift/iphoneos",
                            @"swift-toolchain/usr/lib/swift/macosx"]) {
        NSString *d = [root stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:d isDirectory:&isDir] && isDir && ![libs containsObject:d]) [libs addObject:d];
    }
    if (libs.count) {
        NSString *joined = [libs componentsJoinedByString:@":"];
        env[@"DYLD_LIBRARY_PATH"] = joined;
        env[@"LD_LIBRARY_PATH"] = joined;
    }

    // .x 预处理要 perl5 模块
    NSString *perl5 = self.perl5Dir;
    BOOL perlIsDir = NO;
    if (perl5.length && [fm fileExistsAtPath:perl5 isDirectory:&perlIsDir] && perlIsDir) {
        env[@"PERL5LIB"] = perl5;
    }

    if (theos.length) env[@"THEOS"] = theos;
    return env;
}

#pragma mark - 解包（App 内 libarchive，不依赖设备命令）

/// iOS 自带 libarchive 的版本不一致：zstd 滤镜在旧系统上可能没有这个符号。
/// 用 dlsym 判断，避免链接期直接依赖（缺失时解压 zst 会给出明确错误）。
static void SPSupportZstdFilter(struct archive *reader) {
    typedef int (*SPZstdFn)(struct archive *);
    SPZstdFn fn = (SPZstdFn)dlsym(RTLD_DEFAULT, "archive_read_support_filter_zstd");
    if (fn) fn(reader);
}

/// 压缩包内的相对路径：去掉空段与 "."，拒绝绝对路径与越界 ".."。
static BOOL SPSafeArchivePath(const char *raw, NSString **outRelative) {
    if (!raw) return NO;
    NSString *name = [NSString stringWithUTF8String:raw];
    if (!name.length) return NO;
    name = [name stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    if ([name hasPrefix:@"/"]) return NO;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *part in [name componentsSeparatedByString:@"/"]) {
        if (!part.length || [part isEqualToString:@"."]) continue;
        if ([part isEqualToString:@".."]) return NO;
        [parts addObject:part];
    }
    if (!parts.count) return NO;
    if (outRelative) *outRelative = [parts componentsJoinedByString:@"/"];
    return YES;
}

static BOOL SPWriteAllBytes(int fd, const void *bytes, size_t length) {
    const uint8_t *cursor = (const uint8_t *)bytes;
    while (length > 0) {
        ssize_t n = write(fd, cursor, length);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        cursor += (size_t)n;
        length -= (size_t)n;
    }
    return YES;
}

/// 链接目标必须仍在目标目录内（允许 ../，但解析后不能跑出 destination）。
static BOOL SPLinkStaysInside(NSString *destination, NSString *target, NSString *linkTarget) {
    if (!linkTarget.length || [linkTarget hasPrefix:@"/"]) return NO;
    NSString *root = [destination stringByStandardizingPath];
    NSString *resolved = [[[target stringByDeletingLastPathComponent]
                           stringByAppendingPathComponent:linkTarget] stringByStandardizingPath];
    return [resolved isEqualToString:root] ||
           [resolved hasPrefix:[root stringByAppendingString:@"/"]];
}

- (BOOL)expandDebAtPath:(NSString *)archivePath toPath:(NSString *)destination error:(NSError **)error {
    // .deb 是 ar 包：先取出 data.tar.*，再按普通归档递归解。
    NSString *stage = [NSTemporaryDirectory() stringByAppendingPathComponent:
                       [@"WorkbenchDeb-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSError *stageError = nil;
    if (!TMCExtractArchive([NSURL fileURLWithPath:archivePath], [NSURL fileURLWithPath:stage],
                           nil, nil, nil, &stageError)) {
        if (error) *error = stageError ?: SPError(SPErrorCodeIO, @"无法读取 deb 包");
        return NO;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *payload = nil;
    for (NSString *name in [fm contentsOfDirectoryAtPath:stage error:NULL] ?: @[]) {
        if ([name hasPrefix:@"data.tar"]) { payload = name; break; }
    }
    if (!payload.length) {
        [fm removeItemAtPath:stage error:NULL];
        if (error) *error = SPError(SPErrorCodeIO, @"deb 包缺少 data.tar");
        return NO;
    }
    BOOL ok = [self expandArchiveAtPath:[stage stringByAppendingPathComponent:payload]
                                 toPath:destination error:error];
    [fm removeItemAtPath:stage error:NULL];
    return ok;
}

- (BOOL)expandArchiveAtPath:(NSString *)archivePath
                     toPath:(NSString *)destination
                      error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:archivePath]) {
        if (error) *error = SPError(SPErrorCodeIO, @"压缩包不存在");
        return NO;
    }
    if ([archivePath.pathExtension.lowercaseString isEqualToString:@"deb"]) {
        return [self expandDebAtPath:archivePath toPath:destination error:error];
    }
    NSError *dirError = nil;
    if (![fm createDirectoryAtPath:destination withIntermediateDirectories:YES
                        attributes:nil error:&dirError]) {
        if (error) *error = dirError ?: SPError(SPErrorCodeIO, @"无法创建解包目录");
        return NO;
    }

    struct archive *reader = archive_read_new();
    // 只启用进程内滤镜：绝不让 libarchive 回退到外部程序（设备上没有 tar/zstd）。
    archive_read_support_filter_none(reader);
    archive_read_support_filter_gzip(reader);
    archive_read_support_filter_bzip2(reader);
    archive_read_support_filter_xz(reader);
    archive_read_support_filter_lzma(reader);
    archive_read_support_filter_compress(reader);
    SPSupportZstdFilter(reader);
    archive_read_support_format_tar(reader);
    archive_read_support_format_zip(reader);
    archive_read_support_format_7zip(reader);
    archive_read_support_format_rar(reader);
    archive_read_support_format_rar5(reader);
    archive_read_support_format_cpio(reader);
    archive_read_support_format_xar(reader);

    if (archive_read_open_filename(reader, archivePath.fileSystemRepresentation, 65536) != ARCHIVE_OK) {
        NSString *message = [NSString stringWithUTF8String:
                             archive_error_string(reader) ?: "无法识别的压缩格式"];
        archive_read_free(reader);
        if (error) *error = SPError(SPErrorCodeIO, message ?: @"无法识别的压缩格式");
        return NO;
    }

    struct archive_entry *entry = NULL;
    int status = ARCHIVE_OK;
    NSUInteger count = 0;
    NSString *failure = nil;
    while ((status = archive_read_next_header(reader, &entry)) == ARCHIVE_OK) {
        @autoreleasepool {
            if (++count > 200000) { failure = @"压缩包条目过多"; break; }
            NSString *relative = nil;
            if (!SPSafeArchivePath(archive_entry_pathname(entry), &relative)) continue; // 跳过越界/无效项
            NSString *target = [destination stringByAppendingPathComponent:relative];
            mode_t type = archive_entry_filetype(entry);

            if (type == AE_IFDIR) {
                [fm createDirectoryAtPath:target withIntermediateDirectories:YES attributes:nil error:NULL];
                continue;
            }
            if (type == AE_IFLNK) {
                NSString *linkTarget = archive_entry_symlink(entry)
                    ? [NSString stringWithUTF8String:archive_entry_symlink(entry)] : nil;
                if (!SPLinkStaysInside(destination, target, linkTarget)) continue;
                [fm createDirectoryAtPath:target.stringByDeletingLastPathComponent
                              withIntermediateDirectories:YES attributes:nil error:NULL];
                [fm removeItemAtPath:target error:NULL];
                symlink(linkTarget.fileSystemRepresentation, target.fileSystemRepresentation);
                continue;
            }
            if (type == AE_IFREG && archive_entry_hardlink(entry)) {
                // 硬链接记录的是**相对归档根**的路径，不是相对当前目录。
                NSString *hardTarget = [NSString stringWithUTF8String:archive_entry_hardlink(entry)];
                if (!hardTarget.length || [hardTarget hasPrefix:@"/"]) continue;
                NSString *root = [destination stringByStandardizingPath];
                NSString *source = [[destination stringByAppendingPathComponent:hardTarget]
                                    stringByStandardizingPath];
                if (![source hasPrefix:[root stringByAppendingString:@"/"]]) continue;
                [fm createDirectoryAtPath:target.stringByDeletingLastPathComponent
                              withIntermediateDirectories:YES attributes:nil error:NULL];
                [fm removeItemAtPath:target error:NULL];
                link(source.fileSystemRepresentation, target.fileSystemRepresentation);
                continue;
            }
            if (type != AE_IFREG) continue; // 设备节点 / 套接字等一律忽略

            [fm createDirectoryAtPath:target.stringByDeletingLastPathComponent
                          withIntermediateDirectories:YES attributes:nil error:NULL];
            [fm removeItemAtPath:target error:NULL];
            int fd = open(target.fileSystemRepresentation,
                          O_CREAT | O_WRONLY | O_TRUNC | O_NOFOLLOW, 0644);
            if (fd < 0) { failure = [NSString stringWithFormat:@"无法写入 %@（%s）", relative, strerror(errno)]; break; }
            la_int64_t declared = archive_entry_size(entry);
            char buffer[65536];
            la_ssize_t length = 0;
            long long written = 0;
            BOOL writeOK = YES;
            while ((length = archive_read_data(reader, buffer, sizeof(buffer))) > 0) {
                if (!SPWriteAllBytes(fd, buffer, (size_t)length)) { writeOK = NO; break; }
                written += length;
            }
            if (length < 0) writeOK = NO;
            close(fd);
            if (!writeOK) { failure = [NSString stringWithFormat:@"解压写入失败：%@", relative]; break; }
            // **大小校验**：空间不足/IO 错误时 write 可能只写了一半却不报错，
            // 出来的是「长度对不上的半个二进制」—— 文件在、执行位在，
            // 一 spawn 就是 errno 85（EBADEXEC），排查时完全看不出是解包造成的。
            if (declared >= 0 && written != (long long)declared) {
                failure = [NSString stringWithFormat:@"解压不完整：%@（应为 %lld 字节，实际 %lld）",
                           relative, (long long)declared, written];
                break;
            }
            mode_t perm = archive_entry_perm(entry) & 0777;
            if (!perm) perm = 0644;
            if (perm & 0111) perm |= 0755;
            chmod(target.fileSystemRepresentation, perm);
        }
    }
    if (!failure && status != ARCHIVE_EOF) {
        failure = [NSString stringWithUTF8String:archive_error_string(reader) ?: "压缩包损坏"];
    }
    archive_read_free(reader);
    if (failure.length) {
        SPLog(@"[!] 解包失败：%@（%@）", failure, archivePath.lastPathComponent);
        if (error) *error = SPError(SPErrorCodeIO, failure);
        return NO;
    }
    return YES;
}

#pragma mark - 可执行性 / 补签

/// 直接 spawn 一个可执行文件并等它结束。
///
/// **不能经过 shell**：这条链路本身就是「shell 跑不起来」时才用的，
/// 再套一层 sh 等于把问题原样带回来。
/// 返回退出码（128+信号 / -1 启动失败），output 收集 stdout+stderr（最多 8KB）。
static int SPSpawnWait(NSString *exe, NSArray<NSString *> *args, NSTimeInterval timeout, NSString **output) {
    if (!exe.length) return -1;
    int pfd[2] = {-1, -1};
    if (pipe(pfd) != 0) return -1;
    fcntl(pfd[0], F_SETFL, O_NONBLOCK);

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, pfd[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, pfd[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&fa, pfd[0]);
    posix_spawn_file_actions_addclose(&fa, pfd[1]);

    char **argv = calloc(args.count + 2, sizeof(char *));
    const char *name = exe.lastPathComponent.UTF8String ?: "tool";
    argv[0] = strdup(name);
    for (NSUInteger i = 0; i < args.count; i++) {
        const char *a = [args[i] isKindOfClass:NSString.class] ? [(NSString *)args[i] UTF8String] : "";
        argv[i + 1] = strdup(a ? a : "");
    }
    argv[args.count + 1] = NULL;

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&attr, 0);

    pid_t pid = -1;
    int rc = posix_spawn(&pid, exe.fileSystemRepresentation, &fa, &attr, argv, environ);
    for (NSUInteger i = 0; i <= args.count; i++) free(argv[i]);
    free(argv);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&fa);
    close(pfd[1]);

    if (rc != 0) {
        close(pfd[0]);
        if (output) *output = [NSString stringWithFormat:@"posix_spawn 失败 rc=%d (%s)", rc, strerror(rc)];
        return -1;
    }

    NSMutableData *buf = [NSMutableData data];
    int status = 0;
    BOOL exited = NO, eof = NO;
    NSTimeInterval deadline = [NSDate timeIntervalSinceReferenceDate] + MAX(1.0, timeout);
    while (!(exited && eof)) {
        char chunk[1024];
        ssize_t n = read(pfd[0], chunk, sizeof(chunk));
        if (n > 0) {
            if (buf.length < 8192) [buf appendBytes:chunk length:(NSUInteger)n];
            continue;
        }
        if (n == 0) eof = YES;
        if (!exited) {
            pid_t w = waitpid(pid, &status, WNOHANG);
            if (w == pid) exited = YES;
        }
        if ([NSDate timeIntervalSinceReferenceDate] > deadline) {
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
            exited = YES;
            eof = YES;
        }
        if (!(exited && eof)) usleep(20000);
    }
    close(pfd[0]);
    if (output) *output = [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding] ?: @"";
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}

/// 路径是否位于 App bundle 内。bundle 在运行期只读：
/// 往里 chmod / 补签 / 复制 SDK 都会静默失败，必须先判断再动手。
static BOOL SPIsInAppBundle(NSString *path) {
    NSString *bundle = [NSBundle mainBundle].bundlePath;
    return bundle.length && path.length && [path hasPrefix:bundle];
}

/// 读文件头判断是不是 Mach-O（thin 32/64 与 fat/fat64 都算）。
static BOOL SPMachOMagic(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    unsigned char m[4] = {0};
    ssize_t n = read(fd, m, 4);
    close(fd);
    if (n != 4) return NO;
    static const unsigned char magics[][4] = {
        {0xCF, 0xFA, 0xED, 0xFE}, {0xFE, 0xED, 0xFA, 0xCF},
        {0xCE, 0xFA, 0xED, 0xFE}, {0xFE, 0xED, 0xFA, 0xCE},
        {0xCA, 0xFE, 0xBA, 0xBE}, {0xBE, 0xBA, 0xFE, 0xCA},
        {0xCA, 0xFE, 0xBA, 0xBF},
    };
    for (size_t i = 0; i < sizeof(magics) / sizeof(magics[0]); i++) {
        if (memcmp(m, magics[i], 4) == 0) return YES;
    }
    return NO;
}

- (double)freeSpaceGB {
    NSDictionary *a = [NSFileManager.defaultManager attributesOfFileSystemForPath:self.writableRoot error:NULL];
    NSNumber *free = a[NSFileSystemFreeSize];
    return free ? free.doubleValue / 1073741824.0 : -1;
}

/// 可用于补签的 ldid：**优先 App 包内 bin/ldid**。
///
/// 包内那份是 TrollStore 安装时随 bundle 一起签名/补签的，一定能执行；
/// 工具链里解出来的 ldid 自身可能就是「跑不起来的那个」。
- (nullable NSString *)resigningLdidInRoot:(NSString *)root {
    NSArray *cands = @[[[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"bin/ldid"],
                       [root stringByAppendingPathComponent:@"helpers/ldid"],
                       [root stringByAppendingPathComponent:@"theos-root/usr/bin/ldid"],
                       [root stringByAppendingPathComponent:@"usr/bin/ldid"],
                       [root stringByAppendingPathComponent:@"bin/ldid"]];
    for (NSString *p in cands) {
        if ([[NSFileManager defaultManager] isExecutableFileAtPath:p]) return p;
    }
    return nil;
}

/// 给工具链里所有 Mach-O 补 ad-hoc 签名。
/// 返回成功数量；ldid 自己跑不起来时返回 -1（调用方据此提示「需要重新安装」）。
- (NSInteger)resignToolchainAtRoot:(NSString *)root progress:(SPInstallProgress)progress {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *ldid = [self resigningLdidInRoot:root];
    if (!ldid) {
        SPLog(@"[!] 补签跳过：找不到可执行的 ldid（包内 bin/ldid 与工具链里都没有）");
        return -1;
    }
    NSString *probe = nil;
    int prc = SPSpawnWait(ldid, @[@"-v"], 5, &probe);
    if (prc != 0) {
        NSString *detail = probe.length > 200 ? [probe substringToIndex:200] : (probe ?: @"");
        SPLog(@"[!] 补签跳过：ldid 不能执行（rc=%d）%@", prc, detail);
        return -1;
    }

    NSArray *dirs = @[@"helpers", @"bin", @"theos-root/usr/bin", @"theos-full/bin",
                      @"ollvm/bin", @"bin-lld", @"reverse/bin", @"swift-toolchain/usr/bin",
                      @"ios-tools/usr/bin", @"usr/bin"];
    NSMutableArray<NSString *> *files = [NSMutableArray array];
    for (NSString *rel in dirs) {
        NSString *dir = [root stringByAppendingPathComponent:rel];
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
            NSString *p = [dir stringByAppendingPathComponent:name];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:p isDirectory:&isDir] || isDir) continue;
            if (!SPMachOMagic(p)) continue;
            [files addObject:p];
        }
    }

    // 先签 shell 与 ldid，再签其余：中途被打断时至少能起子进程。
    NSMutableArray<NSString *> *ordered = [NSMutableArray array];
    for (NSString *p in @[[root stringByAppendingPathComponent:@"helpers/bash"], ldid]) {
        if ([files containsObject:p]) [ordered addObject:p];
    }
    for (NSString *p in files) if (![ordered containsObject:p]) [ordered addObject:p];

    NSInteger ok = 0;
    NSUInteger total = ordered.count;
    for (NSUInteger i = 0; i < total; i++) {
        NSString *p = ordered[i];
        int rc = SPSpawnWait(ldid, @[@"-S", p], 30, NULL);
        if (rc != 0) rc = SPSpawnWait(ldid, @[@"-s", p], 30, NULL);
        if (rc == 0) ok++;
        if (progress && (i % 25 == 0 || i + 1 == total)) {
            progress(0.97, [NSString stringWithFormat:@"修复工具链签名 %lu/%lu",
                             (unsigned long)(i + 1), (unsigned long)total]);
        }
    }
    SPLog(@"工具链补签：%ld/%lu 个 Mach-O", (long)ok, (unsigned long)total);
    return ok;
}

- (NSDictionary *)probeExecutable:(NSString *)path
                        arguments:(NSArray<NSString *> *)args
                          timeout:(NSTimeInterval)timeout {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"path"] = path ?: @"";
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!path.length || ![fm fileExistsAtPath:path]) {
        d[@"rc"] = @(-2);
        d[@"exec"] = @NO;
        d[@"output"] = @"文件不存在";
        return d;
    }
    d[@"exec"] = @([fm isExecutableFileAtPath:path]);
    NSString *out = nil;
    int rc = SPSpawnWait(path, args ?: @[], timeout > 0 ? timeout : 10, &out);
    d[@"rc"] = @(rc);
    d[@"output"] = out ?: @"";
    return d;
}

- (NSArray<NSString *> *)machOFilesUnderPath:(NSString *)dir depth:(NSInteger)depth {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    if (depth > 8 || out.count > 5000) return out;
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) return out;
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
        NSString *p = [dir stringByAppendingPathComponent:name];
        BOOL d = NO;
        if (![fm fileExistsAtPath:p isDirectory:&d]) continue;
        if (d) [out addObjectsFromArray:[self machOFilesUnderPath:p depth:depth + 1]];
        else if (SPMachOMagic(p)) [out addObject:p];
    }
    return out;
}

/// 给任意目录下的 Mach-O 补签（组件下载后用，递归）。
/// 返回成功数量；-1 表示没有可执行的 ldid。
- (NSInteger)resignMachOsUnderPath:(NSString *)dir progress:(SPInstallProgress)progress {
    NSString *ldid = [self resigningLdidInRoot:self.installRoot];
    if (!ldid) {
        SPLog(@"[!] 组件补签跳过：找不到可执行的 ldid");
        return -1;
    }
    NSArray<NSString *> *files = [self machOFilesUnderPath:dir depth:0];
    NSInteger ok = 0;
    for (NSUInteger i = 0; i < files.count; i++) {
        int rc = SPSpawnWait(ldid, @[@"-S", files[i]], 30, NULL);
        if (rc != 0) rc = SPSpawnWait(ldid, @[@"-s", files[i]], 30, NULL);
        if (rc == 0) ok++;
        if (progress && (i % 25 == 0 || i + 1 == files.count)) {
            progress(0.95, [NSString stringWithFormat:@"补签组件 %lu/%lu",
                            (unsigned long)(i + 1), (unsigned long)files.count]);
        }
    }
    SPLog(@"组件补签：%ld/%lu 个 Mach-O（%@）", (long)ok, (unsigned long)files.count, dir.lastPathComponent);
    return ok;
}

/// 真跑一次 shell，确认解出来的二进制能执行（比看文件大小可靠）。
/// 失败时把每个候选的退出码写进日志 —— EBADEXEC(85) 就是签名/截断问题。
- (BOOL)shellRunsAtRoot:(NSString *)root {
    NSArray *cands = @[[root stringByAppendingPathComponent:@"helpers/bash"],
                       [root stringByAppendingPathComponent:@"helpers/sh"],
                       [root stringByAppendingPathComponent:@"usr/bin/bash"],
                       [root stringByAppendingPathComponent:@"bin/bash"]];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *errors = [NSMutableArray array];
    for (NSString *sh in cands) {
        if (![fm isExecutableFileAtPath:sh]) continue;
        NSDictionary *attr = [fm attributesOfItemAtPath:sh error:NULL];
        NSString *out = nil;
        int rc = SPSpawnWait(sh, @[@"-c", @"printf WBOK"], 8, &out);
        if (rc == 0) {
            self.lastShellError = nil;
            return YES;
        }
        NSString *line = [out componentsSeparatedByString:@"\n"].firstObject ?: @"";
        NSString *one = [NSString stringWithFormat:@"%@ rc=%d", sh.lastPathComponent, rc];
        if (line.length) one = [one stringByAppendingFormat:@"（%@）", line];
        [errors addObject:one];
        SPLog(@"[!] shell 不能执行：%@（rc=%d，%lld 字节）%@", sh, rc,
              (long long)[attr[NSFileSize] longLongValue],
              out.length > 160 ? [out substringToIndex:160] : (out ?: @""));
    }
    self.lastShellError = errors.count ? [errors componentsJoinedByString:@"；"]
                                       : @"找不到可执行的 shell（helpers/bash 缺失）";
    return NO;
}

/// 启动时的轻量自修复：确认工具链里的 shell 能执行，不能就用包内 ldid 补签一次。
/// （老版本装好的工具链不会重新展开，所以单独走这一步，否则用户升级后仍然是坏的。）
- (void)ensureExecutableWithCompletion:(void (^)(BOOL ok, NSString *detail))completion {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        NSString *detail = @"";
        BOOL installed = self.isInstalled;
        BOOL ok = installed && [self shellRunsAtRoot:self.installRoot];
        // 包内工具链在 App bundle 里，运行期不可写（签名也只认安装时那一份），
        // 这里不要尝试补签，避免刷一堆 EACCES 日志。
        BOOL inBundle = [self.installRoot hasPrefix:[NSBundle mainBundle].bundlePath];
        if (installed && !ok && inBundle) {
            SPLog(@"[!] 包内工具链 shell 不能执行（bundle 运行期只读，无法补签）：设备可能拒绝执行");
            detail = @"包内二进制不能执行：请重新安装 App（TrollStore 会给整个 bundle 签名）";
        } else if (installed && !ok) {
            SPLog(@"[!] 工具链 shell 不能执行，尝试用包内 ldid 补签…");
            NSInteger n = [self resignToolchainAtRoot:self.installRoot progress:nil];
            ok = [self shellRunsAtRoot:self.installRoot];
            detail = n < 0 ? @"找不到可执行的 ldid" :
                     (ok ? [NSString stringWithFormat:@"已补签 %ld 个二进制", (long)n]
                         : @"补签后仍不能执行，请在工具链页重新展开");
            SPLog(@"[!] 启动自修复：%@", detail);
        }
        [[NSUserDefaults standardUserDefaults] setBool:ok forKey:@"Workbench.toolchainShellOK"];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok, detail);
        });
    });
}

- (unsigned long long)sizeOfDirectory:(NSString *)dir depth:(NSInteger)depth {
    if (depth > 8) return 0;
    NSFileManager *fm = NSFileManager.defaultManager;
    unsigned long long total = 0;
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
        NSString *p = [dir stringByAppendingPathComponent:name];
        NSDictionary *attr = [fm attributesOfItemAtPath:p error:NULL];
        if (!attr) continue;   // 符号链接/坏链
        if ([attr[NSFileType] isEqual:NSFileTypeDirectory]) {
            total += [self sizeOfDirectory:p depth:depth + 1];
        } else {
            total += [attr[NSFileSize] unsignedLongLongValue];
        }
    }
    return total;
}

/// Documents 里「旧的解包副本」占多少字节。包内已经是目录时这份副本完全没用了。
/// （带 .installed 的子目录是下载的组件，不算在内。）
/// 旧解包副本的体积缓存（每次刷新工具链页都递归扫 3 万多个文件太浪费）。
static NSNumber *gLegacyBytesCache;
static NSTimeInterval gLegacyBytesAt;

- (unsigned long long)legacyExtractionBytes {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (gLegacyBytesCache && (now - gLegacyBytesAt) < 30) return gLegacyBytesCache.unsignedLongLongValue;

    NSFileManager *fm = NSFileManager.defaultManager;
    // 只有「正在用包内工具链」时，Documents 里那份才是纯浪费。
    if ([self.installRoot isEqualToString:self.writableRoot]) return 0;
    NSString *docs = self.writableRoot;
    if (![fm fileExistsAtPath:docs]) return 0;
    unsigned long long total = 0;
    for (NSString *name in [fm contentsOfDirectoryAtPath:docs error:NULL] ?: @[]) {
        if ([name hasPrefix:@"."]) continue;
        // theos-runtime 是「可写 THEOS 覆盖层」：里面有 makefiles 软链，也可能有
        // 用户下载的 SDK（theos-runtime/sdks）。它不是旧解包副本，删了构建就废。
        if ([name isEqualToString:@"theos-runtime"]) continue;
        NSString *p = [docs stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:[p stringByAppendingPathComponent:@".installed"]]) continue;
        total += [self sizeOfDirectory:p depth:0];
    }
    gLegacyBytesCache = @(total);
    gLegacyBytesAt = now;
    return total;
}

/// 删除旧的解包副本（只删非组件的顶层目录；组件与用户导入的运行时保留）。
- (BOOL)removeLegacyExtraction {
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([self.installRoot isEqualToString:self.writableRoot]) return NO;
    BOOL isDir = NO;
    NSString *bundled = self.bundledRoot;
    if (!bundled.length || ![fm fileExistsAtPath:bundled isDirectory:&isDir] || !isDir) return NO;
    NSString *docs = self.writableRoot;
    NSInteger removed = 0;
    for (NSString *name in [fm contentsOfDirectoryAtPath:docs error:NULL] ?: @[]) {
        if ([name hasPrefix:@"."]) continue;
        if ([name isEqualToString:@"theos-runtime"]) continue;   // 可写 THEOS 覆盖层，不能用
        NSString *p = [docs stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:[p stringByAppendingPathComponent:@".installed"]]) continue;
        if ([fm removeItemAtPath:p error:NULL]) removed++;
    }
    [fm removeItemAtPath:[docs stringByAppendingPathComponent:@".installed"] error:NULL];
    gLegacyBytesCache = nil;          // 清完立刻让下次重新统计
    SPLog(@"已清理旧解包副本：%ld 项（%@）", (long)removed, docs);
    return removed > 0;
}

#pragma mark - 诊断

/// 工具链页用的诊断快照（主线程安全，只读文件系统）。
- (NSDictionary *)diagnostics {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = self.installRoot ?: @"";
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"root"] = root;
    // 工具链来源：bundle（随 App 安装签名，能执行）/ documents（解包出来的，ad-hoc 常被拒）
    d[@"rootKind"] = [root hasPrefix:[NSBundle mainBundle].bundlePath] ? @"bundle" : @"documents";
    d[@"writableRoot"] = self.writableRoot ?: @"";
    d[@"installed"] = @(self.isInstalled);
    // 包内目录版工具链在第一次「安装」之前就已经可用（随 App 安装），
    // installedVersion 还是空的时候直接显示包内指纹，避免界面出现「版本 —」。
    NSString *shownVersion = self.installedVersion ?: @"";
    if (!shownVersion.length && [d[@"rootKind"] isEqualToString:@"bundle"]) {
        shownVersion = self.bundledVersion ?: @"";
    }
    d[@"version"] = shownVersion;
    d[@"bundledVersion"] = self.bundledVersion ?: @"";
    d[@"freeGB"] = @([self freeSpaceGB]);
    d[@"ldid"] = [self resigningLdidInRoot:root] ?: @"";

    NSArray *tools = @[@"helpers/bash", @"bin/ldid", @"helpers/ldid", @"ollvm/bin/clang",
                       @"theos-root/usr/bin/ldid", @"theos-root/usr/bin/make",
                       @"helpers/perl", @"theos-root/usr/bin/perl", @"theos-full/bin/logos.pl",
                       @"reverse/bin/mt-macho"];
    NSMutableArray *rows = [NSMutableArray array];
    for (NSString *rel in tools) {
        NSString *p = [root stringByAppendingPathComponent:rel];
        BOOL exists = [fm fileExistsAtPath:p];
        NSDictionary *attr = exists ? [fm attributesOfItemAtPath:p error:NULL] : nil;
        [rows addObject:@{@"path": rel,
                          @"exists": @(exists),
                          @"exec": @(exists && [fm isExecutableFileAtPath:p]),
                          @"size": attr[NSFileSize] ?: @0}];
    }
    d[@"tools"] = rows;
    d[@"shellOK"] = @([self shellRunsAtRoot:root]);
    d[@"legacyBytes"] = @([self legacyExtractionBytes]);
    d[@"shellError"] = self.lastShellError ?: @"";

    // SDK：同时报告目录和真正的版本号（Studio 的「编译 SDK」就用这份）。
    NSMutableArray *sdks = [NSMutableArray array];
    for (NSString *rel in @[@"theos-full/sdks", @"sdks", @"theos/sdks", @"theos-root/theos/sdks"]) {
        NSString *dir = [root stringByAppendingPathComponent:rel];
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
            if (![name hasPrefix:@"iPhoneOS"] || ![name hasSuffix:@".sdk"]) continue;
            BOOL good = [fm fileExistsAtPath:[[dir stringByAppendingPathComponent:name]
                        stringByAppendingPathComponent:@"SDKSettings.json"]]
                     || [fm fileExistsAtPath:[[dir stringByAppendingPathComponent:name]
                        stringByAppendingPathComponent:@"SDKSettings.plist"]];
            [sdks addObject:@{@"name": name, @"dir": rel, @"complete": @(good)}];
        }
    }
    d[@"sdks"] = sdks;
    return d;
}

#pragma mark - 状态

- (NSString *)installedVersion {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kInstalledVersionKey];
}

/// 包内 manifest 的 builtAt 作为版本号
- (nullable NSString *)bundledVersion {
    // 打包时在 App 包根目录写了 Toolchain.version（tar.gz 里的 manifest 读不出来），
    // 有它才能识别「换了新工具链」并自动重装。
    NSString *vf = [[NSBundle mainBundle] pathForResource:@"Toolchain" ofType:@"version"];
    if (vf) {
        NSString *s = [[NSString stringWithContentsOfFile:vf encoding:NSUTF8StringEncoding error:NULL]
                       stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (s.length) return s;
    }
    NSString *manifest = [self.bundledRoot stringByAppendingPathComponent:@"manifest.json"];
    NSData *d = [NSData dataWithContentsOfFile:manifest];
    if (!d) return nil;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    return [j isKindOfClass:NSDictionary.class] ? j[@"builtAt"] : nil;
}

- (BOOL)isInstalled {
    NSFileManager *fm = NSFileManager.defaultManager;

    // 包内运行时不需要 .installed 标记：
    // 它随 App 一起装好，判定标准就是「关键文件在不在」。
    // 只有 Documents 里的导入运行时才需要标记。
    BOOL usingBundled = [self.installRoot isEqualToString:self.bundledRoot ?: @""];
    if (!usingBundled) {
        NSString *stamp = [self.installRoot stringByAppendingPathComponent:@".installed"];
        if (![fm fileExistsAtPath:stamp]) return NO;
    }

    // 至少要有 ld64 或 clang，且 Theos makefiles 在。
    //
    // **不用 isExecutableFileAtPath**：它内部是 access(X_OK)，
    // 对 App 包内文件的判定在不同 iOS 版本 / 安装方式下不一致，
    // 实测出现过「文件明明在（010755）却返回 NO」，
    // 导致 isInstalled 为假 → 整个工具链被判定为未安装 → 报「找不到 SDK」。
    // 这里只判「存在且是常规文件」，是否可执行交给实际运行时报错。
    // 前端已换成 clang 23（ollvm/bin），链接器是 bin-lld 的 ld64 shim；
    // 不再检查已删除的 clang-16，否则会把「已安装」误判成未安装。
    BOOL hasCompiler = NO;
    NSArray *compilerPaths = @[[self.installRoot stringByAppendingPathComponent:@"ollvm/bin/clang"],
                               [self.installRoot stringByAppendingPathComponent:@"bin-lld/ld64"],
                               [self.installRoot stringByAppendingPathComponent:@"swift-toolchain/usr/bin/swiftc"]];
    for (NSString *p in compilerPaths) {
        BOOL isDir = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:p isDirectory:&isDir] && !isDir) { hasCompiler = YES; break; }
    }
    for (NSString *d in hasCompiler ? @[] : @[self.binDir, self.baseBinDir]) {
        for (NSString *b in @[@"ld64", @"clang"]) {
            NSString *p = [d stringByAppendingPathComponent:b];
            BOOL isDir = NO;
            if ([fm fileExistsAtPath:p isDirectory:&isDir] && !isDir) { hasCompiler = YES; break; }
        }
        if (hasCompiler) break;
    }
    BOOL hasTheos = [fm fileExistsAtPath:[self.theosPath stringByAppendingPathComponent:@"makefiles/common.mk"]];
    return hasCompiler && hasTheos;
}

- (BOOL)installing { return _installing; }

#pragma mark - 安装

- (void)installWithProgress:(SPInstallProgress)progress completion:(SPInstallCompletion)completion {
    SPInstallCompletion done = ^(BOOL ok, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(ok, err); });
    };

    if (!self.hasBundledToolchain) {
        NSError *e = SPError(SPErrorCodeMissingToolchain,
            @"这个安装包里没有内置工具链（CI 构建时未合并）。请把 Toolchain.zip 放到 App 里，或用「设置 → 工具链 → 从文件导入」。");
        done(NO, e);
        return;
    }
    NSString *want = [self bundledVersion];
    // 包内是 Toolchain.tar.gz 时 bundledVersion 读不到 manifest（返回 nil），
    // 以前这里会因为 want 为空而**每次都重新解压 550MB**（点一次安装等好几分钟）。
    // 只要已经装好（.installed + 关键文件齐），就不再重复展开。
    if (self.isInstalled && (want.length ? [want isEqualToString:self.installedVersion] : YES)) {
        done(YES, nil);
        return;
    }

    self.installing = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.queue, ^{
        __strong typeof(weakSelf) self = weakSelf; if (!self) return;
        NSError *err = [self expandWithProgress:progress];
        self.installing = NO;
        if (!err) {
            [[NSUserDefaults standardUserDefaults] setObject:want ?: @"1" forKey:kInstalledVersionKey];
        }
        done(err == nil, err);
    });
}

- (void)reinstallWithProgress:(SPInstallProgress)progress completion:(SPInstallCompletion)completion {
    [self uninstall];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kInstalledVersionKey];
    [self installWithProgress:progress completion:completion];
}

/// 真正的解包：逐文件复制 + 恢复可执行位 + 建符号链接
- (nullable NSError *)expandWithProgress:(SPInstallProgress)progress {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *src = self.bundledRoot;
    NSString *dst = self.installRoot;

    BOOL srcIsDirectory = NO;
    BOOL srcIsArchive = [fm fileExistsAtPath:src isDirectory:&srcIsDirectory] && !srcIsDirectory;

    // 包内运行时是「直接使用」的（installRoot == bundledRoot）。
    // 这里如果继续走「先删 dst 再从 src 复制」，就会把包里的工具链删掉。
    if (src.length && [src isEqualToString:dst]) {
        SPLog(@"工具链已内置于 App 包，无需展开");
        return nil;
    }

    NSError *err = nil;
    [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent]
  withIntermediateDirectories:YES attributes:nil error:&err];
    if (err) return err;

    // **空间预检必须在删除旧工具链之前**：解包要 1.2GB 以上，空间不够时写到
    // 一半会失败/截断，而旧目录已经被删掉，用户就从「能跑」变成「全废」。
    double freeGB = [self freeSpaceGB];
    if (freeGB >= 0 && freeGB < 1.2) {
        return SPError(SPErrorCodeIO, [NSString stringWithFormat:
            @"可用空间只有 %.1f GB，展开工具链至少需要 1.2 GB。请先清理空间再重试（未改动现有工具链）。",
            freeGB]);
    }
    [fm removeItemAtPath:dst error:NULL];
    if (![fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:&err]) return err;

    // 包内运行时是压缩包时，用 App 内 libarchive 展开（设备上没有 tar/zstd）。
    if (srcIsArchive) {
        if (progress) progress(0.03, @"解包工具链…");
        NSError *expandError = nil;
        if (![self expandArchiveAtPath:src toPath:dst error:&expandError]) {
            [fm removeItemAtPath:dst error:NULL];
            return expandError ?: SPError(SPErrorCodeIO, @"解包工具链失败");
        }
    }

    // 统计文件总数用于进度
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    NSString *rel;
    if (!srcIsArchive) {
        NSDirectoryEnumerator *e = [fm enumeratorAtPath:src];
        while ((rel = [e nextObject])) [entries addObject:rel];
    }
    NSUInteger total = MAX(entries.count, 1);
    NSUInteger idx = 0;
    NSUInteger failedCopies = 0;
    NSError *firstCopyError = nil;

    for (rel in entries) {
        @autoreleasepool {
            NSString *from = [src stringByAppendingPathComponent:rel];
            NSString *to = [dst stringByAppendingPathComponent:rel];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:from isDirectory:&isDir]) continue;

            // 跳过 SDK（不内置）
            if ([rel hasPrefix:@"theos/sdks"]) continue;

            if (isDir) {
                [fm createDirectoryAtPath:to withIntermediateDirectories:YES attributes:nil error:NULL];
            } else {
                [fm createDirectoryAtPath:[to stringByDeletingLastPathComponent]
              withIntermediateDirectories:YES attributes:nil error:NULL];
                [fm removeItemAtPath:to error:NULL];

                // 复制失败**必须**记下来。
                // 之前这里是 copyItemAtPath:error:NULL 且不检查返回值，
                // 结果是「工具链缺文件但装上了标记」。用户看到「已就绪」，
                // 一编译就失败 —— 这类问题极难自查。
                NSError *copyErr = nil;
                if (![fm copyItemAtPath:from toPath:to error:&copyErr]) {
                    failedCopies++;
                    if (!firstCopyError) firstCopyError = copyErr;
                    SPLog(@"[!] 复制失败 %@：%@", rel, copyErr.localizedDescription);
                    if (failedCopies >= 20) {
                        SPLog(@"[!] 复制失败超过 20 个，中止展开");
                        return SPError(SPErrorCodeIO,
                            [NSString stringWithFormat:@"展开工具链失败（已有 %lu 个文件复制失败）：%@",
                             (unsigned long)failedCopies, firstCopyError.localizedDescription]);
                    }
                    continue;
                }
                NSDictionary *attrs = [fm attributesOfItemAtPath:from error:NULL];
                if (attrs) {
                    id perm = attrs[NSFilePosixPermissions];
                    if ([perm isKindOfClass:[NSNumber class]]) {
                        NSMutableDictionary *newAttrs = [NSMutableDictionary dictionary];
                        newAttrs[NSFilePosixPermissions] = (NSNumber *)perm;
                        [fm setAttributes:newAttrs ofItemAtPath:to error:NULL];
                    }
                }
            }
            idx++;
            if (progress && idx % 40 == 0) {
                CGFloat f = (CGFloat)idx / (CGFloat)total;
                progress(f, [NSString stringWithFormat:@"展开工具链 %lu/%lu", (unsigned long)idx, (unsigned long)total]);
            }
        }
        // 让出队列，避免长时间占满
        if (idx % 400 == 0) usleep(1000);
    }

    // 关键：给 bin/ 下所有文件加可执行位
    if (progress) progress(0.96, @"设置执行权限");
    NSArray *bins = [fm contentsOfDirectoryAtPath:self.binDir error:NULL] ?: @[];
    NSUInteger fixed = 0;
    for (NSString *b in bins) {
        NSString *p = [self.binDir stringByAppendingPathComponent:b];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:p isDirectory:&isDir] && !isDir) {
            [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:p error:NULL];
            fixed++;
        }
    }
    // helpers/ 必须可执行：里面是 bash（shell 本体）。
    // 少了执行位，posix_spawn 会拒绝启动，表现为「退出码 -1、耗时 0 秒」。
    NSString *helpers = [self.installRoot stringByAppendingPathComponent:@"helpers"];
    NSArray *helperBins = [fm contentsOfDirectoryAtPath:helpers error:NULL] ?: @[];
    for (NSString *b in helperBins) {
        NSString *p = [helpers stringByAppendingPathComponent:b];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:p isDirectory:&isDir] && !isDir) {
            [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:p error:NULL];
        }
    }
    if (helperBins.count) SPLog(@"helpers 已 chmod 755：%lu 个（含 bash）", (unsigned long)helperBins.count);

    // Theos 自己的脚本（logos.pl / dm.pl …）：解包后是 0644，make 会直接 exec 它们，
    // 缺执行位就是 Permission denied（工具链页会显示「文件在但不可执行」）。
    for (NSString *rel in @[@"theos-full/bin", @"theos-runtime/bin", @"theos/bin"]) {
        NSString *d = [dst stringByAppendingPathComponent:rel];
        for (NSString *b in [fm contentsOfDirectoryAtPath:d error:NULL] ?: @[]) {
            NSString *p = [d stringByAppendingPathComponent:b];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:p isDirectory:&isDir] || isDir) continue;
            if ([fm isExecutableFileAtPath:p]) continue;
            [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:p error:NULL];
        }
    }

    // 逆向工具与 ollvm 里的可执行文件
    for (NSString *d in @[self.reverseBinDir, [self.ollvmRoot stringByAppendingPathComponent:@"bin"]]) {
        for (NSString *b in [fm contentsOfDirectoryAtPath:d error:NULL] ?: @[]) {
            NSString *p = [d stringByAppendingPathComponent:b];
            BOOL isDir = NO;
            if ([fm fileExistsAtPath:p isDirectory:&isDir] && !isDir) {
                [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:p error:NULL];
            }
        }
    }
    SPLog(@"工具链展开完成：bin %lu 个，已 chmod 755，复制失败 %lu 个",
          (unsigned long)fixed, (unsigned long)failedCopies);

    // **补签**：CI 打的 ad-hoc 签名在设备上不一定能 exec（errno 85 EBADEXEC），
    // 表现就是「shell 明明在、posix_spawn 却一直失败」，所有构建与版本探测全废。
    // 用包内 bin/ldid（TrollStore 安装时签过名，一定能跑）给解出来的二进制重签一遍。
    if (progress) progress(0.96, @"修复工具链签名");
    NSInteger resigned = [self resignToolchainAtRoot:dst progress:progress];
    if (resigned < 0) SPLog(@"[!] 工具链补签未执行（ldid 不可用），子进程可能无法启动");
    if (progress) progress(0.985, @"验证 shell 可执行");
    BOOL shellOK = [self shellRunsAtRoot:dst];
    [[NSUserDefaults standardUserDefaults] setBool:shellOK forKey:@"Workbench.toolchainShellOK"];
    if (!shellOK) {
        SPLog(@"[!] 工具链 shell 自检失败：解出来的 bash 仍然不能执行（见上一条的 rc）");
    } else {
        SPLog(@"工具链 shell 自检通过");
    }

    // 写标记前先验收：关键文件不全就不要说装好了。
    // 否则用户看到「已就绪」，编译时才发现缺 clang/ld64/logos.pl。
    NSMutableArray<NSString *> *missing = [NSMutableArray array];

    // 按实际探到的路径校验，不要写死 theos/ 前缀 ——
    // Rein 对齐包的 theos 本体在 theos-root/theos，
    // 写死会导致「装好了但判定为缺失」。
    NSString *theosDir = self.theosPath;
    for (NSString *rel in @[@"makefiles/common.mk", @"bin/logos.pl"]) {
        if (![fm fileExistsAtPath:[theosDir stringByAppendingPathComponent:rel]]) {
            [missing addObject:[NSString stringWithFormat:@"theos/%@", rel]];
        }
    }

    // 编译链逐个确认「存在且可执行」。
    // 只判存在不够：分包解压出来是 444（只读），没有执行位照样跑不起来，
    // 而且报错是 posix_spawn 失败（退出码 -1），完全看不出是权限问题。
    for (NSString *tool in @[@"ldid", @"make", @"dpkg-deb", @"perl", @"ld64"]) {
        NSString *p = [self.binDir stringByAppendingPathComponent:tool];
        if (![fm isExecutableFileAtPath:p]) {
            p = [self.baseBinDir stringByAppendingPathComponent:tool];
        }
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:p isDirectory:&isDir] || isDir) {
            [missing addObject:[NSString stringWithFormat:@"%@（缺失）", tool]];
        }
    }

    // shell 单独确认：它在 helpers/ 下，是子进程能否启动的关键
    {
        BOOL anyShell = NO;
        for (NSString *sh in @[@"bash", @"sh"]) {
            NSString *p = [dst stringByAppendingPathComponent:
                           [@"helpers" stringByAppendingPathComponent:sh]];
            BOOL isDir = NO;
            if ([fm fileExistsAtPath:p isDirectory:&isDir] && !isDir) { anyShell = YES; break; }
        }
        if (!anyShell) [missing addObject:@"helpers/bash（shell 不可执行）"];
    }

    // SDK：至少一个带 SDKSettings.json 的
    {
        BOOL anySDK = NO;
        for (NSString *rel in @[@"theos-full/sdks", @"sdks", @"theos/sdks", @"theos-root/theos/sdks"]) {
            NSString *dir = [dst stringByAppendingPathComponent:rel];
            for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
                if (![name hasPrefix:@"iPhoneOS"] || ![name hasSuffix:@".sdk"]) continue;
                if ([fm fileExistsAtPath:[[dir stringByAppendingPathComponent:name]
                        stringByAppendingPathComponent:@"SDKSettings.json"]]) { anySDK = YES; break; }
            }
            if (anySDK) break;
        }
        if (!anySDK) [missing addObject:@"iPhoneOS*.sdk"];
    }

    if (missing.count) {
        // 清掉半成品，避免 isInstalled 误判
        [fm removeItemAtPath:dst error:NULL];
        return SPError(SPErrorCodeMissingToolchain,
            [NSString stringWithFormat:
             @"工具链解包不完整，缺少：%@\n\n"
              "请重新安装，或用「设置 → 工具链 → 重新展开」。",
             [missing componentsJoinedByString:@"、"]]);
    }

    // 工具链二进制已在上面用包内 ldid 补签并验证过（见 resignToolchainAtRoot:）。
    // 这里只落标记；如果 shell 仍然不能执行，标记照写但 shellOK 为 0，
    // 工具链页会显示「需要修复」而不是假装成功。
    if (!shellOK) SPLog(@"[!] 安装完成但 shell 不可执行（页面会显示「需要修复」）");

    // 落一个标记文件（isInstalled 用）
    NSString *stampText = [NSString stringWithFormat:@"installed at %@\n", [NSDate date]];
    [stampText writeToFile:[dst stringByAppendingPathComponent:@".installed"]
                atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    if (progress) progress(1.0, @"完成");
    return nil;
}

- (void)uninstall {
    NSString *root = self.installRoot;
    NSString *bundled = self.bundledRoot;
    // 包内工具链不能删（删了 App 就再也不能编译，且重装才能恢复）。
    if (bundled.length && [root isEqualToString:bundled]) {
        SPLog(@"[!] 拒绝卸载包内工具链：%@", root);
        return;
    }
    [NSFileManager.defaultManager removeItemAtPath:root error:NULL];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kInstalledVersionKey];
}


#pragma mark - 自检 / 自动修复

- (NSArray<NSString *> *)healChecksInRoot:(NSString *)root repairs:(NSMutableArray<NSString *> *)repairs {
    NSFileManager *fm = NSFileManager.defaultManager;

    // 工具链在 App bundle 里时是**只读**的：chmod / 补签 / 复制 SDK / 移动目录
    // 全部会失败。以前这些分支照样执行，既慢又会给出「已修复」的假报告，
    // 所以这里显式区分「只读内置」与「可写解包」两条路：
    //   · 只读：只做校验，需要写的一律跳过并给出可执行建议；
    //   · 可写（Documents）：保持原有全部修复能力。
    BOOL readOnly = SPIsInAppBundle(root);

    // ⓪ 空间：展开约 550MB、重装需要 1.1GB 峰值，空间不够时解压会静默截断
    NSDictionary *fsAttr = [fm attributesOfFileSystemForPath:root error:NULL];
    NSNumber *freeSize = fsAttr[NSFileSystemFreeSize];
    if (freeSize) {
        double gb = freeSize.doubleValue / 1073741824.0;
        if (gb < 1.2)
            [repairs addObject:[NSString stringWithFormat:@"可用空间仅 %.1f GB（建议 ≥1.5 GB）", gb]];
    }

    // ① 可执行位（zip/tar 经 TrollStore 安装后经常丢）
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    for (NSString *rel in @[@"helpers", @"bin", @"usr/bin", @"ollvm/bin",
                            @"theos-root/usr/bin", @"reverse/bin", @"ios-tools/usr/bin"]) {
        [dirs addObject:[root stringByAppendingPathComponent:rel]];
    }
    NSInteger fixed = 0;
    if (!readOnly) {
        for (NSString *d in dirs) {
            NSArray *list = [fm contentsOfDirectoryAtPath:d error:NULL];
            for (NSString *f in list ?: @[]) {
                NSString *p = [d stringByAppendingPathComponent:f];
                BOOL isDir = NO;
                if (![fm fileExistsAtPath:p isDirectory:&isDir] || isDir) continue;
                if ([fm isExecutableFileAtPath:p]) continue;
                if ([fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:p error:NULL]) fixed++;
            }
        }
    }
    if (fixed > 0) [repairs addObject:[NSString stringWithFormat:@"恢复可执行位 %ld 个", (long)fixed]];

    // ①.5 文件在、执行位在，但 exec 报 EBADEXEC（签名缺失或解包被截断）
    // —— 用包内 ldid 补签，并真跑一次 shell 验证；不通过就明确提示重新展开。
    {
        if (![self shellRunsAtRoot:root]) {
            if (readOnly) {
                // 包内文件运行期不能改签名，补签一定失败 —— 直接给出下一步。
                [repairs addObject:@"包内 shell 不能执行：请用 TrollStore 重新安装 App"];
            } else {
                NSInteger signedCount = [self resignToolchainAtRoot:root progress:nil];
                if ([self shellRunsAtRoot:root]) {
                    [repairs addObject:@"补签工具链（shell 恢复可执行）"];
                } else if (signedCount < 0) {
                    [repairs addObject:@"shell 不能执行：找不到可执行的 ldid"];
                } else {
                    [repairs addObject:@"shell 仍不能执行（已补签），建议重新展开工具链"];
                }
            }
        }
    }

    // ①.6 Theos 自己的脚本（logos.pl / dm.pl …）：解包后经常是 0644，
    // make 会直接 exec 它们，缺执行位就是 Permission denied。
    if (!readOnly) {
        NSInteger fixedBins = 0;
        for (NSString *rel in @[@"theos-full/bin", @"theos-runtime/bin", @"theos/bin"]) {
            NSString *d = [root stringByAppendingPathComponent:rel];
            for (NSString *f in [fm contentsOfDirectoryAtPath:d error:NULL] ?: @[]) {
                NSString *p = [d stringByAppendingPathComponent:f];
                BOOL isDir = NO;
                if (![fm fileExistsAtPath:p isDirectory:&isDir] || isDir) continue;
                if ([fm isExecutableFileAtPath:p]) continue;
                if ([fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:p error:NULL]) fixedBins++;
            }
        }
        if (fixedBins) [repairs addObject:[NSString stringWithFormat:@"修复 Theos 脚本执行位 %ld 个", (long)fixedBins]];
    }

    // ② theos-full 缺 makefiles（平铺布局打包后常见）
    NSString *tf = [root stringByAppendingPathComponent:@"theos-full"];
    NSString *tfCommon = [tf stringByAppendingPathComponent:@"makefiles/common.mk"];
    if (!readOnly && ![fm fileExistsAtPath:tfCommon]) {
        NSString *flatCommon = [root stringByAppendingPathComponent:@"makefiles/common.mk"];
        if ([fm fileExistsAtPath:flatCommon]) {
            [fm createDirectoryAtPath:tf withIntermediateDirectories:YES attributes:nil error:NULL];
            NSString *dstMk = [tf stringByAppendingPathComponent:@"makefiles"];
            [fm removeItemAtPath:dstMk error:NULL];
            if ([fm copyItemAtPath:[root stringByAppendingPathComponent:@"makefiles"] toPath:dstMk error:NULL]) {
                [repairs addObject:@"重建 theos-full/makefiles"];
            }
        }
    }

    // ③ ldid：标准位置找不到就在根目录里搜一份
    NSArray *ldidCands = @[[root stringByAppendingPathComponent:@"helpers/ldid"],
                           [root stringByAppendingPathComponent:@"theos-root/usr/bin/ldid"],
                           [root stringByAppendingPathComponent:@"usr/bin/ldid"],
                           [root stringByAppendingPathComponent:@"bin/ldid"]];
    BOOL hasLdid = NO;
    for (NSString *p in ldidCands) if ([fm isExecutableFileAtPath:p]) { hasLdid = YES; break; }
    if (!hasLdid) [repairs addObject:@"缺少 ldid（补签会被跳过）"];

    // ④ SDK：真正参与构建的是 $THEOS/sdks（可写覆盖层）。包内 theos-full 只读，
    // 往里面复制 SDK 一定失败，以前还会谎报「注入 SDK n 个」。
    // 现在：先看覆盖层与包内是否已有 SDK；没有才从包内的几个位置往覆盖层注入。
    NSString *sdks = [tf stringByAppendingPathComponent:@"sdks"];
    NSString *writableSDKs = [[self theosPath] stringByAppendingPathComponent:@"sdks"];
    NSMutableArray<NSString *> *sdkNames = [NSMutableArray array];
    for (NSString *dir in @[sdks ?: @"", writableSDKs ?: @""]) {
        if (!dir.length) continue;
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
            if ([name hasSuffix:@".sdk"] && ![sdkNames containsObject:name]) [sdkNames addObject:name];
        }
    }
    if (sdkNames.count == 0) {
        NSMutableArray<NSString *> *sources = [NSMutableArray array];
        for (NSString *rel in @[@"sdks", @"theos-full/sdks", @"theos-root/theos/sdks"]) {
            NSString *dir = [root stringByAppendingPathComponent:rel];
            for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
                if (![name hasSuffix:@".sdk"]) continue;
                NSString *src = [dir stringByAppendingPathComponent:name];
                if (![sources containsObject:src]) [sources addObject:src];
            }
        }
        if (sources.count && writableSDKs.length) {
            [fm createDirectoryAtPath:writableSDKs withIntermediateDirectories:YES attributes:nil error:NULL];
            NSInteger injected = 0;
            for (NSString *src in sources) {
                NSString *to = [writableSDKs stringByAppendingPathComponent:src.lastPathComponent];
                if ([fm fileExistsAtPath:to]) continue;
                // 软链优先：SDK 几十 MB～几百 MB，复制既慢又占双份空间。
                // bundle 只读但可以被链接，构建读它没问题。
                if ([fm createSymbolicLinkAtPath:to withDestinationPath:src error:NULL]
                    || [fm copyItemAtPath:src toPath:to error:NULL]) injected++;
            }
            if (injected) {
                [repairs addObject:[NSString stringWithFormat:@"注入 SDK %ld 个（可写覆盖层）", (long)injected]];
            } else {
                [repairs addObject:@"SDK 注入失败：覆盖层不可写"];
            }
        } else if (!sources.count) {
            [repairs addObject:@"没有 iOS SDK（需在「设置 → SDK」导入）"];
        }
    } else if (!readOnly) {
        // 可写运行时：保持旧行为，把顶层 sdks 补一份到 theos-full/sdks。
        NSArray *flat = [fm contentsOfDirectoryAtPath:[root stringByAppendingPathComponent:@"sdks"] error:NULL];
        BOOL tfHasSDK = NO;
        for (NSString *x in sdkNames) {
            if ([fm fileExistsAtPath:[sdks stringByAppendingPathComponent:x]]) { tfHasSDK = YES; break; }
        }
        if (!tfHasSDK && flat.count > 0) {
            [fm createDirectoryAtPath:sdks withIntermediateDirectories:YES attributes:nil error:NULL];
            NSInteger copied = 0;
            for (NSString *x in flat) {
                NSString *from = [[root stringByAppendingPathComponent:@"sdks"] stringByAppendingPathComponent:x];
                NSString *to = [sdks stringByAppendingPathComponent:x];
                if ([fm fileExistsAtPath:to]) continue;
                if ([fm copyItemAtPath:from toPath:to error:NULL]) copied++;
            }
            if (copied) [repairs addObject:[NSString stringWithFormat:@"注入 SDK %ld 个", (long)copied]];
        }
    }
    // ⑤ 旧版嵌套目录（1.4.34 及更早的坏包解成 Toolchain/Toolchain/…）
    NSString *nested = [root stringByAppendingPathComponent:@"Toolchain"];
    if (!readOnly && [fm fileExistsAtPath:[nested stringByAppendingPathComponent:@"theos-root"]]
        && ![fm fileExistsAtPath:[root stringByAppendingPathComponent:@"theos-root"]]) {
        NSInteger moved = 0;
        for (NSString *x in [fm contentsOfDirectoryAtPath:nested error:NULL] ?: @[]) {
            NSString *from = [nested stringByAppendingPathComponent:x];
            NSString *to = [root stringByAppendingPathComponent:x];
            if ([fm fileExistsAtPath:to]) continue;
            if ([fm moveItemAtPath:from toPath:to error:NULL]) moved++;
        }
        [fm removeItemAtPath:nested error:NULL];
        if (moved) [repairs addObject:[NSString stringWithFormat:@"解开旧版嵌套目录 %ld 项（回收约 550MB）", (long)moved]];
    }

    // ⑥ 悬空符号链接：目标被删后 find/ldid 会直接报错
    NSInteger dangling = 0;
    NSArray<NSString *> *linkDirs = readOnly ? @[] : dirs;
    for (NSString *d in linkDirs) {
        for (NSString *f in [fm contentsOfDirectoryAtPath:d error:NULL] ?: @[]) {
            NSString *p = [d stringByAppendingPathComponent:f];
            if (![fm destinationOfSymbolicLinkAtPath:p error:NULL]) continue;
            if ([fm fileExistsAtPath:p]) continue;
            if ([fm removeItemAtPath:p error:NULL]) dangling++;
        }
    }
    if (dangling) [repairs addObject:[NSString stringWithFormat:@"清理悬空链接 %ld 个", (long)dangling]];

    // ⑥.5 helpers/perl 缺失 → 从工具链里的 perl 复制一份
    // （上游 BundledToolchain 里没有 helpers/perl，但 theos-root/usr/bin/perl 在；
    //   Theos 的 bin/*.pl 与不少脚本按 helpers/perl 找解释器）
    NSString *hp = [root stringByAppendingPathComponent:@"helpers/perl"];
    if (![fm isExecutableFileAtPath:hp] && readOnly) {
        // 包内只读：补不了，只能如实报告（构建时若报「cannot execute」就是这个）
        [repairs addObject:@"包内缺 helpers/perl（需重装 App 或从「导入运行时」提供）"];
    } else if (![fm isExecutableFileAtPath:hp]) {
        NSArray *perlSrcs = @[[root stringByAppendingPathComponent:@"theos-root/usr/bin/perl"],
                              [root stringByAppendingPathComponent:@"usr/bin/perl"],
                              [root stringByAppendingPathComponent:@"ios-tools/usr/bin/perl"]];
        for (NSString *src in perlSrcs) {
            if (![fm isExecutableFileAtPath:src]) continue;
            [fm removeItemAtPath:hp error:NULL];
            // 优先软链（省 3MB、随源更新），失败再复制
            if ([fm createSymbolicLinkAtPath:hp withDestinationPath:src error:NULL]
                || [fm copyItemAtPath:src toPath:hp error:NULL]) {
                [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:hp error:NULL];
                [repairs addObject:@"补齐 helpers/perl"];
            }
            break;
        }
    }

    // ⑦ 关键入口点名：bash（子进程首选）与 perl（Theos 构建必需）
    NSArray *musts = @[@"helpers/bash", @"helpers/perl", @"theos-root/usr/bin/perl"];
    NSMutableArray *missing = [NSMutableArray array];
    for (NSString *rel in musts) {
        if (![fm isExecutableFileAtPath:[root stringByAppendingPathComponent:rel]])
            [missing addObject:rel];
    }
    if (missing.count) [repairs addObject:[@"缺少 " stringByAppendingString:[missing componentsJoinedByString:@"/"]]];

    // ⑨ SDK 完整性：目录在但缺 SDKSettings.json / usr/include 就是坏包，
    // 直接 make 只会报「chosen SYSROOT does not exist」，看不出根因。
    NSMutableArray *brokenSDK = [NSMutableArray array];
    for (NSString *dir in @[sdks ?: @"", writableSDKs ?: @""]) {
        if (!dir.length) continue;
        for (NSString *x in [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[]) {
            if (![x.pathExtension isEqualToString:@"sdk"]) continue;
            NSString *sd = [dir stringByAppendingPathComponent:x];
            // 只认 SDKSettings：不同版本 SDK 的 Header 布局不同（usr/include 可能不存在
            // 或是指向 InsideSDK 的软链），拿它当判据会误报「SDK 不完整」。
            BOOL good = [fm fileExistsAtPath:[sd stringByAppendingPathComponent:@"SDKSettings.json"]]
                     || [fm fileExistsAtPath:[sd stringByAppendingPathComponent:@"SDKSettings.plist"]];
            if (!good && ![brokenSDK containsObject:x]) [brokenSDK addObject:x];
        }
    }
    if (brokenSDK.count)
        [repairs addObject:[NSString stringWithFormat:@"SDK 不完整：%@（重新导入）",
                            [brokenSDK componentsJoinedByString:@"、"]]];

    // ⑩ 脚本 shebang：Theos 的 bin/*.pl 常写死 #!/usr/bin/perl，
    // 沙盒里没有这个路径 → 直接 ENOENT，报错只有一句「cannot execute」。
    // 改的是 $THEOS/bin 里的**副本**（mirrorTheosBin 复制到可写层），
    // 所以包内只读不影响；只有覆盖层没建起来时才跳过。
    NSString *theosBinPath = [[self theosPath] stringByAppendingPathComponent:@"bin"];
    NSString *perlPath = [self realPerlPath];
    NSString *bashPath = [self realBashPath];
    NSInteger rebased = 0;
    if (perlPath.length && theosBinPath.length && !SPIsInAppBundle(theosBinPath)) {
        for (NSString *f in [fm contentsOfDirectoryAtPath:theosBinPath error:NULL] ?: @[]) {
            NSString *fp = [theosBinPath stringByAppendingPathComponent:f];
            // 用 shebang 判定而不是扩展名：有些脚本叫 `logos`、`dm`（没有 .pl）。
            // 先做体积/魔数判断，避免把几十 MB 的二进制当字符串读进内存。
            if (!SPLooksLikeScript(fp)) continue;
            if (SPFixScriptShebang(fp, perlPath, bashPath)) rebased++;
        }
    }
    if (rebased) [repairs addObject:[NSString stringWithFormat:@"重写脚本 shebang %ld 个", (long)rebased]];

    return repairs;
}

- (void)selfHealWithProgress:(SPInstallProgress)progress
                  completion:(SPSelfHealCompletion)completion {
    NSMutableArray<NSString *> *repairs = [NSMutableArray array];
    void (^finish)(BOOL, NSError *) = ^(BOOL ok, NSError *err) {
        NSString *line = [NSString stringWithFormat:@"%@ %@ %@\n",
                          [NSDate date], ok ? @"OK" : @"FAIL",
                          repairs.count ? [repairs componentsJoinedByString:@"；"] : (err.localizedDescription ?: @"无问题")];
        // 包内工具链的上级目录是 /var/containers/Bundle/Application/<UUID>/（只读），
        // 写在那里会静默失败，自检日志就永远看不到。统一写 Documents/Workbench。
        NSString *logDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Workbench"];
        [[NSFileManager defaultManager] createDirectoryAtPath:logDir
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *log = [logDir stringByAppendingPathComponent:@"selfheal.log"];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:log];
        if (!fh) { [[NSFileManager defaultManager] createFileAtPath:log contents:nil attributes:nil]; fh = [NSFileHandle fileHandleForWritingAtPath:log]; }
        [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok, repairs.copy, err);
        });
    };

    if (!self.hasBundledToolchain) {
        finish(NO, [NSError errorWithDomain:@"WB" code:1 userInfo:@{
            NSLocalizedDescriptionKey: @"这个包没带工具链资源，无法自动修复"}]);
        return;
    }

    void (^healNow)(void) = ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSString *root = self.installRoot;
            [self healChecksInRoot:root repairs:repairs];
            // 关键文件仍缺（make / clang / makefiles）→ 整包重装
            NSFileManager *fm = NSFileManager.defaultManager;
            BOOL ok = [fm isExecutableFileAtPath:[self.baseBinDir stringByAppendingPathComponent:@"make"]]
                   || [fm isExecutableFileAtPath:[self.binDir stringByAppendingPathComponent:@"make"]];
            BOOL hasTheos = [fm fileExistsAtPath:[self.theosPath stringByAppendingPathComponent:@"makefiles/common.mk"]];
            // SDK 残缺只能靠整包重装修（包内 SDK 就在 Toolchain.tar.gz 里）
            BOOL badSDK = NO;
            for (NSString *r in repairs) if ([r hasPrefix:@"SDK 不完整"]) { badSDK = YES; break; }
            if (!ok || !hasTheos || badSDK) {
                // 包内工具链是只读的：重装/展开在运行期不可能成功，
                // 以前这里会空跑一遍「重新展开」然后报成功，纯属误导。
                if (SPIsInAppBundle(self.installRoot)) {
                    [repairs addObject:@"包内工具链不完整或不可执行：请用 TrollStore 重新安装 App"];
                    finish(NO, [NSError errorWithDomain:@"WB" code:3 userInfo:@{
                        NSLocalizedDescriptionKey: @"包内工具链随 App 安装，运行期无法重新展开。请重新安装 App（安装时会重新签名整个 bundle）。"}]);
                    return;
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    [repairs addObject:@"关键文件缺失 → 重新展开工具链"];
                    [self reinstallWithProgress:progress completion:^(BOOL rok, NSError *err) {
                        if (!rok) { finish(NO, err); return; }
                        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                            [self healChecksInRoot:self.installRoot repairs:repairs];
                            finish(YES, nil);
                        });
                    }];
                });
                return;
            }
            finish(YES, nil);
        });
    };

    if (self.installing) { finish(NO, [NSError errorWithDomain:@"WB" code:2 userInfo:@{
        NSLocalizedDescriptionKey: @"正在安装/展开，稍后再试"}]); return; }
    if (!self.isInstalled) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [repairs addObject:@"工具链未安装 → 开始展开"];
            [self installWithProgress:progress completion:^(BOOL ok, NSError *err) {
                if (!ok) { finish(NO, err); return; }
                healNow();
            }];
        });
    } else {
        healNow();
    }
}

@end
