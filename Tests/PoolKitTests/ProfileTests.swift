import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
@_spi(PoolCLI) @testable import PoolProfileHead
import PoolSourcesTesting
import Synchronization
import Testing

@Suite struct ProfileTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-profile-\(UUID().uuidString)")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// A head over ColorBackend's vectors: a red photo shows a dog, and nothing shows anything else.
    private static let head = head(for: "siglip2")

    private static func head(for model: String) -> ProfileHead {
        let signals = ProfileRecipe.signals(of: .current)
        let rows = signals.flatMap { signal -> [Float16] in [signal == "pets.dog" ? 10 : 0, 0, 0, -5] }
        return try! ProfileHead(json: try! JSONSerialization.data(withJSONObject: [
            "revision": 1, "catalog": ProfileCatalog.current.version, "model": model, "dimension": 3,
            "signals": signals.map { ["name": $0, "bar": 0, "photos": 1, "unit": "week", "prior": 0.3, "holder": ["a": 6, "b": 12], "other": ["a": 1, "b": 99]] },
            "weights": rows.withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString(),
        ]))
    }

    /// A green photo every third day for 200 days, and a red one every `redEvery` days.
    private func library(redEvery: Int = 14, redsAreScreenshots: Bool = false) throws -> SharingSource {
        let (records, images) = try pictures(redEvery: redEvery, redsAreScreenshots: redsAreScreenshots)
        return SharingSource(records: records, images: images)
    }

    private func pictures(redEvery: Int = 14, redsAreScreenshots: Bool = false) throws -> (records: [PhotoRecord], images: [String: CGImage]) {
        var images = [String: CGImage]()
        var records = [PhotoRecord]()
        func add(_ id: String, daysAgo: Int, red: Bool, screenshot: Bool = false) throws {
            let context = try #require(CGContext(
                data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(red: red ? 1 : 0, green: red ? 0 : 1, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
            images[id] = context.makeImage()
            records.append(PhotoRecord(
                id: id, source: "photos", contentSignature: "1", creationDate: now.addingTimeInterval(-Double(daysAgo) * 86_400 - 3_600), modificationDate: nil,
                location: nil, kind: screenshot ? .screenshot : .photo, isScreenshot: screenshot, isFavorite: false, pixelWidth: 16, pixelHeight: 12, duration: .zero))
        }
        for day in 0..<200 { try add("green-\(day)", daysAgo: day * 3, red: false) }
        for week in 0..<40 { try add("red-\(week)", daysAgo: week * redEvery, red: true, screenshot: redsAreScreenshots) }
        return (records, images)
    }

    @available(macOS 26, iOS 26, visionOS 26, *) private func index(_ source: any AssetSource, head: ProfileHead? = ProfileTests.head, limit: Int? = nil) -> PhotoIndex {
        var config = PoolConfig.testing(directory: directory)
        config.indexOptions.limit = limit
        config.photoLibrary = source
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in ColorBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        config.makeProfileHead = { head }
        return PhotoIndex(config: config)
    }

    private func dog(_ profile: PhotoProfile) -> Double? {
        if case .probability(let value) = profile.entries.first(where: { $0.trait == .dog })?.value { value } else { nil }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aProfileIsReadFromTheIndexAndOnlyTheApprovedOneCanBeSent() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try library()
        let photos = index(source)
        try await photos.index()

        let profile = try await photos.profile([.dog, .houseplants], now: now, calendar: calendar)
        #expect(try #require(dog(profile)) > 0.95)
        #expect(profile.entries[0].examples.allSatisfy { $0.hasPrefix("red-") })
        #expect(profile.entries[0].examples.count == 6)
        #expect(profile.entries[1].value == .unknown(.noEvidence))

        var review = ProfileReview(profile)
        review.setShared(false, for: .houseplants)
        let sent = String(decoding: try JSONEncoder().encode(review.approved()), as: UTF8.self)
        #expect(sent.contains(#""pets.dog":{"#))
        #expect(!sent.contains("red-") && !sent.contains("houseplants"))

        source.share(.only(Set((0..<200).map { "green-\($0)" })))
        #expect(try #require(dog(try await photos.profile([.dog], now: now, calendar: calendar))) < 0.1)
        source.share(.withheld(.unreadable("not now")))
        await #expect(throws: PhotoIndexError.self) { try await photos.profile([.dog], now: now, calendar: calendar) }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func screenshotsDoNotCount() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let screens = index(try library(redsAreScreenshots: true))
        try await screens.index()
        #expect(try #require(dog(try await screens.profile([.dog], now: now, calendar: calendar))) < 0.1)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func fortyPhotosOnOneDayCountOnce() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let oneDay = index(try library(redEvery: 0))
        try await oneDay.index()
        #expect(try #require(dog(try await oneDay.profile([.dog], now: now, calendar: calendar))) < 0.2)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aConfigWithoutScorersSaysSo() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let none = index(try library(), head: nil)
        await #expect { try await none.profile() } throws: { error in
            if case PhotoIndexError.notSupported = error { true } else { false }
        }
        let another = index(try library(), head: Self.head(for: "another-model"))
        await #expect { try await another.profile() } throws: { error in
            if case PhotoIndexError.notSupported = error { true } else { false }
        }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func itemsAreOrderedByHowManyDaysShowSomethingLikeThem() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try library()
        let photos = index(source)
        try await photos.index()

        let profile = try await photos.fit(of: [FitItem(id: "b", text: "blue"), FitItem(id: "r", text: "red"), FitItem(id: "g", text: "green")], now: now, calendar: calendar)
        #expect(profile.unknown == nil)
        #expect(profile.entries.map(\.id) == ["r", "g", "b"])
        #expect(profile.entries.map(\.level) == [.likely, .likely, .unlikely])
        #expect(profile.likely == ["r", "g"])
        #expect(FitReview(profile).approved().items.map(\.fit) == [0.95, 0.95, 0.05])

        source.share(.only(Set((0..<200).map { "green-\($0)" })))
        #expect(try await photos.fit(of: [FitItem(id: "r", text: "red")], now: now, calendar: calendar).likely.isEmpty)
        let longAgo = try await photos.fit(of: [FitItem(id: "g", text: "green")], now: now.addingTimeInterval(86_400 * 700), calendar: calendar)
        #expect(longAgo.unknown == .tooFewPhotos)
        #expect(longAgo.entries.map(\.level) == [.unsure])
        #expect(try await photos.fit(of: [], now: now, calendar: calendar) == PhotoFit(entries: []))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aProfileAndFitsAreReadFromWhatIsIndexedSoFar() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try library()
        let nothing = index(source)
        #expect(try await nothing.profile([.dog], now: now, calendar: calendar).entries.map(\.value) == [.unknown(.stillIndexing)])
        #expect(try await nothing.fit(of: [FitItem(id: "r", text: "red")], now: now, calendar: calendar).unknown == .stillIndexing)

        try await index(source, limit: 20).index()
        let few = try await nothing.profile([.dog], now: now, calendar: calendar)
        #expect(few.entries[0].value == .unknown(.stillIndexing))
        #expect(abs(few.entries[0].coverage - 20.0 / 240) < 1e-9)
        // The newest 20, each taken at 07:00 UTC: the greens of 0, 3 … 45 days ago (16) and the reds of 0, 14, 28 and 42
        // (4). The reds of 0 and 42 days ago share their day with a green, so 18 days have a photo.
        #expect(few.library == .init(photos: 20, days: 18))
        let fewFits = try await nothing.fit(of: [FitItem(id: "r", text: "red")], now: now, calendar: calendar)
        #expect(fewFits.unknown == .stillIndexing)
        #expect(abs(fewFits.coverage - 20.0 / 240) < 1e-9)

        try await index(source, limit: 100).index()
        let rough = try await nothing.profile([.dog], now: now, calendar: calendar)
        #expect(try #require(dog(rough)) > 0.9)
        #expect(abs(rough.entries[0].coverage - 120.0 / 240) < 1e-9)
        let fits = try await nothing.fit(of: [FitItem(id: "r", text: "red"), FitItem(id: "b", text: "blue")], now: now, calendar: calendar)
        #expect(fits.unknown == nil && fits.likely == ["r"])
        #expect(abs(fits.coverage - 0.5) < 1e-9)

        try await index(source).index()
        #expect(try await nothing.profile([.dog], now: now, calendar: calendar).entries[0].coverage == 1)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anEmptyLibraryIsTooFewPhotosNotStillIndexing() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = index(SharingSource(records: [], images: [:]))
        try await photos.index()
        let profile = try await photos.profile([.dog, .houseplants], now: now, calendar: calendar)
        #expect(profile.entries.map(\.value) == [.unknown(.tooFewPhotos), .unknown(.tooFewPhotos)])
        #expect(profile.entries.map(\.coverage) == [1, 1])
        #expect(try await photos.fit(of: [FitItem(id: "r", text: "red")], now: now, calendar: calendar).unknown == .tooFewPhotos)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func whileTheLibraryIsStillListedAWindowCountsOnlyAsFarAsTheListingHasReached() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (records, images) = try pictures()
        let newestFirst = records.sorted { ($0.creationDate ?? .distantPast, $0.id) > ($1.creationDate ?? .distantPast, $1.id) }
        var source = RunsSource(id: "photos", records: newestFirst, run: 120, images: images)
        let index = Mutex<PhotoIndex?>(nil)
        let midway = Mutex<(profile: PhotoProfile, fit: PhotoFit)?>(nil)
        source.between = { [now, calendar] _ in
            guard let photos = index.withLock({ $0 }) else { return nil }
            // The listing goes no further until its first run has its vectors and a profile has been read from them.
            for _ in 0..<500 {
                if let profile = try? await photos.profile([.dog, .houseplants], now: now, calendar: calendar), profile.library?.photos == 120,
                   let fit = try? await photos.fit(of: [FitItem(id: "r", text: "red")], now: now, calendar: calendar) {
                    midway.withLock { $0 = (profile, fit) }
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return nil
        }
        let photos = self.index(source)
        index.withLock { $0 = photos }
        try await photos.index()

        let read = try #require(midway.withLock { $0 })
        let reached = try #require(newestFirst[119].creationDate)
        let listedDays = try #require(calendar.dateComponents([.day], from: reached, to: now).day)
        #expect(try #require(dog(read.profile)) > 0.9)
        #expect(read.profile.entries[1].value == .unknown(.stillIndexing))
        #expect(read.profile.entries[0].coverage < 1)
        #expect(abs(read.profile.entries[0].coverage - Double(listedDays / 7) / 104) < 0.02)
        #expect(read.fit.coverage == read.profile.entries[0].coverage)
        #expect(read.fit.likely == ["r"])

        let whole = try await photos.profile([.dog, .houseplants], now: now, calendar: calendar)
        #expect(whole.entries.map(\.coverage) == [1, 1])
        #expect(whole.entries[1].value == .unknown(.noEvidence))
    }

    @Test func theStandardSetupHasScorersForItsSearchModel() {
        let config = PoolConfig.testing(directory: directory)
        #expect(config.makeProfileHead()?.model == config.model.id)
    }
}
