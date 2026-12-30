#!/usr/bin/env python3
"""Inject CodaListenBrainz.dylib (and optionally CodaTweak.dylib) into an official Coda IPA.

Runs on Linux/macOS with LIEF:
  pip install lief

Usage:
  python3 inject_lb.py <official-ipa> <output-ipa> <CodaListenBrainz.dylib> \
      [--extra-dylib /path/to/CodaTweak.dylib] \
      [--settings-bundle /path/to/Settings.bundle]

Every dylib is copied into Frameworks/ and a matching LC_LOAD_DYLIB
@executable_path/Frameworks/<name> is added to CodaIOS.

Safety properties:
  * Each dylib must contain an arm64 slice matching the main executable, and
    its minimum OS version is compared with the app's (a dylib that needs a
    newer iOS than the app only warns -- it still works on newer devices --
    but a non-arm64 or non-iOS dylib is rejected).
  * If Frameworks/ already contains a dylib of the same name it is replaced
    with a loud warning (re-injecting an already-injected IPA stays
    idempotent); two input dylibs with the same basename are an error.
  * Repacking preserves symlinks, empty directories and file permissions.
  * The output IPA is written to a temporary file in the destination
    directory, verified, and only then atomically moved into place, so a
    failure never destroys a previously produced output IPA.

The output IPA is unsigned; sign it with AltStore/SideStore/全能签/etc.
"""

import hashlib
import os
import shutil
import stat
import struct
import sys
import tempfile
import time
import zipfile

REQUIRED_DYLIB = "CodaListenBrainz.dylib"
APP_BINARY_ARC = "Payload/CodaIOS.app/CodaIOS"
FRAMEWORKS_ARC = "Payload/CodaIOS.app/Frameworks"

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
CPU_TYPE_ARM64 = 0x0100000C
LC_VERSION_MIN_IPHONEOS = 0x25
LC_BUILD_VERSION = 0x32
PLATFORM_IOS = 2


class InjectError(Exception):
    """User-facing failure; message is printed without a traceback."""


# --------------------------------------------------------------------------
# Minimal Mach-O inspection (architecture + minimum OS), no LIEF needed.
# --------------------------------------------------------------------------

def _decode_version(value):
    return ((value >> 16) & 0xFFFF, (value >> 8) & 0xFF, value & 0xFF)


def _format_version(version):
    return ".".join(str(part) for part in version)


def _slice_info(data, base, size, label):
    """Return (cputype, cpusubtype, platform, min_version) for one slice."""
    if size < 32 or base + size > len(data):
        raise InjectError("%s: Mach-O slice is truncated" % label)
    magic = struct.unpack_from("<I", data, base)[0]
    if magic != MH_MAGIC_64:
        raise InjectError(
            "%s: not a 64-bit Mach-O (magic 0x%08x)" % (label, magic)
        )
    cputype, cpusubtype = struct.unpack_from("<II", data, base + 4)
    ncmds, sizeofcmds = struct.unpack_from("<II", data, base + 16)
    if ncmds > 4096 or 32 + sizeofcmds > size:
        raise InjectError("%s: malformed load commands" % label)
    platform = None
    min_version = None
    pos = base + 32
    end = pos + sizeofcmds
    for _ in range(ncmds):
        if pos + 8 > end:
            raise InjectError("%s: load command runs past sizeofcmds" % label)
        cmd, cmdsize = struct.unpack_from("<II", data, pos)
        if cmdsize < 8 or pos + cmdsize > end:
            raise InjectError("%s: load command has an invalid size" % label)
        if cmd == LC_BUILD_VERSION and cmdsize >= 24:
            platform = struct.unpack_from("<I", data, pos + 8)[0]
            min_version = _decode_version(
                struct.unpack_from("<I", data, pos + 12)[0]
            )
        elif cmd == LC_VERSION_MIN_IPHONEOS and cmdsize >= 16:
            platform = PLATFORM_IOS
            min_version = _decode_version(
                struct.unpack_from("<I", data, pos + 8)[0]
            )
        pos += cmdsize
    return {
        "cputype": cputype,
        "cpusubtype": cpusubtype & 0x00FFFFFF,
        "platform": platform,
        "min_version": min_version,
    }


def macho_slices(path, label):
    """List the slices of a thin or fat Mach-O file."""
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 4:
        raise InjectError("%s: file is too small to be a Mach-O" % label)
    fat_magic = struct.unpack_from(">I", data, 0)[0]
    if fat_magic not in (FAT_MAGIC, FAT_MAGIC_64):
        return [_slice_info(data, 0, len(data), label)]
    is_fat64 = fat_magic == FAT_MAGIC_64
    entry_size = 32 if is_fat64 else 20
    if len(data) < 8:
        raise InjectError("%s: truncated fat header" % label)
    nfat = struct.unpack_from(">I", data, 4)[0]
    if nfat == 0 or nfat > 64 or 8 + nfat * entry_size > len(data):
        raise InjectError("%s: malformed fat architecture table" % label)
    slices = []
    for i in range(nfat):
        off = 8 + i * entry_size
        if is_fat64:
            fileoff, size = struct.unpack_from(">QQ", data, off + 8)
        else:
            fileoff, size = struct.unpack_from(">II", data, off + 8)
        slices.append(_slice_info(data, fileoff, size, label))
    return slices


def arm64_slice(slices, label):
    for entry in slices:
        if entry["cputype"] == CPU_TYPE_ARM64:
            return entry
    present = ", ".join("0x%08x" % s["cputype"] for s in slices)
    raise InjectError(
        "%s: no arm64 slice (CPU types present: %s); "
        "it cannot be injected into the arm64 Coda app" % (label, present)
    )


def check_dylib_compatibility(dylib_path, app_slice):
    """Validate one dylib against the main executable's arm64 slice."""
    label = os.path.basename(dylib_path)
    slices = macho_slices(dylib_path, label)
    entry = arm64_slice(slices, label)
    if len(slices) > 1:
        print(
            "note: %s is a fat binary with %d slices; only its arm64 slice "
            "will be used" % (label, len(slices))
        )
    if entry["platform"] is not None and entry["platform"] != PLATFORM_IOS:
        raise InjectError(
            "%s: built for platform %d, not iOS" % (label, entry["platform"])
        )
    if entry["min_version"] is None:
        print(
            "WARNING: %s has no minimum-OS load command; "
            "cannot check iOS version compatibility" % label
        )
    elif app_slice["min_version"] is not None and (
        entry["min_version"] > app_slice["min_version"]
    ):
        print(
            "WARNING: %s requires iOS %s but the app itself supports iOS %s; "
            "the injected IPA will only run on iOS %s or newer"
            % (
                label,
                _format_version(entry["min_version"]),
                _format_version(app_slice["min_version"]),
                _format_version(entry["min_version"]),
            )
        )
    else:
        print(
            "%s: arm64, minimum iOS %s"
            % (label, _format_version(entry["min_version"]))
        )


# --------------------------------------------------------------------------
# IPA extraction / repacking that preserves symlinks, empty dirs and modes.
# --------------------------------------------------------------------------

def _safe_join(root, arcname):
    """Join an archive member name under root, rejecting escapes."""
    if not arcname or arcname.startswith("/") or "\0" in arcname:
        raise InjectError("unsafe path in IPA: %r" % arcname)
    parts = [p for p in arcname.split("/") if p not in ("", ".")]
    if any(p == ".." for p in parts):
        raise InjectError("unsafe path in IPA: %r" % arcname)
    return os.path.join(root, *parts) if parts else root


def extract_ipa(ipa_path, dest_root):
    """Extract an IPA keeping symlinks, empty directories and permissions."""
    seen = set()
    with zipfile.ZipFile(ipa_path) as z:
        bad = z.testzip()
        if bad is not None:
            raise InjectError("IPA member %r fails its CRC check" % bad)
        for info in z.infolist():
            arcname = info.filename
            if arcname in seen:
                raise InjectError("IPA contains duplicate member %r" % arcname)
            seen.add(arcname)
            target = _safe_join(dest_root, arcname)
            mode = (info.external_attr >> 16) & 0xFFFF
            is_unix = info.create_system == 3
            file_type = stat.S_IFMT(mode) if is_unix and mode else 0

            if arcname.endswith("/") or file_type == stat.S_IFDIR:
                os.makedirs(target, exist_ok=True)
                if is_unix and mode:
                    os.chmod(target, stat.S_IMODE(mode))
                continue

            parent = os.path.dirname(target)
            # Refuse to write through a symlinked directory from the archive:
            # its target could be outside the extraction root.
            real_parent = os.path.realpath(parent)
            if os.path.commonpath([real_parent, dest_root]) != dest_root:
                raise InjectError(
                    "IPA member %r would be written through a symlink "
                    "escaping the extraction directory" % arcname
                )
            os.makedirs(parent, exist_ok=True)

            if file_type == stat.S_IFLNK:
                link_target = z.read(info).decode("utf-8", "surrogateescape")
                if os.path.lexists(target):
                    os.unlink(target)
                os.symlink(link_target, target)
            elif file_type in (0, stat.S_IFREG):
                with z.open(info) as src, open(target, "wb") as dst:
                    shutil.copyfileobj(src, dst)
                if is_unix and mode:
                    os.chmod(target, stat.S_IMODE(mode))
                mtime = time.mktime(info.date_time + (0, 0, -1))
                os.utime(target, (mtime, mtime))
            else:
                raise InjectError(
                    "IPA member %r has an unsupported file type (mode 0o%o)"
                    % (arcname, mode)
                )


def _zip_info(arcname, mode, mtime, compress_type):
    info = zipfile.ZipInfo(arcname, time.localtime(mtime)[:6])
    info.create_system = 3  # Unix, so external_attr modes are honoured
    info.external_attr = (mode & 0xFFFF) << 16
    info.compress_type = compress_type
    return info


def write_ipa(root, out_file):
    """Zip the tree under root, preserving dirs, symlinks and permissions."""
    with zipfile.ZipFile(out_file, "w", zipfile.ZIP_DEFLATED) as z:
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames.sort()
            filenames.sort()
            # Symlinked directories are stored as symlinks, never followed.
            real_dirs = []
            for name in dirnames:
                full = os.path.join(dirpath, name)
                arc = os.path.relpath(full, root).replace(os.sep, "/")
                st = os.lstat(full)
                if stat.S_ISLNK(st.st_mode):
                    info = _zip_info(
                        arc, stat.S_IFLNK | 0o777, st.st_mtime, zipfile.ZIP_STORED
                    )
                    z.writestr(info, os.readlink(full))
                else:
                    real_dirs.append(name)
                    info = _zip_info(
                        arc + "/", st.st_mode, st.st_mtime, zipfile.ZIP_STORED
                    )
                    z.writestr(info, b"")
            dirnames[:] = real_dirs
            for name in filenames:
                full = os.path.join(dirpath, name)
                arc = os.path.relpath(full, root).replace(os.sep, "/")
                st = os.lstat(full)
                if stat.S_ISLNK(st.st_mode):
                    info = _zip_info(
                        arc, stat.S_IFLNK | 0o777, st.st_mtime, zipfile.ZIP_STORED
                    )
                    z.writestr(info, os.readlink(full))
                elif stat.S_ISREG(st.st_mode):
                    info = _zip_info(
                        arc, st.st_mode, st.st_mtime, zipfile.ZIP_DEFLATED
                    )
                    with open(full, "rb") as src, z.open(info, "w") as dst:
                        shutil.copyfileobj(src, dst)
                else:
                    raise InjectError("cannot pack special file %r" % arc)


# --------------------------------------------------------------------------
# Injection proper.
# --------------------------------------------------------------------------

def _sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _lief_binaries(macho):
    """Yield the Mach-O binaries inside a LIEF parse result (thin or fat)."""
    if type(macho).__name__ == "FatBinary":
        return list(macho)
    return [macho]


def _is_arm64_binary(binary):
    """True unless LIEF reports a definitely non-arm64 CPU type."""
    header = getattr(binary, "header", None)
    cpu_type = getattr(header, "cpu_type", None)
    if cpu_type is None:
        return True
    value = getattr(cpu_type, "value", cpu_type)
    try:
        return int(value) == CPU_TYPE_ARM64
    except (TypeError, ValueError):
        return "ARM64" in str(cpu_type).upper()


def _load_dylib_names(lief, binary):
    return [
        command.name
        for command in binary.commands
        if command.command == lief.MachO.LoadCommand.TYPE.LOAD_DYLIB
    ]


def inject(ipa_path, out_path, dylibs, settings_bundle):
    out_path = os.path.abspath(out_path)
    out_dir = os.path.dirname(out_path) or "."
    if not os.path.isdir(out_dir):
        raise InjectError("output directory does not exist: %s" % out_dir)
    if os.path.abspath(ipa_path) == out_path:
        raise InjectError(
            "output path is the input IPA; refusing to overwrite the original"
        )
    for src in dylibs:
        if os.path.abspath(src) == out_path:
            raise InjectError("output path would overwrite dylib %s" % src)

    tmp = tempfile.mkdtemp(prefix="coda-lb-inject-")
    tmp_out = None
    try:
        extract_ipa(ipa_path, tmp)
        app_dir = os.path.join(tmp, "Payload", "CodaIOS.app")
        binary = os.path.join(app_dir, "CodaIOS")
        if not os.path.isfile(binary) or os.path.islink(binary):
            raise InjectError("CodaIOS binary not found in IPA")
        binary_mode = stat.S_IMODE(os.stat(binary).st_mode)

        app_slice = arm64_slice(macho_slices(binary, "CodaIOS"), "CodaIOS")
        print(
            "CodaIOS: arm64, minimum iOS %s"
            % (
                _format_version(app_slice["min_version"])
                if app_slice["min_version"]
                else "unknown"
            )
        )
        for src in dylibs:
            check_dylib_compatibility(src, app_slice)

        fw_dir = os.path.join(app_dir, "Frameworks")
        os.makedirs(fw_dir, exist_ok=True)
        load_paths = []
        for src in dylibs:
            name = os.path.basename(src)
            dst = os.path.join(fw_dir, name)
            if os.path.lexists(dst):
                if not os.path.islink(dst) and _sha256(dst) == _sha256(src):
                    print(
                        "note: Frameworks/%s already exists and is identical; "
                        "keeping it" % name
                    )
                else:
                    print(
                        "WARNING: Frameworks/%s already exists in the IPA and "
                        "will be replaced (old %d bytes sha256 %s..., new %d "
                        "bytes sha256 %s...)"
                        % (
                            name,
                            os.path.getsize(dst) if not os.path.islink(dst) else 0,
                            _sha256(dst)[:12] if not os.path.islink(dst) else "symlink",
                            os.path.getsize(src),
                            _sha256(src)[:12],
                        )
                    )
                    os.unlink(dst)
                    shutil.copy2(src, dst)
            else:
                shutil.copy2(src, dst)
            os.chmod(dst, 0o755)
            load_paths.append("@executable_path/Frameworks/" + name)

        if settings_bundle:
            dest_bundle = os.path.join(app_dir, "Settings.bundle")
            if os.path.lexists(dest_bundle):
                print("WARNING: replacing existing Settings.bundle in the IPA")
                if os.path.islink(dest_bundle) or os.path.isfile(dest_bundle):
                    os.unlink(dest_bundle)
                else:
                    shutil.rmtree(dest_bundle)
            shutil.copytree(settings_bundle, dest_bundle, symlinks=True)

        try:
            import lief
        except ImportError:
            raise InjectError(
                "LIEF is required to add LC_LOAD_DYLIB commands: pip install lief"
            )
        macho = lief.parse(binary)
        if macho is None:
            raise InjectError("LIEF could not parse the CodaIOS binary")
        for entry in _lief_binaries(macho):
            # Only arm64 slices can load these dylibs; leave any other slice
            # (e.g. a simulator slice) untouched.
            if not _is_arm64_binary(entry):
                print("note: skipping non-arm64 slice of CodaIOS")
                continue
            existing = _load_dylib_names(lief, entry)
            for load_path in load_paths:
                if load_path not in existing:
                    entry.add_library(load_path)
                    print("added LC_LOAD_DYLIB:", load_path)
                else:
                    print("already present:", load_path)
        macho.write(binary)
        os.chmod(binary, binary_mode)

        # Verify the modified binary before packing anything.
        macho2 = lief.parse(binary)
        if macho2 is None:
            raise InjectError("LIEF could not re-parse the modified CodaIOS binary")
        for entry in _lief_binaries(macho2):
            if not _is_arm64_binary(entry):
                continue
            names = _load_dylib_names(lief, entry)
            for load_path in load_paths:
                if load_path not in names:
                    raise InjectError("LC_LOAD_DYLIB missing after write: " + load_path)

        # Pack into a temp file next to the destination, verify it, and only
        # then atomically replace the output.  Any failure above or below
        # leaves a pre-existing output IPA untouched.
        fd, tmp_out = tempfile.mkstemp(
            prefix="." + os.path.basename(out_path) + ".",
            suffix=".tmp",
            dir=out_dir,
        )
        os.close(fd)
        write_ipa(tmp, tmp_out)
        with zipfile.ZipFile(tmp_out) as z:
            bad = z.testzip()
            if bad is not None:
                raise InjectError("packed IPA member %r fails its CRC check" % bad)
            names = z.namelist()
        if APP_BINARY_ARC not in names:
            raise InjectError("packed IPA is missing " + APP_BINARY_ARC)
        for load_path in load_paths:
            arc = FRAMEWORKS_ARC + "/" + load_path.rsplit("/", 1)[-1]
            if arc not in names:
                raise InjectError("packed IPA is missing " + arc)

        with open(tmp_out, "rb") as f:
            os.fsync(f.fileno())
        os.replace(tmp_out, out_path)
        tmp_out = None
        try:  # best effort: make the rename itself durable
            dir_fd = os.open(out_dir, os.O_RDONLY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)
        except OSError:
            pass
        print("INJECT OK:", out_path, os.path.getsize(out_path), "bytes")
    finally:
        if tmp_out is not None and os.path.exists(tmp_out):
            os.unlink(tmp_out)
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv):
    args = argv[1:]
    if len(args) < 3:
        print(__doc__)
        return 2

    ipa_path, out_path, primary_dylib = args[0], args[1], args[2]
    extra_dylibs = []
    settings_bundle = None
    i = 3
    while i < len(args):
        if args[i] == "--extra-dylib" and i + 1 < len(args):
            extra_dylibs.append(args[i + 1])
            i += 2
        elif args[i] == "--settings-bundle" and i + 1 < len(args):
            settings_bundle = args[i + 1]
            i += 2
        else:
            print("unknown argument:", args[i])
            return 2

    dylibs = [primary_dylib] + extra_dylibs
    for path in [ipa_path] + dylibs:
        if not os.path.isfile(path):
            print("missing file:", path)
            return 1
    if settings_bundle and not os.path.isdir(settings_bundle):
        print("missing settings bundle directory:", settings_bundle)
        return 1
    if os.path.basename(primary_dylib) != REQUIRED_DYLIB:
        print("primary dylib must be named", REQUIRED_DYLIB)
        return 1
    basenames = [os.path.basename(p) for p in dylibs]
    if len(set(basenames)) != len(basenames):
        print(
            "ERROR: input dylibs have duplicate basenames (%s); "
            "they would overwrite each other in Frameworks/"
            % ", ".join(basenames)
        )
        return 1

    try:
        inject(ipa_path, out_path, dylibs, settings_bundle)
    except InjectError as exc:
        print("ERROR: %s" % exc)
        return 1
    except zipfile.BadZipFile as exc:
        print("ERROR: not a valid IPA/ZIP file: %s" % exc)
        return 1
    except OSError as exc:
        print("ERROR: %s" % exc)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
