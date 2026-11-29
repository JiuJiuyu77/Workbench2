#!/bin/bash
# 把 busybox 编成 iOS arm64 原生二进制放进 BundledToolchain/bin。
#
# 目的：让 ls/cat/grep/sed/awk/find/tar/... 走原生 arm64，不再进 iSH 的 x86 解释器。
# 来源：xerub/busybox-apple（busybox 的 Apple 平台移植，含 arm64 arch 支持）。
#
# 用法：bash scripts/fetch_busybox.sh <BundledToolchain 目录>
# 退出码非 0 只表示「这次没编出来」，调用方可以选择忽略（构建继续，只是没有 busybox）。
set -uo pipefail

TC="${1:-BundledToolchain}"
PIN="${BUSYBOX_PIN:-master}"
WORK="${RUNNER_TEMP:-/tmp}/busybox-apple"

echo "==> busybox: 目标目录 ${TC}，pin=${PIN}"
[ -d "$TC" ] || { echo "!! 找不到工具链目录：$TC"; exit 1; }

rm -rf "$WORK"
git clone -q --depth 1 https://github.com/xerub/busybox-apple.git "$WORK" || {
  echo "!! clone 失败（网络）"; exit 1; }

cd "$WORK" || exit 1

SDK="$(xcrun --sdk iphoneos --show-sdk-path)" || { echo "!! 找不到 iPhoneOS SDK"; exit 1; }
CC_LINE="$(xcrun --sdk iphoneos -f clang) -arch arm64 -isysroot $SDK -miphoneos-version-min=15.0"
echo "==> CC: $CC_LINE"

# 只要单文件 busybox（applet 用符号链接），静态、不带 PAM/SELinux 这类 Linux 专属特性。
make defconfig >/dev/null 2>&1 || { echo "!! defconfig 失败"; exit 1; }
# defconfig 面向 Linux，会打开 utmp/shadow/syslog 等 Darwin 上没有头文件的特性，
# 这里统一关掉，只保留纯 coreutils 能力的 applet。
for sym in CONFIG_FEATURE_UTMP CONFIG_FEATURE_WTMP CONFIG_LOGIN CONFIG_LOGIN_SCRIPTS \
           CONFIG_FEATURE_SECURETTY CONFIG_PASSWD CONFIG_ADDUSER CONFIG_ADDGROUP \
           CONFIG_DELUSER CONFIG_DELGROUP CONFIG_CHPASSWD CONFIG_SU CONFIG_FEATURE_SUID \
           CONFIG_CROND CONFIG_CRONTAB CONFIG_SYSLOGD CONFIG_KLOGD CONFIG_FEATURE_IPC_SYSLOG \
           CONFIG_KBD_MODE CONFIG_DPKG CONFIG_DPKG_DEB CONFIG_FEATURE_DPKG_DEB_COMPRESSED \
           CONFIG_ASH CONFIG_HUSH CONFIG_CTTYHACK \
           CONFIG_TC CONFIG_FEATURE_MOUNT_NFS CONFIG_FEATURE_MOUNT_CIFS CONFIG_SELINUX \
           CONFIG_FEATURE_VOLUMEID_EXT CONFIG_FEATURE_VOLUMEID_NTFS \
           CONFIG_FEATURE_VOLUMEID_FAT CONFIG_FEATURE_VOLUMEID_LINUXSWAP \
           CONFIG_FEATURE_VOLUMEID_REISERFS CONFIG_FEATURE_VOLUMEID_JFS \
           CONFIG_FEATURE_VOLUMEID_XFS CONFIG_FEATURE_VOLUMEID_BTRFS \
           CONFIG_FEATURE_VOLUMEID_LVM CONFIG_FEATURE_VOLUMEID_RAID \
           CONFIG_FEATURE_VOLUMEID_CRAMFS CONFIG_FEATURE_VOLUMEID_ROMFS \
           CONFIG_FEATURE_VOLUMEID_SQUASHFS CONFIG_FEATURE_VOLUMEID_MINIX \
           CONFIG_FEATURE_VOLUMEID_OCFS2 CONFIG_FEATURE_VOLUMEID_LINUXRAID \
           CONFIG_FEATURE_VOLUMEID_EXFAT CONFIG_FEATURE_VOLUMEID_BCACHE; do
  sed -i '' -e "s/^${sym}=y/# ${sym} is not set/" -e "s/^# ${sym} is not set/# ${sym} is not set/" .config 2>/dev/null || true
  grep -q "^${sym}=" .config && sed -i '' -e "s/^${sym}=.*/# ${sym} is not set/" .config || true
done

sed -i '' \
  -e 's/^CONFIG_STATIC=.*/# CONFIG_STATIC is not set/' \
  -e 's/^CONFIG_PIE=.*/# CONFIG_PIE is not set/' \
  -e 's/^CONFIG_INSTALL_APPLET_SYMLINKS=.*/CONFIG_INSTALL_APPLET_SYMLINKS=y/' \
  -e 's/^CONFIG_INSTALL_APPLET_HARDLINKS=.*/# CONFIG_INSTALL_APPLET_HARDLINKS is not set/' \
  -e 's/^CONFIG_FEATURE_INDIVIDUAL=.*/# CONFIG_FEATURE_INDIVIDUAL is not set/' \
  .config 2>/dev/null || true
yes "" | make oldconfig >/dev/null 2>&1 || true

if ! make -j"$(sysctl -n hw.ncpu)" CC="$CC_LINE" HOSTCC=clang >/tmp/busybox-build.log 2>&1; then
  echo "!! busybox 编译失败，错误行："
  grep -E "error:|Error [0-9]|undefined symbol|fatal error" /tmp/busybox-build.log | head -20
  exit 1
fi
[ -f busybox ] || { echo "!! 没有产出 busybox"; exit 1; }

file busybox | head -2
mkdir -p "$TC/bin"
cp busybox "$TC/bin/busybox"
chmod 755 "$TC/bin/busybox"

# 生成 applet 符号链接（只链接常用命令，避免把整表塞进包里）
APPLETS="cat chmod chown cp cut date dd df diff dirname du echo env expr false find free grep gunzip gzip head hostname id kill less ln ls md5sum mkdir mktemp mv nc netstat od patch pgrep pidof printf ps pwd readlink realpath rm rmdir sed seq sleep sort stat sync tail tar tee test time timeout touch tr true truncate tty uname uniq unlink uptime wc which whoami xargs awk xxd base64 sha256sum"
cd "$TC/bin"
for a in $APPLETS; do
  [ -e "$a" ] || ln -s busybox "$a"
done
ls -l busybox | head -1
echo "==> busybox 就绪：$(du -h busybox | cut -f1)，applet $(echo $APPLETS | wc -w) 个"