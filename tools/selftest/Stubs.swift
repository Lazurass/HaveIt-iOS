import Foundation

// Self-test-only stubs: Engine.swift routes RAR to RarEngine (UnrarKit)
// and 7z/XZ to SevenZipEngine (PLzmaSDK), but the CI self-test compiles
// only the pure-Swift engine files with swiftc (no SPM packages), so these
// stand-ins satisfy the references. The self-test never opens RAR/7z/XZ
// archives; the real engines ship in the app target.
enum RarEngine {
    static func isMacMetadata(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        if components.contains("__MACOSX") { return true }
        return components.last?.hasPrefix("._") == true
    }

    static func list(_ archive: URL, password: String?) throws -> [ArchiveEntry] {
        throw ArchiveError.unsupported("RAR not available in self-test")
    }

    static func extractSingle(_ archive: URL, entry: ArchiveEntry,
                              password: String?) throws -> URL {
        throw ArchiveError.unsupported("RAR not available in self-test")
    }

    static func extract(_ archive: URL, selected: Set<String>?, into destination: URL,
                        password: String?, control: ExtractControl,
                        progress: @escaping ArchiveEngine.Progress) throws -> Int {
        throw ArchiveError.unsupported("RAR not available in self-test")
    }
}

enum SevenZipEngine {
    static func list(_ archive: URL, format: ArchiveFormat,
                     password: String?) throws -> [ArchiveEntry] {
        throw ArchiveError.unsupported("7Z/XZ not available in self-test")
    }

    static func extract(_ archive: URL, format: ArchiveFormat, selected: Set<String>?,
                        into destination: URL, password: String?,
                        control: ExtractControl,
                        progress: @escaping ArchiveEngine.Progress) throws -> Int {
        throw ArchiveError.unsupported("7Z/XZ not available in self-test")
    }
}

extension SevenZipEngine {
    static func test(_ archive: URL, format: ArchiveFormat, password: String?,
                     control: ExtractControl = ExtractControl(),
                     progress: @escaping ArchiveEngine.Progress = { _, _ in }) throws -> Bool {
        throw ArchiveError.unsupported("7Z/XZ not available in self-test")
    }

    static func decompressXz(_ archive: URL, to target: URL) throws {
        throw ArchiveError.unsupported("XZ not available in self-test")
    }

    static func pack7z(files: [(url: URL, archivePath: String)], to output: URL,
                       password: String?, splitSize: Int64?,
                       control: ExtractControl,
                       progress: @escaping ArchiveEngine.Progress) throws -> [URL] {
        throw ArchiveError.unsupported("7Z pack not available in self-test")
    }
}

// Doctor references AppDirs (Models.swift, SwiftUI) only for a documents
// path used in path-safety checks; stub it for the swiftc self-test.
enum AppDirs {
    static var documents: URL { FileManager.default.temporaryDirectory }
    static var inbox: URL { documents }
    static func importToInbox(_ url: URL) throws -> URL { url }
    static func preparePickedArchive(_ url: URL) throws -> URL { url }
}
