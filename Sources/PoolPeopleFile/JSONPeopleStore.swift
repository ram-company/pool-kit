import Darwin
public import Foundation
@_spi(PoolCLI) public import PoolPeople

/// The people record as one JSON file, readable by the person alone; the host picks the folder (`fileURL(in:)`).
@_spi(PoolCLI) public struct JSONPeopleStore: PeopleStore {
    public var url: URL

    static let fileName = "people.json"
    static let lockSuffix = ".lock"
    static let partialSuffix = ".partial"
    /// Every file the store writes beside the record, the record included.
    static let files = [fileName, fileName + lockSuffix, fileName + partialSuffix]

    public init(url: URL) {
        self.url = url
    }

    /// Where the record lives in `folder`.
    public static func fileURL(in folder: URL) -> URL {
        folder.appending(path: fileName)
    }

    /// Whether the store writes a file called `name` beside the record, the record included.
    public static func writes(_ name: String) -> Bool {
        files.contains(name)
    }

    public func load() throws(PeopleError) -> PeopleRecord {
        guard FileManager.default.fileExists(atPath: url.path) else { return PeopleRecord() }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let record = try decoder.decode(PeopleRecord.self, from: Data(contentsOf: url))
            guard record.format == PeopleRecord.currentFormat else {
                throw PeopleError.storeUnreadable("\(url.path) is \(record.format), which this pool does not read")
            }
            // Never repaired here: a file that contradicts itself is the person's to look at, not pool's to guess about.
            if let problem = record.inconsistency { throw PeopleError.storeUnreadable("\(url.path): \(problem)") }
            return record
        } catch let error as PeopleError {
            throw error
        } catch {
            // Never an empty record: saving over a file that could not be read would lose every name.
            throw .storeUnreadable("\(url.path): \(error.localizedDescription)")
        }
    }

    public func save(_ record: PeopleRecord, replacing revision: Int) throws(PeopleError) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw .unwritable("Could not write \(url.path): \(error.localizedDescription)")
        }
        // Held from the check to the rename, so no other process can save in between.
        let lock = open(url.path + Self.lockSuffix, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw .unwritable("Could not lock \(url.path)") }
        defer { close(lock) }
        // A writer holds the lock for milliseconds; one that is stopped must not hang every other command.
        var locked = flock(lock, LOCK_EX | LOCK_NB) == 0
        for _ in 0..<100 where !locked {
            usleep(20_000)
            locked = flock(lock, LOCK_EX | LOCK_NB) == 0
        }
        guard locked else { throw .locked("\(url.path) is locked by another pool that is not finishing; try again") }
        defer { flock(lock, LOCK_UN) }
        // Only the stored revision is checked: advancing `record.revision` is the caller's (`apply` does it).
        guard try load().revision == revision else { throw .changed }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(record) else { throw .unwritable("The people file could not be encoded") }
        // Made private before it holds anything, then moved into place whole. Only the lock's holder
        // writes it, so one left by a crash is simply replaced.
        let partial = url.path + Self.partialSuffix
        unlink(partial)
        let file = open(partial, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw .unwritable("Could not write \(partial)") }
        let written = data.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
        let synced = fsync(file)
        close(file)
        guard written == data.count, synced == 0, rename(partial, url.path) == 0 else {
            unlink(partial)
            throw .unwritable("Could not write \(url.path)")
        }
        // The rename itself is in the folder: without this a power cut could bring the old file back.
        let folder = open(url.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        if folder >= 0 {
            fsync(folder)
            close(folder)
        }
    }
}
