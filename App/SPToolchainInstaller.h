//
//  SPToolchainInstaller.h
//  Workbench —— 内置工具链的首启安装器
//
//  ipa 里带着 Resources/Toolchain（约 480MB，含 clang/ld64/ldid/Theos/OLLVM/radare2）。
//  首次启动时解到 Documents/Workbench/Toolchain 并 chmod +x，
//  之后所有构建都直接用这份 —— 不再依赖设备上是否装了 Rein。
//
//  SDK 不内置（Apple 的东西不适合再分发），由用户在「设置 → SDK」里导入压缩包。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class SPToolchainInstaller;

typedef void (^SPInstallProgress)(CGFloat fraction, NSString *status);
typedef void (^SPInstallCompletion)(BOOL ok, NSError *_Nullable error);

@interface SPToolchainInstaller : NSObject

+ (instancetype)shared;

/// 安装根目录：Documents/Workbench/Toolchain
@property (nonatomic, readonly) NSString *installRoot;

/// 包内工具链目录（[[NSBundle mainBundle] pathForResource:@"Toolchain" ofType:nil]）
@property (nonatomic, readonly, nullable) NSString *bundledRoot;

/// 是否已安装且完整
@property (nonatomic, readonly, getter=isInstalled) BOOL installed;

/// 已安装版本（写入 NSUserDefaults，用于判断是否需要重新展开）
@property (nonatomic, readonly, nullable) NSString *installedVersion;

/// 包内工具链版本（Toolchain.version 指纹；旧布局回落到 manifest.builtAt）
@property (nonatomic, readonly, nullable) NSString *bundledVersion;

/// 是否正在安装
@property (nonatomic, readonly, getter=isInstalling) BOOL installing;

/// 包内是否带了工具链（CI 没塞进来时为 NO）
@property (nonatomic, readonly) BOOL hasBundledToolchain;

/// 执行安装（后台队列，回调在主线程）。已安装且版本一致时立即返回成功。
- (void)installWithProgress:(nullable SPInstallProgress)progress
                 completion:(SPInstallCompletion)completion;

/// 自检并自动修复（后台执行）：
///   ① 关键文件缺失/不完整 → 重新展开包内工具链
///   ② 可执行位丢失 → chmod 0755
///   ③ theos-full 目录缺 makefiles → 从平铺目录重建
///   ④ ldid 不在标准位置 → 全根目录搜索并登记
/// 返回修复动作列表（人话），供日志/UI 展示。
typedef void (^SPSelfHealCompletion)(BOOL ok, NSArray<NSString *> *repairs, NSError *_Nullable error);
- (void)selfHealWithProgress:(nullable SPInstallProgress)progress
                  completion:(SPSelfHealCompletion)completion;

/// 强制作废并重装
- (void)reinstallWithProgress:(nullable SPInstallProgress)progress
                   completion:(SPInstallCompletion)completion;

/// 卸载（释放空间）
- (void)uninstall;

/// 可写根目录：Documents/Workbench/Toolchain（组件下载 / SDK 都放这里）。
/// 包内 Toolchain 在 iOS 上是只读的，写进去会报「没有权限」。
@property (nonatomic, readonly) NSString *writableRoot;

/// 启动时确认工具链可执行（必要时自动补签一次）。后台队列，回调在主线程。
- (void)ensureExecutableWithCompletion:(nullable void (^)(BOOL ok, NSString *detail))completion;

/// Documents 里旧的「解包副本」占多少字节（包内是目录时这份没用，可清理）。
- (unsigned long long)legacyExtractionBytes;
/// 删除旧解包副本（保留带 .installed 的组件目录）。
- (BOOL)removeLegacyExtraction;

/// 诊断快照（工具链页展示用；只读文件系统，不阻塞）。
/// 键：root / installed / version / bundledVersion / freeGB / ldid / shellOK / tools[] / sdks[]
- (NSDictionary *)diagnostics;

/// 给已展开的工具链补 ad-hoc 签名（阻塞，请在后台队列调用）。
/// 返回成功数量；-1 表示找不到可执行的 ldid（包内 bin/ldid 也没有）。
- (NSInteger)resignToolchainAtRoot:(NSString *)root progress:(nullable SPInstallProgress)progress;

/// 给任意目录（递归）下的 Mach-O 补签，组件下载后用。返回成功数量，-1 = ldid 不可用。
- (NSInteger)resignMachOsUnderPath:(NSString *)dir progress:(nullable SPInstallProgress)progress;

/// 直接 posix_spawn 执行一个工具链二进制（**不经过 shell**），用于构建自检。
/// 返回 @{@"path":…, @"rc":…, @"exec":…, @"output":…}。
/// 即使 shell 起不来，这个也能如实报出 errno（rc = -1 时看 output）。
- (NSDictionary *)probeExecutable:(NSString *)path
                        arguments:(nullable NSArray<NSString *> *)args
                          timeout:(NSTimeInterval)timeout;

/// 真跑一次 shell（bash -c），确认工具链里的二进制能执行。
- (BOOL)shellRunsAtRoot:(NSString *)root;

/// 用 App 内嵌的 libarchive 解包（**不依赖设备上的 tar / zstd / dpkg-deb**）。
/// 支持 tar / tar.gz / tar.xz / tar.zst / zip / 7z / deb 等；
/// 保留可执行位与相对符号链接（越界链接会被丢弃），可解到已存在的目录。
- (BOOL)expandArchiveAtPath:(NSString *)archivePath
                     toPath:(NSString *)destination
                      error:(NSError **)error;

/// 直接给出各组件路径（安装后可用）
@property (nonatomic, readonly) NSString *binDir;       // usr/bin（优先）或 bin
@property (nonatomic, readonly) NSString *baseBinDir;   // 始终是 bin（基础命令）
@property (nonatomic, readonly) NSString *perl5Dir;
     // lib/perl5
@property (nonatomic, readonly) NSString *libDir;       // usr/lib（优先）或 lib
@property (nonatomic, readonly) NSString *theosPath;    // Toolchain/theos
@property (nonatomic, readonly) NSString *ollvmRoot;    // Toolchain/ollvm
@property (nonatomic, readonly) NSString *reverseBinDir;// Toolchain/reverse/bin

/// 统一的子进程环境（PATH / DYLD_LIBRARY_PATH / PERL5LIB / THEOS …）。
///
/// 所有要跑 shell 的地方都必须用它，而不是自己拼 PATH ——
/// 之前自检里 `df` / `uname` / `awk` / `head` 全返回 127，
/// 就是因为 SPSession 只继承了 App 进程的 PATH（不含 helpers/bin）。
/// 这里只把**真实存在**的目录放进去，避免 PATH 里塞一堆空路径。
- (NSDictionary<NSString *, NSString *> *)runtimeEnvironment;

@end

NS_ASSUME_NONNULL_END
