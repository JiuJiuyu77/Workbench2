# 工具链审计记录 · 1.4.49（Build 354）

针对反馈「构建还是起不来 / 版本读取失败 / 编译 SDK 与最低系统显示错误」，逐条核对设备日志
（`workbench.log`、`Workbench-startup.log`、`selfheal.log`）后定位到 4 个独立问题。

## 一、构建起不来：工具链二进制不能执行（errno 85）

日志证据：

```
使用 shell：…/Documents/Workbench/Toolchain/helpers/bash
[!] 子进程启动失败：…/helpers/bash（errno 85: Bad executable (or shared library)）
JIT 子进程：posix_spawn 失败 rc=85 (Bad executable (or shared library))
```

`helpers/bash` 文件在、执行位在，但 `posix_spawn` 返回 **EBADEXEC(85)**，说明内核拒绝加载
这个 Mach-O（签名无效 / 文件被截断）。根因链：

1. 1.4.35 起工具链改成 `Resources/Toolchain.tar.gz`，首次启动解包到 `Documents/Workbench/Toolchain`。
   **TrollStore 安装时只会给 app bundle 里的 Mach-O 补签**，压缩包里的东西它看不到，
   解出来的二进制保留的是 CI 上 `codesign --sign -` 的 ad-hoc 签名；
2. 原来的代码在解包后**已经不再跑 ldid 补签**（1.4.35 的注释：「这里不再重复跑 ldid」），
   于是这些二进制在设备上就不一定能 exec；
3. 旧的平铺布局（`Workbench.app/Toolchain/…`）之所以能用，是因为 TrollStore 安装时统一
   用 ldid 给整个 bundle 签了名。

**修复**

- `scripts/build.py`：把工具链里的 `ldid` 复制到 `app/bin/ldid`。TrollStore 安装时会给
  整个 bundle 补签，这份 ldid 因此**一定可执行**，用来给解包出来的工具链补签，避免
  「ldid 自己也需要签名」的鸡生蛋。
- `SPToolchainInstaller`：新增进程内补签（`posix_spawn ldid -S/-s`，**不经过 shell**），
  解包后先签 `helpers/bash` 与 `ldid`，再签其余 Mach-O；签完**真跑一次 `bash -c` 验证**。
- 组件下载（OLLVM / 逆向工具 / SDK）原来也靠 `runSyncShell` + `find|xargs ldid` 补签 ——
  shell 坏了这一步就静默失败（还带 `|| true`）。改成同一个进程内补签接口。
- 启动时 `ensureExecutableWithCompletion:`：老版本装好的工具链不会重新展开，升级后仍可能
  是坏的，所以每次启动后台确认一次 shell 能执行，不能执行就自动补签。

## 二、`resolveShell` 把「没找到」永久锁死

```objc
static dispatch_once_t once;
dispatch_once(&once, ^{ …扫描候选… });
return cached.length ? cached : @"/bin/sh";
```

首次调用如果发生在工具链还没展开时，`once` 已经消费掉，之后**即使 bash 已经落盘也不会
再扫**，整个进程都回退 `/bin/sh`（沙盒里不存在）——日志里 14:00–14:12 那一串
`子进程启动失败：/bin/sh（errno 2）` 就是这个。改为加锁重扫（没找到时 2 秒节流），
只缓存成功的路径。

## 三、解包没有大小校验（截断无人发现）

`archive_read_data` 写入磁盘时不比对 `archive_entry_size`。空间不足或 IO 错误会写出
「半个二进制」，文件在、执行位在，一 spawn 就是 EBADEXEC。现在逐条目比对，不一致直接
报「解压不完整：xxx（应为 N 字节，实际 M）」并终止；同时在**删除旧工具链之前**检查可用
空间（< 1.2GB 直接拒绝，不动现有安装）。

## 四、编译 SDK / 最低系统显示「配置有误」

`SDKResources.m` 只认 `Workbench.app/Toolchain/sdks`（1.4.34 时代的包内布局）。工具链搬到
`Documents` 之后这个目录根本不存在，于是 `TMCSDKBuildSettings` 返回 nil，界面显示
「配置有误」，SDK 选择器把每个选项都标成「未安装」，`saveSDKValue` 也拒绝保存。

现在 SDK 目录按实际布局探测：`theosPath/sdks` → `theos-full/sdks` → `sdks` →
`theos/sdks` → `theos-root/theos/sdks` → 旧包内目录；完整性判据改成
`SDKSettings.json/plist`（与自检一致，不再要求 `usr/include`）。请求的版本不存在时回退到
已安装的最高版本，界面显示的就是真实会用的版本；选择器列出实际安装的版本。

## 五、工具链页重做

原来的三块（安装位置 / 可安装组件 / 当前版本）看不出「为什么构建起不来」。新版：

1. **状态卡**：已就绪 / 需要修复 / 未安装 + 版本指纹 + 可用空间；点开可「重新展开」「只补签」
   「复制诊断信息」。
2. **关键可执行文件**：bash / ldid / clang / make / perl 等逐项显示「缺失 / 文件在但不可执行 /
   可执行」与实际大小、相对路径。
3. 可安装组件（原样保留）。
4. 版本探测（原样保留，带「已安装（版本读取失败）」说明）。

## 六、验证边界

- 本机没有 iOS SDK/Theos，只做到：静态检查（`lint_objc.py` 无 E 级）、括号平衡、CI 编译通过。
- 真机上能否 exec 仍取决于设备是否允许 ad-hoc 子进程；1.4.49 把「谁签名、什么时候签、
  签完怎么验证」都做成了可见的（页面 + 日志），若仍失败，日志会给出 ldid 的退出码与原因。
