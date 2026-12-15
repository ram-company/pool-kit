import CoreGraphics
import Foundation
import ImageIO
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolFacesTesting
@_spi(PoolCLI) import PoolFaceGrouping
import PoolDownloadsTesting
import PoolFolderSource
import PoolSourcesTesting
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolPeopleTesting
@_spi(PoolCLI) import PoolPlacesTesting
@_spi(PoolCLI) import PoolSearchGrammar
import Testing
import UniformTypeIdentifiers

/// The vector of the first colour named in a text, so a search text may hold words a filter takes out.
private struct WordColorBackend: EmbeddingBackend {
    let base = ColorBackend()

    var imageSide: CGFloat { base.imageSide }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { try await base.imageEncoder(units) }

    func embed(text: String) async throws(ModelError) -> [Float] {
        let words = text.lowercased().split(separator: " ").map(String.init)
        guard let color = words.first(where: { ColorBackend.colors[$0] != nil }) else { throw .loadFailed("no colour in \(text)") }
        return try await base.embed(text: color)
    }
}

/// Tokyo and Paris, installed or not.
private struct TwoCities: PlaceLookupLoading {
    var isInstalled = true

    static let tokyo = Places.Place(
        id: 1, name: "Tokyo", names: ["Tokyo", "Токио"], region: "Tokyo", countryCode: "JP", country: "Japan", population: 9_000_000,
        coordinate: Coordinate(latitude: 35.68, longitude: 139.69))
    static let paris = Places.Place(
        id: 2, name: "Paris", names: ["Paris"], region: "Île-de-France", countryCode: "FR", country: "France", population: 2_000_000,
        coordinate: Coordinate(latitude: 48.86, longitude: 2.35))

    func lookup() throws(PlacesError) -> any PlaceLookup { FixedPlaceLookup([Self.tokyo, Self.paris]) }
}

@Suite struct InterpretTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-interpret-\(UUID().uuidString)")
    let context: InterpretationContext = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return InterpretationContext(now: calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 12))!, calendar: calendar, hemisphere: .northern)
    }()

    private func day(_ year: Int, _ month: Int, _ day: Int) -> Date? { context.calendar.date(from: DateComponents(year: year, month: month, day: day)) }

    private func writePhoto(_ name: String, red: CGFloat, green: CGFloat, taken: String, at place: Places.Place, in folder: URL) throws {
        let context = try #require(CGContext(
            data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        context.setFillColor(red: red, green: green, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(folder.appending(path: name) as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: taken],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: abs(place.coordinate.latitude), kCGImagePropertyGPSLatitudeRef: place.coordinate.latitude < 0 ? "S" : "N",
                kCGImagePropertyGPSLongitude: abs(place.coordinate.longitude), kCGImagePropertyGPSLongitudeRef: place.coordinate.longitude < 0 ? "W" : "E",
            ],
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
    }

    @available(macOS 26, iOS 26, visionOS 26, *) private func photoIndex(_ photos: URL, places: TwoCities = TwoCities()) throws -> PhotoIndex {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = try FolderSource(root: photos)
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in WordColorBackend() }
        config.downloader = CannedDownloader()
        config.places = places
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        return PhotoIndex(config: config)
    }

    private func names(_ results: SearchResults) -> Set<String> { Set(results.matches.map { URL(filePath: $0.photo.id).lastPathComponent }) }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func acceptedCandidatesCompileToTheQueryAndOnlyItsPhotosTakePart() async throws {
        let photos = directory.appendingPathExtension("photos")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: photos)
        }
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try writePhoto("red-tokyo-2024.jpg", red: 1, green: 0, taken: "2024:06:10 12:00:00", at: TwoCities.tokyo, in: photos)
        try writePhoto("green-tokyo-2024.jpg", red: 0, green: 1, taken: "2024:07:10 12:00:00", at: TwoCities.tokyo, in: photos)
        try writePhoto("red-paris-2025.jpg", red: 1, green: 0, taken: "2025:06:10 12:00:00", at: TwoCities.paris, in: photos)
        let index = try photoIndex(photos)
        try await index.index()

        let text = "red in Tokyo from 2024"
        let reading = try await index.interpret(text, in: context)
        #expect(reading.text == text)
        let place = try #require(reading.candidates.first { $0.payload == .place("Tokyo") })
        let date = try #require(reading.candidates.first { if case .dates = $0.payload { true } else { false } })
        #expect(reading.certain == [place.id, date.id])

        var expected = PhotoQuery()
        expected.texts = ["red"]
        expected.places = ["Tokyo"]
        expected.from = day(2024, 1, 1)
        expected.to = day(2025, 1, 1)
        let chosen = reading.query(accepting: reading.certain)
        #expect(chosen == expected)
        #expect(names(try await index.search(chosen)) == ["red-tokyo-2024.jpg", "green-tokyo-2024.jpg"])

        // Taking the place back puts its words where they were typed and lets Paris in again; a new query starts at the first page.
        let undone = reading.query(accepting: [date.id])
        #expect(undone.texts == ["red in Tokyo"])
        #expect(undone.places.isEmpty && undone.offset == 0)
        #expect(names(try await index.search(undone)) == ["red-tokyo-2024.jpg", "green-tokyo-2024.jpg"])
        #expect(names(try await index.search(reading.query(accepting: [place.id]))) == ["red-tokyo-2024.jpg", "green-tokyo-2024.jpg"])

        // Nothing accepted is the literal search of the text.
        var literal = reading.query(accepting: [])
        #expect(literal.texts == [text])
        literal.allowPartial = true
        let typed = try await index.search(text: text, limit: 50)
        #expect(try await index.search(literal).matches.map(\.photo.id) == typed.matches.map(\.photo.id))
        #expect(typed.totalCount == 3)

        // The dates were read against the context once; a later page of the same query keeps them.
        var next = chosen
        next.offset = 1
        #expect(next.from == chosen.from && next.to == chosen.to)
        #expect(try await index.search(next).matches.count == 1)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPlaceIsOnlySuggestedWhileAPhotoWaitsForItsPlaceAndNamesFollowEachPass() async throws {
        let photos = directory.appendingPathExtension("photos")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: photos)
        }
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try writePhoto("red-tokyo.jpg", red: 1, green: 0, taken: "2024:06:10 12:00:00", at: TwoCities.tokyo, in: photos)
        let index = try photoIndex(photos)
        try await index.index()
        #expect(try await index.interpret("red in Paris", in: context).candidates.isEmpty)
        #expect(try await index.interpret("red in Tokyo", in: context).certain.count == 1)

        // Paris gets a photo: the next pass makes it a name the text can use.
        try writePhoto("red-paris.jpg", red: 1, green: 0, taken: "2025:06:10 12:00:00", at: TwoCities.paris, in: photos)
        try await index.index()
        let paris = try await index.interpret("red in Paris", in: context)
        #expect(paris.candidates.map(\.payload) == [.place("Paris")])
        #expect(paris.certain.count == 1)

        // A located photo whose place is not read yet would be hidden by any place: places are only suggested.
        try writePhoto("green-paris.jpg", red: 0, green: 1, taken: "2025:07:10 12:00:00", at: TwoCities.paris, in: photos)
        let unplaced = try photoIndex(photos, places: TwoCities(isInstalled: false))
        try await unplaced.index()
        let waiting = try await unplaced.interpret("red in Paris", in: context)
        #expect(waiting.certain.isEmpty)
        #expect(waiting.candidates.map(\.reason) == [.incompleteIndex])
    }

    /// With people searchable, a place only photos the person stopped sharing hold is not read out of a text either.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func withFacesSetAPlaceOnlyUnsharedPhotosHoldIsNotRead() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let red = try #require(Colours.image((1, 0, 0)))
        let records = [("tokyo", TwoCities.tokyo), ("paris", TwoCities.paris)].map { id, place in
            PhotoRecord(
                id: id, source: "photos", contentSignature: "1", creationDate: day(2024, 6, 10), modificationDate: nil,
                location: place.coordinate, kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 16, pixelHeight: 12, duration: .zero)
        }
        let library = SharingSource(records: records, images: ["tokyo": red, "paris": red])
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = library
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in WordColorBackend() }
        config.downloader = CannedDownloader()
        config.places = TwoCities()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        config.faces = FaceSetup(source: "made-up", makeReader: { FixedFaceReader { _ in [] } }) { _ in PoolFaceGrouper(options: FaceGrouping.Options(link: 0.85, minimumNeighbours: 3, accept: 0.6, merge: 0.85)) }
        let index = PhotoIndex(config: config)
        try await index.index()
        #expect(try await index.interpret("red in Paris", in: context).candidates.map(\.payload) == [.place("Paris")])
        library.share(.only(["tokyo"]))
        #expect(try await index.interpret("red in Paris", in: context).candidates.isEmpty)
    }

    @Test func placesThatShareANameStayOneNameThatFiltersByAllOfThem() {
        let france = QueryNames.Place(
            name: "Paris", region: "Île-de-France", country: "France", coordinate: Coordinate(latitude: 48.86, longitude: 2.35),
            keys: ["paris", "parigi", "ile-de-france", "france", "fr"])
        let texas = QueryNames.Place(
            name: "Paris", region: "Texas", country: "United States", coordinate: Coordinate(latitude: 33.66, longitude: -95.56),
            keys: ["paris", "texas", "united states", "us"])
        let sydney = QueryNames.Place(
            name: "Sydney", region: "New South Wales", country: "Australia", coordinate: Coordinate(latitude: -33.87, longitude: 151.21),
            keys: ["sydney", "сидней", "new south wales", "australia", "au", "悉尼", "a", "on", "photos"])
        let vocabulary = QueryVocabulary(QueryNames(places: [france, texas, sydney], categories: ["receipt"]))
        let byName = Dictionary(uniqueKeysWithValues: vocabulary.places.map { ($0.name, $0) })
        // Both towns go by "paris": one name, and a filter by it keeps both.
        #expect(byName["Paris"]?.aliases == ["paris"])
        #expect(byName["Paris"]?.hemisphere == .northern)
        #expect(byName["Sydney"]?.hemisphere == .southern)
        #expect(byName["France"]?.aliases == ["france"])
        #expect(byName["United States"]?.aliases == ["united states"])
        // A name no place spells that way is shown as it is folded, and filters by exactly the places that go by it.
        #expect(byName["сидней"]?.aliases == ["сидней"])
        #expect(byName["悉尼"]?.aliases == ["悉尼"])
        #expect(byName["a"] == nil && byName["on"] == nil && byName["photos"] == nil)
        #expect(byName["us"] == nil && !vocabulary.places.contains { $0.aliases.contains("fr") })
        #expect(byName["parigi"]?.hemisphere == .northern)
        #expect(vocabulary.people.isEmpty && !vocabulary.supportsMe)
        #expect(vocabulary.categories == ["receipt"])
    }

    @Test func seasonsFollowTheRegionsHemisphere() {
        #expect(InterpretationContext.current(locale: Locale(identifier: "en_AU")).hemisphere == .southern)
        #expect(InterpretationContext.current(locale: Locale(identifier: "en_PG")).hemisphere == .southern)
        #expect(InterpretationContext.current(locale: Locale(identifier: "pt_AO")).hemisphere == .southern)
        #expect(InterpretationContext.current(locale: Locale(identifier: "en_US")).hemisphere == .northern)
        #expect(InterpretationContext.current(locale: Locale(identifier: "en_US")).calendar.identifier == .gregorian)
    }

    @Test func whatTheIndexHasNotReadOrTheHostCannotSearchIsNeverCertain() throws {
        let interpreter = QueryInterpreter(vocabulary: QueryVocabulary(places: [.init(name: "Tokyo")], people: [.init(id: "Anna")]))
        let reading = interpreter.interpret("videos with Anna in Tokyo", in: context)
        #expect(Set(reading.candidates.filter { $0.confidence == .certain }.map(\.payload)) == [.kind(.video), .person("Anna"), .place("Tokyo")])
        let read = reading.limited(to: QueryNames(), searchesPeople: true)
        #expect(Set(read.candidates.filter { $0.confidence == .certain }.map(\.payload)) == [.kind(.video), .place("Tokyo")])
        let unread = reading.limited(to: QueryNames(unplacedPhotos: 1), searchesPeople: false)
        #expect(unread.candidates.filter { $0.confidence == .certain }.map(\.payload) == [.kind(.video)])
        #expect(unread.candidates.first { $0.payload == .place("Tokyo") }?.reason == .incompleteIndex)
        #expect(unread.candidates.first { $0.payload == .person("Anna") }?.reason == .notSearchable)
        // Suggesting changes confidence only: the words, ranges and ids stay, so a host's chips stay put.
        #expect(unread.candidates.map(\.id) == reading.candidates.map(\.id))
        #expect(unread.candidates.map(\.range) == reading.candidates.map(\.range))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func onlyEnglishDatesPlacesAndKindsComeBackCertain() async throws {
        let photos = directory.appendingPathExtension("photos")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: photos)
        }
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try writePhoto("red-tokyo.jpg", red: 1, green: 0, taken: "2024:06:10 12:00:00", at: TwoCities.tokyo, in: photos)
        let index = try photoIndex(photos)
        try await index.index()

        let english = try await index.interpret("my favorite videos in Tokyo without people", in: context)
        let certain = english.candidates.filter { $0.confidence == .certain }.map(\.payload)
        #expect(certain == [.kind(.video), .place("Tokyo")])
        #expect(english.candidates.contains { $0.payload == .excludedText("people") && $0.reason == .notMeasured })
        // German and Russian are suggested only, whatever the rules read.
        #expect(try await index.interpret("Videos aus Tokyo vom Sommer 2024", in: context).certain.isEmpty)
        #expect(try await index.interpret("видео в Токио", in: context).certain.isEmpty)
    }
}
