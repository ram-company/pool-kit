@_spi(PoolCLI) public import PoolCategories
public import PoolFaces
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) public import PoolPlaces
public import PoolSearch
public import PoolSources
public import Foundation
import Synchronization

/// An index in memory, for a pass's tests: it keeps what each job writes, by row, and gives each job
/// its pending photos as an index on disk does. Of a query's filters it applies `sources` alone, and for the photos
/// a pass embeds first also dates, favourites and kinds; a region is the caller's to test, as on disk.
@_spi(PoolCLI) public final class InMemoryIndexStore: IndexStore {
    /// A photo and what the jobs wrote about it.
    public struct StoredPhoto: Sendable {
        public let rowID: Int64
        public var record: PhotoRecord
        /// When a listing after its source's first one stored it.
        public var firstStored: Date?
        public var vector: [Float]?
        public var failure: String?
        public var frames: [(time: Double, vector: [Float])]?
        public var framesUnreadable = false
        @_spi(PoolCLI) public var place: Places.Place??
        public var text: String??
        public var creatorDepth = 0
        public var creator: String?
        /// Labels by the version of the labelers that gave them.
        public var categories: [String: CategoryLabel] = [:]
        /// Faces by the model (`source|revision`) that read them.
        public var faces: [String: [FoundFace]] = [:]
        /// Descriptions by describer.
        public var descriptions: [String: String] = [:]
        public var event: Int64?

        init(rowID: Int64, record: PhotoRecord, firstStored: Date? = nil) {
            self.rowID = rowID
            self.record = record
            self.firstStored = firstStored
        }
    }

    private struct State {
        var photos: [Int64: StoredPhoto] = [:]
        /// The row of each photo id.
        var rows: [String: Int64] = [:]
        var nextRow: Int64 = 1
        var albums: [String: [PhotoAlbum]] = [:]
        var namedFaces: [String: [NamedFace]] = [:]
        var positions: [String: Data] = [:]
        var listed: Set<String> = []
        var reaches: [String: ListingReach.Open] = [:]
        var failure: IndexError?
        var watches: [String: Watch] = [:]
        var awaitingWatches: Set<Int64> = []
        var watchMatches: [(match: WatchMatch, rowID: Int64, read: Bool)] = []

        func photo(_ id: String) -> StoredPhoto? { rows[id].flatMap { photos[$0] } }

        mutating func remove(_ gone: [Int64]) {
            for row in gone {
                if let photo = photos.removeValue(forKey: row) { rows[photo.record.id] = nil }
            }
        }
    }

    private let state = Mutex(State())

    public init(records: [PhotoRecord] = []) {
        state.withLock { state in
            for record in records { Self.insert(record, into: &state) }
        }
    }

    /// Every photo with what the jobs wrote, by row.
    public var photos: [StoredPhoto] { state.withLock { $0.photos.values.sorted { $0.rowID < $1.rowID } } }

    public func photo(id: String) -> StoredPhoto? { state.withLock { $0.photo(id) } }

    /// The albums and person albums a source synced last.
    public func albums(source: String) -> [PhotoAlbum] { state.withLock { $0.albums[source] ?? [] } }

    /// Every call throws `failure` from now on; nil lets them through again.
    public func fail(with failure: IndexError?) { state.withLock { $0.failure = failure } }

    private static func insert(_ record: PhotoRecord, firstStored: Date? = nil, into state: inout State) {
        // One row per id, as in the SQLite index.
        guard state.rows[record.id] == nil else { return }
        state.photos[state.nextRow] = StoredPhoto(rowID: state.nextRow, record: record, firstStored: firstStored)
        state.rows[record.id] = state.nextRow
        state.nextRow += 1
    }

    private func access<T>(_ body: (inout State) -> T) throws(IndexError) -> T {
        let result: Result<T, IndexError> = state.withLock { state in
            if let failure = state.failure { return .failure(failure) }
            return .success(body(&state))
        }
        return try result.get()
    }

    private static func matches(_ photo: StoredPhoto, _ query: PhotoQuery) -> Bool {
        query.sources.isEmpty || query.sources.contains(photo.record.source)
    }

    private static func byRow(_ state: State, after rowID: Int64, limit: Int, _ keep: (StoredPhoto) -> Bool) -> [StoredPhoto] {
        Array(state.photos.values.filter { $0.rowID > rowID && keep($0) }.sorted { $0.rowID < $1.rowID }.prefix(limit))
    }

    private static func sortKey(_ photo: StoredPhoto) -> PendingCursor {
        // Undated photos last, as SQLite pages them.
        PendingCursor(creationDate: photo.record.creationDate?.timeIntervalSince1970 ?? -.infinity, rowID: photo.rowID)
    }

    /// Newest first, then by row, after `cursor`.
    private static func newestFirst(_ state: State, after cursor: PendingCursor?, limit: Int, _ keep: (StoredPhoto) -> Bool) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        let start = cursor ?? PendingCursor(creationDate: .greatestFiniteMagnitude, rowID: .max)
        return state.photos.values
            .filter { keep($0) && (sortKey($0).creationDate, $0.rowID) < (start.creationDate, start.rowID) }
            .sorted { (sortKey($0).creationDate, $0.rowID) > (sortKey($1).creationDate, $1.rowID) }
            .prefix(limit).map { ($0.rowID, $0.record, sortKey($0)) }
    }

    // MARK: LibrarySyncing

    public func storedDetails(source: String) throws(IndexError) -> [String: StoredDetails] { try access { _ in [:] } }

    public func sync(_ records: [PhotoRecord], source: String, position: Data?, saved: LibrarySaving = .ignored) throws(IndexError) -> SyncSummary {
        try access { state in
            var inserted = 0, updated = 0
            let listed = Set(records.map(\.id))
            let firstStored = position == nil && state.listed.contains(source) ? Date() : nil
            state.listed.insert(source)
            saved.row(0, of: records.count)
            for (index, record) in records.enumerated() {
                switch Self.settle(record, source: source, firstStored: firstStored, in: &state) {
                case .inserted: inserted += 1
                case .updated: updated += 1
                case .unchanged: break
                }
                saved.row(index + 1, of: records.count)
            }
            let gone = state.photos.values.filter { $0.record.source == source && !listed.contains($0.record.id) }.map(\.rowID)
            state.remove(gone)
            state.positions[source] = position
            state.reaches[source] = nil
            return SyncSummary(inserted: inserted, updated: updated, deleted: gone.count, total: records.count)
        }
    }

    public func addListed(_ records: [PhotoRecord], source: String, reach: ListingReach.Open?) throws(IndexError) -> ListedSummary {
        try access { state in
            var summary = ListedSummary()
            for record in records {
                let before = state.photo(record.id)
                switch Self.settle(record, source: source, firstStored: nil, in: &state) {
                case .inserted: summary.inserted += 1
                case .updated:
                    summary.updated += 1
                    if let before, before.record.contentSignature != record.contentSignature { summary.repixeled[before.rowID] = record.contentSignature }
                case .unchanged: break
                }
            }
            if let reach, !state.listed.contains(source) { state.reaches[source] = reach }
            return summary
        }
    }

    public func listingReach(source: String) throws(IndexError) -> ListingReach {
        try access { state in
            if state.listed.contains(source) { return .whole }
            return state.reaches[source].map(ListingReach.open) ?? .none
        }
    }

    public func changePosition(source: String) throws(IndexError) -> Data? { try access { $0.positions[source] } }

    public func apply(_ changes: SourceChanges, source: String) throws(IndexError) -> SyncSummary? {
        try access { state in
            var next = state
            var inserted = 0, updated = 0
            for record in changes.changed {
                switch Self.settle(record, source: source, firstStored: Date(), in: &next) {
                case .inserted: inserted += 1
                case .updated: updated += 1
                case .unchanged: break
                }
            }
            let gone = next.photos.values.filter { $0.record.source == source && changes.removed.contains($0.record.id) }.map(\.rowID)
            next.remove(gone)
            guard next.photos.values.count(where: { $0.record.source == source }) == changes.total else { return nil }
            next.positions[source] = changes.position
            state = next
            return SyncSummary(inserted: inserted, updated: updated, deleted: gone.count, total: changes.total)
        }
    }

    private enum Settled { case inserted, updated, unchanged }

    /// One listed photo against what the index holds: a changed signature drops what was read from the pixels.
    private static func settle(_ record: PhotoRecord, source: String, firstStored: Date?, in state: inout State) -> Settled {
        guard let photo = state.photo(record.id) else {
            insert(record, firstStored: firstStored, into: &state)
            return .inserted
        }
        guard photo.record.source == source, photo.record != record else { return .unchanged }
        var changed = photo
        if photo.record.contentSignature != record.contentSignature { changed = StoredPhoto(rowID: photo.rowID, record: record, firstStored: photo.firstStored) }
        if photo.record.location != record.location { changed.place = nil }
        changed.record = record
        state.photos[photo.rowID] = changed
        return .updated
    }

    public func markDetailsRead(source: String) throws(IndexError) { try access { _ in } }

    public func photoIDs(source: String) throws(IndexError) -> Set<String> {
        try access { state in Set(state.photos.values.filter { $0.record.source == source }.map(\.record.id)) }
    }

    public func keepOnly(_ ids: Set<String>, source: String) throws(IndexError) -> Int {
        try access { state in
            let gone = state.photos.values.filter { $0.record.source == source && !ids.contains($0.record.id) }.map(\.rowID)
            state.remove(gone)
            state.awaitingWatches.subtract(gone)
            state.watchMatches.removeAll { gone.contains($0.rowID) }
            guard !gone.isEmpty else { return 0 }
            state.albums[source] = state.albums[source]?.compactMap { album in
                guard !album.photoIDs.isEmpty else { return album }
                var album = album
                album.photoIDs.removeAll { !ids.contains($0) }
                return album.photoIDs.isEmpty ? nil : album
            }
            state.namedFaces[source]?.removeAll { !ids.contains($0.photo) }
            return gone.count
        }
    }

    public func syncAlbums(_ albums: [PhotoAlbum], source: String, keepingPeople: Bool = false, saved: LibrarySaving = .ignored) throws(IndexError) {
        try access { state in
            let kept = keepingPeople ? (state.albums[source] ?? []).filter { $0.kind == .person || $0.kind == .me } : []
            state.albums[source] = albums + kept
            let total = albums.reduce(0) { $0 + $1.photoIDs.count }
            saved.row(0, of: total)
            saved.row(total, of: total)
        }
    }

    public func syncNamedFaces(_ faces: [NamedFace], source: String) throws(IndexError) { try access { $0.namedFaces[source] = faces } }

    public func rebuildEvents(grouped: LibrarySaving = .ignored) throws(IndexError) {
        try access { state in
            let dated = state.photos.values.compactMap { photo in photo.record.creationDate.map { (photo, $0.timeIntervalSince1970) } }
                .sorted { ($0.1, $0.0.rowID) < ($1.1, $1.0.rowID) }
            let events = Events.group(dated.map { Events.Photo(rowID: $0.0.rowID, date: $0.1, location: $0.0.record.location) })
            grouped.row(0, of: 2 * dated.count)
            for (row, event) in events { state.photos[row]?.event = event }
            grouped.row(2 * dated.count, of: 2 * dated.count)
        }
    }

    // MARK: EmbeddingIndex

    public func pendingEmbeddings(from sources: Set<String>?, after cursor: PendingCursor?, limit: Int) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        try access { state in
            Self.newestFirst(state, after: cursor, limit: limit) { $0.vector == nil && $0.failure == nil && sources?.contains($0.record.source) != false }
        }
    }

    /// Of `query`'s filters, its dates, favourites and kinds, beside its sources.
    public func pendingEmbeddings(matching query: PhotoQuery, from sources: Set<String>?, after cursor: PendingCursor?, limit: Int) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        try access { state in
            Self.newestFirst(state, after: cursor, limit: limit) { photo in
                let record = photo.record
                guard photo.vector == nil, photo.failure == nil, sources?.contains(record.source) != false, Self.matches(photo, query) else { return false }
                if let from = query.from, record.creationDate.map({ $0 >= from }) != true { return false }
                if let to = query.to, record.creationDate.map({ $0 < to }) != true { return false }
                if query.favoritesOnly, !record.isFavorite { return false }
                // As on disk: a screenshot is a photo marked as one, a screen recording a video with the trait.
                return query.kinds.isEmpty || query.kinds.contains { kind in
                    switch kind {
                    case .screenshot: record.isScreenshot
                    case .screenRecording: record.traits.contains(.screenRecording)
                    case .photo, .video, .live: record.kind == kind
                    }
                }
            }
        }
    }

    public func pendingFrames(_ query: PhotoQuery, from sources: Set<String>?, after cursor: PendingCursor?, limit: Int) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        try access { state in
            Self.newestFirst(state, after: cursor, limit: limit) {
                $0.record.kind == .video && $0.frames == nil && !$0.framesUnreadable && sources?.contains($0.record.source) != false && Self.matches($0, query)
            }
        }
    }

    public func saveEmbeddings(_ vectors: [(rowID: Int64, vector: [Float])], failures: [(rowID: Int64, reason: String)]) throws(IndexError) {
        try access { state in
            for (row, vector) in vectors {
                state.photos[row]?.vector = vector
                if !state.watches.isEmpty { state.awaitingWatches.insert(row) }
            }
            for (row, reason) in failures { state.photos[row]?.failure = reason }
        }
    }

    public func markUnavailable(_ rowID: Int64) throws(IndexError) { try access { $0.photos[rowID]?.failure = "unavailable" } }

    public func saveFrames(_ videos: [(rowID: Int64, frames: [(time: Double, vector: [Float])])]) throws(IndexError) {
        try access { state in for video in videos { state.photos[video.rowID]?.frames = video.frames } }
    }

    public func markFramesUnreadable(_ rowID: Int64) throws(IndexError) { try access { $0.photos[rowID]?.framesUnreadable = true } }

    public func clearFailures() throws(IndexError) {
        try access { state in
            for row in state.photos.keys {
                state.photos[row]?.failure = nil
                state.photos[row]?.framesUnreadable = false
            }
        }
    }

    /// The photos the index holds that wait for a vector, without those a first listing has still to hand over, as on disk.
    public func remaining() throws(IndexError) -> Int {
        try access { state in state.photos.values.count { $0.vector == nil && $0.failure == nil } }
    }

    public func progress() throws(IndexError) -> IndexProgress {
        try access { state in
            let photos = state.photos.values
            let unlisted = state.reaches.reduce(0) { sum, reach in
                sum + max(1, (reach.value.expected ?? 0) - photos.count { $0.record.source == reach.key })
            }
            return IndexProgress(
                total: photos.count + unlisted, embedded: photos.count { $0.vector != nil }, failed: photos.count { $0.failure != nil && $0.vector == nil },
                located: photos.count { $0.record.location != nil })
        }
    }

    // MARK: PlaceIndex

    public func unplacedPhotos() throws(IndexError) -> [(rowID: Int64, location: Coordinate)] {
        try access { state in
            state.photos.values.sorted { $0.rowID < $1.rowID }.compactMap { photo in
                guard photo.place == nil, let location = photo.record.location else { return nil }
                return (photo.rowID, location)
            }
        }
    }

    public func queryNames() throws(IndexError) -> QueryNames {
        try access { state in
            let photos = state.photos.values.sorted { $0.rowID < $1.rowID }
            var seen = Set<Int64>()
            let places = photos.compactMap { photo -> QueryNames.Place? in
                guard case .some(.some(let place)) = photo.place, seen.insert(place.id).inserted else { return nil }
                let names = place.names + [place.name, place.region, place.country, place.countryCode].compactMap(\.self)
                return QueryNames.Place(
                    name: place.name, region: place.region, country: place.country, coordinate: place.coordinate,
                    keys: Set(names.map(Places.key)).subtracting([""]))
            }
            return QueryNames(
                places: places,
                unplacedPhotos: photos.count { $0.record.location != nil && $0.place == nil },
                categories: Set(photos.flatMap { $0.categories.values.filter(\.inPool).map(\.category) }),
                unreadTextPhotos: photos.count { $0.record.kind != .video && $0.text == nil })
        }
    }

    public func savePlaces(_ assignments: [(rowID: Int64, place: Places.Place?)]) throws(IndexError) {
        try access { state in
            for (row, place) in assignments {
                state.photos[row]?.place = .some(place)
                state.photos[row]?.record.place = place?.label
            }
        }
    }

    // MARK: TextIndex

    public func pendingText(_ query: PhotoQuery, after rowID: Int64, limit: Int) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord)] {
        try access { state in
            Self.byRow(state, after: rowID, limit: limit) { $0.record.kind != .video && $0.text == nil && Self.matches($0, query) }.map { ($0.rowID, $0.record) }
        }
    }

    public func saveText(_ results: [(rowID: Int64, text: String)]) throws(IndexError) {
        try access { state in for (row, text) in results { state.photos[row]?.text = .some(text.isEmpty ? nil : text) } }
    }

    public func stillsNewestFirst(
        _ query: PhotoQuery, after cursor: PendingCursor?, limit: Int,
    ) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        try access { state in
            Self.newestFirst(state, after: cursor, limit: limit) { $0.record.kind != .video && Self.matches($0, query) }
        }
    }

    public func pendingTextNewestFirst(
        _ query: PhotoQuery, after cursor: PendingCursor?, limit: Int,
    ) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        try access { state in
            Self.newestFirst(state, after: cursor, limit: limit) { $0.record.kind != .video && $0.text == nil && Self.matches($0, query) }
        }
    }

    public func hasReadText() throws(IndexError) -> Bool {
        try access { state in state.photos.values.contains { $0.text != nil } }
    }

    public func unreadText(among rows: [Int64]) throws(IndexError) -> Set<Int64> {
        try access { state in Set(rows.filter { state.photos[$0].map { $0.record.kind != .video && $0.text == nil } ?? false }) }
    }

    // MARK: CreatorIndex

    public func pendingCreators(_ query: PhotoQuery, depth: Int, after rowID: Int64, limit: Int) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord)] {
        try access { state in
            Self.byRow(state, after: rowID, limit: limit) { $0.record.kind != .video && $0.creatorDepth < depth && Self.matches($0, query) }.map { ($0.rowID, $0.record) }
        }
    }

    public func saveCreators(_ results: [(rowID: Int64, creator: String?)], depth: Int) throws(IndexError) {
        try access { state in
            for (row, creator) in results {
                guard var photo = state.photos[row] else { continue }
                if let creator { photo.creator = creator }
                photo.creatorDepth = max(photo.creatorDepth, creator == nil ? depth : 2)
                state.photos[row] = photo
            }
        }
    }

    // MARK: CategoryIndex

    public func pendingCategories(version: String, screenshotsOnly: Bool, after rowID: Int64, limit: Int) throws(IndexError) -> [(rowID: Int64, isScreenshot: Bool, vector: [Float])] {
        try access { state in
            Self.byRow(state, after: rowID, limit: limit) { $0.vector != nil && $0.categories[version] == nil && ($0.record.isScreenshot || !screenshotsOnly) }
                .compactMap { photo in photo.vector.map { (photo.rowID, photo.record.isScreenshot, $0) } }
        }
    }

    public func saveCategories(_ labels: [(rowID: Int64, label: CategoryLabel)], version: String) throws(IndexError) {
        try access { state in for (row, label) in labels { state.photos[row]?.categories[version] = label } }
    }

    // MARK: FaceIndex

    public func pendingFaces(
        _ query: PhotoQuery, source: String, revision: String, after cursor: PendingCursor?, limit: Int,
    ) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, cursor: PendingCursor)] {
        try access { state in
            Self.newestFirst(state, after: cursor, limit: limit) { $0.record.kind != .video && $0.faces["\(source)|\(revision)"] == nil && Self.matches($0, query) }
        }
    }

    public func saveFaces(_ results: [(rowID: Int64, faces: [FoundFace])], source: String, revision: String) throws(IndexError) {
        try access { state in for (row, faces) in results { state.photos[row]?.faces["\(source)|\(revision)"] = faces } }
    }

    // MARK: DescriptionIndex

    public func pendingDescriptions(_ query: PhotoQuery, describer: String, after rowID: Int64, limit: Int) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, text: String?)] {
        try access { state in
            Self.byRow(state, after: rowID, limit: limit) { $0.record.kind != .video && $0.descriptions[describer] == nil && Self.matches($0, query) }
                .map { ($0.rowID, $0.record, $0.text ?? nil) }
        }
    }

    public func saveDescriptions(_ results: [(rowID: Int64, text: String)], describer: String) throws(IndexError) {
        try access { state in for (row, text) in results { state.photos[row]?.descriptions[describer] = text } }
    }

    // MARK: Watches

    public func watches() throws(IndexError) -> [Watch] { try access { $0.watches.values.sorted { $0.id < $1.id } } }

    public func saveWatches(_ watches: [Watch]) throws(IndexError) {
        try access { state in
            for watch in watches {
                var stored = watch
                if let since = state.watches[watch.id]?.since { stored.since = since }
                state.watches[watch.id] = stored
            }
        }
    }

    public func removeWatch(_ id: String) throws(IndexError) {
        try access { state in
            state.watches[id] = nil
            state.watchMatches.removeAll { $0.match.watch == id }
            if state.watches.isEmpty { state.awaitingWatches = [] }
        }
    }

    public func photosAwaitingWatches(limit: Int, vectors: Bool) throws(IndexError) -> [(rowID: Int64, record: PhotoRecord, firstStored: Date?, vector: [Float]?)] {
        try access { state in
            state.awaitingWatches.sorted().prefix(limit).compactMap { row in state.photos[row].map { (row, $0.record, $0.firstStored, vectors ? $0.vector : nil) } }
        }
    }

    public func saveWatchMatches(
        _ matches: [(id: String, watch: String, rowID: Int64, score: Double)], evaluated: [Int64], foundAt: Date, keeping: Int,
    ) throws(IndexError) {
        try access { state in
            for match in matches where state.watches[match.watch] != nil {
                guard let photo = state.photos[match.rowID],
                      !state.watchMatches.contains(where: { $0.match.watch == match.watch && $0.rowID == match.rowID }) else { continue }
                let found = WatchMatch(id: match.id, watch: match.watch, photo: photo.record, score: match.score, foundAt: foundAt)
                state.watchMatches.append((found, match.rowID, false))
            }
            state.awaitingWatches.subtract(evaluated)
            for watch in Set(matches.map(\.watch)) {
                let kept = Set(state.watchMatches.filter { $0.match.watch == watch }.suffix(keeping).map(\.match.id))
                state.watchMatches.removeAll { $0.match.watch == watch && !kept.contains($0.match.id) }
            }
        }
    }

    public func watchMatches(_ watch: String, unreadOnly: Bool) throws(IndexError) -> [WatchMatch] {
        try access { state in state.watchMatches.filter { $0.match.watch == watch && (!unreadOnly || !$0.read) }.map(\.match).reversed() }
    }

    public func markWatchMatchesRead(_ ids: [String]) throws(IndexError) {
        try access { state in
            for index in state.watchMatches.indices where ids.contains(state.watchMatches[index].match.id) { state.watchMatches[index].read = true }
        }
    }
}
