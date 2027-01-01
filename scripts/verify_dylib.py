#!/usr/bin/env python3
"""Verify CodaListenBrainz.dylib before it is uploaded as a build artifact.

Checks, in order:
  * the file is a well-formed 64-bit Mach-O (thin or fat with an arm64 slice);
  * CPU type is arm64 and the file type is MH_DYLIB;
  * the minimum OS version (LC_BUILD_VERSION / LC_VERSION_MIN_IPHONEOS) is
    for iOS and does not exceed the expected iOS 16.0;
  * the install name (LC_ID_DYLIB) is the expected
    @executable_path/Frameworks/CodaListenBrainz.dylib (deviations that are
    still plausible dylib paths only warn; absolute build-machine paths fail);
  * every linked library is a system framework/library -- non-system paths
    fail, system frameworks outside the known link list only warn (the
    linker may pull in transitive system dependencies);
  * _CodaLBInit is a *defined* symbol (n_type/n_sect checked; an undefined
    import of the same name does not count);
  * a constructor entry in __TEXT,__init_offsets or __DATA,__mod_init_func
    resolves exactly to _CodaLBInit.

On success it prints the symbol/constructor details, the size and SHA-256 of
the whole file, and writes "<path>.sha256" next to the dylib (the CI workflow
uploads both).  Malformed input produces a clear "ERROR: ..." message and a
non-zero exit code instead of a traceback.

Usage: verify_dylib.py <CodaListenBrainz.dylib>
"""

import hashlib
import os
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF

MH_DYLIB = 0x6
CPU_TYPE_ARM64 = 0x0100000C
CPU_SUBTYPE_ARM64_ALL = 0

LC_REQ_DYLD = 0x80000000
LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x02
LC_ID_DYLIB = 0x0D
LC_LOAD_DYLIB = 0x0C
LC_LOAD_WEAK_DYLIB = 0x18 | LC_REQ_DYLD
LC_REEXPORT_DYLIB = 0x1F
LC_LAZY_LOAD_DYLIB = 0x20
LC_LOAD_UPWARD_DYLIB = 0x23 | LC_REQ_DYLD
LC_VERSION_MIN_IPHONEOS = 0x25
LC_BUILD_VERSION = 0x32
LC_DYLD_CHAINED_FIXUPS = 0x34 | LC_REQ_DYLD

DYLIB_LOAD_COMMANDS = {
    LC_LOAD_DYLIB: "LC_LOAD_DYLIB",
    LC_LOAD_WEAK_DYLIB: "LC_LOAD_WEAK_DYLIB",
    LC_REEXPORT_DYLIB: "LC_REEXPORT_DYLIB",
    LC_LAZY_LOAD_DYLIB: "LC_LAZY_LOAD_DYLIB",
    LC_LOAD_UPWARD_DYLIB: "LC_LOAD_UPWARD_DYLIB",
}

PLATFORM_IOS = 2
PLATFORM_NAMES = {
    1: "macOS",
    2: "iOS",
    3: "tvOS",
    4: "watchOS",
    6: "Mac Catalyst",
    7: "iOS Simulator",
    8: "tvOS Simulator",
    9: "watchOS Simulator",
    10: "DriverKit",
    11: "visionOS",
    12: "visionOS Simulator",
}

EXPECTED_MIN_IOS = (16, 0, 0)
EXPECTED_INSTALL_NAME = "@executable_path/Frameworks/CodaListenBrainz.dylib"
EXPECTED_BASENAME = "CodaListenBrainz.dylib"

# Frameworks the build links explicitly (see .github/workflows/build.yml).
ALLOWED_FRAMEWORKS = {
    "UIKit",
    "SwiftUI",
    "Foundation",
    "MediaPlayer",
    "QuartzCore",
    "CoreGraphics",
    "CryptoKit", "ImageIO",
    "Security",
}

# nlist_64 n_type fields.
N_STAB = 0xE0
N_PEXT = 0x10
N_TYPE = 0x0E
N_EXT = 0x01
N_UNDF = 0x00
N_ABS = 0x02
N_SECT = 0x0E
N_PBUD = 0x0C
N_INDR = 0x0A
NO_SECT = 0

S_ZEROFILL = 0x1  # section type in the low byte of section flags


class MachOError(ValueError):
    """The input is not a usable Mach-O; message is shown to the user."""


def _need(data, off, size, what):
    if off < 0 or size < 0 or off + size > len(data):
        raise MachOError(
            "%s is truncated or out of bounds (offset %d, size %d, file slice is %d bytes)"
            % (what, off, size, len(data))
        )


def u32(data, off, what="field"):
    _need(data, off, 4, what)
    return struct.unpack_from("<I", data, off)[0]


def u64(data, off, what="field"):
    _need(data, off, 8, what)
    return struct.unpack_from("<Q", data, off)[0]


def cstr(raw, what="string"):
    # Mach-O sectname/segname are fixed 16-byte fields and are NOT
    # NUL-terminated when the name uses all 16 bytes (e.g. __swift5_typeref).
    return raw.split(bytes([0]), 1)[0].decode("utf-8", "replace")


def format_version(version):
    return "%d.%d.%d" % version


def decode_version(value):
    return ((value >> 16) & 0xFFFF, (value >> 8) & 0xFF, value & 0xFF)


def slice_arm64(data):
    """Return the arm64 slice of a fat binary, or the data itself if thin."""
    if len(data) < 4:
        raise MachOError("file is too small to be a Mach-O (%d bytes)" % len(data))
    fat_magic = struct.unpack_from(">I", data, 0)[0]
    if fat_magic not in (FAT_MAGIC, FAT_MAGIC_64):
        if u32(data, 0, "Mach-O magic") == MH_MAGIC_64:
            return data
        raise MachOError(
            "not a 64-bit Mach-O or fat binary (magic 0x%08x)"
            % struct.unpack_from(">I", data, 0)[0]
        )
    is_fat64 = fat_magic == FAT_MAGIC_64
    entry_size = 32 if is_fat64 else 20
    _need(data, 0, 8, "fat header")
    nfat = struct.unpack_from(">I", data, 4)[0]
    if nfat == 0 or nfat > 64:
        raise MachOError("fat binary declares an implausible slice count: %d" % nfat)
    _need(data, 8, nfat * entry_size, "fat architecture table")
    seen = []
    for i in range(nfat):
        off = 8 + i * entry_size
        cputype = struct.unpack_from(">I", data, off)[0]
        if is_fat64:
            fileoff, size = struct.unpack_from(">QQ", data, off + 8)
        else:
            fileoff, size = struct.unpack_from(">II", data, off + 8)
        seen.append(cputype)
        if cputype == CPU_TYPE_ARM64:
            if size == 0:
                raise MachOError("arm64 slice in fat binary has zero size")
            _need(data, fileoff, size, "arm64 slice in fat binary")
            return data[fileoff:fileoff + size]
    raise MachOError(
        "fat binary has no arm64 slice (CPU types present: %s)"
        % ", ".join("0x%08x" % c for c in seen)
    )


def _dylib_command_name(data, pos, cmdsize, what):
    """Read the name string of an LC_ID_DYLIB / LC_LOAD_*_DYLIB command."""
    if cmdsize < 24:
        raise MachOError("%s command is too small (%d bytes)" % (what, cmdsize))
    name_off = u32(data, pos + 8, what + " name offset")
    if name_off >= cmdsize:
        raise MachOError(
            "%s name offset %d is outside its %d-byte load command"
            % (what, name_off, cmdsize)
        )
    return cstr(data[pos + name_off:pos + cmdsize], what + " name")


def parse_macho(data):
    """Parse the arm64 slice; return a dict of everything the checks need."""
    data = slice_arm64(data)
    _need(data, 0, 32, "Mach-O header")
    magic = u32(data, 0, "Mach-O magic")
    if magic != MH_MAGIC_64:
        raise MachOError("unexpected Mach-O magic 0x%08x" % magic)
    cputype = u32(data, 4, "CPU type")
    cpusubtype = u32(data, 8, "CPU subtype")
    filetype = u32(data, 12, "file type")
    ncmds = u32(data, 16, "load command count")
    sizeofcmds = u32(data, 20, "load commands size")
    if ncmds > 4096:
        raise MachOError("implausible load command count: %d" % ncmds)
    _need(data, 32, sizeofcmds, "load commands")

    info = {
        "slice": data,
        "cputype": cputype,
        "cpusubtype": cpusubtype,
        "filetype": filetype,
        "sections": {},        # (segment, section) -> dict
        "ordered_sections": [],  # in load-command order, for n_sect lookups
        "symbols": [],         # every _CodaLBInit nlist entry
        "text_vmaddr": None,
        "install_name": None,
        "linked_libs": [],     # (command name, path)
        "min_versions": [],    # (source, platform or None, version tuple)
        "chained_fixups": False,
    }

    pos = 32
    cmds_end = 32 + sizeofcmds
    for index in range(ncmds):
        if pos + 8 > cmds_end:
            raise MachOError(
                "load command %d starts past the end of the load commands" % index
            )
        cmd = u32(data, pos, "load command type")
        cmdsize = u32(data, pos + 4, "load command size")
        if cmdsize < 8 or cmdsize % 8 != 0:
            raise MachOError(
                "load command %d (0x%x) has an invalid size %d" % (index, cmd, cmdsize)
            )
        if pos + cmdsize > cmds_end:
            raise MachOError(
                "load command %d (0x%x) extends past the load commands region"
                % (index, cmd)
            )

        if cmd == LC_SEGMENT_64:
            if cmdsize < 72:
                raise MachOError("LC_SEGMENT_64 command is too small (%d bytes)" % cmdsize)
            segname = cstr(data[pos + 8:pos + 24], "segment name")
            vmaddr = u64(data, pos + 24, "segment vmaddr")
            fileoff = u64(data, pos + 40, "segment file offset")
            filesize = u64(data, pos + 48, "segment file size")
            nsects = u32(data, pos + 64, "segment section count")
            if cmdsize < 72 + nsects * 80:
                raise MachOError(
                    "segment %s declares %d sections but its load command is only %d bytes"
                    % (segname, nsects, cmdsize)
                )
            if filesize:
                _need(data, fileoff, filesize, "segment %s contents" % segname)
            if segname == "__TEXT":
                info["text_vmaddr"] = vmaddr
            sec_pos = pos + 72
            for _ in range(nsects):
                sectname = cstr(data[sec_pos:sec_pos + 16], "section name")
                ssegname = cstr(data[sec_pos + 16:sec_pos + 32], "section segment name")
                section = {
                    "segment": ssegname,
                    "name": sectname,
                    "addr": u64(data, sec_pos + 32, "section address"),
                    "size": u64(data, sec_pos + 40, "section size"),
                    "offset": u32(data, sec_pos + 48, "section file offset"),
                    "flags": u32(data, sec_pos + 64, "section flags"),
                }
                if section["size"] and (section["flags"] & 0xFF) != S_ZEROFILL:
                    _need(
                        data,
                        section["offset"],
                        section["size"],
                        "section %s,%s contents" % (ssegname, sectname),
                    )
                info["ordered_sections"].append(section)
                key = (ssegname, sectname)
                if key in info["sections"]:
                    raise MachOError("duplicate section %s,%s" % key)
                info["sections"][key] = section
                sec_pos += 80
        elif cmd == LC_SYMTAB:
            if cmdsize < 24:
                raise MachOError("LC_SYMTAB command is too small (%d bytes)" % cmdsize)
            symoff = u32(data, pos + 8, "symbol table offset")
            nsyms = u32(data, pos + 12, "symbol count")
            stroff = u32(data, pos + 16, "string table offset")
            strsize = u32(data, pos + 20, "string table size")
            _need(data, symoff, nsyms * 16, "symbol table")
            _need(data, stroff, strsize, "string table")
            strtab = data[stroff:stroff + strsize]
            for i in range(nsyms):
                soff = symoff + i * 16
                n_strx = u32(data, soff, "symbol name offset")
                if n_strx == 0:
                    continue
                if n_strx >= len(strtab):
                    raise MachOError(
                        "symbol %d name offset %d is outside the string table (%d bytes)"
                        % (i, n_strx, len(strtab))
                    )
                name = cstr(strtab[n_strx:], "symbol name")
                if name == "_CodaLBInit":
                    info["symbols"].append(
                        {
                            "n_type": data[soff + 4],
                            "n_sect": data[soff + 5],
                            "n_desc": struct.unpack_from("<H", data, soff + 6)[0],
                            "n_value": u64(data, soff + 8, "symbol value"),
                        }
                    )
        elif cmd == LC_ID_DYLIB:
            name = _dylib_command_name(data, pos, cmdsize, "LC_ID_DYLIB")
            if info["install_name"] is not None:
                raise MachOError("multiple LC_ID_DYLIB commands")
            info["install_name"] = name
        elif cmd in DYLIB_LOAD_COMMANDS:
            what = DYLIB_LOAD_COMMANDS[cmd]
            info["linked_libs"].append(
                (what, _dylib_command_name(data, pos, cmdsize, what))
            )
        elif cmd == LC_BUILD_VERSION:
            if cmdsize < 24:
                raise MachOError("LC_BUILD_VERSION command is too small (%d bytes)" % cmdsize)
            platform = u32(data, pos + 8, "LC_BUILD_VERSION platform")
            minos = decode_version(u32(data, pos + 12, "LC_BUILD_VERSION min OS"))
            info["min_versions"].append(("LC_BUILD_VERSION", platform, minos))
        elif cmd == LC_VERSION_MIN_IPHONEOS:
            if cmdsize < 16:
                raise MachOError(
                    "LC_VERSION_MIN_IPHONEOS command is too small (%d bytes)" % cmdsize
                )
            version = decode_version(
                u32(data, pos + 8, "LC_VERSION_MIN_IPHONEOS version")
            )
            info["min_versions"].append(
                ("LC_VERSION_MIN_IPHONEOS", PLATFORM_IOS, version)
            )
        elif cmd == LC_DYLD_CHAINED_FIXUPS:
            info["chained_fixups"] = True
        pos += cmdsize

    if pos != cmds_end:
        raise MachOError(
            "load commands end at offset %d but sizeofcmds says %d" % (pos, cmds_end)
        )
    if info["text_vmaddr"] is None:
        raise MachOError("no __TEXT segment found")
    return info


def check_header(info, warnings):
    if info["cputype"] != CPU_TYPE_ARM64:
        raise MachOError(
            "CPU type is 0x%08x, expected arm64 (0x%08x)"
            % (info["cputype"], CPU_TYPE_ARM64)
        )
    if info["cpusubtype"] & 0x00FFFFFF != CPU_SUBTYPE_ARM64_ALL:
        warnings.append(
            "CPU subtype is %d, not generic arm64 (0); the dylib may not load "
            "on every arm64 device" % (info["cpusubtype"] & 0x00FFFFFF)
        )
    if info["filetype"] != MH_DYLIB:
        raise MachOError(
            "file type is %d, expected MH_DYLIB (%d)" % (info["filetype"], MH_DYLIB)
        )
    print("cpu: arm64 (subtype %d)" % (info["cpusubtype"] & 0x00FFFFFF))


def check_min_version(info, warnings):
    if not info["min_versions"]:
        raise MachOError(
            "no LC_BUILD_VERSION / LC_VERSION_MIN_IPHONEOS command; "
            "cannot verify the minimum iOS version"
        )
    for source, platform, version in info["min_versions"]:
        platform_name = PLATFORM_NAMES.get(platform, "platform %d" % platform)
        print("minimum OS (%s): %s %s" % (source, platform_name, format_version(version)))
        if platform != PLATFORM_IOS:
            raise MachOError(
                "%s targets %s, expected iOS" % (source, platform_name)
            )
        if version > EXPECTED_MIN_IOS:
            raise MachOError(
                "minimum iOS version %s exceeds the expected %s; "
                "the dylib would refuse to load on iOS %s"
                % (
                    format_version(version),
                    format_version(EXPECTED_MIN_IOS),
                    format_version(EXPECTED_MIN_IOS),
                )
            )
        if version < EXPECTED_MIN_IOS:
            warnings.append(
                "minimum iOS version %s is lower than the expected %s "
                "(build flags may have drifted)"
                % (format_version(version), format_version(EXPECTED_MIN_IOS))
            )


def check_install_name(info, warnings):
    name = info["install_name"]
    if name is None:
        raise MachOError("no LC_ID_DYLIB install name")
    print("install name: %s" % name)
    if name == EXPECTED_INSTALL_NAME:
        return
    basename = name.rsplit("/", 1)[-1]
    plausible_prefixes = ("@executable_path/", "@loader_path/", "@rpath/")
    if (
        basename != EXPECTED_BASENAME
        or not name.startswith(plausible_prefixes)
        or ".." in name.split("/")
    ):
        raise MachOError(
            "install name %r is not a plausible path for %s (expected %r); "
            "an absolute build-machine path would break injection"
            % (name, EXPECTED_BASENAME, EXPECTED_INSTALL_NAME)
        )
    warnings.append(
        "install name %r differs from the expected %r" % (name, EXPECTED_INSTALL_NAME)
    )


def check_linked_libs(info, warnings):
    if not info["linked_libs"]:
        warnings.append("no linked libraries recorded in the load commands")
    for command, path in info["linked_libs"]:
        print("linked (%s): %s" % (command, path))
        if path.startswith("/System/Library/Frameworks/"):
            rest = path[len("/System/Library/Frameworks/"):]
            framework = rest.split(".framework/", 1)[0] if ".framework/" in rest else ""
            if not framework or "/" in framework:
                raise MachOError("malformed system framework path: %r" % path)
            if framework not in ALLOWED_FRAMEWORKS:
                warnings.append(
                    "links system framework %s, which is not in the known link "
                    "list (%s); confirm it is intentional/transitive"
                    % (framework, ", ".join(sorted(ALLOWED_FRAMEWORKS)))
                )
        elif path.startswith("/System/Library/PrivateFrameworks/"):
            warnings.append("links a private framework: %s" % path)
        elif path.startswith("/usr/lib/") and path.endswith(".dylib"):
            pass  # libSystem, libobjc, libc++, Swift runtime, ...
        elif path.startswith("@rpath/libswift") and path.endswith(".dylib"):
            pass  # Swift runtime resolved through the system rpath
        else:
            raise MachOError(
                "links a non-system library %r; only system frameworks/libraries "
                "are allowed" % path
            )


def defined_symbol(info):
    """Return the defined _CodaLBInit symbol, or raise explaining why not."""
    if not info["symbols"]:
        raise MachOError("_CodaLBInit symbol not found")
    ordered = info["ordered_sections"]
    problems = []
    for sym in info["symbols"]:
        n_type, n_sect, n_value = sym["n_type"], sym["n_sect"], sym["n_value"]
        if n_type & N_STAB:
            problems.append("only a debug (STAB) entry")
            continue
        kind = n_type & N_TYPE
        if kind == N_UNDF:
            problems.append("undefined (imported) symbol, n_sect=%d" % n_sect)
            continue
        if kind != N_SECT:
            problems.append(
                "not a section-defined symbol (n_type=0x%02x)" % n_type
            )
            continue
        if n_sect == NO_SECT or n_sect > len(ordered):
            problems.append(
                "n_sect=%d is outside the %d sections" % (n_sect, len(ordered))
            )
            continue
        if n_value == 0:
            problems.append("defined symbol has a zero address")
            continue
        section = ordered[n_sect - 1]
        if section["segment"] != "__TEXT":
            problems.append(
                "defined in %s,%s instead of a __TEXT section"
                % (section["segment"], section["name"])
            )
            continue
        if not (section["addr"] <= n_value < section["addr"] + section["size"]):
            problems.append(
                "address 0x%x lies outside its section %s,%s (0x%x..0x%x)"
                % (
                    n_value,
                    section["segment"],
                    section["name"],
                    section["addr"],
                    section["addr"] + section["size"],
                )
            )
            continue
        return sym
    raise MachOError(
        "_CodaLBInit is not a defined __TEXT symbol: " + "; ".join(problems)
    )


def constructor_targets(info):
    """Resolve constructor entries to the vmaddrs they point at.

    __TEXT,__init_offsets holds 32-bit offsets from the Mach-O header
    (__TEXT vmaddr).  __DATA,__mod_init_func holds 64-bit pointers; with
    chained fixups a rebase entry encodes the target vmaddr offset in its
    low 36 bits, so that form is decoded too.  Anything else is reported
    as-is and simply will not match _CodaLBInit.
    """
    data = info["slice"]
    text_vmaddr = info["text_vmaddr"]
    targets = []

    init_offsets = info["sections"].get(("__TEXT", "__init_offsets"))
    if init_offsets is not None:
        if init_offsets["size"] % 4 != 0:
            raise MachOError(
                "__TEXT,__init_offsets size %d is not a multiple of 4"
                % init_offsets["size"]
            )
        entries = [
            u32(data, init_offsets["offset"] + i * 4, "__init_offsets entry")
            for i in range(init_offsets["size"] // 4)
        ]
        print(
            "__TEXT,__init_offsets entries: "
            + ", ".join("0x%x" % e for e in entries)
        )
        targets.extend(text_vmaddr + e for e in entries)

    mod_init = info["sections"].get(("__DATA", "__mod_init_func"))
    if mod_init is not None:
        if mod_init["size"] % 8 != 0:
            raise MachOError(
                "__DATA,__mod_init_func size %d is not a multiple of 8"
                % mod_init["size"]
            )
        entries = [
            u64(data, mod_init["offset"] + i * 8, "__mod_init_func entry")
            for i in range(mod_init["size"] // 8)
        ]
        print(
            "__DATA,__mod_init_func entries: "
            + ", ".join("0x%x" % e for e in entries)
        )
        for entry in entries:
            targets.append(entry)
            # Chained-fixup rebase: bind bit (63) clear, low 36 bits hold
            # the target's offset from the image base.
            if info["chained_fixups"] and not entry & (1 << 63):
                # DYLD_CHAINED_PTR_64_REBASE: low 36 bits.  ARM64E rebase
                # uses a 43-bit target; decode both widths so a format
                # change in the linker does not false-negative here.
                targets.append(text_vmaddr + (entry & ((1 << 36) - 1)))
                targets.append(text_vmaddr + (entry & ((1 << 43) - 1)))
                targets.append(entry & ((1 << 43) - 1))

    if init_offsets is None and mod_init is None:
        raise MachOError(
            "no __TEXT,__init_offsets or __DATA,__mod_init_func section; "
            "the dylib has no constructor entries"
        )
    if not targets:
        raise MachOError("constructor sections exist but contain no entries")
    return targets


def verify(path, strict=False):
    with open(path, "rb") as f:
        data = f.read()
    info = parse_macho(data)
    warnings = []

    check_header(info, warnings)
    check_min_version(info, warnings)
    check_install_name(info, warnings)
    check_linked_libs(info, warnings)

    sym = defined_symbol(info)
    if not sym["n_type"] & N_EXT:
        warnings.append("_CodaLBInit is defined but not exported (N_EXT clear)")
    sym_addr = sym["n_value"]
    print("_CodaLBInit symbol address: 0x%x" % sym_addr)

    targets = constructor_targets(info)
    # Fallback forms accepted by the original verifier.
    targets += [t - info["text_vmaddr"] for t in list(targets)]
    targets += [t + info["text_vmaddr"] for t in list(targets)]
    if sym_addr not in targets:
        raise MachOError(
            "no constructor entry points to _CodaLBInit (0x%x); entries resolve to %s"
            % (sym_addr, ", ".join("0x%x" % t for t in targets))
        )

    for warning in warnings:
        print("WARNING: %s" % warning)
    if strict and warnings:
        raise MachOError("strict mode: %d warning(s) treated as failure" % len(warnings))
    print("OK: constructor entry found for _CodaLBInit")
    digest = hashlib.sha256(data).hexdigest()
    print("size: %d bytes" % len(data))
    print("sha256: %s" % digest)
    with open(path + ".sha256", "w", encoding="utf-8") as f:
        f.write("%s  %s\n" % (digest, os.path.basename(path)))
    return 0


def main(argv):
    args = [a for a in argv[1:] if a != "--strict"]
    strict = "--strict" in argv[1:]
    if len(args) != 1:
        print("usage: verify_dylib.py [--strict] <CodaListenBrainz.dylib>")
        return 2
    try:
        return verify(args[0], strict=strict)
    except MachOError as exc:
        print("ERROR: %s" % exc)
        return 1
    except OSError as exc:
        print("ERROR: %s" % exc)
        return 1
    except (struct.error, OverflowError, IndexError) as exc:
        # Defensive net: malformed input must never surface as a traceback.
        print("ERROR: malformed Mach-O (%s)" % exc)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
