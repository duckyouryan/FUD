#!/usr/bin/env python3
import pathlib
import struct

LC_SEGMENT, LC_SYMTAB, LC_DYSYMTAB = 1, 2, 0xB
S_NON_LAZY_SYMBOL_POINTERS = 6
LC_VERSION_MIN_IPHONEOS, LC_BUILD_VERSION = 0x25, 0x32


def fix_object(buf, base):
    if buf[base:base + 4] != b"\xce\xfa\xed\xfe":
        return 0
    filetype, ncmds = struct.unpack_from("<2I", buf, base + 12)
    if filetype != 1:
        return 0

    sections, symtab, dysymtab = [], None, None
    off = base + 28
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<2I", buf, off)
        if cmd == LC_SEGMENT:
            for i in range(struct.unpack_from("<I", buf, off + 48)[0]):
                sections.append(struct.unpack_from("<3I", buf, off + 56 + i * 68 + 48))
        elif cmd == LC_SYMTAB:
            symtab = off + 8
        elif cmd == LC_DYSYMTAB:
            dysymtab = off + 8
        off += size
    if symtab is None or dysymtab is None:
        return 0

    pointer_sections = {
        n for n, (_, _, flags) in enumerate(sections, 1)
        if flags & 0xFF == S_NON_LAZY_SYMBOL_POINTERS
    }
    symoff, nsyms = struct.unpack_from("<2I", buf, symtab)
    kept, new_index = [], {}
    for i in range(nsyms):
        entry = bytes(buf[base + symoff + i * 12:base + symoff + i * 12 + 12])
        n_type, n_sect = entry[4], entry[5]
        local_in_section = not n_type & 0xE1 and n_type & 0x0E == 0x0E
        if local_in_section and n_sect in pointer_sections:
            continue
        new_index[i] = len(kept)
        kept.append(entry)
    removed = nsyms - len(kept)
    if not removed:
        return 0

    for reloff, nreloc, _ in sections:
        for i in range(nreloc):
            pos = base + reloff + i * 8
            address, info = struct.unpack_from("<2I", buf, pos)
            if address & 0x80000000 or not info & 0x08000000:
                continue
            struct.pack_into("<I", buf, pos + 4, info & 0xFF000000 | new_index[info & 0xFFFFFF])

    indirect_off, nindirect = struct.unpack_from("<2I", buf, dysymtab + 48)
    for i in range(nindirect):
        pos = base + indirect_off + i * 4
        value = struct.unpack_from("<I", buf, pos)[0]
        if not value & 0xC0000000:
            struct.pack_into("<I", buf, pos, new_index[value])

    table = b"".join(kept) + bytes(removed * 12)
    buf[base + symoff:base + symoff + len(table)] = table
    struct.pack_into("<I", buf, symtab + 4, len(kept))
    for field in (1, 2, 4):
        value = struct.unpack_from("<I", buf, dysymtab + field * 4)[0]
        struct.pack_into("<I", buf, dysymtab + field * 4, value - removed)
    return removed


def add_version_min(buf, base):
    if buf[base:base + 4] != b"\xce\xfa\xed\xfe":
        return False
    filetype, ncmds, sizeofcmds = struct.unpack_from("<3I", buf, base + 12)
    if filetype != 6:
        return False

    off, first_data = base + 28, len(buf) - base
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<2I", buf, off)
        if cmd in (LC_VERSION_MIN_IPHONEOS, LC_BUILD_VERSION):
            return False
        if cmd == LC_SEGMENT:
            for i in range(struct.unpack_from("<I", buf, off + 48)[0]):
                offset = struct.unpack_from("<I", buf, off + 56 + i * 68 + 40)[0]
                if offset:
                    first_data = min(first_data, offset)
        off += size

    end = base + 28 + sizeofcmds
    if base + first_data - end < 16 or any(buf[end:end + 16]):
        raise SystemExit("нет места в заголовке dylib")
    struct.pack_into("<4I", buf, end, LC_VERSION_MIN_IPHONEOS, 16, 0x00050000, 0x000B0400)
    struct.pack_into("<2I", buf, base + 16, ncmds + 1, sizeofcmds + 16)
    return True


def fix_dylib(path):
    buf = bytearray(path.read_bytes())
    bases = [0]
    if buf[:4] == b"\xca\xfe\xba\xbe":
        count = struct.unpack_from(">I", buf, 4)[0]
        bases = [struct.unpack_from(">I", buf, 16 + i * 20)[0] for i in range(count)]
    total = sum(add_version_min(buf, base) for base in bases)
    if total:
        save(path, buf)
    print(f"{path.name}: добавлена версия iOS: {total}")


def save(path, buf):
    backup = path.with_name(path.name + ".orig")
    if not backup.exists():
        backup.write_bytes(path.read_bytes())
    path.write_bytes(buf)


def fix_archive(path):
    buf = bytearray(path.read_bytes())
    if buf[:8] != b"!<arch>\n":
        raise SystemExit(f"{path.name}: не статическая библиотека")
    pos, total = 8, 0
    while pos + 60 <= len(buf):
        name = bytes(buf[pos:pos + 16])
        size = int(buf[pos + 48:pos + 58])
        data = pos + 60
        if name.startswith(b"#1/"):
            data += int(name[3:])
        total += fix_object(buf, data)
        pos += 60 + size + (size & 1)
    if total:
        save(path, buf)
    print(f"{path.name}: убрано меток: {total}")


libs = pathlib.Path(__file__).resolve().parent.parent / "libs" / "armv7"
for lib in sorted(libs.glob("*.a")):
    fix_archive(lib)
for lib in sorted(libs.glob("*.dylib")):
    if not lib.is_symlink():
        fix_dylib(lib)
