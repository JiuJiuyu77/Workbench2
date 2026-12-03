## 1.4.62 · Build367

**Swift 组件下载地址改为「最新 Release」直链**

1.4.61 把 iOS 原生 Swift 工具链作为独立资产 `SwiftToolchain.tar.gz`（1169 MB）发布在
Release 里，但组件清单里的地址写的是固定 tag。改为
`https://github.com/JiuJiuyu77/Workbench2/releases/latest/download/SwiftToolchain.tar.gz`
—— 每次发版都会带这个资产，地址永久有效。

使用方式不变：工具链页 →「可安装组件」→ **Swift 6.4.3 工具链（iOS 原生）** →
下载后自动解到 `Documents/Workbench/Toolchain/swift-toolchain` 并用包内 ldid 补签。

版本 1.4.62（367）。

## 1.4.61 · Build366

**Swift 换成 iOS 原生版，并改成按需下载（内置会让 IPA 超过 2 GiB 上限）**

1.4.60 删掉 Swift 是错的，需求是「Swift 能编」。本版真正修好：

**根因**：CI 一直下载的 `SwiftToolchain.tar.gz` 是 **macOS 托管的 Swift**
（`LC_BUILD_VERSION platform=1(macOS)`、依赖 `@rpath/libSwiftDriverExecution.dylib`
与 `/usr/lib/libSystem.B.dylib`），iOS 上 dyld 必然报 Library not loaded。

**改法**
1. CI 改为拉 **iOS 原生** 的 Swift 6.4.3 工具链（`SHADOW-MAN-XY/swift-toolchain-ios`
   的 Actions 产物）：`platform=iOS`、`minos=16.0`、arm64、自带 iOS stdlib、纯命令行。
   artifact 的下载 URL 自带 SAS 签名，**不能**再带 Authorization 头（否则 401）。
2. 该产物解包 3.7 GB、压进 IPA 后 2.1 GB，**超过 GitHub Release 单文件 2 GiB 上限**
   （第一次 CI 实测 2113.3 MB 被拒）。因此改为 **不内置**：
   - CI 裁掉 macosx/watchos/tvos/xros/simulator/swift_static/share/lldb 与 `*.dSYM`
     后打成 `SwiftToolchain.tar.gz`，作为构建产物上传（artifact `SwiftToolchain`）；
   - 设备端「工具链 → 可安装组件 → Swift 6.4.3 工具链（iOS 原生）」按需下载，
     落到 `Documents/Workbench/Toolchain/swift-toolchain`，由安装器补签后使用。
   - 下载地址指向 `releases/download/swift-6.4.3-ios/SwiftToolchain.tar.gz`。
3. `runtimeEnvironment` 把 `swift-toolchain/usr/lib/swift/host` 与 `.../iphoneos`
   加进 `DYLD_LIBRARY_PATH` / `LD_LIBRARY_PATH` —— 编译器的 `@rpath` 库在这里，
   否则即使二进制正确也会 `Library not loaded`。
4. CI 增加 IPA 体积守卫（≥2 GiB 直接失败并给出实际字节数），避免又白跑一轮。

版本 1.4.61（366）。

## 1.4.60 · Build365

**Swift 工具链是 macOS 托管的（1.96 GB，设备上根本跑不起来）——移除**

自检报告里两处「[!!]」其实只有一处是真问题：

1. **`swiftc` 缺 `@rpath/libSwiftDriverExecution.dylib`**：这不是打包漏了文件，而是
   CI 里那份 `SwiftToolchain.tar.gz` 是 **macOS 托管的 Swift**（`usr/lib/swift-6.2/<platform>/`
   布局、依赖 `libSwiftDriverExecution` / `libSystem`），在 iOS 上永远 exec 不了。
   它占整包 **1,963.8 MB**（Toolchain 总计 3,441 MB 的 57%），而 `swift-toolchain/usr/bin/clang`
   还会因为 PATH 顺序被当成 clang 用（`/usr/lib/libSystem.B.dylib` 报错就是这么来的）。
   → 打包时**直接移除** `Toolchain/swift-toolchain`：IPA 从 1.09 GB 降到约 0.5 GB，
   解包占用从 3.4 GB 降到 1.4 GB，安装也会快很多。
   → `verify_toolchain.py` 不再要求 swiftc；下载列表隐藏 swift 组件（下了也跑不了）；
   健康检查把 swiftc 变成「不适用（Warn）」，工程含 .swift 时构建脚本给出明确提示。

2. **`ld64 --version` 报 unknown option**：那是 Apple ld64 不认识这个参数，**不是故障**。
   `libxar.1.dylib` 就在包内（`theos-root/usr/lib/libxar.1.dylib`），构建环境里 ld64 能正常
   加载并链接（自检里它已经跑起来了）。

另外（审计顺手修的）：
- 自检里的 `ldid -v`：它会打印版本后以 1 退出，现在按「输出含 Link Identity Editor」判为正常，
  不再报 [!!]。
- 工具链页每次刷新都会递归扫一遍 Documents 里的旧解包副本（3 万多个文件），加 30 秒缓存；
  清理操作后立即失效重算。

版本 1.4.60（365）。

## 1.4.59 · Build364

**make 真的跑起来了，卡在两处：Theos 的 vendor 目录 + shebang 解释器路径长度**

1.4.58 自检（设备）：

```
make SHELL=…/Toolchain/helpers/bash
==> Cleaning…
==> Error: The vendor/include and/or vendor/lib directories are missing.
   Please run …/bin/update-theos
make: *** [makefiles/master/rules.mk:84: before-all] Error 1
```

1. **vendor 目录**：Theos 的 `rules.mk:84` 检查 `$(THEOS)/vendor/include/.git` 与
   `vendor/lib/.git` 是否存在（正常安装里它们是子模块）。我们解包出来的运行时没有这两个
   `.git` 标记。构建时补齐：`vendor/include/.git`、`vendor/lib/.git`（空文件即可）。
2. **shebang 解释器路径被内核截断**：日志里
   `…/logos.pl: /private/…/usr/bin/pe: bad interpreter: Operation not permitted`
   —— 解释器写的是 `perl`，但只到 `pe` 就断了。XNU 对 shebang 解释器路径有长度上限，
   而我们 bundle 里 perl 的路径正好 **127 字节**，超限被截断。
   修法：在 App 沙盒根目录建一个**短软链** `$HOME/.wb/perl`（约 85 字节）与
   `$HOME/.wb/bash`，把所有脚本（`$THEOS/bin/*.pl`、`*.sh`，包括 logos.pl、
   gen-commands.pl、convert_xml_plist.sh、package_version.sh、fakeroot.sh）的 shebang
   改写成这两个短路径；`#!/usr/bin/env perl` 也一并归一到 `#!<短链>`（不再残留 ` perl` 参数）。
3. 自检里继续打印解释器短链与 vendor 状态，方便下次核对。

版本 1.4.59（364）。

## 1.4.58 · Build363

**自检报告读出来的四个问题：全在设备侧，逐个修**

1.4.57 的构建自检（设备实测）：

```
[ok]  bash rc=0 WBSHELLOK / make rc=0 / clang rc=0 / perl rc=0 / dpkg-deb rc=0
[!!]  ld64 rc=134  dyld: Library not loaded: @rpath/libxar.1.dylib      ← 原生探测没带 DYLD 环境，误报
[!!]  swiftc rc=134 dyld: Library not loaded: @rpath/libSwiftDriverExecution.dylib
logos.pl shebang = #!<...>/perl perl                                   ← /usr/bin/env perl 被改写坏了
make SHELL=/bin/sh → make: /bin/sh: No such file or directory          ← 自检脚本里没有 SPARK_TC
clang --version → dyld: Library not loaded: /usr/lib/libSystem.B.dylib ← PATH 先命中了 swift 的 clang
```

1. **自检脚本的 SHELL**：改成 `WB_SH=$(command -v bash)`（原来引用 `$SPARK_TC`，自检里没有这个
   变量 → 退化成 /bin/sh → make 的每条 recipe 都报 No such file or directory）。
2. **shebang 改写**：正确处理 `#!/usr/bin/env perl [-w]` —— 原来把 `env` 后面的 `perl` 当参数
   留下，写出 `#!<perl> perl`，内核报 bad interpreter。
3. **PATH 顺序**：`ollvm/bin` 排到 `swift-toolchain/usr/bin` 前面。Swift 工具链里那份 clang
   在设备上跑不起来（`Library not loaded: /usr/lib/libSystem.B.dylib`），而 make 只看 PATH 上
   叫 clang 的那份。
4. **构建脚本不再依赖 awk/date**：内存遥测 memwatch（每 15 秒一次 awk）直接删掉；SYSROOT
   选版本改成纯 bash 算术；`date` 缺失时退化成 0（以前会显示「失败（1796172182 秒）」）。
5. **自检原生探测**：ld64 / swiftc 改到脚本里（带完整构建环境）再测，避免 @rpath 误报；
   同时列出 awk / sed / grep / find / sort / date / tar / gzip 的可用性。
6. `fetch_ios_tools.sh` 增加 coreutils / gawk / sed / findutils / grep / tar / gzip，
   并补一个 `awk -> gawk` 别名（设备上的 Theos makefiles 会用 awk）。

版本 1.4.58（363）。

## 1.4.57 · Build362

**装上了，但 bash 被内核 SIGKILL（rc=137）—— 嵌套二进制缺 entitlements**

1.4.56 终于装上（fast path 生效），设备诊断：

```
root=…/Workbench.app/Toolchain  installed=1  version=…T22:49:14Z
helpers/bash exists=1 exec=1 size=844499
shellOK=0  shellError=bash rc=137          ← 128+9，SIGKILL
theos-full/bin/logos.pl exists=1 exec=0    ← 脚本没有可执行位
helpers/perl exists=0
```

`rc=137` 不是 EBADEXEC：`posix_spawn` 起来了，内核随后把子进程杀掉。原因是嵌套
二进制只有 ad-hoc 签名、**没有 entitlements**。TrollStore 自己的 `trollstorehelper`
也是用 entitlements.plist 签的 —— 平台二进制（platform-application / no-sandbox）
才允许在这个进程下被 exec。

1. **每个 Mach-O 都带 entitlements 签名**：`ldid -S entitlements.plist` 逐文件签
   （661 个），再跑 ct_bypass。主程序 / WorkbenchShare / spark-jitd 同样覆盖。
2. **可执行位**：`theos-full/bin/*`（logos.pl、dm.pl…）解包后是 0644，构建时统一
   chmod 0755；`helpers/*`、`ollvm/bin/*`、`theos-root/usr/bin/*` 一并处理。
3. **补 `helpers/perl`**：包里没有这一项，Theos 的脚本按 `helpers/perl` 找解释器；
   构建时软链到 `theos-root/usr/bin/perl`。
4. **入口合并**：环境自检从「工作台」列表移到「Theos 工具链」页的「诊断」分区
   （与构建自检同一页），工作台不再重复放一份。

版本 1.4.57（362）。

## 1.4.56 · Build361

**装不上的真因：TrollStore 对 Toolchain 里 600+ 个二进制逐个做 CoreTrust 绕过，卡在 clang**

1.4.55 的安装日志（trollstorehelper）：

```
ldid -s .../Payload/Workbench.app            → status 0
.../Toolchain/ollvm/bin/clang is binary
[/…/Toolchain/ollvm/bin/clang] Applying CoreTrust bypass...
[/…/Toolchain/ollvm/bin/clang] CoreTrust bypass failed!!! :(
trollstorehelper returning 185
```

也就是说 **App 根本没装上**（返回 185），跟「构建参数」无关。TrollStore 装包分两步：
先用 ldid 递归签名整个 bundle，再对**每个** Mach-O 做 CoreTrust 绕过（把签名换成
带假 Apple CMS 的那种，内核才允许执行）。我们包里 Toolchain 有 658 个二进制，
这一步在 `ollvm/bin/clang`（98 MB）上失败。

**改法：在 CI 里把「预签名」提前做完，让 TrollStore 走 fast path**

TrollStore 支持预应用：Info.plist 里声明 `TSPreAppliedExploitType`，
且该机型对该漏洞类型可用的，`signApp` 直接返回 0 —— 安装时只解包，不再逐文件签名。

CI 流程（新增步骤，产物不变大）：

1. `brew install libplist openssl`；用 Procursus **ldid** 源码编译出 macOS 可执行版；
2. 用 ChOma（TrollStore 同款实现）编出 **ct_bypass**；
3. `build.py` 在打包前：
   - `ldid -s Workbench.app`（每个 Mach-O 得到 SHA1 主 CD + SHA256 备用 CD，ct_bypass 要求后者）；
   - `ldid -S entitlements.plist` 给主程序 / WorkbenchShare / spark-jitd 补回 entitlements；
   - 对每个 Mach-O 跑 `ct_bypass -i <file> -r`，**任何一个失败就让构建失败并把输出打出来**；
   - 校验主程序 entitlements 还含 platform-application / no-sandbox / get-task-allow；
   - Info.plist 写 `TSPreAppliedExploitType = 2`（CMS_SIGNERINFO_V1，iOS 15–17 可用）。
4. 预签名完成后不再跑 macOS codesign（否则会把绕过签名覆盖掉）。

顺带修：`strip_macho_signatures.py` 把 LC_CODE_SIGNATURE 改成 LC_NULL 时写死了
cmdsize=24（实际是 16），会让 sizeofcmds 与命令长度差 8 字节，ldid 追加新命令时重叠。

版本 1.4.56（361）。

## 1.4.55 · Build360

**两个「脚本型工具」是构建起不来的真凶 + 构建自检**

### 1. `bin-lld/ld64` 是 `#!/bin/bash` 脚本 —— iOS 没有 /bin/bash

clang 链接 dylib 时会调 `ld64`（PATH 里的 `BundledToolchain/bin-lld/ld64`），
而它此前是 CI 里用 heredoc 生成的 **shell 脚本**，首行 `#!/bin/bash`。
iOS 沙盒里没有 `/bin/bash`，内核 exec 直接失败 —— 表现为链接阶段
「cannot execute / No such file or directory」，所有工程都过不去。

现在改为 **编译成 arm64 Mach-O**：`scripts/ld64_shim.c`，CI 用
`xcrun --sdk iphoneos clang -arch arm64` 编出 `bin-lld/{ld,ld64}`，
运行时 execv 转交 `swift-toolchain/usr/bin/ld64.lld`，只过滤 `-adhoc_codesign`。
构建脚本也加了保护：如果某个旧包里的 `bin-lld/ld64` 仍是 `#!` 脚本，就不再放进 PATH。

### 2. `bin-ccache/clang` 也是 `#!/bin/sh` 脚本

构建脚本看到 `bin-ccache/clang` 存在就把整个目录放到 PATH **最前**，
于是 `clang` 变成不可执行的脚本 —— 第一个编译单元就失败。
新包不再生成 bin-ccache（ccache 本体仍随包提供），构建脚本也忽略残留目录。

### 3. 链接器没被真正用上（PATH 顺序）

`pathPrefixForProfile` 把 `theos-root/usr/bin` 排在 `bin-lld` 前面，而
theos-root 里的 Apple `ld64-951.9` 对 clang 23 的产物太旧。现在 `bin-lld`
（Mach-O shim → `ld64.lld` 21）排最前；旧包里如果还是 `#!` 脚本则自动跳过、不放进 PATH。

### 4. `make` 的默认 SHELL 是 /bin/sh

GNU make 忽略环境变量里的 SHELL，必须用命令行变量指定。iOS 不保证
`/bin/sh` 存在，现在统一传 `make SHELL=<工具链 helpers/bash>`（回退
`theos-root/usr/bin/bash` → `/bin/sh`）。

### 5. 构建自检（工具链页新入口）

一次跑完「探测 + 真实编译」，不用再猜：

1. **进程内探测（不经过 shell）**：`posix_spawn` 逐个执行
   `bash / make / clang / ld64 / ldid / perl / dpkg-deb / swiftc`，
   记录 rc、是否存在、输出首行 —— shell 起不来也能看到 errno。
2. **真实构建**：在 `Documents/Workbench/buildcheck` 生成最小 Theos 插件，
   用与正常构建相同的环境跑 `make SHELL=… clean package FINALPACKAGE=1`。
3. **报告**：自动判断最可能根因，写 `Documents/Workbench/buildcheck.log`，
   弹窗可「复制报告」。

顺带：构建脚本不再设 `LC_ALL=en_US.UTF-8`（设备上没有该 locale，
每次起 bash 都会打 setlocale 警告，真错误被淹没）。

版本 1.4.55（360）。

## 1.4.53 · Build358

**包内布局下 Logos 脚本的 shebang 没法改 —— 把 $THEOS/bin 镜像到可写层**

1.4.51/1.4.52 工具链在 App 包里（只读）。这也让之前的一项修复失效了：
Theos 的 `bin/logos.pl`、`dm.pl` 等脚本 shebang 常见 `#!/usr/bin/perl`，
沙盒里没有 `/usr/bin/perl`，exec 直接 ENOENT；原来的做法是在自检里把 shebang
改写成工具链里 perl 的绝对路径 —— 但包内只读，写不进去，`.xm/.x` 工程会
在 Logos 预处理这一步失败。

1. **`writableTheosPath` 不再把 `bin` 做成软链**：改成真实目录，
   脚本（`#!` 开头且 < 2 MB）复制一份到 `Documents/Workbench/Toolchain/theos-runtime/bin`，
   其余文件仍是软链（不占空间）。复制出来的脚本可写，shebang 才能改。
2. **shebang 在镜像时立刻改写**：复制脚本后马上把 `#!/usr/bin/perl` 换成工具链里
   perl 的绝对路径（保留 `-w` 之类参数），不依赖自检是否被触发 ——
   升级安装时工具链指纹没变，自检不会自动跑。
   自检 ⑩ 保留为兜底，判定改成「看 shebang」而不是「看 .pl 扩展名」
   （`logos`、`dm` 这类没扩展名的脚本同样处理），先做体积/魔数检查。
3. **覆盖层重建**：包路径变化（重装 App）后，旧覆盖层里的失效软链与旧脚本副本
   会一起清掉（`sdks/` 保留，里面可能是用户下载的 SDK）。

版本 1.4.53（358）。

## 1.4.52 · Build357

**工具链回到 bundle 之后，把「Documents 可写」的旧假设全部清理干净**

1.4.51 的 CI 编译是通过的（IPA 998.5 MB / 39,703 条目），但挂在「核验 ipa 内容」：
workflow 还在 `test -f Workbench.app/Toolchain.tar.gz`。本轮把发版链路和只读 bundle
带来的连带问题一起修掉，详见 `docs/AUDIT-1.4.52.md`。

1. **CI（阻断发版）**
   - 核验步骤改为检查 `Toolchain/` 目录 + `Toolchain.version` + `helpers/bash` 执行位，
     并跑 `scripts/verify_toolchain.py build/device/Workbench.app`；
   - Release job 超时 15 → 60 分钟（资产从 ~585 MB 变成 ~1.0 GB）。
2. **构建**：删掉「先给 656 个 Mach-O codesign，再整体剥签名」的死重活
   （剥签名是 TrollStore 安装的前提，先签纯属白跑）。
3. **只读 bundle 适配（自检）**：包内工具链运行期只读，以前 chmod / 补签 / 复制 SDK /
   移动目录 / 清悬空链接全在往 bundle 里写，静默失败还会谎报「已修复」。
   现在 `SPIsInAppBundle()` 区分来源：只读只校验并给出「重装 App」的结论，
   可写（Documents 解包 / 导入）才执行全部修复。
4. **SDK 注入改到可写覆盖层** `$THEOS/sdks`（软链优先），不再往 `theos-full/sdks` 复制；
   完整性检查同时覆盖覆盖层与包内两处。
5. **自检日志** `selfheal.log` 改到 `Documents/Workbench/`（原来写在只读的 Bundle 容器，从未落盘）。
6. **自检不再空转重装**：关键文件缺失时，包内布局直接报「请重装 App」，不再走一遍
   注定空操作的重新展开。
7. **组件页「移除 SDK」**：改为删 `$THEOS/sdks` / `theos-runtime/sdks` / 包内 `sdks`，
   bundle 布局下点了才有反应。
8. **清理旧解包副本**：不再误删 `theos-runtime`（可写 THEOS 覆盖层，含下载的 SDK），
   也不再要求 `.installed` 存在（新装用户同样能清出 1~2 GB）。
9. **工具链页**：bundle 布局下不再出现空操作的「重新展开」——主按钮改为
   「自检并修复 / 立即自检 / 查看修复建议」，次按钮改为「复制诊断」；
   版本号在首次自检前也能显示包内指纹。
10. **健康检查**：内置 SDK 判定不再写死 16.5 + `usr/include/stdio.h`，
    按四个候选目录找带 `SDKSettings` 的 SDK，并列出实际可用版本。

版本 1.4.52（357）。

## 1.4.51 · Build356

**构建起不来（第三次修复）：数据容器里的二进制根本不允许执行**

1.4.50 的真机诊断证明解包已经成功（`installed == bundled == 10:16:56Z`），
`theos-full/bin/logos.pl` 的执行位也补上了，但：

```
shellOK=0  shellError=bash rc=-1（posix_spawn 失败 rc=85 (Bad executable)）
```

也就是说 —— **补签之后仍然不能执行**。这不是签名没补上，而是 iOS 对「从数据容器
（Documents）执行 Mach-O」本身的限制：只有随 app bundle 一起在安装时被 TrollStore
签名的那批二进制能跑。1.4.34 及更早的布局（工具链平铺在 `Workbench.app/Toolchain/`）
能编译，正是因为它走的是 bundle 签名；1.4.35 改成 `Toolchain.tar.gz` 解包到 Documents
之后，这条路就断了。

**改回「工具链放在 app bundle 里」**：
- `scripts/build.py`：不再打 `Toolchain.tar.gz`，`Workbench.app/Toolchain/` 直接进包，
  只在包根写 `Toolchain.version` 指纹。
- `SPToolchainInstaller.installRoot`：包内有目录版工具链时**优先使用它**，
  Documents 只作为可写目录（下载的组件仍放那里）。
- 代价：IPA 从 ~585MB 回到 ~1.05GB，TrollStore 安装时要把 656 个 Mach-O 逐个 `ldid -s`
  （几分钟）。这是唯一验证过能真正编译的方式。
- 保留上一轮的补签能力：下载的组件仍需要用包内 ldid 补签（它们同样在 Documents 里，
  能不能跑取决于设备策略，页面会显示实际执行结果）。

工具链页同步显示来源（`App 内置（随安装签名）` / `Documents 解包`），
并且包内是目录时不再显示「展开/过期」状态——没有展开这件事。
另外，`Documents` 里那份旧解包副本（约 1.2GB）现在完全用不到了，页面「关键文件」
末尾会多一行「清理旧解包副本」，点一下释放空间（带 `.installed` 的组件目录会保留）。

版本 1.4.51（356）。

## 1.4.50 · Build355

**为什么装了 1.4.49 还是不行：自动展开是死代码**

1.4.49 的诊断输出暴露了关键事实：`installed=2026-11-30T03:53:51Z` 而
`bundled=2026-11-30T09:21:53Z` —— 包里的新工具链**从来没被展开过**，用户一直停在
第一次装坏的那份上。原因在 `AppDelegate`：

```objc
- (BOOL)application:didFinishLaunchingWithOptions: {
    TFAIBackgroundRegister();
    return YES;                       // ← 这一行后面全是死代码
    dispatch_async(..., ^{ [self autoInstallBundledToolchain:application]; });
}
```

`autoInstallBundledToolchain`（版本指纹比对 + 解包 + 补签 + 自检）一次都没执行过。
所以 1.4.49 做的补签修复根本没有机会跑。

1. **修复死代码**：把后台展开移到 `return YES` 之前。
2. **工具链页真正重做**（上一版只是把表格分了组，不是重做）：
   - 顶部状态卡：28pt 图标 + 21pt 状态 + 说明 + 进度条 + 主按钮（展开 / 立即修复 / 重新展开）
     + 次按钮（自检并修复）；状态区分「未安装 / 需要展开（版本不一致）/ 需要修复（shell 不能执行）/ 已就绪」。
   - 主按钮按状态自动切换：版本过期 → 展开；shell 不能执行 → 补签；正常 → 重新展开。
   - 关键文件区：每行显示「缺失 / 文件在但不可执行 / 可执行」+ 大小 + 路径，红黄绿图标。
   - 右上角「复制诊断」不再藏在二级菜单里。
   - footer 直接显示最近一次 shell 执行失败的原因（rc + 输出首行）。
3. **补签结果落进诊断**：`shellError` 记录每个候选 shell 的 rc 与输出，页面/复制文本都能看到。
4. **Theos 脚本执行位**：`theos-full/bin/*`（logos.pl 等）解包后是 0644，make 直接 exec 会
   Permission denied。安装与自检都会补 0755。
5. 安装验收的 SDK 目录补上 `theos-full/sdks`（原来只查 `sdks/`，布局不同会误删刚解开的工具链）。

版本 1.4.50（355）。

## 1.4.49 · Build354

**构建起不来：工具链二进制不能执行（errno 85）+ 工具链页重做 + SDK 显示修复**

按设备日志（workbench.log / startup / selfheal）定位到四个独立问题，详见
`docs/AUDIT-TOOLCHAIN-1.4.49.md`。

1. **`helpers/bash` exec 报 EBADEXEC(85)**：1.4.35 起工具链在 `Toolchain.tar.gz` 里，
   TrollStore 安装时签不到包内这些二进制，而解包后又不再跑 ldid 补签 —— 文件在、执行位在，
   内核就是不让执行，于是所有构建与版本探测全部失败。
   - 打包时把 `ldid` 复制到 `app/bin/ldid`（TrollStore 会给整个 bundle 补签，这份一定能跑）；
   - 解包后用它在**进程内**逐个补签（先 bash 与 ldid，再其余 656 个 Mach-O），签完真跑一次
     `bash -c` 验证；
   - 组件下载的补签同样改成本进程内直接 spawn ldid（原来走 shell，shell 坏了就静默失败）；
   - 启动时后台自检：老版本装好的工具链不会重新展开，这里自动补签一次。
2. **`resolveShell` 把「没找到」永久锁死**：`dispatch_once` 一旦在工具链展开前执行过，
   之后即使 bash 已经落盘也永远返回 `/bin/sh`（沙盒里不存在）——日志里那一串
   `子进程启动失败：/bin/sh（errno 2）` 就是它。改为加锁重扫（2 秒节流），只缓存成功路径。
3. **解包没有大小校验**：写入磁盘不比对 `archive_entry_size`，空间不足/IO 错误会留下
   「半个二进制」，一 spawn 就是 EBADEXEC。现在逐条目校验；并在删除旧工具链**之前**检查
   可用空间（< 1.2GB 直接拒绝）。
4. **编译 SDK / 最低系统显示「配置有误」**：`SDKResources` 只认旧的包内 `Toolchain/sdks`，
   工具链搬到 Documents 后永远找不到。现在按实际布局探测（`theos-full/sdks` 等），完整性
   只认 `SDKSettings.json/plist`；请求版本不存在时回退到已安装的最高版本，选择器列出真实
   已安装版本。

5. **「编译 SDK」设置以前是摆设**：所有构建入口都传 `nil`，`SPToolchain` 一律取「最高版本」。
   现在按默认构建设置里选的版本找 SDK；`SPToolchain` 的完整性判据原来还要求 `usr/include`，
   与自检（只认 SDKSettings）不一致，导致一会儿「已安装」一会儿「未找到 SDK」——已统一。

**工具链页重做**：状态卡（已就绪/需要修复 + 版本 + 空间）、关键可执行文件逐项状态
（缺失 / 文件在但不可执行 / 可执行 + 大小）、重新展开 / 只补签 / 复制诊断信息。

版本 1.4.49（354）。

## 1.4.48 · Build353

**清理弃用告警 + 局域网工作台加固**

1. **文件选择器迁移到 UTType**（`WBReverseController`）：`initWithDocumentTypes:inMode:`
   自 iOS 14 起弃用；App 里其它 4 处早已改成 `initForOpeningContentTypes:asCopy:`，只有逆向
   工作台漏了。`asCopy:YES` 与原来的 Import 语义一致（拷贝进沙盒，不动原文件）。
2. **终端快捷键按钮改用 UIButtonConfiguration**（`TFAIISHTerminal`）：`contentEdgeInsets`
   自 iOS 15 起弃用（有配置时会被忽略）。改为 `plainButtonConfiguration` + `title` +
   `titleTextAttributesTransformer`，保持等宽 13pt、左右 9pt、44pt 高；键盘按钮会动态改
   标题，改为同步更新 `configuration.title`（否则标题不会变）。
3. **远端工作台路径加固**（`SPRemoteServer`）：
   - `resolve:` 原来只做字符串前缀比较、也不解析软链：工程里放一个指向外部的软链就能
     读写 root 之外；`/…/projects-evil` 也会被当成 `/…/projects` 里面。现在先拒绝最后
     一段是软链的路径，再按**解析软链后的真实路径**判断「等于 root 或在 root/ 内」。
   - POST 请求体加 8MB 上限，且在读取之前判断：一个 `Content-Length: 999999999`
     就能把 App 内存吃干。

版本 1.4.48（353）。

## 1.4.47 · Build352

**修好「补签」一步永远不执行**

`SPBuilder` 生成的签名命令里写的是 `\(` / `\)`。C 字符串里这是未知转义：clang 只报一句
`unknown escape sequence`，然后把反斜杠吃掉 —— shell 实际收到的是
`find ... -type f ( -name ... )`，`sh` 直接语法错误；错误又被 `2>/dev/null` 吞掉，
所以「补签（ldid -S）」这一行从 1.4.38 起就没有真正执行过，构建出的 dylib 一直没签名。
改为 `\\(` / `\\)`，生成结果恢复为 `\( ... \)`（已用脚本回放确认）。

顺带清掉 `SPSession` 里一句空操作 `r.launchError = nil`（触发 nonnull 编译告警）。

版本 1.4.47（352）。

## 1.4.46 · Build351

**代码审查：子进程 / JIT 链路四处真缺陷 + 定时器泄漏**

本轮按「先读代码、再改」的方式审查了 SPSession / SPBuilder / SPToolchainInstaller /
SPProcessGuard / SPJITService / ArchiveImport 等核心路径，修掉 5 类会真实咬人的问题，
并把其中两类补进静态检查（下次改坏会直接失败）。

1. **pipe 失败时 close 未初始化的 fd**（`SPSession.launch`）
   `int pfd[2], efd[2];` 未初始化；`pipe(pfd)` 自己失败时数组里是栈上的随机值，
   失败清理却照常 `close(pfd[0])`。轻则关掉 App 自己的 socket / 文件句柄（随后网络、
   写文件随机失败），重则关掉 stdin/stdout。现在数组初始化为 `-1`，并且 `efd` 也做同样清理。

2. **spawn 降级链把原 argv 直接交给 /bin/sh**（`SPSession.launch`）
   指定二进制起不来时会退到 `/bin/sh`，但传的是原 argv：`sh` 会把 `argv[1]` 当脚本文件。
   - 有参数时 → 参数被当脚本执行（莫名语法错误）
   - 无参数时 → `sh` 去读 stdin，EOF 后 **exit 0**：明明没跑起来的命令变成「成功」
   现在按类型构造 argv：`#!` 脚本 → `sh <脚本> <参数…>`；shell 本身 → `sh <参数…>`；
   普通二进制 → `sh -c 'exec "$0" "$@"' <二进制> <参数…>`（失败会带真实 errno 与
   126/127 退出码，不再静默成功）。不存在的候选 shell 也会跳过。

3. **临时构建脚本可能永远不删**（`SPSession.runShell`）
   以前靠包装 `onFinish`/`internalCompletion` 来删 `wb-exec-*.sh`；调用方在 `runShell`
   之后设置回调会把包装整个覆盖掉，临时脚本就留在 tmp 里（每构建一次留一个）。
   改为 `cleanupPaths` 登记 + `finishNotifying` 统一删除，与调用方怎么设回调无关。

4. **重复创建 NSTimer 未 invalidate**（4 处）
   `TFAIISHub` / `TFAIBuildQueue` / `DXRemoteSettings` 的 `viewWillAppear`、
   `StudioEditor` 构建完成的 0.35s 刷新定时器：连续进入或连续构建时旧 timer 不会被
   回收，多个 timer 同时刷新（耗电、列表重复 reload、控制器不释放）。
   现在创建前先 `invalidate`。

5. **JIT helper 通信没有超时**（`SPJITService.sendCommand`）
   `read()` 是阻塞的：helper 卡住（accept 后不回话）时探测线程永久挂起，而
   `SPJIT.probe` 的 `_probePending` 只有探测返回才复位 —— 之后整个进程里 JIT 状态
   再也不会刷新（界面一直「检测中」）。
   现在 socket 设 3 秒收发超时，`write` 处理部分写入与 EINTR；超时按失败处理并
   把服务状态置为失败（下次探测会重新拉起 helper）。

**静态检查新增两项**（`scripts/lint_objc.py`，E 级仍会让 CI 失败）

| 检查 | 等级 | 说明 |
|---|---|---|
| `pipe` 的 fd 数组未初始化就 `close` | E4 | 会误关无关 fd，故障随机且难复现 |
| 重复创建 `NSTimer` 未先 `invalidate` | W5 | 旧定时器继续跑，泄漏 + 重复刷新 |

E4 用 1.4.45 的 `SPSession.m` 回放验证过能命中；W5 在当前代码上 0 命中（4 处已修）。

**审查过、确认没问题的点**（记录备查，见 `docs/AUDIT-1.4.46.md`）：
`TFAIBinary` 的十六进制解析（已有成对校验）、`TFShareTransfer` 的文件名解析（有长度
守卫）、`SDKResources` 的版本号截取（前后缀已限定长度）、`ArchiveImport` 的解包路径
（拒绝 `..`、软链、硬链）、`runSyncShell` 的主线程防护、`SPBuilder` 的产物导出已移出
主线程。

版本 1.4.46（351）。

## 1.4.45 · Build350

**代码质量：新增静态检查 + 修真实缺陷**

`scripts/lint_objc.py`（零依赖，已接入 CI，E 级问题直接失败）：

| 检查 | 等级 | 说明 |
|---|---|---|
| 同一 `@implementation` 内重复实现同一选择器 | E1 | 后者覆盖前者，行为不可预期 |
| `NSString` 用 `==` 比较 | E2 | 概率性失效，极难复现 |
| 头文件声明但全仓无实现 | E3 | 调用即 `unrecognized selector` 崩溃 |
| block 强捕获 self 赋给属性 | W1 | 循环引用，控制器不释放 |
| 方法体 > 150 行 | W2 | 难维护 |
| `error:NULL` | W3 | 吞错，失败无现场 |
| 硬编码 `/Users` `/root` 路径 | W4 | 真机必然失败 |

全仓跑完结论：**E 级 0 个**（197 个源文件 / 21.5k 行）。E3 的 3 个命中都是误报，已让检查脚本认识它们：`TFAIContinuedCompatibility.h` 是 iOS 26 系统 API 声明（打了 `lint:external` 标记）、`Contracts.h` 是 `@protocol` 契约。

同时修的两处真问题：

1. **构建日志 O(n²)**：`CompilerController` 的 `onLine` 每条日志都 `stringByAppendingFormat` 改一次 `UITextView.text`，几千行的 Theos 构建会明显卡顿，且文本无限增长。改为攒批刷新（≤0.25s 一次）、总量封顶 200KB 保留尾部、`onFinish` 前强制 flush；顺手去掉了一层多余的 `dispatch_async(main)`。
2. **选择器解析写对了**：检查脚本第一版把 `-tableView`（getter）与 `-tableView:numberOfRowsInSection:` 当成同一个方法，产生 109 条假阳性；现在按 `@implementation` 分块 + 解析完整 keyword 段，只报真问题。

版本 1.4.45（350）。

## 1.4.44 · Build349

按真机自检结果（23 项全通过）+ 用户反馈修四处：

1. **补齐 `helpers/perl`**：上游 `BundledToolchain` 里没有这个文件（`theos-root/usr/bin/perl` 倒是有）。自检现在优先建软链、失败再复制，并在报告里写「补齐 helpers/perl」。
2. **「当前版本」整列显示未安装**：`WBVersionProbe` 靠 `clang --version` 这类命令取版本，子进程一失败就退回字符串「未安装」，看起来像没装。现在命令无输出时按工具名探测实际二进制路径，存在就显示「已安装（版本读取失败）」。
3. **SDK「不完整」误报**：判据原先要求 `usr/include` 存在，但不同版本 SDK 的头文件布局不同（很多是指向 InsideSDK 的软链或没有该目录）。改为只认 `SDKSettings.json` / `SDKSettings.plist`，缺这两个才算坏。
4. **清理 dylix 时代残留的编译 SDK 设置**：`StudioSDKVersion` 里可能存着 `14.5` / `26.0` 这类内置工具链里不存在的值，界面会显示「（未安装）」且构建直接失败。启动时按 `theosPath/sdks` 实际目录校正一次，取版本号最大的那个。

版本 1.4.44（349）。

## 1.4.43 · Build348

**按真机日志（quickbuild/selfheal）修的三处**

日志实证：`无法启动 sh：No such file or directory`、`缺少 helpers/perl`、`SDK 不完整：iPhoneOS16.5.sdk`。

1. **shell 候选要验证，不只看 +x**：`resolveShell` 以前只要 `isExecutableFileAtPath` 就采用。若候选是 `#!` 脚本（解释器 `/bin/sh` 在沙盒不存在）或解压截断的 0 字节残骸，`posix_spawn` 直接 ENOENT，而报错只有「无法启动 sh」——完全看不出根因。
   - 新增 `+validateShellCandidate:`：体积 < 4KB 跳过、读前两字节判断 `#!` 跳过；
   - 候选补 6 个：`theos-root/usr/bin/bash`、`theos-root/bin/bash`、`usr/bin/bash`、`ios-tools/usr/bin/bash`、`ios-tools/bin/bash` 等；
   - 每个被跳过的候选都写日志，带原因。
2. **SDK 残缺自动重装**：以前只报「SDK 不完整」；而包内 SDK 就在 `Toolchain.tar.gz` 里，只能整包重装 —— 现在自检命中即触发重装，不用用户自己点。
3. **脚本 shebang 重写（第 ⑩ 项）**：Theos 的 `bin/*.pl` 常写死 `#!/usr/bin/perl`，沙盒无此路径 → make 调 logos 时 ENOENT。自检找到真实 perl（`theos-root/usr/bin/perl` 等）后，把 `bin/*.pl` 与 `/bin/sh` 系列的 shebang 改写为绝对路径。

版本 1.4.43（348）。

## 1.4.42 · Build347

1. **失败诊断顺序修正**：规则表里 `sdk` 排第 3，几乎任何带 SDK 的日志都会被它吃掉，后面的 `library not found`、`undefined symbols`、签名、内存不足全部不可达。改成「具体在前、笼统在后」，并补 5 条新规则：`make: command not found`、`permission denied: make`、`chosen sysroot does not exist`、`ldid: command not found`、`no space left on device`，每条都直接指向「设置 → Theos 工具链 → 扳手」。
2. **自检增加空间检查（第 0 项）**：可用空间 < 1.2 GB 时提示「可用空间仅 x.x GB（建议 ≥1.5 GB）」——展开约 550MB、重装峰值 1.1GB，空间不足会让解压静默截断，表现正是「关键文件缺失」。

版本 1.4.42（347）。

## 1.4.41 · Build346

**修复链补三个盲点**

1. **工具链换了不生效**：`autoInstallBundledToolchain` 只要 `isInstalled` 就 return，App 升级带了新工具链也永远停在第一次装的那份。现在打包时在包根写 `Toolchain.version`（tar.gz 里的 manifest 读不到），启动时比对指纹，不同就自动重新展开。
2. **SDK 坏包检测**：`theos-full/sdks/*.sdk` 存在但缺 `SDKSettings.json`（或 `usr/include`）时，自检直接报「SDK 不完整：xxx（重新导入）」，而不是让 make 抛一句 `chosen SYSROOT does not exist`。
3. `bundledVersion` 公开到头文件，供启动逻辑判断。

版本 1.4.41（346）。

## 1.4.40 · Build345

**修复能力扩展（自检从 5 项到 8 项）+ 手动入口**

1. **旧版嵌套目录**：1.4.34 及更早的坏包会解成 `Toolchain/Toolchain/…`，占着 550MB 又让检测全空。现在检测到内层有 `theos-root` 且外层没有时，把子项逐项搬到外层、删掉内层，回收空间。
2. **悬空符号链接**：`ollvm/bin/clang++` 这类相对链接在目标被删后会变成死链，`find`/`ldid` 扫到直接报错；现在逐个 `destinationOfSymbolicLink` 校验，死链删除。
3. **关键入口点名**：`helpers/bash`、`helpers/perl`、`theos-root/usr/bin/perl` 缺哪个就写哪个（子进程与 Theos 构建的硬依赖）。
4. **修复日志落盘**：结果追加到 `Documents/Workbench/selfheal.log`，一行一次（时间 / OK|FAIL / 动作清单），反馈问题时直接发这个文件。
5. **手动入口**：`设置 → Theos 工具链` 右上角新增扳手按钮「自检并修复」，进度显示在标题，结束后弹窗列出具体修了什么。

版本 1.4.40（345）。

## 1.4.39 · Build344

**新增：工具链自检 + 自动修复**（`SPToolchainInstaller -selfHealWithProgress:completion:`）

首启展开完成后立即自检，发现问题就地修，不再只丢一句 warn 让用户自己猜：

1. **可执行位丢失** → 对 `helpers`、`bin`、`usr/bin`、`ollvm/bin`、`theos-root/usr/bin`、`reverse/bin`、`ios-tools/usr/bin` 全量补 `chmod 0755`（TrollStore 装包后 zip 解出的文件经常没有 +x，直接导致 `make: Permission denied`）。
2. **`theos-full/makefiles` 缺失**（平铺打包常见）→ 从根目录的 `makefiles` 整份复制重建。
3. **SDK 未注入** → 顶层 `sdks/` 里的 SDK 复制进 `theos-full/sdks`。
4. **`ldid` 不在标准位置** → 四个候选路径逐个探测，缺了就在报告里明确写出来。
5. **关键文件仍缺（make / common.mk）** → 自动重装整包，再跑一轮修复。
6. 修复结果汇总进启动日志 `[selfheal] 完成 -> 恢复可执行位 N 个；注入 SDK 1 个`。

顺带修 `TMCBundleAudit`：包内是 `Toolchain.tar.gz` 时不再对 `Toolchain/…` 条目报「缺资源」。

版本 1.4.39（344）。

## 1.4.38 · Build343

1. **补签表达式优先级错误**：`find .theos/obj -name '*.dylib' -o -name '*.app' -prune` 里 `-o` 把条件切成两半，实际只匹配 dylib，`.app` 的 prune 分支永远不成立；且只扫 `.theos/obj`，staging 目录 `.theos/_` 完全没签。
   - 改为 `find .theos/obj .theos/_ -type f \( -name '*.dylib' -o -path '*/MacOS/*' \)`，dylib 与 app 内主二进制都覆盖。
2. 版本 1.4.38（343）。

## 1.4.37 · Build342

1. **修构建环境变量：`SPARK_ROOT` 探测判据过期**。脚本原先只认 `usr/bin/clang-16` 或 `usr/lib/llvm-16/bin/clang`，而当前工具链主力是 `ollvm/bin/clang`，探测失败后落到兜底分支，PATH 指向 `$SPARK_TC/usr/bin` 等并不存在的目录 → `make`/`ldid`/`perl` 全部 "command not found"。
   - 判据追加 `usr/bin/make`、`usr/bin/ldid`；
   - 另外按存在性把 `theos-root/usr/bin`、`ollvm/bin`、`bin-lld`、`bin`、`helpers`、`swift-toolchain/usr/bin`、`ios-tools/usr/bin`、`theos-full/bin` 逐个补进 PATH。
2. 版本 1.4.37（342）。

## 1.4.36 · Build341

1. **修「解压出来的二进制无法执行」**：工具链进压缩包后 TrollStore 不再签名，而未签名的 `helpers/bash`、`ldid` 在设备上连 exec 都会失败（`/bin/sh` errno 2 → 所有子进程起不来，补签也成了鸡生蛋）。现在打包前用 `codesign --force --sign -` 给 Toolchain 内全部 Mach-O 签好 ad-hoc 签名。
2. 1.4.35 已修压缩包多一层 `Toolchain/` 前缀；两者配合后首启解压即可直接跑工具链。
3. 版本 1.4.36（341）。

## 1.4.35 · Build340

1. **修「工具链展开完成、bin 0 个」**：打包时用了 `tar -C <app> Toolchain`，压缩包里多了一层 `Toolchain/` 前缀，首启解到 Documents 后变成 `Documents/.../Toolchain/Toolchain/...`，于是所有工具都判定缺失、`resolveShell` 只能回退 `/bin/sh`（errno 2）。改为 `tar -C <app>/Toolchain .`，解压即平铺。
2. **环境自检改用实际安装目录**：工具链现在是 `Toolchain.tar.gz` + 首启解到 Documents，健康检查不再只看 `Workbench.app/Toolchain`。
3. 版本 1.4.35（340）。

## 1.4.34 · Build339

1. **工具链改为包内压缩包（方案 1）**：`Toolchain/` 打包成 `Toolchain.tar.gz` 放进 App，包内不再有 ~660 个 Mach-O。TrollStore 的 `ldid -s` 与 CoreTrust bypass 只需处理 App 本体和 Share Extension，安装时间从数分钟降到十几秒，也彻底避开 `sputn` 断言与 `ct_bypass failed (185)`。
2. **首启自动展开**：`AppDelegate` 启动后在后台把压缩包解到 `Documents/Workbench/Toolchain`，并用包内 `ldid -S` 给解出的二进制补签（ad-hoc，entitlement 不高于主 App）。
3. 版本 1.4.34（339）。

## 1.4.33 · Build338

1. **修 TrollStore 安装 `ldid.cpp(529) stream.sputn` 断言（返回 175）的真正原因**：`codesign --remove-signature` 对**由 ldid 签过的**二进制会静默失败，这些文件仍带 LC_CODE_SIGNATURE，TrollStore 对整包执行 `ldid -s` 时扩容签名区失败。
2. 新增 `scripts/strip_macho_signatures.py`：按 Mach-O 结构直接截断到 `dataoff` 并把 LC_CODE_SIGNATURE 清零，支持 thin 与 fat（含 fat64）。构建时用它替代 codesign 剥离，再重新签名 helper / Share Extension / 主程序。
3. 版本 1.4.33（338）。

## 1.4.32 · Build337

1. **放弃方案 B（busybox）**：移除 `scripts/fetch_busybox.sh` 与对应 CI 步骤，执行层回到「原生优先 + iSH 兜底」。
2. **修临时构建脚本的两个隐患**：
   - 文件名改为 `wb-exec-<pid>-<seq>-<时间>.sh`，同一秒内并发不会再互相覆盖；
   - 删除时机从「固定 5 秒后」改为「会话 onFinish / internalCompletion 之后」——系统繁忙时子进程晚读到脚本也不会因文件已被删而报 `No such file or directory`。
3. **裸命令名按 PATH 解析**：`posix_spawn` 不做 PATH 搜索，而 AOJIT 直连与脚本包装会传 `clang` 这类裸名，之前会 ENOENT；现在先解析成绝对路径再 spawn。
4. 版本 1.4.32（337）。

## 1.4.31 · Build336

1. **修「构建起不来 / 一直转圈」的真凶：SPSession 提前释放**。`SPBuilder` / `SPNativeExec` 调用 `runShell:` 后并不保存 session，而内部回调全是 `__weak`，对象一旦释放就再也没有 `onFinish`。现在运行期间 `keepAlive` 自持有，结束后解除。
2. **修 `resolveShell` 永久缓存 `/bin/sh`**：首次调用若发生在工具链尚未落盘时，会把兜底 `/bin/sh` 永久缓存，之后所有子进程都在沙盒里起不来。现在兜底值不缓存，且缓存路径失效时自动重新解析。
3. **JIT helper 加固**：spawn 时设置独立进程组 + SIGPIPE 默认处理；失败日志改用 `posix_spawn` 的返回码（`errno` 在该 API 上不可靠）。
4. 版本 1.4.31（336）。

## 1.4.30 · Build335

1. **子进程统一继承 501**：移除 persona 提权（TrollStore 非越狱下子进程拿 root 也没有意义，反而会让失败形式变成"被内核杀掉"）。`SPProcessGuard.preferredIdentity` 恒返回继承，`applyRootPersonaToAttr` 直接返回 NO，JIT helper 也改为普通 spawn。
2. **下载的二进制自动 ldid 补签**：组件解包成功后，用包内 `ldid -S` 对该目录所有可执行 Mach-O 补 ad-hoc 签名（entitlement 为空，不高于主 App），避免 dyld/AMFI 直接杀掉未签名二进制。
3. **支持运行 .sh 脚本**：`./build.sh`、`sh x.sh`、`bash x.sh` 统一用包内原生 bash 执行（脚本没有执行位也能跑，也不落到沙盒里不一定可用的 /bin/sh），并走原生优先通道。
4. 版本 1.4.30（335）。

## 1.4.29 · Build334

1. **Swift 真正走原生**：构建脚本 PATH 之前漏了 `swift-toolchain/usr/bin`，含 `.swift` 的工程会报 `swiftc: command not found`。现在把 swift 工具链加入 PATH / DYLD_LIBRARY_PATH / LD_LIBRARY_PATH（都在包内，arm64 原生）。
2. **三套原生工具链自检**：构建开始回显 Theos（`$THEOS/makefiles/common.mk`）、Swift（`swiftc --version`）、OLLVM（`clang --version`）各自的真实路径与版本，便于一眼确认走的是包内二进制而不是系统路径。
3. **Swift 缺编译器时快速失败**：工程源码含 `.swift` 但 PATH 里没有 `swiftc` → 直接 `exit 7` 并给出「到设置→工具链安装 Swift 组件」的中文提示，不再让 make 抛难懂的 not found。
4. 版本 1.4.29（334）。

## 1.4.28 · Build333

1. **构建与混淆全链路原生**：确认整条构建链只用内置 arm64 工具链（bash/make/ldid/OLLVM clang 23），不经过 iSH；`CC/_CC/CXX/_CXX` 全部指向原生 clang。
2. **混淆参数确定性注入**：`-mllvm -irobf …` 除 `ADDITIONAL_CCFLAGS` 外，同时导出到 `ADDITIONAL_CFLAGS` / `ADDITIONAL_CPPFLAGS` / `OTHER_CFLAGS` / `OTHER_CPLUSPLUSFLAGS`，并在日志回显已注入的 pass 列表（`SP_OLLVM_PASSES`）。
3. **混淆能力自检**：构建开始时用当前 clang 真编一个空文件探测 `-irobf` 是否被接受；不接受时明确 `warn`，避免「勾了混淆但产物没混淆」的静默失败。
4. 版本 1.4.28（333）。

## 1.4.26 · Build331

1. **原生优先执行（A）**：新增 `SPNativeExec`。`TFAIISHRuntime execute:` 先看命令首个 token 能否在工具链 PATH 里找到**原生 arm64** 可执行文件；能就直连 `SPSession` 跑（`git / curl / jq / rg / zip / file / make / clang` 等全部不再进 iSH），失败或 `exit=127` 自动回退 iSH，结果字典保持同构（`environment=native_arm64`）。
2. **内置 busybox（B）**：新增 `scripts/fetch_busybox.sh`，从 `xerub/busybox-apple` 编译 iOS arm64 单文件 busybox，安装到 `Toolchain/bin` 并生成常用 applet 符号链接（ls/cat/grep/sed/awk/find/tar/ps…）。CI 步骤为 `continue-on-error`，编不出来不影响发版。
3. 版本 1.4.26（331）。

## 1.4.25 · Build330

1. **修复 TrollStore 安装失败 `ldid.cpp(529) stream.sputn` 断言（返回 175）**：以前只在 `app/Toolchain` 内剥离构建机 ad-hoc 签名，`Resources/FLEXPlugin/FLEX++-*.dylib`、`Resources/VendorFrameworks/*.framework`、iSH / Terminal 等预编译二进制仍带签名；TrollStore 对整包执行 `ldid -s` 时扩容 `LC_CODE_SIGNATURE` 失败。现在**对整个 bundle** 做 `codesign --remove-signature`，再重新签名 helper / Share Extension / 主程序。
2. `MH_OBJECT`/`MH_DSYM` 清理与 fat 归档瘦身同样扩展到整包，避免 `ldid -s` 报 `Unsupported Mach-O type`。
3. 版本 1.4.25（330）。

## 1.4.24 · Build329

1. **修「构建成功但 App 卡死/闪退」的高危 bug**：产物导出与收集（其中 IPA 打包要遍历几万条目、复制 .app/.bundle 数十 MB）原先在 `onFinish` 主线程执行；现整体移到后台队列，完成后再回主线程通知。
2. **JIT 探测并发去重**：工作台与执行环境页都会在 `viewWillAppear` 触发探测，此前会在串行队列堆多份（每次都起 helper + 等 socket 最多 3 秒），表现为进入 App 卡顿、JIT 状态反复跳。现加 `_probePending` 门闸。
3. 修编译阻断：`SPSession` 补 `<sys/stat.h>`（`chmod` 隐式声明）、`Toolbox.m` 去掉对未声明方法的调用。
4. 版本 1.4.24（329）。

## 1.4.17 · Build322

1. **修复 Swift / 多目录源码构建问题**：放开工程源码校验，全面支持 `.swift`、`.mm`、`.cc`、`.cxx`、`.metal`、`.s` 等 Theos 标准扩展名（此前误报“尚未支持的源码类型”）。
2. **新增“覆盖原有文件版”导入**：归档解包（`TMCExtractArchive`）支持当目标目录已存在时自动清理旧目录并安全覆盖，解决添加已有项目时的冲突报错。
3. **增量编译与交叉编译**：基于 Theos 原生增量机制（只要不手动点“清理旧产物”，构建只增量编译改动文件）与工具链交叉编译 Sysroot 完美支持。
4. 版本 1.4.17（322）。

## 1.4.16 · Build321

1. **构建脚本自动落盘调试**：`SPBuilder` 在每次构建前将完整 shell 脚本落盘到临时目录下的 `workbench-last-build.sh`，方便在终端中独立执行排查“起不来”的原因。
2. 完善多级降级链与子进程退出日志捕获。
3. 新增 `docs/AUDIT-SPAWN-1.4.16.md`。
4. 版本 1.4.16（321）。

## 1.4.15 · Build320

1. **深度加固子进程启动稳定性（Spawn 降级链）**：`SPSession` 在 `posix_spawn` 失败时不再只有一次重试机会，引入多级降级重试链（依次尝试：请求解释器 → `/bin/sh` → `/var/jb/bin/sh` → `/bin/bash`），任一成功即恢复，彻底避免因包内 bash 签名/权限在特定系统下失效导致所有子进程罢工。
2. **防死锁保护**：`pipe()` 创建失败时会立刻主动触发完成回调并返回错误，避免调用方永久等待（此前会锁死 3600 秒）。
3. 新增 `docs/AUDIT-STABILITY-1.4.15.md`。
4. 版本 1.4.15（320）。

## 1.4.14 · Build319

1. 修 JIT helper 起不来的真正原因：AF_UNIX `sun_path` 只有 104 字节，原 socket 路径 108 字节被 `strncpy` 截断，helper 绑定到截断名，主进程永远等不到。改为 `j<pid>.sock`（99 字节），超长退回 `/tmp`；helper 侧加路径长度校验。
2. 子进程被信号终止（常见 SIGKILL=137）时，在 stderr 与构建日志里写明信号号与原因，不再出现「构建失败但日志空空」。
3. 构建失败且无任何输出时，自动补一条 `exit=<code> <原因>` 日志；quickbuild.log 同样处理。
4. `pipe()` 创建失败也会走完成回调，避免「点构建一直等待」。
5. shell 启动失败自动用 `/bin/sh` 重试一次，并记录两次返回值。
6. JIT helper 的 stderr 落盘到 `tmp/spark-jitd.log`，启动失败时把日志尾部与 pid 存活状态写进 workbench.log。
7. 新增 `docs/AUDIT-PROCESS-1.4.14.md`。
8. 版本 1.4.14（319）。

## 1.4.13 · Build318

1. 工作台改为 dylix 同款 `insetGrouped` 分组列表，工具行图标使用 dylix 金色强调色；不再使用 1.4.9 那套自定义卡片 cell。
2. 其余同 1.4.12（执行环境闪退、构建闪退、quickbuild 日志、工具链可写层、入口去重）。
3. 版本 1.4.13（318）。

## 1.4.12 · Build317

1. 回退 1.4.9 引入的「卡片 cell」：工作台 / 设置 / 执行环境 / 工具链页恢复原有（dylix 衍生）分组列表样式；设置页不再被改动。
2. 修「执行环境」点击闪退：`+[SPTrollStoreFix canRequestTrollStoreJIT]` 未实现（.m 里叫 `canRequestJITAuthorization`），补上并按原选择器转发。
3. 修「项目内点构建闪退」：`JSONWrite` 在路径为空时直接抛异常；构建入口现在先检查 `runProof` 是否真的启动（工具链未就绪/已有构建时给出提示而不是继续写文件）。
4. 快速构建失败时 `quickbuild.log` 为空：子进程无输出时把 `exit=` 与 `failureHint` 写进日志。
5. 工具链误判「未安装」+ 无法下载：
   - 下载统一落到 `Documents/Workbench/Toolchain`（包内目录只读，写进去报无权限）；
   - SDK 组件按清单 id 判定，解到可写 `$THEOS/sdks`，不再落到 `<Toolchain>/sdk17`；
   - 新增可写 THEOS 覆盖层（`theos-runtime/`：makefiles/bin 等符号链接到包内，sdks 为真实目录），构建脚本优先使用它，`$THEOS/sdks` 可写。
6. 入口去重：设置页移除「环境自检 / 逆向工作台」，统一从工作台进入。
7. 启动资源自检改用当前真实路径（clang-16 → ollvm/bin/clang、r2 → reverse/bin/mt-macho），不再误报缺资源。
8. 版本 1.4.12（317）。

## 1.4.11 · Build316

1. 构建产物从 2 种扩展到 6 种：deb、dylib、app、ipa、bundle、可执行工具；「构建产物」页可分别开关，六种至少保留一种。
2. 新增 IPA 打包：把 `.theos/_` 里的 `.app` 打成 `Payload/<App>.app/…` 的 zip（未签名，交给 TrollStore / 签名工具）；新增 libarchive 写 zip（`TMCZipDirectory`）。
3. dylib 导出补上实现：此前只有开关与命名模板，构建流程里没有导出代码；现在按 `outputPattern-dylib` 命名，重名自动加编号。
4. app / bundle / tool 从 staging 目录导出；产物统一落到 `packages/`，构建结果与分享流程自动带上。
5. 构建产物开关与包类型的约束、回滚、持久化全部覆盖新类型；footer 实时汇总。
6. 新增 `docs/BUILD-ARTIFACTS.md` 与 `docs/AUDIT-1.4.11.md`。
7. 版本 1.4.11（316）。

## 1.4.10 · Build315

1. 死代码清理：删除无调用方的 `SPHeaderExport`（头文件导出已由 `TFAIClassDump` 提供）与 `SPDiagnostics`（无入口的风险诊断模块），删除未使用的 `Glass()`；`SPSessionReapAllChildren()` 接回 `applicationWillTerminate:`。
2. 逻辑修复：包内工具链禁止「先删再复制 / 卸载」（installRoot == bundledRoot 时直接跳过）；SDK 组件移除只删对应 `sdks/iPhoneOS*.sdk`，不再删整个工具链；工具链页「移除」按钮改为真正执行。
3. 构建产物完善：dylib / deb 不能同时关闭；deb 包类型不能全部关闭；footer 实时显示「当前将生成 deb × N · dylib × 1」与已选包类型。
4. 新增 `scripts/verify_toolchain.py`：直接读取 ipa 中央目录校验工具链（关键文件、Mach-O、执行位、SDK、makefiles）。对 1.4.9 发布包实测 PASS（38,717 条 Toolchain 条目，3 个 SDK，83 个 .mk）。
5. 新增 `docs/AUDIT-1.4.10.md`（死代码 / 逻辑漏洞 / 代码审计 / 工具链结果）。
6. 版本 1.4.10（315）。

## 1.4.9 · Build314

1. 主线程同步 Shell 全部移除：Theos 工具链页的版本探测改为后台队列 + 缓存（不再出现「内部错误：同步 Shell 不能在主线程调用」）；JIT 探测改串行后台队列，完成后通知刷新；工作台 / 执行环境进入即探测。
2. JIT 真实执行验证只在 root 环境进行，非 root 设备退回分配测试，修「点开执行环境闪退」。
3. CI 只刷新 Theos `makefiles/`，保留 `bin/`（上游 bin 没有 `logos.pl`），并在步骤里校验 logos.pl 存在。
4. 组件下载解包改用 App 内 libarchive，不再依赖设备上的 tar / zstd / dpkg-deb；SDK 的 `sdks/` 前缀按原样展开。
5. 组件清单 probe 改包内真实路径，组件过滤同时检查 `installRoot/<id>/`，已安装项不再重复显示；SDK 判定改按清单 id。
6. 工作台 / 设置页 / 执行环境 / Theos 页统一 dylix 卡片式 cell（GlassSupport 的 TMCCardCell）。
7. 修混淆「自定义」入口不可达；删除设置页重复/死路由；补数组越界保护。
8. 版本 1.4.9（314）。

## 1.4.8 · Build313

1. 入口归属整理：工作台只保留「快速构建测试 / 环境自检 / 逆向工作台 / IPA 头文件导出 / 崩溃分析」；安装工具、存储空间、远程工作台移到设置页。
2. 版本 1.4.8（313）。

## 1.4.7 · Build312

1. 修 TrollStore 安装失败 `ldid.cpp(529) _assert(): stream.sputn(...) == writ`：包内 Toolchain 里 579 个 Mach-O 之前被打了 ad-hoc 签名，TrollStore 用 ldid 重签时写不进去；改为打包时 `codesign --remove-signature` 去掉旧签名，交由 TrollStore 统一签。
2. 版本 1.4.7（312）。

## 1.4.6 · Build311

1. 混淆强度细化：新增「自定义」档，可逐项勾选 OLLVM pass（cse / cie / cfe / fla），选择持久化到 `WorkbenchObfuscationPasses`，构建时按勾选生成 `-irobf` 参数。
2. 构建日志写入统一回主线程（此前在子进程回调线程直接改 `console.text`，是「点构建闪退」的元凶之一）。
3. 版本 1.4.6（311）。

## 1.4.5 · Build310

1. 已内嵌组件不再出现在「安装工具」下载列表（按 `probe` 探测包内文件，存在即隐藏），消除 Theos 工具链与安装工具的重复项。
2. 解包增加 zstd 兜底（`.deb` 的 `data.tar.zst` / `.zst` 归档此前会直接失败），失败时保留原因。
3. 版本 1.4.5（310）。

## 1.4.4 · Build309

1. 工作台「崩溃分析」接上真正的分析页（新增 `WBStudioCrashTools()` 工厂），不再是占位。
2. 设置页彻底移除 逆向 / 头文件导出 / 崩溃分析 三行，入口只在工作台。
3. 版本 1.4.4（309）。

## 1.4.3 · Build308

1. 工作台收纳三功能：逆向工作台、IPA 头文件导出（类导出）、崩溃分析入口统一到「工作台」，设置页删除对应三行避免重复入口。
2. 版本 1.4.3（308）。

## 1.4.2 · Build307

1. 全局数组越界保护：新增 `WBAt(array, index)`，把 Studio 构建设置、远程设置、FLEX 信息页、镜像页共 8 处「数组字面量直接下标」改为安全取值（此前会抛 NSRangeException 直接闪退，与远程工作台同一类崩溃）。
2. 版本 1.4.2（307）。

## 1.4.1 · Build306

1. 修复「远程工作台」闪退：`titleForHeaderInSection` 用 3 元素数组取第 4 个章节标题（`NSRangeException: index 3 beyond bounds [0..2]`），已补齐标题并加越界保护。
2. 版本 1.4.1（306）。

## 1.4.0 · Build305

1. 修复链接器缺失：Swift 6.4.3 裁剪时误删了 `ld64.lld`/`ld.lld`，导致 `bin-lld/ld64` shim 指向空文件；现改为保留 lld，并在缺失时自动回落到 theos-root 的 ld64。
2. 修复 Logos 生成器缺失：`theos-full/bin/logos.pl` 被上游 makefiles 刷新覆盖时丢失，现从 theos-root 自动补回。
3. 自检「链接器 lld」改为检查真正使用的 `bin-lld/ld64`。
4. 版本 1.4.0（305）。

## 1.3.9 · Build304

1. 修复 TrollStore 安装失败（`ldid: Unsupported Mach-O type`）：打包前清理 Toolchain 里不可签名的 Mach-O —— `MH_OBJECT`（.o）、`MH_DSYM`、`*.dSYM`、`*.d` 等构建中间产物；只保留 `MH_EXECUTE` / `MH_DYLIB` / `MH_BUNDLE`。
2. 修复 app group 不一致：共享扩展原来写死 dylix 时代的 `group.com.xuegao.workbench.share`，与主程序的 `group.com.HuQing.Workbench` 不符（共享会失败）；现在两者都由 `--bundle-id` 派生为 `group.<bundle-id>`。
3. 版本 1.3.9（304）。

## 1.3.8 · Build303

1. 修复工具链判定：`isInstalled` 不再检查已删除的 clang-16，改判 `ollvm/bin/clang` + `bin-lld/ld64` + `swift-toolchain/usr/bin/swiftc`（此前会误判「未安装」导致构建被拦）。
2. `bundledRoot` 标记改为 `theos-full/makefiles/common.mk`（原来依赖 clang-16 标记，包内布局识别失败）。
3. 环境自检对齐新工具链：clang 23 / 链接器 shim / ld64.lld，去掉 clang-16 项。
4. 清理 dylix 残留：下载清单移除已内嵌的 node / buildtools / python，Swift 条目改为 6.4.3（指向本仓 Release）。
5. 版本 1.3.8（303）。

## 1.3.5 · Build300

1. **编译前端与链接器全面上新**：clang / LLVM 用 **Arkari LLVM 23.1.1**（不传 `-irobf` 即普通 clang 23），链接器用 Swift 6.4.3 自带的 **ld64.lld（LLVM 21）**，通过 `bin-lld/{ld,ld64}` shim 过滤 Apple ld64 专有的 `-adhoc_codesign`（改由 ldid 补签）。
2. 移除 theos-root 自带的 clang-16 / clang++-16 / clang-cpp-16（默认前端已是 clang 23）。
3. 工具链页新增「当前版本」分组：clang / ld64 / ldid / make / perl / swiftc / r2 / ld64.lld 实际版本。
4. 新增 `.github/workflows/ld64-ios.yml`：在 macos-15 上自编 cctools 的 ld64（arm64-apple-ios15），产物发布到 tag `cctools-<版本>`；编不出来时主构建自动回落到 ld64.lld 21。
2. 精简内嵌：只保留编译与逆向需要的 dylix 组件 —— **coretools**（git/curl/zip/unzip/patch/file/diff/rg/jq）、**ollvm 23.1.1**、**reverse**；不再内嵌 buildtools(cmake/ninja)、python、node（与设备端编译无关）。
3. 版本 1.3.5（300）。

## 1.3.4 · Build299

1. **OLLVM 升级到 Arkari LLVM 23.1.1**（原 16.0.6）：混淆强度预设改为 23.1.1 稳定支持的 `cse` / `fla` / `cie` / `cfe` 组合。
   - 轻度 = cse、均衡 = cse+fla、强力 = cse+cie+cfe+fla。
2. **内嵌 dylix 运行时组件**（不再运行时下载）：coretools（git/curl/jq/patch/zip…）、buildtools（cmake/ninja）、python 3.13、node 24.5、reverse（radare2/ghidra）。
3. 新增 CI 步骤：从 iOS 软件源（Procursus）尝试抓取 perl / make / dpkg / cctools / tapi 最新版并解到 `Toolchain/ios-tools`；源不可达时自动跳过，保留包内版本。
4. `libtool` / `ranlib` 已随 theos-root 内置（无需新增）；`ldid` 2.1.5、`ccache` 4.14.3、`Orion` 1.0.2 同前。
5. 版本 1.3.4（299）。

## 1.3.3 · Build298

1. 内嵌 **Orion 1.0.2**（theos 官方纯 Swift tweak 框架）：`Toolchain/orion/`。
2. 内嵌 **ldid 2.1.5-procursus8**（iphoneos-arm64 最新版），替换 theos-root 里的旧 ldid。
3. 内嵌 **ccache 4.14.3**（darwin arm64）+ `bin-ccache/` 包装器；构建时自动挂到 PATH 最前，命中缓存。可用 `CCACHE_DIR` 控制缓存位置。
4. 编译前端继续优先 clang-21（Swift 6.4.3），OLLVM 仍是 Arkari 16.0.6（上游无更新版）。
5. 版本 1.3.3（298）。

## 1.3.2 · Build297

1. 内置 Theos 的 `makefiles/` 与 `bin/` 每轮构建时刷新到上游最新（固定 commit `8167f59d`），工具链仍用包内 theos-root。
2. 编译前端优先使用 Swift 6.4.3 自带的 **clang-21**（比 theos-root 的 clang-16 新），缺失时自动回落。
3. 修复 `SPToolchainInstaller` 类扩展缺少 `@end` 导致的编译失败。
4. 版本 1.3.2（297）。

## 1.3.1 · Build296

1. 内置 Swift 升级到 **6.4.3**（原 5.9.2）：用 swift.org 官方 osx 工具链按 kabiroberai/swift-toolchain-ios 的思路裁剪为 iOS 可用形态（只保留 bin + lib/swift/{clang,iphoneos,shims,migrator}，arm64 单架构），228MB，随包离线可用。
2. 新增 `.github/workflows/swift-toolchain.yml`：一条命令即可重新产出该工具链并发布到 Release（tag `swift-<版本>`）。
3. 版本 1.3.1（296）。

## 1.3.0 · Build295

1. 修复设置页闪退：工厂返回的 TMCNavigationController 直接塞进现有导航栈会抛 “Pushing a navigation controller into a navigation stack is not supported”，现在先取顶层控制器再 push。
2. 数据容器：entitlements 去掉 no-container / container-required / MobileContainerManager，App 恢复独立数据容器，不再把 Documents 指向共享的 /var/mobile。
3. 存储清理：移除「其他用户文件」分类；清理入口增加容器守卫，路径不在 Containers/Data 或 AppGroup 下时直接停用并提示。
4. SDK 识别：`SDKResources` 改为读取内置 `Toolchain/sdks/iPhoneOS*.sdk`（16.4 兼容映射到 16.5），不再依赖已删除的 SDK.zip；安装工具页只保留内置 16.5 说明，去掉多余的 26.x 下载行。
5. 环境自检重做：分「SDK / 工具链（makefiles、clang-16、ld64、ldid、make、perl、logos、OLLVM、r2、mt-macho、swiftc）/ 运行时（rootfs、helpers/bash、spark-jitd、iSH 沙盒）/ 运行环境（数据容器、root persona、JIT）/ 磁盘 / 目录可写」六组检查。
6. 新增「运行快速构建测试」：内置生成最小 Theos 样例（Makefile/control/Tweak.xm），调用 Theos 编译并显示耗时、日志尾部与日志路径。
7. 构建入口加异常捕获：构建异常写入启动日志并在控制台显示调用栈，不再整机闪退。
8. 版本 1.3.0（295）。

## 1.2.9 · Build294

1. 稳定性：新增 `WBCrashGuard`，挂未捕获异常与 SIGABRT/SIGBUS/SIGSEGV/SIGILL/SIGFPE/SIGTRAP 处理器，把异常名、原因、调用栈写入 `Documents/Workbench-crash.log`；启动时另写一条 launch 记录。
2. 启动路径继续加固：断言已关闭（`-DNS_BLOCK_ASSERTIONS=1`），UIWindowScene 缺失不再 abort。
3. 启动时核对关键资源（RemoteWeb / FLEXPlugin / iSH rootfs / clang-16 / ldid / r2 / spark-jitd），缺项写入 startup.log。
4. 配合 `Documents/Workbench-startup.log`（1.2.8 加入）可以判断闪退发生在启动哪一步。

## 1.2.8 · Build293

1. 启动闪退排查：关闭 NSAssert（`-DNS_BLOCK_ASSERTIONS=1`），把启动时对 UIWindowScene 的断言改成安全分支，避免场景未就绪直接 abort。
2. 启动断点日志：`Documents/Workbench-startup.log` 记录 finishLaunching/windowScene/rootViewController 等里程碑，闪退后可直接取出定位。
3. entitlements 去掉 `com.apple.private.cs.debugger`，保留 platform-application / no-sandbox / get-task-allow / task_for_pid-allow / persona-mgmt。

## 1.2.7 · Build292

1. 代码审计：清理 `Runtime/Contracts*.h` 里指向已删除实现的声明（TFAISessions / TFAIConnections / TFAITransport / TFAICreateRuntime / TFAIProjectID 等），只保留真正有实现的入口，避免误用后运行期崩溃。
2. 权限：entitlements 补 `get-task-allow`、`com.apple.private.cs.debugger`；构建时按 `--bundle-id` 改写 keychain-access-groups 与 application-identifier，换包名不再失配。
3. 构建提速：工具链复制改用 APFS clone（`cp -c`，失败回退），Toolchain 内 Mach-O 签名改为 8 线程并行；日志打印各阶段耗时与 IPA 体积。

## 1.2.6 · Build291

1. 修复 TrollStore 安装失败（ldid: Unknown header magic）：内置 SDK 里的 fat 静态归档（如 libc++experimental.a）会让 ldid 误判为 fat Mach-O；打包前统一 `lipo -thin arm64`，无法细分的直接剔除。
2. 对齐 Work1 权限：无描述文件构建时，主程序与 `bin/spark-jitd` 使用 Work1 同款 entitlements（platform-application / no-sandbox / persona-mgmt / get-task-allow / task_for_pid-allow 等），TrollStore 安装后具备 root persona 与 JIT 授权能力。
3. 体积：1.2.5 的裁剪继续生效（Swift SIL 工具、Theos 文档/测试、重复 clang++），ipa 约 690MB。

## 1.2.5 · Build290

1. 体积优化（不改变内置内容）：裁剪 Theos 包里的 docs/tests/examples/.git，删除 Swift 工具链中构建用不到的 SIL 调试工具（sil-opt / sil-nm / sil-llvm-gen / sil-func-extractor / sil-passpipeline-dumper，单个约 100–155MB）、sourcekitd、lldb，并把 OLLVM 的 clang++ 改成指向 clang 的符号链接。
2. 其余内置内容不变：Theos、OLLVM、逆向工具、Swift 5.9.2、iPhoneOS 16.5 SDK 仍随包离线可用。

## 1.2.4 · Build289

1. 修复：`Resources/RemoteWeb`（局域网编辑器）与 `Resources/FLEXProject`（FLEX 示例工程）此前被 .gitignore 排除，CI 构建一直缺失；现已纳入仓库并随包分发。
   - 影响：之前的 1.2.2/1.2.3 包里没有 RemoteWeb，局域网远程页的网页资源缺失。
2. FLEX 保持随包（插件 + 示例工程）。
3. 版本 1.2.4（289），其余同 1.2.3。

## 1.2.3 · Build288

1. FLEX 保持随包：FLEX 插件与 FLEX 示例工程恢复为设备构建资源（上一版仅模拟器携带）。
2. 其余同 1.2.2：无 AI、全内置工具链（Theos/OLLVM/逆向/Swift/16.5 SDK）、构建只走 Theos/make。

## 1.2.2 · Build287

1. 删除进程内编译架构：移除 ios_system、LLVM cc1 直调、Logos/perl 进程内预处理；构建统一走内置 Work1 工具链的 Theos/make（`SPBuilder`），工具链未就绪时直接报错，不再静默回退。
2. 全内置工具链：Theos（theos-full + theos-root + helpers）、OLLVM、逆向工具（r2/r2ghidra/mt-*）、Swift 5.9.2、iOS 16.5 SDK 全部打进 ipa；首次启动无需下载。
3. 资源清理：删除 clang/libLLVM/lld/perl/ios_system 五个 xcframework、ClangInclude、Perl 模块、SDK.zip、commands.plist；仓库同时移除对应 Vendor 包与 `Resources/{Perl,ClangInclude,Personas,AIProviders,AgentSkills}`。
4. 反汇编改用工具链自带 `libLLVM-16.dylib`（仅 C API，不再需要 App 内 LLVM 框架）。
5. AI 层彻底移除：`App/AI` 退出编译，非对话模块迁至 `App/Runtime`；LAN 远程工作台改用非 AI 的本地工具层（`Runtime/Toolbox.m`），`ai_*` 动作统一拒绝。
6. 新增：`bin/spark-jitd`（TrollStore JIT 授权 helper）、`apple-magnifier://enable-jit` 授权入口、GitHub Actions 云端构建（`WBCloudBuild`）。
7. CI：LLVM 23 的 lld 拆包探测、meson/ninja、iSH 降级路径、macOS bash 3.2 兼容；工具链内 596 个 Mach-O 逐个 adhoc 签名。

## 1.2.1 · Build286

1. 彻底移除 AI 对话层：`App/AI`（189 文件）退出编译与仓库，会话、模型服务商、人设、用量、Agent、工具注册与聊天界面全部删除。
2. 非对话能力迁到 `App/Runtime`：iSH 沙盒运行时（31）、备份引擎（3）、附件与目录授权（8）、二进制/类导出（6）、构建队列与缓存（7）、资源下载与更新（4）、后台任务与活动（6）。
3. 新增非 AI 工作区工具层 `App/Runtime/Toolbox.m`：远程工作台的 list/search/read/build/artifacts/git_* 由本地文件与 libgit2 直接执行，不再经过 AI 工具链。
4. 远程工作台去掉 `ai_*` 动作与会话表依赖；AI 入口（会话、设置、附件浏览器）从设置与共享面板移除。
5. 构建修复：LLVM 23 的 lld 拆包探测、CI 安装 meson/ninja、iSH 降级路径不再崩溃、控制器类与工厂函数同名冲突、跨 TU static、`workbench_listener_hook` 与 `WORKBENCH_EMBEDDED_SANDBOX` 宏对齐。
6. 新增 `spark-jitd`（独立 JIT 授权 helper）与 TrollStore `apple-magnifier://enable-jit` 入口；新增 GitHub Actions 云端构建（`WBCloudBuild`）。

## 1.2.0 · Build285

1. 基于 dylix 1.1.4 重构为 Workbench 2，移除 AI 对话产品层（聊天界面、服务商接入、人设、流式传输、用量统计共 69 个文件），保留本机构建、终端沙盒、Git、文件管理、备份与二进制分析能力。
2. 新增环境自检（设置 → 终端与逆向 → 环境自检）：逐项检查内置 SDK、可选 SDK、clang/libLLVM/lld 框架切片、Perl 运行时、Clang 头文件、可用空间与工程目录可写性，失败项给出修复建议，并支持一键导出完整报告。
3. 构建脚本登记新模块，版本号统一为 1.2.0（285）。

## 1.1.4 · Build284

1. 优化上下文与缓存：保留稳定请求前缀，完善缓存用量统计和长会话上下文处理，减少重复读取与循环执行。
2. 完善会话交互：区分空消息续接与普通发送，支持任务执行中补充或修正消息，改进中断后的任务衔接。
3. 修复项目关联：普通聊天、头文件导出和分享文件会话关联项目时继续使用原会话，保留聊天、附件与任务记录。
4. 完善协议适配：调整 Anthropic 缓存标记及流式用量处理，保留原始会话证据，区分本地估算与服务商计费用量。
5. 更新构建与启动配置：使用 Xcode 自带 iOS 27.2 SDK，修复新 SDK 下的场景启动配置，统一版本为 1.1.4（284）。

## 1.1.3 · Build272

1. 会话导出支持选择“仅会话”或“会话与附件”，纯会话保留聊天、思考和工具执行记录，无需打包附件。
2. 改进工作上下文保留：按文件版本合并已读源码与相邻范围，保留当前提案、已执行结果和任务进度，减少重复发现与无效历史回读。
3. 历史读取支持文本字段、行范围和可调片段大小；预算紧张时优先保留用户明确指定的函数或符号附近源码，原始记录仍可恢复。
4. 加强重复观察与自然语言重复控制：先补齐必要证据并局部纠偏，持续无进展才有限停止；保留正常分页、变化查询、修改后验证及长任务。
5. 优化简洁、标准、详细三种回答风格；用户明确格式优先，并准确区分上下文保护的 KiB 字节大小与模型 token 窗口。
6. 上下文诊断和会话导出记录策略版本、构建信息和纠偏事实；增加多档预算压力、原文恢复、协议和真实 API 对照测试。
7. 主应用、分享扩展和实时活动版本统一为 1.1.3（272）；使用 iOS 26 SDK 构建，最低 iOS 15，FLEX 配套版本保持 1.0.3。

测试范围与限制：真实 API 对照使用代理提供的模型标识及 Chat Completions 接口；接口错误单独记录，不把离线通过、模拟恢复或未出现暂停当成生产零循环保证。部分正常任务会因保留更多证据增加 token，未测真实渠道扣费。IPA 需要按设备安装方式重新签名。

## 1.1.2 · Build265 · 防循环紧急修复

- Responses 单次输出额度上限由 4096 调至 16384（含思考），显示具体未完成原因；保留用量且不重放不完整工具。
- 修复浏览文件夹/搜索以 `.` 指定项目根目录时被权限层误拒绝；仍限制敏感路径、符号链接及越界。

1. 改用滑动窗口累计重复结果，修复穿插查询、变化提案ID及历史引用绕过保护；继续任务保留近期检测记录。
2. 减少不必要历史回读，保留待审批提案与真实修改回执；正常分页、不同文件及有新进展长任务继续运行。

# Workbench 1.1.2 · Build 226–264 更新汇总

1. 终端工具改为全局持久安装，所有 AI 与终端共用；自动迁移旧环境，显示会话、项目及实时目录，区分复用 Shell 与新建任务。
2. 工具与 iOS 26 SDK 改为按需下载，安装包由约 301 MiB 缩至约 99 MiB；支持单项/全部安装、状态进度、卸载及实际 SDK 检测。
3. 完善终端快捷键、项目入口和权限联动；补充 Mach-O、deb、签名工具，支持 Linux 环境快照、恢复、版本切换与镜像管理。
4. 重做模型图片、工具和深度思考适配，支持自动识别与手动调整；未知能力可直接尝试，测试失败不再强制禁用，FLEX 同步会话思考设置。
5. 加强重复执行防循环、关键结果保留和上下文按需加载；支持运行中补充文字、独立停止及后台中断后续接，新增回答风格与可选提示缓存。
6. 完善文件夹挂载、持久授权及 AI/终端读取链路，会话可从挂载目录添加附件；签名标识不匹配时提示并支持复制正确 Bundle ID，移除排查日志。
7. 修复单文件分享被误识别为地址文本的问题，支持目录归档导入和当前会话 IPA 解压；附件气泡精简展示，文件按用途分类并使用易读名称。
8. 新增分类加密备份、选择恢复和单会话 ZIP 导入导出；显示大小、耗时及进度，离开页面继续备份，支持终止、记住密码及独立本机备份页。
9. 优化存储统计与清理速度，后台删除保持界面可操作，细分 Linux、缓存及本机数据；备份按钮增加进度光圈，修复导航栏遮挡与完成提示反复弹出。
10. 完善构建/分析子任务、任务状态和取消续接，补齐 MCP 权限、撤权及调用审计，改进 iPad 工作台分栏和草稿保留。
11. 完善技能按需读取、长期记忆管理及浏览器会话隔离；支持局域网/本机远程终端与访问撤销。
12. FLEX 支持三指、四指长按唤出，并修复深度思考切换；插件版本统一为 1.0.3。
13. 设置按使用场景重新分组，支持底部导航栏显示开关；联系入口放在“关于与支持”，新增启动及手动检测官网更新。
14. 更新提示支持忽略当前版本，重启后仍生效；后续新版正常提示，手动检测仍可查看被忽略版本。

历史构建记录见 docs 中对应验证文档。
