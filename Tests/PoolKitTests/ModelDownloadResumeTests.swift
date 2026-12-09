import Foundation
import Observation
@_spi(PoolCLI) import PoolCategoriesHead
import PoolDownloads
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolModelsSigLIP
import Synchronization
import Testing

/// A downloader as the app finds it when it starts again: a transfer an earlier run began says at once
/// how many bytes it has, and ends when the test lets it. It answers for one background session.
private final class RejoinedDownloader: Downloader {
    private let bodies: [URL: Data]
    private let had: [URL: Int64]
    private let joins = AsyncStream.makeStream(of: Void.self)
    private let asks = AsyncStream.makeStream(of: URL.self)
    private let waiting = Mutex<(isOpen: Bool, held: [CheckedContinuation<Void, Never>])>((false, []))

    init(bodies: [URL: Data], had: [URL: Int64]) {
        self.bodies = bodies
        self.had = had
    }

    func firstJoin() async {
        for await _ in joins.stream { break }
    }

    /// Returns once `url` has been asked for.
    func asked(for url: URL) async {
        for await asked in asks.stream where asked == url { break }
    }

    func release() {
        let held = waiting.withLock { state in
            state.isOpen = true
            defer { state.held = [] }
            return state.held
        }
        for download in held { download.resume() }
    }

    func download(_ request: URLRequest) async throws(DownloadError) -> (file: URL, status: Int?) {
        try await download(request) { _ in }
    }

    func download(_ request: URLRequest, received: @escaping @Sendable (Int64) -> Void) async throws(DownloadError) -> (file: URL, status: Int?) {
        guard let url = request.url, let body = bodies[url] else { throw .failed("no such file") }
        asks.continuation.yield(url)
        if let had = had[url] {
            received(had)
            joins.continuation.yield()
            await withCheckedContinuation { download in
                let isOpen = waiting.withLock { state in
                    if !state.isOpen { state.held.append(download) }
                    return state.isOpen
                }
                if isOpen { download.resume() }
            }
        }
        let file = FileManager.default.temporaryDirectory.appending(path: "rejoined-\(UUID().uuidString)")
        do { try body.write(to: file) } catch { throw .failed(error.localizedDescription) }
        return (file, 200)
    }

    func data(for request: URLRequest) async throws(DownloadError) -> (data: Data, status: Int?) {
        throw .failed("no data")
    }

    func handleBackgroundEvents(for identifier: String) async -> Bool { identifier == "app.pool.downloads" }
}

/// Fails the head at once and a model file only after the head has failed: the order a race can take offline.
private final class HeadFailsFirst: Downloader {
    private let head: URL
    private let headFailed = AsyncStream.makeStream(of: Void.self)

    init(head: URL) {
        self.head = head
    }

    func download(_ request: URLRequest) async throws(DownloadError) -> (file: URL, status: Int?) {
        if request.url == head {
            headFailed.continuation.yield()
            throw .failed("offline")
        }
        for await _ in headFailed.stream { break }
        throw .failed("offline")
    }

    func data(for request: URLRequest) async throws(DownloadError) -> (data: Data, status: Int?) {
        throw .failed("no data")
    }
}

/// Fails every file but the head, which waits until its task is cancelled.
private final class WaitingHead: Downloader {
    private let head: URL
    private let cancelled = Mutex(false)

    init(head: URL) {
        self.head = head
    }

    var headWasCancelled: Bool { cancelled.withLock { $0 } }

    func download(_ request: URLRequest) async throws(DownloadError) -> (file: URL, status: Int?) {
        guard request.url == head else { throw .failed("offline") }
        let gate = AsyncStream.makeStream(of: Void.self)
        await withTaskCancellationHandler {
            for await _ in gate.stream { break }
        } onCancel: {
            gate.continuation.finish()
        }
        cancelled.withLock { $0 = true }
        throw .cancelled
    }

    func data(for request: URLRequest) async throws(DownloadError) -> (data: Data, status: Int?) {
        throw .failed("no data")
    }
}

@Suite(.timeLimit(.minutes(1))) struct ModelDownloadResumeTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-resume-\(UUID().uuidString)")

    private static func url(_ name: String) -> URL { URL(string: "https://assets.downloads.test/\(name)")! }

    private func hash(_ bytes: Data) throws -> String {
        let file = FileManager.default.temporaryDirectory.appending(path: "poolkit-hash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)
        return try Checksum.sha256(of: file)
    }

    /// Returns once `index.modelDownload` is `download`, hearing each change through Observation.
    /// Reads on the main thread, where `PhotoIndex` tells its observers: a read on another thread can miss a change told between it and the
    /// observer's start, and then waits for one that never comes once the download holds still.
    @MainActor private func reaches(_ download: ModelDownload, _ index: PhotoIndex) async {
        let changes = AsyncStream.makeStream(of: Void.self)
        while withObservationTracking({ index.modelDownload }, onChange: { changes.continuation.yield() }) != download {
            for await _ in changes.stream { break }
        }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func afterARelaunchTheDownloadCountsTheFilesInPlaceAndTheBytesATransferAlreadyHas() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let vision = Data("vision".utf8), text = Data("text".utf8), head = Data("head".utf8)
        let models = [
            Models.Pin(relativePath: "vision.bin", url: Self.url("vision.bin"), byteCount: Int64(vision.count), sha256: try hash(vision)),
            Models.Pin(relativePath: "text.bin", url: Self.url("text.bin"), byteCount: Int64(text.count), sha256: try hash(text)),
        ]
        let headPin = PhotoCategoryHead.Pin(url: Self.url("head.json"), byteCount: head.count, sha256: try hash(head))
        // What the earlier run left: one model file in place, and half of the other in a transfer that kept running.
        try FileManager.default.createDirectory(at: Models.directory(in: directory), withIntermediateDirectories: true)
        try vision.write(to: Models.directory(in: directory).appending(path: "vision.bin"))
        let downloader = RejoinedDownloader(
            bodies: [Self.url("vision.bin"): vision, Self.url("text.bin"): text, Self.url("head.json"): head], had: [Self.url("text.bin"): 2])
        var config = try writerConfig(directory: directory, count: 1, backend: SlowBackend(delay: .zero, batches: .init()))
        config.downloader = downloader
        config.installMissing = { [directory] _, downloader, progress throws(PhotoIndexError) in
            try await PoolConfig.installStandard(in: directory, downloader: downloader, models: models, head: headPin, progress: progress)
        }
        let index = PhotoIndex(config: config)
        #expect(index.modelDownload == .notStarted)
        let total = Int64(vision.count + text.count + head.count)
        async let prepared: Void = index.prepare()
        await downloader.firstJoin()
        await reaches(.downloading(completedBytes: Int64(vision.count) + 2, totalBytes: total), index)
        #expect(index.modelDownload.fractionCompleted == Double(vision.count + 2) / Double(total))
        downloader.release()
        try await prepared
        #expect(index.modelDownload == .done(totalBytes: total))
        #expect(Models.isInstalled(in: directory, pins: models))
    }

    /// The model files wait until the head is asked for: an install that asked for the head only after them would hang.
    @Test func theHeadIsAskedForWhileTheModelFilesAreStillOnTheirWay() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let vision = Data("vision".utf8), head = Data("head".utf8)
        let models = [Models.Pin(relativePath: "vision.bin", url: Self.url("vision.bin"), byteCount: Int64(vision.count), sha256: try hash(vision))]
        let headPin = PhotoCategoryHead.Pin(url: Self.url("head.json"), byteCount: head.count, sha256: try hash(head))
        let downloader = RejoinedDownloader(bodies: [Self.url("vision.bin"): vision, Self.url("head.json"): head], had: [Self.url("vision.bin"): 1])
        async let installed: Void = PoolConfig.installStandard(in: directory, downloader: downloader, models: models, head: headPin) { _, _ in }
        await downloader.firstJoin()
        await downloader.asked(for: Self.url("head.json"))
        downloader.release()
        try await installed
        #expect(Models.isInstalled(in: directory, pins: models) && PhotoCategoryHead.isInstalled(in: directory, pin: headPin))
    }

    /// The head waits until it is cancelled, as a transfer waiting for an allowed network does.
    @Test func aModelFileThatFailsCancelsTheHeadInsteadOfWaitingForIt() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let head = Data("head".utf8)
        let models = [Models.Pin(relativePath: "vision.bin", url: Self.url("vision.bin"), byteCount: 6, sha256: try hash(Data("vision".utf8)))]
        let headPin = PhotoCategoryHead.Pin(url: Self.url("head.json"), byteCount: head.count, sha256: try hash(head))
        let downloader = WaitingHead(head: Self.url("head.json"))
        let error = await #expect(throws: PhotoIndexError.self) {
            try await PoolConfig.installStandard(in: directory, downloader: downloader, models: models, head: headPin) { _, _ in }
        }
        guard case .model(.downloadFailed("offline")) = error else { Issue.record("Expected the model file's failure, got \(String(describing: error))"); return }
        #expect(downloader.headWasCancelled)
    }

    /// An app branches on the code, so which failure arrives first must not change it.
    @Test func whenBothFailTheModelFilesErrorIsThrownWhicheverFailsFirst() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let head = Data("head".utf8)
        let models = [Models.Pin(relativePath: "vision.bin", url: Self.url("vision.bin"), byteCount: 6, sha256: try hash(Data("vision".utf8)))]
        let headPin = PhotoCategoryHead.Pin(url: Self.url("head.json"), byteCount: head.count, sha256: try hash(head))
        let error = await #expect(throws: PhotoIndexError.self) {
            try await PoolConfig.installStandard(in: directory, downloader: HeadFailsFirst(head: Self.url("head.json")), models: models, head: headPin) { _, _ in }
        }
        #expect(error?.code == "model.download_failed" && error?.isRetryable == true)
    }

    @Test func withTheHeadInPlaceTheLastCountIsTheModelFilesTotal() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let vision = Data("vision".utf8), head = Data("head".utf8)
        let models = [Models.Pin(relativePath: "vision.bin", url: Self.url("vision.bin"), byteCount: Int64(vision.count), sha256: try hash(vision))]
        let headPin = PhotoCategoryHead.Pin(url: Self.url("head.json"), byteCount: head.count, sha256: try hash(head))
        let downloader = RejoinedDownloader(bodies: [Self.url("vision.bin"): vision, Self.url("head.json"): head], had: [:])
        try await PhotoCategoryHead.install(in: directory, pin: headPin, downloader: downloader)
        let heard = Mutex<[(Int64, Int64)]>([])
        try await PoolConfig.installStandard(in: directory, downloader: downloader, models: models, head: headPin) { done, total in
            heard.withLock { $0.append((done, total)) }
        }
        #expect(heard.withLock { $0.last.map { [$0.0, $0.1] } } == [Int64(vision.count), Int64(vision.count)])
        #expect(heard.withLock { $0.allSatisfy { $0.0 <= $0.1 } })
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aBackgroundSessionsEventsGoToTheConfigsDownloader() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try writerConfig(directory: directory, count: 1, backend: SlowBackend(delay: .zero, batches: .init()))
        #expect(await PhotoIndex(config: config).handleBackgroundDownloadEvents(for: "app.pool.downloads") == false)
        config.downloader = RejoinedDownloader(bodies: [:], had: [:])
        #expect(await PhotoIndex(config: config).handleBackgroundDownloadEvents(for: "app.pool.downloads"))
        #expect(await PhotoIndex(config: config).handleBackgroundDownloadEvents(for: "app.uploads") == false)
    }
}
