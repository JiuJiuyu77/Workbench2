//
//  ld64_shim.c
//  Workbench —— bin-lld/ld64（ld64.lld 包装器）
//
//  为什么要编译成 Mach-O：
//  以前这里是 `#!/bin/bash` 的 shell 脚本。iOS 上没有 /bin/bash（沙盒里也没有
//  /bin/sh 的保证），clang 调 `ld64` 时内核直接 ENOENT/ENOEXEC，链接阶段必挂，
//  现象就是「编译到一半就失败」或「cannot execute」。
//  现在把它编成 arm64 Mach-O（随 App 一起被 TrollStore 签名），
//  用 execv 直接转交 swift-toolchain 里的 ld64.lld，只过滤 Apple 专有参数。
//
//  用法（CI）：xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=15.0
//             -O2 scripts/ld64_shim.c -o BundledToolchain/bin-lld/ld64
//

#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    char self[4096];
    uint32_t size = (uint32_t)sizeof(self);
    if (_NSGetExecutablePath(self, &size) != 0) {
        fprintf(stderr, "ld64-shim: 无法定位自身路径\n");
        return 127;
    }

    // <TC>/bin-lld/ld64 → <TC>/swift-toolchain/usr/bin/ld64.lld
    char dir[4096];
    snprintf(dir, sizeof(dir), "%s", self);
    char *slash = strrchr(dir, '/');
    if (!slash) return 127;
    *slash = '\0';

    char target[8192];
    snprintf(target, sizeof(target), "%s/../swift-toolchain/usr/bin/ld64.lld", dir);
    if (access(target, X_OK) != 0) {
        fprintf(stderr, "ld64-shim: 找不到可执行的 ld64.lld（%s）\n", target);
        return 127;
    }

    // argv[0] 用 ld64.lld 的真实路径；过滤 Apple ld64 专有参数
    // （签名交给 ldid，不用 lld 的 ad-hoc 签名）。
    char **out = (char **)calloc((size_t)argc + 1, sizeof(char *));
    if (!out) return 127;
    int n = 0;
    out[n++] = target;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "-adhoc_codesign") == 0) continue;
        if (strcmp(a, "-Wl,-adhoc_codesign") == 0) continue;
        out[n++] = argv[i];
    }
    out[n] = NULL;

    execv(target, out);
    fprintf(stderr, "ld64-shim: execv 失败（%s）\n", target);
    return 127;
}
