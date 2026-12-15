import Darwin
public import Foundation
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) public import PoolSearch
import PoolSources
import Synchronization

/// Work a call started and has not finished, kept on disk so reopening the app or a background wake can go
/// on with it after a kill, a crash or a dead battery.
public struct UnfinishedWork: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Hashable, Codable {
        /// `index()` or `indexContinuingInBackground(title:subtitle:)`; `keepsCurrent`'s passes, which skip iCloud, write none.
        case index
        /// `readText(in:)` or `readText(in:newest:)`, over `scope`.
        case text
        /// `readFaces(in:)` or `readFaces(in:newest:)`, over `scope`.
        case faces
    }

    public var kind: Kind
    /// The photos the job covers; nil for a pass, which covers the library.
    public var scope: PhotoQuery?
    /// How many of `scope`'s newest photos the job reads, as the call asked, counted again when it goes on; nil for all of them.
    public var newest: Int?
    /// For a pass, the photos it was asked to embed first (`index(startingWith:)`): the pass that goes on with it
    /// starts with them too. Nil for the newest first, and for a job that is not a pass.
    public var startingWith: PhotoQuery?
    public var started: Date

    public init(kind: Kind, scope: PhotoQuery? = nil, newest: Int? = nil, startingWith: PhotoQuery? = nil, started: Date) {
        self.kind = kind
        self.scope = scope
        self.newest = newest
        self.startingWith = startingWith
        self.started = started
    }
}

/// The start order a pass last wrote into its entry, so it writes the entry again only when a call names other photos.
final class NotedStart: Sendable {
    private let order: Mutex<PhotoQuery?>

    init(_ order: PhotoQuery?) {
        self.order = Mutex(order)
    }

    var value: PhotoQuery? { order.withLock { $0 } }

    /// Has `write` store `asked` when it differs from what is noted, and notes it only once stored: a write that fails
    /// is tried again at the next page. Held across the write, so of two askers the later order is the one on disk.
    func note(_ asked: PhotoQuery?, _ write: (PhotoQuery?) -> Bool) {
        order.withLock { noted in
            guard noted != asked, write(asked) else { return }
            noted = asked
        }
    }
}

extension UnfinishedWork {
    /// Whether it covers the whole library: no filter and no count. A face job over it still leaves screenshots out.
    var coversLibrary: Bool { (scope ?? PhotoQuery()).jobFilters == PhotoQuery() && newest == nil }
}

extension PhotoQuery {
    /// Refuses the photos no job is run over: filters that cancel each other out, and a filter by person, as `byPerson` says.
    func requireJobScope(byPerson refusal: String) throws(PhotoIndexError) {
        do throws(QueryError) {
            try requireNoConflicts()
            try requireReadableFilters()
        } catch {
            throw .search(.invalidQuery(error))
        }
        guard people.isEmpty else { throw .notSupported(refusal) }
    }
}

extension PhotoQuery {
    /// The query as a job reads it: its filters, without the texts, order and paging no job uses.
    var jobFilters: PhotoQuery {
        var filters = self
        let unset = PhotoQuery()
        (filters.texts, filters.textMatch, filters.hybrid) = (unset.texts, unset.textMatch, unset.hybrid)
        (filters.sort, filters.limit, filters.offset, filters.allowPartial) = (unset.sort, unset.limit, unset.offset, unset.allowPartial)
        return filters
    }
}

/// What a text or face job was asked to read. A job's entry in `unfinished` is made only from one, and making one
/// refuses what no job can read, so a call that is refused never replaces the unfinished job of its kind.
struct ReadingRequest: Sendable {
    let kind: UnfinishedWork.Kind
    let query: PhotoQuery
    let newest: Int?
    /// What the kind reads, in the words of its refusals.
    private let subject: String

    static func text(in query: PhotoQuery, newest: Int?) throws(PhotoIndexError) -> ReadingRequest {
        try ReadingRequest(.text, "text", in: query, newest: newest, byPerson: "Filtering by person is not built yet.")
    }

    static func faces(in query: PhotoQuery, newest: Int?) throws(PhotoIndexError) -> ReadingRequest {
        try ReadingRequest(.faces, "faces", in: query, newest: newest, byPerson: "Reading the faces of photos chosen by person is not built yet.")
    }

    private init(_ kind: UnfinishedWork.Kind, _ subject: String, in query: PhotoQuery, newest: Int?, byPerson: String) throws(PhotoIndexError) {
        if let newest, newest < 1 { throw .search(.invalidQuery(.limitOutOfRange(newest))) }
        try query.requireJobScope(byPerson: byPerson)
        (self.kind, self.subject, self.query, self.newest) = (kind, subject, query, newest)
    }

    /// `query` with its names settled against `store`: refused when it names what the index does not hold, or a
    /// source other than `library`, whose photos would otherwise read as a library with nothing left to read.
    func scope(in store: OpenedIndex, of library: any AssetSource) throws(PhotoIndexError) -> PhotoQuery {
        let scope: PhotoQuery
        do throws(IndexError) { scope = try store.settled(query) } catch { throw .index(error) }
        guard scope.sources.isEmpty || scope.sources.contains(library.id) else {
            throw .notSupported("Reading the \(subject) of a source other than the config's photo library is not built yet.")
        }
        return scope
    }

    /// Notes the job as started, in place of the unfinished one of its kind: only once `scope(in:of:)` has let it through.
    /// Nil, with nothing written, when the unfinished one covers the library and so this job's photos too: that one
    /// stays owed, and reads them if this job is cut short. Any other unfinished job of the kind gives way to this
    /// one, the later asked, since `unfinished` holds one entry per kind.
    func begin(in intents: WorkIntents) -> UnfinishedWork? {
        let work = UnfinishedWork(kind: kind, scope: query, newest: newest, started: .now)
        // The face job over the library leaves screenshots out, so it does not cover a call that asks for them.
        let isCovered = kind != .faces || !query.kinds.contains(.screenshot)
        if !work.coversLibrary, isCovered, intents.all.contains(where: { $0.kind == kind && $0.coversLibrary }) { return nil }
        intents.begin(work)
        return work
    }
}

/// The unfinished work of one index directory, one entry per kind. Each job keeps its own small file beside the
/// index, `unfinished-<kind>-<start>.json`, written before the job starts and removed once it ends well, so one that
/// stays says the job was cut short. A job only writes and removes its own file, so no two processes ever write
/// over each other and there is no lock to hold or wait on. Each write is whole and survives power loss.
struct WorkIntents: Sendable {
    static let prefix = "unfinished-"

    let directory: URL

    init(directory: URL) {
        self.directory = directory.standardizedFileURL
    }

    /// What is unfinished now, oldest first, the newest entry of each kind. Each entry is read on its own, so a file
    /// this version cannot read is left out, and one an older version wrote gets defaults for fields added since.
    var all: [UnfinishedWork] {
        let work = records().map(\.work) + olderEntries().filter { !isRetired($0) }
        let newest = Dictionary(work.map { ($0.kind, $0) }) { $0.started >= $1.started ? $0 : $1 }
        return newest.values.sorted { $0.started < $1.started }
    }

    /// The one file older versions kept every entry in. Only read: a job that begins retires the entry of its kind
    /// with a marker file of its own, so no stale snapshot of the shared file can ever bring an entry back.
    var file: URL { directory.appending(path: Self.olderFileName) }
    static let olderFileName = "unfinished.json"
    private static let retiredPrefix = "unfinished-retired-"

    private func olderEntries() -> [UnfinishedWork] {
        guard let data = try? Data(contentsOf: file),
              let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = stored["work"] as? [Any]
        else { return [] }
        return entries.compactMap(Self.entry)
    }

    private func retiredMarker(for work: UnfinishedWork) -> URL {
        directory.appending(path: "\(Self.retiredPrefix)\(work.kind.rawValue)-\(Self.stamp(work)).json")
    }

    private func isRetired(_ work: UnfinishedWork) -> Bool {
        FileManager.default.fileExists(atPath: retiredMarker(for: work).path)
    }

    /// An entry an older version wrote has no key for a scope field added since: it gets that field's default.
    private static func entry(_ value: Any) -> UnfinishedWork? {
        guard var entry = value as? [String: Any] else { return nil }
        if let scope = entry["scope"] as? [String: Any] {
            entry["scope"] = defaultScope().merging(scope) { $1 }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
        return try? JSONDecoder().decode(UnfinishedWork.self, from: data)
    }

    private static func defaultScope() -> [String: Any] {
        (try? JSONEncoder().encode(PhotoQuery())).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
    }

    private static func stamp(_ work: UnfinishedWork) -> String {
        String(work.started.timeIntervalSinceReferenceDate.bitPattern, radix: 16)
    }

    /// Notes `work` as started, replacing an entry of its kind, and says whether it was written. Its own file is written
    /// first and the older ones removed after, so a cut between the two leaves both, and the newer stands for the kind.
    @discardableResult
    func begin(_ work: UnfinishedWork) -> Bool {
        guard let data = try? JSONEncoder().encode(work), (try? DurableFile.write(data, to: file(for: work))) != nil else { return false }
        // By name, so a torn file of its kind goes too.
        let own = file(for: work).lastPathComponent, kind = "\(Self.prefix)\(work.kind.rawValue)-"
        for name in names() where name.hasPrefix(kind) && name != own { unlink(directory.appending(path: name).path) }
        for older in olderEntries() where older.kind == work.kind && !isRetired(older) { try? DurableFile.write(Data(), to: retiredMarker(for: older)) }
        return true
    }

    /// Removes `work`, its job having ended well; an entry another job wrote since stays.
    func end(_ work: UnfinishedWork) {
        if olderEntries().contains(work), !isRetired(work) { try? DurableFile.write(Data(), to: retiredMarker(for: work)) }
        guard unlink(file(for: work).path) == 0 else { return }
        DurableFile.syncFolder(of: file(for: work))
    }

    func file(for work: UnfinishedWork) -> URL {
        directory.appending(path: "\(Self.prefix)\(work.kind.rawValue)-\(Self.stamp(work)).json")
    }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix(Self.prefix) && !$0.hasPrefix(Self.retiredPrefix) && $0.hasSuffix(".json") }
    }

    private func records() -> [(file: URL, work: UnfinishedWork)] {
        names().compactMap { name in
            let file = directory.appending(path: name)
            return (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) }.flatMap(Self.entry).map { (file, $0) }
        }
    }
}

/// A small file written whole: a new file under another name, synced, renamed into place, and the folder
/// synced, so a power cut leaves either the old file or the new one.
enum DurableFile {
    static func write(_ data: Data, to file: URL) throws(PhotoIndexError) {
        let folder = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let partial = file.path + ".partial-\(UUID().uuidString)"
        let descriptor = open(partial, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .index(.io("Cannot write \(file.path)")) }
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        let synced = flush(descriptor)
        close(descriptor)
        guard written == data.count, synced == 0 else {
            unlink(partial)
            throw .index(.io("Cannot write \(file.path)"))
        }
        #if os(iOS) || os(visionOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: partial)
        #endif
        guard rename(partial, file.path) == 0 else {
            unlink(partial)
            throw .index(.io("Cannot write \(file.path)"))
        }
        syncFolder(of: file)
    }

    /// A rename or removal is in the folder: without this a power cut could bring the old entry back.
    static func syncFolder(of file: URL) {
        let folder = open(file.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        guard folder >= 0 else { return }
        _ = flush(folder)
        close(folder)
    }

    /// `fsync` leaves data in the drive's cache on Apple's systems; `F_FULLFSYNC` asks the drive to write it (fsync(2)).
    private static func flush(_ descriptor: Int32) -> Int32 {
        fcntl(descriptor, F_FULLFSYNC) == 0 ? 0 : fsync(descriptor)
    }
}
