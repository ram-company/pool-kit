import Foundation
import GRDB
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) @testable import PoolIndexSQLite
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolSearchScan
import PoolSources
import Testing

/// A search that scores from the file of vectors beside the index finds what one that reads the rows finds, whatever
/// has happened to the index or the file in between.
struct VectorBlockTests {
    private let url = temporaryURL("vectors").appending(path: PhotoStore.fileName)
    private var file: String { url.path + ".vectors" }
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func photo(_ index: Int, kind: PhotoKind = .photo, signature: String = "1") -> PhotoRecord {
        PhotoRecord(
            id: "photo-\(index)", source: "a", contentSignature: signature, creationDate: start.addingTimeInterval(Double(index) * 3_600), modificationDate: nil,
            // Every third photo has no place; the rest lie on a line through Berlin.
            location: index % 3 == 0 ? nil : Coordinate(latitude: 52.5 + Double(index % 50) * 0.01, longitude: 13.4),
            kind: kind, isScreenshot: false, isFavorite: index % 7 == 0, pixelWidth: 10, pixelHeight: 10, duration: .zero)
    }

    /// Every photo's row, embedded or not.
    private func rows(of store: PhotoStore) throws -> [String: Int64] {
        try store.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT localIdentifier, rowid FROM photo").map { ($0[0] as String, $0[1] as Int64) })
        }
    }

    /// 600 photos, every fifth a video with frames, pairs of them with one vector between them, and 20 not embedded yet.
    private func library(_ generator: inout SeededGenerator) throws -> PhotoStore {
        let store = try PhotoStore(url: url, signature: "test")
        _ = try store.sync((0..<600).map { photo($0, kind: $0 % 5 == 0 ? .video : .photo) }, source: "a", position: nil)
        let rows = try store.rowIDs()
        var vectors = [(rowID: Int64, vector: [Float])](), frames = [(rowID: Int64, frames: [(time: Double, vector: [Float])])]()
        var last = [Float]()
        for index in 0..<580 {
            guard let row = rows["photo-\(index)"] else { continue }
            // Photos that look the same to the model score the same: their order is their ids'.
            if index % 4 != 1 { last = generator.unitVector(dimension: 32) }
            vectors.append((row, last))
            if index % 5 == 0 { frames.append((row, [(1, generator.unitVector(dimension: 32)), (2, generator.unitVector(dimension: 32))])) }
        }
        try store.saveEmbeddings(vectors, failures: [])
        try store.saveFrames(frames)
        return store
    }

    private func texts(_ generator: inout SeededGenerator) -> [String: [Float]] {
        ["a dog": generator.unitVector(dimension: 32), "a cat": generator.unitVector(dimension: 32), "a car": generator.unitVector(dimension: 32)]
    }

    private func query(_ change: (inout PhotoQuery) -> Void = { _ in }) -> PhotoQuery {
        var query = PhotoQuery()
        query.texts = ["a dog"]
        query.limit = 25
        query.allowPartial = true
        change(&query)
        return query
    }

    /// The same matches in the same order with the same scores, and the same counts, both ways; and the store does
    /// hand over a block of every vector it holds, so one way is not the other in disguise.
    private func expectSame(_ query: PhotoQuery, in store: PhotoStore, texts: [String: [Float]], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let fromBlock = try await store.search(texts: texts).results(for: query)
        #expect(try store.withVectorBlock(PhotoQuery()) { $0.count } == store.progress().embedded, sourceLocation: sourceLocation)
        let fromRows = try await store.search(texts: texts, readingRows: true).results(for: query)
        #expect(fromBlock.matches == fromRows.matches, sourceLocation: sourceLocation)
        #expect(fromBlock.totalCount == fromRows.totalCount, sourceLocation: sourceLocation)
        #expect(fromBlock.hasMore == fromRows.hasMore, sourceLocation: sourceLocation)
        #expect(!fromRows.matches.isEmpty, sourceLocation: sourceLocation)
    }

    @Test func everyKindOfSearchRanksAsFromTheRows() async throws {
        var generator = SeededGenerator(seed: 7)
        let store = try library(&generator), texts = texts(&generator)
        #expect(!FileManager.default.fileExists(atPath: file))
        try await expectSame(query(), in: store, texts: texts)
        #expect(FileManager.default.fileExists(atPath: file))
        try await expectSame(query { $0.limit = 10; $0.offset = 35 }, in: store, texts: texts)
        try await expectSame(query { $0.from = start.addingTimeInterval(100 * 3_600); $0.to = start.addingTimeInterval(400 * 3_600) }, in: store, texts: texts)
        try await expectSame(query { $0.kinds = [.photo] }, in: store, texts: texts)
        try await expectSame(query { $0.kinds = [.video]; $0.favoritesOnly = true }, in: store, texts: texts)
        try await expectSame(query { $0.texts = ["a dog", "a cat"] }, in: store, texts: texts)
        try await expectSame(query { $0.texts = ["a dog", "a cat"]; $0.textMatch = .any }, in: store, texts: texts)
        try await expectSame(query { $0.excludedTexts = ["a car"] }, in: store, texts: texts)
        try await expectSame(query { $0.minimumScore = 0.1 }, in: store, texts: texts)
        try await expectSame(query { $0.distinct = true }, in: store, texts: texts)
        try await expectSame(query { $0.texts = []; $0.similarTo = "photo-17" }, in: store, texts: texts)
        try await expectSame(query { $0.areas = [Area(name: "north", shape: .circle(center: Coordinate(latitude: 52.8, longitude: 13.4), radius: 15_000))] }, in: store, texts: texts)
        try await expectSame(query { $0.boxes = [BoundingBox(minLatitude: 52.5, maxLatitude: 52.6, minLongitude: 13, maxLongitude: 14)] }, in: store, texts: texts)
        try await expectSame(query { $0.hasLocation = false; $0.limit = 500 }, in: store, texts: texts)
    }

    @Test func wordsRankBesideTheBlockAsBesideTheRows() async throws {
        var generator = SeededGenerator(seed: 8)
        let store = try library(&generator), texts = texts(&generator)
        let rows = try rows(of: store)
        try store.saveText((0..<600).compactMap { index in rows["photo-\(index)"].map { ($0, index % 9 == 0 ? "a dog on an invoice" : "") } })
        try await expectSame(query { $0.hybrid = true }, in: store, texts: texts)
        #expect(try await store.search(texts: texts).results(for: query { $0.hybrid = true }).matches.contains { $0.fusion != nil })
        try await expectSame(query { $0.words = ["invoice"] }, in: store, texts: texts)
    }

    @Test func aSearchSeesWhatAPassWroteSinceTheLast() async throws {
        var generator = SeededGenerator(seed: 9)
        let store = try library(&generator), texts = texts(&generator)
        let reader = try PhotoStore(url: url, signature: "test", readOnly: true)
        try await expectSame(query(), in: reader, texts: texts)

        // Vectors for the photos that had none, and one right on the text.
        var pending = try store.pendingEmbeddings(after: nil, limit: 100).map { (rowID: $0.rowID, vector: generator.unitVector(dimension: 32)) }
        pending[0].vector = texts["a dog"] ?? []
        try store.saveEmbeddings(pending, failures: [])
        let found = try await reader.search(texts: texts).results(for: query())
        #expect(found.matches.first?.score ?? 0 > 0.99)
        #expect(found.totalCount == 600)
        try await expectSame(query(), in: reader, texts: texts)
    }

    @Test func aPhotoEmbeddedAgainIsScoredByItsNewVector() async throws {
        var generator = SeededGenerator(seed: 10)
        let store = try library(&generator), texts = texts(&generator)
        let reader = try PhotoStore(url: url, signature: "test", readOnly: true)
        // Among stills: a video's score may be a frame's.
        let stills = query { $0.kinds = [.photo]; $0.limit = 600 }
        let best = try #require(try await reader.search(texts: texts).results(for: stills).matches.first)
        let row = try #require(try rows(of: store)[best.photo.id])

        // Stored again over the old vector, as a second model run does: the row stays, the vector does not.
        try store.saveEmbeddings([(row, (texts["a dog"] ?? []).map { -$0 })], failures: [])
        #expect(try await reader.search(texts: texts).results(for: stills).matches.last?.photo.id == best.photo.id)
        try await expectSame(stills, in: reader, texts: texts)

        // Its pixels changed: the vector goes at the listing and comes back from the new pixels.
        _ = try store.addListed([photo(Int(best.photo.id.dropFirst(6)) ?? 0, signature: "2")], source: "a", reach: nil)
        #expect(try await reader.search(texts: texts).results(for: stills).matches.contains { $0.photo.id == best.photo.id } == false)
        try store.saveEmbeddings([(row, texts["a dog"] ?? [])], failures: [])
        #expect(try await reader.search(texts: texts).results(for: stills).matches.first?.photo.id == best.photo.id)
        try await expectSame(stills, in: reader, texts: texts)
    }

    @Test func aPhotoThatLeftTheIndexLeavesTheFileWithTheWrite() async throws {
        var generator = SeededGenerator(seed: 11)
        let store = try library(&generator), texts = texts(&generator)
        let reader = try PhotoStore(url: url, signature: "test", readOnly: true)
        let best = try #require(try await reader.search(texts: texts).results(for: query()).matches.first)
        #expect(FileManager.default.fileExists(atPath: file))

        let kept = try store.photoIDs(source: "a").subtracting([best.photo.id])
        #expect(try store.keepOnly(kept, source: "a") == 1)
        // Gone before any search runs again, not only out of the results.
        #expect(!FileManager.default.fileExists(atPath: file))
        let after = try await reader.search(texts: texts).results(for: query { $0.limit = 600 })
        #expect(!after.matches.contains { $0.photo.id == best.photo.id })
        try await expectSame(query(), in: reader, texts: texts)
    }

    @Test func aFileThatDoesNotMatchTheIndexIsNotBelieved() async throws {
        var generator = SeededGenerator(seed: 12)
        let store = try library(&generator), texts = texts(&generator)
        try await expectSame(query(), in: store, texts: texts)
        let written = try Data(contentsOf: URL(filePath: file))
        let row = try #require(try rows(of: store)["photo-3"])
        /// Puts `bytes` where the file is, as another process or a restore would, and changes the index, so the
        /// next search reads the file anew rather than trust what this process mapped.
        func leave(_ bytes: Data?) throws {
            if let bytes { try bytes.write(to: URL(filePath: file), options: .atomic) } else { try FileManager.default.removeItem(atPath: file) }
            try store.saveEmbeddings([(row, generator.unitVector(dimension: 32))], failures: [])
        }

        // A crash between the index's commit and the file: the file is the older one.
        let pending = try store.pendingEmbeddings(after: nil, limit: 100).map { (rowID: $0.rowID, vector: generator.unitVector(dimension: 32)) }
        try store.saveEmbeddings(pending, failures: [])
        try await expectSame(query(), in: store, texts: texts)
        let newer = try Data(contentsOf: URL(filePath: file))
        try leave(written)
        try await expectSame(query(), in: store, texts: texts)

        // An index put back from a copy while the file stayed: the file is the newer one.
        _ = try store.keepOnly(try store.photoIDs(source: "a").subtracting(["photo-590", "photo-4"]), source: "a")
        try leave(newer)
        try await expectSame(query(), in: store, texts: texts)

        // Cut short, as a disk that filled leaves it; then not a vector file at all; then gone.
        try leave(written.prefix(written.count / 2))
        try await expectSame(query(), in: store, texts: texts)
        try leave(Data(repeating: 7, count: 4_096))
        try await expectSame(query(), in: store, texts: texts)
        try leave(nil)
        try await expectSame(query(), in: store, texts: texts)

        // Every search above left only these beside the index.
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).filter { $0.contains("vectors") }.sorted() == ["index.sqlite.vectors", "index.sqlite.vectors.lock"])

        // Another model's vectors under the same name: each model's search scores its own.
        let other = try PhotoStore(url: url, signature: "other")
        #expect(try other.withVectorBlock(PhotoQuery()) { $0.count } == nil)
        var smaller = SeededGenerator(seed: 99)
        try other.embedPending(dimension: 16, using: &smaller)
        let otherTexts = ["a dog": smaller.unitVector(dimension: 16)]
        try await expectSame(query(), in: other, texts: otherTexts)
        try await expectSame(query(), in: store, texts: texts)
        try await expectSame(query(), in: other, texts: otherTexts)
    }

    @Test func aFolderThatCannotBeWrittenIsSearchedFromTheRows() async throws {
        var generator = SeededGenerator(seed: 13)
        let store = try library(&generator), texts = texts(&generator)
        // A folder where the file's name is taken by something that is not a file.
        try FileManager.default.createDirectory(atPath: file, withIntermediateDirectories: false)
        #expect(try store.withVectorBlock(PhotoQuery()) { $0.count } == nil)
        #expect(try await store.search(texts: texts).results(for: query()).matches.count == 25)
    }

    @Test func theFileStaysOutOfBackups() async throws {
        var generator = SeededGenerator(seed: 14)
        let store = try library(&generator), texts = texts(&generator)
        _ = try await store.search(texts: texts).results(for: query())
        #expect(try URL(filePath: file).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }
}
