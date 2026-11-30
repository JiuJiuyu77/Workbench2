# 1.4.52 审计报告：工具链回到 bundle 之后的连带问题

日期：2026-11-30
范围：`App/SPToolchainInstaller.m`、`App/SPToolchainDownloader.m`、`App/WBTheosToolsController.m`、
`App/WorkbenchHealth.m`、`scripts/build.py`、`.github/workflows/build.yml`

## 0. 背景

1.4.51 把工具链从 `Toolchain.tar.gz`（解包到 Documents）改回「目录直接进 App 包」，
原因是设备实测：数据容器里的二进制补了 ad-hoc 签名后 `posix_spawn` 仍返回
`85 (Bad executable)`，只有随 bundle 在安装时被签名的那批能执行。

这次改动本身在 CI 里编译成功（run 46420239290：`构建` 步骤 success，IPA 998.5 MB / 39,703 条目），
但**验证步骤失败**，并且把「安装目录在 Documents 时可写」的隐含前提带进了所有旧代码。
下面是逐项排查结果。

## 1. 阻断性问题（CI / 发版）

### 1.1 `.github/workflows/build.yml` 仍在检查 `Toolchain.tar.gz`

```
ls -lh build/device/Workbench.app/Toolchain.tar.gz
test -f build/device/Workbench.app/Toolchain.tar.gz
```

1.4.51 起不再生成该文件 → `test -f` 直接失败 → **上传产物与 Release 全部跳过**。
1.4.51 的 main run（46420239290）就是这样挂在第 23 步的。

**修复**：改查 `Toolchain/` 目录、`Toolchain.version` 指纹、`helpers/bash` 执行位，
并跑 `scripts/verify_toolchain.py build/device/Workbench.app`（该脚本本来就支持目录布局），
最后在 ipa 中央目录里确认 `Payload/Workbench.app/Toolchain/ollvm/bin/clang` 存在。

### 1.2 Release job 超时 15 分钟

资产从 ~585 MB 变成 ~1.0 GB：下载 artifact + 上传 Release 都要几分钟，
15 分钟很容易被砍在半路。改为 60 分钟。

### 1.3 构建期对 656 个 Mach-O 先签后剥（纯浪费）

`build.py` 在打包前先 `codesign --force --sign -` 给工具链里 656 个 Mach-O 逐个签名，
紧接着 `strip_macho_signatures.py` 又把整个 app 目录的 `LC_CODE_SIGNATURE` 全部截掉
（否则 TrollStore 的 `ldid -s` 会命中 `ldid.cpp(529)` 断言，安装返回 175）。
先签再剥等于白跑一两分钟、写一遍几 GB 的数据。

**修复**：删除该步骤，签名统一交给 TrollStore 安装时完成（1.4.25/1.4.34 已验证可行）。

## 2. 只读 bundle 带来的写操作失败（1.4.51 未处理）

工具链现在位于 `/var/containers/Bundle/Application/<UUID>/Workbench.app/Toolchain/`，
**运行期只读**。以下代码仍按「可写」写，全部会静默失败：

### 2.1 自检 `healChecksInRoot:` 往 bundle 里写

| 项 | 行为 | 结果 |
|---|---|---|
| ① 可执行位 | 对每项 `setAttributes:0755` | 全部失败（只统计成功的，静默） |
| ①.5 补签 | 对 660 个文件跑 ldid | 全部失败，且每次自检要空跑几分钟 |
| ①.6 Theos 脚本 | chmod `theos-full/bin/*` | 失败 |
| ② 重建 makefiles | `copyItem` 到 bundle | 失败 |
| ④ 注入 SDK | `copyItem` 到 `theos-full/sdks` | 失败，**却报告「注入 SDK n 个」** |
| ⑤ 摊平嵌套目录 | `moveItem` | 失败 |
| ⑥ 清悬空链接 | `removeItem` | 失败 |
| ⑥.5 补 `helpers/perl` | 往里建软链 | 失败 |
| ⑩ 重写 shebang | 写 `$THEOS/bin/*.pl` | 失败 |

**修复**：新增 `SPIsInAppBundle()`，自检按来源分两条路：

* **只读（bundle）**：只做校验。需要写的项一律跳过；`shell` 不能执行时给出
  「请用 TrollStore 重新安装 App」，而不是再跑一次注定失败的补签。
* **可写（Documents）**：保留原有全部修复能力。

### 2.2 SDK 注入目标错了

构建真正读取的是 `$THEOS/sdks`，而 `$THEOS` 是 `Documents/Workbench/Toolchain/theos-runtime`
（可写覆盖层，`sdks` 是真实目录）。旧代码把 SDK 往 `bundle/theos-full/sdks` 复制。

**修复**：先看覆盖层与包内是否已有 `iPhoneOS*.sdk`；没有才从包内 `sdks/`、`theos-full/sdks/`、
`theos-root/theos/sdks/` 找源，**软链到覆盖层 `sdks/`**（SDK 几十到几百 MB，软链省空间），
失败才复制；失败时如实报「覆盖层不可写」。完整性检查（⑨）也同时覆盖两个目录。

### 2.3 `selfheal.log` 写到只读的 Bundle 容器

```
[[self.installRoot stringByDeletingLastPathComponent] .../selfheal.log]
```

bundle 布局下这个是 `/var/containers/Bundle/Application/<UUID>/`，不可写 →
自检日志从来没落盘过。

**修复**：固定写 `Documents/Workbench/selfheal.log`（目录不存在则创建）。

### 2.4 `selfHealWithProgress` 的「关键文件缺失 → 重新展开」

包内布局下 `reinstallWithProgress` → `uninstall`（已拒绝删 bundle）→ `install`（src==dst 直接返回）
→ 报「成功」。等于告诉用户修好了，实际什么都没做。

**修复**：包内布局下直接失败并说明「包内工具链随 App 安装，运行期无法重新展开，请重装 App」，
不再空跑。

### 2.5 组件页「移除 SDK」删不到

`remove:` 里删的是 `installRoot/sdks/<name>`（现在是只读 bundle），点了没反应。

**修复**：按 `theosPath/sdks` → `writableRoot/theos-runtime/sdks` → `installRoot/sdks`
顺序逐个删除（软链删除不会动到包内实体）。

### 2.6 「清理旧解包副本」会误删可写覆盖层

`removeLegacyExtraction` / `legacyExtractionBytes` 只跳过带 `.installed` 的目录，
`theos-runtime`（覆盖层，里面有 makefiles 软链，也可能有用户下载的 SDK）没有该标记 →
会被一起删掉，构建直接废掉。

**修复**：显式跳过 `theos-runtime`；同时不再要求 `Documents/.installed` 存在
（1.4.51 全新安装时该标记可能不存在，但旧副本仍然占着 1~2 GB）。

## 3. 界面误导

### 3.1 「重新展开」按钮在 bundle 布局下是空操作

`primaryAction` 在「已就绪」时调 `reinstallToolchain`，而它现在只会弹一个
「会删除 Documents…重新解包」的对话框，点下去什么都不会变。

**修复**：
* 主按钮：bundle 布局 → `自检并修复`（未就绪 → `立即自检`；不能执行 → `查看修复建议`）；
  Documents 布局保持原行为。
* 次按钮：bundle 布局改为 `复制诊断`（原来两个按钮都指向自检，重复）。
* 修复建议弹窗文案保留（包内不可执行时只可能靠重装）。

### 3.2 版本号显示「—」

包内布局在第一次「安装」之前 `installedVersion` 为空；`diagnostics` 直接把它当版本号。
**修复**：bundle 来源且无记录时回落到包内 `Toolchain.version` 指纹。

## 4. 健康检查误报

`WorkbenchHealth` 只查 `Toolchain/sdks/iPhoneOS16.5.sdk` 且要求 `usr/include/stdio.h`。
布局一变（16.5 注入位置、`usr/include` 是软链）就报「内置工具链不完整」。

**修复**：按 `$THEOS/sdks`、`Toolchain/sdks`、`Toolchain/theos-full/sdks`、
`Toolchain/theos-root/theos/sdks` 依次扫描，任意一个带 `SDKSettings.json/plist`
的 `iPhoneOS*.sdk` 即视为可用，并列出实际可用版本。

## 5. 静态检查

```
python3 scripts/lint_objc.py
→ 101 个源文件 / 103 个头文件；结论：无错误级问题（仅 18 处 W3 error:NULL 警告）
括号/引号平衡检查（自写脚本，忽略注释与字符串）
→ 改动文件全部 OK
```

本机没有 Xcode / iOS SDK，无法本地编译；真正的编译验证由 CI（macOS runner）完成。
上一版 1.4.51 的 CI `构建` 步骤已通过，本次改动只涉及同一批文件，风险集中在：

* `SPIsInAppBundle` 为新增 static 函数，位于 `SPMachOMagic` 之前，调用点在其后；
* `sdkNames` / `writableSDKs` 为新增局部变量，`sdkList` 已彻底移除（⑨ 改用目录遍历）；
* `WBTheosToolsController` 新增 `secondaryAction` / `bundleRootNow`，均在类扩展里声明。

## 6. 仍需真机确认

1. TrollStore 安装 1.0 GB / 39,703 条目 / 656 个 Mach-O 需要几分钟，安装后
   `helpers/bash` 是否可执行（工具链页「关键文件」逐项状态 + `复制诊断` 里 `shellOK`）。
2. 若仍 `rc=85 Bad executable`，说明安装端没有给嵌套二进制签名 —— 需要另找执行方案，
   不能再靠「解包 + 补签」重复尝试。
3. 清理旧副本后 `Documents/Workbench/Toolchain` 应只剩 `theos-runtime/`（可写覆盖层）
   与已下载组件；构建仍应正常。

## 7. 补记（1.4.53）：包内只读让 shebang 修复失效

`healChecksInRoot` 第 ⑩ 项原本的作用是：Theos 的 `bin/logos.pl`、`bin/dm.pl`
等脚本 shebang 写死 `#!/usr/bin/perl`，沙盒里没有这个路径，exec 会直接 ENOENT
（报错只有一句 cannot execute）。做法是找到工具链里真实的 perl，把 shebang 改成
它的绝对路径。

1.4.51 把工具链放进 bundle 后，`$THEOS` 是可写覆盖层
（`Documents/Workbench/Toolchain/theos-runtime`），但覆盖层的 `bin` 是指向包内的
**软链**——往软链里写等于往只读 bundle 写，修复必然失败。`.xm/.x` 工程会在
Logos 预处理阶段直接失败，属于「构建起不来」的一种。

**修复**

1. `writableTheosPath`：`bin` 改为真实目录；`#!` 开头且 < 2 MB 的文件（脚本）
   复制到覆盖层，其余仍软链到包内。脚本副本可写，shebang 才有意义。
2. 第 ⑩ 项：目标改成 `$THEOS/bin`（覆盖层副本），判定从「扩展名 == pl」改成
   「以 #! 开头」（`logos`、`dm` 这类无扩展名脚本同样处理），并且先做体积/魔数
   检查，避免把大二进制读成字符串。
3. 覆盖层重建时清掉除 `sdks/` 以外的旧内容：重装 App 后包路径变化，旧软链全部失效，
   旧脚本副本里的 shebang 也指向旧路径，必须重建（`sdks/` 是用户下载的 SDK，保留）。

验证方式（真机）：`Documents/Workbench/Toolchain/theos-runtime/bin/logos.pl` 存在且
第一行是 `#!<bundle>/Toolchain/theos-root/usr/bin/perl`；构建 .xm 工程时 `make`
不再报 `cannot execute`。
