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
<img src="https://img.shields.io/badge/status-in%20development-A3E635" alt="In development">
<img src="https://img.shields.io/github/stars/Lazurass/HaveIt-iOS?style=flat&color=A3E635" alt="Stars">
</p>

---

HaveIt is a native iOS extractor built to open **every extractable file
type** on iPhone — not just ZIP. Pick any archive from Files, browse
what's inside before extracting, pull out everything or just the files
you want, and get them handed straight to you. Liquid Glass interface,
acid-green accent, no accounts, no ads, everything on-device.

> 🚧 **In development.** The first build is being cooked right now.
> Formats below are the target list — each one only moves to
> "supported" once it's actually tested extracting a real file.
> No fake checkmarks.

## Formats

**Target list**

- **Archives** — ZIP, 7z, RAR / RAR5, TAR, CAB, CPIO, AR, ISO 9660
- **Compression** — GZIP, BZIP2, XZ, Zstandard, LZ4, LZMA
- **Combined** — TAR.GZ, TAR.BZ2, TAR.XZ, TAR.ZST, TGZ, TBZ2, TXZ
- **Packages** — IPA, APK, JAR, DEB, RPM payload, PKG
- **Documents in disguise** — DOCX, XLSX, PPTX, EPUB, ODT and friends
  (they're ZIPs, HaveIt knows)
- **Disc images** — ISO, Xbox 360 XGD
- **Password-protected archives**, nested archives (archive inside an
  archive), and split / multi-volume sets

**Later**

- DMG, MSI, EXE self-extractors, WBFS, NSP / XCI, split `.001` sets

## Features (planned)

- **Browse before you extract** — see every file, size and folder
  inside an archive first; extract all or pick individual files
- **Magic-byte detection** — HaveIt identifies the real format from the
  file itself, not just the extension, so misnamed files still open
- **Passwords** — encrypted ZIP / 7z / RAR with a clean password prompt
- **Nested archives** — open an archive that's inside another archive
  without extracting everything first
- **Safety checks** — zip-slip / symlink protection, archive-bomb
  warnings, and a free-space check before extracting
- **Progress + cancel** — extraction runs off the main thread with a
  real progress bar, never a frozen screen
- **Files integration** — extracted files land in HaveIt's folder in
  the Files app, ready to share or move anywhere
- **Liquid Glass** — real `glassEffect` headers, tab bar and toolbars
  on iOS 26+, frosted fallback below that

## Install

Unsigned IPAs will be published on the
[Releases](https://github.com/Lazurass/HaveIt-iOS/releases) page —
sideload with AltStore, SideStore, Feather or your signer of choice.
First release coming soon.

## Build

Built with GitHub Actions on macOS runners (XcodeGen project in
`ios/project.yml`), published as `HaveIt-unsigned.ipa` prereleases.

## Sister apps

- [**Gimme**](https://github.com/Lazurass/Gimme-iOS) — background
  downloader + torrents. Gimme gets the file, HaveIt opens it.
- [**AppleX360**](https://github.com/Lazurass/AppleX360) — Xbox 360
  game builder for iPhone/iPad.

---

<p align="center">Made by <a href="https://github.com/Lazurass">Lazurass</a> · star the repo if you want it 🥹</p>
