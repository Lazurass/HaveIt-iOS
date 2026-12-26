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
  Preview photos, videos and docs, share a single file out — without
  extracting anything. Zero extra storage.
- **Nested archives** — archive inside an archive? Tap it in Peek and
  open it right there, browse and extract from it without extracting
  the outer archive first.
- **Pack It** — reverse mode: pick files or a folder and create a ZIP
  or 7Z archive, with an optional password (7Z) and split-into-parts
  for huge archives.
- **Doctor** — broken or corrupted archive that nothing else opens?
  Doctor scans it, rebuilds the index, recovers every file that's
  still readable, verifies CRC checksums and tells you exactly what's
  dead.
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

- **Archives** — ZIP, 7Z, RAR / RAR5, TAR, ISO 9660
- **Compression** — GZIP, XZ
- **Combined** — TAR.GZ, TGZ, TAR.XZ, TXZ
- **Zip family** — IPA, APK, JAR, EPUB, DOCX, XLSX, PPTX, ODT, CBZ
  (they're ZIPs, HaveIt knows)
- **Passwords** — encrypted ZIP (traditional), 7Z and RAR

## Install

Grab the unsigned IPA from the
[Releases](https://github.com/Lazurass/HaveIt-iOS/releases) page and
sideload it with AltStore, SideStore, Feather or your signer of choice.

## Build

Built with GitHub Actions on macOS runners (XcodeGen project in
`ios/project.yml`, build logic in `tools/build_ipa.sh`), published as
`HaveIt-unsigned.ipa` prereleases. The engine self-test in
`tools/selftest/` runs in CI against synthetic archives.

## Sister apps

- [**Gimme**](https://github.com/Lazurass/Gimme-iOS) — background
  downloader + torrents. Gimme gets the file, HaveIt opens it.
- [**AppleX360**](https://github.com/Lazurass/AppleX360) — Xbox 360
  game builder for iPhone/iPad.

---

<p align="center">Made by <a href="https://github.com/Lazurass">Lazurass</a> · star the repo if you want it 🥹</p>
