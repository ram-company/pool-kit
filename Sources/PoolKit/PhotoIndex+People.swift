public import Foundation
#if DEBUG
import OSLog
#endif
@_spi(PoolCLI) public import PoolFaces
@_spi(PoolCLI) import PoolFaceGrouping
@_spi(PoolCLI) public import PoolIndex
@_spi(PoolCLI) import PoolIndexPipeline
@_spi(PoolCLI) import PoolLicensingURLSession
@_spi(PoolCLI) import PoolPeople
@_spi(PoolCLI) public import PoolSearch
import Synchronization

/// Someone in the photos: a person the app named, or a group of faces nobody has named yet.
public struct PersonSummary: Sendable, Hashable, Identifiable {
    /// `p3` for someone named; `g12` for a group nobody named, which holds only until faces are grouped again.
    public var id: String
    /// Nil for a group nobody has named yet.
    public var name: String?
    public var photoCount: Int
    public var faceCount: Int
    /// Their best picture: eyes open, facing the camera, large and sharp.
    public var cover: PersonFace?
    /// What the app was shown: an edit made from it is refused once the group or the record has changed.
    let seen: Seen

    struct Seen: Sendable, Hashable {
        /// A group's faces; empty for someone named.
        var faces: Set<FaceAnchor>
        var revision: Int
        /// Who an edit is about: someone of the record, or someone only a source names; nil for a group.
        var person: PersonReference?
    }

    var isNamed: Bool { seen.person != nil }

    /// A summary for an app's own tests and previews. Edits made from it are refused with `people.changed`:
    /// only a summary `people()` read says what the person was shown.
    public init(id: String, name: String?, photoCount: Int, faceCount: Int, cover: PersonFace?) {
        self.init(id: id, name: name, photoCount: photoCount, faceCount: faceCount, cover: cover, seen: Seen(faces: [], revision: -1, person: nil))
    }

    init(id: String, name: String?, photoCount: Int, faceCount: Int, cover: PersonFace?, seen: Seen) {
        self.id = id
        self.name = name
        self.photoCount = photoCount
        self.faceCount = faceCount
        self.cover = cover
        self.seen = seen
    }
}

/// One face of someone: in which photo, and where in it, as a share of the upright photo from its top left.
public struct PersonFace: Sendable, Hashable {
    /// The photo's id, as `PhotoRecord.id` gives it.
    public var photo: String
    public var box: FaceBox

    public init(photo: String, box: FaceBox) {
        self.photo = photo
        self.box = box
    }

    var anchor: FaceAnchor { FaceAnchor(photo: photo, box: box) }
}

/// The photos a face stage reads: `scope` through `indexer`, only those at `oldest` or newer when it is set.
struct FaceReadingScope {
    let indexer: Indexer<PhotoIndexError>
    let scope: PhotoQuery
    let oldest: PendingCursor?
}

extension PhotoIndex {
    /// Reads the faces in the library's stills with `config.faces` and groups them into people, so
    /// `people()` lists them and `PhotoQuery.people` finds them; `status` follows it as it lists the
    /// library, then `.readingFaces`, then `.ready`. It lists the library first, as `index()` does but
    /// without embedding, so an app that only reads faces needs neither `prepare()` nor `index()` and
    /// never downloads or loads the search model; a change to the library while it lists waits for the
    /// next call. It reads the stills `query`'s filters leave in (every one by default; its texts, order
    /// and paging are not used), newest first, screenshots only when its `kinds` ask for them, and each
    /// photo once for each model. A photo that cannot be loaded or read now counts as `unreadable` and
    /// waits for the next call. Unread stills are read a run of the newest 1,000 at a time, newest run first: inside a run
    /// the photos on the device first, then the photos only in iCloud, those most likely to show a person first (scored
    /// once from their search vectors, when the index holds them). Once the app reads
    /// text (`readText(in:)` has read some), each photo's unread text is read from the same picture, so a photo only in
    /// iCloud is downloaded once for both.
    ///
    /// It goes through the same writer as `index()`: it waits for a pass of this directory in this
    /// process, and while another process indexes the directory it throws `IndexError.indexerRunning`.
    /// Cancel the task to leave: the faces saved so far stay, and the next call reads the rest. Grouping
    /// comes last, and a call that was stopped before it leaves it owed: the next call groups even when
    /// no photo is left to read. A background wake never reads faces. When `config.power` pauses it (by default only when
    /// the device is seriously hot) it returns with `paused` set and the grouping left for later.
    /// Until it ends well, `unfinished` holds a `.faces` entry with `query`, so a pass cut short can be read again; a call
    /// that is refused for what it asks changes nothing there, and one that names what the index does not hold yet is
    /// noted once the library is listed.
    @discardableResult
    @concurrent public func readFaces(in query: PhotoQuery = PhotoQuery()) async throws(PhotoIndexError) -> FaceSummary {
        try await readFaces(in: query, counts: nil)
    }

    /// `readFaces(in:)` over only the `newest` stills of those it would read, by date, read or not: a later call with a
    /// larger `newest` reads only those not read yet. Inside them the order is `readFaces(in:)`'s, and the text riding
    /// along is read from those photos alone; grouping covers every face read, as before. A `newest` below 1 is refused as
    /// `.search(.invalidQuery(.limitOutOfRange))`. Until it ends well, `unfinished` holds a `.faces` entry with `query`
    /// and `newest`, so a job that goes on later reads the newest `newest` again, counted when it starts.
    @discardableResult
    @concurrent public func readFaces(in query: PhotoQuery = PhotoQuery(), newest: Int) async throws(PhotoIndexError) -> FaceSummary {
        try await readFaces(in: query, newest: newest, counts: nil)
    }

    #if compiler(>=6.4) && canImport(Foundation, _version: 5027)
    /// `readFaces(in:)`, reporting into `progress` as well: it has no count while the library is listed, then its
    /// counts are the photos read of those the job found unread, and it finishes when the call succeeds, grouping included. Photos that could not be
    /// read are not counted as read. When the call throws, Foundation counts the subprogress as done once it returns.
    @available(macOS 27, iOS 27, visionOS 27, *)
    @discardableResult
    @concurrent public func readFaces(in query: PhotoQuery = PhotoQuery(), progress: consuming Subprogress) async throws(PhotoIndexError) -> FaceSummary {
        let manager = progress.start(totalCount: nil)
        let summary = try await readFaces(in: query) { read, unread in
            guard unread > 0 else { return }
            manager.setCounts { completed, total in
                completed = min(read, unread)
                total = unread
            }
        }
        manager.finish()
        return summary
    }
    #endif

    /// The face job in its own run of the writer; `counts` hears the photos read and those unread when it began. It follows
    /// the power setting for `origin` (the app's own call pauses only for heat), and `network` off reads only what is on the
    /// device; its entry stays while it is paused or left photos only in iCloud unread.
    func readFaces(
        in query: PhotoQuery, newest: Int? = nil, counts: (@Sendable (_ read: Int, _ unread: Int) -> Void)?, origin: PowerConditions.Origin = .app,
        network: Bool = true,
    ) async throws(PhotoIndexError) -> FaceSummary {
        let request = try ReadingRequest.faces(in: query, newest: newest)
        guard let setup = config.faces else { throw .notSupported("Reading faces needs a face model: set config.faces.") }
        let network = network && downloadsFromICloud
        license.noteUse()
        defer { if config.resumesUnfinishedWork { Resumption.arm(self, afterCall: true) } }
        let started = Mutex(false)
        do throws(PhotoIndexError) {
            return try await writer.pass(for: nil, open: opener(.writing), progress: { _ in }) { [self] store, publish in
                started.withLock { $0 = true }
                writer.facesAre(.listingLibrary)
                let intents = WorkIntents(directory: config.directory)
                var intent: UnfinishedWork?
                let result: Result<FaceSummary, PhotoIndexError>
                do throws(PhotoIndexError) {
                    // Every refusal comes before the entry is written: a call that is refused leaves the unfinished job as it was asked.
                    if case .withheld(let reason) = try await keepReadable(reading: store, writing: store) { throw .source(reason) }
                    do throws(SourceError) { try config.photoLibrary?.requireAccess() } catch { throw .source(error) }
                    // Written at once when the index holds every name the call filters by, so a kill while the library is
                    // listed leaves the job owed; else once the listing has brought them. An unfinished job is replaced
                    // only then: the listing may yet take away a name the index still holds.
                    let known = config.photoLibrary.map { (try? request.scope(in: store, of: $0)) != nil } ?? true
                    if known, !intents.all.contains(where: { $0.kind == .faces }) { intent = request.begin(in: intents) }
                    let pause = await powerCheck(origin: origin)
                    let summary = try await readFaces(
                        store, request, noting: &intent, in: intents, setup: setup, counts: counts, network: network, pause: pause, publish: publish)
                    if let intent, summary.paused == nil, jobEnds(network: network, unreadable: summary.unreadable) { intents.end(intent) }
                    result = .success(summary)
                } catch PhotoIndexError.index(.cancelled) {
                    result = .failure(.indexing(.cancelled))
                } catch {
                    result = .failure(Task.isCancelled ? .indexing(.cancelled) : error)
                }
                // Inside the run, which holds the writer: a later run cannot have started yet.
                if case .failure(let error) = result { writer.facesAre(.failed(error)) }
                return result
            }
        } catch {
            // A run that could not start because another process holds the index fails too; a caller that left while
            // waiting started nothing, and another run's status stays.
            if !started.withLock({ $0 }), error.code != "indexing.cancelled" { writer.facesAre(.failed(error)) }
            throw error
        }
    }

    private func readFaces(
        _ store: OpenedIndex, _ request: ReadingRequest, noting intent: inout UnfinishedWork?, in intents: WorkIntents, setup: FaceSetup,
        counts: (@Sendable (_ read: Int, _ unread: Int) -> Void)?,
        network: Bool, pause: (@Sendable (_ remaining: Int) -> IndexPause?)?, publish: @escaping IndexWriter.Publish,
    ) async throws(PhotoIndexError) -> FaceSummary {
        var reading: FaceReadingScope?
        if let source = config.photoLibrary {
            let indexer = listingIndexer(on: store)
            writer.facesAre(.listingLibrary)
            // The library's photos first, without their vectors: an app that only reads faces never downloads or loads the search model.
            var listing = config.indexOptions
            listing.embeds = false
            listing.loadsModelWhileListing = false
            let listed = await following(indexer, publish: publish) { () async -> Result<IndexSummary, PhotoIndexError> in
                do throws(IndexingError<PhotoIndexError>) {
                    return .success(try await indexer.update(sources: [source], options: listing))
                } catch {
                    return .failure(PhotoIndexError(error))
                }
            }
            _ = try listed.get()
            let scope: PhotoQuery
            do throws(PhotoIndexError) {
                scope = try request.scope(in: store, of: source)
            } catch {
                // Refused after all: the entry written before the listing is not a job to go on with.
                if let written = intent { intents.end(written) }
                intent = nil
                throw error
            }
            intent = intent ?? request.begin(in: intents)
            // Counted once the library is listed, so the newest photos include those it just found.
            var oldest: PendingCursor?
            if let newest = request.newest, let scoped = Indexer<PhotoIndexError>.faceScope(scope, to: source) {
                do throws(IndexError) { oldest = try Indexer<PhotoIndexError>.oldest(ofNewest: newest, in: scoped, store) } catch { throw .index(error) }
            }
            reading = FaceReadingScope(indexer: indexer, scope: scope, oldest: oldest)
        }
        return try await faceStage(store, reading: reading, setup: setup, counts: counts, network: network, pause: pause, publish: publish)
    }

    /// Reads the faces of the photos `reading` scopes, then groups every face into people, inside a writer run that
    /// listed the library already; `faces` follows each step. Without `reading` it only groups, paying grouping a stopped run left owed.
    /// The reader loads only when a photo is unread; a model replaced while the app runs is read from its next launch. A
    /// run `pause` stops leaves the grouping to the run that reads the rest.
    func faceStage(
        _ store: OpenedIndex, reading: FaceReadingScope?, setup: FaceSetup,
        counts: (@Sendable (_ read: Int, _ unread: Int) -> Void)?, network: Bool = true,
        pause: (@Sendable (_ remaining: Int) -> IndexPause?)? = nil, unloadable: (@Sendable (FaceModelError) -> Void)? = nil,
        publish: @escaping IndexWriter.Publish,
    ) async throws(PhotoIndexError) -> FaceSummary {
        let index = try Self.peopleIndex(store)
        var summary = FaceSummary(read: 0, faces: 0, unreadable: 0, duration: .zero, source: nil)
        var model: (source: String, revision: String)?
        if let source = config.photoLibrary, let reading {
            let (indexer, scope, oldest) = (reading.indexer, reading.scope, reading.oldest)
            let known = faceRevisions.withLock { $0[setup.source] }
            var unread = 0
            do throws(IndexError) {
                if let known { unread = try Self.unreadFaces(in: scope, through: oldest, of: source, model: (setup.source, known), store) }
            } catch {
                throw .index(error)
            }
            model = known.map { (setup.source, $0) }
            if known == nil || unread > 0 {
                let reader: any FaceReading
                do throws(FaceModelError) {
                    reader = try setup.makeReader()
                } catch {
                    guard let unloadable else { throw .faces(error) }
                    // Neither read nor grouped: the faces wait for a run whose model loads.
                    unloadable(error)
                    writer.facesAre(.failed(.faces(error)))
                    return summary
                }
                faceRevisions.withLock { $0[reader.source] = reader.revision }
                model = (reader.source, reader.revision)
                do throws(IndexError) {
                    unread = try Self.unreadFaces(in: scope, through: oldest, of: source, model: (reader.source, reader.revision), store)
                } catch {
                    throw .index(error)
                }
                // Once the app reads text, the face job reads the text of each photo it loads too: a photo only in iCloud is
                // downloaded once for both (on a phone, 93% of an optimized library's photos are).
                let alsoText = (try? store.hasReadText()) == true || WorkIntents(directory: config.directory).all.contains { $0.kind == .text }
                summary = try await readFaces(
                    store, unread: unread, of: source, in: scope, through: oldest, indexer: indexer, reader: reader, counts: counts, network: network,
                    pause: pause, alsoText: alsoText, publish: publish)
            }
            // Grouping waits for the run that reads the rest: it uses the device as reading does.
            if let reason = summary.paused {
                IndexingSignposts.paused(reason, left: max(0, unread - summary.read))
                writer.facesAre(.paused(reason, read: summary.read, of: unread))
                do throws(IndexError) {
                    publish(.paused(reason, try store.progress()))
                } catch {
                    throw Task.isCancelled ? .indexing(.cancelled) : .index(error)
                }
                try saveQueuedReads(in: store)
                return summary
            }
        }
        writer.facesAre(.grouping)
        let record = try Self.record(config.people)
        do throws(GroupingError<IndexError>) {
            summary.groups = try People.regroup(
                index: index, record: record, sources: [setup.source], source: model?.source ?? setup.source, revision: model?.revision,
                grouper: { source, _ in setup.makeGrouper(source) },
            ).groups
        } catch {
            if Task.isCancelled { throw .indexing(.cancelled) }
            switch error {
            case .index(let error): throw .index(error)
            case .grouper(let error): throw .faces(error)
            }
        }
        do throws(IndexError) {
            publish(.ready(try store.progress()))
        } catch {
            throw Task.isCancelled ? .indexing(.cancelled) : .index(error)
        }
        try saveQueuedReads(in: store)
        writer.facesAre(.done(summary))
        return summary
    }

    #if DEBUG
    private static let warnedDebugFaces = Mutex(false)
    #endif

    /// The face job over `unread` photos, with `faces` and `counts` following it.
    private func readFaces(
        _ store: OpenedIndex, unread: Int, of source: any AssetSource, in scope: PhotoQuery, through oldest: PendingCursor?,
        indexer: Indexer<PhotoIndexError>, reader: any FaceReading,
        counts: (@Sendable (_ read: Int, _ unread: Int) -> Void)?, network: Bool, pause: (@Sendable (_ remaining: Int) -> IndexPause?)?,
        alsoText: Bool, publish: @escaping IndexWriter.Publish,
    ) async throws(PhotoIndexError) -> FaceSummary {
        #if DEBUG
        if unread > 0, Self.warnedDebugFaces.withLock({ warned in guard !warned else { return false }; warned = true; return true }) {
            Logger(subsystem: "day.pool.kit", category: "faces").notice(
                "Reading faces in a Debug build is 10x+ slower than in Release because Swift optimizations are off. Measure face speed in a Release build.")
        }
        #endif
        writer.facesAre(.reading(read: 0, of: unread, faces: 0))
        publish(.readingFaces(read: 0, faces: 0))
        let done = Mutex(0)
        let report = { @Sendable [writer] (status: IndexStatus) in
            publish(status)
            if case .readingFaces(let read, let faces) = status {
                done.withLock { $0 = read }
                counts?(read, unread)
                writer.facesAre(.reading(read: read, of: unread, faces: faces))
            }
        }
        // A photo at reading size is far larger than at the model's: no more in flight than a pass loads at once.
        let width = config.indexOptions.localWorkers
        // The power setting weighs the photos this job has left, as a pass's check weighs its own.
        let left = pause.map { pause in { @Sendable (_: Int) in pause(max(0, unread - done.withLock { $0 })) } }
        // Photos only in iCloud go in the order of how likely they are to show a person, or text when it rides along.
        let prompts = LikelyOrder.person + (alsoText ? LikelyOrder.text : [])
        let likely: Likely = { [self] candidates in await likelyScores(store, scope: scope, candidates: candidates, prompts: prompts) }
        let result = await following(indexer, publish: report) { [writer] () async -> Result<FaceSummary, PhotoIndexError> in
            do throws(IndexingError<PhotoIndexError>) {
                return .success(try await indexer.readFaces(
                    source: source, query: scope, reader: reader, width: width, side: 1200, network: network, pause: left,
                    heard: { writer.heardWork() }, alsoText: alsoText, likely: likely, through: oldest).faces)
            } catch {
                return .failure(PhotoIndexError(error))
            }
        }
        return try result.get()
    }

    /// The face entry a pass that reads faces owns, written before the pass ends its own entry so the
    /// faces are never left unowed: an earlier pass's or a face call's over the library, or a new one. A narrower call's
    /// stays that call's unless this pass covers only `scope`.
    func owedFacesInPass(_ intents: WorkIntents, scope: PhotoQuery = PhotoQuery()) -> UnfinishedWork? {
        let filters = scope.jobFilters
        let coversLibrary = filters == PhotoQuery()
        switch intents.all.first(where: { $0.kind == .faces }) {
        case nil:
            let owned = UnfinishedWork(kind: .faces, scope: filters, started: .now)
            intents.begin(owned)
            return owned
        case let entry? where coversLibrary && entry.coversLibrary: return entry
        case let entry? where !coversLibrary && entry.coversLibrary && !filters.kinds.contains(.screenshot): return nil
        case let entry? where !coversLibrary && entry.scope?.jobFilters == filters && entry.newest == nil: return entry
        case _? where !coversLibrary:
            let owned = UnfinishedWork(kind: .faces, scope: filters, started: .now)
            intents.begin(owned)
            return owned
        case _?: return nil
        }
    }

    /// The pass's own face stage, once its embedding is saved: every still matching `scopeQuery`, newest first, on the
    /// pass's network and power rules. It ends `owned` once it ends well; a model whose files are not there yet leaves
    /// the faces owed. Returns why the power setting paused it, or nil. Any other failure fails the pass.
    func facesInPass(
        _ store: OpenedIndex, setup: FaceSetup, scopeQuery: PhotoQuery = PhotoQuery(), owned: UnfinishedWork?, network: Bool, origin: PowerConditions.Origin,
        publish: @escaping IndexWriter.Publish,
    ) async throws(PhotoIndexError) -> IndexPause? {
        guard setup.isInstalled() else {
            IndexingSignposts.facesOwed()
            return nil
        }
        do throws(PhotoIndexError) {
            let scope: PhotoQuery
            do throws(IndexError) { scope = try store.settled(scopeQuery) } catch { throw .index(error) }
            let revision = config.photoLibrary?.changeRevision
            let pause = await powerCheck(origin: origin)
            // A model that cannot load yet (not downloaded, an adapter's own install) leaves the faces owed, not the pass failed.
            let unloadable = Mutex(false)
            let summary = try await faceStage(
                store, reading: FaceReadingScope(indexer: listingIndexer(on: store), scope: scope, oldest: nil), setup: setup, counts: nil, network: network, pause: pause,
                unloadable: { _ in unloadable.withLock { $0 = true } }, publish: publish)
            if unloadable.withLock({ $0 }) {
                IndexingSignposts.facesOwed()
                return nil
            }
            // The person may have stopped sharing photos while their faces were read.
            if config.photoLibrary?.changeRevision != revision, case .withheld(let reason) = try await keepReadable(reading: store, writing: store) {
                throw .source(reason)
            }
            if let reason = summary.paused { return reason }
            if jobEnds(network: network, unreadable: summary.unreadable), let owned { WorkIntents(directory: config.directory).end(owned) }
            return nil
        } catch {
            let failure: PhotoIndexError = Task.isCancelled || error.code == "index.cancelled" ? .indexing(.cancelled) : error
            writer.facesAre(.failed(failure))
            throw failure
        }
    }

    /// The stills `scope` leaves in, at `oldest` or newer, that the model has not read.
    private static func unreadFaces(
        in scope: PhotoQuery, through oldest: PendingCursor?, of source: any AssetSource, model: (source: String, revision: String), _ store: OpenedIndex,
    ) throws(IndexError) -> Int {
        guard let scoped = Indexer<PhotoIndexError>.faceScope(scope, to: source) else { return 0 }
        guard oldest != nil else { return try store.pendingFaceCount(scoped, source: model.source, revision: model.revision) }
        return try Indexer<PhotoIndexError>.count(through: oldest, in: scoped) { cursor throws(IndexError) in
            try store.pendingFaces(scoped, source: model.source, revision: model.revision, after: cursor, limit: 1024)
        }
    }

    /// Everyone in the photos: the people the app named, most photos first, then the groups nobody has
    /// named yet that are in two photos or more, largest first. Throws `not_supported` without `config.faces`;
    /// until `readFaces()` has run it holds only the people the record or the library names. Each
    /// row's `id` searches its photos through `PhotoQuery.people`; a group's id holds until faces are grouped again.
    @concurrent public func people() async throws(PhotoIndexError) -> [PersonSummary] {
        let (people, record) = try await current()
        let named = people.people.filter { !$0.hidden }.map { Self.summary(for: $0, in: people, revision: record.revision) }
        let unnamed = people.groups.filter(Self.isListed).map { Self.summary(for: $0, in: people, revision: record.revision) }
        return named + unnamed
    }

    /// The person or listed group that currently holds `face`, or nil when the face is ungrouped, ignored, in a
    /// hidden person, in a group of one photo, or its photo is no longer shared. Use this after faces are grouped
    /// again to follow a tapped face or a group's `cover` to its current `PersonSummary` and id.
    @concurrent public func person(containing face: PersonFace) async throws(PhotoIndexError) -> PersonSummary? {
        let (people, record) = try await current()
        let found = People.Anchors(Array(people.faces.values), resolving: [face.anchor]).face(at: face.anchor)
        guard let found else { return nil }
        if let personID = people.facePerson[found],
           let view = people.person(matching: personID),
           !view.hidden
        {
            return Self.summary(for: view, in: people, revision: record.revision)
        }
        if let group = people.groups.first(where: { Self.isListed($0) && $0.faces.contains(found) }) {
            return Self.summary(for: group, in: people, revision: record.revision)
        }
        return nil
    }

    private static func summary(for view: People.PersonView, in people: People, revision: Int) -> PersonSummary {
        PersonSummary(
            id: view.id, name: view.name, photoCount: view.photoRows.count, faceCount: view.faces.count,
            cover: people.bestShots(of: view.faces, limit: 1).first.map(Self.face),
            seen: .init(faces: [], revision: revision, person: Self.reference(view)))
    }

    private static func summary(for group: People.GroupView, in people: People, revision: Int) -> PersonSummary {
        PersonSummary(
            id: Self.id(of: group), name: nil, photoCount: group.photoCount, faceCount: group.faces.count,
            cover: people.bestShots(of: group.faces, limit: 1).first.map(Self.face),
            seen: .init(faces: Set(group.faces.compactMap { people.faces[$0]?.anchor }), revision: revision, person: nil))
    }

    /// The faces of `person`, best pictures first and one a photo while there are others, up to `limit`.
    @concurrent public func faces(of person: PersonSummary, limit: Int = 24) async throws(PhotoIndexError) -> [PersonFace] {
        let (people, _) = try await current()
        let faces: [Int64]
        if person.isNamed {
            guard let view = people.person(matching: person.id) else { throw .people(.unknownPerson(person.id, known: people.people.map(\.name))) }
            faces = view.faces
        } else {
            faces = try Self.group(person, in: people).faces
        }
        return people.bestShots(of: faces, limit: limit).map(Self.face)
    }

    /// Names `person`: a group nobody named becomes someone of that name, and someone named goes by
    /// `name` from now on. A name someone else has is refused (`people.name_taken`, `people.name_in_use`):
    /// to say a group is someone already named, `merge` it into them. Refused with `people.changed` when
    /// the group or the people have changed since `people()` read them.
    @concurrent public func name(_ person: PersonSummary, as name: String) async throws(PhotoIndexError) {
        try await edit(person) { people throws(PhotoIndexError) in
            if let named = person.seen.person { return [.rename(named, to: name)] }
            return [.name(faces: people.exemplars(of: try Self.group(person, in: people).faces), name: name, merge: false)]
        }
    }

    /// "This is not them": `face` leaves `person` and never joins them again. For someone named, the face
    /// stops counting as theirs at once. For a group nobody named, the face is recorded apart from the group's
    /// other faces and faces are grouped again before this returns, through the same writer as `readFaces()`: it
    /// waits for a pass of this directory in this process, and while another process indexes the directory it
    /// throws `index.indexer_running` and records nothing. A group of one face cannot lose it.
    @concurrent public func reject(_ face: PersonFace, from person: PersonSummary) async throws(PhotoIndexError) {
        guard let named = person.seen.person else {
            guard let setup = config.faces else { throw .notSupported("People need a face model: set config.faces and call readFaces().") }
            // The edit and the grouping it calls for go together: the writer first, then the people file, as `readFaces()` takes them.
            try await writer.pass(for: nil, open: opener(.writing), progress: { _ in }) { [self] store, _ in
                do throws(PhotoIndexError) {
                    // Grouped under the record as it will be before it is saved: a grouping that fails records nothing.
                    let regroup = { (record: PeopleRecord) throws(PhotoIndexError) in try Self.regroup(store, setup: setup, record: record) }
                    try await edit(person, writing: store, beforeSaving: regroup) { people throws(PhotoIndexError) in
                        let group = try Self.group(person, in: people)
                        let found = People.Anchors(Array(people.faces.values), resolving: [face.anchor]).face(at: face.anchor)
                        guard let found, group.faces.contains(found) else { throw .people(.changed) }
                        // Up to 1,000 faces that stay, the best first, not 24 exemplars: a grouper that seeds people from what
                        // the person said lets the unnamed rest gather around the face that left. The cap keeps
                        // the people file, read whole on every people call, from growing by a large group per reject.
                        let others = people.bestShots(of: group.faces.filter { $0 != found }, limit: 1_000).map(\.anchor)
                        guard !others.isEmpty else { throw .people(.invalid("A group of one face cannot lose it: ignore the face instead.")) }
                        return [.leaveGroup(faces: [face.anchor], others: others)]
                    }
                    return .success(())
                } catch {
                    return .failure(Task.isCancelled ? .indexing(.cancelled) : error)
                }
            }
            return
        }
        try await edit(person) { people throws(PhotoIndexError) in
            // The face must still be theirs: one that left with its photo or an edit would be a correction about nothing.
            let found = People.Anchors(Array(people.faces.values), resolving: [face.anchor]).face(at: face.anchor)
            guard let found, people.facePerson[found] == person.id else { throw .people(.changed) }
            return [.reject(faces: [face.anchor], from: named)]
        }
    }

    /// Groups the index's faces again under `record`, as `readFaces()` ends.
    private static func regroup(_ store: OpenedIndex, setup: FaceSetup, record: PeopleRecord) throws(PhotoIndexError) {
        let index = try peopleIndex(store)
        do throws(GroupingError<IndexError>) {
            _ = try People.regroup(index: index, record: record, sources: [setup.source], grouper: { source, _ in setup.makeGrouper(source) })
        } catch {
            switch error {
            case .index(let error): throw .index(error)
            case .grouper(let error): throw .faces(error)
            }
        }
    }

    /// "These are one person": `person`, someone named or a group nobody named, becomes `other`, who must be named.
    @concurrent public func merge(_ person: PersonSummary, into other: PersonSummary) async throws(PhotoIndexError) {
        guard let into = other.seen.person else { throw .people(.invalid("Merge into someone named: name the group first.")) }
        try await edit(person, other) { people throws(PhotoIndexError) in
            if let from = person.seen.person { return [.merge(from: from, into: into)] }
            return [.assign(faces: people.exemplars(of: try Self.group(person, in: people).faces), to: into)]
        }
    }

    /// One save of `changes`, worked out on the people as they are now, refused when any of `seen` has changed.
    /// `beforeSaving` is handed the record as it will be saved; when it throws, nothing is, and when the save
    /// fails it is handed the stored record again.
    private func edit(
        _ seen: PersonSummary..., writing: OpenedIndex? = nil, beforeSaving: ((PeopleRecord) throws(PhotoIndexError) -> Void)? = nil,
        changes: (People) throws(PhotoIndexError) -> [PeopleChange],
    ) async throws(PhotoIndexError) {
        let (people, record) = try await current(writing: writing)
        guard seen.allSatisfy({ $0.seen.revision == record.revision }) else { throw .people(.changed) }
        // Someone only a source named must still be named there: an edit would otherwise bring them back.
        for summary in seen {
            if case .imported(let known)? = summary.seen.person, !people.people.contains(where: { $0.imported == known.key }) { throw .people(.changed) }
        }
        let wanted = try changes(people)
        // A source's name taken over by someone of the record goes by what the record says now, so it is free again.
        let imported = people.imported.filter { known in !record.people.contains { $0.imported == known.key } }
        if let beforeSaving {
            var next = record
            do throws(PeopleError) { for change in wanted { try next.apply(change, imported: imported) } } catch { throw .people(error) }
            try beforeSaving(next)
        }
        do throws(PeopleError) { try config.people.apply(wanted, imported: imported, expecting: record.revision) } catch {
            // Another writer saved first: what `beforeSaving` did for the unsaved record is redone for the stored one.
            if let beforeSaving, let stored = try? config.people.load() { try? beforeSaving(stored) }
            throw .people(error)
        }
    }

    /// The people as the index and the record give them now, and that record. As for a search, photos the
    /// person no longer shares leave the index first, and it reads again when more leave meanwhile.
    /// Inside a writer run, `writing` is its store: photos the person stopped sharing leave through it.
    private func current(writing: OpenedIndex? = nil) async throws(PhotoIndexError) -> (People, PeopleRecord) {
        guard let setup = config.faces else { throw .notSupported("People need a face model: set config.faces and call readFaces().") }
        let store = try await readable()
        for _ in 0..<2 {
            if case .withheld(let reason) = try await keepReadable(reading: store, writing: writing) { throw .source(reason) }
            guard let source = config.photoLibrary else { return try Self.current(store, setup: setup, store: config.people) }
            let before: Set<String>
            do throws(IndexError) { before = try store.photoIDs(source: source.id) } catch { throw .index(error) }
            let read = try Self.current(store, setup: setup, store: config.people)
            switch await source.readable() {
            case .all: return read
            case .withheld(let reason): throw .source(reason)
            case .only(let ids):
                // The read is checked by the photos it holds, not by the index now, which another call may have pruned since.
                let shown = Set(read.0.faces.values.map(\.photo)).intersection(before)
                let held: Set<String>
                do throws(IndexError) { held = try store.photoIDs(source: source.id) } catch { throw .index(error) }
                if shown.isSubset(of: ids), held.isSubset(of: ids) { return read }
            }
        }
        throw .source(.unreadable("The photos the person shares kept changing while people were read."))
    }

    static func current(_ store: OpenedIndex, setup: FaceSetup, store record: any PeopleStore) throws(PhotoIndexError) -> (People, PeopleRecord) {
        let index = try peopleIndex(store), saved = try self.record(record)
        do throws(IndexError) {
            return (try People.current(index: index, record: saved, sources: [setup.source]), saved)
        } catch {
            throw .index(error)
        }
    }

    static func record(_ store: any PeopleStore) throws(PhotoIndexError) -> PeopleRecord {
        do throws(PeopleError) { return try store.load() } catch { throw .people(error) }
    }

    static func peopleIndex(_ store: OpenedIndex) throws(PhotoIndexError) -> any PeopleIndex<IndexError> {
        guard let index = store as? any PeopleIndex<IndexError> else { throw .notSupported("This config's index cannot say who is in a photo.") }
        return index
    }

    /// The group `person` was read from, while it still has exactly the faces it had.
    private static func group(_ person: PersonSummary, in people: People) throws(PhotoIndexError) -> People.GroupView {
        guard let group = people.groups.first(where: { group in
            group.faces.count == person.seen.faces.count && Set(group.faces.compactMap { people.faces[$0]?.anchor }) == person.seen.faces
        }) else { throw .people(.changed) }
        return group
    }

    private static func face(_ record: FaceRecord) -> PersonFace { PersonFace(photo: record.photo, box: record.box) }

    /// A group nobody named that `people()` lists, and `query.people` takes by its id.
    static func isListed(_ group: People.GroupView) -> Bool {
        group.person == nil && !group.ignored && !group.mixed && group.photoCount >= 2
    }

    static func id(of group: People.GroupView) -> String { "g\(group.id)" }

    /// Someone of the record by id, or someone only a source names by the source's own id, which the record adopts on the first edit.
    private static func reference(_ view: People.PersonView) -> PersonReference {
        guard let key = view.imported else { return .known(view.id) }
        return .imported(ImportedPerson(key: key, name: view.name, isOwner: view.isOwner))
    }
}

/// Who the names in a query are, from the faces the index read and the record of people.
struct IndexPeople: PeopleLookup {
    let store: OpenedIndex
    let config: PoolConfig

    func people(named names: [String]) throws(PhotoIndexError) -> [PersonPhotos] {
        guard let setup = config.faces else { throw .notSupported("Searching by person needs a face model: set config.faces and call readFaces().") }
        let (people, _) = try PhotoIndex.current(store, setup: setup, store: config.people)
        return try names.map { name throws(PhotoIndexError) in
            // A group's id holds until faces are grouped again: then it has gone, or names the group as it is now.
            // It wins over a person whose name only matches it in another case, such as `G1`.
            if let group = people.groups.first(where: { PhotoIndex.isListed($0) && PhotoIndex.id(of: $0) == name }) {
                let rows = Set(group.faces.compactMap { people.faces[$0]?.photoRow })
                return PersonPhotos(person: PersonRef(id: name, name: name), photoRows: rows.sorted(), faces: group.faces)
            }
            guard let person = people.person(matching: name) else {
                throw .people(.unknownPerson(name, known: people.people.map(\.name)))
            }
            return person.photos
        }
    }
}
