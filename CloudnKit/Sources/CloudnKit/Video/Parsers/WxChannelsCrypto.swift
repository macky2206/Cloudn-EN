// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
// Based on Bob Jenkins' ISAAC64 (public domain) and the public WeChat Channels encryption scheme (WechatSphDecrypt: the first 128KB XORed with an ISAAC64 keystream).
import Foundation

/// Decryption of encrypted WeChat Channels videos.
///
/// In-client video files (with a `decodeKey`) only encrypt the first `limit` bytes (fixed at 131072 = 128KB):
/// randinit ISAAC64 with decodeKey (decimal UInt64) as seed[0] and the rest 0,
/// draw numbers from index 255 down to 0 as in standard ISAAC64, expand each UInt64 big-endian into 8 keystream bytes, and XOR with the file byte by byte.
/// XOR is symmetric: the same function encrypts and decrypts.
///
/// Note: share direct links obtained via Tencent Yuanbao + finder-preview (WxChannelsParser's source) are plaintext streams playable in a browser
/// and need no decryption; this is only a fallback for a decodeKey that may appear.
public enum WxChannelsCrypto {
    /// Length of the WeChat Channels encrypted region
    public static let defaultLimit = 131072

    /// Parse decodeKey (decimal string, may exceed Int64 range)
    public static func parseKey(_ text: String) -> UInt64? {
        UInt64(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// First count bytes of the keystream
    public static func keystream(key: UInt64, count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        var rng = WxChannelsISAAC64(seed: key)
        var out = [UInt8]()
        out.reserveCapacity(count + 8)
        while out.count < count {
            let v = rng.next()
            var shift: UInt64 = 56
            for _ in 0..<8 {
                out.append(UInt8(truncatingIfNeeded: v >> shift))
                if shift >= 8 { shift -= 8 }
            }
        }
        if out.count > count { out.removeLast(out.count - count) }
        return out
    }

    /// Decrypt in place: data is a slice of the file starting at offset (offset = 0 for the whole file); only bytes at file positions < limit are processed
    public static func decrypt(_ data: inout Data, key: UInt64, limit: Int = defaultLimit, offset: Int = 0) {
        guard !data.isEmpty, limit > 0, offset >= 0, offset < limit else { return }
        let end = min(limit, offset + data.count)
        let stream = keystream(key: key, count: end)
        let n = end - offset
        data.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in
            for i in 0..<n {
                buf[i] = buf[i] ^ stream[offset + i]
            }
        }
    }

    /// Convenience version taking decodeKey as a string; if key isn't a valid decimal UInt64, data is left alone and false is returned
    @discardableResult
    public static func decrypt(_ data: inout Data, key: String, limit: Int = defaultLimit, offset: Int = 0) -> Bool {
        guard let k = parseKey(key) else { return false }
        decrypt(&data, key: k, limit: limit, offset: offset)
        return true
    }
}

/// Standard ISAAC64 (RANDSIZL = 8), with only randrsl[0] set to the seed
struct WxChannelsISAAC64 {
    private var rsl = [UInt64](repeating: 0, count: 256)
    private var mm = [UInt64](repeating: 0, count: 256)
    private var aa: UInt64 = 0
    private var bb: UInt64 = 0
    private var cc: UInt64 = 0
    private var cnt = 255

    init(seed: UInt64) {
        rsl[0] = seed
        var v = [UInt64](repeating: 0x9e37_79b9_7f4a_7c13, count: 8)
        for _ in 0..<4 { Self.mix(&v) }
        for pass in 0..<2 {
            for i in stride(from: 0, to: 256, by: 8) {
                for j in 0..<8 {
                    let src: UInt64 = pass == 0 ? rsl[i + j] : mm[i + j]
                    v[j] = v[j] &+ src
                }
                Self.mix(&v)
                for j in 0..<8 { mm[i + j] = v[j] }
            }
        }
        isaac()
        cnt = 255
    }

    /// Consume rsl[255] … rsl[0] in reverse, generating a new round when used up
    mutating func next() -> UInt64 {
        let r = rsl[cnt]
        if cnt == 0 {
            isaac()
            cnt = 255
        } else {
            cnt -= 1
        }
        return r
    }

    private mutating func isaac() {
        cc = cc &+ 1
        bb = bb &+ cc
        for i in 0..<256 {
            var a = aa
            switch i & 3 {
            case 0: a = ~(a ^ (a << 21))
            case 1: a = a ^ (a >> 5)
            case 2: a = a ^ (a << 12)
            default: a = a ^ (a >> 33)
            }
            a = a &+ mm[(i + 128) & 255]
            aa = a
            let x = mm[i]
            let y = mm[Int((x >> 3) & 255)] &+ a &+ bb
            mm[i] = y
            bb = mm[Int((y >> 11) & 255)] &+ x
            rsl[i] = bb
        }
    }

    private static func mix(_ v: inout [UInt64]) {
        var a = v[0], b = v[1], c = v[2], d = v[3]
        var e = v[4], f = v[5], g = v[6], h = v[7]
        a = a &- e; f ^= h >> 9; h = h &+ a
        b = b &- f; g ^= a << 9; a = a &+ b
        c = c &- g; h ^= b >> 23; b = b &+ c
        d = d &- h; a ^= c << 15; c = c &+ d
        e = e &- a; b ^= d >> 14; d = d &+ e
        f = f &- b; c ^= e << 20; e = e &+ f
        g = g &- c; d ^= f >> 17; f = f &+ g
        h = h &- d; e ^= g << 14; g = g &+ h
        v = [a, b, c, d, e, f, g, h]
    }
}
