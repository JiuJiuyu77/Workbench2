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
#import <errno.h>

static NSString *const kInstalledVersionKey = @"Workbench.toolchainVersion";

@interface SPToolchainInstaller ()
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) BOOL installing;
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
    // 只有当用户手动导入过外部运行时（Documents 里那份更新/存在），
    // 才用 Documents 的 —— 这样「从文件导入」功能仍然有效。
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Workbench/Toolchain"];
    NSFileManager *fm = NSFileManager.defaultManager;

    BOOL docsReady = [fm fileExistsAtPath:[docs stringByAppendingPathComponent:@".installed"]];
    if (docsReady) return docs;

    NSString *bundled = self.bundledRoot;
    BOOL bundledIsDirectory = NO;
    // 包内只有压缩包时不能直接当安装目录用（installRoot 必须是目录，
    // 否则 binDir/theosPath 都会拼在 .tar.gz 后面）。
    if (bundled.length && [fm fileExistsAtPath:bundled isDirectory:&bundledIsDirectory] && bundledIsDirectory) {
        return bundled;
    }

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

/// 可写的 $THEOS 视图（Documents/Workbench/Toolchain/theos）。
///
/// 包内 theos-full 是只读的，而 Theos 构建要往 `$THEOS/sdks` 复制/写入 SDK，
/// 直接指向包内目录会报「没有权限」。这里用「子项符号链接 + 真实 sdks 目录」
/// 拼一个可写视图：makefiles / bin / include / lib 仍指向包内（只读即可），
/// 只有 sdks 是真目录，下载的 SDK 直接落在这里。
///
/// App 重装后包路径的 UUID 会变，旧链接会失效 —— 检测到 marker 不存在就重建。
- (NSString *)writableTheosPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *overlay = [self.writableRoot stringByAppendingPathComponent:@"theos-runtime"];
    NSString *marker = [overlay stringByAppendingPathComponent:@"makefiles/common.mk"];
    if ([fm fileExistsAtPath:marker]) return overlay;

    NSString *bundled = self.bundledRoot;
    BOOL isDir = NO;
    if (!bundled.length || ![fm fileExistsAtPath:bundled isDirectory:&isDir] || !isDir) return nil;

    NSString *source = nil;
    for (NSString *rel in @[@"theos-full", @"theos", @"theos-root/theos"]) {
        NSString *p = [bundled stringByAppendingPathComponent:rel];
        if ([fm fileExistsAtPath:[p stringByAppendingPathComponent:@"makefiles/common.mk"]]) { source = p; break; }
    }
    if (!source.length) return nil;

    [fm createDirectoryAtPath:overlay withIntermediateDirectories:YES attributes:nil error:NULL];
    for (NSString *name in [fm contentsOfDirectoryAtPath:source error:NULL] ?: @[]) {
        if ([name isEqualToString:@"sdks"]) continue;   // sdks 必须是真实目录
        NSString *linkPath = [overlay stringByAppendingPathComponent:name];
        NSString *target = [source stringByAppendingPathComponent:name];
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
    addDir([root stringByAppendingPathComponent:@"swift-toolchain/usr/bin"]);
    // 最新前端与链接器：clang 23（OLLVM 包，不传 -irobf 即普通 clang）+ ld64.lld
    addDir([root stringByAppendingPathComponent:@"bin-lld"]);
    addDir([root stringByAppendingPathComponent:@"ollvm/bin"]);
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
            char buffer[65536];
            la_ssize_t length = 0;
            BOOL writeOK = YES;
            while ((length = archive_read_data(reader, buffer, sizeof(buffer))) > 0) {
                if (!SPWriteAllBytes(fd, buffer, (size_t)length)) { writeOK = NO; break; }
            }
            if (length < 0) writeOK = NO;
            close(fd);
            if (!writeOK) { failure = [NSString stringWithFormat:@"解压写入失败：%@", relative]; break; }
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
        for (NSString *rel in @[@"sdks", @"theos/sdks", @"theos-root/theos/sdks"]) {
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

    // 工具链二进制在打包时已用 codesign 签好 ad-hoc（见 scripts/build.py），
    // 这里**不再**重复跑 ldid：设备上对 660 个文件逐个签名要几分钟，
    // 而且 ldid 本身也是刚解出来的，签名状态不确定时会互相卡住。
    // 运行期新下载的组件仍由 SPToolchainDownloader 负责补签。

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
    if (fixed > 0) [repairs addObject:[NSString stringWithFormat:@"恢复可执行位 %ld 个", (long)fixed]];

    // ② theos-full 缺 makefiles（平铺布局打包后常见）
    NSString *tf = [root stringByAppendingPathComponent:@"theos-full"];
    NSString *tfCommon = [tf stringByAppendingPathComponent:@"makefiles/common.mk"];
    if (![fm fileExistsAtPath:tfCommon]) {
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

    // ④ SDK
    NSString *sdks = [tf stringByAppendingPathComponent:@"sdks"];
    NSArray *sdkList = [fm contentsOfDirectoryAtPath:sdks error:NULL];
    if (sdkList.count == 0) {
        NSArray *flat = [fm contentsOfDirectoryAtPath:[root stringByAppendingPathComponent:@"sdks"] error:NULL];
        if (flat.count > 0) {
            [fm createDirectoryAtPath:sdks withIntermediateDirectories:YES attributes:nil error:NULL];
            for (NSString *x in flat) {
                NSString *from = [[root stringByAppendingPathComponent:@"sdks"] stringByAppendingPathComponent:x];
                NSString *to = [sdks stringByAppendingPathComponent:x];
                if ([fm fileExistsAtPath:to]) continue;
                [fm copyItemAtPath:from toPath:to error:NULL];
            }
            [repairs addObject:[NSString stringWithFormat:@"注入 SDK %lu 个", (unsigned long)flat.count]];
        } else {
            [repairs addObject:@"没有 iOS SDK（需在「设置 → SDK」导入）"];
        }
    }
    // ⑤ 旧版嵌套目录（1.4.34 及更早的坏包解成 Toolchain/Toolchain/…）
    NSString *nested = [root stringByAppendingPathComponent:@"Toolchain"];
    if ([fm fileExistsAtPath:[nested stringByAppendingPathComponent:@"theos-root"]]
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
    for (NSString *d in dirs) {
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
    if (![fm isExecutableFileAtPath:hp]) {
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
    for (NSString *x in sdkList ?: @[]) {
        if (![x.pathExtension isEqualToString:@"sdk"]) continue;
        NSString *sd = [sdks stringByAppendingPathComponent:x];
        // 只认 SDKSettings：不同版本 SDK 的 Header 布局不同（usr/include 可能不存在
        // 或是指向 InsideSDK 的软链），拿它当判据会误报「SDK 不完整」。
        if (![fm fileExistsAtPath:[sd stringByAppendingPathComponent:@"SDKSettings.json"]]
            && ![fm fileExistsAtPath:[sd stringByAppendingPathComponent:@"SDKSettings.plist"]])
            [brokenSDK addObject:x];
    }
    if (brokenSDK.count)
        [repairs addObject:[NSString stringWithFormat:@"SDK 不完整：%@（重新导入）",
                            [brokenSDK componentsJoinedByString:@"、"]]];

    // ⑩ 脚本 shebang：Theos 的 bin/*.pl 常写死 #!/usr/bin/perl，
    // 沙盒里没有这个路径 → 直接 ENOENT，报错只有一句「cannot execute」。
    // 找到真实 perl 后把 shebang 改写成它的绝对路径。
    NSString *perlPath = nil;
    for (NSString *rel in @[@"theos-root/usr/bin/perl", @"helpers/perl", @"usr/bin/perl", @"ios-tools/usr/bin/perl"]) {
        NSString *cand = [root stringByAppendingPathComponent:rel];
        if ([fm isExecutableFileAtPath:cand]) { perlPath = cand; break; }
    }
    NSInteger rebased = 0;
    if (perlPath.length) {
        NSString *bin = [self.theosPath stringByAppendingPathComponent:@"bin"];
        for (NSString *f in [fm contentsOfDirectoryAtPath:bin error:NULL] ?: @[]) {
            if (![[f pathExtension] isEqualToString:@"pl"]) continue;
            NSString *fp = [bin stringByAppendingPathComponent:f];
            NSString *txt = [NSString stringWithContentsOfFile:fp encoding:NSUTF8StringEncoding error:NULL];
            if (![txt hasPrefix:@"#!"]) continue;
            NSRange nl = [txt rangeOfString:@"\n"];
            if (nl.location == NSNotFound || nl.location > 200) continue;
            NSString *first = [txt substringToIndex:nl.location];
            NSString *afterBash = first;
            if ([first containsString:@"perl"]) {
                afterBash = [@"#!" stringByAppendingString:perlPath];
            } else if ([first containsString:@"/bin/sh"] || [first containsString:@"/bin/bash"]) {
                afterBash = [@"#!" stringByAppendingString:
                             ([fm isExecutableFileAtPath:@"/bin/sh"] ? @"/bin/sh" : perlPath)];
            } else {
                continue;
            }
            if ([afterBash isEqualToString:first]) continue;
            NSString *newTxt = [afterBash stringByAppendingString:[txt substringFromIndex:nl.location]];
            if ([newTxt writeToFile:fp atomically:YES encoding:NSUTF8StringEncoding error:NULL]) rebased++;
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
        NSString *log = [[self.installRoot stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"selfheal.log"];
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
