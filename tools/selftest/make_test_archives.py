#!/usr/bin/env python3
"""Synthetic archives for the HaveIt engine self-test (CI)."""
import binascii
import io
import os
import struct
import sys
import tarfile
import zipfile

out = sys.argv[1]
os.makedirs(out, exist_ok=True)

# Plain ZIP (deflate + stored)
with zipfile.ZipFile(os.path.join(out, "plain.zip"), "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("hello.txt", "hello haveit\n" * 100)
    z.writestr("dir/nested.txt", "nested content")
    z.writestr("big.bin", os.urandom(300_000))

# TAR.GZ
with tarfile.open(os.path.join(out, "test.tar.gz"), "w:gz") as t:
    data = b"tar hello\n" * 50
    info = tarfile.TarInfo("a.txt")
    info.size = len(data)
    t.addfile(info, io.BytesIO(data))

# Traditional ZipCrypto encrypted ZIP (manual construction)
CRC_TABLE = []
for i in range(256):
    c = i
    for _ in range(8):
        c = (0xEDB88320 ^ (c >> 1)) if (c & 1) else (c >> 1)
    CRC_TABLE.append(c)


def crc_update(crc, byte):
    return CRC_TABLE[(crc ^ byte) & 0xFF] ^ (crc >> 8)


class ZipCrypto:
    def __init__(self, password: bytes):
        self.k0, self.k1, self.k2 = 305419896, 591751049, 878082192
        for b in password:
            self._update(b)

    def _update(self, b):
        self.k0 = crc_update(self.k0, b)
        self.k1 = (self.k1 + (self.k0 & 0xFF)) & 0xFFFFFFFF
        self.k1 = (self.k1 * 134775813 + 1) & 0xFFFFFFFF
        self.k2 = crc_update(self.k2, (self.k1 >> 24) & 0xFF)

    def encrypt(self, data: bytes) -> bytes:
        out = bytearray()
        for b in data:
            temp = self.k2 | 2
            out.append(b ^ (((temp * (temp ^ 1)) >> 8) & 0xFF))
            self._update(b)
        return bytes(out)


name = b"secret.txt"
plain = b"top secret haveit\n" * 20
crc = binascii.crc32(plain) & 0xFFFFFFFF
header = bytes(range(11)) + bytes([(crc >> 24) & 0xFF])
crypto = ZipCrypto(b"hunter2")
encrypted = crypto.encrypt(header + plain)
local = struct.pack("<IHHHHHIIIHH", 0x04034B50, 20, 0x0001, 0, 0, 0x21,
                    crc, len(encrypted), len(plain), len(name), 0) + name + encrypted
central = struct.pack("<IHHHHHHIIIHHHHHII", 0x02014B50, 20, 20, 0x0001, 0, 0, 0x21,
                      crc, len(encrypted), len(plain), len(name), 0, 0, 0, 0, 0, 0) + name
end = struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, 1, 1, len(central), len(local), 0)
with open(os.path.join(out, "encrypted.zip"), "wb") as f:
    f.write(local + central + end)

# Damaged ZIP: central directory truncated away (Doctor recovery)
with open(os.path.join(out, "plain.zip"), "rb") as f:
    data = f.read()
cd_start = data.rfind(b"PK\x01\x02")
# keep local entries only: cut everything from first central record
first_cd = data.find(b"PK\x01\x02")
with open(os.path.join(out, "damaged.zip"), "wb") as f:
    f.write(data[:first_cd])

print("test archives in", out)

# --- Crash-regression archives (v0.2) ---
plain = open(os.path.join(out, "plain.zip"), "rb").read()

# Truncated mid-entry
open(os.path.join(out, "truncated.zip"), "wb").write(plain[:len(plain) // 2])

# Bogus central directory: huge compressed size + local offset
bogus = bytearray(plain)
cd = bogus.find(b"PK\x01\x02")
struct.pack_into("<I", bogus, cd + 20, 0xFFFFFFF0)  # compressed size
struct.pack_into("<I", bogus, cd + 42, 0xFFFFFFF0)  # local header offset
open(os.path.join(out, "bogus.zip"), "wb").write(bogus)

# ZIP64 (forced)
with zipfile.ZipFile(os.path.join(out, "zip64.zip"), "w",
                     zipfile.ZIP_DEFLATED, allowZip64=True) as z:
    info = zipfile.ZipInfo("z64.txt")
    with z.open(info, "w", force_zip64=True) as fh:
        fh.write(b"zip64 hello\n" * 100)

# Data-descriptor ZIP (written to a non-seekable stream)
class NonSeekable(io.RawIOBase):
    def __init__(self, sink): self.sink = sink
    def writable(self): return True
    def write(self, data): return self.sink.write(data)
    def seekable(self): return False

with open(os.path.join(out, "descriptor.zip"), "wb") as raw:
    with zipfile.ZipFile(NonSeekable(raw), "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("streamed.txt", "descriptor hello\n" * 100)

# Duplicate entry names (SwiftUI duplicate-id crash regression)
with zipfile.ZipFile(os.path.join(out, "duplicates.zip"), "w") as z:
    z.writestr("same.txt", "first")
    z.writestr("same.txt", "second")

# Nested ZIP
inner = io.BytesIO()
with zipfile.ZipFile(inner, "w") as z:
    z.writestr("inner.txt", "deep hello")
with zipfile.ZipFile(os.path.join(out, "nested.zip"), "w") as z:
    z.writestr("inner.zip", inner.getvalue())

# Larger entry (streaming, not whole-entry-in-memory)
with zipfile.ZipFile(os.path.join(out, "bigentry.zip"), "w",
                     zipfile.ZIP_DEFLATED) as z:
    z.writestr("big.txt", b"haveit big entry\n" * 300_000)

# SFX-style prefixed ZIP (offsets relative to ZIP start)
open(os.path.join(out, "sfx.zip"), "wb").write(b"MZ" + b"\x00" * 510 + plain)

# Evil ZIP64: EOCD64 directory size/offset beyond Int64.max (overflow trap)
evil = bytearray(plain)
eocd = evil.rfind(b"PK\x05\x06")
struct.pack_into("<H", evil, eocd + 10, 0xFFFF)       # entry count -> ZIP64
struct.pack_into("<I", evil, eocd + 12, 0xFFFFFFFF)   # directory size
struct.pack_into("<I", evil, eocd + 16, 0xFFFFFFFF)   # directory offset
record = struct.pack("<IQHHIIQQQQ", 0x06064B50, 44, 45, 45, 0, 0,
                     3, 3, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF)
locator = struct.pack("<IIQI", 0x07064B50, 0, eocd, 1)
open(os.path.join(out, "evil64.zip"), "wb").write(
    bytes(evil[:eocd]) + record + locator + bytes(evil[eocd:]))
