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

# --- v0.3: BZ2 / TAR.BZ2 / AR / DEB / AES-ZIP / random bytes ---
import bz2, base64
payload = b"bzip2 hello haveit\n" * 200 + bytes(range(256)) * 20
open(os.path.join(out, "single.bz2"), "wb").write(bz2.compress(payload, 9))
with tarfile.open(os.path.join(out, "test.tar.bz2"), "w:bz2") as t:
    data = b"tar bz2 hello\n" * 50
    info = tarfile.TarInfo("b.txt"); info.size = len(data)
    t.addfile(info, io.BytesIO(data))

def ar_member(name, data):
    header = (name.ljust(16) + "0".ljust(12) + "0".ljust(6) + "0".ljust(6)
              + "100644".ljust(8) + str(len(data)).ljust(10) + "`\n").encode()
    return header + data + (b"\n" if len(data) % 2 else b"")

open(os.path.join(out, "lib.a"), "wb").write(
    b"!<arch>\n" + ar_member("one.txt/", b"ar one\n")
    + ar_member("two.txt/", b"ar two contents\n"))

def make_deb(path, payload_name, payload_bytes):
    deb = (b"!<arch>\n" + ar_member("debian-binary", b"2.0\n")
           + ar_member(payload_name, payload_bytes))
    open(path, "wb").write(deb)

tar_buf = io.BytesIO()
with tarfile.open(fileobj=tar_buf, mode="w:gz") as t:
    data = b"deb hello\n" * 30
    info = tarfile.TarInfo("usr/share/doc/hello.txt"); info.size = len(data)
    t.addfile(info, io.BytesIO(data))
make_deb(os.path.join(out, "pkg.deb"), "data.tar.gz", tar_buf.getvalue())

tar_buf2 = io.BytesIO()
with tarfile.open(fileobj=tar_buf2, mode="w:bz2") as t:
    data = b"deb bz2 hello\n" * 30
    info = tarfile.TarInfo("opt/app.txt"); info.size = len(data)
    t.addfile(info, io.BytesIO(data))
make_deb(os.path.join(out, "pkg-bz2.deb"), "data.tar.bz2", tar_buf2.getvalue())

# WinZip AES-256 ZIP, password hunter2, entry aes.txt
aes_b64 = ("UEsDBDMAAQhjAAAAIQAAAAAANwAAABwCAAAHAAsAYWVzLnR4dAGZBwACAEFFAwgAAAECAwQF"
           "BgcICQoLDA0OD8/PQluvG6t7hkhI3pvRtEpwLwFAA2T9CwrP5tG2/HAxaH4D0RslbVBL"
           "AQIzADMAAQhjAAAAIQAAAAAANwAAABwCAAAHAAsAAAAAAAAAAAAAAAAAAABhZXMudHh0AZ"
           "kHAAIAQUUDCABQSwUGAAAAAAEAAQBAAAAAZwAAAAAA")
open(os.path.join(out, "aes.zip"), "wb").write(base64.b64decode(aes_b64))

open(os.path.join(out, "random.bin"), "wb").write(os.urandom(4096))
open(os.path.join(out, "empty.bin"), "wb").write(b"")
# Truncated bz2 (Doctor must report, not crash)
open(os.path.join(out, "truncated.bz2"), "wb").write(bz2.compress(payload)[:40])
print("v0.3 fixtures done")

# --- v0.4 error-class fixtures ---
import gzip as _gzip
# Real ZIP64 EOCD record+locator (v0.3 prefix-shift bug always failed these)
_e = bytearray(plain); _eocd = _e.rfind(b"PK\x05\x06")
_cdsize, _cdoff = struct.unpack_from("<II", _e, _eocd + 12)
_rec = struct.pack("<IQHHIIQQQQ", 0x06064B50, 44, 45, 45, 0, 0, 3, 3, _cdsize, _cdoff)
_loc = struct.pack("<IIQI", 0x07064B50, 0, _eocd, 1)
struct.pack_into("<H", _e, _eocd + 10, 0xFFFF)
struct.pack_into("<I", _e, _eocd + 12, 0xFFFFFFFF)
struct.pack_into("<I", _e, _eocd + 16, 0xFFFFFFFF)
open(os.path.join(out, "zip64eocd.zip"), "wb").write(bytes(_e[:_eocd]) + _rec + _loc + bytes(_e[_eocd:]))
# Zip-slip + __MACOSX metadata
with zipfile.ZipFile(os.path.join(out, "slip.zip"), "w") as z:
    z.writestr("../evil.txt", "evil"); z.writestr("good.txt", "good")
with zipfile.ZipFile(os.path.join(out, "macosx.zip"), "w") as z:
    z.writestr("__MACOSX/._hello.txt", "meta"); z.writestr("hello.txt", "hello haveit")
# Plain TAR + single GZ + unsupported
with tarfile.open(os.path.join(out, "plain.tar"), "w") as t:
    d = b"plain tar hello\n" * 20; i = tarfile.TarInfo("p.txt"); i.size = len(d)
    t.addfile(i, io.BytesIO(d))
open(os.path.join(out, "single.txt.gz"), "wb").write(_gzip.compress(b"gz hello haveit\n" * 50))
open(os.path.join(out, "fake.cab"), "wb").write(b"MSCF" + b"\x00" * 100)
open(os.path.join(out, "fake.zst"), "wb").write(b"\x28\xb5\x2f\xfd" + b"\x00" * 100)
# CRC-corrupt stored zip
with zipfile.ZipFile(os.path.join(out, "crcbad.zip"), "w", zipfile.ZIP_STORED) as z:
    z.writestr("c.txt", "crc content here")
_b = bytearray(open(os.path.join(out, "crcbad.zip"), "rb").read())
_b[_b.find(b"crc content")] ^= 0xFF
open(os.path.join(out, "crcbad.zip"), "wb").write(bytes(_b))
# ZipCrypto + data descriptor (bit 3): check byte = DOS time high byte
_name = b"dd.txt"; _plain = b"descriptor secret\n" * 20
_crc = binascii.crc32(_plain) & 0xFFFFFFFF
_time = 0x7C00  # high byte 0x7C, differs from CRC high byte usually
_hdr = bytes(range(11)) + bytes([(_time >> 8) & 0xFF])
_enc = ZipCrypto(b"hunter2").encrypt(_hdr + _plain)
_local = struct.pack("<IHHHHHIIIHH", 0x04034B50, 20, 0x0009, 0, _time, 0x21, 0, 0, 0, len(_name), 0) + _name + _enc
_desc = struct.pack("<IIII", 0x08074B50, _crc, len(_enc), len(_plain))
_central = struct.pack("<IHHHHHHIIIHHHHHII", 0x02014B50, 20, 20, 0x0009, 0, _time, 0x21, _crc, len(_enc), len(_plain), len(_name), 0, 0, 0, 0, 0, 0) + _name
_end = struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, 1, 1, len(_central), len(_local) + len(_desc), 0)
open(os.path.join(out, "enc-descriptor.zip"), "wb").write(_local + _desc + _central + _end)
print("v0.4 fixtures done")

# --- v0.5 large ZIP64: forced zip64 extras, big stored + deflate entries ---
_big = (b"haveit-large-zip64-pattern!" * 500_000)[:12 * 1024 * 1024]
with zipfile.ZipFile(os.path.join(out, "bigzip64.zip"), "w", allowZip64=True) as z:
    _i = zipfile.ZipInfo("big-stored.bin"); _i.compress_type = zipfile.ZIP_STORED
    with z.open(_i, "w", force_zip64=True) as fh: fh.write(_big)
    _i = zipfile.ZipInfo("big-deflate.bin"); _i.compress_type = zipfile.ZIP_DEFLATED
    with z.open(_i, "w", force_zip64=True) as fh: fh.write(_big)
print("v0.5 fixtures done")
