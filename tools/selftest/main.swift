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

print(failures == 0 ? "ALL SELF-TESTS PASSED" : "\(failures) SELF-TEST(S) FAILED")
exit(failures == 0 ? 0 : 1)
