#!/usr/bin/env python3
"""Verify that CodaListenBrainz.dylib has a Mach-O constructor entry for _CodaLBInit."""

import hashlib
import os
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_CIGAM = 0xBEBAFECA

LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x02
CPU_TYPE_ARM64 = 0x0100000C


def u32(data, off):
    return struct.unpack_from("<I", data, off)[0]


def u64(data, off):
    return struct.unpack_from("<Q", data, off)[0]


def cstr(raw):
    return raw.split(b"\0", 1)[0].decode("utf-8", "replace")


def slice_arm64(data):
    if len(data) < 8 or struct.unpack_from(">I", data, 0)[0] != FAT_MAGIC:
        if len(data) >= 4 and u32(data, 0) == MH_MAGIC_64:
            return data
        raise ValueError("not a 64-bit Mach-O or fat binary")
    nfat = struct.unpack_from(">I", data, 4)[0]
    for i in range(nfat):
        off = 8 + i * 20
        cputype, _cpusub, fileoff, _size, _align = struct.unpack_from(">IIIII", data, off)
        if cputype == CPU_TYPE_ARM64:
            return data[fileoff:]
    raise ValueError("fat binary has no arm64 slice")


def parse_macho(data):
    data = slice_arm64(data)
    magic = u32(data, 0)
    if magic != MH_MAGIC_64:
        raise ValueError("unexpected Mach-O magic 0x%08x" % magic)
    ncmds = u32(data, 16)
    pos = 32
    sections = {}
    symbols = {}
    text_vmaddr = None
    for _ in range(ncmds):
        cmd = u32(data, pos)
        cmdsize = u32(data, pos + 4)
        if cmd == LC_SEGMENT_64:
            segname = cstr(data[pos + 8:pos + 24])
            vmaddr = u64(data, pos + 24)
            nsects = u32(data, pos + 64)
            if segname == "__TEXT":
                text_vmaddr = vmaddr
            sec_pos = pos + 72
            for _s in range(nsects):
                sectname = cstr(data[sec_pos:sec_pos + 16])
                ssegname = cstr(data[sec_pos + 16:sec_pos + 32])
                addr = u64(data, sec_pos + 32)
                size = u64(data, sec_pos + 40)
                offset = u32(data, sec_pos + 48)
                sections[(ssegname, sectname)] = {
                    "addr": addr,
                    "size": size,
                    "offset": offset,
                }
                sec_pos += 80
        elif cmd == LC_SYMTAB:
            symoff = u32(data, pos + 8)
            nsyms = u32(data, pos + 12)
            stroff = u32(data, pos + 16)
            strsize = u32(data, pos + 20)
            strtab = data[stroff:stroff + strsize]
            for i in range(nsyms):
                soff = symoff + i * 16
                n_strx = u32(data, soff)
                n_type = data[soff + 4]
                n_sect = data[soff + 5]
                n_value = u64(data, soff + 8)
                if n_strx <= 0 or n_strx >= len(strtab):
                    continue
                name = cstr(strtab[n_strx:])
                if name == "_CodaLBInit":
                    symbols.setdefault(name, []).append((n_type, n_sect, n_value))
        pos += cmdsize
    return sections, symbols, text_vmaddr or 0


def main():
    if len(sys.argv) != 2:
        print("usage: verify_dylib.py <CodaListenBrainz.dylib>")
        return 2
    path = sys.argv[1]
    with open(path, "rb") as f:
        data = f.read()
    sections, symbols, text_vmaddr = parse_macho(data)
    if "_CodaLBInit" not in symbols:
        print("ERROR: _CodaLBInit symbol not found")
        return 1
    sym = symbols["_CodaLBInit"][0][2]
    print("_CodaLBInit symbol address: 0x%x" % sym)

    init_offsets = sections.get(("__TEXT", "__init_offsets"))
    mod_init = sections.get(("__DATA", "__mod_init_func"))
    entries = []
    if init_offsets is not None:
        count = init_offsets["size"] // 4
        base = init_offsets["offset"]
        entries = [
            struct.unpack_from("<I", data, base + i * 4)[0]
            for i in range(count)
        ]
        print("__TEXT,__init_offsets entries: " + ", ".join("0x%x" % e for e in entries))
    if mod_init is not None:
        count = mod_init["size"] // 8
        base = mod_init["offset"]
        extra = [u64(data, base + i * 8) for i in range(count)]
        print("__DATA,__mod_init_func entries: " + ", ".join("0x%x" % e for e in extra))
        entries.extend(extra)

    resolved = []
    for e in entries:
        if e == sym or (text_vmaddr + e) == sym or (e - text_vmaddr) == sym:
            resolved.append(e)
    if not resolved:
        print("ERROR: no constructor entry points to _CodaLBInit")
        return 1
    print("OK: constructor entry found for _CodaLBInit")
    digest = hashlib.sha256(data).hexdigest()
    print("size: %d bytes" % len(data))
    print("sha256: %s" % digest)
    with open(path + ".sha256", "w", encoding="utf-8") as f:
        f.write("%s  %s\n" % (digest, os.path.basename(path)))
    return 0


if __name__ == "__main__":
    sys.exit(main())