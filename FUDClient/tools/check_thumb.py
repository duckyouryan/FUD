#!/usr/bin/env python3
import struct
import subprocess
import sys

binary = sys.argv[1]
data = open(binary, "rb").read()
if data[:4] == b"\xca\xfe\xba\xbe":
    for i in range(struct.unpack_from(">I", data, 4)[0]):
        cpu, _, offset, size = struct.unpack_from(">4I", data, 8 + i * 20)
        if cpu == 12:
            data = data[offset:offset + size]
            break

listing = subprocess.run(
    ["xcrun", "nm", "-arch", "armv7", "-m", binary], capture_output=True, text=True, check=True
).stdout
thumb = {}
for line in listing.splitlines():
    parts = line.split()
    if "[Thumb]" in parts and "(__TEXT,__text)" in parts:
        thumb[int(parts[0], 16)] = parts[-1]

broken = []
offset = 28
for _ in range(struct.unpack_from("<I", data, 16)[0]):
    cmd, size = struct.unpack_from("<2I", data, offset)
    if cmd == 1:
        for i in range(struct.unpack_from("<I", data, offset + 48)[0]):
            section = offset + 56 + i * 68
            name = data[section:section + 16].rstrip(b"\0").decode()
            address, length, start = struct.unpack_from("<3I", data, section + 32)
            if not start or name in ("__text", "__cstring", "__objc_methname", "__picsymbolstub5"):
                continue
            for k in range(0, length - 3, 4):
                value = struct.unpack_from("<I", data, start + k)[0]
                if value in thumb:
                    broken.append(thumb[value])
    offset += size

print(f"Thumb-указателей без бита: {len(broken)}")
if broken:
    print(*sorted(set(broken))[:20], sep="\n")
    sys.exit(1)
