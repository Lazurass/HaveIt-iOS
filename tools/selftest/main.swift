import Foundation

// Engine self-test, run in CI on macOS against synthetic archives.
// Usage: selftest <test-archives-dir>
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
let work = FileManager.default.temporaryDirectory
    .appendingPathComponent("haveit-selftest-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
var failures = 0
func check(_ name: String, _ condition: Bool) {
    print("\(condition ? "PASS" : "FAIL"): \(name)")
    if !condition { failures += 1 }
}
func read(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

// ZIP list + extract + CRC
do {
    let zip = dir.appendingPathComponent("plain.zip")
    let entries = try ZipEngine.entries(zip)
    check("zip list", entries.count == 3)
    let dest = work.appendingPathComponent("zip-out")
    let count = try ZipEngine.extract(zip, selected: nil, into: dest,
                                      password: nil, control: ExtractControl()) { _, _ in }
    check("zip extract count", count == 3)
    check("zip content", read(dest.appendingPathComponent("hello.txt"))
        .hasPrefix("hello haveit"))
    check("zip nested path", read(dest.appendingPathComponent("dir/nested.txt"))
        == "nested content")
    check("zip big size", ArchiveEngine.fileSize(dest.appendingPathComponent("big.bin"))
        == 300_000)
} catch { check("zip (\(error))", false) }

// ZipCrypto password
do {
    let zip = dir.appendingPathComponent("encrypted.zip")
    let dest = work.appendingPathComponent("enc-out")
    _ = try ZipEngine.extract(zip, selected: nil, into: dest,
                              password: "hunter2", control: ExtractControl()) { _, _ in }
    check("zipcrypto extract", read(dest.appendingPathComponent("secret.txt"))
        .hasPrefix("top secret"))
    do {
        _ = try ZipEngine.extract(zip, selected: nil,
                                  into: work.appendingPathComponent("enc-bad"),
                                  password: "wrong", control: ExtractControl()) { _, _ in }
        check("zipcrypto wrong password rejected", false)
    } catch ArchiveError.wrongPassword {
        check("zipcrypto wrong password rejected", true)
    }
} catch { check("zipcrypto (\(error))", false) }

// TAR.GZ
do {
    let archive = dir.appendingPathComponent("test.tar.gz")
    let temp = try GzipEngine.decompressToTemp(archive, control: ExtractControl())
    let entries = try TarEngine.list(temp)
    check("tar.gz list", entries.count == 1 && entries[0].path == "a.txt")
    let dest = work.appendingPathComponent("tar-out")
    _ = try TarEngine.extract(temp, selected: nil, into: dest,
                              control: ExtractControl()) { _, _ in }
    check("tar.gz content", read(dest.appendingPathComponent("a.txt"))
        .hasPrefix("tar hello"))
} catch { check("tar.gz (\(error))", false) }

// Storage Saver: cleans behind, archive consumed, contents intact
do {
    let copy = work.appendingPathComponent("saver.zip")
    try FileManager.default.copyItem(at: dir.appendingPathComponent("plain.zip"),
                                     to: copy)
    let dest = work.appendingPathComponent("saver-out")
    let count = try StorageSaver.extractZipCleaningBehind(
        copy, into: dest, password: nil, control: ExtractControl()) { _, _ in }
    check("storage saver count", count == 3)
    check("storage saver archive consumed",
          !FileManager.default.fileExists(atPath: copy.path))
    check("storage saver content", read(dest.appendingPathComponent("hello.txt"))
        .hasPrefix("hello haveit"))
    check("storage saver big intact",
          ArchiveEngine.fileSize(dest.appendingPathComponent("big.bin")) == 300_000)
} catch { check("storage saver (\(error))", false) }

// Doctor: damaged zip local-header recovery
do {
    let damaged = dir.appendingPathComponent("damaged.zip")
    let scanned = try ZipEngine.scanLocalHeaders(damaged)
    check("doctor scan finds entries", scanned.count >= 3)
    let dest = work.appendingPathComponent("doctor-out")
    var recovered = 0
    for entry in scanned where !entry.isDirectory {
        guard let target = ArchiveEngine.safeDestination(entryPath: entry.name,
                                                         in: dest) else { continue }
        let handle = try FileHandle(forReadingFrom: damaged)
        try ZipEngine.extractEntry(entry, handle: handle, to: target,
                                   password: nil, control: ExtractControl())
        try? handle.close()
        recovered += 1
    }
    check("doctor recovered files", recovered == 3)
    check("doctor content", read(dest.appendingPathComponent("dir/nested.txt"))
        == "nested content")
} catch { check("doctor (\(error))", false) }

// Pack It ZIP writer round-trip
do {
    let src = work.appendingPathComponent("pack-src.txt")
    try Data(String(repeating: "pack me\n", count: 500).utf8).write(to: src)
    let output = work.appendingPathComponent("packed.zip")
    try ZipEngine.writeZip(files: [(url: src, archivePath: "pack-src.txt")],
                           to: output, control: ExtractControl()) { _, _ in }
    let dest = work.appendingPathComponent("pack-out")
    _ = try ZipEngine.extract(output, selected: nil, into: dest,
                              password: nil, control: ExtractControl()) { _, _ in }
    check("pack zip round-trip", read(dest.appendingPathComponent("pack-src.txt"))
        .hasPrefix("pack me"))
} catch { check("pack (\(error))", false) }


// Crash regressions (v0.2): malformed archives must error, never trap.
func expectCorrupt(_ name: String, _ file: String) {
    do {
        _ = try ZipEngine.extract(dir.appendingPathComponent(file), selected: nil,
                                  into: work.appendingPathComponent(name),
                                  password: nil, control: ExtractControl()) { _, _ in }
        check("\(name) rejected", false)
    } catch {
        check("\(name) rejected (\(error.localizedDescription))", true)
    }
}
expectCorrupt("truncated", "truncated.zip")
expectCorrupt("bogus", "bogus.zip")
expectCorrupt("evil64", "evil64.zip")

do {
    let dest = work.appendingPathComponent("zip64-out")
    _ = try ZipEngine.extract(dir.appendingPathComponent("zip64.zip"),
                              selected: nil, into: dest, password: nil,
                              control: ExtractControl()) { _, _ in }
    check("zip64 content", read(dest.appendingPathComponent("z64.txt"))
        .hasPrefix("zip64 hello"))
} catch { check("zip64 (\(error))", false) }

do {
    let dest = work.appendingPathComponent("descriptor-out")
    _ = try ZipEngine.extract(dir.appendingPathComponent("descriptor.zip"),
                              selected: nil, into: dest, password: nil,
                              control: ExtractControl()) { _, _ in }
    check("data-descriptor content",
          read(dest.appendingPathComponent("streamed.txt"))
            .hasPrefix("descriptor hello"))
} catch { check("data-descriptor (\(error))", false) }

do {
    let entries = try ZipEngine.entries(dir.appendingPathComponent("duplicates.zip"))
    check("duplicate names listed", entries.count == 2)
    let listed = try ArchiveEngine.list(
        dir.appendingPathComponent("duplicates.zip"), password: nil).entries
    check("duplicate rows unique ids", Set(listed.map { $0.id }).count == 2)
} catch { check("duplicates (\(error))", false) }

do {
    let dest = work.appendingPathComponent("nested-out")
    _ = try ZipEngine.extract(dir.appendingPathComponent("nested.zip"),
                              selected: nil, into: dest, password: nil,
                              control: ExtractControl()) { _, _ in }
    let innerDest = work.appendingPathComponent("nested-inner-out")
    _ = try ZipEngine.extract(dest.appendingPathComponent("inner.zip"),
                              selected: nil, into: innerDest, password: nil,
                              control: ExtractControl()) { _, _ in }
    check("nested zip content",
          read(innerDest.appendingPathComponent("inner.txt")) == "deep hello")
} catch { check("nested (\(error))", false) }

do {
    let dest = work.appendingPathComponent("bigentry-out")
    _ = try ZipEngine.extract(dir.appendingPathComponent("bigentry.zip"),
                              selected: nil, into: dest, password: nil,
                              control: ExtractControl()) { _, _ in }
    check("big entry size",
          ArchiveEngine.fileSize(dest.appendingPathComponent("big.txt"))
            == Int64("haveit big entry\n".count * 300_000))
} catch { check("big entry (\(error))", false) }

do {
    let dest = work.appendingPathComponent("sfx-out")
    let count = try ZipEngine.extract(dir.appendingPathComponent("sfx.zip"),
                                      selected: nil, into: dest, password: nil,
                                      control: ExtractControl()) { _, _ in }
    check("sfx prefixed zip", count == 3
          && read(dest.appendingPathComponent("hello.txt")).hasPrefix("hello haveit"))
} catch { check("sfx (\(error))", false) }

// Crash log plumbing: breadcrumb lands in the log file.
HaveLog.breadcrumb("selftest breadcrumb")
Thread.sleep(forTimeInterval: 0.3)
check("crash log written", HaveLog.readLog().contains("selftest breadcrumb"))


// --- v0.3: Doctor never crashes, new formats, new tools ---
func doctorNoCrash(_ name: String, _ file: String) {
    let report = Doctor.diagnose(dir.appendingPathComponent(file),
                                 password: nil, control: ExtractControl()) { _, _ in }
    check("doctor survives \(name) (\(report.healthy ? "healthy" : "damaged"))",
          !report.lines.isEmpty)
}
doctorNoCrash("truncated zip", "truncated.zip")
doctorNoCrash("bogus zip", "bogus.zip")
doctorNoCrash("evil zip64", "evil64.zip")
doctorNoCrash("duplicate names", "duplicates.zip")
doctorNoCrash("random bytes", "random.bin")
doctorNoCrash("empty file", "empty.bin")
doctorNoCrash("damaged zip", "damaged.zip")
doctorNoCrash("truncated bz2", "truncated.bz2")
doctorNoCrash("valid tar.gz", "test.tar.gz")
doctorNoCrash("valid tar.bz2", "test.tar.bz2")
doctorNoCrash("deb", "pkg.deb")
do {
    let report = Doctor.diagnose(dir.appendingPathComponent("plain.zip"),
                                 password: nil, control: ExtractControl()) { _, _ in }
    check("doctor healthy zip", report.healthy)
} 

do {
    let dest = work.appendingPathComponent("bz2-out")
    let count = try ArchiveEngine.extract(
        dir.appendingPathComponent("single.bz2"), selected: nil, into: dest,
        password: nil, control: ExtractControl()) { _, _ in }
    let files = try FileManager.default.contentsOfDirectory(atPath: dest.path)
    // Payload contains bytes 0-255 (invalid UTF-8), so compare as Data.
    let content = files.first.flatMap {
        try? Data(contentsOf: dest.appendingPathComponent($0))
    } ?? Data()
    check("bz2 extract", count == 1
        && content.starts(with: Data("bzip2 hello haveit".utf8)))
} catch { check("bz2 (\(error))", false) }

do {
    let dest = work.appendingPathComponent("tarbz2-out")
    _ = try ArchiveEngine.extract(
        dir.appendingPathComponent("test.tar.bz2"), selected: nil, into: dest,
        password: nil, control: ExtractControl()) { _, _ in }
    check("tar.bz2 content", read(dest.appendingPathComponent("b.txt"))
        .hasPrefix("tar bz2 hello"))
} catch { check("tar.bz2 (\(error))", false) }

do {
    let listed = try ArchiveEngine.list(dir.appendingPathComponent("lib.a"),
                                        password: nil)
    check("ar list", listed.entries.count == 2)
    let dest = work.appendingPathComponent("ar-out")
    _ = try ArchiveEngine.extract(dir.appendingPathComponent("lib.a"),
                                  selected: nil, into: dest, password: nil,
                                  control: ExtractControl()) { _, _ in }
    check("ar content", read(dest.appendingPathComponent("one.txt")) == "ar one\n")
} catch { check("ar (\(error))", false) }

do {
    let dest = work.appendingPathComponent("deb-out")
    _ = try ArchiveEngine.extract(dir.appendingPathComponent("pkg.deb"),
                                  selected: nil, into: dest, password: nil,
                                  control: ExtractControl()) { _, _ in }
    check("deb content", read(dest.appendingPathComponent("usr/share/doc/hello.txt"))
        .hasPrefix("deb hello"))
    let dest2 = work.appendingPathComponent("deb-bz2-out")
    _ = try ArchiveEngine.extract(dir.appendingPathComponent("pkg-bz2.deb"),
                                  selected: nil, into: dest2, password: nil,
                                  control: ExtractControl()) { _, _ in }
    check("deb bz2 payload", read(dest2.appendingPathComponent("opt/app.txt"))
        .hasPrefix("deb bz2 hello"))
} catch { check("deb (\(error))", false) }

do {
    let dest = work.appendingPathComponent("aes-out")
    _ = try ZipEngine.extract(dir.appendingPathComponent("aes.zip"),
                              selected: nil, into: dest, password: "hunter2",
                              control: ExtractControl()) { _, _ in }
    check("aes-zip content", read(dest.appendingPathComponent("aes.txt"))
        .hasPrefix("aes secret haveit"))
    do {
        _ = try ZipEngine.extract(dir.appendingPathComponent("aes.zip"),
                                  selected: nil,
                                  into: work.appendingPathComponent("aes-bad"),
                                  password: "wrong",
                                  control: ExtractControl()) { _, _ in }
        check("aes-zip wrong password rejected", false)
    } catch ArchiveError.wrongPassword {
        check("aes-zip wrong password rejected", true)
    }
} catch { check("aes-zip (\(error))", false) }

// Pack ZIP with ZipCrypto password round-trip
do {
    let src = work.appendingPathComponent("pack-pw.txt")
    try Data(String(repeating: "locked pack\n", count: 200).utf8).write(to: src)
    let outputs = try PackEngine.pack(
        picked: [src], name: "locked", format: .zip, password: "hunter2",
        splitSize: nil, into: work, control: ExtractControl()) { _, _ in }
    let dest = work.appendingPathComponent("pack-pw-out")
    _ = try ZipEngine.extract(outputs[0], selected: nil, into: dest,
                              password: "hunter2", control: ExtractControl()) { _, _ in }
    check("pack zip password round-trip",
          read(dest.appendingPathComponent("pack-pw.txt")).hasPrefix("locked pack"))
} catch { check("pack zip password (\(error))", false) }

// Join split parts
do {
    let original = Data((0..<5000).map { UInt8($0 % 251) })
    let part1 = work.appendingPathComponent("joined.bin.001")
    let part2 = work.appendingPathComponent("joined.bin.002")
    try original.prefix(3000).write(to: part1)
    try original.suffix(2000).write(to: part2)
    let joined = try JoinParts.join(parts: [part2, part1], into: work,
                                    control: ExtractControl()) { _, _ in }
    check("join parts", (try? Data(contentsOf: joined)) == original)
} catch { check("join (\(error))", false) }

// Checksum known vector: sha256("abc")
do {
    let file = work.appendingPathComponent("abc.txt")
    try Data("abc".utf8).write(to: file)
    let result = try Checksum.hashes(of: file, control: ExtractControl())
    check("checksum sha256", result.sha256
        == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    check("checksum md5", result.md5 == "900150983cd24fb0d6963f7d28e17f72")
} catch { check("checksum (\(error))", false) }

// Convert ZIP -> TAR.GZ -> extract
do {
    let converted = try ConvertArchive.convert(
        dir.appendingPathComponent("plain.zip"), to: .tarGzip, password: nil,
        into: work, control: ExtractControl()) { _, _ in }
    let dest = work.appendingPathComponent("convert-out")
    _ = try ArchiveEngine.extract(converted, selected: nil, into: dest,
                                  password: nil, control: ExtractControl()) { _, _ in }
    check("convert zip->tar.gz", read(dest.appendingPathComponent("hello.txt"))
        .hasPrefix("hello haveit"))
} catch { check("convert (\(error))", false) }

// Batch extract two archives
do {
    let parent = work.appendingPathComponent("batch-out")
    try FileManager.default.createDirectory(at: parent,
                                            withIntermediateDirectories: true)
    let result = BatchExtract.run(
        archives: [dir.appendingPathComponent("plain.zip"),
                   dir.appendingPathComponent("test.tar.gz")],
        into: parent, control: ExtractControl()) { _, _ in }
    check("batch extract", result.extracted == 2 && result.failed == 0)
} catch { check("batch (\(error))", false) }


// --- v0.4 error-class regressions ---
func doctorHealthy(_ file: String) -> Bool {
    Doctor.diagnose(dir.appendingPathComponent(file), password: nil,
                    control: ExtractControl()) { _, _ in }.healthy
}
check("doctor random not healthy", !doctorHealthy("random.bin"))
check("doctor empty not healthy", !doctorHealthy("empty.bin"))
check("doctor truncated not healthy", !doctorHealthy("truncated.zip"))
check("doctor crcbad not healthy", !doctorHealthy("crcbad.zip"))
do {
    let dest = work.appendingPathComponent("zip64eocd-out")
    _ = try ArchiveEngine.extract(dir.appendingPathComponent("zip64eocd.zip"),
        selected: nil, into: dest, password: nil, control: ExtractControl()) { _, _ in }
    check("zip64 eocd extract", read(dest.appendingPathComponent("hello.txt")).hasPrefix("hello haveit"))
} catch { check("zip64 eocd (\(error))", false) }
do {
    let dest = work.appendingPathComponent("encdd-out")
    _ = try ArchiveEngine.extract(dir.appendingPathComponent("enc-descriptor.zip"),
        selected: nil, into: dest, password: "hunter2", control: ExtractControl()) { _, _ in }
    check("zipcrypto descriptor password", read(dest.appendingPathComponent("dd.txt")).hasPrefix("descriptor secret"))
} catch { check("zipcrypto descriptor (\(error))", false) }
do {
    _ = try ArchiveEngine.list(dir.appendingPathComponent("encrypted.zip"), password: "wrong")
    check("list wrong password rejected", false)
} catch ArchiveError.wrongPassword { check("list wrong password rejected", true)
} catch { check("list wrong password rejected (\(error))", false) }
do {
    let listed = try ArchiveEngine.list(dir.appendingPathComponent("encrypted.zip"), password: "hunter2")
    check("list right password ok", listed.entries.count == 1)
} catch { check("list right password (\(error))", false) }
do {
    _ = try ArchiveEngine.extract(dir.appendingPathComponent("encrypted.zip"),
        selected: nil, into: work.appendingPathComponent("enc-nopw"),
        password: nil, control: ExtractControl()) { _, _ in }
    check("encrypted no password prompts", false)
} catch ArchiveError.encrypted { check("encrypted no password prompts", true)
} catch { check("encrypted no password (\(error))", false) }
do {
    let dest = work.appendingPathComponent("slip-out")
    _ = try ArchiveEngine.extract(dir.appendingPathComponent("slip.zip"),
        selected: nil, into: dest, password: nil, control: ExtractControl()) { _, _ in }
    check("zip-slip contained", !FileManager.default.fileExists(
        atPath: work.appendingPathComponent("evil.txt").path)
        && read(dest.appendingPathComponent("good.txt")) == "good")
} catch { check("zip-slip (\(error))", false) }
do {
    let dest = work.appendingPathComponent("macosx-out")
    let count = try ArchiveEngine.extract(dir.appendingPathComponent("macosx.zip"),
        selected: nil, into: dest, password: nil, control: ExtractControl()) { _, _ in }
    check("macosx metadata skipped", count == 1
        && read(dest.appendingPathComponent("hello.txt")) == "hello haveit")
} catch { check("macosx (\(error))", false) }
do {
    let dest = work.appendingPathComponent("tar-out2")
    _ = try ArchiveEngine.extract(dir.appendingPathComponent("plain.tar"),
        selected: nil, into: dest, password: nil, control: ExtractControl()) { _, _ in }
    check("plain tar", read(dest.appendingPathComponent("p.txt")).hasPrefix("plain tar"))
    let dest2 = work.appendingPathComponent("gz-out")
    _ = try ArchiveEngine.extract(dir.appendingPathComponent("single.txt.gz"),
        selected: nil, into: dest2, password: nil, control: ExtractControl()) { _, _ in }
    let files = try FileManager.default.contentsOfDirectory(atPath: dest2.path)
    check("single gz", files.count == 1
        && read(dest2.appendingPathComponent(files[0])).hasPrefix("gz hello"))
} catch { check("tar/gz (\(error))", false) }
for f in ["fake.cab", "fake.zst"] {
    do { _ = try ArchiveEngine.list(dir.appendingPathComponent(f), password: nil)
         check("unsupported \(f)", false)
    } catch ArchiveError.unsupported { check("unsupported \(f)", true)
    } catch { check("unsupported \(f) (\(error))", false) }
}
do {
    let src = work.appendingPathComponent("pack-tgz.txt")
    try Data(String(repeating: "tgz pack\n", count: 300).utf8).write(to: src)
    let outputs = try PackEngine.pack(picked: [src], name: "tgzpack", format: .tarGzip,
        password: nil, splitSize: nil, into: work, control: ExtractControl()) { _, _ in }
    let dest = work.appendingPathComponent("pack-tgz-out")
    _ = try ArchiveEngine.extract(outputs[0], selected: nil, into: dest,
        password: nil, control: ExtractControl()) { _, _ in }
    check("pack tar.gz round-trip", read(dest.appendingPathComponent("pack-tgz.txt")).hasPrefix("tgz pack"))
    // split -> join integration
    let parts = try PackEngine.pack(picked: [src], name: "splitpack", format: .zip,
        password: nil, splitSize: 64, into: work, control: ExtractControl()) { _, _ in }
    check("pack split parts", parts.count >= 2)
    let joined = try JoinParts.join(parts: parts, into: work, control: ExtractControl()) { _, _ in }
    let dest2 = work.appendingPathComponent("split-join-out")
    _ = try ArchiveEngine.extract(joined, selected: nil, into: dest2,
        password: nil, control: ExtractControl()) { _, _ in }
    check("split join extract", read(dest2.appendingPathComponent("pack-tgz.txt")).hasPrefix("tgz pack"))
} catch { check("pack tgz/split (\(error))", false) }
do {
    let p1 = work.appendingPathComponent("gap.bin.001")
    let p3 = work.appendingPathComponent("gap.bin.003")
    try Data("aaa".utf8).write(to: p1); try Data("ccc".utf8).write(to: p3)
    _ = try JoinParts.join(parts: [p1, p3], into: work, control: ExtractControl()) { _, _ in }
    check("join gap rejected", false)
} catch { check("join gap rejected", true) }
do {
    let empty = work.appendingPathComponent("empty-hash.txt")
    try Data().write(to: empty)
    let r = try Checksum.hashes(of: empty, control: ExtractControl())
    check("checksum empty", r.sha256 == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
} catch { check("checksum empty (\(error))", false) }
do {
    let dest = work.appendingPathComponent("selected-out")
    let count = try ArchiveEngine.extract(dir.appendingPathComponent("plain.zip"),
        selected: ["hello.txt"], into: dest, password: nil, control: ExtractControl()) { _, _ in }
    check("selected extract", count == 1
        && !FileManager.default.fileExists(atPath: dest.appendingPathComponent("big.bin").path))
    let control = ExtractControl(); control.cancel()
    do { _ = try ArchiveEngine.extract(dir.appendingPathComponent("plain.zip"),
            selected: nil, into: work.appendingPathComponent("cancel-out"),
            password: nil, control: control) { _, _ in }
         check("cancel extract", false)
    } catch ArchiveError.cancelled { check("cancel extract", true) }
} catch { check("selected/cancel (\(error))", false) }
do {
    let parent = work.appendingPathComponent("batch-mixed")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let result = BatchExtract.run(archives: [dir.appendingPathComponent("plain.zip"),
        dir.appendingPathComponent("random.bin")], into: parent,
        control: ExtractControl()) { _, _ in }
    check("batch mixed counts", result.extracted == 1 && result.failed == 1)
} catch { check("batch mixed (\(error))", false) }
do {
    let converted = try ConvertArchive.convert(dir.appendingPathComponent("test.tar.gz"),
        to: .zip, password: nil, into: work, control: ExtractControl()) { _, _ in }
    let dest = work.appendingPathComponent("convert-zip-out")
    _ = try ArchiveEngine.extract(converted, selected: nil, into: dest,
        password: nil, control: ExtractControl()) { _, _ in }
    check("convert tar.gz->zip", read(dest.appendingPathComponent("a.txt")).hasPrefix("tar hello"))
} catch { check("convert zip (\(error))", false) }


// v0.5: large ZIP64 entries stream with per-chunk progress; CRC vector.
do {
    check("crc32 known vector",
          CRC32.checksum(data: Data("123456789".utf8)) == 0xCBF43926)
    let dest = work.appendingPathComponent("bigzip64-out")
    var progressCalls = 0
    var lastFraction = 0.0
    let count = try ArchiveEngine.extract(
        dir.appendingPathComponent("bigzip64.zip"), selected: nil, into: dest,
        password: nil, control: ExtractControl()) { fraction, _ in
            progressCalls += 1
            if let fraction { lastFraction = fraction }
        }
    check("big zip64 count", count == 2)
    check("big zip64 stored size",
          ArchiveEngine.fileSize(dest.appendingPathComponent("big-stored.bin")) == 12 * 1024 * 1024)
    check("big zip64 deflate size",
          ArchiveEngine.fileSize(dest.appendingPathComponent("big-deflate.bin")) == 12 * 1024 * 1024)
    check("big zip64 per-chunk progress", progressCalls > 10 && lastFraction == 1)
} catch { check("big zip64 (\(error))", false) }

print(failures == 0 ? "ALL SELF-TESTS PASSED" : "\(failures) SELF-TEST(S) FAILED")
exit(failures == 0 ? 0 : 1)
