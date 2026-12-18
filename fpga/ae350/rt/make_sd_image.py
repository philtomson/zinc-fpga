#!/usr/bin/env python3
"""make_sd_image.py IMAGE.bin OUT.img: an SD card image for a load.py program.

Sector 0 is a header: the magic "ZINCSD01", then little-endian 32-bit words: the
program's length in bytes and its checksum {a, b}. The program starts at sector 1,
zero-padded to a whole sector. The checksum runs over the padded program's 32-bit
words: a += word, b += a (both mod 2^32).

    make_sd_image.py zinc32.bin zinc32.img
    sudo dd if=zinc32.img of=/dev/sdX bs=1M conv=fsync   # DESTROYS the card; check lsblk
"""
import struct
import sys

if len(sys.argv) != 3:
    sys.exit(__doc__)
data = open(sys.argv[1], "rb").read()
padded = data + bytes(-len(data) % 512)
a = b = 0
for (w,) in struct.iter_unpack("<I", padded):
    a = (a + w) & 0xFFFFFFFF
    b = (b + a) & 0xFFFFFFFF
header = b"ZINCSD01" + struct.pack("<III", len(data), a, b)
with open(sys.argv[2], "wb") as f:
    f.write(header + bytes(512 - len(header)) + padded)
print(f"{sys.argv[2]}: program {len(data)} bytes, {len(padded) // 512 + 1} sectors, checksum {a:08x} {b:08x}")
