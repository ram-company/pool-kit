public import CoreGraphics
public import Foundation
@_spi(PoolCLI) public import PoolCategories
public import PoolFaces
@_spi(PoolCLI) public import PoolPlaces
public import PoolSearch
public import PoolSources

/// What a pass writes to and reads from an index, split by job, and what a search text can name in it. Each job works
/// on rows: an index's own ids for its photos, valid for the index that gave them.
@_spi(PoolCLI) public protocol IndexStore<Failure>: LibrarySyncing, EmbeddingIndex, PlaceIndex, TextIndex, CreatorIndex, CategoryIndex,
    FaceIndex, DescriptionIndex, QueryNameIndex, WatchIndex {
    /// Ends this store's writing for good, at once: a write under way is rolled back, a wait for
    /// another writer ends, and every later write fails as cancelled. A pass told to stop calls it.
    func stopWriting()
    /// Stills matching `query`, read or not, newest first, after `cursor`: what a job asked for the newest photos counts.
    func stillsNewestFirst(_ query: PhotoQuery, after cursor: PendingCursor?, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)]
}

@_spi(PoolCLI) extension IndexStore {
    /// A store that writes nothing to a shared file has nothing to stop.
    public func stopWriting() { }
}

/// Makes the index hold what each source lists: photos, albums and the faces a source names.
@_spi(PoolCLI) public protocol LibrarySyncing<Failure>: Sendable {
    associatedtype Failure: Error
    /// The slow-to-read details of one source's photos, by id, so a sync can skip reading them again.
    func storedDetails(source: String) throws(Failure) -> [String: StoredDetails]
    /// Inserts new photos, updates changed ones and deletes those the source no longer lists. `position`
    /// is where the source's history of changes stood when it was listed, saved in the same commit; nil forgets one.
    /// `saved` hears the rows done and in all, every `LibrarySaving.batch` rows and at the end.
    func sync(_ records: [PhotoRecord], source: String, position: Data?, saved: LibrarySaving) throws(Failure) -> SyncSummary
    /// Where the source's history stood at the last saved listing or changes; nil when none is saved.
    func changePosition(source: String) throws(Failure) -> Data?
    /// Writes what changed since the saved position, and the position they end at, in one commit. Nil,
    /// with nothing written, when the index would not hold `changes.total` photos of the source afterwards.
    func apply(_ changes: SourceChanges, source: String) throws(Failure) -> SyncSummary?
    /// After a sync from a listing that read every photo's details.
    func markDetailsRead(source: String) throws(Failure)
    /// The ids of one source's photos the index holds.
    func photoIDs(source: String) throws(Failure) -> Set<String>
    /// Deletes one source's photos that are not among `ids` and everything read from them (vectors,
    /// text, faces, album memberships), then the albums that lost every photo and the places no photo
    /// is at any more. The rows are gone; their bytes may stay in the file's free pages until SQLite
    /// reuses them. Returns how many photos went.
    func keepOnly(_ ids: Set<String>, source: String) throws(Failure) -> Int
    /// With `keepingPeople`, person albums stay as they are: the source could not read its people this time.
    /// `saved` hears the album photos done and in all, as `sync` does.
    func syncAlbums(_ albums: [PhotoAlbum], source: String, keepingPeople: Bool, saved: LibrarySaving) throws(Failure)
    func syncNamedFaces(_ faces: [NamedFace], source: String) throws(Failure)
    /// Regroups every dated photo into events. `grouped` hears the photos done and in all, as `sync` does.
    func rebuildEvents(grouped: LibrarySaving) throws(Failure)
    /// Settles photos a first listing has read before it ends: inserts those the index lacks and updates those that
    /// changed, as `sync` does, and removes nothing, since only a whole listing says what is gone. `reach`, when
    /// given, is saved in the same commit as how far the listing has got.
    func addListed(_ records: [PhotoRecord], source: String, reach: ListingReach.Open?) throws(Failure) -> ListedSummary
    /// How much of a source's photos the index has been told of.
    func listingReach(source: String) throws(Failure) -> ListingReach
}

/// How far the listing of a source has got into the index.
@_spi(PoolCLI) public enum ListingReach: Sendable, Hashable {
    /// No listing of the source has saved anything.
    case none
    /// A first listing is under way, or was cut short: the index holds what it read so far.
    case open(Open)
    /// A whole listing has been saved: the index held every photo of the source then, and passes keep it so.
    case whole

    /// Where a first listing that reads newest first stands.
    public struct Open: Sendable, Hashable {
        /// Every photo taken after this is in the index; nil when the listing cannot say, which reads as none yet.
        public var after: Date?
        /// How many photos the source counted before it listed them; nil when it cannot count ahead.
        public var expected: Int?

        public init(after: Date?, expected: Int?) {
            self.after = after
            self.expected = expected
        }
    }

    /// Whether the index holds every photo of the source taken on or after `date`, as of the listing.
    public func covers(from date: Date) -> Bool {
        switch self {
        case .none: false
        case .open(let open): open.after.map { $0 < date } ?? false
        case .whole: true
        }
    }
}

/// What `addListed` did.
@_spi(PoolCLI) public struct ListedSummary: Sendable, Hashable {
    public var inserted: Int
    public var updated: Int
    /// The rows whose pixels changed, with the signature they have now: a vector made from the pixels before is not theirs.
    public var repixeled: [Int64: String]

    public init(inserted: Int = 0, updated: Int = 0, repixeled: [Int64: String] = [:]) {
        self.inserted = inserted
        self.updated = updated
        self.repixeled = repixeled
    }
}

/// Hears how far a save is: rows done and in all.
@_spi(PoolCLI) public struct LibrarySaving: Sendable {
    /// Rows between two reports: on an iPad Pro (M1) a batch of photos saved in about half a second.
    public static let batch = 1_000

    let report: @Sendable (_ done: Int, _ total: Int) -> Void

    public init(_ report: @escaping @Sendable (_ done: Int, _ total: Int) -> Void) {
        self.report = report
    }

    public static var ignored: LibrarySaving { LibrarySaving { _, _ in } }

    /// Reports at the first row, every batch and the last.
    public func row(_ done: Int, of total: Int) {
        if done == 0 || done == total || done % Self.batch == 0 { report(done, total) }
    }
}

@_spi(PoolCLI) extension LibrarySyncing {
    /// A listing from a source that keeps no history of its changes.
    public func sync(_ records: [PhotoRecord], source: String) throws(Failure) -> SyncSummary {
        try sync(records, source: source, position: nil, saved: .ignored)
    }
}

/// The vectors of the model the index was opened with: photos waiting for one, and what a pass made.
@_spi(PoolCLI) public protocol EmbeddingIndex<Failure>: Sendable {
    associatedtype Failure: Error
    /// Photos of `sources` (every source when nil) without a vector, newest first, after `cursor`.
    func pendingEmbeddings(from sources: Set<String>?, after cursor: PendingCursor?, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)]
    /// `pendingEmbeddings(from:after:limit:)` among the photos `query`'s filters leave in. Only the box of a region
    /// is tested: the caller checks the region itself.
    func pendingEmbeddings(matching query: PhotoQuery, from sources: Set<String>?, after cursor: PendingCursor?, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)]
    /// Videos of `sources` (every source when nil) matching `query` whose frames are not indexed yet,
    /// newest first. Only the box of a region is tested: the caller checks the region itself.
    func pendingFrames(_ query: PhotoQuery, from sources: Set<String>?, after cursor: PendingCursor?, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)]
    func saveEmbeddings(_ vectors: [(rowID: Int64, vector: [Float])], failures: [(rowID: Int64, reason: String)]) throws(Failure)
    /// No lane could load the photo: it is stored as a failure no model can get past.
    func markUnavailable(_ rowID: Int64) throws(Failure)
    /// Each video's frames and its done mark commit together.
    func saveFrames(_ videos: [(rowID: Int64, frames: [(time: Double, vector: [Float])])]) throws(Failure)
    func markFramesUnreadable(_ rowID: Int64) throws(Failure)
    /// Lets photos that failed with this model, and unreadable videos, try again.
    func clearFailures() throws(Failure)
    func progress() throws(Failure) -> IndexProgress
    /// The photos left to embed with this model, exact and cheaper than `progress()`: a pass asks it
    /// before every listing and to learn whether it has anything to do.
    func remaining() throws(Failure) -> Int
}

@_spi(PoolCLI) extension EmbeddingIndex {
    /// From `progress()`, which may count a photo twice, so a zero is checked against the pending query.
    public func remaining() throws(Failure) -> Int {
        let counted = try progress().remaining
        guard counted == 0 else { return counted }
        return try pendingEmbeddings(from: nil, after: nil, limit: 1).isEmpty ? 0 : 1
    }

    public func pendingEmbeddings(after cursor: PendingCursor?, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        try pendingEmbeddings(from: nil, after: cursor, limit: limit)
    }

    /// A store that cannot filter its pending photos has none to put first: a pass then starts with the newest.
    public func pendingEmbeddings(matching query: PhotoQuery, from sources: Set<String>?, after cursor: PendingCursor?, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        []
    }

    public func pendingFrames(_ query: PhotoQuery, after cursor: PendingCursor?, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        try pendingFrames(query, from: nil, after: cursor, limit: limit)
    }
}

/// Each located photo's place.
@_spi(PoolCLI) public protocol PlaceIndex<Failure>: Sendable {
    associatedtype Failure: Error
    /// Located photos without a place yet.
    func unplacedPhotos() throws(Failure) -> [(rowID: Int64, location: Coordinate)]
    /// A photo near no place gets nil, so it is not looked up again until its location changes.
    func savePlaces(_ assignments: [(rowID: Int64, place: Places.Place?)]) throws(Failure)
}

/// The text read in each still.
@_spi(PoolCLI) public protocol TextIndex<Failure>: Sendable {
    associatedtype Failure: Error
    /// Stills matching `query` whose text has not been read, by row.
    func pendingText(_ query: PhotoQuery, after rowID: Int64, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord)]
    /// Empty text means the still has none.
    func saveText(_ results: [(rowID: Int64, text: String)]) throws(Failure)
    /// Of `rows`, the stills whose text has not been read, so another job that loads them can read it too.
    func unreadText(among rows: [Int64]) throws(Failure) -> Set<Int64>
    /// Whether any still's text has been read, with or without words found: the app reads text.
    func hasReadText() throws(Failure) -> Bool
    /// Stills matching `query` whose text has not been read, newest first, after `cursor`.
    func pendingTextNewestFirst(_ query: PhotoQuery, after cursor: PendingCursor?, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)]
}

@_spi(PoolCLI) extension TextIndex {
    /// A store that cannot page by date pages by row; every unread still is still met once.
    public func pendingTextNewestFirst(_ query: PhotoQuery, after cursor: PendingCursor?, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        try pendingText(query, after: cursor?.rowID ?? 0, limit: limit).map { ($0.rowID, $0.record, PendingCursor(creationDate: 0, rowID: $0.rowID)) }
    }

    /// A store that cannot say has no text read alongside another job.
    public func unreadText(among rows: [Int64]) throws(Failure) -> Set<Int64> { [] }
    public func hasReadText() throws(Failure) -> Bool { false }
}

/// The app that made each still.
@_spi(PoolCLI) public protocol CreatorIndex<Failure>: Sendable {
    associatedtype Failure: Error
    /// Stills matching `query` whose creator is unread at `depth`: 1, looked for in originals on
    /// this Mac; 2, read for good.
    func pendingCreators(_ query: PhotoQuery, depth: Int, after rowID: Int64, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord)]
    /// A found creator is final; a miss records how far the look went.
    func saveCreators(_ results: [(rowID: Int64, creator: String?)], depth: Int) throws(Failure)
}

/// Each photo's auto album, under the version of the labelers that gave it.
@_spi(PoolCLI) public protocol CategoryIndex<Failure>: Sendable {
    associatedtype Failure: Error
    /// Photos with a vector and no label of `version` after row `rowID`, by row; with `screenshotsOnly`, screenshots alone.
    func pendingCategories(version: String, screenshotsOnly: Bool, after rowID: Int64, limit: Int) throws(Failure) -> [(rowID: Int64, isScreenshot: Bool, vector: [Float])]
    func saveCategories(_ labels: [(rowID: Int64, label: PoolCategories.CategoryLabel)], version: String) throws(Failure)
}

/// The faces a face model found in each still.
@_spi(PoolCLI) public protocol FaceIndex<Failure>: Sendable {
    associatedtype Failure: Error
    /// Stills matching `query` that no pass of this model and revision has read, newest first, after `cursor`.
    func pendingFaces(
        _ query: PhotoQuery, source: String, revision: String, after cursor: PendingCursor?, limit: Int,
    ) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)]
    func pendingFaceCount(_ query: PhotoQuery, source: String, revision: String) throws(Failure) -> Int
    func saveFaces(_ results: [(rowID: Int64, faces: [FoundFace])], source: String, revision: String) throws(Failure)
}

@_spi(PoolCLI) extension FaceIndex {
    public func pendingFaceCount(_ query: PhotoQuery, source: String, revision: String) throws(Failure) -> Int {
        var count = 0
        var cursor: PendingCursor?
        while true {
            let rows = try pendingFaces(query, source: source, revision: revision, after: cursor, limit: 1024)
            guard let last = rows.last else { return count }
            count += rows.count { query.containsRegion($0.record) }
            cursor = last.cursor
        }
    }
}

/// What a describer wrote about each still.
@_spi(PoolCLI) public protocol DescriptionIndex<Failure>: Sendable {
    associatedtype Failure: Error
    /// Stills matching `query` that `describer` has not described, with any text read in them.
    func pendingDescriptions(_ query: PhotoQuery, describer: String, after rowID: Int64, limit: Int) throws(Failure) -> [(rowID: Int64, record: PhotoRecord, text: String?)]
    func saveDescriptions(_ results: [(rowID: Int64, text: String)], describer: String) throws(Failure)
}

/// What a host's people code reads and writes in an index: faces and their vectors, the people a
/// source names, and the face groups with what they were made from. Not used by a pass.
@_spi(PoolCLI) public protocol PeopleIndex<Failure>: Sendable {
    associatedtype Failure: Error
    /// The first of `sources` with any face vector, at the revision most of its vectors have.
    func faceSource(among sources: [String]) throws(Failure) -> (source: String, revision: String)?
    /// The model the groups are made from: the stored grouping's, or a `preferred` known model's once it
    /// has vectors and, at a new revision of the stored model, at least as many as the stored one; with
    /// nothing usable stored, the first of the `known` models that has vectors.
    func groupingSource(known: [String], preferring preferred: (source: String, revision: String)?) throws(Failure) -> (source: String, revision: String)?
    /// A few numbers that change whenever the faces or the vectors of a model do.
    func faceFingerprint(source: String, revision: String) throws(Failure) -> String
    /// Every face, saying whether it has a vector of `source` at `revision`.
    func faces(source: String?, revision: String?) throws(Failure) -> [FaceRecord]
    /// The vectors of `source` at `revision` for the faces `keep` lets in.
    func faceVectorRows(source: String, revision: String, keep: (Int64) -> Bool) throws(Failure) -> FaceVectorRows
    func faceGroups() throws(Failure) -> [Int64: Int]
    /// Replaces the grouping, with what it was made from.
    func saveFaceGroups(_ groups: [Int64: Int], state: [String: String]) throws(Failure)
    func peopleState() throws(Failure) -> [String: String]
    func namedFaces() throws(Failure) -> [(photoRow: Int64, face: NamedFace)]
    /// People a source names, with the rows of their photos.
    func namedPeople() throws(Failure) -> [(id: String, name: String, isOwner: Bool, photoRows: [Int64])]
    /// For each photo in an album of one of `kinds`, the album ids it is in.
    func photoLabels(kinds: [String]) throws(Failure) -> [Int64: Set<String>]
    func photoRows(ids: [String]) throws(Failure) -> [String: Int64]
    func faceProgress() throws(Failure) -> FaceProgress
}

/// What a host's library changes read in an index, and the change projected on it at once.
@_spi(PoolCLI) public protocol LibraryIndex<Failure>: Sendable {
    associatedtype Failure: Error
    func albums() throws(Failure) -> [AlbumSummary]
    /// The one album, not a person's, with this id or title.
    func album(named name: String) throws(Failure) -> AlbumSummary
    func photoIDs(inAlbum album: String, source: String) throws(Failure) -> [String]
    /// Brings the index's rows in line with a change the source made.
    func project(_ change: LibraryChange, _ outcome: ChangeOutcome, source: String) throws(Failure)
}

/// What one source's sync changed.
@_spi(PoolCLI) public struct SyncSummary: Sendable, Hashable, Codable {
    public var inserted: Int
    public var updated: Int
    public var deleted: Int
    public var total: Int

    public init(inserted: Int, updated: Int, deleted: Int, total: Int) {
        self.inserted = inserted
        self.updated = updated
        self.deleted = deleted
        self.total = total
    }
}

/// Where a pass over pending photos has got to: newest first, then by row.
@_spi(PoolCLI) public struct PendingCursor: Sendable, Hashable {
    public var creationDate: Double
    public var rowID: Int64

    public init(creationDate: Double, rowID: Int64) {
        self.creationDate = creationDate
        self.rowID = rowID
    }
}

/// Face vectors of one model at one revision, row by row, for grouping.
@_spi(PoolCLI) public struct FaceVectorRows: Sendable {
    public var ids: [Int64]
    public var dimension: Int
    /// `ids.count * dimension` values.
    public var values: [Float]

    public init(ids: [Int64], dimension: Int, values: [Float]) {
        self.ids = ids
        self.dimension = dimension
        self.values = values
    }
}

/// Reads the text visible in a photo.
@_spi(PoolCLI) public protocol TextReading: Sendable {
    /// The short side photos are read at.
    var shortSide: CGFloat { get }
    /// Lines of text, top to bottom; empty when there is none, nil when reading failed.
    func text(in image: CGImage) async -> String?
}

/// Place names for a pass. Asked at every pass, since names can be installed while an indexer runs.
@_spi(PoolCLI) public protocol PlaceLookupLoading<Failure>: Sendable {
    associatedtype Failure: Error
    var isInstalled: Bool { get }
    /// Asked only when photos wait for a place: loading the names takes a second or two.
    func lookup() throws(Failure) -> any PlaceLookup
}
