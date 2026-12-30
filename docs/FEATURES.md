# HaveIt features (Lazura's list, 2026-12-27)

1. **Storage Saver (no link)** — local archive already on the phone must not
   need double storage to extract (archive + extracted). Like Gimme's
   stream-extract idea, but for a file already on device: extract
   file-by-file while cleaning/deleting the already-extracted parts of
   the archive behind it as it goes, so peak storage stays close to the
   extracted size alone. No download link involved. (Lazura's words:
   "it extracts while cleaning the zip file behind that has been extracted".)

2. **Peek** — open any archive and browse inside like a folder; preview
   photos/videos/docs and share a single file out, without extracting
   anything. Zero extra storage. (Lester's idea, Lazura locked it.)

3. **Pack It** — reverse mode: pick files/folder, create ZIP or 7z with
   optional password and split-into-parts for huge archives.
   (Lester's idea, Lazura locked it, called it simple — one more feature next.)

4. **Doctor** — repair broken/corrupted archives: scan, rebuild the index,
   recover every still-readable file, report exactly what's dead; integrity
   test + checksums. (Lester's idea, Lazura locked it, then build.)

5. **Nested archives** — archive inside an archive: Peek into it and
   extract from it without extracting the outer archive first.
   (Lazura, 2026-12-27: "hey nester archives is a good idea".)

## v0.1 status (2026-12-27)

All five features shipped in v0.1:
1. Storage Saver — real for ZIP (extract + clean behind via in-place
   shift/truncate of the app-owned copy, archive consumed); other
   formats extract + delete archive copy, labelled honestly in UI.
2. Peek — browse/search, QuickLook preview, share single file.
3. Pack It — ZIP (no password) + 7Z (password, native split); ZIP split
   is byte-split .001 parts.
4. Doctor — ZIP central-directory check + local-header recovery scan +
   CRC verify per file; 7Z/XZ integrity test; other formats read-verify.
5. Nested archives — tap inner archive in Peek, opens in place
   (temp extraction of the inner entry only), depth limit 5, bomb checks.

Formats in v0.1: ZIP (+ZipCrypto password), 7Z (+password), RAR/RAR5
(+password), TAR, GZ, TAR.GZ/TGZ, XZ, TAR.XZ/TXZ, ISO9660, zip-family
(IPA/APK/JAR/EPUB/DOCX/XLSX/PPTX/ODT/CBZ).
Not in v0.1 (Settings shows them greyed "not in v0.1"): CAB, ZST, BZ2,
DMG, MSI, DEB, AES-encrypted ZIP.


## v0.3 status (2026-12-30)

- Doctor rewritten defensive: streaming verify, no whole-archive temp
  extraction, cancel/progress, malformed input = report, never a crash.
  Self-tests cover truncated/bogus/evil-ZIP64/duplicate/random/empty.
- New formats: BZ2 + TAR.BZ2 (pure-Swift decoder), DEB + AR,
  WinZip AES-ZIP decrypt. CAB/ZST/DMG/MSI honestly unsupported.
- Pack It: ZIP ZipCrypto password, TAR.GZ output, split parts joinable
  in-app. Storage Saver label clarifies ZIP clean-behind vs other
  formats extract-then-delete.
- New tools: Batch Extract, Join Split Parts, Convert archive,
  Checksum (SHA-256/MD5), saved passwords (Keychain auto-try).
- About shows Lazura's GitHub profile picture; version reads the bundle.
