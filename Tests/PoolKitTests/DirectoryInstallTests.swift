import Foundation
@_spi(PoolCLI) import PoolCategoriesHead
import PoolDownloads
import PoolIndex
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolModelsSigLIP
import Synchronization
import Testing

/// What an install of a directory does to everyone else using it.
@Suite struct DirectoryInstallTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-install-\(UUID().uuidString)")

    private static func url(_ name: String) -> URL { URL(string: "https://assets.downloads.test/\(name)")! }

    private static func hash(_ bytes: Data) throws -> String {
        let file = FileManager.default.temporaryDirectory.appending(path: "poolkit-hash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)
        return try Checksum.sha256(of: file)
    }

    /// Two model files and the head, all missing.
    private static func pins() throws -> (models: [Models.Pin], head: PhotoCategoryHead.Pin, bodies: [URL: Data]) {
        let vision = Data("vision".utf8), text = Data("text".utf8), head = Data("head".utf8)
        let models = [
            Models.Pin(relativePath: "vision.bin", url: url("vision.bin"), byteCount: Int64(vision.count), sha256: try hash(vision)),
            Models.Pin(relativePath: "text.bin", url: url("text.bin"), byteCount: Int64(text.count), sha256: try hash(text)),
        ]
        let headPin = PhotoCategoryHead.Pin(url: url("head.json"), byteCount: head.count, sha256: try hash(head))
        return (models, headPin, [url("vision.bin"): vision, url("text.bin"): text, url("head.json"): head])
    }

    /// A download can take minutes with the app suspended, and a suspended app must hold no file lock.
    /// Another process is another open file of the lock: flock refuses it as it would refuse another process.
    @Test func theStandardInstallTakesTheDirectorysLockOnlyToFinish() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (models, head, bodies) = try Self.pins()
        let downloader = LockProbe(lock: ModelInstallation.lockBase(in: directory), bodies: bodies)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await ModelInstallation(directory: directory).install(report: { _ in }) { [directory] progress throws(PhotoIndexError) in
            try await PoolConfig.installStandard(in: directory, downloader: downloader, models: models, head: head, progress: progress)
        }
        #expect(downloader.lockWasFree == [true, true, true])
        #expect(Models.isInstalled(in: directory, pins: models) && PhotoCategoryHead.isInstalled(in: directory, pin: head))
        _ = try IndexLock(for: ModelInstallation.lockBase(in: directory), retries: 0)
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func anInstallWaitingForAnotherProcessThatIsCancelledIsNotCompleteAndLeavesNoDownloadBehind() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (models, head, bodies) = try Self.pins()
        let downloader = LockProbe(lock: nil, bodies: bodies)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let other = try IndexLock(for: ModelInstallation.lockBase(in: directory), retries: 0)
        let waiting = Task { [directory] in
            try await ModelInstallation(directory: directory).install(report: { _ in }) { progress throws(PhotoIndexError) in
                try await PoolConfig.installStandard(in: directory, downloader: downloader, models: models, head: head, progress: progress)
            }
        }
        await downloader.allAnswered()
        waiting.cancel()
        let result = await waiting.result
        guard case .failure(let error) = result, case .model(.cancelled)? = error as? PhotoIndexError else {
            Issue.record("a cancelled waiting install returned \(result)")
            return
        }
        // Checked model files may stay for the next run, which fetches only what is missing; the install is not complete.
        #expect(!Models.isInstalled(in: directory, pins: models) && !PhotoCategoryHead.isInstalled(in: directory, pin: head))
        #expect(downloader.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        withExtendedLifetime(other) { }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anotherIndexOfTheDirectoryReadsAfreshAfterAnInstall() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try writerConfig(directory: directory, count: 2, backend: SlowBackend(delay: .zero, batches: .init()))
        let opens = Mutex(0)
        let open = config.openIndex
        config.openIndex = { signature, people, access throws(IndexError) in
            if access == .reading { opens.withLock { $0 += 1 } }
            return try open(signature, people, access)
        }
        config.installMissing = { _, _, _ in }
        let installing = PhotoIndex(config: config)
        let searching = PhotoIndex(config: config)
        try await installing.index()
        _ = try await searching.search(text: "red")
        _ = try await searching.search(text: "red")
        #expect(opens.withLock { $0 } == 1)
        // The index reads the installed category names when it opens, so every index of the directory opens again.
        try await installing.prepare()
        _ = try await searching.search(text: "red")
        #expect(opens.withLock { $0 } == 2)
        // Another process installs a new category head, written as the installer writes it: a new file moved into place.
        let head = directory.appending(path: PhotoCategoryHead.fileName)
        try Data("{}".utf8).write(to: head, options: .atomic)
        _ = try await searching.search(text: "red")
        try Data("{}".utf8).write(to: head, options: .atomic)
        _ = try await searching.search(text: "red")
        #expect(opens.withLock { $0 } == 4)
    }
}

/// Answers from fixed bodies and notes, as each download ends, whether another process could take the lock.
private final class LockProbe: Downloader {
    private let lock: URL?
    private let bodies: [URL: Data]
    private let state = Mutex((free: [Bool](), files: [URL]()))
    private let answered = AsyncStream.makeStream(of: Void.self)

    init(lock: URL?, bodies: [URL: Data]) {
        self.lock = lock
        self.bodies = bodies
    }

    var lockWasFree: [Bool] { state.withLock { $0.free } }
    var files: [URL] { state.withLock { $0.files } }

    func allAnswered() async {
        var left = bodies.count
        for await _ in answered.stream {
            left -= 1
            if left == 0 { break }
        }
    }

    func download(_ request: URLRequest) async throws(DownloadError) -> (file: URL, status: Int?) {
        try await download(request) { _ in }
    }

    func download(_ request: URLRequest, received: @escaping @Sendable (Int64) -> Void) async throws(DownloadError) -> (file: URL, status: Int?) {
        guard let url = request.url, let body = bodies[url] else { throw .failed("no such file") }
        let file = FileManager.default.temporaryDirectory.appending(path: "lock-probe-\(UUID().uuidString)")
        do { try body.write(to: file) } catch { throw .failed(error.localizedDescription) }
        // One probe at a time: downloads run at once, and two probes would refuse each other.
        state.withLock { state in
            if let lock {
                do throws(IndexError) {
                    _ = try IndexLock(for: lock, retries: 0)
                    state.free.append(true)
                } catch {
                    state.free.append(false)
                }
            }
            state.files.append(file)
        }
        answered.continuation.yield()
        return (file, 200)
    }

    func data(for request: URLRequest) async throws(DownloadError) -> (data: Data, status: Int?) {
        throw .failed("no data")
    }
}
