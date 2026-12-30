<p align="center"><img src="assets/logo.svg" width="260" alt="HaveIt logo"></p>

<h1 align="center">HaveIt</h1>

<p align="center"><b>Extract everything on iPhone.</b><br>
Gimme downloads it. HaveIt hands you what's inside.</p>

<p align="center">
<a href="https://github.com/Lazurass/HaveIt-iOS/releases">Releases</a> ·
<a href="https://github.com/Lazurass/HaveIt-iOS/issues">Issues</a> ·
<a href="https://github.com/Lazurass/Gimme-iOS">Gimme</a> ·
<a href="https://github.com/Lazurass/AppleX360">AppleX360</a>
</p>

<p align="center">
<img src="https://img.shields.io/badge/platform-iOS%2017%2B-black" alt="iOS 17+">
<img src="https://img.shields.io/github/v/release/Lazurass/HaveIt-iOS?include_prereleases&color=A3E635" alt="Release">
<img src="https://img.shields.io/github/stars/Lazurass/HaveIt-iOS?style=flat&color=A3E635" alt="Stars">
</p>

---

HaveIt is a native iOS extractor that opens **every extractable file
type** on iPhone — not just ZIP. Pick any archive from Files, browse
what's inside before extracting, pull out everything or just the files
you want, and get them handed straight to you. Liquid Glass interface,
acid-green accent, no accounts, no ads, everything on-device.

## Features

- **Storage Saver** — a huge ZIP and not enough free space to extract
  it the normal way? HaveIt extracts file-by-file while cleaning the
  already-extracted parts of the archive behind it, so your storage
  never needs to hold the archive and the extracted files at the same
  time.
- **Peek** — open any archive and browse inside it like a folder.
  Preview photos, videos and docs, share a single file out. Only the
  file you open is extracted (to a temp spot), not the whole archive.
- **Nested archives** — archive inside an archive? Tap it in Peek and
  open it right there, browse and extract from it. Only the inner
  archive entry is pulled to temp, the outer stays untouched.
- **Pack It** — reverse mode: pick files or a folder and create a ZIP,
  7Z or TAR.GZ archive, with an optional password (7Z AES, or ZIP
  ZipCrypto) and split-into-parts for huge archives.
- **Doctor** — broken or corrupted archive that nothing else opens?
  Doctor scans it without crashing, rebuilds the ZIP index from local
  headers, recovers every file that's still readable, verifies CRC /
  integrity where the format allows, and tells you exactly what's dead.
- **Batch Extract** — pick many archives at once, HaveIt extracts them
  all into their own folders with progress.
- **Join Split Parts** — merge `.001`, `.002`, … parts back into one
  file and open it.
- **Convert** — turn an archive into ZIP, 7Z or TAR.GZ.
- **Checksum** — SHA-256 + MD5 of any file, tap to copy.
- **Saved passwords** — archive passwords can be saved in the Keychain
  and auto-tried on encrypted archives.
- **Extract all or selected** — with real progress, cancel, password
  prompt for encrypted archives, free-space check, archive-bomb
  warning, and zip-slip/symlink protection.
- **Magic-byte detection** — HaveIt identifies the real format from the
  file itself, not just the extension, so misnamed files still open.
- **Files integration** — extracted files land in HaveIt's folder in
  the Files app, ready to share or move anywhere. "Open in HaveIt"
  works from any app.
- **Liquid Glass** — real `glassEffect` headers, hero card and tab bar
  on iOS 26+, frosted fallback below that. App color and appearance
  options in Settings.

## Formats

- **Archives** — ZIP, 7Z, RAR4 / RAR5, TAR, ISO 9660/Joliet, DEB, AR
- **Compression** — GZIP, BZIP2, XZ
- **Combined** — TAR.GZ, TGZ, TAR.BZ2, TBZ2, TAR.XZ, TXZ
- **Zip family** — IPA, APK, JAR, EPUB, DOCX, XLSX, PPTX, ODT, CBZ
  (they're ZIPs, HaveIt knows)
- **Passwords** — encrypted ZIP (WinZip AES + traditional ZipCrypto),
  7Z and RAR
- **Not supported yet** — CAB, ZST, DMG, MSI (HaveIt says so honestly
  instead of pretending)

## Install

Grab the unsigned IPA from the
[Releases](https://github.com/Lazurass/HaveIt-iOS/releases) page and
sideload it with AltStore, SideStore, Feather or your signer of choice.

## Build

Built with GitHub Actions on macOS runners (XcodeGen project in
`ios/project.yml`, build logic in `tools/build_ipa.sh`), published as
`HaveIt-unsigned.ipa` releases. The engine self-test in
`tools/selftest/` runs in CI against synthetic archives.

## Sister apps

- [**Gimme**](https://github.com/Lazurass/Gimme-iOS) — background
  downloader + torrents. Gimme gets the file, HaveIt opens it.
- [**AppleX360**](https://github.com/Lazurass/AppleX360) — Xbox 360
  game builder for iPhone/iPad.

---

<p align="center">Made by <a href="https://github.com/Lazurass">Lazurass</a> · star the repo if you want it 🥹</p>
