internal import CryptoKit
import Darwin
import Foundation
internal import GRDB
internal import SQLite3
import Synchronization

/// The index's vectors of one model, side by side in a file beside it that a search maps instead of reading rows.
/// The index stays the owner: the file is a copy, checked against the index on every search and brought up to it or
/// made again when it differs, so losing it costs one slower search and nothing else.
///
/// A file is only ever added to: the records a mapping covers never change, and a file that holds a vector the index
/// no longer has is replaced by a new one under the same name. Whoever changes or replaces it holds its lock.
final class VectorFile: Sendable {
    /// The file sits beside the index under the index's name and this; a new one is written under `incomingSuffix`,
    /// and whoever writes either holds the lock on the file under `lockSuffix`, which is never replaced.
    static let suffix = ".vectors"
    static let incomingSuffix = ".vectors.new"
    static let lockSuffix = ".vectors.lock"

    /// A file that could not be read or written: the search reads rows instead.
    struct Unusable: Error {}

    private let index: String
    private let path: String
    private let incoming: String
    private let digest: [UInt8]
    /// When a write last failed: the file is not tried again for a minute, so a volume that cannot hold it does
    /// not cost every search a failed attempt.
    private let failed = Mutex<ContinuousClock.Instant?>(nil)

    /// The mapping each model's searches in this process last used, by file and model: every store of one index
    /// shares it, so a writer that discards the file takes it from the readers too.
    private static let mappings = Mutex<[Key: VectorMapping]>([:])
    private struct Key: Hashable { let path: String; let digest: [UInt8] }
    private var key: Key { Key(path: path, digest: digest) }

    init(index: URL, signature: String) {
        self.index = index.path
        path = index.path + Self.suffix
        incoming = index.path + Self.incomingSuffix
        digest = Array(SHA256.hash(data: Data(signature.utf8)))
    }

    var isUsable: Bool { failed.withLock { $0.map { ContinuousClock.now - $0 > .seconds(60) } ?? true } }

    func giveUp() { failed.withLock { $0 = .now } }

    /// The mapping this process already holds of the index as `mark` names it.
    func mapping(at mark: Int64) -> VectorMapping? {
        Self.mappings.withLock { $0[key] }.flatMap { $0.mark == mark ? $0 : nil }
    }

    /// Runs `body` holding the lock of the index's vector files. Nil when another process keeps it for 2 s, or the
    /// folder cannot be written.
    func locked<T>(_ body: () throws -> T) throws -> T? {
        guard let lock = Self.lock(index + Self.lockSuffix, tries: 400) else { return nil }
        defer { close(lock) }
        return try body()
    }

    /// The file brought up to the index as `db` sees it, under the lock: read as it is when it matches, added to
    /// when it only lacks vectors, made again otherwise. Nil while the index holds no vector of this model, or the
    /// volume has no room for the file.
    func broughtUp(to mark: Int64, signature: String, db: Database) throws -> VectorMapping? {
        let descriptor = open(path, O_RDWR | O_CLOEXEC)
        defer { if descriptor >= 0 { close(descriptor) } }
        guard descriptor >= 0, let header = Header(reading: descriptor, digest: digest), header.count > 0 else {
            return try hasRoom ? keep(replaced(mark: mark, signature: signature, db: db)) : nil
        }
        let mapped = try VectorMapping(descriptor: descriptor, header: header, continuing: Self.mappings.withLock { $0[key] })
        if header.mark == mark { return keep(mapped) }
        // Every vector the file holds must still be the index's, the same photo and the same write of it; the
        // index's other vectors are the ones to add.
        let slots = mapped.slotsByRow
        var same = 0, changed = false, missing = [Int64]()
        try Self.step(db, sql: "SELECT photoID, token FROM vector_token WHERE signature = ?", arguments: [signature]) { row in
            let photo = sqlite3_column_int64(row, 0)
            guard let slot = slots[photo] else { return missing.append(photo) }
            if mapped.token(at: slot) == sqlite3_column_int64(row, 1) { same += 1 } else { changed = true }
        }
        guard !changed, same == mapped.count else { return try hasRoom ? keep(replaced(mark: mark, signature: signature, db: db)) : nil }
        if !missing.isEmpty {
            guard hasRoom else { return nil }
            try add(missing, signature: signature, to: descriptor, after: header, db: db)
        }
        let grown = Header(dimension: header.dimension, count: header.count + missing.count, mark: mark, digest: digest)
        try grown.write(to: descriptor)
        return try keep(VectorMapping(descriptor: descriptor, header: grown, continuing: mapped))
    }

    /// Removes the file, for a writer that has taken vectors out of the index: they leave the disk now rather than
    /// at the next search, and this process lets go of what it mapped. Waits for a search that is writing the file,
    /// as long as a write waits for another writer, so none puts the old vectors back.
    func discard() {
        Self.mappings.withLock { mappings in mappings = mappings.filter { $0.key.path != path } }
        let lock = Self.lock(index + Self.lockSuffix, tries: 6_000)
        unlink(path)
        unlink(incoming)
        if let lock { close(lock) }
    }

    private func keep(_ mapping: VectorMapping?) -> VectorMapping? {
        Self.mappings.withLock { $0[key] = mapping }
        return mapping
    }

    /// Whether the volume keeps this much free once a file as large as the index is written: the file is never
    /// larger, and the index's own commits need the room more.
    private static let freeBytesKept: Int64 = 1_073_741_824

    private var hasRoom: Bool {
        let values = try? URL(filePath: index).deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let free = values?.volumeAvailableCapacityForImportantUsage else { return true }
        let indexBytes = ((try? FileManager.default.attributesOfItem(atPath: index))?[.size] as? NSNumber)?.int64Value ?? 0
        return free - indexBytes >= Self.freeBytesKept
    }

    /// Steps a statement row by row with SQLite's own column readers: making a row value of each of tens of
    /// thousands of rows costs several times the read.
    static func step(_ db: Database, sql: String, arguments: StatementArguments, _ visit: (OpaquePointer) -> Void) throws {
        let statement = try db.makeStatement(sql: sql)
        try statement.setArguments(arguments)
        defer { sqlite3_reset(statement.sqliteStatement) }
        while true {
            switch sqlite3_step(statement.sqliteStatement) {
            case SQLITE_ROW: visit(statement.sqliteStatement)
            case SQLITE_DONE: return
            case let code: throw DatabaseError(resultCode: ResultCode(rawValue: code), message: String(cString: sqlite3_errmsg(db.sqliteConnection)))
            }
        }
    }

    /// Writes the vectors of `photos` after the file's last record. The header that counts them is the caller's to write.
    private func add(_ photos: [Int64], signature: String, to descriptor: Int32, after header: Header, db: Database) throws {
        var records = Data(capacity: min(photos.count * header.stride, Self.writeBytes + 4_096))
        var added = 0, offset = Header.size + header.count * header.stride
        for start in stride(from: 0, to: photos.count, by: 500) {
            let chunk = photos[start..<min(start + 500, photos.count)]
            let found = try Row.fetchCursor(
                db, sql: "\(Self.vectors) AND embedding.photoID IN (\(databaseQuestionMarks(count: chunk.count)))",
                arguments: [signature] + StatementArguments(chunk))
            while let row = try found.next() {
                guard try Self.append(row, dimension: header.dimension, to: &records) else { throw Unusable() }
                added += 1
            }
            if records.count >= Self.writeBytes || start + 500 >= photos.count {
                try Self.write(records, to: descriptor, at: offset)
                offset += records.count
                records.removeAll(keepingCapacity: true)
            }
        }
        guard added == photos.count else { throw Unusable() }
        // The records reach the disk before the header that counts them: a header never counts bytes a power cut lost.
        try Self.settle(descriptor)
    }

    /// A new file with every vector of the model, put in the old one's place in one step. Nil, and no file, without any.
    private func replaced(mark: Int64, signature: String, db: Database) throws -> VectorMapping? {
        let descriptor = open(incoming, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw Unusable() }
        defer { close(descriptor) }
        var dimension = 0, count = 0, offset = Header.size
        do {
            var records = Data(capacity: Self.writeBytes + 4_096)
            let rows = try Row.fetchCursor(db, sql: Self.vectors, arguments: [signature])
            while let row = try rows.next() {
                if dimension == 0 { dimension = try row.withUnsafeData(atIndex: 2) { ($0?.count ?? 0) / MemoryLayout<Float16>.size } }
                guard dimension > 0, try Self.append(row, dimension: dimension, to: &records) else { throw Unusable() }
                count += 1
                if records.count >= Self.writeBytes {
                    try Self.write(records, to: descriptor, at: offset)
                    offset += records.count
                    records.removeAll(keepingCapacity: true)
                }
            }
            // Without a vector there is no file: the old one, of vectors the index no longer has, goes too.
            guard count > 0 else {
                unlink(incoming)
                unlink(path)
                return nil
            }
            try Self.write(records, to: descriptor, at: offset)
            try Header(dimension: dimension, count: count, mark: mark, digest: digest).write(to: descriptor)
            try Self.settle(descriptor)
            Self.keepPrivate(incoming)
            guard rename(incoming, path) == 0 else { throw Unusable() }
        } catch {
            unlink(incoming)
            throw error
        }
        return try VectorMapping(descriptor: descriptor, header: Header(dimension: dimension, count: count, mark: mark, digest: digest), continuing: nil)
    }

    /// Each vector of a model with its photo's row and the token of the write that stored it.
    private static let vectors = """
        SELECT embedding.photoID, COALESCE(vector_token.token, 0), embedding.vector
        FROM embedding LEFT JOIN vector_token ON vector_token.signature = embedding.signature AND vector_token.photoID = embedding.photoID
        WHERE embedding.signature = ?
        """

    /// How much of a new file is gathered before it is written.
    private static let writeBytes = 4 * 1_048_576

    /// One record: the photo's row, the token of the write that stored its vector, and the vector as the index holds it.
    private static func append(_ row: Row, dimension: Int, to records: inout Data) throws -> Bool {
        let photo: Int64 = row[0], token: Int64 = row[1]
        return try row.withUnsafeData(atIndex: 2) { vector in
            guard let vector, vector.count == dimension * MemoryLayout<Float16>.size else { return false }
            withUnsafeBytes(of: photo) { records.append(contentsOf: $0) }
            withUnsafeBytes(of: token) { records.append(contentsOf: $0) }
            records.append(vector)
            return true
        }
    }

    private static func write(_ data: Data, to descriptor: Int32, at offset: Int) throws {
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = pwrite(descriptor, bytes.baseAddress! + written, bytes.count - written, off_t(offset + written))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Unusable() }
                written += count
            }
        }
    }

    /// What was written is on the disk, in order, before anything written after this.
    private static func settle(_ descriptor: Int32) throws {
        guard fcntl(descriptor, F_BARRIERFSYNC) == 0 || fsync(descriptor) == 0 else { throw Unusable() }
    }

    /// The file holds photo rows and vectors: out of backups on every platform, since it can be made again, and
    /// readable while the device is locked, as the index it is read with.
    private static func keepPrivate(_ path: String) {
        var url = URL(filePath: path), values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        #if os(iOS) || os(visionOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
        #endif
    }

    /// The lock file's descriptor, locked for this caller alone; closing it lets go. Nil after `tries` waits of 5 ms
    /// for another holder, or when the file cannot be opened.
    private static func lock(_ path: String, tries: Int) -> Int32? {
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { return nil }
        var waited = 0
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            waited += 1
            guard errno == EWOULDBLOCK || errno == EINTR, waited < tries else {
                close(descriptor)
                return nil
            }
            usleep(5_000)
        }
        return descriptor
    }

    /// What the file says of itself, in its first bytes: `poolvec1`, the vectors' length, how many records follow,
    /// the index's mark when they were all it held, and the SHA-256 of the model's signature.
    struct Header {
        static let size = 64
        private static let magic = Array("poolvec1".utf8)

        let dimension: Int
        let count: Int
        let mark: Int64
        let digest: [UInt8]

        /// A record's bytes: the row, the token, the vector.
        var stride: Int { VectorMapping.vectorOffset + dimension * MemoryLayout<Float16>.size }

        init(dimension: Int, count: Int, mark: Int64, digest: [UInt8]) {
            self.dimension = dimension
            self.count = count
            self.mark = mark
            self.digest = digest
        }

        /// Nil unless the file is one of this model's with every record its header counts.
        init?(reading descriptor: Int32, digest: [UInt8]) {
            var bytes = [UInt8](repeating: 0, count: Self.size)
            guard pread(descriptor, &bytes, Self.size, 0) == Self.size, Array(bytes[0..<8]) == Self.magic, Array(bytes[32..<64]) == digest else { return nil }
            dimension = Int(bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) })
            count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: Int64.self) })
            mark = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: Int64.self) }
            self.digest = digest
            var status = stat()
            guard dimension > 0, count >= 0, fstat(descriptor, &status) == 0, Int(status.st_size) >= Self.size + count * stride else { return nil }
        }

        func write(to descriptor: Int32) throws {
            var bytes = Data(Self.magic)
            withUnsafeBytes(of: UInt32(dimension)) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(0)) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: Int64(count)) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: mark) { bytes.append(contentsOf: $0) }
            bytes.append(contentsOf: digest)
            try VectorFile.write(bytes, to: descriptor, at: 0)
        }
    }
}

/// The records of a vector file in memory, as they were when the index's mark was `mark`. The pages are the
/// file's own, read when a search touches them, and let go with the mapping.
// Unchecked: nothing writes through its pointers, and the slots are behind a lock.
final class VectorMapping: @unchecked Sendable {
    static let vectorOffset = 2 * MemoryLayout<Int64>.size

    let count: Int
    let dimension: Int
    let mark: Int64
    private let memory: Memory
    private let slots = Mutex<[Int64: Int]?>(nil)

    var stride: Int { Self.vectorOffset + dimension * MemoryLayout<Float16>.size }
    var records: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: memory.base + VectorFile.Header.size, count: count * stride) }

    /// `earlier` is a mapping this store held before: when it is of the same file, which only ever grows, the slots
    /// it worked out are still those photos' slots.
    init(descriptor: Int32, header: VectorFile.Header, continuing earlier: VectorMapping?) throws {
        count = header.count
        dimension = header.dimension
        mark = header.mark
        let length = VectorFile.Header.size + header.count * header.stride
        guard let earlier, earlier.memory.isFile(descriptor), earlier.count <= count else {
            memory = try Memory(descriptor: descriptor, length: length)
            return
        }
        // The file grew into the room mapped after it: the pages a search has already touched stay mapped.
        memory = length <= earlier.memory.length ? earlier.memory : try Memory(descriptor: descriptor, length: length)
        guard var known = earlier.slots.withLock({ $0 }) else { return }
        for slot in earlier.count..<count { known[rowID(at: slot)] = slot }
        slots.withLock { $0 = known }
    }

    func rowID(at slot: Int) -> Int64 { records.loadUnaligned(fromByteOffset: slot * stride, as: Int64.self) }
    func token(at slot: Int) -> Int64 { records.loadUnaligned(fromByteOffset: slot * stride + MemoryLayout<Int64>.size, as: Int64.self) }

    /// Each photo row's slot, made once when a search first asks which slot a photo has.
    var slotsByRow: [Int64: Int] {
        slots.withLock { slots in
            if let slots { return slots }
            var made = [Int64: Int](minimumCapacity: count)
            for slot in 0..<count { made[rowID(at: slot)] = slot }
            slots = made
            return made
        }
    }

    private final class Memory {
        let base: UnsafeMutableRawPointer
        let length: Int
        private let device: dev_t
        private let node: ino_t

        /// Maps `length` bytes of the file and room for a quarter more, at least 4 MB: a file that grows, as it
        /// does through a pass, is not mapped again at every search. Nothing past the file's end is ever read.
        init(descriptor: Int32, length: Int) throws {
            let roomy = length + max(length / 4, 4 * 1_048_576)
            var status = stat()
            guard fstat(descriptor, &status) == 0, let mapped = mmap(nil, roomy, PROT_READ, MAP_SHARED, descriptor, 0), mapped != MAP_FAILED else { throw VectorFile.Unusable() }
            base = mapped
            self.length = roomy
            (device, node) = (status.st_dev, status.st_ino)
        }

        func isFile(_ descriptor: Int32) -> Bool {
            var status = stat()
            return fstat(descriptor, &status) == 0 && status.st_dev == device && status.st_ino == node
        }

        deinit { munmap(base, length) }
    }
}
