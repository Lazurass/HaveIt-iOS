<p align="center"><img src="assets/logo.svg" width="260" alt="HaveIt logo"></p>

<h1 align="center">HaveIt</h1>

<p align="center"><b>Extract almost everything on iPhone.</b><br>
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

HaveIt is a native iOS extractor for the archive formats iPhone
usually can't open — ZIP, 7Z, RAR, TAR and friends (full list below),
not just ZIP. Pick an archive from Files, browse what's inside before
extracting, pull out everything or just the files you want, and get
them handed straight to you. Liquid Glass interface, acid-green
accent, no accounts, no ads, everything on-device. A few formats
(CAB, ZST, DMG, MSI) aren't supported yet — HaveIt says so honestly
instead of pretending.

## Features

- **Storage Saver** — a huge ZIP and not enough free space to extract
  it the normal way? HaveIt extracts file-by-file while cleaning the
  already-extracted parts of the archive behind it, so your storage
  never needs to hold the archive and the extracted files at the same
  time. The clean-behind trick is **ZIP-only**; for other formats
  Storage Saver extracts, then deletes HaveIt's copy of the archive.
  Either way only HaveIt's imported copy is consumed — your original
  file outside HaveIt is never touched.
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
  headers, recovers every file that's still readable, and tells you
  exactly what's dead. Doctor doesn't just trust the headers: it
  streams through the actual file payloads and verifies CRC /
  integrity where the format allows (encrypted archives need their
  password for payload verification), so "healthy" means the data
  itself checked out, not just the index.
- **Batch Extract** — pick many archives at once, HaveIt extracts them
  all into their own folders with progress.
- **Join Split Parts** — merge `.001`, `.002`, … parts back into one
  file and open it.
- **Convert** — turn an archive into ZIP, 7Z or TAR.GZ.
- **Checksum** — SHA-256 + MD5 of any file, tap to copy.
- **Saved passwords** — archive passwords can be saved in the Keychain
  (only after one has actually worked) and auto-tried on encrypted
  archives.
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

## What's new in v0.5

- Picking fixed: ZIP/archive types + data fallback, nothing greyed out
- Large archives (6+ GB ZIP64) open in place — no multi-GB copy first, streaming extract with live per-file progress
- Extract taps always show progress or a clear error; version row reads the real bundle version

## What's new in v0.4

UI error-handling pass, no new formats:

- Cancelling a file picker no longer pops an error alert; real picker
  errors now surface instead of being swallowed (Home, Pack It,
  Batch, Join, Checksum). "Open in HaveIt" failures alert too.
- Passwords: saved passwords auto-try on encrypted archives (gated by
  the Settings toggle), a password is saved to the Keychain only after
  it successfully extracts/verifies, and a wrong password is cleared
  instead of being kept and re-tried.
- Sheet chaining fixed: Peek preview/share, Doctor, password prompt
  and the Join Parts result present after the previous sheet dismisses
  instead of being dropped.
- Cancel works during Pack/Batch/Join imports (checked per file), and
  partial output (extract folder, pack file/parts, joined file) is
  cleaned up on failure/cancel.
- Storage Saver / delete-after-extract only ever consume HaveIt's own
  Inbox copy; archives opened from Library are imported first.
- Select mode: Extract is disabled with nothing selected, and
  All/None applies to the filtered list only.
- Library rows are whole-row tappable, delete errors surface, and
  Clear Inbox asks first, prunes Recents and recomputes its size.
- Crash alert shows once per launch; Crash Logs load async and open
  scrolled to the newest entry. Home shows import progress. Settings
  format grid now lists XLSX/PPTX/ODT and TAR.GZ/BZ2/XZ explicitly.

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
