#!/usr/bin/env python3
"""把 App 包内所有 Mach-O 的代码签名真正剥掉。

为什么需要：TrollStore 安装时对整包执行 `ldid -s`。只要某个二进制里还留着
旧的 LC_CODE_SIGNATURE，ldid 扩容签名区时会命中
`ldid.cpp(529) stream.sputn(...) == writ` 断言，安装直接返回 175。

`codesign --remove-signature` 对**由 ldid 签过的**文件会失败（而且我们当时是
check=False，静默忽略了），所以这里直接按 Mach-O 结构做：
找到 LC_CODE_SIGNATURE → 把文件截断到 dataoff → 该 load command 清零。

支持 thin / fat（含 fat64）。
用法：python3 scripts/strip_macho_signatures.py <app目录>
输出：修改了多少个文件
"""
import os
import struct
import sys

MH_MAGIC = 0xFEEDFACE
MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
LC_CODE_SIGNATURE = 0x1D
LC_NULL = 0x0


def strip_thin(data: bytes):
    """返回 (新数据, 是否改过)。无法解析时原样返回。"""
    if len(data) < 32:
        return data, False
    magic = struct.unpack_from("<I", data, 0)[0]
    is64 = magic == MH_MAGIC_64
    if not is64 and magic != MH_MAGIC:
        return data, False
    header_size = 32 if is64 else 28
    ncmds = struct.unpack_from("<I", data, 16)[0]
    off = header_size
    for _ in range(ncmds):
        if off + 8 > len(data):
            return data, False
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmdsize < 8 or off + cmdsize > len(data):
            return data, False
        if cmd == LC_CODE_SIGNATURE:
            dataoff, datasize = struct.unpack_from("<II", data, off + 8)
            if dataoff >= len(data):
                return data, False
            out = bytearray(data[:dataoff])
            # 该 load command 清零（LC_NULL），避免留下指向已删除数据的指针。
            # **cmdsize 必须保持原值**：linkedit_data_command 是 16 字节，
            # 以前写成 24 会让 sizeofcmds 与实际命令长度差 8 字节，
            # ldid 再追加 LC_CODE_SIGNATURE 时新旧命令就重叠了。
            struct.pack_into("<II", out, off, LC_NULL, cmdsize)
            if cmdsize > 8:
                out[off + 8:off + cmdsize] = b"\0" * (cmdsize - 8)
            return bytes(out), True
        off += cmdsize
    return data, False


def strip_fat(data: bytes):
    if len(data) < 8:
        return data, False
    magic = struct.unpack_from(">I", data, 0)[0]
    is64 = magic == FAT_MAGIC_64
    if magic not in (FAT_MAGIC, FAT_MAGIC_64):
        return data, False
    nfat = struct.unpack_from(">I", data, 4)[0]
    if nfat == 0 or nfat > 64:
        return data, False

    entry_size = 32 if is64 else 20
    arches = []
    for i in range(nfat):
        base = 8 + i * entry_size
        if base + entry_size > len(data):
            return data, False
        if is64:
            cputype, cpusub, offset, size, align, _ = struct.unpack_from(">iIIIQQ", data, base)
        else:
            cputype, cpusub, offset, size, align = struct.unpack_from(">iIIII", data, base)
        arches.append([cputype, cpusub, offset, size, align])

    changed = False
    out = bytearray()
    header = bytearray(data[:8 + nfat * entry_size])
    cursor = 8 + nfat * entry_size
    out[:] = header
    for arch in arches:
        cputype, cpusub, offset, size, align = arch
        blob = data[offset:offset + size]
        newblob, did = strip_thin(blob)
        if did:
            changed = True
        # 按原来的对齐补零
        while cursor % max(align or 1, 1) != 0:
            out.append(0)
            cursor += 1
        new_offset = cursor
        out += newblob
        cursor += len(newblob)
        arch[2], arch[3] = new_offset, len(newblob)

    if not changed:
        return data, False
    for i, arch in enumerate(arches):
        base = 8 + i * entry_size
        cputype, cpusub, offset, size, align = arch
        if is64:
            struct.pack_into(">iIIIQQ", out, base, cputype, cpusub, offset, size, align, 0)
        else:
            struct.pack_into(">iIIII", out, base, cputype, cpusub, offset, size, align)
    return bytes(out), True


def main(root, excludes=()):
    total = changed = failed = 0
    targets = []
    if os.path.isfile(root):
        targets.append(root)
    else:
        for dirpath, _, files in os.walk(root):
            for name in files:
                targets.append(os.path.join(dirpath, name))
    skip = {os.path.realpath(x) for x in excludes}
    for path in targets:
            if os.path.islink(path):
                continue
            if os.path.realpath(path) in skip:
                continue   # 这些稍后由 codesign 重新签名，不要动
            try:
                with open(path, "rb") as fh:
                    blob = fh.read()
                if len(blob) < 8:
                    continue
                magic_le = struct.unpack_from("<I", blob, 0)[0]
                magic_be = struct.unpack_from(">I", blob, 0)[0]
                if magic_le in (MH_MAGIC, MH_MAGIC_64):
                    total += 1
                    new, did = strip_thin(blob)
                elif magic_be in (FAT_MAGIC, FAT_MAGIC_64):
                    total += 1
                    new, did = strip_fat(blob)
                else:
                    continue
                if did:
                    with open(path, "wb") as fh:
                        fh.write(new)
                    changed += 1
            except Exception as exc:  # noqa: BLE001
                failed += 1
                print("  跳过 %s：%s" % (path, exc))
    print("Mach-O 扫描 %d 个，剥离签名 %d 个，失败 %d 个" % (total, changed, failed))
    return 0


if __name__ == "__main__":
    args = sys.argv[1:]
    root = args[0] if args else "build/device/Workbench.app"
    excludes = [a for a in args[1:] if a]
    sys.exit(main(root, excludes))