# 代码审查记录 · 1.4.46 / 1.4.47（Build 351 / 352）

范围：`App/` 下 101 个源文件 / 103 个头文件（Plugins 与 Vendor 为第三方代码，不在本轮范围）。
方法：先读实现再下结论；可疑点用脚本回放验证；修完后跑 `scripts/lint_objc.py`
与 `scripts/check-balance.py` 全量复核。本轮无 iOS SDK / Theos，未做编译验证。

## 一、修复的缺陷

| # | 位置 | 问题 | 影响 | 修法 |
|---|---|---|---|---|
| 1 | `SPSession.m -launch:args:` | `int pfd[2], efd[2];` 未初始化，`pipe()` 失败时仍 `close(pfd[0])` | 关闭随机 fd（App 自己的 socket / 文件 / 标准输入输出），随后出现无法解释的网络或写文件失败 | 初始化为 `{-1,-1}`，并补 `efd` 的失败清理 |
| 2 | 同上（spawn 降级链） | 起不来时用 `/bin/sh` 重试，但沿用原 `argv` | `sh` 把 `argv[1]` 当脚本：有参数时参数被当脚本执行；无参数时读 stdin 后 **exit 0**，失败被当成成功 | 按目标类型重建 argv：脚本 / shell / 二进制（`sh -c 'exec "$0" "$@"'`）三种；候选 shell 不存在则跳过 |
| 3 | `SPSession.m -runShell:` | 临时脚本删除逻辑包在 `onFinish` 包装里 | 调用方在 `runShell` 之后重设 `onFinish` 会覆盖包装，`wb-exec-*.sh` 永久留在 tmp | 新增 `cleanupPaths`，`finishNotifying` 统一删除 |
| 4 | `TFAIISHHub.m` / `TFAIBuildQueue.m` / `DXRemoteSettings.m` / `Studio.m` | 重复创建 `NSTimer` 前未 `invalidate` | 旧 timer 继续跑：重复刷新、耗电、控制器不释放 | 创建前先 `invalidate` |
| 5 | `SPJITService.m -sendCommand:error:` | 与 helper 的 socket 无超时，`read()` 永久阻塞 | `_probePending` 不复位 → 本次进程内 JIT 状态再也不刷新；探测队列被占死 | socket 设 3s 收发超时；`write` 处理部分写与 EINTR；超时置失败态 |
| 6 | `SPBuilder.m` 签名命令 | 字符串里写 `\(` / `\)`，clang 吃掉反斜杠 | 生成的 `find ... ( ... )` 在 sh 里语法错误，补签静默不执行，产物 dylib 未签名 | 改为 `\\(` / `\\)`，并回放验证转义结果 |

## 二、静态检查新增

- **E4（错误级）**：`int x[2]`（无初始化）+ `pipe(x)` + `close(x[0])`。
  用 1.4.45 的 `SPSession.m` 回放，命中 `pfd` / `efd` 两项，确认规则有效。
- **W5（警告级）**：`self.xxx = [NSTimer ...]` 同一行及前两行没有 `invalidate`。
  当前代码 0 命中；4 处历史问题已修。

## 三、审查过、确认无问题的点

| 位置 | 结论 |
|---|---|
| `Runtime/Binary/TFAIBinary.m` `DecodeHex` | 先校验每个 token 长度为偶数，`substringWithRange(NSMakeRange(i,2))` 不会越界 |
| `Incoming/TFShareTransfer.m` | `TFShareTransferOriginalName` 有 `name.length <= Prefix.length+38` 守卫，两次截取均安全 |
| `SDKResources.m` / `WorkbenchHealth.m` / `main.m` 的 `iPhoneOS*.sdk` 截取 | 同一分支已限定 `hasPrefix:@"iPhoneOS"` + `hasSuffix:@".sdk"`，长度至少 12 |
| `ArchiveImport.m` 解包 | 拒绝 `..` 路径段、符号链接、硬链接、非普通文件；单文件与总大小有上限；解压后校验字节数 |
| `SPSession +runSyncShell:` | 主线程调用直接拒绝；等待有 `timeout+10s` 硬上限，不会永久卡死 |
| `SPBuilder buildProject:` | 产物导出与收集整体在后台队列，主线程只做 UI 回调；`SPJob.startedAt` 在 init 中赋值 |
| `SPProcessGuard` | `applyRootPersonaToAttr:` 的 `return NO` 之后是**有意保留**的旧实现（非越狱环境不再提权），不是漏删 |
| `WBVersionProbe` | 探测进行中再次调用会直接返回且不回调；现有唯一调用方的在途探测本身会 reload，行为可接受 |

## 四、观察到但本轮不改的点

1. `SPSession.runShell` 里 AOJIT 直跑失败后会把 `result`/`finished` 复位再回落 sh；
   复位逻辑依赖 `launch:` 在失败路径不登记 pid，当前实现成立，但耦合较紧，后续可抽成显式状态机。
2. `SPToolchainInstaller` 的 shebang 重写会把 `#!/usr/bin/perl` 改成沙盒内的绝对路径；
   App 更新导致容器 UUID 变化后需要自检再跑一次才能修复（自检本身每次启动会跑，可接受）。
3. `SPSettings.load` 没有读取 `autoSnapshotBeforeBuild`（始终取默认 YES），
   与 save 写入的字段不对称；等有界面入口时再补。

## 五、1.4.48 追加（弃用 API 清理 + 远端加固）

| # | 位置 | 问题 | 修法 |
|---|---|---|---|
| 7 | `WBReverseController.m` | `initWithDocumentTypes:inMode:` 自 iOS 14 弃用 | 改 `initForOpeningContentTypes:asCopy:YES`（与其它 4 处一致） |
| 8 | `TFAIISHTerminal.m` | `contentEdgeInsets` 自 iOS 15 弃用 | 改 `UIButtonConfiguration`；动态标题同步 `configuration.title` |
| 9 | `SPRemoteServer.m -resolve:` | 仅字符串前缀比较、不解析软链 → 软链可越出 root；`projects-evil` 前缀误判 | 拒绝末段软链 + 按解析后的真实路径判断「等于 root / 在 root/ 内」 |
| 10 | `SPRemoteServer.m` 请求体 | `Content-Length` 无上限，读取前不校验 | 8MB 上限，超限直接 413，且判断在读取之前 |
