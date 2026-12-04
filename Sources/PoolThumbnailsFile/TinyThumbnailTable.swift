import CoreGraphics
import Darwin
import Foundation
import Synchronization

/// A 48 px square of every photo stored, so a grid tile is never empty at any scroll speed: one file of fixed
/// slots at 16 bits a pixel (4,608 bytes of pixels and 16 that say whose and which version, about 460 MB for
/// 100,000 photos), mapped once, and a journal
/// that says which photo each slot holds. A read copies a slot out of the mapping only when its pages are
/// in memory (`mincore`), so it never waits on the disk; a slot paged out is read in on a utility thread for
/// the next frame. A slot belongs to one photo for good: an edit draws over it, a removal marks it dead and
/// zeroes it, and it is never handed to another photo, so a torn write can only mix two versions of the
/// same photo. A read checks the version written beside the pixels in the same copy, so an edit another
/// process wrote is never taken for the version asked. No file is made until the first square is written.
final class TinyThumbnailTable: Sendable {
    static let side = 48
    static let pixelByteCount = side * side * 2
    /// The pixels, then the version and the low half of the photo's digest.
    static let slotByteCount = pixelByteCount + 16
    private static let growthSlotCount = 4096
    private static let recordLength = 40
    private static let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
    private static let pageSize = Int(getpagesize())
    private static let pager = DispatchQueue(label: "day.pool.thumbnails.tiny-pager", qos: .utility)

    private struct Slot: Sendable {
        var index: UInt32
        var version: UInt64
        var source: UInt64
    }

    private struct State {
        var slots = [Digest128: Slot]()
        var mapping: UnsafeMutableRawPointer?
        var mappedSlotCount = 0
        var table: Int32 = -1
        var journal: Int32 = -1
        var nextSlot = 0
        /// The journal's bytes read so far; another process's records follow them.
        var journalLength = 0
        var isLoaded = false
    }

    private let tableURL: URL
    private let journalURL: URL
    private let state = Mutex(State())
    private let pendingPageIns = Mutex(Set<UInt32>())

    init(directory: URL) {
        tableURL = directory.appending(path: "tiny.bin")
        journalURL = directory.appending(path: "tiny.journal")
    }

    deinit {
        state.withLock { Self.close(&$0) }
    }

    var isLoaded: Bool { state.withLock(\.isLoaded) }

    /// The middle square of `image` at 48 px, 16 bits a pixel.
    static func pixels(of image: CGImage) -> Data? {
        var data = Data(count: pixelByteCount)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 5, bytesPerRow: side * 2, space: space,
                bitmapInfo: bitmapInfo.rawValue,
            ) else { return false }
            context.interpolationQuality = .medium
            let width = CGFloat(image.width), height = CGFloat(image.height)
            let scale = CGFloat(side) / max(1, min(width, height))
            let drawn = CGSize(width: width * scale, height: height * scale)
            context.draw(image, in: CGRect(x: (CGFloat(side) - drawn.width) / 2, y: (CGFloat(side) - drawn.height) / 2, width: drawn.width, height: drawn.height))
            return true
        }
        return drawn ? data : nil
    }

    /// Reads the journal and maps the table the first time, and what another process added since every time
    /// after; on the store's writer, under its file lock, so a slot is never handed to two photos.
    func load() {
        guard !isLoaded || state.withLock({ $0.table < 0 }) else { return catchUp() }
        guard FileManager.default.fileExists(atPath: tableURL.path) else {
            state.withLock { $0.isLoaded = true }
            return
        }
        open(creating: false)
    }

    /// Opens the files, making them when `creating`, and reads the journal.
    private func open(creating: Bool) {
        let journal = (try? Data(contentsOf: journalURL)) ?? Data()
        let replayed = Self.replay(journal)
        let flags: Int32 = creating ? O_CREAT : 0
        let table = Darwin.open(tableURL.path, O_RDWR | O_CLOEXEC | flags, 0o600)
        let appender = Darwin.open(journalURL.path, O_WRONLY | O_APPEND | O_CLOEXEC | flags, 0o600)
        guard table >= 0, appender >= 0 else {
            if table >= 0 { Darwin.close(table) }
            if appender >= 0 { Darwin.close(appender) }
            return
        }
        // A record cut short ends the journal: what follows it is cut off, so the next record starts clean.
        if replayed.length < journal.count { ftruncate(appender, off_t(replayed.length)) }
        let fileSlots = Int(lseek(table, 0, SEEK_END)) / Self.slotByteCount
        // A slot past the table's end was never written: the journal ran ahead of the table.
        let live = replayed.slots.filter { Int($0.value.index) < fileSlots }
        state.withLock { state in
            Self.close(&state)
            state.table = table
            state.journal = appender
            state.slots = live
            state.nextSlot = Int(replayed.highestSlot.map { $0 + 1 } ?? 0)
            state.journalLength = replayed.length
            state.isLoaded = true
            Self.map(&state, toHold: max(fileSlots, state.nextSlot))
        }
    }

    private func catchUp() {
        state.withLock { state in
            guard state.journal >= 0 else { return }
            let end = Int(lseek(state.journal, 0, SEEK_END))
            guard end > state.journalLength, let handle = try? FileHandle(forReadingFrom: journalURL) else { return }
            defer { try? handle.close() }
            guard (try? handle.seek(toOffset: UInt64(state.journalLength))) != nil, let tail = try? handle.readToEnd() else { return }
            let replayed = Self.replay(tail)
            for (photo, slot) in replayed.all { state.slots[photo] = slot.version == 0 ? nil : slot }
            if let highest = replayed.highestSlot { state.nextSlot = max(state.nextSlot, Int(highest) + 1) }
            state.journalLength += replayed.length
            Self.map(&state, toHold: state.nextSlot)
        }
    }

    func holds(photo: Digest128, version: UInt64) -> Bool {
        state.withLock { $0.slots[photo]?.version == version }
    }

    /// The photo's 48 px square when its slot holds `version` and is in memory now; never touches the disk.
    func image(photo: Digest128, version: UInt64) -> CGImage? {
        let found = state.withLock { state -> (pixels: Data?, pageIn: UInt32?) in
            guard let slot = state.slots[photo], slot.version == version, let mapping = state.mapping, Int(slot.index) < state.mappedSlotCount else {
                return (nil, nil)
            }
            let address = mapping.advanced(by: Int(slot.index) * Self.slotByteCount)
            guard Self.isResident(address, length: Self.slotByteCount) else { return (nil, slot.index) }
            return (Data(bytes: address, count: Self.slotByteCount), nil)
        }
        if let index = found.pageIn { pageIn(index) }
        // The pixels count only when the version and photo written beside them, in this same copy, are the ones asked.
        guard let copy = found.pixels, let trailer = Self.trailer(of: copy), trailer == (version, photo.low) else { return nil }
        let pixels = copy.prefix(Self.pixelByteCount)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: Self.side, height: Self.side, bitsPerComponent: 5, bitsPerPixel: 16, bytesPerRow: Self.side * 2, space: space,
            bitmapInfo: Self.bitmapInfo, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Draws `pixels` into the photo's slot, its own when it has one, else the next; on the store's writer.
    func insert(_ pixels: Data, photo: Digest128, version: UInt64, source: UInt64) {
        if state.withLock({ $0.table < 0 }) { open(creating: true) }
        state.withLock { state in
            guard state.isLoaded, state.table >= 0, pixels.count == Self.pixelByteCount, state.slots[photo]?.version != version else { return }
            let index = state.slots[photo]?.index ?? UInt32(state.nextSlot)
            var slotBytes = pixels
            for value in [version, photo.low] { withUnsafeBytes(of: value.littleEndian) { slotBytes.append(contentsOf: $0) } }
            let written = slotBytes.withUnsafeBytes { pwrite(state.table, $0.baseAddress, Self.slotByteCount, off_t(Int(index) * Self.slotByteCount)) }
            guard written == Self.slotByteCount else { return }
            let slot = Slot(index: index, version: version, source: source)
            guard Self.append(Self.record(photo: photo, slot: slot), to: state.journal) else { return }
            state.journalLength += Self.recordLength
            state.slots[photo] = slot
            state.nextSlot = max(state.nextSlot, Int(index) + 1)
            if Int(index) >= state.mappedSlotCount { Self.map(&state, toHold: Int(index) + 1) }
        }
    }

    /// Marks the slots of the photos `matches` dead in the journal, then zeroes their pixels; on the store's writer.
    func remove(where matches: (Digest128, UInt64) -> Bool) {
        state.withLock { state in
            guard state.journal >= 0 else { return }
            let removed = state.slots.filter { matches($0.key, $0.value.source) }
            for (photo, slot) in removed {
                var dead = slot
                dead.version = 0
                guard Self.append(Self.record(photo: photo, slot: dead), to: state.journal) else { continue }
                state.journalLength += Self.recordLength
                state.slots[photo] = nil
                let zeros = Data(count: Self.slotByteCount)
                _ = zeros.withUnsafeBytes { pwrite(state.table, $0.baseAddress, Self.slotByteCount, off_t(Int(slot.index) * Self.slotByteCount)) }
            }
        }
    }

    /// Deletes both files; the next load starts empty.
    func removeAll() {
        state.withLock { state in
            Self.close(&state)
            state.slots = [:]
            state.nextSlot = 0
            state.journalLength = 0
            state.isLoaded = false
        }
        try? FileManager.default.removeItem(at: tableURL)
        try? FileManager.default.removeItem(at: journalURL)
    }

    /// A record: the photo (16 bytes), the slot (4), 4 spare, the version (8, 0 for a dead slot) and the source (8).
    private static func record(photo: Digest128, slot: Slot) -> Data {
        var data = Data(capacity: recordLength)
        for value in [photo.high, photo.low] { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        withUnsafeBytes(of: slot.index.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(0)) { data.append(contentsOf: $0) }
        for value in [slot.version, slot.source] { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    /// Every record in order: `slots` holds the live slots, `all` the last record of each photo, dead ones included.
    private static func replay(_ journal: Data) -> (slots: [Digest128: Slot], all: [Digest128: Slot], highestSlot: UInt32?, length: Int) {
        var slots = [Digest128: Slot](), all = [Digest128: Slot](), highest: UInt32?, offset = 0
        journal.withUnsafeBytes { bytes in
            while offset + recordLength <= bytes.count {
                func value<T: FixedWidthInteger>(_ at: Int, _ type: T.Type) -> T { T(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + at, as: T.self)) }
                let photo = Digest128(high: value(0, UInt64.self), low: value(8, UInt64.self))
                let slot = Slot(index: value(16, UInt32.self), version: value(24, UInt64.self), source: value(32, UInt64.self))
                highest = max(highest ?? 0, slot.index)
                slots[photo] = slot.version == 0 ? nil : slot
                all[photo] = slot
                offset += recordLength
            }
        }
        return (slots, all, highest, offset)
    }

    private static func append(_ record: Data, to descriptor: Int32) -> Bool {
        record.withUnsafeBytes { write(descriptor, $0.baseAddress, record.count) } == record.count
    }

    private static func trailer(of slot: Data) -> (UInt64, UInt64)? {
        guard slot.count == slotByteCount else { return nil }
        return slot.withUnsafeBytes {
            (UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: pixelByteCount, as: UInt64.self)),
             UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: pixelByteCount + 8, as: UInt64.self)))
        }
    }

    private static func isResident(_ address: UnsafeRawPointer, length: Int) -> Bool {
        let start = Int(bitPattern: address) & ~(pageSize - 1)
        let end = Int(bitPattern: address) + length
        var vector = [CChar](repeating: 0, count: (end - start + pageSize - 1) / pageSize)
        guard let base = UnsafeMutableRawPointer(bitPattern: start), mincore(base, end - start, &vector) == 0 else { return false }
        return vector.allSatisfy { $0 & 1 != 0 }
    }

    /// Maps enough of the table for `slotCount` slots, growing the file a step at a time.
    private static func map(_ state: inout State, toHold slotCount: Int) {
        guard slotCount > state.mappedSlotCount || state.mapping == nil else { return }
        let target = max(1, (slotCount + growthSlotCount - 1) / growthSlotCount) * growthSlotCount
        guard lseek(state.table, 0, SEEK_END) >= off_t(target * slotByteCount) || ftruncate(state.table, off_t(target * slotByteCount)) == 0 else { return }
        if let mapping = state.mapping { munmap(mapping, state.mappedSlotCount * slotByteCount) }
        state.mapping = nil
        state.mappedSlotCount = 0
        let mapping = mmap(nil, target * slotByteCount, PROT_READ, MAP_SHARED, state.table, 0)
        guard let mapping, mapping != MAP_FAILED else { return }
        state.mapping = mapping
        state.mappedSlotCount = target
    }

    private static func close(_ state: inout State) {
        if let mapping = state.mapping { munmap(mapping, state.mappedSlotCount * slotByteCount) }
        state.mapping = nil
        state.mappedSlotCount = 0
        if state.table >= 0 { Darwin.close(state.table) }
        if state.journal >= 0 { Darwin.close(state.journal) }
        state.table = -1
        state.journal = -1
    }

    /// Reads a slot's pages in off the caller's thread, for the next read.
    private func pageIn(_ index: UInt32) {
        guard pendingPageIns.withLock({ $0.insert(index).inserted }) else { return }
        Self.pager.async { [self] in
            let descriptor = state.withLock(\.table)
            if descriptor >= 0 {
                var scratch = [UInt8](repeating: 0, count: Self.slotByteCount)
                _ = pread(descriptor, &scratch, Self.slotByteCount, off_t(Int(index) * Self.slotByteCount))
            }
            _ = pendingPageIns.withLock { $0.remove(index) }
        }
    }
}
