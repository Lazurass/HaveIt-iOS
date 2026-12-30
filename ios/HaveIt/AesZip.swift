import CommonCrypto
import Foundation

// WinZip AES-encrypted ZIP entries (compression method 99, extra field
// 0x9901): PBKDF2-HMAC-SHA1 (1000 iterations) derives encryption key +
// MAC key + 2-byte password verifier; data is AES-CTR (little-endian
// counter starting at 1); trailing 10 bytes are HMAC-SHA1 of ciphertext.

enum AesZip {
    struct Keys {
        var encryption: [UInt8]
        var mac: [UInt8]
        var verifier: [UInt8]
    }

    static func saltLength(strength: Int) -> Int? {
        switch strength {
        case 1: return 8   // AES-128
        case 2: return 12  // AES-192
        case 3: return 16  // AES-256
        default: return nil
        }
    }
    static func keyLength(strength: Int) -> Int? {
        switch strength {
        case 1: return 16
        case 2: return 24
        case 3: return 32
        default: return nil
        }
    }

    static func deriveKeys(password: String, salt: [UInt8],
                           strength: Int) throws -> Keys {
        guard let keyLen = keyLength(strength: strength) else {
            throw ArchiveError.unsupported("Unknown AES strength \(strength).")
        }
        guard !password.isEmpty else { throw ArchiveError.encrypted }
        guard salt.count == saltLength(strength: strength) else {
            throw ArchiveError.corrupt("truncated AES salt")
        }
        let derivedLength = 2 * keyLen + 2
        var derived = [UInt8](repeating: 0, count: derivedLength)
        let passwordBytes = Array(password.utf8)
        let status: Int32 = passwordBytes.withUnsafeBufferPointer { passwordPtr in
            salt.withUnsafeBufferPointer { saltPtr in
                derived.withUnsafeMutableBufferPointer { derivedPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        UnsafeRawPointer(passwordPtr.baseAddress)?
                            .assumingMemoryBound(to: Int8.self),
                        passwordBytes.count,
                        saltPtr.baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        1000, derivedPtr.baseAddress, derivedLength)
                }
            }
        }
        guard status == kCCSuccess else {
            throw ArchiveError.corrupt("AES key derivation failed")
        }
        return Keys(encryption: Array(derived[0..<keyLen]),
                    mac: Array(derived[keyLen..<(2 * keyLen)]),
                    verifier: Array(derived[(2 * keyLen)...]))
    }

    /// Stateful AES-CTR decryptor + ciphertext HMAC accumulator.
    final class Decryptor {
        private let key: [UInt8]
        private var counter: [UInt8] = [1] + [UInt8](repeating: 0, count: 15)
        private var keystream: [UInt8] = []
        private var keystreamPos = 0
        private var hmacContext = CCHmacContext()
        private let macKey: [UInt8]
        private var cachedAuthCode: [UInt8]?

        init(keys: Keys) {
            key = keys.encryption
            macKey = keys.mac
            macKey.withUnsafeBufferPointer { ptr in
                CCHmacInit(&hmacContext, CCHmacAlgorithm(kCCHmacAlgSHA1),
                           ptr.baseAddress, macKey.count)
            }
        }

        private func nextKeystreamBlock() throws {
            var out = [UInt8](repeating: 0, count: 16)
            var moved = 0
            let status = key.withUnsafeBufferPointer { keyPtr in
                counter.withUnsafeBufferPointer { counterPtr in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode),
                            keyPtr.baseAddress, key.count, nil,
                            counterPtr.baseAddress, 16,
                            &out, out.count, &moved)
                }
            }
            guard status == kCCSuccess, moved == 16 else {
                throw ArchiveError.corrupt("AES decrypt failed")
            }
            keystream = out
            keystreamPos = 0
            // Little-endian counter increment.
            for i in 0..<16 {
                counter[i] &+= 1
                if counter[i] != 0 { break }
            }
        }

        func decrypt(_ data: Data) throws -> Data {
            // HMAC covers the ciphertext exactly as stored.
            data.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    CCHmacUpdate(&hmacContext, base, data.count)
                }
            }
            var out = Data()
            out.reserveCapacity(data.count)
            for byte in data {
                if keystreamPos >= keystream.count { try nextKeystreamBlock() }
                out.append(byte ^ keystream[keystreamPos])
                keystreamPos += 1
            }
            return out
        }

        /// First 10 bytes of HMAC-SHA1(ciphertext) — compare with stored auth.
        func authenticationCode() -> [UInt8] {
            // CCHmacFinal must run once; cache for repeat callers.
            if let cachedAuthCode { return cachedAuthCode }
            var mac = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
            CCHmacFinal(&hmacContext, &mac)
            let code = Array(mac.prefix(10))
            cachedAuthCode = code
            return code
        }
    }
}
