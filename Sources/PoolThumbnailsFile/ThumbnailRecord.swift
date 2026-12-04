internal import CryptoKit
import Foundation
import PoolSources

/// The first 16 bytes of a SHA-256: long enough that two photos never share one, so a record is never
/// taken for another photo's.
struct Digest128: Hashable, Sendable {
    var high: UInt64
    var low: UInt64

    /// Of `parts`, each ended by a zero byte so no two lists of parts run together the same way.
    static func of(_ parts: String...) -> Digest128 {
        var hash = SHA256()
        for part in parts {
            hash.update(data: Data(part.utf8))
            hash.update(data: Data([0]))
        }
        return Digest128(hash.finalize())
    }

    static func of(_ data: some DataProtocol) -> Digest128 {
        Digest128(SHA256.hash(data: data))
    }

}

extension Digest128 {
    fileprivate init(_ digest: SHA256.Digest) {
        self = digest.withUnsafeBytes { Digest128(high: $0.loadUnaligned(as: UInt64.self), low: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
    }
}

/// One size and framing of thumbnail: the unit the file keeps or lets go of when it is full.
struct ThumbnailTier: Hashable, Sendable {
    var rawValue: UInt32

    init(rawValue: UInt32) { self.rawValue = rawValue }

    init?(pixelSide: Int, framing: ThumbnailFraming) {
        guard pixelSide > 0, pixelSide <= Int(UInt16.max) else { return nil }
        let code: UInt32 = switch framing {
        case .square: 0
        case .whole: 1
        }
        rawValue = UInt32(pixelSide) << 8 | code
    }
}

/// Where a thumbnail is filed: its photo in its source, and its tier. One record at most is live per slot,
/// so an edited photo's new thumbnail replaces the old one.
struct ThumbnailSlot: Hashable, Sendable {
    var photo: Digest128
    var tier: ThumbnailTier

    init(photo: Digest128, tier: ThumbnailTier) {
        self.photo = photo
        self.tier = tier
    }

    init?(_ key: ThumbnailKey) {
        guard let tier = ThumbnailTier(pixelSide: key.pixelSide, framing: key.framing) else { return nil }
        self.init(photo: ThumbnailRecord.photo(key.photo, source: key.source), tier: tier)
    }
}

/// One thumbnail in the file: a header that says whose it is and how to check it, then its compressed
/// pixels. A record carries everything the index says about it, so the index can always be made again
/// from the file, and a read checks the record itself before it trusts where the index pointed.
struct ThumbnailRecord: Sendable, Equatable {
    static let headerLength = 64
    private static let liveMagic: UInt32 = 0x3148_5450
    private static let deadMagic: UInt32 = 0x5848_5450

    var isLive = true
    var slot: ThumbnailSlot
    /// The version of the photo's pixels the thumbnail was drawn from.
    var version: UInt64
    var source: UInt64
    var width: UInt16
    var height: UInt16
    var payloadLength: UInt32
    var payloadCheck: UInt64
    /// The photo's average colour, `0x01RRGGBB`; 0 when none was taken.
    var color: UInt32 = 0

    /// The bytes the record takes in the file.
    var length: UInt64 { UInt64(Self.headerLength) + UInt64(payloadLength) }

    static func photo(_ id: String, source: String) -> Digest128 { .of(source, id) }
    static func source(_ id: String) -> UInt64 { Digest128.of(id).high }
    static func version(_ contentVersion: String) -> UInt64 { Digest128.of(contentVersion).high }
    static func check(_ payload: some DataProtocol) -> UInt64 { Digest128.of(payload).high }

    /// The header as the file holds it, little-endian: magic, a check of the rest, then the fields.
    var header: Data {
        var body = Data(capacity: Self.headerLength - 8)
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { body.append(contentsOf: $0) } }
        put(payloadLength)
        put(slot.tier.rawValue)
        put(slot.photo.high)
        put(slot.photo.low)
        put(version)
        put(payloadCheck)
        put(source)
        put(width)
        put(height)
        put(color)
        var header = Data(capacity: Self.headerLength)
        withUnsafeBytes(of: (isLive ? Self.liveMagic : Self.deadMagic).littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: Self.check(body)).littleEndian) { header.append(contentsOf: $0) }
        header.append(body)
        return header
    }

    /// What marks a record dead when written over its first four bytes; the rest of the header stays readable.
    static var deadMark: Data { withUnsafeBytes(of: deadMagic.littleEndian) { Data($0) } }

    /// The record whose header `bytes` starts with; nil when it is not one, or was cut short.
    init?(header bytes: some DataProtocol) {
        let bytes = Data(bytes.prefix(Self.headerLength))
        guard bytes.count == Self.headerLength else { return nil }
        func get<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
            T(littleEndian: bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) })
        }
        let magic = get(0, as: UInt32.self)
        guard magic == Self.liveMagic || magic == Self.deadMagic,
              get(4, as: UInt32.self) == UInt32(truncatingIfNeeded: Self.check(bytes.dropFirst(8))) else { return nil }
        isLive = magic == Self.liveMagic
        payloadLength = get(8, as: UInt32.self)
        slot = ThumbnailSlot(
            photo: Digest128(high: get(16, as: UInt64.self), low: get(24, as: UInt64.self)), tier: ThumbnailTier(rawValue: get(12, as: UInt32.self)))
        version = get(32, as: UInt64.self)
        payloadCheck = get(40, as: UInt64.self)
        source = get(48, as: UInt64.self)
        width = get(56, as: UInt16.self)
        height = get(58, as: UInt16.self)
        color = get(60, as: UInt32.self)
    }

    init(slot: ThumbnailSlot, version: UInt64, source: UInt64, width: Int, height: Int, payload: Data, color: UInt32 = 0) {
        self.color = color
        self.slot = slot
        self.version = version
        self.source = source
        self.width = UInt16(clamping: width)
        self.height = UInt16(clamping: height)
        payloadLength = UInt32(clamping: payload.count)
        payloadCheck = Self.check(payload)
    }
}
