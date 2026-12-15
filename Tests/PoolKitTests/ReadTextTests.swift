import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPlacesTesting
import PoolSourcesTesting
import Synchronization
import Testing

/// A reader that says when its first read starts and holds every read until released or cancelled.
struct HeldReader: TextReading {
    let reads: SlowBackend.Batches

    var shortSide: CGFloat { 1024 }

    func text(in image: CGImage) async -> String? {
        await reads.start()
        return "held"
    }
}

/// Tokyo, installed.
private struct OneCity: PlaceLookupLoading {
    static let tokyo = Places.Place(
        id: 1, name: "Tokyo", names: ["Tokyo"], region: "Tokyo", countryCode: "JP", country: "Japan", population: 9_000_000,
        coordinate: Coordinate(latitude: 35.68, longitude: 139.69))

    var isInstalled: Bool { true }

    func lookup() throws(PlacesError) -> any PlaceLookup { FixedPlaceLookup([Self.tokyo]) }
}

/// The time limit turns a job that never ends into a failure, not a hang.
@Suite(.timeLimit(.minutes(1))) struct ReadTextTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-text-\(UUID().uuidString)")

    /// A boarding pass saved as a screenshot, a photo of a receipt and a photo without text. Each image has its own
    /// width, which is how the reader tells them apart.
    static let texts: [(id: String, isScreenshot: Bool, text: String)] = [
        ("pass", true, "BOARDING PASS\nLH 123 Gate B42"), ("receipt", false, "Total 42.00\nThank you"), ("beach", false, ""),
    ]

    @available(macOS 26, iOS 26, visionOS 26, *)
    private func config(reader: (any TextReading)? = nil) throws -> PoolConfig {
        var config = try writerConfig(directory: directory, count: 0, backend: SlowBackend(delay: .zero, batches: .init()))
        var images = [String: CGImage]()
        var byWidth = [Int: String]()
        let records = try Self.texts.enumerated().map { n, photo in
            let width = 16 + n
            let context = try #require(CGContext(
                data: nil, width: width, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
            ))
            images[photo.id] = try #require(context.makeImage())
            byWidth[width] = photo.text
            return PhotoRecord(
                id: photo.id, source: "memory", contentSignature: "1", creationDate: Date(timeIntervalSince1970: Double(n)),
                modificationDate: nil, location: nil, kind: .photo, isScreenshot: photo.isScreenshot, isFavorite: false,
                pixelWidth: width, pixelHeight: 12, duration: .zero,
            )
        }
        config.photoLibrary = InMemoryAssetSource(records: records, images: images)
        config.textReader = reader ?? FixedTextReader { [byWidth] image in byWidth[image.width] }
        return config
    }

    private func words(_ words: Set<String>) -> PhotoQuery {
        var query = PhotoQuery()
        query.words = words
        return query
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func wordsFindNothingUntilTheTextJobHasReadThePhotosAndThenFindThem() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        let before = try await index.search(words(["boarding"]))
        #expect(before.matches.isEmpty)
        #expect(before.filterCoverage == [FilterCoverage(filter: .words, covered: 0, of: 3)])
        let unread = try await index.interpret("mug that says best dad")
        #expect(unread.candidates.map(\.reason) == [.incompleteIndex])

        let heard = Mutex<[IndexStatus]>([])
        @Sendable func follow() {
            let status = withObservationTracking { index.status } onChange: { follow() }
            heard.withLock { $0.append(status) }
        }
        follow()
        let summary = try await index.readText()
        await mainThreadCaughtUp()
        #expect(summary.read == 3 && summary.withText == 2 && summary.unreadable == 0)
        #expect(index.status == .ready(try committed(index.config)))
        #expect(heard.withLock { $0 }.contains { if case .readingText = $0 { true } else { false } })

        let found = try await index.search(words(["boarding"]))
        #expect(found.matches.map(\.photo.id) == ["pass"])
        #expect(found.filterCoverage.isEmpty)
        #expect(try await index.search(words(["total", "thank"])).matches.map(\.photo.id) == ["receipt"])
        var hybrid = PhotoQuery()
        hybrid.texts = ["gate"]
        hybrid.hybrid = true
        #expect(try await index.search(hybrid).filterCoverage.isEmpty)
        let read = try await index.interpret("mug that says best dad")
        #expect(read.candidates.map(\.reason) == [.notMeasured])
        // Nothing is left to read: a second job reads nothing.
        #expect(try await index.readText().read == 0)
    }

    /// The app's own text job stops when the power setting says so, as a pass does, and the rest is read later.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func thePowerSettingHoldsTheTextJob() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        let hot = Mutex(false)
        config.power = .custom { _ in hot.withLock { $0 } ? .pause : .run }
        config.resumesUnfinishedWork = false
        let index = PhotoIndex(config: config)
        try await index.index()
        hot.withLock { $0 = true }
        let paused = try await index.readText()
        #expect(paused.read == 0 && paused.paused == .byApp)
        await mainThreadCaughtUp()
        guard case .paused(.byApp, _) = index.status else { Issue.record("status \(index.status)"); return }
        #expect(index.unfinished.contains { $0.kind == .text })
        hot.withLock { $0 = false }
        let done = try await index.readText()
        #expect(done.read == 3 && done.paused == nil)
        #expect(!index.unfinished.contains { $0.kind == .text })
        // A summary written before the field existed reads as not paused.
        let older = #"{"read":3,"withText":2,"unreadable":0,"seconds":1}"#
        #expect(try JSONDecoder().decode(TextSummary.self, from: Data(older.utf8)).paused == nil)
    }

    /// Under the default setting, Low Power Mode leaves the app's own text job running and holds PoolKit's resumption.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func lowPowerHoldsOnlyTheTextPoolKitStarts() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        config.device = { DeviceConditions(isLowPowerModeEnabled: true, thermalState: .nominal, isCharging: false) }
        // No scheduler: nothing goes on by itself, and resumeUnfinished is called here.
        config.resumesUnfinishedWork = true
        let index = PhotoIndex(config: config)
        _ = try await index.index(options: config.indexOptions, origin: .app)
        WorkIntents(directory: config.directory).begin(UnfinishedWork(kind: .text, scope: PhotoQuery(), started: .now))
        #expect(await index.resumeUnfinished(time: .wrapUp) == .paused)
        #expect(index.unfinished.contains { $0.kind == .text })
        #expect(try await index.readText().read == 3)
    }

    /// Every embedded photo gets a likely score from its stored vector; an index with no vector gets none, and no model.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func likelyScoresComeFromTheStoredVectorsOnly() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try config()
        let index = PhotoIndex(config: config)
        let records = try await #require(config.photoLibrary).assets()
        let empty = try config.openIndex(config.model.signature, config.people, .writing)
        #expect(await index.likelyScores(empty, scope: PhotoQuery(), candidates: records, prompts: LikelyOrder.text) == nil)
        try await index.index()
        let store = try config.openIndex(config.model.signature, config.people, .writing)
        let scores = try #require(await index.likelyScores(store, scope: PhotoQuery(), candidates: records, prompts: LikelyOrder.text))
        #expect(Set(scores.keys) == ["pass", "receipt", "beach"])
        // Only the photos left to download are scored.
        let some = try #require(await index.likelyScores(store, scope: PhotoQuery(), candidates: records.filter { $0.id == "pass" }, prompts: LikelyOrder.text))
        #expect(Set(some.keys) == ["pass"])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aQueryNarrowsTheJobAndCoverageCountsWhatIsLeft() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        var screenshots = PhotoQuery()
        screenshots.kinds = [.screenshot]
        let summary = try await index.readText(in: screenshots)
        #expect(summary.read == 1 && summary.withText == 1)
        #expect(try await index.search(words(["boarding"])).matches.map(\.photo.id) == ["pass"])
        let receipt = try await index.search(words(["total"]))
        #expect(receipt.matches.isEmpty)
        #expect(receipt.filterCoverage == [FilterCoverage(filter: .words, covered: 1, of: 3)])
        #expect(try await index.readText().read == 2)
        #expect(try await index.search(words(["total"])).matches.map(\.photo.id) == ["receipt"])
    }

    /// The photos whose text the index holds as read.
    @available(macOS 26, iOS 26, visionOS 26, *)
    private func textRead(_ index: PhotoIndex) throws -> Set<String> {
        let store = try index.config.openIndex(index.config.model.signature, index.config.people, .reading)
        return try Set(Self.texts.map(\.id).filter { try store.text(of: $0) != nil })
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theNewestPhotosOfADateRangeAreReadAndALargerCountReadsOnlyThoseItAdds() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        var range = PhotoQuery()
        range.to = Date(timeIntervalSince1970: 2)
        #expect(try await index.readText(in: range, newest: 1).read == 1)
        #expect(try textRead(index) == ["receipt"])
        #expect(try await index.readText(in: range, newest: 5).read == 1)
        #expect(try textRead(index) == ["receipt", "pass"])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aCountSmallerThanWhatIsReadReadsNothingAndLeavesOlderPhotosUnread() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        #expect(try await index.readText(newest: 2).read == 2)
        #expect(try await index.readText(newest: 1).read == 0)
        #expect(try textRead(index) == ["beach", "receipt"])
        #expect(try await index.readText(newest: 3).read == 1)
        #expect(index.unfinished.isEmpty)
        await #expect { try await index.readText(newest: 0) } throws: { ($0 as? PhotoIndexError)?.code == "search.invalid_query" }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPhotoTheReaderCannotReadStaysUnreadForTheNextJob() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let fails = Mutex(true)
        let index = PhotoIndex(config: try config(reader: FixedTextReader { image in
            image.width == 16 && fails.withLock { $0 } ? nil : "sign \(image.width)"
        }))
        try await index.index()
        let first = try await index.readText()
        #expect(first.read == 2 && first.unreadable == 1)
        #expect(try await index.search(words(["sign"])).filterCoverage == [FilterCoverage(filter: .words, covered: 2, of: 3)])
        fails.withLock { $0 = false }
        let second = try await index.readText()
        #expect(second.read == 1 && second.unreadable == 0)
        #expect(try await index.search(words(["sign"])).totalCount == 3)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aCancelledJobThrowsCancelledPutsTheStatusBackAndTheNextReadsTheRest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let done = try await PhotoIndex(config: try config()).index()
        let reads = SlowBackend.Batches(held: true)
        let held = PhotoIndex(config: try config(reader: HeldReader(reads: reads)))
        let job = Task { try await held.readText() }
        await reads.firstStarted()
        job.cancel()
        let result = await job.result
        guard case .failure(let error) = result, case .indexing(.cancelled)? = error as? PhotoIndexError else {
            Issue.record("a cancelled text job returned \(result)")
            return
        }
        await mainThreadCaughtUp()
        #expect(held.status == .ready(done.progress))
        #expect(held.writer.isWriting == false)
        // The job is remembered with what it was asked to read until a call finishes it.
        #expect(held.unfinished.map(\.kind) == [.text])
        let index = PhotoIndex(config: try config())
        try await index.readText()
        #expect(try await index.search(words(["boarding"])).filterCoverage.isEmpty)
        #expect(index.unfinished.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aJobAskedWhileAPassRunsWaitsForItsTurn() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        let batches = SlowBackend.Batches(held: true)
        config.makeEmbedding = { _ in SlowBackend(delay: .zero, batches: batches) }
        let index = PhotoIndex(config: config)
        let pass = Task { try await index.index() }
        await batches.firstStarted()
        let job = Task { try await PhotoIndex(config: config).readText() }
        try await Task.sleep(for: .milliseconds(100))
        batches.release()
        #expect(try await pass.value.embedded == 3)
        #expect(try await job.value.read == 3)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aJobIsRefusedLikeAPassAndASearch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        try await PhotoIndex(config: config).index()
        var people = PhotoQuery()
        people.people = ["Ada"]
        await #expect { try await PhotoIndex(config: config).readText(in: people) } throws: { ($0 as? PhotoIndexError)?.code == "not_supported" }
        var album = PhotoQuery()
        album.albums = ["No such album"]
        await #expect { try await PhotoIndex(config: config).readText(in: album) } throws: { ($0 as? PhotoIndexError)?.code == "index.unknown_name" }
        var crossed = PhotoQuery()
        crossed.kinds = [.screenshot]
        crossed.excludeScreenshots = true
        await #expect { try await PhotoIndex(config: config).readText(in: crossed) } throws: { ($0 as? PhotoIndexError)?.code == "search.invalid_query" }
        config.photoLibrary = InMemoryAssetSource(failure: .access(.denied))
        await #expect { try await PhotoIndex(config: config).readText() } throws: { ($0 as? PhotoIndexError)?.code == "source.access_denied" }
    }

    /// A call the index refuses changes nothing stored: the job cut short before it stays owed as it was asked.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aRefusedJobLeavesTheUnfinishedOneAsItWasAskedAcrossARelaunch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        let hot = Mutex(false)
        config.power = .custom { _ in hot.withLock { $0 } ? .pause : .run }
        try await PhotoIndex(config: config).index()
        // A second source in the index: naming it is asking for another library's text, not a name the index lacks.
        var photos = try self.config()
        photos.photoLibrary = Colours.library(["red": (1, 0, 0)])
        try await PhotoIndex(config: photos).index()

        // The pass and the receipt are in the range, and the receipt is the newest of them.
        var range = PhotoQuery()
        range.to = Date(timeIntervalSince1970: 2)
        hot.withLock { $0 = true }
        #expect(try await PhotoIndex(config: config).readText(in: range, newest: 1).paused == .byApp)
        hot.withLock { $0 = false }
        let owed = PhotoIndex(config: config).unfinished
        #expect(owed.map(\.kind) == [.text] && owed.first?.scope == range && owed.first?.newest == 1)

        var people = PhotoQuery(), crossed = PhotoQuery(), album = PhotoQuery(), other = PhotoQuery(), noDays = PhotoQuery(), blank = PhotoQuery()
        (noDays.from, noDays.to) = (Date(timeIntervalSince1970: 1), Date(timeIntervalSince1970: 1))
        blank.words = [" "]
        people.people = ["Ada"]
        (crossed.kinds, crossed.excludeScreenshots) = ([.screenshot], true)
        album.albums = ["No such album"]
        other.sources = ["photos"]
        let refused = [
            (people, "not_supported"), (crossed, "search.invalid_query"), (album, "index.unknown_name"), (other, "not_supported"),
            (noDays, "search.invalid_query"), (blank, "search.invalid_query"),
        ]
        for (query, code) in refused {
            await #expect { try await PhotoIndex(config: config).readText(in: query) } throws: { ($0 as? PhotoIndexError)?.code == code }
            #expect(PhotoIndex(config: config).unfinished == owed, "after a call refused as \(code)")
        }
        await #expect { try await PhotoIndex(config: config).readText(newest: 0) } throws: { ($0 as? PhotoIndexError)?.code == "search.invalid_query" }
        #expect(PhotoIndex(config: config).unfinished == owed)
        var denied = config
        denied.photoLibrary = InMemoryAssetSource(failure: .access(.denied))
        await #expect { try await PhotoIndex(config: denied).readText() } throws: { ($0 as? PhotoIndexError)?.code == "source.access_denied" }
        #expect(PhotoIndex(config: config).unfinished == owed)

        // The next launch goes on with the job as it was asked: the newest photo of the range, and no other.
        config.resumesUnfinishedWork = true
        let relaunched = PhotoIndex(config: config)
        await Resumption.task(for: relaunched)?.value
        #expect(try textRead(relaunched) == ["receipt"])
        #expect(relaunched.unfinished.isEmpty)
    }

    /// An older version wrote a job's entry before it checked the call: one that can never be read is removed at the
    /// next launch, not gone on with at every one.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anEntryNoJobCanReadIsRemovedWhenWorkGoesOn() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        try await PhotoIndex(config: config).index()
        var people = PhotoQuery()
        people.people = ["Ada"]
        WorkIntents(directory: config.directory).begin(UnfinishedWork(kind: .text, scope: people, started: .now))
        #expect(PhotoIndex(config: config).unfinished.map(\.kind) == [.text])
        config.resumesUnfinishedWork = true
        let relaunched = PhotoIndex(config: config)
        await Resumption.task(for: relaunched)?.value
        #expect(relaunched.unfinished.isEmpty)
    }

    /// A job over part of the library neither replaces nor ends the unfinished one over all of it.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aNarrowerJobLeavesTheUnfinishedOneOverTheLibraryOwed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config()
        let hot = Mutex(false)
        config.power = .custom { _ in hot.withLock { $0 } ? .pause : .run }
        try await PhotoIndex(config: config).index()
        hot.withLock { $0 = true }
        #expect(try await PhotoIndex(config: config).readText().paused == .byApp)
        hot.withLock { $0 = false }
        #expect(PhotoIndex(config: config).unfinished.map(\.kind) == [.text])

        // Asked in an order: no job reads by it, so this is the library too, and the job before it stays covered.
        var ordered = PhotoQuery()
        ordered.sort = .newest
        hot.withLock { $0 = true }
        #expect(try await PhotoIndex(config: config).readText(in: ordered).paused == .byApp)
        hot.withLock { $0 = false }
        let owed = PhotoIndex(config: config).unfinished
        #expect(owed.first?.scope == ordered)

        var range = PhotoQuery()
        range.to = Date(timeIntervalSince1970: 2)
        #expect(try await PhotoIndex(config: config).readText(in: range, newest: 1).paused == nil)
        #expect(try textRead(PhotoIndex(config: config)) == ["receipt"])
        #expect(PhotoIndex(config: config).unfinished == owed)

        config.resumesUnfinishedWork = true
        let relaunched = PhotoIndex(config: config)
        await Resumption.task(for: relaunched)?.value
        #expect(try textRead(relaunched).isSuperset(of: ["pass", "receipt"]))
        #expect(relaunched.unfinished.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func photosThePersonStoppedSharingLeaveBeforeTheJobAndAWithheldLibraryRefusesIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Colours.library(["red": (1, 0, 0), "green": (0, 1, 0), "blue": (0, 0, 1)])
        var config = try config(reader: FixedTextReader(text: "sign"))
        config.photoLibrary = library
        let index = PhotoIndex(config: config)
        try await index.index()
        library.share(.only(["red", "green"]))
        #expect(try await index.readText().read == 2)
        #expect(try committed(config).total == 2)
        library.share(.withheld(.access(.denied)))
        await #expect { try await index.readText() } throws: { ($0 as? PhotoIndexError)?.code == "source.access_denied" }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aJobOnOneIndexOfTheDirectoryIsSeenByAnotherThatInterprets() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try config()
        let first = PhotoIndex(config: config)
        try await first.index()
        #expect(try await first.interpret("mug that says best dad").candidates.map(\.reason) == [.incompleteIndex])
        try await PhotoIndex(config: config).readText()
        #expect(try await first.interpret("mug that says best dad").candidates.map(\.reason) == [.notMeasured])
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPlaceWhosePhotosLeftAtTheStartOfAJobIsNotOfferedWhileTheJobRuns() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let records = [("tokyo", OneCity.tokyo.coordinate), ("plain", nil)].enumerated().map { n, photo in
            PhotoRecord(
                id: photo.0, source: "photos", contentSignature: "16x12", creationDate: Date(timeIntervalSince1970: Double(n)),
                modificationDate: nil, location: photo.1, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12, duration: .zero)
        }
        let image = try #require(Colours.image((1, 0, 0)))
        let library = SharingSource(records: records, images: ["tokyo": image, "plain": image])
        let reads = SlowBackend.Batches(held: true)
        var config = try config(reader: HeldReader(reads: reads))
        config.photoLibrary = library
        config.places = OneCity()
        let index = PhotoIndex(config: config)
        try await index.index()
        #expect(try await index.interpret("photos in Tokyo").candidates.contains { $0.payload == .place("Tokyo") })
        library.share(.only(["plain"]))
        let job = Task { try await index.readText() }
        await reads.firstStarted()
        #expect(try await index.interpret("photos in Tokyo").candidates.contains { $0.payload == .place("Tokyo") } == false)
        reads.release()
        #expect(try await job.value.read == 1)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aQueryForAnotherIndexedSourceIsRefusedNotReadAsNothingLeft() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let memory = try config()
        try await PhotoIndex(config: memory).index()
        var photos = try config(reader: FixedTextReader(text: "sign"))
        photos.photoLibrary = Colours.library(["red": (1, 0, 0)])
        try await PhotoIndex(config: photos).index()
        var other = PhotoQuery()
        other.sources = ["photos"]
        await #expect { try await PhotoIndex(config: memory).readText(in: other) } throws: { ($0 as? PhotoIndexError)?.code == "not_supported" }
        #expect(try await PhotoIndex(config: photos).readText(in: other).read == 1)
        // Without a source the job reads its own library, never the other one's photos.
        #expect(try await PhotoIndex(config: memory).readText().read == 3)
    }

    /// Every photo has the same vector, so images alone order them by id: beach, pass, receipt.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPlainSearchRanksByWordsOnceTextWasReadAndAQueryStillRanksByMeaningAlone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        let unread = try await index.search(text: "total")
        #expect(unread.matches.map(\.photo.id) == ["beach", "pass", "receipt"])
        #expect(unread.matches.allSatisfy { $0.fusion == nil } && unread.filterCoverage.isEmpty)

        try await index.readText()
        let read = try await index.search(text: "total")
        #expect(read.matches.map(\.photo.id) == ["beach", "receipt", "pass"])
        #expect(read.matches.map { $0.fusion != nil } == [false, true, true])
        var meaning = PhotoQuery()
        meaning.texts = ["total"]
        meaning.allowPartial = true
        let byMeaning = try await index.search(meaning)
        #expect(byMeaning.matches.map(\.photo.id) == ["beach", "pass", "receipt"])
        #expect(byMeaning.matches.allSatisfy { $0.fusion == nil })
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aMatchSaysWhichWordsOfTheSearchItsTextHoldsAndTheDatesAsked() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        #expect(try await index.search(text: "total").matches.allSatisfy { $0.reasons.isEmpty })
        try await index.readText()
        let plain = try await index.search(text: "thank you total")
        #expect(plain.matches.map(\.reasons) == [[], [.words(["thank", "you", "total"])], []])

        var asked = words(["boarding"])
        (asked.from, asked.to) = (Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: 10))
        let filtered = try await index.search(asked)
        #expect(filtered.matches.map(\.photo.id) == ["pass"])
        #expect(filtered.matches.first?.reasons == [.words(["boarding"]), .dates(from: asked.from, to: asked.to)])
    }

    /// A reason is what the index holds about the photo and the query, whichever way the search ranked.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPhotoSaysTheSameWordsForAPlainSearchAndAQueryWithItsText() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        try await index.readText()
        var query = PhotoQuery()
        query.texts = ["thank you total"]
        query.allowPartial = true
        let reasons = { (results: SearchResults) in Dictionary(uniqueKeysWithValues: results.matches.map { ($0.photo.id, $0.reasons) }) }
        let plain = reasons(try await index.search(text: "thank you total"))
        #expect(plain["receipt"] == [.words(["thank", "you", "total"])])
        #expect(reasons(try await index.search(query)) == plain)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func thePhotosTextIsNilUntilReadThenWhatWasReadAndEmptyWhenItShowsNone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config())
        try await index.index()
        let photos = Dictionary(uniqueKeysWithValues: try await index.search(text: "total").matches.map { ($0.photo.id, $0.photo) })
        let pass = try #require(photos["pass"]), beach = try #require(photos["beach"])
        #expect(try await index.text(of: pass) == nil)
        try await index.readText()
        #expect(try await index.text(of: pass) == "BOARDING PASS\nLH 123 Gate B42")
        #expect(try await index.text(of: beach) == "")
        var gone = pass
        gone.id = "not in the index"
        #expect(try await index.text(of: gone) == nil)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPhotosTextIsNotGivenOnceThePersonStopsSharingItWhileItIsRead() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try #require(Colours.image((1, 0, 0)))
        let records = ["kept", "sign"].enumerated().map { n, id in
            PhotoRecord(
                id: id, source: "photos", contentSignature: "16x12", creationDate: Date(timeIntervalSince1970: Double(n)),
                modificationDate: nil, location: nil, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12, duration: .zero)
        }
        let library = SharingSource(records: records, images: ["kept": image, "sign": image])
        var config = try config(reader: FixedTextReader(text: "EXIT"))
        config.photoLibrary = library
        let index = PhotoIndex(config: config)
        try await index.index()
        try await index.readText()
        #expect(try await index.text(of: records[1]) == "EXIT")
        // The selection changes after the call has checked it and before it answers.
        library.share(afterNextRead: .withheld(.access(.denied)))
        await #expect { try await index.text(of: records[1]) } throws: { ($0 as? PhotoIndexError)?.code == "source.access_denied" }
        library.share(.all)
        library.share(afterNextRead: .only(["kept"]))
        #expect(try await index.text(of: records[1]) == nil)
    }

    #if compiler(>=6.4) && canImport(Foundation, _version: 5027)
    @Test @available(macOS 27, iOS 27, visionOS 27, *) func aSubprogressCountsThePhotosReadOfThoseUnreadAndFinishes() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let parent = ProgressManager(totalCount: 2)
        let midway = Mutex<[Double]>([])
        let index = PhotoIndex(config: try config(reader: FixedTextReader { _ in
            midway.withLock { $0.append(parent.fractionCompleted) }
            return "text"
        }))
        try await index.index()
        try await index.readText(progress: parent.subprogress(assigningCount: 1))
        #expect(midway.withLock { $0 }.allSatisfy { $0 < 0.5 })
        #expect(parent.fractionCompleted == 0.5)
        // Nothing left to read: it still finishes.
        try await index.readText(progress: parent.subprogress(assigningCount: 1))
        #expect(parent.isFinished)
    }
    #endif
}
