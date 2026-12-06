#!/usr/bin/env python3
"""把交叉产物里"需要 GLIBC_2.38"的少量符号降级到老盒子能解析的 GLIBC_2.17 版本。

背景：reader-test/sysroot 里的 dev 包来自 deb13（trixie，glibc 2.41），交叉编出的
native-reader / libreader_native.so / libmupdf.so.25.1 / libmujs.so.3 连带要求
GLIBC_2.38，而 125 是 bookworm（glibc 2.36），ldd 直接报
    version `GLIBC_2.38' not found
重编 mupdf（71M）不现实，实际卡住的只有 4 个符号，且都是 glibc 2.38 才引入的新变体：

  fmod / fmodf           2.38 改成正确舍入版；2.17 老版对渲染坐标够用
  __isoc23_sscanf        2.38 的 C23 变体（多认 0b 前缀），等价 __isoc99_sscanf
  __isoc23_strtoul       同上，等价 strtoul（无 __isoc99_ 前缀版）

做法：ELF 里把该符号的 .gnu.version 条目置为 1（*global*，即"不指定版本"），
ld 于是在 libc/libm 里按名字绑定到默认版本（2.36 里就是 GLIBC_2.17）；
名字本身在 2.36 里不存在的，顺手在 .dynstr 里就地改写成等价老名（等长或更短 + NUL）。

用法：
    python3 tools/glibc-compat.py <输入 ELF> <输出 ELF>
    python3 tools/glibc-compat.py --check <ELF>     # 只报告，不改
"""
import struct
import sys

SHT_DYNSYM = 11
SHT_GNU_VERNEED = 0x6FFFFFFE
SHT_GNU_VERSYM = 0x6FFFFFFF

VER_NDX_GLOBAL = 1  # "no version"：按名字绑定

# 2.36 里不存在的名字 -> 等价的、确实存在于 2.36 的老名字。
# 值必须是真名字的前缀或等长，才能就地覆盖 .dynstr（多余的字节补 NUL）。
RENAME = {
    "__isoc23_sscanf": "__isoc99_sscanf",
    "__isoc23_strtoul": "strtoul",
    "__isoc23_strtol": "strtol",
    "__isoc23_strtoull": "strtoull",
}
# 名字在 2.36 里存在（只是版本号新），只降版本即可。
DOWNGRADE_ONLY = {"fmod", "fmodf", "fmodl", "powf", "expf"}


class Elf:
    def __init__(self, blob):
        if blob[:4] != b"\x7fELF" or blob[4] != 2 or blob[5] != 1:
            raise SystemExit("只支持小端 ELF64")
        self.b = bytearray(blob)
        e_shoff = struct.unpack_from("<Q", self.b, 0x28)[0]
        e_shentsize = struct.unpack_from("<H", self.b, 0x3A)[0]
        e_shnum = struct.unpack_from("<H", self.b, 0x3C)[0]
        self.secs = []
        for i in range(e_shnum):
            off = e_shoff + i * e_shentsize
            (name, typ, _, _, sh_off, sh_size, link, _info, _, entsize) = struct.unpack_from(
                "<IIQQQQIIQQ", self.b, off)
            self.secs.append({"name": name, "type": typ, "off": sh_off,
                              "size": sh_size, "link": link, "entsize": entsize})
        self.dynsym = next(s for s in self.secs if s["type"] == SHT_DYNSYM)
        self.dynstr = self.secs[self.dynsym["link"]]
        self.versym = next((s for s in self.secs if s["type"] == SHT_GNU_VERSYM), None)

    def str_at(self, off):
        end = self.b.index(b"\0", off)
        return bytes(self.b[off:end]).decode("latin1")

    def verneed_entries(self):
        """[{'aux': 偏移, 'other': 索引, 'nameoff': 名字在 .dynstr 的偏移, 'name': 名字}]"""
        out = []
        sec = next((s for s in self.secs if s["type"] == SHT_GNU_VERNEED), None)
        if not sec:
            return out
        p = sec["off"]
        while True:
            _ver, cnt, _file, aux, nxt = struct.unpack_from("<HHIII", self.b, p)
            q = p + aux
            for _ in range(cnt):
                _hash, _flags, other, nameoff, anext = struct.unpack_from("<IHHII", self.b, q)
                out.append({"aux": q, "other": other & 0x7FFF, "nameoff": nameoff,
                            "name": self.str_at(self.dynstr["off"] + nameoff)})
                if not anext:
                    break
                q += anext
            if not nxt:
                break
            p += nxt
        return out

    def verneed(self):
        return {e["other"]: e["name"] for e in self.verneed_entries()}

    def symbols(self):
        """[(索引, 名字, 版本索引, st_name偏移)]，只列未定义（引用外部）的。"""
        out = []
        n = self.dynsym["size"] // 24 if self.dynsym["entsize"] in (0, 24) else 0
        for i in range(n):
            off = self.dynsym["off"] + i * 24
            nameoff, _info, _other, shndx = struct.unpack_from("<IBBH", self.b, off)
            if not nameoff or shndx != 0:
                continue
            vidx = 0
            if self.versym:
                vidx = struct.unpack_from("<H", self.b, self.versym["off"] + 2 * i)[0] & 0x7FFF
            out.append((i, self.str_at(self.dynstr["off"] + nameoff), vidx, nameoff))
        return out


def elf_hash(name):
    h = 0
    for c in name.encode():
        h = (h << 4) + c
        g = h & 0xF0000000
        if g:
            h ^= g >> 24
        h &= ~g & 0xFFFFFFFF
    return h


def downgrade_verneed(elf):
    """把 .gnu.version_r 里 "GLIBC_2.38" 这条需求改写成 GLIBC_2.17。

    只把符号的 versym 置 1 不够：ld 会先逐条校验 verneed 声明的版本在依赖里
    存在，缺了照样报 `version GLIBC_2.38 not found`。两个名字都是 10 字节，
    就地覆写 + 重算 vernaux 的 hash 即可。改完这个索引不再被任何符号引用
    （都指向 1 了），多一条同名需求无害。
    """
    n = 0
    for e in elf.verneed_entries():
        if e["name"] != "GLIBC_2.38":
            continue
        soff = elf.dynstr["off"] + e["nameoff"]
        raw = bytes(elf.b[soff:soff + 11])
        if raw != b"GLIBC_2.38\0":
            print(f"   !! verneed 名字不是预期的 GLIBC_2.38（{raw!r}），跳过")
            continue
        elf.b[soff:soff + 10] = b"GLIBC_2.17"
        struct.pack_into("<I", elf.b, e["aux"], elf_hash("GLIBC_2.17"))
        n += 1
    return n


def rehash_verneed(elf):
    """把每条 vernaux 的 vna_hash 重算成当前名字的 ELF hash。

    就地改名（GLIBC_2.38 -> GLIBC_2.17）之后**必须**重算：ld.so 是拿 hash 去依赖的
    .gnu.version_d 里比对，hash 还对 2.38 的值时，2.36 的 libc 里永远找不到，
    报的却是 `version GLIBC_2.17 not found`（名字新、hash 旧，最容易看糊涂）。
    """
    n = 0
    for e in elf.verneed_entries():
        cur = struct.unpack_from("<I", elf.b, e["aux"])[0]
        want = elf_hash(e["name"])
        if cur != want:
            struct.pack_into("<I", elf.b, e["aux"], want)
            n += 1
    return n


def process(src, dst=None, check=False):
    elf = Elf(open(src, "rb").read())
    vmap = elf.verneed()
    bad = set(k for k, v in vmap.items() if v == "GLIBC_2.38")
    hits = [(i, n, no) for i, n, v, no in elf.symbols() if v in bad]
    print(f"== {src}")
    print("   GLIBC_2.38 版本索引: %s，命中符号: %s"
          % (sorted(bad) or "无", [n for _, n, _ in hits] or "无"))
    if check:
        return len(hits) if hits else (1 if bad else 0)
    if not hits:
        # 符号已经都降过（versym=1），但 verneed 里那条 2.38 声明还可能留着
        # —— 上一轮就是漏了这步，盒上仍报 version not found。
        if bad and downgrade_verneed(elf):
            print("   .gnu.version_r: GLIBC_2.38 需求 -> GLIBC_2.17")
        if rehash_verneed(elf):
            print("   .gnu.version_r: 重算 vna_hash")
        if dst:
            open(dst, "wb").write(elf.b)
        return 0
    for i, name, nameoff in hits:
        base = name.split("@")[0]
        newname = RENAME.get(base)
        if newname is None and base not in DOWNGRADE_ONLY:
            print(f"   !! {base} 没有已知的 2.36 等价物，跳过")
            continue
        struct.pack_into("<H", elf.b, elf.versym["off"] + 2 * i, VER_NDX_GLOBAL)
        if newname:
            # 就地改写 .dynstr：老名必须不更长，尾部补 NUL。注意这里只改
            # "未定义符号的名字"（本库去依赖里找），不涉及本库导出符号，
            # 因此 .gnu.hash 不需要重算。
            soff = elf.dynstr["off"] + nameoff
            if len(newname) > len(base):
                print(f"   !! {base} -> {newname} 更长，无法就地改写")
                continue
            elf.b[soff:soff + len(base)] = newname.encode() + b"\0" * (len(base) - len(newname))
        print(f"   {base} -> {newname or base}(不指定版本)")
    if downgrade_verneed(elf):
        print("   .gnu.version_r: GLIBC_2.38 需求 -> GLIBC_2.17")
    if rehash_verneed(elf):
        print("   .gnu.version_r: 重算 vna_hash")
    if dst:
        open(dst, "wb").write(elf.b)
        print(f"   写入 {dst}")
    return len(hits)


if __name__ == "__main__":
    a = sys.argv[1:]
    if len(a) >= 2 and a[0] == "--check":
        sys.exit(1 if process(a[1], check=True) else 0)
    if len(a) != 2:
        raise SystemExit(__doc__)
    process(a[0], a[1])
