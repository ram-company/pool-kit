import CoreGraphics
import Foundation
import ImageIO
@testable import PoolFolderSource
import PoolSources
import Synchronization
import Testing
import UniformTypeIdentifiers

/// Probes that wait, as a blocked `open` does, until the test lets them go.
final class HeldProbes: Sendable {
    private struct Counts {
        var started = 0
        var finished = 0
        var waiting: [(started: Int, finished: Int, continuation: CheckedContinuation<Void, Never>)] = []

        mutating func reached() -> [CheckedContinuation<Void, Never>] {
            let done = waiting.filter { started >= $0.started && finished >= $0.finished }
            waiting.removeAll { started >= $0.started && finished >= $0.finished }
            return done.map(\.continuation)
        }
    }

    private let gate = DispatchSemaphore(value: 0)
    private let counts = Mutex(Counts())

    var started: Int { counts.withLock { $0.started } }
    var finished: Int { counts.withLock { $0.finished } }

    var probe: FolderSource.Probe {
        { [self] _ throws(SourceError) in
            for waiter in counts.withLock({ $0.started += 1; return $0.reached() }) { waiter.resume() }
            gate.wait()
            for waiter in counts.withLock({ $0.finished += 1; return $0.reached() }) { waiter.resume() }
        }
    }

    func release(_ count: Int) {
        for _ in 0..<count { gate.signal() }
    }

    /// Returns once at least `started` probes have started and `finished` have answered.
    func reached(started: Int = 0, finished: Int = 0) async {
        await withCheckedContinuation { continuation in
            let now = counts.withLock { counts in
                counts.waiting.append((started, finished, continuation))
                return counts.reached()
            }
            for waiter in now { waiter.resume() }
        }
    }
}

/// A time limit that has passed the moment it is waited on.
let passed: FolderSource.Sleep = { _ in }
/// A time limit that never passes while the test runs.
let never: FolderSource.Sleep = { _ in
    let (wait, keep) = AsyncStream<Never>.makeStream()
    for await _ in wait { }
    withExtendedLifetime(keep) { }
    throw CancellationError()
}

@Suite(.timeLimit(.minutes(1))) struct FolderSourceTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "pool-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "nested"), withIntermediateDirectories: true)
    }

    @Test func onlyFilesThatChangedAreOpenedAgain() async throws {
        let kept = root.appending(path: "kept.jpg"), edited = root.appending(path: "edited.jpg"), gone = root.appending(path: "gone.jpg")
        for file in [kept, edited, gone] { try Data("one".utf8).write(to: file) }
        // Whole seconds, which setting a file's date keeps exactly.
        let date: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)]
        try FileManager.default.setAttributes(date, ofItemAtPath: edited.path)
        let opened = Mutex<[String]>([])
        let source = try FolderSource(root: root, answerLimit: .seconds(10), probe: { _ in }, read: { file, source in
            opened.withLock { $0.append(file.url.lastPathComponent) }
            return PhotoRecord(
                id: file.url.path, source: source, contentSignature: (try? String(contentsOf: file.url, encoding: .utf8)) ?? "",
                creationDate: nil, modificationDate: file.modified, location: nil, kind: .photo, isScreenshot: false, isFavorite: false,
                pixelWidth: 1, pixelHeight: 1, duration: .zero, contentType: file.type,
            )
        })
        #expect(try await source.assets().count == 3)
        #expect(opened.withLock { $0.sorted() } == ["edited.jpg", "gone.jpg", "kept.jpg"])

        // Other bytes of the same size, with the date put back.
        try Data("two".utf8).write(to: edited)
        try FileManager.default.setAttributes(date, ofItemAtPath: edited.path)
        try FileManager.default.removeItem(at: gone)
        opened.withLock { $0 = [] }
        let second = try await source.assets()
        #expect(opened.withLock(\.self) == ["edited.jpg"])
        #expect(second.map(\.contentSignature).sorted() == ["one", "two"])
    }

    @Test func aVideoReadWithoutItsPlaceIsOpenedAgain() async throws {
        try Data("video".utf8).write(to: root.appending(path: "clip.mov"))
        let place = Mutex<Coordinate?>(nil), opened = Mutex(0)
        let source = try FolderSource(root: root, answerLimit: .seconds(10), probe: { _ in }, read: { file, source in
            opened.withLock { $0 += 1 }
            return PhotoRecord(
                id: file.url.path, source: source, contentSignature: "", creationDate: .distantPast, modificationDate: file.modified,
                location: place.withLock(\.self), kind: .video, isScreenshot: false, isFavorite: false,
                pixelWidth: 1, pixelHeight: 1, duration: .seconds(1), contentType: file.type,
            )
        })
        _ = try await source.assets()
        place.withLock { $0 = Coordinate(latitude: 1, longitude: 2) }
        #expect(try await source.assets().first?.location != nil)
        _ = try await source.assets()
        #expect(opened.withLock(\.self) == 2)
    }

    @Test func listsImagesWithTheirCaptureDateAndPlace() async throws {
        try writeJPEG(to: root.appending(path: "area.jpg"), width: 400, height: 300, properties: [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2025:07:04 18:22:10",
                kCGImagePropertyExifOffsetTimeOriginal: "-04:00",
            ],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 39.9543, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 75.1652, kCGImagePropertyGPSLongitudeRef: "W",
            ],
        ])
        try writeJPEG(to: root.appending(path: "nested/Screenshot 2025-01-01.jpg"), width: 100, height: 200, properties: [:])
        try Data("not an image".utf8).write(to: root.appending(path: "notes.txt"))

        let source = try FolderSource(root: root)
        let records = try await source.assets().sorted { $0.id < $1.id }

        #expect(records.count == 2)
        let area = try #require(records.first { $0.id.hasSuffix("area.jpg") })
        #expect(area.source == source.id)
        #expect(area.creationDate == ISO8601DateFormatter().date(from: "2025-07-04T22:22:10Z"))
        #expect(area.location == Coordinate(latitude: 39.9543, longitude: -75.1652))
        #expect(area.pixelWidth == 400 && area.pixelHeight == 300)
        let screenshot = try #require(records.first { $0.id.contains("Screenshot") })
        // A file's name is not a record of how it was made.
        #expect(!screenshot.isScreenshot)
        #expect(screenshot.location == nil)
        #expect(screenshot.creationDate != nil)
    }

    @Test func subfoldersAreAlbumsOfEverythingUnderThem() async throws {
        try FileManager.default.createDirectory(at: root.appending(path: "nested/deeper"), withIntermediateDirectories: true)
        try writeJPEG(to: root.appending(path: "top.jpg"), width: 10, height: 10, properties: [:])
        try writeJPEG(to: root.appending(path: "nested/a.jpg"), width: 10, height: 10, properties: [:])
        try writeJPEG(to: root.appending(path: "nested/deeper/b.jpg"), width: 10, height: 10, properties: [:])
        let albums = try await FolderSource(root: root).albums()
        let counts = Dictionary(uniqueKeysWithValues: albums.map { ($0.title, $0.photoIDs.count) })
        #expect(counts == ["nested": 2, "nested/deeper": 1])
    }

    @Test func indexingImageFollowsTheAppSizing() async throws {
        try writeJPEG(to: root.appending(path: "wide.jpg"), width: 2000, height: 500, properties: [:])
        let source = try FolderSource(root: root)
        let record = try #require(try await source.assets().first)
        let image = try #require(try await source.indexingImage(for: record, side: 224, lane: .local))
        #expect(try await source.indexingImage(for: record, side: 224, lane: .remote) == nil)
        // Short side 224, long side capped at three times that.
        #expect(image.width == 672)
        #expect(image.height == 168)
    }

    @Test func aChangedFileGetsANewContentSignature() async throws {
        let url = root.appending(path: "edit.jpg")
        try writeJPEG(to: url, width: 100, height: 100, properties: [:])
        let source = try FolderSource(root: root)
        let before = try #require(try await source.assets().first).contentSignature
        try writeJPEG(to: url, width: 300, height: 100, properties: [:])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path)
        let after = try #require(try await source.assets().first).contentSignature
        #expect(before != after)
    }

    @Test func parsesVideoLocations() {
        #expect(FolderSource.parseISO6709("+39.9543-075.1652+010.000/") == Coordinate(latitude: 39.9543, longitude: -75.1652))
        #expect(FolderSource.parseISO6709("garbage") == nil)
    }

    @Test func anImageThatCannotBeHadSaysWhy() async throws {
        try writeJPEG(to: root.appending(path: "kept.jpg"), width: 40, height: 30, properties: [:])
        try writeJPEG(to: root.appending(path: "gone.jpg"), width: 40, height: 30, properties: [:])
        try writeJPEG(to: root.appending(path: "broken.jpg"), width: 40, height: 30, properties: [:])
        try writeJPEG(to: root.appending(path: "nested/locked.jpg"), width: 40, height: 30, properties: [:])
        let source = try FolderSource(root: root)
        let records = try await source.assets()
        func record(_ name: String) throws -> PhotoRecord { try #require(records.first { $0.id.hasSuffix(name) }) }
        try FileManager.default.removeItem(at: root.appending(path: "gone.jpg"))
        try Data("not an image".utf8).write(to: root.appending(path: "broken.jpg"))

        #expect(try await source.image(for: record("kept.jpg"), longSide: 20).width == 20)
        await #expect(throws: ImageFailure.missing) { try await source.image(for: record("gone.jpg"), longSide: 20) }
        let error = await #expect(throws: ImageFailure.self) { try await source.image(for: record("broken.jpg"), longSide: 20) }
        guard case .unreadable = error else {
            Issue.record("expected unreadable, got \(String(describing: error))")
            return
        }

        // A folder that cannot be entered hides its files; they are not gone.
        let nested = root.appending(path: "nested")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: nested.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nested.path) }
        let locked = await #expect(throws: ImageFailure.self) { try await source.image(for: record("locked.jpg"), longSide: 20) }
        #expect(locked != .missing)
    }

    /// macOS holds the open of a protected folder until the person answers, and that call cannot be cancelled.
    @Test func aFolderThatDoesNotOpenInTimeIsNotAnsweringAndItsProbeIsLeftBehind() async throws {
        try writeJPEG(to: root.appending(path: "a.jpg"), width: 10, height: 10, properties: [:])
        let probes = HeldProbes()
        let source = try FolderSource(root: root, answerLimit: FolderSource.answerLimit, probe: probes.probe, sleep: passed)
        let notAnswering = SourceError.notAnswering(path: source.root.path)
        await #expect(throws: notAnswering) { try await source.assets() }
        await #expect(throws: notAnswering) { try await source.albums() }
        await #expect(throws: notAnswering) { try await source.requireAnswer() }
        // A watching service lists the folder every pass: each waits on the one open still held, never a new thread.
        await probes.reached(started: 1)
        #expect(probes.started == 1)

        // Answered later, the probe ends, its answer is dropped, and the next listing opens the folder again.
        probes.release(1)
        await probes.reached(finished: 1)
        // A wait that joins the open just answered gets its answer; once it is gone, a wait opens the folder anew.
        while probes.started < 2 { _ = try? await source.requireAnswer() }
        #expect(probes.started == 2)
        probes.release(1)
        await probes.reached(finished: 2)
    }

    @Test func anImageWhoseFolderDoesNotOpenInTimeIsNotAnswering() async throws {
        try writeJPEG(to: root.appending(path: "nested/a.jpg"), width: 10, height: 10, properties: [:])
        let record = try #require(try await FolderSource(root: root).assets().first)
        let probes = HeldProbes()
        let held = try FolderSource(root: root, answerLimit: FolderSource.answerLimit, probe: probes.probe, sleep: passed)
        defer { probes.release(4) }
        await #expect(throws: ImageFailure.notAnswering(path: URL(filePath: record.id).deletingLastPathComponent().path)) {
            try await held.image(for: record, longSide: 10)
        }
        #expect(await held.jobImage(for: record, side: 10) == nil)
        // Indexing takes it as out of time, so the photo is tried again rather than stored as unavailable.
        await #expect(throws: LoadTimedOut.self) { try await held.indexingImage(for: record, side: 10, lane: .local) }
        await probes.reached(started: 1)
        #expect(probes.started == 1)
    }

    @Test func aFolderThatAnswersAfterTheLimitIsNotAnswering() async throws {
        let probes = HeldProbes()
        defer { probes.release(1) }
        let source = try FolderSource(root: root, answerLimit: FolderSource.answerLimit, probe: probes.probe, sleep: passed)
        await #expect(throws: SourceError.notAnswering(path: source.root.path)) { try await source.assets() }
    }

    @Test func aFolderThatAnswersInTimeIsListedWhole() async throws {
        try writeJPEG(to: root.appending(path: "a.jpg"), width: 10, height: 10, properties: [:])
        try writeJPEG(to: root.appending(path: "nested/b.jpg"), width: 10, height: 10, properties: [:])
        let source = try FolderSource(root: root, answerLimit: FolderSource.answerLimit, probe: { _ throws(SourceError) in }, sleep: never)
        #expect(try await source.assets().count == 2)
    }

    @Test func aFolderPoolMayNotOpenFailsInsteadOfListingNothing() throws {
        let nested = root.appending(path: "nested")
        try FolderSource.openFirstEntry(nested)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: nested.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nested.path) }
        #expect(throws: SourceError.self) { try FolderSource.openFirstEntry(nested) }
    }

    private func writeJPEG(to url: URL, width: Int, height: Int, properties: [CFString: Any]) throws {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
    }
}
