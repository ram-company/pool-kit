import Foundation

/// Where one live record sits in the file, as the index holds it.
struct ThumbnailEntry: Sendable, Equatable {
    var offset: UInt64
    var payloadLength: UInt32
    var version: UInt64
    var source: UInt64
    /// The photo's average colour, `0x01RRGGBB`; 0 when none was taken.
    var color: UInt32 = 0

    var length: UInt64 { UInt64(ThumbnailRecord.headerLength) + UInt64(payloadLength) }
}

/// What the files of one generation hold: the live records by slot, where the whole records end, and
/// how many bytes dead records take.
struct ThumbnailContents: Sendable, Equatable {
    var generation: UInt64
    var entries = [ThumbnailSlot: ThumbnailEntry]()
    var validLength = UInt64(ThumbnailFile.headerLength)
    var deadBytes: UInt64 = 0
    /// How many removals the file's header counts, so another process can tell that pictures it holds in
    /// memory were removed.
    var purges: UInt64 = 0
}

/// The store's two files as bytes. The data file starts with a header that names its generation, then
/// holds records end to end. The index names the generation it was written for and how far into the
/// file it reaches, so an index of another generation is never read against this file: a kill between
/// replacing the file and writing its index leaves an index that is ignored and made again.
enum ThumbnailFile {
    static let headerLength = 32
    /// Where the header keeps its count of removals.
    static let purgesOffset: UInt64 = 24
    private static let magic: UInt64 = 0x424D_4854_4C4F_4F50
    private static let indexMagic: UInt64 = 0x5849_4854_4C4F_4F50
    private static let version: UInt32 = 1
    /// The index's own format: an index of another one is ignored and made again from the records.
    private static let indexVersion: UInt32 = 2
    private static let indexHeaderLength = 40
    private static let indexEntryLength = 52

    static func header(generation: UInt64) -> Data {
        var data = Data(capacity: headerLength)
        append(magic, to: &data)
        append(version, to: &data)
        append(UInt32(0), to: &data)
        append(generation, to: &data)
        append(UInt64(0), to: &data)
        return data
    }

    /// The generation a data file's first bytes name; nil when they are not this format's.
    static func purges(inHeader bytes: Data) -> UInt64 {
        bytes.count >= headerLength ? read(bytes, Int(purgesOffset), as: UInt64.self) : 0
    }

    static func purgeCount(_ purges: UInt64) -> Data {
        var data = Data()
        append(purges, to: &data)
        return data
    }

    static func generation(inHeader bytes: Data) -> UInt64? {
        guard bytes.count >= headerLength, read(bytes, 0, as: UInt64.self) == magic, read(bytes, 8, as: UInt32.self) == version else { return nil }
        let generation = read(bytes, 16, as: UInt64.self)
        return generation == 0 ? nil : generation
    }

    /// Reads the records of `file` from `offset` on into `contents`: a later record of a slot replaces an
    /// earlier one, a dead one is counted, and the first that is not whole ends the reading. What follows
    /// it was cut short while it was written and is never served.
    static func scan(_ file: Data, from offset: UInt64, into contents: inout ThumbnailContents) {
        var offset = offset
        let end = UInt64(file.count)
        while offset + UInt64(ThumbnailRecord.headerLength) <= end {
            let start = file.startIndex + Int(offset)
            guard let record = ThumbnailRecord(header: file[start..<start + ThumbnailRecord.headerLength]), offset + record.length <= end else { break }
            if record.isLive {
                let entry = ThumbnailEntry(
                    offset: offset, payloadLength: record.payloadLength, version: record.version, source: record.source, color: record.color)
                if let replaced = contents.entries.updateValue(entry, forKey: record.slot) { contents.deadBytes += replaced.length }
            } else {
                contents.deadBytes += record.length
                // A dead record ends its slot: an earlier record of the same photo never comes back.
                if let earlier = contents.entries[record.slot], earlier.offset < offset {
                    contents.entries[record.slot] = nil
                    contents.deadBytes += earlier.length
                }
            }
            offset += record.length
        }
        contents.validLength = offset
    }

    static func index(of contents: ThumbnailContents) -> Data {
        var data = Data(capacity: indexHeaderLength + contents.entries.count * indexEntryLength + 8)
        append(indexMagic, to: &data)
        append(indexVersion, to: &data)
        append(UInt32(clamping: contents.entries.count), to: &data)
        append(contents.generation, to: &data)
        append(contents.validLength, to: &data)
        append(contents.deadBytes, to: &data)
        for (slot, entry) in contents.entries {
            append(slot.photo.high, to: &data)
            append(slot.photo.low, to: &data)
            append(slot.tier.rawValue, to: &data)
            append(entry.payloadLength, to: &data)
            append(entry.version, to: &data)
            append(entry.source, to: &data)
            append(entry.offset, to: &data)
            append(entry.color, to: &data)
        }
        append(ThumbnailRecord.check(data), to: &data)
        return data
    }

    /// What an index file says, when it is whole, of `generation`, and reaches no further than `fileLength`.
    static func contents(ofIndex data: Data, generation: UInt64, fileLength: UInt64) -> ThumbnailContents? {
        guard data.count >= indexHeaderLength + 8, read(data, 0, as: UInt64.self) == indexMagic, read(data, 8, as: UInt32.self) == indexVersion,
              read(data, 16, as: UInt64.self) == generation else { return nil }
        let count = Int(read(data, 12, as: UInt32.self))
        let body = indexHeaderLength + count * indexEntryLength
        guard data.count == body + 8, read(data, body, as: UInt64.self) == ThumbnailRecord.check(data.prefix(body)) else { return nil }
        var contents = ThumbnailContents(generation: generation)
        contents.validLength = read(data, 24, as: UInt64.self)
        contents.deadBytes = read(data, 32, as: UInt64.self)
        guard contents.validLength >= UInt64(headerLength), contents.validLength <= fileLength else { return nil }
        contents.entries.reserveCapacity(count)
        for position in stride(from: indexHeaderLength, to: body, by: indexEntryLength) {
            let slot = ThumbnailSlot(
                photo: Digest128(high: read(data, position, as: UInt64.self), low: read(data, position + 8, as: UInt64.self)),
                tier: ThumbnailTier(rawValue: read(data, position + 16, as: UInt32.self)))
            let entry = ThumbnailEntry(
                offset: read(data, position + 40, as: UInt64.self), payloadLength: read(data, position + 20, as: UInt32.self),
                version: read(data, position + 24, as: UInt64.self), source: read(data, position + 32, as: UInt64.self),
                color: read(data, position + 48, as: UInt32.self))
            guard entry.offset >= UInt64(headerLength), entry.offset + entry.length <= contents.validLength else { return nil }
            contents.entries[slot] = entry
        }
        return contents
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    private static func read<T: FixedWidthInteger>(_ data: Data, _ offset: Int, as type: T.Type) -> T {
        T(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) })
    }
}
