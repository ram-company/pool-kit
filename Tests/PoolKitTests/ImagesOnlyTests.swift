import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolCategoriesHead
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloads
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolModelsSigLIP
@_spi(PoolCLI) import PoolPeopleTesting
import PoolSourcesTesting
import Synchronization
import Testing

/// A config made with `searchesText: false`: what it installs, what works and what it refuses.
@Suite(.timeLimit(.minutes(1))) struct ImagesOnlyTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "poolkit-images-only-\(UUID().uuidString)")

    private static let red = (CGFloat(1), CGFloat(0), CGFloat(0)), blue = (CGFloat(0), CGFloat(0), CGFloat(1))

    private static func image(_ color: (CGFloat, CGFloat, CGFloat)) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
        return try #require(context.makeImage())
    }

    /// Two red photos and a blue one taken within a minute, and a red one added to the library an hour from now.
    private static func library() throws -> SharingSource {
        var images = [String: CGImage]()
        let photos: [(id: String, color: (CGFloat, CGFloat, CGFloat), seconds: Double, added: Date?)] = [
            ("red", red, 0, nil), ("red-2", red, 20, nil), ("blue", blue, 40, nil), ("new-red", red, 86_400, Date().addingTimeInterval(3_600)),
        ]
        let records = try photos.map { photo in
            images[photo.id] = try image(photo.color)
            return PhotoRecord(
                id: photo.id, source: "photos", contentSignature: "1", creationDate: Date(timeIntervalSince1970: 1_000 + photo.seconds),
                modificationDate: nil, location: nil, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12,
                duration: .zero, addedDate: photo.added)
        }
        let library = SharingSource(records: records, images: images)
        library.share(.only(["red", "red-2", "blue"]))
        return library
    }

    /// The colour backend reads text, so whatever is refused is refused by the config. The labelers are the standard setup's.
    private func config(_ library: SharingSource, searchesText: Bool) -> PoolConfig {
        var config = PoolConfig.standard(directory: root, searchesText: searchesText)
        config.device = { DeviceConditions(isLowPowerModeEnabled: false, thermalState: .nominal, isCharging: true) }
        config.photoLibrary = library
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in ColorBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.resumesUnfinishedWork = false
        return config
    }

    private func refuses(_ what: Comment, _ call: () async throws -> Void) async {
        do {
            try await call()
            Issue.record(what)
        } catch {
            guard let error = error as? PhotoIndexError, case .notSupported(let reason) = error else { Issue.record(error, what); return }
            #expect(error.code == "not_supported" && reason.contains("searchesText"), what)
        }
    }

    @Test func aConfigSearchesTextUnlessItIsToldNotTo() {
        #expect(PoolConfig.standard(directory: root).searchesText)
        #expect(!PoolConfig.standard(directory: root, searchesText: false).searchesText)
    }

    /// The first count an install reports carries the total of what is missing; both stop there, with no network to fetch from.
    @Test func itInstallsTheImageModelAloneAndTheDefaultInstallsEverything() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for (searchesText, total) in [(false, Int64(92_663_634)), (true, 376_215_237 + Int64(PhotoCategoryHead.published.byteCount))] {
            let config = PoolConfig.standard(directory: root, searchesText: searchesText)
            let downloader = CannedDownloader(), totals = Mutex<Set<Int64>>([])
            let install = try #require(config.installMissing)
            await #expect { try await install(config.model, downloader) { _, total in totals.withLock { _ = $0.insert(total) } } } throws: {
                ($0 as? PhotoIndexError)?.code == "model.download_failed"
            }
            #expect(totals.withLock { $0 } == [total])
            let asked = downloader.requests.compactMap(\.url?.absoluteString)
            #expect(!asked.isEmpty)
            if !searchesText { #expect(asked.allSatisfy { $0.hasPrefix("https://models.pool.day/models/siglip2-vision/") }) }
        }
    }

    @Test func picturesAreIndexedComparedAndGroupedAsWithText() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = PhotoIndex(config: config(try Self.library(), searchesText: false))
        let summary = try await photos.index()
        #expect(summary.progress.isComplete && summary.progress.embedded == 3)
        #expect(try await photos.similarGroups().map { $0.photos.map(\.id) } == [["red", "red-2"]])
        var like = PhotoQuery()
        like.similarTo = "red"
        #expect(try await photos.search(like).matches.first?.photo.id == "red-2")
        let picture = try await photos.embedding(of: try Self.image(Self.blue))
        let blue = try #require(try await photos.search(like).matches.map(\.photo).first { $0.id == "blue" })
        let stored = try #require(try await photos.embedding(of: blue))
        #expect(try #require(picture.similarity(to: stored)) > 0.99)
        #expect(try await photos.fit(of: [FitItem(id: "blue", image: Self.image(Self.blue))]).entries.count == 1)
    }

    @Test func whatEmbedsATextIsRefusedAndSaysWhatToSet() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = PhotoIndex(config: config(try Self.library(), searchesText: false))
        try await photos.index()
        await refuses("a text search") { _ = try await photos.search(text: "red") }
        await refuses("a text left out") {
            var without = PhotoQuery()
            (without.similarTo, without.excludedTexts) = ("red", ["blue"])
            _ = try await photos.search(without)
        }
        await refuses("a text's embedding") { _ = try await photos.embedding(of: "red") }
        await refuses("a picture compared with texts") { _ = try await photos.similarities(of: try Self.image(Self.red), to: ["red"]) }
        await refuses("a watch") { try photos.watch("reds", for: "red") }
    }

    /// An app that turns text off keeps the watches its index holds; photos added meanwhile wait until text is back on.
    @Test func watchesAnIndexHoldsWaitWhileTextIsOffAndCatchUpOnceItIsOn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Self.library()
        let before = PhotoIndex(config: config(library, searchesText: true))
        try before.watch("reds", for: "red")
        try await before.index()

        library.share(.all)
        let without = PhotoIndex(config: config(library, searchesText: false))
        #expect(try await without.index().progress.embedded == 4)
        #expect(try await without.unreadMatches(for: "reds").isEmpty)

        let after = PhotoIndex(config: config(library, searchesText: true))
        try await after.index()
        #expect(try await after.unreadMatches(for: "reds").map(\.photo.id) == ["new-red"])
    }

    /// A whole install that stopped halfway can leave the classifier's files: without text they are not looked at.
    @Test func noLabelerIsMadeWhateverAnotherInstallLeftInTheFolder() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let classifier = Models.directory(in: root).appending(path: "category_classifier.mlmodelc")
        try FileManager.default.createDirectory(at: classifier, withIntermediateDirectories: true)
        let without = PoolConfig.standard(directory: root, searchesText: false), with = PoolConfig.standard(directory: root)
        #expect(try without.makeScreenshotLabeler(without.model) == nil)
        #expect(throws: ModelError.notInstalled("siglip2")) { try with.makeScreenshotLabeler(with.model) }
    }

    private static func url(_ name: String) -> URL { URL(string: "https://assets.downloads.test/\(name)")! }

    private static func pin(_ path: String, _ body: String) throws -> Models.Pin {
        let file = FileManager.default.temporaryDirectory.appending(path: "poolkit-hash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(body.utf8).write(to: file)
        return Models.Pin(relativePath: path, url: url(path), byteCount: Int64(body.utf8.count), sha256: try Checksum.sha256(of: file))
    }

    @Test func turningTextOnLaterFetchesOnlyTheRestAndCountsTheImageModelAsDone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let vision = try Self.pin("vision.bin", "vision"), text = try Self.pin("text.bin", "text"), headFile = try Self.pin("head.json", "head")
        let head = PhotoCategoryHead.Pin(url: headFile.url, byteCount: Int(headFile.byteCount), sha256: headFile.sha256)
        let downloader = CannedDownloader([vision.url: .body(Data("vision".utf8)), text.url: .body(Data("text".utf8)), head.url: .body(Data("head".utf8))])

        try await PoolConfig.installStandard(in: root, downloader: downloader, models: [vision], head: nil) { _, total in #expect(total == 6) }
        #expect(downloader.requests.compactMap(\.url) == [vision.url])
        #expect(Models.isInstalled(in: root, pins: [vision]) && !Models.isInstalled(in: root, pins: [vision, text]))
        #expect(!PhotoCategoryHead.isInstalled(in: root, pin: head))

        let heard = Mutex<[Int64]>([])
        try await PoolConfig.installStandard(in: root, downloader: downloader, models: [vision, text], head: head) { done, total in
            #expect(total == 14)
            heard.withLock { $0.append(done) }
        }
        #expect(Set(downloader.requests.dropFirst().compactMap(\.url)) == [text.url, head.url])
        #expect(heard.withLock { $0.last } == 14)
        #expect(Models.isInstalled(in: root, pins: [vision, text]) && PhotoCategoryHead.isInstalled(in: root, pin: head))
    }

    /// In a folder two apps share, the one without text finds the other's whole install, and repairing a file of it leaves the rest counted.
    @Test func anAppWithoutTextUsesAnothersWholeInstallAndNeverUndoesIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let vision = try Self.pin("vision.bin", "vision"), text = try Self.pin("text.bin", "text")
        let replies: [URL: CannedDownloader.Reply] = [vision.url: .body(Data("vision".utf8)), text.url: .body(Data("text".utf8))]
        try await PoolConfig.installStandard(in: root, downloader: CannedDownloader(replies), models: [vision, text], head: nil) { _, _ in }

        let second = CannedDownloader(replies)
        try await PoolConfig.installStandard(in: root, downloader: second, models: [vision], head: nil) { _, _ in Issue.record("Nothing is missing.") }
        #expect(second.requests.isEmpty)

        try Data("cut".utf8).write(to: Models.directory(in: root).appending(path: vision.relativePath))
        #expect(!Models.isInstalled(in: root, pins: [vision]))
        try await PoolConfig.installStandard(in: root, downloader: second, models: [vision], head: nil) { _, _ in }
        #expect(second.requests.compactMap(\.url) == [vision.url])
        #expect(Models.isInstalled(in: root, pins: [vision]) && Models.isInstalled(in: root, pins: [vision, text]))
    }
}
