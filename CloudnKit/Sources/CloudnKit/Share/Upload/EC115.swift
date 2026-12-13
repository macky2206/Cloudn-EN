// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// The ec115 encryption layer of 115's upload init API (uplb.115.com/4.0/initupload.php).
/// Ported from SheltonZhu/115driver's pkg/crypto/ec115/cipher.go (MIT licensed, compatible with AGPL).
///
/// The original generates a random P-224 key pair each time and does ECDH with the server's fixed public key; of the shared secret S (28 bytes),
/// the first 16 bytes are the AES key and the last 16 the IV. The server accepts any client public key, so a fixed pair was generated offline
/// (scratchpad/p224.py); only the client public key and the precomputed key / IV are embedded, so no elliptic-curve math is needed at runtime.
/// This layer is only obfuscation: the request itself goes over HTTPS.
enum EC115 {
    /// Client public key: [0x1D, Y parity 0x02/0x03] + X (28 bytes big-endian)
    static let pubKey: [UInt8] = [
        0x1d, 0x02, 0xc9, 0x95, 0x09, 0x92, 0xc1, 0x1a, 0x00, 0x58, 0xdf, 0x0d, 0x50, 0x18, 0xcd,
        0xf4, 0x98, 0x44, 0xbf, 0x58, 0x36, 0x0c, 0x12, 0x61, 0x6f, 0xd7, 0x9b, 0x9a, 0x94, 0x14
    ]
    /// Shared secret S[0..<16]
    static let aesKey: [UInt8] = [
        0x78, 0xa2, 0x1b, 0xbc, 0xdb, 0xd7, 0x00, 0x03, 0x42, 0x90, 0x7f, 0x57, 0x7d, 0xb5, 0xae, 0x4b
    ]
    /// Shared secret S[12..<28] (overlaps key by 4 bytes; that's how the original takes it)
    static let aesIV: [UInt8] = [
        0x7d, 0xb5, 0xae, 0x4b, 0xf6, 0x04, 0x01, 0xae, 0xba, 0x29, 0x71, 0x1c, 0xeb, 0x39, 0x26, 0x97
    ]
    static let crcSalt = "^j>WD3Kr?J2gLFjD4W2y@"
    /// Decompression cap: the original fixes 0x2000; relaxed here, only guarding against abnormal data exhausting memory
    static let maxPlainSize = 1 << 22

    /// Encrypt the request body: AES-128-CBC + PKCS#7 (the "XOR then ECB" loop in Go is CBC)
    static func encrypt(_ plain: [UInt8]) -> [UInt8] {
        guard let aes = AES(key: aesKey) else { return [] }
        return aes.encrypt(plain, mode: .cbc(iv: aesIV))
    }

    /// Decrypt the response: truncate to a multiple of 16 → CBC-decrypt block by block (no unpadding) → first 2 bytes little-endian are the compressed length → raw LZ4 block decompression
    static func decrypt(_ cipher: [UInt8]) -> [UInt8]? {
        let usable = cipher.count - cipher.count % 16
        guard usable >= 16, let aes = AES(key: aesKey) else { return nil }
        var plain = [UInt8]()
        plain.reserveCapacity(usable)
        var prev = aesIV
        var i = 0
        while i < usable {
            let block = Array(cipher[i..<(i + 16)])
            var dec = aes.decryptBlock(block)
            for j in 0..<16 { dec[j] ^= prev[j] }
            plain.append(contentsOf: dec)
            prev = block
            i += 16
        }
        let low = Int(plain[0])
        let high = Int(plain[1]) << 8
        let length = low | high
        guard length <= plain.count - 2 else { return nil }
        return LZ4Block.decompress(Array(plain[2..<(2 + length)]), maxOutput: maxPlainSize)
    }

    /// k_ec parameter: 48 bytes → standard Base64. t is a millisecond timestamp (truncated to UInt32)
    static func encodeToken(timestamp: Int64) -> String {
        let r1 = UInt8.random(in: 0...255)
        let r2 = UInt8.random(in: 0...255)
        return Data(tokenBytes(timestamp: timestamp, r1: r1, r2: r2)).base64EncodedString()
    }

    /// First 15 bytes of the public key ^ r1 ‖ r1, 0x73^r1 ‖ r1×3 ‖ timestamp (big-endian reversed) ^ r1 ‖ last 15 bytes of the public key ^ r2 ‖ r2, 0x01^r2 ‖ r2×3 ‖ CRC32 (little-endian)
    static func tokenBytes(timestamp: Int64, r1: UInt8, r2: UInt8) -> [UInt8] {
        let ts = UInt32(truncatingIfNeeded: timestamp)
        // Big-endian: time[0] is the most significant byte
        let time: [UInt8] = [UInt8(truncatingIfNeeded: ts >> 24), UInt8(truncatingIfNeeded: ts >> 16),
                             UInt8(truncatingIfNeeded: ts >> 8), UInt8(truncatingIfNeeded: ts)]
        var tmp = [UInt8]()
        tmp.reserveCapacity(48)
        for i in 0..<15 { tmp.append(pubKey[i] ^ r1) }
        tmp.append(r1)
        tmp.append(0x73 ^ r1)
        for _ in 0..<3 { tmp.append(r1) }
        for i in 0..<4 { tmp.append(r1 ^ time[3 - i]) }
        for i in 15..<pubKey.count { tmp.append(pubKey[i] ^ r2) }
        tmp.append(r2)
        tmp.append(0x01 ^ r2)
        for _ in 0..<3 { tmp.append(r2) }
        var salted: [UInt8] = Array(crcSalt.utf8)
        salted.append(contentsOf: tmp)
        let crc = Crypto.crc32(salted)
        for i in 0..<4 { tmp.append(UInt8(truncatingIfNeeded: crc >> (8 * UInt32(i)))) }
        return tmp
    }
}

/// Raw LZ4 block (block format, no frame header) decoder. Pure Swift; Linux tests and iOS share the same code.
enum LZ4Block {
    /// Returns nil on malformed data, out-of-bounds access or exceeding maxOutput
    static func decompress(_ src: [UInt8], maxOutput: Int = 1 << 22) -> [UInt8]? {
        var out = [UInt8]()
        out.reserveCapacity(min(maxOutput, max(64, src.count * 4)))
        let n = src.count
        var i = 0
        while i < n {
            let token = Int(src[i])
            i += 1
            // Literal length: high 4 bits; when 15, add following bytes until one isn't 255
            var literal = token >> 4
            if literal == 15 {
                while true {
                    guard i < n else { return nil }
                    let b = Int(src[i])
                    i += 1
                    literal += b
                    if b != 255 { break }
                }
            }
            guard literal <= n - i, out.count + literal <= maxOutput else { return nil }
            out.append(contentsOf: src[i..<(i + literal)])
            i += literal
            // The last sequence has only literals
            if i >= n { break }
            guard i + 1 < n else { return nil }
            let offset = Int(src[i]) | (Int(src[i + 1]) << 8)
            i += 2
            guard offset > 0, offset <= out.count else { return nil }
            // Match length: low 4 bits + 4; when 15, keep reading the same way
            var match = token & 0x0f
            if match == 15 {
                while true {
                    guard i < n else { return nil }
                    let b = Int(src[i])
                    i += 1
                    match += b
                    if b != 255 { break }
                }
            }
            match += 4
            guard out.count + match <= maxOutput else { return nil }
            // Overlap allowed (when offset < match, copy byte by byte to produce the repeated run)
            var from = out.count - offset
            for _ in 0..<match {
                out.append(out[from])
                from += 1
            }
        }
        return out
    }
}
