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

The output IPA is unsigned; sign it with AltStore/SideStore/全能签/etc.
"""

import os
import shutil
import sys
import tempfile
import zipfile

REQUIRED_DYLIB = "CodaListenBrainz.dylib"


def main():
    args = sys.argv[1:]
    if len(args) < 3:
        print(__doc__)
        sys.exit(2)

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
            sys.exit(2)

    dylibs = [primary_dylib] + extra_dylibs
    for p in [ipa_path] + dylibs + ([settings_bundle] if settings_bundle else []):
        if not os.path.exists(p):
            print("missing file:", p)
            sys.exit(1)
    if os.path.basename(primary_dylib) != REQUIRED_DYLIB:
        print("primary dylib must be named", REQUIRED_DYLIB)
        sys.exit(1)

    tmp = tempfile.mkdtemp(prefix="coda-lb-inject-")
    try:
        with zipfile.ZipFile(ipa_path) as z:
            z.extractall(tmp)
        app_dir = os.path.join(tmp, "Payload", "CodaIOS.app")
        binary = os.path.join(app_dir, "CodaIOS")
        if not os.path.isfile(binary):
            print("CodaIOS binary not found in IPA")
            sys.exit(1)

        fw_dir = os.path.join(app_dir, "Frameworks")
        os.makedirs(fw_dir, exist_ok=True)
        load_paths = []
        for src in dylibs:
            name = os.path.basename(src)
            dst = os.path.join(fw_dir, name)
            shutil.copy2(src, dst)
            os.chmod(dst, 0o755)
            load_paths.append("@executable_path/Frameworks/" + name)

        if settings_bundle:
            dest_bundle = os.path.join(app_dir, "Settings.bundle")
            if os.path.exists(dest_bundle):
                shutil.rmtree(dest_bundle)
            shutil.copytree(settings_bundle, dest_bundle)

        import lief
        macho = lief.parse(binary)
        existing = [c.name for c in macho.commands
                    if c.command == lief.MachO.LoadCommand.TYPE.LOAD_DYLIB]
        for load_path in load_paths:
            if load_path not in existing:
                macho.add_library(load_path)
                print("added LC_LOAD_DYLIB:", load_path)
            else:
                print("already present:", load_path)
        macho.write(binary)

        out_path = os.path.abspath(out_path)
        if os.path.exists(out_path):
            os.remove(out_path)
        with zipfile.ZipFile(out_path, "w", zipfile.ZIP_DEFLATED) as z:
            for root, dirs, files in os.walk(tmp):
                for name in files:
                    full = os.path.join(root, name)
                    arc = os.path.relpath(full, tmp)
                    z.write(full, arc)

        # Verify.
        macho2 = lief.parse(binary)
        names2 = [c.name for c in macho2.commands
                  if c.command == lief.MachO.LoadCommand.TYPE.LOAD_DYLIB]
        for load_path in load_paths:
            assert load_path in names2, "LC_LOAD_DYLIB missing: " + load_path
        with zipfile.ZipFile(out_path) as z:
            names = z.namelist()
        for load_path in load_paths:
            name = load_path.rsplit("/", 1)[-1]
            assert "Payload/CodaIOS.app/Frameworks/" + name in names
        print("INJECT OK:", out_path, os.path.getsize(out_path), "bytes")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()