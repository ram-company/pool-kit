import CryptoKit
import Foundation

/// The key a team creates at platform.pool.day for one app. It ships inside the app and only lets PoolKit
/// report that the app runs on a device, so it is not a secret; still, no description, log or error
/// shows all of it.
@_spi(PoolCLI) public struct PublishableKey: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Why a text is not a key.
    public enum Problem: Error, Sendable, Hashable {
        case empty
        /// It does not start with a prefix PoolKit knows.
        case unknownPrefix
        /// The prefix is right, the rest is not.
        case malformed
    }

    /// A family of keys: its prefix and the shape of what follows. A new family is one more entry in `formats`.
    struct Format: Sendable {
        let prefix: String
        let bodyLength: Int
        let bodyCharacters: Set<Character>
        /// Whether the body's own check holds, for a format that carries one.
        var checks: @Sendable (Substring) -> Bool = { _ in true }
    }

    static let base62 = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

    static let formats = [
        // 32 base62 characters, then their CRC-32 in base62, six digits.
        Format(prefix: "pool_pk_", bodyLength: 38, bodyCharacters: Set(base62), checks: { body in
            String(body.suffix(6)) == base62Digits(crc32(Array(body.prefix(32).utf8)), width: 6)
        }),
        // The first keys: 24 random bytes in base64url without padding. They stay valid.
        Format(prefix: "pk_live_", bodyLength: 32, bodyCharacters: Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")),
    ]

    /// CRC-32 with zlib's polynomial.
    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }

    /// `value` in base62, most significant digit first, padded with `0` to `width`.
    static func base62Digits(_ value: UInt32, width: Int) -> String {
        var value = value
        var digits: [Character] = []
        repeat {
            digits.append(base62[Int(value % 62)])
            value /= 62
        } while value > 0
        return String(repeating: "0", count: max(0, width - digits.count)) + String(digits.reversed())
    }

    /// The whole key, for the request's `Authorization` header only.
    package let text: String
    private let prefix: String

    /// Reads `text`, around which whitespace and newlines are ignored.
    public init(_ text: String) throws(Problem) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw .empty }
        guard let format = Self.formats.first(where: { text.hasPrefix($0.prefix) }) else { throw .unknownPrefix }
        let body = text.dropFirst(format.prefix.count)
        guard body.count == format.bodyLength, body.allSatisfy(format.bodyCharacters.contains), format.checks(body) else { throw .malformed }
        self.text = text
        prefix = format.prefix
    }

    /// The prefix, an ellipsis and the last four characters: `pool_pk_…gZdL`.
    public var description: String {
        prefix + "…" + text.suffix(4)
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["key": description]) }

    /// The first 8 hex characters of the key's SHA-256: enough to notice that the key changed, never enough to rebuild it.
    package var fingerprint: String {
        SHA256.hash(data: Data(text.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// What a log may say about a text that is not a key: its length and whether a known prefix starts it, never its characters.
    package static func redacted(unparsed text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let known = formats.contains { text.hasPrefix($0.prefix) }
        return "\(text.count) characters, \(known ? "a known prefix" : "no known prefix")"
    }
}
