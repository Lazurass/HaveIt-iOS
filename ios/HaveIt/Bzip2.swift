import Foundation

// BZIP2 / TAR.BZ2 — pure Swift decoder (no system framework exposes
// bzip2 on iOS, and PLzmaSDK does not cover it). Streaming block decode:
// one block (max 900 KB) in memory at a time, output written chunked.
// Every malformed input throws ArchiveError.corrupt — never traps.
// Algorithm validated against Python bz2 fixtures in tools/selftest.

enum Bzip2Engine {
    private struct BitReader {
        let handle: FileHandle
        private var buffer: UInt64 = 0
        private var bitsInBuffer = 0
        private var exhausted = false

        init(handle: FileHandle) { self.handle = handle }

        mutating func get(_ count: Int) throws -> UInt32 {
            while bitsInBuffer < count {
                if exhausted { throw ArchiveError.corrupt("truncated bzip2 stream") }
                let chunk = handle.readData(ofLength: 1)
                if chunk.isEmpty {
                    exhausted = true
                    throw ArchiveError.corrupt("truncated bzip2 stream")
                }
                buffer = (buffer << 8) | UInt64(chunk[chunk.startIndex])
                bitsInBuffer += 8
            }
            bitsInBuffer -= count
            if count == 0 { return 0 }
            return UInt32((buffer >> bitsInBuffer) & ((UInt64(1) << count) - 1))
        }
        mutating func bit() throws -> UInt32 { try get(1) }
    }

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i) << 24
        for _ in 0..<8 {
            c = (c & 0x8000_0000) != 0 ? ((c << 1) ^ 0x04C1_1DB7) : (c << 1)
        }
        return c
    }

    private static func crcUpdate(_ crc: UInt32, _ data: [UInt8]) -> UInt32 {
        var c = crc
        for byte in data {
            c = (c << 8) ^ crcTable[Int(((c >> 24) ^ UInt32(byte)) & 0xFF)]
        }
        return c
    }

    /// Decompress a .bz2 file to target. Returns bytes written.
    @discardableResult
    static func decompress(_ archive: URL, to target: URL,
                           control: ExtractControl) throws -> Int64 {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        let header = handle.readData(ofLength: 4)
        guard header.count == 4,
              header[header.startIndex] == 0x42, // B
              header[header.startIndex + 1] == 0x5A, // Z
              header[header.startIndex + 2] == 0x68 // h
        else { throw ArchiveError.corrupt("not a bzip2 file") }
        let block100k = Int(header[header.startIndex + 3]) - 48
        guard (1...9).contains(block100k) else {
            throw ArchiveError.corrupt("bad bzip2 block size")
        }
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: target.path, contents: Data())
        let out = try FileHandle(forWritingTo: target)
        defer { try? out.close() }

        var bits = BitReader(handle: handle)
        var combinedCRC: UInt32 = 0
        var written: Int64 = 0
        while true {
            try control.check()
            let magicHigh = try bits.get(24)
            let magicLow = try bits.get(24)
            let magic = (UInt64(magicHigh) << 24) | UInt64(magicLow)
            if magic == 0x1772_4538_5090 { // end-of-stream
                let storedCombined = try bits.get(16) << 16 | bits.get(16)
                guard storedCombined == combinedCRC else {
                    throw ArchiveError.corrupt("bzip2 combined CRC mismatch")
                }
                break
            }
            guard magic == 0x3141_5926_5359 else {
                throw ArchiveError.corrupt("bad bzip2 block magic")
            }
            let blockCRC = try bits.get(16) << 16 | bits.get(16)
            let randomised = try bits.bit()
            guard randomised == 0 else {
                throw ArchiveError.unsupported("Randomised bzip2 blocks aren't supported.")
            }
            let origPtr = Int(try bits.get(24))
            var inUse: [UInt8] = []
            var used16: [Bool] = []
            for _ in 0..<16 { used16.append(try bits.bit() != 0) }
            for i in 0..<16 where used16[i] {
                for j in 0..<16 where try bits.bit() != 0 {
                    inUse.append(UInt8(i * 16 + j))
                }
            }
            guard !inUse.isEmpty else {
                throw ArchiveError.corrupt("bzip2 block has no symbols")
            }
            let alphaSize = inUse.count + 2
            let nGroups = Int(try bits.get(3))
            guard (2...6).contains(nGroups) else {
                throw ArchiveError.corrupt("bad bzip2 group count")
            }
            let nSelectors = Int(try bits.get(15))
            guard nSelectors >= 1, nSelectors <= 32767 else {
                throw ArchiveError.corrupt("bad bzip2 selector count")
            }
            var selectors: [Int] = []
            var selectorMTF = Array(0..<nGroups)
            for _ in 0..<nSelectors {
                var j = 0
                while try bits.bit() != 0 {
                    j += 1
                    guard j < nGroups else {
                        throw ArchiveError.corrupt("bad bzip2 selector")
                    }
                }
                let value = selectorMTF.remove(at: j)
                selectorMTF.insert(value, at: 0)
                selectors.append(value)
            }
            // Huffman tables: canonical codes, decode via (length, code) map.
            struct Table { var minLen: Int; var maxLen: Int; var decode: [Int: Int] }
            var tables: [Table] = []
            for _ in 0..<nGroups {
                var lengths: [Int] = []
                var current = Int(try bits.get(5))
                for _ in 0..<alphaSize {
                    while try bits.bit() != 0 {
                        current += try bits.bit() != 0 ? -1 : 1
                        guard (1...20).contains(current) else {
                            throw ArchiveError.corrupt("bad bzip2 Huffman length")
                        }
                    }
                    lengths.append(current)
                }
                let maxLen = lengths.max() ?? 0
                let minLen = lengths.min() ?? 0
                var blCount = [Int](repeating: 0, count: maxLen + 2)
                for length in lengths { blCount[length] += 1 }
                var nextCode = [Int](repeating: 0, count: maxLen + 2)
                var code = 0
                if maxLen >= 1 {
                    for b in 1...maxLen {
                        code = (code + blCount[b - 1]) << 1
                        nextCode[b] = code
                    }
                }
                var decode: [Int: Int] = [:]
                for (symbol, length) in lengths.enumerated() {
                    decode[(length << 21) | nextCode[length]] = symbol
                    nextCode[length] += 1
                }
                tables.append(Table(minLen: minLen, maxLen: maxLen, decode: decode))
            }
            // Decode symbols: MTF + RLE2 (RUNA/RUNB).
            let eob = inUse.count + 1
            let blockLimit = block100k * 100_000
            var mtf = inUse
            var block: [UInt8] = []
            block.reserveCapacity(min(blockLimit, 900_000))
            var run = 0
            var runPower = 1
            var symbolCount = 0
            var selectorIndex = 0
            var table = tables[0]
            func flushRun() {
                if run > 0 {
                    block.append(contentsOf: [UInt8](repeating: mtf[0], count: run))
                    run = 0
                    runPower = 1
                }
            }
            while true {
                if symbolCount % 50 == 0 {
                    guard selectorIndex < selectors.count else {
                        throw ArchiveError.corrupt("bzip2 selectors exhausted")
                    }
                    table = tables[selectors[selectorIndex]]
                    selectorIndex += 1
                }
                var code = Int(try bits.get(table.minLen))
                var length = table.minLen
                while table.decode[(length << 21) | code] == nil {
                    guard length < table.maxLen else {
                        throw ArchiveError.corrupt("bad bzip2 Huffman code")
                    }
                    code = (code << 1) | Int(try bits.bit())
                    length += 1
                }
                let symbol = table.decode[(length << 21) | code] ?? -1
                symbolCount += 1
                if symbol == eob {
                    flushRun()
                    break
                } else if symbol == 0 { // RUNA
                    run += runPower
                    runPower *= 2
                } else if symbol == 1 { // RUNB
                    run += 2 * runPower
                    runPower *= 2
                } else {
                    flushRun()
                    let index = symbol - 1
                    guard index >= 0, index < mtf.count else {
                        throw ArchiveError.corrupt("bad bzip2 MTF index")
                    }
                    let ch = mtf.remove(at: index)
                    mtf.insert(ch, at: 0)
                    block.append(ch)
                }
                guard block.count + run <= blockLimit else {
                    throw ArchiveError.corrupt("bzip2 block expands past declared size")
                }
                if symbolCount % 8192 == 0 { try control.check() }
            }
            // Inverse BWT.
            guard block.isEmpty || origPtr < block.count else {
                throw ArchiveError.corrupt("bad bzip2 origin pointer")
            }
            var counts = [Int](repeating: 0, count: 256)
            for byte in block { counts[Int(byte)] += 1 }
            var starts = [Int](repeating: 0, count: 256)
            var sum = 0
            for i in 0..<256 { starts[i] = sum; sum += counts[i] }
            var next = [Int](repeating: 0, count: block.count)
            var seen = [Int](repeating: 0, count: 256)
            for (i, byte) in block.enumerated() {
                next[starts[Int(byte)] + seen[Int(byte)]] = i
                seen[Int(byte)] += 1
            }
            var result: [UInt8] = []
            result.reserveCapacity(block.count)
            var index = origPtr
            for _ in 0..<block.count {
                index = next[index]
                result.append(block[index])
            }
            // RLE1: four identical bytes + count byte.
            var final: [UInt8] = []
            final.reserveCapacity(result.count)
            var i = 0
            while i < result.count {
                if i + 4 < result.count,
                   result[i] == result[i + 1], result[i] == result[i + 2],
                   result[i] == result[i + 3] {
                    final.append(contentsOf: [UInt8](
                        repeating: result[i], count: 4 + Int(result[i + 4])))
                    i += 5
                } else {
                    final.append(result[i])
                    i += 1
                }
            }
            let crc = crcUpdate(0xFFFF_FFFF, final) ^ 0xFFFF_FFFF
            guard crc == blockCRC else {
                let prefix = final.prefix(16).map { String(format: "%02x", $0) }.joined()
                throw ArchiveError.corrupt(
                    "bzip2 block CRC mismatch computed=\(String(crc, radix: 16)) stored=\(String(blockCRC, radix: 16)) len=\(final.count) prefix=\(prefix)")
            }
            combinedCRC = ((combinedCRC << 1) | (combinedCRC >> 31)) ^ blockCRC
            try out.write(contentsOf: Data(final))
            written += Int64(final.count)
        }
        return written
    }

    static func decompressToTemp(_ archive: URL, control: ExtractControl) throws -> URL {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("haveit-\(UUID().uuidString).tar")
        do {
            try decompress(archive, to: temp, control: control)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        return temp
    }

    static func extractSingle(_ archive: URL, into destination: URL,
                              control: ExtractControl,
                              progress: @escaping ArchiveEngine.Progress) throws -> Int {
        var name = archive.lastPathComponent
        if name.lowercased().hasSuffix(".bz2") { name = String(name.dropLast(4)) }
        if name.isEmpty { name = "extracted" }
        guard let target = ArchiveEngine.safeDestination(entryPath: name, in: destination) else {
            throw ArchiveError.corrupt("bad output filename")
        }
        progress(nil, "BZ2 · \(name)")
        try decompress(archive, to: target, control: control)
        progress(1, "Done")
        return 1
    }
}
