import os
import struct
import sys

LC_DYLIB_CMDS = {
    0xC,         # LC_LOAD_DYLIB
    0x80000018,  # LC_LOAD_WEAK_DYLIB
    0x1F,        # LC_REEXPORT_DYLIB
    0x20,        # LC_LAZY_LOAD_DYLIB
    0x80000023,  # LC_LOAD_UPWARD_DYLIB
}
LC_SEGMENT_64 = 0x19
LC_RPATH = 0x8000001C

INJECT_RPATHS = [
    "@loader_path",
    "@loader_path/../../../..",
]

SYSTEM_USR_LIB_PREFIXES = (
    "/usr/lib/system/",
    "/usr/lib/swift/",
    "/usr/lib/closure/",
)

SYSTEM_USR_LIB_NAMES = (
    "libsystem", "libobjc", "libc++", "libsqlite3", "libz.", "libxml2",
    "libicucore", "libarchive", "libbz2", "libiconv", "libcharset", "libresolv",
    "libnetwork", "libmobilegestalt", "libbsm", "libcompression", "libcoretls",
    "libcurl", "libenergytrace", "liblangid", "liblzma", "libpcap", "libpthread",
    "libsandbox", "libtidy", "libutil", "libxar", "libxslt", "libcrfsuite",
    "libaudiotoolboxutility", "libmatch", "libaccessibility", "libncurses",
    "libedit", "libffi", "libstdc++", "libgmalloc",
)

KNOWN_JB_USR_LIBS = (
    "libsubstrate", "libhooker", "libellekit", "libsubstitute", "libblackjack",
    "libcolorpicker", "libsparkcolourpicker", "libskittycolor", "libcephei",
    "librocketbootstrap", "libapplist", "libprefs", "libsandy", "libactivator",
    "libhdev", "libgsfont", "libmryipc", "libflora", "libkrw", "libiosexec",
)


def map_dylib_path(old_path: str, force_usr_lib: bool = False):
    norm = old_path
    was_rootless = False
    if norm.startswith("/var/jb/"):
        norm = norm[7:]
        was_rootless = True

    if norm.startswith("/Library/Frameworks/"):
        return "@rpath/" + norm[len("/Library/Frameworks/"):], "patch"

    if norm.startswith("/Library/MobileSubstrate/DynamicLibraries/"):
        return "@rpath/" + norm[len("/Library/MobileSubstrate/DynamicLibraries/"):], "patch"

    if norm.startswith("/usr/lib/"):
        if any(norm.startswith(p) for p in SYSTEM_USR_LIB_PREFIXES):
            return None, "system"
        name = norm.rsplit("/", 1)[-1].lower()
        if any(name.startswith(s) for s in SYSTEM_USR_LIB_NAMES):
            return None, "system"
        if was_rootless or force_usr_lib or any(name.startswith(jb) for jb in KNOWN_JB_USR_LIBS):
            return "@rpath/" + norm.rsplit("/", 1)[-1], "patch"
        return None, "unknown_usr_lib"

    if was_rootless:
        return "@rpath/" + norm.rsplit("/", 1)[-1], "patch"

    return None, "keep"


def is_macho(data: bytes) -> bool:
    if len(data) < 32:
        return False
    m_be = struct.unpack(">I", data[:4])[0]
    m_le = struct.unpack("<I", data[:4])[0]
    if m_le == 0xFEEDFACF:
        return True
    if m_be == 0xCAFEBABE:
        nfat = struct.unpack(">I", data[4:8])[0]
        return 1 <= nfat <= 16 and len(data) >= 8 + nfat * 20
    return False


def add_rpath_if_missing(data: bytearray, base: int, rpath: str, existing_rpaths: set, min_sect_off: int) -> bool:
    if rpath in existing_rpaths:
        return False

    ncmds, sizeofcmds = struct.unpack("<II", data[base + 16 : base + 24])
    end_of_cmds = base + 32 + sizeofcmds

    raw_path = rpath.encode("utf-8") + b"\x00"
    cmdsize = (12 + len(raw_path) + 7) & ~7  # 8-byte aligned

    if end_of_cmds + cmdsize > base + min_sect_off:
        return False
    if any(b != 0 for b in data[end_of_cmds : end_of_cmds + cmdsize]):
        return False

    padded = raw_path + b"\x00" * (cmdsize - 12 - len(raw_path))
    data[end_of_cmds : end_of_cmds + cmdsize] = struct.pack("<III", LC_RPATH, cmdsize, 12) + padded
    struct.pack_into("<II", data, base + 16, ncmds + 1, sizeofcmds + cmdsize)
    existing_rpaths.add(rpath)
    return True


def patch_file(path: str, force_usr_lib: bool = False) -> bool:
    with open(path, "rb") as f:
        raw = f.read()
    if not is_macho(raw):
        return False

    data = bytearray(raw)
    magic_be = struct.unpack(">I", data[:4])[0]
    offsets = []

    if magic_be == 0xCAFEBABE:
        nfat = struct.unpack(">I", data[4:8])[0]
        for i in range(nfat):
            off = struct.unpack(">I", data[8 + i * 20 + 8 : 8 + i * 20 + 12])[0]
            offsets.append(off)
    else:
        offsets.append(0)

    changed = False
    logs = []

    for base in offsets:
        if base + 32 > len(data):
            continue
        m = struct.unpack("<I", data[base : base + 4])[0]
        if m != 0xFEEDFACF:
            continue

        ncmds = struct.unpack("<I", data[base + 16 : base + 20])[0]
        pos = base + 32
        existing_rpaths = set()
        min_sect_off = len(data) - base
        slice_patched_rpath = False

        for _ in range(ncmds):
            if pos + 8 > len(data):
                break
            cmd, cmdsize = struct.unpack("<II", data[pos : pos + 8])

            if cmd in LC_DYLIB_CMDS and cmdsize >= 24:
                stroff = struct.unpack("<I", data[pos + 8 : pos + 12])[0]
                if stroff < cmdsize:
                    raw_str = bytes(data[pos + stroff : pos + cmdsize]).split(b"\x00", 1)[0]
                    old_path = raw_str.decode("utf-8", errors="ignore")
                    if old_path.startswith("@rpath/"):
                        slice_patched_rpath = True
                    new_path, status = map_dylib_path(old_path, force_usr_lib)

                    if status == "patch" and new_path and new_path != old_path:
                        new_bytes = new_path.encode("utf-8")
                        max_space = cmdsize - stroff
                        if len(new_bytes) < max_space:
                            padded = new_bytes + b"\x00" * (max_space - len(new_bytes))
                            data[pos + stroff : pos + cmdsize] = padded
                            changed = True
                            slice_patched_rpath = True
                            logs.append(f"  [PATCH] {old_path} -> {new_path}")
                        else:
                            logs.append(f"  [ERROR] Insufficient space for: {old_path} -> {new_path}")
                    elif status == "unknown_usr_lib":
                        logs.append(f"  [SKIP?] {old_path} (pass --force-usr-lib if this is a tweak library)")

            elif cmd == LC_RPATH and cmdsize >= 12:
                stroff = struct.unpack("<I", data[pos + 8 : pos + 12])[0]
                if stroff < cmdsize:
                    rp = bytes(data[pos + stroff : pos + cmdsize]).split(b"\x00", 1)[0].decode("utf-8", errors="ignore")
                    existing_rpaths.add(rp)

            elif cmd == LC_SEGMENT_64 and cmdsize >= 72:
                nsects = struct.unpack("<I", data[pos + 64 : pos + 68])[0]
                for s in range(nsects):
                    sp = pos + 72 + s * 80
                    if sp + 80 <= pos + cmdsize:
                        sect_off = struct.unpack("<I", data[sp + 48 : sp + 52])[0]
                        if sect_off > 0:
                            min_sect_off = min(min_sect_off, sect_off)

            pos += cmdsize

        if slice_patched_rpath or "@rpath/" in str(logs):
            for rp in INJECT_RPATHS:
                if add_rpath_if_missing(data, base, rp, existing_rpaths, min_sect_off):
                    changed = True
                    logs.append(f"  [RPATH] Added {rp}")

    if logs:
        print(f"File: {path}")
        for line in dict.fromkeys(logs):
            print(line)

    if changed:
        with open(path, "wb") as f:
            f.write(data)
        print("  -> Saved.\n")
    return changed


def main():
    args = [a for a in sys.argv[1:] if a != "--force-usr-lib"]
    force_usr_lib = "--force-usr-lib" in sys.argv[1:]

    if not args:
        print("Usage: python patch_jb.py <file_or_directory> [--force-usr-lib]")
        sys.exit(1)

    target = args[0]
    if os.path.isfile(target):
        if not patch_file(target, force_usr_lib):
            print(f"No changes needed: {target}")
    elif os.path.isdir(target):
        total = 0
        for root, _, files in os.walk(target):
            for name in files:
                if patch_file(os.path.join(root, name), force_usr_lib):
                    total += 1
        print(f"Done. Patched {total} file(s).")
    else:
        print(f"Path not found: {target}")


if __name__ == "__main__":
    main()