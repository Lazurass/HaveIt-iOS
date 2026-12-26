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
