import Foundation

// Self-test-only stubs: Engine.swift routes RAR to RarEngine (UnrarKit)
// and 7z/XZ to SevenZipEngine (PLzmaSDK), but the CI self-test compiles
// only the pure-Swift engine files with swiftc (no SPM packages), so these
// stand-ins satisfy the references. The self-test never opens RAR/7z/XZ
// archives; the real engines ship in the app target.
enum RarEngine {
    static func list(_ archive: URL, password: String?) throws -> [ArchiveEntry] {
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
