public import CoreGraphics
import Darwin
public import Foundation
public import PoolSources
import Synchronization

/// Thumbnails in memory and in one file, the way the Pool app keeps its grid's.
///
/// Memory holds the most recently used, bounded by their decoded bytes. Not an `NSCache`: that one frees
/// the pictures it evicts inside its lock, and an insert past the limit held the main thread's lookup for
/// 38.6 ms on a phone. Here the lock covers dictionary work only, and what an insert evicts is freed after.
///
/// The file holds every thumbnail up to `Limits.diskPixelSide`: each one's pixels compressed, appended as
/// they arrive by one writer at utility priority, so writing never competes with a scroll, and read back
/// through a mapping. Every record says whose it is and carries a check of its pixels, and a read checks
/// both: a thumbnail cut short while it was written, or one the index points at wrongly, is a miss and
/// never another photo's picture. What the person stops sharing is overwritten in the file, not only
/// forgotten.
public final class FileThumbnailStore: ThumbnailStore {
    public struct Limits: Sendable, Hashable {
        /// Decoded bytes kept in memory: 48 MB is a few screens of small thumbnails either side of where
        /// a fast scroll is, about 1,500 at 88 px.
        public var memoryBytes: Int
        /// Bytes the file may take. Past it the file is rewritten without what was removed or replaced,
        /// then with only the size and framing being written; when that alone fills half, it takes no more.
        public var diskBytes: Int
        /// The largest side, in pixels, of a thumbnail the file takes; larger ones stay in memory only.
        public var diskPixelSide: Int
        /// Nothing is written while the device has less free space than this.
        public var minimumFreeBytes: Int64
        /// Whether a 48 px square of every stored photo is kept in a table read straight from memory, so a grid
        /// tile is never empty at any scroll speed. Off by default: the Pool app measured its memory at a
        /// fast fling's peak 1,200 MB with it against 950 MB without, and keeps it off too. On disk it takes
        /// about 4.6 KB a photo, beside `diskBytes`.
        public var tinyThumbnails: Bool

        public init(
            memoryBytes: Int = 48 * 1024 * 1024, diskBytes: Int = 256 * 1024 * 1024, diskPixelSide: Int = 88,
            minimumFreeBytes: Int64 = 2 * 1024 * 1024 * 1024, tinyThumbnails: Bool = false,
        ) {
            self.tinyThumbnails = tinyThumbnails
            self.memoryBytes = memoryBytes
            self.diskBytes = diskBytes
            self.diskPixelSide = diskPixelSide
            self.minimumFreeBytes = minimumFreeBytes
        }
    }

    /// What the store holds now.
    public struct Usage: Sendable, Hashable {
        /// Decoded bytes of the thumbnails in memory.
        public var memoryBytes: Int
        /// Bytes of the file, records that were removed or replaced included.
        public var diskBytes: Int
        /// Thumbnails the file can give.
        public var storedCount: Int
    }

    private struct State: Sendable {
        var files = Files(contents: ThumbnailContents(generation: 0))
        /// Whether `files` is what the files held when last looked at: false at first, and once another process replaced them.
        var isLoaded = false
        /// Each photo's average colour with the version it was taken from, from any of its records.
        var colors = [Digest128: Color]()
        var appendsUntilRoomCheck = 0
        var hasRoom = true
        /// When the file was last checked for having been replaced by another process.
        var lastFileCheck: ContinuousClock.Instant?
        /// Records taken out of the index whose erasing has not reached the file yet: never served, and erased
        /// again before every later change to the files.
        var unerased = [ThumbnailSlot: ThumbnailEntry]()

        static func colors(of contents: ThumbnailContents) -> [Digest128: Color] {
            var colors = [Digest128: Color]()
            for (slot, entry) in contents.entries where entry.color != 0 {
                colors[slot.photo] = Color(version: entry.version, source: entry.source, packed: entry.color)
            }
            return colors
        }

        /// Takes `contents` as what the files hold: whatever was known of the files before goes with it.
        mutating func read(_ contents: ThumbnailContents) {
            files = Files(contents: contents)
            colors = Self.colors(of: contents)
            isLoaded = true
        }
    }

    /// What one reading of the files gave, with this process's writes since; replaced whole when they are read again.
    private struct Files: Sendable {
        var contents: ThumbnailContents
        /// The file, mapped; mapped again when an entry lies past its end.
        var mapped: Data?
        /// The tier that alone fills the file: nothing more of it is taken, and what is there stays.
        var fullTier: ThumbnailTier?
        /// Changes the index on disk does not hold yet.
        var unsaved = 0
    }

    private struct Color: Sendable {
        var version: UInt64
        var source: UInt64
        var packed: UInt32
    }

    private struct Removals {
        var epoch: UInt64 = 0
        var everything: UInt64 = 0
        var sources = [String: UInt64]()
        var kept = [String: (epoch: UInt64, ids: Set<String>)]()

        /// Whether `key` was removed by a removal asked for after `epoch`.
        func removed(_ key: ThumbnailKey, since epoch: UInt64) -> Bool {
            guard self.epoch != epoch else { return false }
            if everything > epoch || (sources[key.source] ?? 0) > epoch { return true }
            guard let kept = kept[key.source], kept.epoch > epoch else { return false }
            return !kept.ids.contains(key.photo)
        }
    }

    private struct Memory {
        var images = RecentlyUsed<ThumbnailKey, CGImage>()
        var limit: Int
    }

    /// An insert past the limit evicts down to this share of it, so the next inserts do not each evict.
    private static let evictionTarget = 0.9
    /// Thumbnails waiting to be written; past this a new one is dropped and loaded again another time.
    private static let maximumPendingWrites = 64
    /// Records appended before the index is written again. A relaunch finds the ones after it by
    /// reading their headers, so this only bounds that reading.
    private static let indexEvery = 1024
    private static let roomCheckEvery = 32
    private static let all = Mutex<[String: FileThumbnailStore]>([:])

    public let limits: Limits
    private let directory: URL
    private let freeBytes: @Sendable (URL) -> Int64?
    private let fileCheckInterval: Duration
    private let state = Mutex(State())
    private let memory: Mutex<Memory>
    /// The removals asked for so far, so a read or a write that overlapped one can tell it is stale.
    private let removals = Mutex(Removals())
    /// Thumbnails waiting to be written, readable until they are, so a read after an insert finds it.
    private let pending = Mutex<[ThumbnailKey: CGImage]>([:])
    /// One writer at utility priority: every change to the files runs here, in order.
    private let writer: DispatchQueue
    /// The 48 px table, when the limits ask for it.
    private let tiny: TinyThumbnailTable?

    /// The store of `directory`, the same one for every spelling of its path: two would each map the
    /// file and each write it. `limits` are the first caller's. The store owns the folder and keeps it out
    /// of device backups; nothing there is read or made until the first read or insert.
    public static func shared(directory: URL, limits: Limits = Limits()) -> FileThumbnailStore {
        let key = directory.standardizedFileURL.resolvingSymlinksInPath().path
        return all.withLock { all in
            if let store = all[key] { return store }
            let store = FileThumbnailStore(directory: directory, limits: limits)
            all[key] = store
            return store
        }
    }

    /// A store of its own on `directory`, as another process would hold: tests only.
    init(
        directory: URL, limits: Limits = Limits(), freeBytes: @escaping @Sendable (URL) -> Int64? = FileThumbnailStore.volumeFreeBytes,
        fileCheckInterval: Duration = .seconds(1),
    ) {
        self.directory = directory
        self.fileCheckInterval = fileCheckInterval
        self.limits = limits
        self.freeBytes = freeBytes
        memory = Mutex(Memory(limit: limits.memoryBytes))
        writer = DispatchQueue(label: "day.pool.thumbnails.writer", qos: .utility)
        tiny = limits.tinyThumbnails ? TinyThumbnailTable(directory: directory) : nil
    }

    public var usage: Usage {
        let memoryBytes = memory.withLock { $0.images.totalCost }
        return state.withLock { state in
            Usage(
                memoryBytes: memoryBytes, diskBytes: state.files.contents.generation == 0 ? 0 : Int(state.files.contents.validLength),
                storedCount: state.files.contents.entries.count)
        }
    }

    /// What the index holds now: tests.
    var indexedContents: ThumbnailContents { state.withLock(\.files.contents) }

    /// The photo's average colour, taken from its thumbnail when it was stored, for a tile to show while
    /// its picture loads. Read from memory only; nil until the store has read its files.
    public func averageColor(of photo: PhotoRecord) -> CGColor? {
        let digest = ThumbnailRecord.photo(photo.id, source: photo.source), version = ThumbnailRecord.version(photo.contentSignature)
        guard let known = state.withLock({ $0.colors[digest] }), known.version == version else { return nil }
        return ThumbnailPixels.color(known.packed)
    }

    /// The photo's 48 px square from the table, as of its current version; only when the limits keep the table
    /// and its slot is in memory now, so a grid may ask on the main thread. A slot that is not is read in
    /// for the next call.
    public func tinyThumbnail(of photo: PhotoRecord) -> CGImage? {
        tiny?.image(photo: ThumbnailRecord.photo(photo.id, source: photo.source), version: ThumbnailRecord.version(photo.contentSignature))
    }

    public func cached(_ key: ThumbnailKey) -> CGImage? {
        memory.withLock { $0.images.touch(key) } ?? pending.withLock { $0[key] }
    }

    @concurrent public func thumbnail(for key: ThumbnailKey) async -> CGImage? {
        let changedElsewhere = fileWasReplaced()
        if !changedElsewhere, let image = cached(key) { return image }
        let epoch = removals.withLock(\.epoch)
        if changedElsewhere || !state.withLock(\.isLoaded) { await settle() }
        // A removal that overlapped the read wins: what it removed is neither given nor remembered.
        guard let image = stored(key), !removals.withLock({ $0.removed(key, since: epoch) }) else { return nil }
        remember(image, for: key)
        // A thumbnail stored before the table was on gets its square now.
        if let tiny, let slot = ThumbnailSlot(key), !tiny.holds(photo: slot.photo, version: ThumbnailRecord.version(key.contentVersion)) {
            insert(image, for: key, since: epoch)
        }
        return image
    }

    /// Returns once everything asked of the files so far is done and the index is written, as before
    /// the app is suspended.
    @concurrent public func flush() async {
        await perform { [self] in saveIndex() }
    }

    /// Whether another process replaced or deleted the file since it was read, looked at once a second at most:
    /// the state is then marked unread, so the next read reads the files again.
    private func fileWasReplaced() -> Bool {
        let now = ContinuousClock.now
        let known: (generation: UInt64, purges: UInt64)? = state.withLock { state in
            guard state.isLoaded else { return nil }
            if let last = state.lastFileCheck, now - last < fileCheckInterval { return nil }
            state.lastFileCheck = now
            return (state.files.contents.generation, state.files.contents.purges)
        }
        guard let known else { return false }
        let header = (try? FileHandle(forReadingFrom: dataURL)).flatMap { handle in
            defer { try? handle.close() }
            return try? handle.read(upToCount: ThumbnailFile.headerLength)
        }
        let generation = header.flatMap(ThumbnailFile.generation(inHeader:)) ?? 0
        guard generation != known.generation || (header.map(ThumbnailFile.purges(inHeader:)) ?? 0) != known.purges else { return false }
        // Pictures held in memory may be ones another process removed: they go, and the files are read again.
        forget { _ in true }
        state.withLock { state in
            state.isLoaded = false
            state.files.mapped = nil
        }
        return true
    }

    private func stored(_ key: ThumbnailKey) -> CGImage? {
        guard let slot = ThumbnailSlot(key) else { return nil }
        let version = ThumbnailRecord.version(key.contentVersion)
        let url = dataURL
        let found: (bytes: Data, entry: ThumbnailEntry)? = state.withLock { state in
            guard let entry = state.files.contents.entries[slot], entry.version == version else { return nil }
            let end = Int(entry.offset + entry.length)
            if (state.files.mapped?.count ?? 0) < end { state.files.mapped = try? Data(contentsOf: url, options: .alwaysMapped) }
            guard let mapped = state.files.mapped, mapped.count >= end else { return nil }
            return (mapped[mapped.startIndex + Int(entry.offset)..<mapped.startIndex + end], entry)
        }
        guard let found else { return nil }
        // One copy, checked and decoded as it is: the mapping may be written over meanwhile.
        let bytes = Data(found.bytes)
        let payload = bytes.dropFirst(ThumbnailRecord.headerLength)
        // The index only says where to look: the record must be this photo's, of this version, and whole.
        guard let record = ThumbnailRecord(header: bytes), record.isLive, record.slot == slot, record.version == version,
              record.payloadLength == found.entry.payloadLength, record.payloadCheck == ThumbnailRecord.check(payload),
              let image = ThumbnailPixels.image(inflating: Data(payload), width: Int(record.width), height: Int(record.height)) else {
            state.withLock { state in
                guard state.files.contents.entries[slot] == found.entry else { return }
                state.files.contents.entries[slot] = nil
                state.files.contents.deadBytes += found.entry.length
            }
            return nil
        }
        return image
    }

    public func insert(_ image: CGImage, for key: ThumbnailKey) {
        insert(image, for: key, since: removals.withLock(\.epoch))
    }

    /// `insert`, as of the removals up to `epoch`: a removal asked for after it drops this write.
    private func insert(_ image: CGImage, for key: ThumbnailKey, since epoch: UInt64) {
        remember(image, for: key)
        let color = ThumbnailPixels.averageColor(of: image) ?? 0
        if color != 0 {
            let known = Color(version: ThumbnailRecord.version(key.contentVersion), source: ThumbnailRecord.source(key.source), packed: color)
            state.withLock { $0.colors[ThumbnailRecord.photo(key.photo, source: key.source)] = known }
        }
        guard key.pixelSide <= limits.diskPixelSide, max(image.width, image.height) <= limits.diskPixelSide, let slot = ThumbnailSlot(key) else { return }
        let version = ThumbnailRecord.version(key.contentVersion)
        let missing = state.withLock { $0.files.contents.entries[slot]?.version != version && $0.files.fullTier != slot.tier }
        let wantsTiny = tiny.map { !$0.holds(photo: slot.photo, version: version) } ?? false
        guard missing || wantsTiny else { return }
        // One budget for every write that holds a picture, the square-only ones too; one write per key at a time.
        let admitted = pending.withLock { pending in
            guard pending.count < Self.maximumPendingWrites, pending[key] == nil else { return false }
            pending[key] = image
            return true
        }
        guard admitted else { return }
        let wantsFile = missing
        let source = ThumbnailRecord.source(key.source)
        writer.async { [self] in
            defer { pending.withLock { if $0[key] === image { $0[key] = nil } } }
            let record = wantsFile ? ThumbnailPixels.compressed(image).map { payload in
                (ThumbnailRecord(
                    slot: slot, version: version, source: source, width: image.width, height: image.height, payload: payload, color: color), payload)
            } : nil
            let small = wantsTiny ? TinyThumbnailTable.pixels(of: image) : nil
            guard record != nil || small != nil else { return }
            locked(creating: true) {
                guard !removals.withLock({ $0.removed(key, since: epoch) }) else { return }
                if let record { append(record.0, payload: record.1) }
                // The table takes photo pixels too: it follows the same free-space rule.
                if let small, hasRoom() { tiny?.insert(small, photo: slot.photo, version: version, source: source) }
            }
        }
    }

    public func keepOnly(_ ids: Set<String>, source: String) async {
        removals.withLock { removals in
            removals.epoch += 1
            removals.kept[source] = (removals.epoch, ids)
        }
        forget { $0.source == source && !ids.contains($0.photo) }
        let kept = Set(ids.map { ThumbnailRecord.photo($0, source: source) })
        let sourceHash = ThumbnailRecord.source(source)
        state.withLock { $0.colors = $0.colors.filter { $0.value.source != sourceHash || kept.contains($0.key) } }
        await perform { [self] in
            kill { slot, entry in entry.source == sourceHash && !kept.contains(slot.photo) }
            tiny?.remove { photo, source in source == sourceHash && !kept.contains(photo) }
            // A thumbnail that was on its way into memory while the first pass ran.
            forget { $0.source == source && !ids.contains($0.photo) }
        }
    }

    public func removeAll(source: String?) async {
        removals.withLock { removals in
            removals.epoch += 1
            if let source { removals.sources[source] = removals.epoch } else { removals.everything = removals.epoch }
        }
        forget { source == nil || $0.source == source }
        let sourceHash = source.map(ThumbnailRecord.source)
        state.withLock { $0.colors = $0.colors.filter { sourceHash != nil && $0.value.source != sourceHash } }
        await perform { [self] in
            if let sourceHash {
                kill { _, entry in entry.source == sourceHash }
                tiny?.remove { _, source in source == sourceHash }
            } else {
                tiny?.removeAll()
                try? FileManager.default.removeItem(at: dataURL)
                try? FileManager.default.removeItem(at: indexURL)
                state.withLock { state in
                    state.read(ThumbnailContents(generation: 0))
                    state.unerased = [:]
                }
            }
            forget { source == nil || $0.source == source }
        }
    }

    public func apply(_ policy: ImageMemoryPolicy) {
        let limit = switch policy {
        case .normal: limits.memoryBytes
        case .conserving: limits.memoryBytes / 4
        case .minimal: 0
        }
        let released = memory.withLock { memory in
            memory.limit = limit
            return memory.images.trim(toCost: limit)
        }
        _ = released
    }

    private func remember(_ image: CGImage, for key: ThumbnailKey) {
        let cost = ThumbnailPixels.decodedByteCount(of: image)
        // Freed when this goes out of scope, after the lock is released.
        let released = memory.withLock { memory -> [CGImage] in
            guard cost <= memory.limit else { return [] }
            var released = memory.images.put(image, for: key, cost: cost).map { [$0] } ?? []
            if memory.images.totalCost > memory.limit {
                released += memory.images.trim(toCost: Int(Double(memory.limit) * Self.evictionTarget))
            }
            return released
        }
        _ = released
    }

    private func forget(_ matches: @Sendable (ThumbnailKey) -> Bool) {
        let released = memory.withLock { $0.images.removeAll(where: matches) }
        let waiting = pending.withLock { pending in
            let waiting = pending.filter { matches($0.key) }
            for key in waiting.keys { pending[key] = nil }
            return waiting
        }
        _ = (released, waiting)
    }

    private var dataURL: URL { directory.appending(path: "thumbnails.bin") }
    private var indexURL: URL { directory.appending(path: "thumbnails.index") }
    private var compactingURL: URL { directory.appending(path: "thumbnails.bin.compacting") }
    private var lockURL: URL { directory.appending(path: "thumbnails.lock") }

    /// Runs `work` on the writer queue under the directory's lock, after what was asked before it.
    private func perform(_ work: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.async { [self] in
                locked(work)
                continuation.resume()
            }
        }
    }

    private func settle() async {
        await perform { }
    }

    /// Runs `work` while this process alone may change the files, with the state brought up to what
    /// they hold now: another process may have written since. The lock is held only for the work, never
    /// between calls, so nothing holds it while the app is suspended.
    /// Without `creating`, a store whose folder is not there has nothing to change: it reads as empty and
    /// makes nothing.
    private func locked(creating: Bool = false, _ work: () -> Void) {
        guard creating || FileManager.default.fileExists(atPath: directory.path) else {
            state.withLock { state in
                guard !state.isLoaded else { return }
                state.files = Files(contents: ThumbnailContents(generation: 0))
                state.isLoaded = true
            }
            return
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { return }
        defer { flock(descriptor, LOCK_UN) }
        guard catchUp() else { return }
        tiny?.load()
        eraseUnerased()
        work()
    }

    /// Reads what the files hold when it is not what the state has: at first, and after another process wrote.
    /// False when the file could not be read for a reason other than its absence (no memory, the device
    /// locked): nothing is changed or deleted then.
    @discardableResult
    private func catchUp() -> Bool {
        let known = state.withLock {
            (isLoaded: $0.isLoaded, generation: $0.files.contents.generation, validLength: $0.files.contents.validLength, purges: $0.files.contents.purges)
        }
        let file: Data?
        do {
            file = try Data(contentsOf: dataURL, options: .alwaysMapped)
        } catch CocoaError.fileReadNoSuchFile {
            file = nil
        } catch {
            return false
        }
        let generation = file.flatMap { ThumbnailFile.generation(inHeader: $0.prefix(ThumbnailFile.headerLength)) }
        if known.isLoaded, generation == nil, known.generation == 0, file == nil { return true }
        if known.isLoaded, let file, generation == known.generation, UInt64(file.count) == known.validLength,
           ThumbnailFile.purges(inHeader: file.prefix(ThumbnailFile.headerLength)) == known.purges { return true }
        guard let file, let generation else {
            // No file, or one that is not this format's: start over.
            try? FileManager.default.removeItem(at: dataURL)
            try? FileManager.default.removeItem(at: indexURL)
            try? FileManager.default.removeItem(at: compactingURL)
            state.withLock { state in
                state.read(ThumbnailContents(generation: 0))
                state.unerased = [:]
            }
            return true
        }
        let purges = ThumbnailFile.purges(inHeader: file.prefix(ThumbnailFile.headerLength))
        var contents: ThumbnailContents
        var reachedByIndex = false
        if known.isLoaded, generation == known.generation, purges == known.purges, UInt64(file.count) > known.validLength {
            // Another process appended: only what follows is new.
            contents = state.withLock(\.files.contents)
        } else if let indexed = (try? Data(contentsOf: indexURL)).flatMap({
            ThumbnailFile.contents(ofIndex: $0, generation: generation, fileLength: UInt64(file.count))
        }) {
            contents = indexed
            reachedByIndex = true
        } else {
            contents = ThumbnailContents(generation: generation)
        }
        let scannedFrom = contents.validLength
        ThumbnailFile.scan(file, from: scannedFrom, into: &contents)
        if contents.validLength < UInt64(file.count) {
            // What follows the last whole record was cut short: dropped, so the next append follows whole records.
            truncate(dataURL.path, off_t(contents.validLength))
        }
        if !known.isLoaded {
            try? FileManager.default.removeItem(at: compactingURL)
            excludeFromBackup()
        }
        contents.purges = purges
        let unsaved = reachedByIndex && contents.validLength == scannedFrom ? 0 : 1
        state.withLock { state in
            // What is waiting to be erased stays out of the index, wherever the file now holds it.
            for (slot, entry) in state.unerased {
                if let held = contents.entries[slot], held.version == entry.version {
                    contents.entries[slot] = nil
                    state.unerased[slot] = held
                } else if generation != known.generation {
                    state.unerased[slot] = nil
                }
            }
            state.read(contents)
            state.files.unsaved = unsaved
        }
        if !reachedByIndex { saveIndex() }
        return true
    }

    private func append(_ record: ThumbnailRecord, payload: Data) {
        guard hasRoom() else { return }
        let limit = UInt64(max(0, limits.diskBytes))
        let fits: Bool? = state.withLock { state in
            guard state.files.contents.entries[record.slot]?.version != record.version, state.files.fullTier != record.slot.tier else { return nil }
            return state.files.contents.validLength + record.length <= limit
        }
        guard let fits else { return }
        if !fits, !compact(for: record) { return }
        var contents = state.withLock(\.files.contents)
        if contents.generation == 0 {
            contents = ThumbnailContents(generation: UInt64.random(in: 1...UInt64.max))
            guard FileManager.default.createFile(atPath: dataURL.path, contents: ThumbnailFile.header(generation: contents.generation)) else { return }
            excludeFromBackup()
        }
        guard contents.validLength + record.length <= limit, let handle = try? FileHandle(forWritingTo: dataURL) else { return }
        defer { try? handle.close() }
        let offset = contents.validLength
        guard (try? handle.seek(toOffset: offset)) != nil, (try? handle.write(contentsOf: record.header + payload)) != nil else {
            // A write that stopped part of the way leaves nothing behind for the next one to follow.
            try? handle.truncate(atOffset: offset)
            return
        }
        let entry = ThumbnailEntry(
            offset: offset, payloadLength: record.payloadLength, version: record.version, source: record.source, color: record.color)
        let (shouldSave, replaced) = state.withLock { state -> (Bool, ThumbnailEntry?) in
            if record.color != 0 { state.colors[record.slot.photo] = Color(version: record.version, source: record.source, packed: record.color) }
            state.files.contents.generation = contents.generation
            let replaced = state.files.contents.entries.updateValue(entry, forKey: record.slot)
            if let replaced { state.files.contents.deadBytes += replaced.length }
            state.files.contents.validLength = offset + record.length
            state.files.unsaved += 1
            return (state.files.unsaved >= Self.indexEvery, replaced)
        }
        // The edited photo's earlier picture is erased, so no rebuilt index can bring it back.
        if let replaced { erase([replaced], with: handle) }
        if shouldSave { saveIndex() }
    }

    /// Full: rewrites the file without what was removed or replaced; when the live records alone fill
    /// half of it, with only the tier being written, so the size in use is never dropped for one switched
    /// away from. When that tier alone fills half, the file stays as it is and takes no more of it:
    /// starting over would empty every thumbnail at once.
    private func compact(for record: ThumbnailRecord) -> Bool {
        let contents = state.withLock(\.files.contents)
        let half = UInt64(max(0, limits.diskBytes)) / 2
        let bytes = { (entries: [ThumbnailSlot: ThumbnailEntry]) in entries.values.reduce(UInt64(ThumbnailFile.headerLength) + record.length) { $0 + $1.length } }
        var kept = contents.entries
        if bytes(kept) > half { kept = kept.filter { $0.key.tier == record.slot.tier } }
        guard bytes(kept) <= half else {
            state.withLock { $0.files.fullTier = record.slot.tier }
            return false
        }
        guard let file = try? Data(contentsOf: dataURL, options: .alwaysMapped) else { return false }
        var next = ThumbnailContents(generation: UInt64.random(in: 1...UInt64.max))
        var bytesOut = ThumbnailFile.header(generation: next.generation)
        try? FileManager.default.removeItem(at: compactingURL)
        guard FileManager.default.createFile(atPath: compactingURL.path, contents: nil), let handle = try? FileHandle(forWritingTo: compactingURL) else { return false }
        var written = true
        for (slot, entry) in kept.sorted(by: { $0.value.offset < $1.value.offset }) where written {
            let start = file.startIndex + Int(entry.offset)
            guard entry.offset + entry.length <= UInt64(file.count) else { continue }
            let bytes = file[start..<start + Int(entry.length)]
            // Only a record that is still this slot's and whole moves on.
            guard let moved = ThumbnailRecord(header: bytes), moved.isLive, moved.slot == slot, moved.version == entry.version,
                  moved.payloadCheck == ThumbnailRecord.check(bytes.dropFirst(ThumbnailRecord.headerLength)) else { continue }
            next.entries[slot] = ThumbnailEntry(
                offset: next.validLength, payloadLength: entry.payloadLength, version: entry.version, source: entry.source, color: entry.color)
            next.validLength += entry.length
            bytesOut.append(bytes)
            if bytesOut.count >= 1 << 20 {
                written = (try? handle.write(contentsOf: bytesOut)) != nil
                bytesOut.removeAll(keepingCapacity: true)
            }
        }
        written = written && (try? handle.write(contentsOf: bytesOut)) != nil && (try? handle.synchronize()) != nil
        try? handle.close()
        // The new file takes the old one's place in one step, under a generation the old index does not name.
        guard written, rename(compactingURL.path, dataURL.path) == 0 else {
            try? FileManager.default.removeItem(at: compactingURL)
            return false
        }
        state.withLock { state in
            state.read(next)
            state.unerased = [:]
            state.files.unsaved = 1
        }
        excludeFromBackup()
        saveIndex()
        return true
    }

    /// Takes the records that `matches` out of the index and overwrites them in the file: the mark that
    /// a record is dead first, so a kill after it never leaves the picture findable, then its pixels.
    private func kill(where matches: (ThumbnailSlot, ThumbnailEntry) -> Bool) {
        let removed = state.withLock { state -> Bool in
            let victims = state.files.contents.entries.filter { matches($0.key, $0.value) }
            for (slot, entry) in victims {
                state.files.contents.entries[slot] = nil
                state.files.contents.deadBytes += entry.length
                state.colors[slot.photo] = nil
                state.unerased[slot] = entry
            }
            if !victims.isEmpty {
                state.files.fullTier = nil
                state.files.unsaved += 1
            }
            return !victims.isEmpty
        }
        guard removed else { return }
        eraseUnerased()
        saveIndex()
    }

    /// Erases what removals took out of the index, and counts the removal in the file's header for other
    /// processes. What cannot be erased now stays waiting, out of the index, and is tried again.
    private func eraseUnerased() {
        let waiting = state.withLock { Array($0.unerased) }
        guard !waiting.isEmpty, let handle = try? FileHandle(forWritingTo: dataURL) else { return }
        defer { try? handle.close() }
        let erased = erase(waiting.map(\.value), with: handle)
        let purges = state.withLock { state -> UInt64 in
            for (slot, entry) in waiting where erased.contains(entry.offset) && state.unerased[slot] == entry { state.unerased[slot] = nil }
            state.files.contents.purges &+= 1
            return state.files.contents.purges
        }
        if (try? handle.seek(toOffset: ThumbnailFile.purgesOffset)) != nil { try? handle.write(contentsOf: ThumbnailFile.purgeCount(purges)) }
        try? handle.synchronize()
    }

    /// Marks each record dead, then zeroes its pixels: the mark first, so a kill between the two never leaves
    /// the picture findable. Returns the offsets of the records fully erased.
    @discardableResult
    private func erase(_ entries: [ThumbnailEntry], with handle: FileHandle) -> Set<UInt64> {
        var erased = Set<UInt64>()
        for entry in entries {
            guard (try? handle.seek(toOffset: entry.offset)) != nil, (try? handle.write(contentsOf: ThumbnailRecord.deadMark)) != nil else { continue }
            erased.insert(entry.offset)
        }
        for entry in entries where erased.contains(entry.offset) {
            guard (try? handle.seek(toOffset: entry.offset + UInt64(ThumbnailRecord.headerLength))) != nil,
                  (try? handle.write(contentsOf: Data(count: Int(entry.payloadLength)))) != nil else {
                erased.remove(entry.offset)
                continue
            }
        }
        return erased
    }


    /// Writes the index of what the file holds, after the file itself has reached the disk, so the
    /// index never reaches past what is there.
    private func saveIndex() {
        let contents = state.withLock { state -> ThumbnailContents? in
            guard state.files.unsaved > 0, state.files.contents.generation != 0 else { return nil }
            state.files.unsaved = 0
            return state.files.contents
        }
        guard let contents else { return }
        if let handle = try? FileHandle(forWritingTo: dataURL) {
            try? handle.synchronize()
            try? handle.close()
        }
        try? ThumbnailFile.index(of: contents).write(to: indexURL, options: .atomic)
    }

    /// Whether the device has the free space the limits ask for, looked up again every few appends.
    private func hasRoom() -> Bool {
        let check = state.withLock { state in
            state.appendsUntilRoomCheck -= 1
            guard state.appendsUntilRoomCheck < 0 else { return false }
            state.appendsUntilRoomCheck = Self.roomCheckEvery
            return true
        }
        guard check else { return state.withLock(\.hasRoom) }
        let hasRoom = freeBytes(directory).map { $0 >= limits.minimumFreeBytes } ?? true
        state.withLock { $0.hasRoom = hasRoom }
        return hasRoom
    }

    /// The files hold photos' pixels, and can be made again: they stay out of device backups.
    private func excludeFromBackup() {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var directory = directory
        try? directory.setResourceValues(values)
    }

    static func volumeFreeBytes(_ directory: URL) -> Int64? {
        (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }
}
