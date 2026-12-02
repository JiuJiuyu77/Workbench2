//
//  WBBuildCheck.m
//  Workbench —— 构建自检（真的编译一个最小插件）
//

#import "WBBuildCheck.h"
#import "SPToolchainInstaller.h"
#import "SPSession.h"
#import "SPCompat.h"

NSString *WBBuildCheckReportPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Workbench/buildcheck.log"];
}

static NSString *WBCheckProjectDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Workbench/buildcheck"];
}

/// 生成最小 Theos 插件工程。返回 nil 表示成功，否则返回错误描述。
static NSString *WBPrepareCheckProject(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = WBCheckProjectDir();
    [fm removeItemAtPath:dir error:NULL];
    NSError *err = nil;
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&err]) {
        return err.localizedDescription ?: @"无法创建自检目录";
    }
    NSString *control = @"Package: com.huqing.wbprobe\n"
                        @"Name: WBProbe\n"
                        @"Version: 0.0.1\n"
                        @"Architecture: iphoneos-arm\n"
                        @"Description: Workbench build self-check\n"
                        @"Maintainer: Workbench\n"
                        @"Author: Workbench\n"
                        @"Section: Tweaks\n";
    // TARGET 用 latest：Theos 会去 $THEOS/sdks 里挑最高版本；SDK 由 profile 的
    // SYSROOT/THEOS_SDK 兜底，避免写死 16.5 在只有 17.0/26.5 的包上失败。
    NSString *makefile = @"ARCHS = arm64\n"
                         @"TARGET = iphone:clang:latest:15.0\n"
                         @"\n"
                         @"include $(THEOS)/makefiles/common.mk\n"
                         @"\n"
                         @"TWEAK_NAME = WBProbe\n"
                         @"WBProbe_FILES = Tweak.xm\n"
                         @"\n"
                         @"include $(THEOS_MAKE_PATH)/tweak.mk\n";
    NSString *tweak = @"%hook SpringBoard\n"
                      @"- (void)applicationDidFinishLaunching:(id)application {\n"
                      @"    %orig;\n"
                      @"}\n"
                      @"%end\n";
    NSDictionary<NSString *, NSString *> *files = @{@"control": control,
                                                    @"Makefile": makefile,
                                                    @"Tweak.xm": tweak};
    for (NSString *name in files) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSError *werr = nil;
        if (![files[name] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&werr]) {
            return werr.localizedDescription ?: [@"无法写入 " stringByAppendingString:name];
        }
    }
    return nil;
}

/// 自检脚本：先逐项探测，再真的 make 一次。
static NSString *WBCheckScript(void) {
    NSMutableArray<NSString *> *l = [NSMutableArray array];
    [l addObject:@"#!/bin/bash"];
    // 不要设 en_US.UTF-8：设备上没有这个 locale，bash 每次启动都会往 stderr 打
    // setlocale 警告，真正的错误会被淹没。
    [l addObject:@"export LC_ALL=C LANG=C"];
    [l addObject:@"echo '------- 环境 -------'"];
    [l addObject:@"echo \"pwd=$(pwd)\""];
    [l addObject:@"echo \"bash=${BASH_VERSION:-<非 bash>}\""];
    [l addObject:@"echo \"uid=$(id -u)\""];
    [l addObject:@"for t in bash make clang clang++ ld64 ld64.lld ldid perl dpkg-deb logos.pl "
                "awk sed grep find sort date tar gzip xargs; do "
                "  p=$(command -v \"$t\" 2>/dev/null); "
                "  if [ -n \"$p\" ]; then echo \"  $t = $p\"; else echo \"  $t = <缺失>\"; fi; "
                "done"];
    [l addObject:@"echo \"THEOS=${THEOS:-<空>}\""];
    [l addObject:@"echo \"SYSROOT=${SYSROOT:-<空，交给 make 选>}\""];
    [l addObject:@"echo \"PATH=$PATH\""];
    [l addObject:@"echo '------- 版本 -------'"];
    [l addObject:@"make --version 2>&1 | head -1"];
    [l addObject:@"clang --version 2>&1 | head -1"];
    [l addObject:@"ldid -v 2>&1 | head -1"];
    [l addObject:@"perl -e 'print \"perl ok\\n\"' 2>&1 | head -2"];
    [l addObject:@"echo '------- $THEOS/bin/logos.pl -------'"];
    [l addObject:@"if [ -n \"${THEOS:-}\" ]; then "
                "  echo \"file=$(ls -l \"$THEOS/bin/logos.pl\" 2>&1 | head -1)\"; "
                "  echo \"shebang=$(head -1 \"$THEOS/bin/logos.pl\" 2>&1)\"; "
                "  echo \"--- 直接执行 logos.pl ---\"; "
                "  \"$THEOS/bin/logos.pl\" --help 2>&1 | head -3; "
                "  echo \"logos exit=$?\"; "
                "else echo 'THEOS 为空，跳过'; fi"];
    [l addObject:@"echo '------- 链接器 / Swift -------'"];
    [l addObject:@"ld64 --version 2>&1 | head -2; echo \"ld64 exit=$?\""];
    [l addObject:@"swiftc --version 2>&1 | head -2; echo \"swiftc exit=$?\""];
    [l addObject:@"echo '------- 真实构建：make clean package FINALPACKAGE=1 -------'"];
    // GNU make 忽略环境变量 SHELL，必须用命令行变量指定；iOS 默认 /bin/sh 不保证存在。
    // **直接从 PATH 里找 bash**：自检脚本里没有 SPARK_TC（那是构建脚本才导出的变量），
    // 以前写 $SPARK_TC 会让 WB_SH 退化成 /bin/sh → make 报 No such file or directory。
    [l addObject:@"WB_SH=\"$(command -v bash 2>/dev/null)\"; [ -x \"$WB_SH\" ] || WB_SH=/bin/sh"];
    [l addObject:@"echo \"make SHELL=$WB_SH\""];
    [l addObject:@"make SHELL=\"$WB_SH\" clean package FINALPACKAGE=1 2>&1 | tail -60"];
    [l addObject:@"rc=${PIPESTATUS[0]}"];
    [l addObject:@"echo \"MAKE_EXIT=$rc\""];
    [l addObject:@"echo '------- 产物 -------'"];
    [l addObject:@"ls -l packages 2>&1 | head -6"];
    [l addObject:@"exit $rc"];
    return [l componentsJoinedByString:@"\n"];
}

/// 从输出里挑出最可能的根因，放在报告最前面（用户看一眼就能定位）。
static NSString *WBGuessRootCause(NSString *output, int exitCode) {
    NSArray<NSArray<NSString *> *> *rules = @[
        @[@"Bad executable", @"二进制不能执行（签名/iOS 执行限制）"],
        @[@"cannot execute", @"脚本或二进制不能执行（shebang 或签名）"],
        @[@"command not found", @"命令不在 PATH（工具链路径没接上）"],
        @[@"chosen SYSROOT does not exist", @"SDK 路径无效（$THEOS/sdks 里没有完整 SDK）"],
        @[@"No such file or directory", @"找不到文件（多为 shell / 解释器 / SDK 缺失）"],
        @[@"No rule to make target", @"Makefile 目标缺失（工程或 Theos makefiles 不全）"],
        @[@"Permission denied", @"权限不足（可执行位或只读目录）"],
        @[@"Segmentation fault", @"工具自身崩溃（二进制与设备不匹配）"],
        @[@"Killed", @"被系统杀死（内存/签名）"],
    ];
    NSMutableArray<NSString *> *hits = [NSMutableArray array];
    for (NSArray<NSString *> *rule in rules) {
        if ([output containsString:rule[0]]) [hits addObject:rule[1]];
    }
    if (exitCode == 0) return @"最小插件编译成功 —— 构建链路可用。";
    if (hits.count) return [hits componentsJoinedByString:@"；"];
    return @"未能自动判断，请把整份报告发回。";
}

/// 进程内探测（不经过 shell）：shell 起不来时也能看清每个二进制自己的状态。
/// 返回 YES 表示关键项（bash / make / clang）全部可执行。
static BOOL WBAppendNativeProbes(SPToolchainInstaller *inst,
                                 NSMutableString *report,
                                 NSString **firstFailure) {
    NSArray<NSArray<NSString *> *> *probes = @[
        @[@"helpers/bash", @"bash", @"-c", @"printf WBSHELLOK"],
        @[@"theos-root/usr/bin/make", @"make", @"--version"],
        @[@"ollvm/bin/clang", @"clang", @"--version"],
        @[@"theos-root/usr/bin/ldid", @"ldid", @"-v"],
        @[@"theos-root/usr/bin/perl", @"perl", @"-e", @"print qq(perlok\n)"],
        @[@"theos-root/usr/bin/dpkg-deb", @"dpkg-deb", @"--version"],
        // ld64 / swiftc 依赖 @rpath 里的 dylib，原生探测没有 DYLD_LIBRARY_PATH 会误报，
        // 放到下面的脚本里（带完整构建环境）再测。
    ];
    BOOL allCriticalOK = YES;
    [report appendString:@"\n------- 进程内探测（posix_spawn，不经过 shell）-------\n"];
    for (NSArray<NSString *> *row in probes) {
        NSString *rel = row[0];
        NSString *path = [inst.installRoot stringByAppendingPathComponent:rel];
        NSMutableArray<NSString *> *args = [NSMutableArray array];
        for (NSUInteger i = 2; i < row.count; i++) [args addObject:row[i]];
        NSDictionary *d = [inst probeExecutable:path arguments:args timeout:15];
        int rc = [d[@"rc"] intValue];
        NSString *out = d[@"output"] ?: @"";
        NSString *firstLine = [[out componentsSeparatedByString:@"\n"] firstObject] ?: @"";
        if (firstLine.length > 120) firstLine = [firstLine substringToIndex:120];
        BOOL exists = rc != -2;
        BOOL ok = exists && rc == 0;
        // ldid 的 -v 会打印版本后以 1 退出，这种情况算正常
        if (!ok && [row[1] isEqualToString:@"ldid"] && [out containsString:@"Link Identity"]) ok = YES;
        [report appendFormat:@"%@  %@  rc=%d%@%@\n",
            ok ? @"[ok]" : @"[!!]", row[1], rc,
            exists ? @"" : @"（文件不存在）",
            firstLine.length ? [@"  ·  " stringByAppendingString:firstLine] : @""];
        BOOL critical = [row[1] isEqualToString:@"bash"] || [row[1] isEqualToString:@"make"] || [row[1] isEqualToString:@"clang"];
        if (critical && !ok) {
            allCriticalOK = NO;
            if (firstFailure && !(*firstFailure).length) {
                *firstFailure = [NSString stringWithFormat:@"%@ 不能执行（rc=%d%@）", row[1], rc,
                                 firstLine.length ? [@"，" stringByAppendingString:firstLine] : @""];
            }
        }
    }
    return allCriticalOK;
}

void WBBuildCheckRun(WBBuildCheckProgress progress, WBBuildCheckCompletion completion) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableString *report = [NSMutableString string];
        void (^finish)(BOOL, NSString *) = ^(BOOL ok, NSString *text) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(ok, text); });
        };
        void (^step)(NSString *) = ^(NSString *s) {
            if (!progress) return;
            dispatch_async(dispatch_get_main_queue(), ^{ progress(s); });
        };

        SPToolchainInstaller *inst = [SPToolchainInstaller shared];
        [report appendString:@"Workbench 构建自检\n"];
        [report appendFormat:@"版本 %@ (%@)\n",
            [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?",
            [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?"];
        [report appendFormat:@"工具链根目录：%@\n", inst.installRoot ?: @"<空>"];
        [report appendFormat:@"包内工具链：%@\n", inst.bundledRoot ?: @"<空>"];
        [report appendFormat:@"已安装：%@  版本：%@ / 包内 %@\n",
            inst.isInstalled ? @"是" : @"否", inst.installedVersion ?: @"-", inst.bundledVersion ?: @"-"];

        if (!inst.isInstalled) {
            [report appendString:@"\n结论：工具链未就绪，先到工具链页自检并修复 / 重装 App。\n"];
            [report writeToFile:WBBuildCheckReportPath() atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            finish(NO, report.copy);
            return;
        }

        step(@"生成最小工程…");
        NSString *err = WBPrepareCheckProject();
        if (err.length) {
            [report appendFormat:@"\n无法生成自检工程：%@\n", err];
            [report writeToFile:WBBuildCheckReportPath() atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            finish(NO, report.copy);
            return;
        }

        // 访问一次 theosPath：会建好可写覆盖层（$THEOS/bin 里的脚本副本与 shebang）。
        NSString *theos = inst.theosPath;
        [report appendFormat:@"$THEOS：%@\n", theos ?: @"<空>"];

        NSString *nativeFailure = @"";
        BOOL nativeOK = WBAppendNativeProbes(inst, report, &nativeFailure);
        if (!nativeOK) {
            [report appendFormat:@"\n结论：%@\n", nativeFailure];
            [report appendString:@"（关键二进制不能执行时，后面的 make 一定失败，已跳过。）\n"];
            [report writeToFile:WBBuildCheckReportPath() atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            step(@"关键二进制不能执行");
            finish(NO, report.copy);
            return;
        }

        step(@"执行工具链探测与真实构建（可能要 1–2 分钟）…");
        NSDictionary<NSString *, NSString *> *env = inst.runtimeEnvironment;
        SPCommandResult *r = [SPSession runSyncShell:WBCheckScript()
                                         environment:env
                                                 cwd:WBCheckProjectDir()
                                             timeout:300];

        NSString *out = [NSString stringWithFormat:@"%@%@",
                         r.stdoutText ?: @"", r.stderrText ?: @""];
        int rc = (int)r.exitCode;
        BOOL timedOut = r.timedOut;
        BOOL ok = (rc == 0) && !timedOut;

        [report appendFormat:@"\n结论：%@\n", WBGuessRootCause(out, ok ? 0 : (rc ? rc : -1))];
        if (timedOut) [report appendString:@"（等待超时：300 秒内没结束）\n"];
        [report appendFormat:@"make 退出码：%d\n", rc];
        NSString *debDir = [WBCheckProjectDir() stringByAppendingPathComponent:@"packages"];
        NSArray *debs = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:debDir error:NULL];
        [report appendFormat:@"产物：%@\n",
            debs.count ? [debs componentsJoinedByString:@", "] : @"（没有）"];
        [report appendString:@"\n======== 原始输出 ========\n"];
        [report appendString:out.length ? out : @"（没有输出）"];

        [report writeToFile:WBBuildCheckReportPath() atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        SPLog(@"[buildcheck] rc=%d ok=%d", rc, ok);
        finish(ok, report.copy);
    });
}
