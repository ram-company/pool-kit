import Foundation
import GRDB
@_spi(PoolCLI) import PoolCategories
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexSQLite
import PoolSearch
import PoolSources
import Synchronization
import Testing

@Suite struct StoreTests {
    let store: PhotoStore

    init() throws {
        store = try PhotoStore(url: temporaryURL("store"), signature: "test")
    }

    /// Listed oldest first, read newest first, a page at a time: the people in recent photos come first. A photo without a date comes last.
    @Test func facesAreReadNewestFirstAcrossPages() throws {
        let dated = (0..<5).map { record("\($0)", date: Date(timeIntervalSince1970: Double(1_000 + $0))) }
        // Two at one moment, which a page boundary splits: the row decides, and neither is skipped.
        let twins = ["twin-a", "twin-b"].map { record($0, date: Date(timeIntervalSince1970: 1_002.5)) }
        _ = try store.sync(dated + twins + [record("undated", date: nil)], source: "a")
        var order = [String](), cursor: PendingCursor?
        while true {
            let page = try store.pendingFaces(PhotoQuery(), source: "model", revision: "1", after: cursor, limit: 3)
            guard let last = page.last else { break }
            order += page.map(\.record.id)
            cursor = last.cursor
        }
        #expect(order.count == 8 && Set(order).count == 8)
        #expect(order.filter { !$0.hasPrefix("twin") } == ["4", "3", "2", "1", "0", "undated"])
        #expect(order[2...3].allSatisfy { $0.hasPrefix("twin") })
    }

    /// Pre-1970 negative timestamps stay ahead of undated photos, and `pendingFaceCount` matches paged reads.
    @Test func pendingPagesOrderPre1970AheadOfUndatedAndCountMatches() throws {
        let records = [
            record("recent", date: Date(timeIntervalSince1970: 100)),
            record("pre1970", date: Date(timeIntervalSince1970: -500)),
            record("undated-a", date: nil),
            record("undated-b", date: nil),
        ]
        _ = try store.sync(records, source: "a")
        var embOrder = [String](), cursor: PendingCursor?
        while true {
            let page = try store.pendingEmbeddings(from: ["a"], after: cursor, limit: 2)
            guard let last = page.last else { break }
            embOrder += page.map(\.record.id)
            cursor = last.cursor
        }
        #expect(embOrder.prefix(2) == ["recent", "pre1970"])
        #expect(Set(embOrder.dropFirst(2)) == ["undated-a", "undated-b"])
        #expect(try store.pendingFaceCount(PhotoQuery(), source: "model", revision: "1") == 4)
    }

    @Test func aPathAnotherSourceHoldsIsSkippedNotFatal() throws {
        _ = try store.sync([record("/p/1.jpg"), record("/p/t/2.jpg")], source: "folder:/p")
        let nested = try store.sync([record("/p/t/2.jpg", source: "folder:/p/t")], source: "folder:/p/t")
        #expect(nested.inserted == 0)
        #expect(try store.progress().total == 2)
    }

    @Test func savingAListingItsAlbumsAndItsEventsReportsEveryBatch() throws {
        let heard = Mutex<[String: [[Int]]]>([:])
        func saving(_ step: String) -> LibrarySaving {
            LibrarySaving { done, total in heard.withLock { $0[step, default: []].append([done, total]) } }
        }
        let records = (0..<2_500).map { record("\($0)", date: Date(timeIntervalSince1970: Double($0))) }
        _ = try store.sync(records, source: "a", position: nil, saved: saving("photos"))
        try store.syncAlbums([PhotoAlbum(id: "all", title: "All", kind: .album, photoIDs: records.map(\.id))], source: "a", saved: saving("albums"))
        try store.rebuildEvents(grouped: saving("events"))
        let steps = heard.withLock { $0 }
        // The photos' commit is their last row.
        #expect(steps["photos"] == [[0, 2_501], [1_000, 2_501], [2_000, 2_501], [2_501, 2_501]])
        #expect(steps["albums"] == [[0, 2_500], [1_000, 2_500], [2_000, 2_500], [2_500, 2_500]])
        // Each dated photo counts as it is read and as its event is settled.
        #expect(steps["events"] == [[0, 5_000], [1_000, 5_000], [2_000, 5_000], [3_000, 5_000], [4_000, 5_000], [5_000, 5_000]])
    }

    @Test func aVideosLengthIsStoredAsSecondsAndReadBackAsADuration() throws {
        var video = record("v")
        video.kind = .video
        video.duration = .milliseconds(12_500)
        _ = try store.sync([video], source: "a")
        #expect(try store.records(ids: ["v"]).first?.duration == .milliseconds(12_500))
        let stored = try store.read { db in try Double.fetchOne(db, sql: "SELECT duration FROM photo") }
        #expect(stored == 12.5)
    }

    @Test func storedDetailsAreReusedOnlyOnceAListingReadThem() throws {
        _ = try store.sync([record("1")], source: "a")
        #expect(try store.storedDetails(source: "a").isEmpty)
        try store.markDetailsRead(source: "a")
        #expect(try store.storedDetails(source: "a").keys.sorted() == ["1"])
    }

    @Test func textReadFromAPhotoThatIsGoneIsNotSaved() throws {
        _ = try store.sync([record("ticket")], source: "a")
        let pending = try store.pendingText(PhotoQuery(), after: 0, limit: 10)
        _ = try store.sync([], source: "a")
        try store.saveText(pending.map { ($0.rowID, "bank code") })
        #expect(try store.textProgress() == .init(read: 0, withText: 0))
    }

    @Test func everyModelKeepsItsOwnVectorsAndRemovingOneLeavesTheOthers() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "pool-models-\(UUID().uuidString).sqlite")
        let first = try PhotoStore(url: url, signature: "first")
        let second = try PhotoStore(url: url, signature: "second")
        _ = try first.sync([record("x")], source: "a")
        let row = try #require(try first.pendingEmbeddings(after: nil, limit: 1).first).rowID
        try first.saveEmbeddings([(row, [1, 0])], failures: [])
        #expect(try second.pendingEmbeddings(after: nil, limit: 1).count == 1)
        try second.saveEmbeddings([(row, [0, 1])], failures: [])
        #expect(try first.vector(for: "x") == [1, 0])
        #expect(try second.vector(for: "x") == [0, 1])
        try first.deleteVectors(signatures: ["second"])
        #expect(try first.vectorCount(signature: "first") == 1)
        #expect(try first.vectorCount(signature: "second") == 0)
    }

    @Test func aModelsFailureHoldsBackOnlyThatModelAndAPhotoWithNoPixelsHoldsBackEvery() throws {
        let url = temporaryURL("failures")
        let first = try PhotoStore(url: url, signature: "first")
        let second = try PhotoStore(url: url, signature: "second")
        _ = try first.sync([record("x"), record("y")], source: "a")
        let rows = try first.rowIDs()
        try first.saveEmbeddings([], failures: [(try #require(rows["x"]), "embedding failed")])
        #expect(try first.pendingEmbeddings(after: nil, limit: 10).map(\.record.id) == ["y"])
        #expect(Set(try second.pendingEmbeddings(after: nil, limit: 10).map(\.record.id)) == ["x", "y"])
        #expect(try first.progress().failed == 1)
        #expect(try second.progress().failed == 0)

        try first.saveEmbeddings([], failures: [(try #require(rows["y"]), "unavailable")])
        #expect(try first.pendingEmbeddings(after: nil, limit: 10).isEmpty)
        #expect(try second.pendingEmbeddings(after: nil, limit: 10).map(\.record.id) == ["x"])
        #expect(try first.progress().failed == 2)
        #expect(try second.progress().failed == 1)
    }

    @Test func theOldestFirstScanReadsDatedPhotosWithVectorsInDateOrderThroughTheFilters() throws {
        var favourite = record("late", date: Date(timeIntervalSince1970: 300))
        favourite.isFavorite = true
        _ = try store.sync(
            [favourite, record("early", date: Date(timeIntervalSince1970: 100)), record("undated", date: nil),
             record("unembedded", date: Date(timeIntervalSince1970: 50)), record("middle", date: Date(timeIntervalSince1970: 200))],
            source: "a")
        let rows = try store.rowIDs()
        try store.saveEmbeddings(rows.filter { $0.key != "unembedded" }.values.map { ($0, [1, 0]) }, failures: [])

        var read = [String]()
        try store.scanOldestFirst(PhotoQuery()) { photo, vector in
            #expect(vector.count == 2)
            read.append(photo.id)
        }
        #expect(read == ["early", "middle", "late"])
        var favourites = PhotoQuery()
        favourites.favoritesOnly = true
        read = []
        try store.scanOldestFirst(favourites) { photo, _ in read.append(photo.id) }
        #expect(read == ["late"])
    }

    @Test func aRemovedSourceLeavesNoAlbums() throws {
        for source in ["a", "b"] {
            _ = try store.sync([record("\(source)1", source: source)], source: source)
            try store.syncAlbums([PhotoAlbum(id: "trip", title: source, kind: .album, photoIDs: ["\(source)1"])], source: source)
        }
        #expect(try store.removeSource("a") == 1)
        #expect(try store.albums().map(\.title) == ["b"])
    }

    @Test func aPhotoRemovedMeanwhileDoesNotFailWhatIsSavedForTheOthers() throws {
        _ = try store.sync([record("kept"), record("gone")], source: "a")
        let rows = try store.rowIDs()
        let kept = try #require(rows["kept"]), gone = try #require(rows["gone"])
        _ = try store.sync([record("kept")], source: "a")
        let label = PhotoStore.CategoryLabel(category: "dog", inPool: true, confidence: 1, margin: 1, zeroShotCategory: nil)
        #expect(throws: Never.self) { try store.saveCategories([(gone, label), (kept, label)], version: "v") }
        #expect(throws: Never.self) { try store.saveFrames([(gone, [(0, [1, 0])]), (kept, [(0, [1, 0])])]) }
        #expect(throws: Never.self) { try store.saveDescriptions([(gone, "a dog"), (kept, "a dog")], describer: "d") }
        let saved = try store.read { db in
            try ["photo_category", "video_frame", "photo_description"].map { try Int64.fetchAll(db, sql: "SELECT photoID FROM \($0)") }
        }
        #expect(saved == [[kept], [kept], [kept]])
    }

    /// Sorted, a library's vectors would go through a temporary file as large as they are, on a phone someone is clearing.
    @Test(arguments: [[], ["a"]] as [Set<String>]) func theOldestFirstScanSortsNothing(sources: Set<String>) throws {
        let ran = Mutex([String]())
        try store.read { db in db.trace { event in ran.withLock { $0.append(event.expandedDescription) } } }
        var query = PhotoQuery()
        query.sources = sources
        try store.scanOldestFirst(query) { _, _ in }
        let scan = try #require(ran.withLock { $0.first { $0.contains("embedding.vector") } })
        let plan = try store.read { db in try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(scan)").map { $0["detail"] as String } }
        #expect(!plan.contains { $0.contains("TEMP B-TREE") }, "\(plan)")
    }

    @Test func aReadCutByAStopIsCancelledNotAStorageFailure() throws {
        let error = #expect(throws: IndexError.self) {
            try store.read { db in
                store.stopWriting()
                return try Int.fetchOne(db, sql: "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 10000000) SELECT COUNT(*) FROM n")
            }
        }
        guard case .cancelled = error else { Issue.record("reported as \(String(describing: error))"); return }
    }

    @Test func categoriesArePendingPerVersionAndOtherPhotosOnlyWithAPhotoHead() throws {
        var screenshot = record("screen")
        screenshot.isScreenshot = true
        _ = try store.sync([screenshot, record("camera")], source: "a")
        let rows = try store.rowIDs()
        try store.saveEmbeddings(rows.values.map { ($0, [1, 0]) }, failures: [])
        let screenRow = try #require(rows["screen"])

        #expect(try store.pendingCategories(version: "v1", screenshotsOnly: true, after: 0, limit: 10).map(\.rowID) == [screenRow])
        #expect(try store.pendingCategories(version: "v1", screenshotsOnly: false, after: 0, limit: 10).map(\.rowID) == rows.values.sorted())
        let first = try #require(rows.values.min())
        #expect(try store.pendingCategories(version: "v1", screenshotsOnly: false, after: first, limit: 10).map(\.rowID) == [rows.values.max()])
        let label = PhotoStore.CategoryLabel(category: "Food", inPool: true, confidence: 0.9, margin: 0.5, zeroShotCategory: nil)
        try store.saveCategories(rows.values.map { ($0, label) }, version: "v1")
        #expect(try store.pendingCategories(version: "v1", screenshotsOnly: false, after: 0, limit: 10).isEmpty)
        #expect(try store.pendingCategories(version: "v2", screenshotsOnly: false, after: 0, limit: 10).count == 2)
    }

    @Test func descriptionsMatchByTellingWordsPerDescriberAndLeaveWithAnEdit() throws {
        _ = try store.sync([record("x"), record("y")], source: "a")
        let pending = try store.pendingDescriptions(PhotoQuery(), describer: "apple|p1", after: 0, limit: 10)
        #expect(pending.count == 2)
        let x = try #require(pending.first { $0.record.id == "x" }).rowID
        try store.saveDescriptions([(x, "A golden retriever on a beach at sunset.")], describer: "apple|p1")
        try store.saveDescriptions([(x, "A dog running by the sea.")], describer: "apple|p1")
        let y = try #require(pending.first { $0.record.id == "y" }).rowID
        #expect(try store.pendingDescriptions(PhotoQuery(), describer: "apple|p1", after: 0, limit: 10).map(\.record.id) == ["y"])
        try store.saveDescriptions([(y, "A cat asleep on a sofa.")], describer: "apple|p1")
        // "beach" is in no description and "a" in both, so neither tells a photo apart.
        #expect(try store.wordRanks(for: ["a dog beach"], limit: 10) == ["x": 1])
        #expect(try store.wordRanks(for: ["dog sofa"], limit: 10).isEmpty)
        #expect(try store.wordRanks(for: ["retriever"], limit: 10).isEmpty)
        var edited = record("x")
        edited.contentSignature = "2"
        _ = try store.sync([edited, record("y")], source: "a")
        #expect(try store.wordRanks(for: ["dog"], limit: 10).isEmpty)
    }

    @Test func aPhotosTextIsNilUntilReadAndTheIndexHoldsReadTextOnceAPhotoHasSome() throws {
        _ = try store.sync([record("ticket"), record("blank"), record("unread")], source: "a")
        let rows = Dictionary(uniqueKeysWithValues: try store.pendingText(PhotoQuery(), after: 0, limit: 10).map { ($0.record.id, $0.rowID) })
        #expect(try store.text(of: "ticket") == nil)
        try store.saveText([(try #require(rows["blank"]), "")])
        // A photo read without text is no text to rank by.
        #expect(try !store.holdsReadText())
        try store.saveText([(try #require(rows["ticket"]), "Booking code X7Q9")])
        #expect(try store.holdsReadText())
        #expect(try store.text(of: "ticket") == "Booking code X7Q9")
        #expect(try store.text(of: "blank") == "")
        #expect(try store.text(of: "unread") == nil)
        #expect(try store.text(of: "not in the index") == nil)
    }

    @Test func anOutlineASettledQueryUsesCarriesTheNameAskedFor() throws {
        _ = try store.sync([record("a")], source: "a")
        var query = PhotoQuery()
        query.placeCandidates = ["Kadıköy": [[Area(shape: .circle(center: Coordinate(latitude: 40.99, longitude: 29.03), radius: 1_000))]]]
        #expect(try store.settled(query).resolution.placeAreas.map(\.name) == ["Kadıköy"])
    }

    @Test func thePageSaysWhichTellingWordsEachPhotosTextHoldsAndItsAutoAlbum() throws {
        _ = try store.sync([record("ticket"), record("menu"), record("note"), record("unread")], source: "a")
        let rows = Dictionary(uniqueKeysWithValues: try store.pendingText(PhotoQuery(), after: 0, limit: 10).map { ($0.record.id, $0.rowID) })
        try store.saveText([
            (try #require(rows["ticket"]), "The booking code X7Q9 for Tbilisi"), (try #require(rows["menu"]), "The khachapuri menu, Tbilisi"),
            (try #require(rows["note"]), "The note"),
        ])
        // "the" is in every text and "tbilisi" in two of three, so neither tells photos apart; "Batumi" is in none.
        let found = try store.wordsFound(of: ["the Booking for tbilisi", "booking batumi X7Q9"], in: ["ticket", "menu", "note", "unread", "gone"])
        #expect(found == ["ticket": ["booking", "for", "x7q9"]])
        #expect(try store.wordsFound(of: [], in: ["ticket"]).isEmpty)

        try store.saveCategories([
            (try #require(rows["ticket"]), CategoryLabel(category: "Receipt", inPool: true, confidence: 0.9, margin: 0.5, zeroShotCategory: nil)),
            (try #require(rows["menu"]), CategoryLabel(category: "Food", inPool: false, confidence: 0.4, margin: 0.1, zeroShotCategory: nil)),
        ], version: "v1")
        #expect(try store.categories(of: ["ticket", "menu", "note", "gone"]) == ["ticket": "Receipt"])
    }

    @Test func hybridWordsAreTheTextReadFromAPhotoAndItsDescription() throws {
        _ = try store.sync([record("ticket"), record("menu"), record("blank")], source: "a")
        let rows = Dictionary(uniqueKeysWithValues: try store.pendingText(PhotoQuery(), after: 0, limit: 10).map { ($0.record.id, $0.rowID) })
        try store.saveText([
            (try #require(rows["ticket"]), "Booking code X7Q9 Tbilisi"), (try #require(rows["menu"]), "Khachapuri 12 GEL"),
            (try #require(rows["blank"]), ""),
        ])
        try store.saveDescriptions([(try #require(rows["blank"]), "A train ticket booking on a phone.")], describer: "apple|p1")
        #expect(try store.wordRanks(for: ["khachapuri"], limit: 10) == ["menu": 1])
        #expect(try store.wordRanks(for: ["ticket"], limit: 10) == ["blank": 1])
        #expect(try store.wordRanks(for: ["booking tbilisi"], limit: 10) == ["ticket": 1])
        try store.saveDescriptions([(try #require(rows["menu"]), "A restaurant menu in Georgia.")], describer: "apple|p1")
        #expect(try store.wordRanks(for: ["khachapuri restaurant"], limit: 10) == ["menu": 1])
        #expect(try store.withWords(among: ["ticket", "menu", "blank"]) == ["ticket", "menu", "blank"])
        var query = PhotoQuery()
        query.hybrid = true
        #expect(try store.filterCoverage(for: query).isEmpty)
        _ = try store.sync([record("ticket"), record("menu"), record("blank"), record("new")], source: "a")
        #expect(try store.filterCoverage(for: query) == [FilterCoverage(filter: .hybrid, covered: 3, of: 4)])
        #expect(try store.withWords(among: ["new"]).isEmpty)
    }

    @Test func evidenceIsTheCategoryWhetherTextWasReadAndThePieceOfItTheWordsFind() throws {
        _ = try store.sync([record("ticket"), record("blank"), record("unread")], source: "a")
        let rows = Dictionary(uniqueKeysWithValues: try store.pendingText(PhotoQuery(), after: 0, limit: 10).map { ($0.record.id, $0.rowID) })
        try store.saveText([
            (try #require(rows["ticket"]), "Train 7\nBooking code X7Q9 Tbilisi to Batumi, seat 42, coach 3, departs 08:15 from the central station"),
            (try #require(rows["blank"]), ""),
        ])
        try store.saveCategories([
            (try #require(rows["ticket"]), CategoryLabel(category: "Receipt", inPool: true, confidence: 0.9, margin: 0.5, zeroShotCategory: nil)),
            (try #require(rows["blank"]), CategoryLabel(category: "Message", inPool: false, confidence: 0.4, margin: 0.1, zeroShotCategory: nil)),
        ], version: "v1")
        let evidence = try store.evidence(ids: ["ticket", "blank", "unread", "gone"], words: ["booking code"])
        #expect(evidence["ticket"]?.category == "Receipt" && evidence["ticket"]?.hasText == true)
        #expect(evidence["ticket"]?.textMatch?.contains("Booking code X7Q9") == true)
        #expect(evidence["ticket"]?.textMatch?.contains("central station") == false)
        #expect(evidence["blank"] == PhotoEvidence(category: nil, hasText: false, textMatch: nil))
        #expect(evidence["unread"] == PhotoEvidence())
        #expect(evidence["gone"] == nil)
        #expect(try store.evidence(ids: ["ticket"])["ticket"]?.textMatch == nil)
    }

    @Test func everyNameAFilterIsGivenIsReportedWithWhatItWasTakenFor() throws {
        _ = try store.sync([record("a")], source: "a")
        try store.syncAlbums([
            PhotoAlbum(id: "x1", title: "Trip", kind: .album, photoIDs: []), PhotoAlbum(id: "x2", title: "trip", kind: .album, photoIDs: ["a"]),
        ], source: "a")
        let row = try #require(try store.rowIDs()["a"])
        try store.saveCategories([(row, CategoryLabel(category: "twitter_post", inPool: true, confidence: 0.9, margin: 0.5, zeroShotCategory: nil))], version: "v1")
        var query = PhotoQuery()
        query.albums = ["TRIP"]
        query.categories = ["Twitter Post"]
        #expect(try store.settled(query).resolution.resolvedFilters == [
            ResolvedFilter(filter: .album, asked: "TRIP", means: ["Trip", "trip"], ids: ["x1", "x2"]),
            ResolvedFilter(filter: .category, asked: "Twitter Post", means: ["twitter_post"]),
        ])
    }

    /// A coast or an island group: an outline of thousands of parts filters like one of a few.
    @Test func anOutlineOfThousandsOfPartsFiltersWithoutReachingAnExpressionLimit() throws {
        var inside = record("on the last island"), outside = record("at sea")
        inside.location = Coordinate(latitude: 19.995, longitude: 0.005)
        outside.location = Coordinate(latitude: 30, longitude: 30)
        _ = try store.sync([inside, outside], source: "a")
        var query = PhotoQuery()
        query.resolution.placeAreas = (0..<2_000).map { part in
            let south = Double(part) / 100
            return Area(shape: .polygon([
                Coordinate(latitude: south, longitude: 0), Coordinate(latitude: south, longitude: 0.01),
                Coordinate(latitude: south + 0.01, longitude: 0.01), Coordinate(latitude: south + 0.01, longitude: 0),
            ]))
        }
        var found = [String]()
        try store.scan(query, withVectors: false) { record, _ in found.append(record.id) }
        #expect(found == ["on the last island"])
    }

    @Test func aDatabaseFailureIsReportedInAFewWordsWithoutItsSQL() {
        let sql = "SELECT photo.* FROM photo WHERE " + String(repeating: "(minLatitude <= ? AND maxLatitude >= ?) OR ", count: 2_000) + "0"
        let failure = DatabaseError(resultCode: .SQLITE_ERROR, message: "Expression tree is too large (maximum depth 1000)", sql: sql)
        guard case .storage(let reason) = PhotoStore.storageFailure(failure) else { Issue.record("not a storage failure"); return }
        #expect(reason == "SQLite error 1: Expression tree is too large (maximum depth 1000)")
        guard case .storage(let long) = PhotoStore.storageFailure(DatabaseError(message: String(repeating: "x", count: 10_000))) else { Issue.record("not a storage failure"); return }
        #expect(long.count <= PhotoStore.storageReasonLimit)
    }

    @Test func aPhotoHoldingTheRareWordsOfASearchMatchesWithoutACommonOne() throws {
        _ = try store.sync([record("a"), record("b"), record("c"), record("d")], source: "a")
        let rows = Dictionary(uniqueKeysWithValues: try store.pendingText(PhotoQuery(), after: 0, limit: 10).map { ($0.record.id, $0.rowID) })
        try store.saveText([
            (try #require(rows["a"]), "github pull review"), (try #require(rows["b"]), "github request"),
            (try #require(rows["c"]), "request form"), (try #require(rows["d"]), "weather"),
        ])
        #expect(try store.wordRanks(for: ["github pull request"], limit: 10) == ["a": 1])
    }

    @Test func thePendingCursorVisitsEachPhotoOnceEvenForOldFractionalDates() throws {
        let old = Date(timeIntervalSince1970: 100_000_000.12345679)
        _ = try store.sync([record("x", date: old), record("y", date: old)], source: "a")
        let first = try store.pendingEmbeddings(after: nil, limit: 1)
        let second = try store.pendingEmbeddings(after: first.last?.cursor, limit: 1)
        let third = try store.pendingEmbeddings(after: second.last?.cursor, limit: 1)
        #expect(Set(first.map(\.record.id) + second.map(\.record.id)) == ["x", "y"])
        #expect(third.isEmpty)
    }

    @Test func pendingWorkIsListedOnlyForTheSourcesAsked() throws {
        _ = try store.sync([record("1")], source: "a")
        _ = try store.sync([record("2", source: "b\"")], source: "b\"")
        #expect(try store.pendingEmbeddings(from: ["a"], after: nil, limit: 10).map(\.record.id) == ["1"])
        #expect(try store.pendingEmbeddings(from: ["b\""], after: nil, limit: 10).map(\.record.id) == ["2"])
        #expect(try store.pendingEmbeddings(from: [], after: nil, limit: 10).isEmpty)
        #expect(Set(try store.pendingEmbeddings(from: nil, after: nil, limit: 10).map(\.record.id)) == ["1", "2"])
    }

    @Test func pendingVideosMatchBothTheQuerysSourcesAndTheSourcesAsked() throws {
        func video(_ id: String, source: String) -> PhotoRecord {
            var video = record(id, source: source)
            video.kind = .video
            return video
        }
        _ = try store.sync([video("va", source: "a")], source: "a")
        _ = try store.sync([video("vb", source: "b")], source: "b")
        var onlyB = PhotoQuery()
        onlyB.sources = ["b"]
        #expect(try store.pendingFrames(PhotoQuery(), from: ["a"], after: nil, limit: 10).map(\.record.id) == ["va"])
        #expect(try store.pendingFrames(onlyB, from: ["a", "b"], after: nil, limit: 10).map(\.record.id) == ["vb"])
        #expect(try store.pendingFrames(onlyB, from: ["a"], after: nil, limit: 10).isEmpty)
    }
}
