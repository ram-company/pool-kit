import Foundation
import PoolDownloads
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) @testable import PoolModelsSigLIP
import SearchEmbeddingKit
import Synchronization
import Testing

/// Says two bytes of each download arrived and holds them all until released.
final class HeldDownloader: Downloader {
    private let bodies: [URL: Data]
    private let starts = AsyncStream.makeStream(of: Void.self)
    private let waiting = Mutex<(isOpen: Bool, held: [CheckedContinuation<Void, Never>])>((false, []))

    init(bodies: [URL: Data]) {
        self.bodies = bodies
    }

    func started(count: Int) async {
        var seen = 0
        for await _ in starts.stream {
            seen += 1
            if seen >= count { break }
        }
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
        guard let body = request.url.flatMap({ bodies[$0] }) else { throw .failed("no such file") }
        received(2)
        starts.continuation.yield()
        await withCheckedContinuation { download in
            let isOpen = waiting.withLock { state in
                if !state.isOpen { state.held.append(download) }
                return state.isOpen
            }
            if isOpen { download.resume() }
        }
        let file = FileManager.default.temporaryDirectory.appending(path: "held-\(UUID().uuidString)")
        do { try body.write(to: file) } catch { throw .failed(error.localizedDescription) }
        return (file, 200)
    }

    func data(for request: URLRequest) async throws(DownloadError) -> (data: Data, status: Int?) {
        throw .failed("no data")
    }
}

/// The install fetches through a downloader; a canned one shows what it asks for and what each failure becomes.
@Suite struct PoolModelsSigLIPTests {
    let data = FileManager.default.temporaryDirectory.appending(path: "pool-models-\(UUID().uuidString)")

    private static let files = [
        ("vision/weights.bin", "vision"),
        ("text/weights.bin", "text"),
        ("category_classifier.mlmodelc/weights.bin", "classifier"),
    ]

    private static func url(_ path: String) -> URL { URL(string: "https://assets.downloads.test/\(path)")! }

    private static func hash(_ text: String) throws -> String {
        let file = FileManager.default.temporaryDirectory.appending(path: "pool-hash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(text.utf8).write(to: file)
        return try Checksum.sha256(of: file)
    }

    private func downloader() -> CannedDownloader {
        let canned = CannedDownloader()
        for (path, body) in Self.files { canned.answer(Self.url(path), with: .body(Data(body.utf8))) }
        return canned
    }

    /// What this build accepts for each file, whatever the server holds.
    private static func pins() throws -> [Models.Pin] {
        try files.map { path, body in Models.Pin(relativePath: path, url: url(path), byteCount: Int64(body.utf8.count), sha256: try hash(body)) }
    }

    private func install(_ downloader: CannedDownloader) async throws {
        try await Models.install(in: data, pins: try Self.pins(), downloader: downloader)
    }

    @Test func theSignatureIsTheEnginesCorpusSignature() {
        #expect(SearchModel.siglip2Signature == Embedder.siglip2Base().corpusSignature)
    }

    @Test func theFilesLiveInTheirOwnFolderAmongTheModels() {
        #expect(Models.directory(in: URL(filePath: "/data")) == URL(filePath: "/data/Models/siglip2"))
        #expect(!Models.isInstalled(in: data))
        #expect(throws: ModelError.notInstalled("siglip2")) { try Models.activate(in: data) }
    }

    @Test func theModelInstallFetchesEachPinnedFileAndMarksItComplete() async throws {
        defer { try? FileManager.default.removeItem(at: data) }
        let canned = downloader()
        try await install(canned)
        #expect(Models.isInstalled(in: data, pins: try Self.pins()))
        #expect(Set(canned.requests.compactMap(\.url)) == Set(Self.files.map { Self.url($0.0) }) && canned.requests.count == Self.files.count)
        #expect(try String(contentsOf: Models.directory(in: data).appending(path: "text/weights.bin"), encoding: .utf8) == "text")
        #expect(Models.hasCategoryClassifier(in: data))

        // A file already in place with the pinned hash is not fetched again.
        let again = downloader()
        try await install(again)
        #expect(again.requests.isEmpty)
    }

    /// Apps may share a model folder: what another build of PoolKit completed there, or a file changed since it was
    /// placed, is not this build's install, and the engine is never pointed at it.
    @Test func onlyACompleteInstallOfTheseFilesCountsAsInstalled() async throws {
        defer { try? FileManager.default.removeItem(at: data) }
        let pins = try Self.pins()
        try await install(downloader())
        #expect(Models.isInstalled(in: data, pins: pins))
        // Fewer of the same files are there too; a file more, or another build's version of one, is not.
        #expect(Models.isInstalled(in: data, pins: Array(pins.dropFirst())))
        let more = Models.Pin(relativePath: "more.bin", url: Self.url("more.bin"), byteCount: 4, sha256: try Self.hash("more"))
        #expect(!Models.isInstalled(in: data, pins: pins + [more]))
        let other = Models.Pin(relativePath: pins[0].relativePath, url: pins[0].url, byteCount: pins[0].byteCount, sha256: try Self.hash("noisiv"))
        #expect(!Models.isInstalled(in: data, pins: [other] + pins.dropFirst()))

        // An empty mark is what 0.4 wrote over these files: it counts while each file has its pinned size.
        let mark = Models.directory(in: data).appending(path: ".complete-2")
        let signed = try Data(contentsOf: mark)
        try Data().write(to: mark)
        #expect(Models.isInstalled(in: data, pins: pins))
        try signed.write(to: mark)

        try Data("changed".utf8).write(to: Models.directory(in: data).appending(path: pins[0].relativePath))
        #expect(!Models.isInstalled(in: data, pins: pins))
        // The next install fetches only the changed file and marks the install complete again.
        let again = downloader()
        try await install(again)
        #expect(again.requests.compactMap(\.url) == [pins[0].url] && Models.isInstalled(in: data, pins: pins))
    }

    /// The image model can compile as soon as its own files are placed; every other load waits for the whole install.
    @Test func theImageModelCountsAsPlacedBeforeTheInstallIsCompleteOnlyWhenItIsThisBuilds() async throws {
        defer { try? FileManager.default.removeItem(at: data) }
        let image = "siglip2_base_patch16_224_image_batch.mlmodelc/weights/weight.bin"
        let pins = try [(image, "vision"), ("text/weights.bin", "text")].map { path, body in
            Models.Pin(relativePath: path, url: Self.url(path), byteCount: Int64(body.utf8.count), sha256: try Self.hash(body))
        }
        #expect(Models.imageModel(among: pins).map(\.relativePath) == [image])
        #expect(Models.imageModel().count == 5 && Models.imageModel().reduce(0) { $0 + $1.byteCount } == 92_663_634)
        #expect(!Models.isImageModelPlaced(in: data, pins: pins))

        // Another build's file of the same size is not this build's image model.
        let file = Models.directory(in: data).appending(path: image)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Placed by a rename, as an install places a file: a file that takes another's place is checked again.
        try Data("noisiv".utf8).write(to: file, options: .atomic)
        #expect(!Models.isImageModelPlaced(in: data, pins: pins))
        #expect(!Models.isImageModelPlaced(in: data, pins: pins))

        try Data("vision".utf8).write(to: file, options: .atomic)
        #expect(Models.isImageModelPlaced(in: data, pins: pins) && !Models.isInstalled(in: data, pins: pins))
        // The published files are not there: nothing to compile, and every load refuses.
        let backend = SigLIPBackend(in: data, usesGPU: false)
        #expect(await !backend.needsImageEncoderCompile())
        #expect(throws: ModelError.notInstalled("siglip2")) { try Models.activate(in: data) }
        await #expect(throws: ModelError.notInstalled("siglip2")) { _ = try await backend.imageEncoder(.neuralEngine) }
    }

    @Test func eachModelDownloadFailureKeepsTheErrorItWasBefore() async throws {
        defer { try? FileManager.default.removeItem(at: data) }
        let offline = downloader()
        offline.answer(Self.url("vision/weights.bin"), with: .failure("offline"))
        await #expect(throws: ModelError.downloadFailed("offline")) { try await install(offline) }
        let cancelled = downloader()
        cancelled.answer(Self.url("vision/weights.bin"), with: .cancellation)
        await #expect(throws: ModelError.cancelled) { try await install(cancelled) }
        #expect(!Models.isInstalled(in: data, pins: try Self.pins()))
    }

    @Test func anInterruptedInstallHoldsNoModelAndTheNextFetchesOnlyWhatIsMissing() async throws {
        defer { try? FileManager.default.removeItem(at: data) }
        let cut = downloader()
        cut.answer(Self.url("text/weights.bin"), with: .failure("The network connection was lost."))
        await #expect(throws: ModelError.downloadFailed("The network connection was lost.")) { try await install(cut) }
        #expect(!Models.isInstalled(in: data, pins: try Self.pins()))
        #expect(throws: ModelError.notInstalled("siglip2")) { try Models.activate(in: data) }
        #expect(!FileManager.default.fileExists(atPath: Models.directory(in: data).appending(path: "text/weights.bin").path))

        // A file the first attempt placed is kept; a part of one under its name is fetched again.
        try FileManager.default.createDirectory(at: Models.directory(in: data).appending(path: "text"), withIntermediateDirectories: true)
        try Data("te".utf8).write(to: Models.directory(in: data).appending(path: "text/weights.bin"))
        let placed = Self.files.map(\.0).filter { path in
            (try? String(contentsOf: Models.directory(in: data).appending(path: path), encoding: .utf8)) == Self.files.first { $0.0 == path }?.1
        }
        let next = downloader()
        try await install(next)
        #expect(Models.isInstalled(in: data, pins: try Self.pins()))
        #expect(Set(next.requests.compactMap(\.url)) == Set(Self.files.map(\.0).filter { !placed.contains($0) }.map(Self.url)))
        #expect(try String(contentsOf: Models.directory(in: data).appending(path: "text/weights.bin"), encoding: .utf8) == "text")
    }

    /// Every missing file is asked for before any has arrived, and the bytes of files on their way count.
    @Test func everyMissingFileIsAskedForAtOnceAndBytesCountAsTheyArrive() async throws {
        defer { try? FileManager.default.removeItem(at: data) }
        let held = HeldDownloader(bodies: Dictionary(uniqueKeysWithValues: Self.files.map { (Self.url($0.0), Data($0.1.utf8)) }))
        let heard = Mutex<[Int64]>([])
        let pins = try Self.pins(), total = pins.reduce(0) { $0 + $1.byteCount }
        async let installed: Void = Models.install(in: data, pins: pins, downloader: held) { done, all in
            #expect(all == total)
            heard.withLock { $0.append(done) }
        }
        // Each download says two of its bytes arrived, then waits: none has finished when the last one starts.
        await held.started(count: Self.files.count)
        held.release()
        try await installed
        #expect(Models.isInstalled(in: data, pins: try Self.pins()))
        let counts = heard.withLock { $0 }
        #expect(counts == counts.sorted() && counts.last == total)
        #expect(counts.contains(Int64(2 * Self.files.count)))
    }

    @Test func anInstallCancelledWithFilesOnTheirWayIsCancelledAndHoldsNoModel() async throws {
        defer { try? FileManager.default.removeItem(at: data) }
        let held = HeldDownloader(bodies: Dictionary(uniqueKeysWithValues: Self.files.map { (Self.url($0.0), Data($0.1.utf8)) }))
        let pins = try Self.pins()
        let install = Task { [data] in try await Models.install(in: data, pins: pins, downloader: held) }
        await held.started(count: Self.files.count)
        install.cancel()
        held.release()
        await #expect(throws: ModelError.cancelled) { try await install.value }
        #expect(!Models.isInstalled(in: data, pins: try Self.pins()))
    }

    /// Another process may finish the install after this one found it incomplete and before it fetches.
    @Test func aFetchThatEndsEarlyLeavesAnInstallAnotherFinished() async throws {
        defer { try? FileManager.default.removeItem(at: data) }
        try await install(downloader())
        let pins = try Self.pins(), canned = downloader()
        let late = Task { [data] in
            withUnsafeCurrentTask { $0?.cancel() }
            try await Models.fetch(in: data, pins: pins, downloader: canned)
        }
        await #expect(throws: ModelError.cancelled) { try await late.value }
        #expect(Models.isInstalled(in: data, pins: try Self.pins()))
    }

    /// The checksums come with this build, not from the server that holds the files.
    @Test func aFileChangedOnTheServerIsRefused() async throws {
        defer { try? FileManager.default.removeItem(at: data) }
        let swapped = downloader()
        swapped.answer(Self.url("vision/weights.bin"), with: .body(Data("swapped".utf8)))
        await #expect(throws: ModelError.checksumMismatch("vision/weights.bin")) { try await install(swapped) }
        #expect(!Models.isInstalled(in: data, pins: try Self.pins()))
        #expect(!FileManager.default.fileExists(atPath: Models.directory(in: data).appending(path: "vision/weights.bin").path))
    }

    @Test func anErrorReplyIsADownloadFailureWithItsStatusAndAResumedReplyIsKept() async throws {
        defer { try? FileManager.default.removeItem(at: data) }
        let missing = downloader()
        missing.answer(Self.url("vision/weights.bin"), with: .body(Data("Not Found".utf8), status: 404))
        await #expect(throws: ModelError.downloadFailed("HTTP 404")) { try await install(missing) }
        #expect(!FileManager.default.fileExists(atPath: Models.directory(in: data).appending(path: "vision/weights.bin").path))

        // A transfer resumed from where it stopped ends with 206 and the whole file.
        let resumed = downloader()
        resumed.answer(Self.url("vision/weights.bin"), with: .body(Data("vision".utf8), status: 206))
        try await install(resumed)
        #expect(Models.isInstalled(in: data, pins: try Self.pins()))
    }

    /// Each file at its versioned address, which stays when a newer version is published.
    @Test func eachPublishedFileIsPinnedOnceAtItsVersionedAddress() {
        let paths = Models.published.map(\.relativePath)
        #expect(paths.count == 17 && Set(paths).count == paths.count)
        #expect(Models.published.allSatisfy { $0.sha256.count == 64 && $0.byteCount > 0 })
        #expect(Models.published.allSatisfy { pin in
            pin.url.absoluteString.hasPrefix("https://models.pool.day/models/") && pin.url.absoluteString.hasSuffix("/1/" + pin.relativePath)
        })
        #expect(Models.published.reduce(0) { $0 + $1.byteCount } == 376_215_237)
    }

    @Test func theScreenshotHeadKeepsTheVersionItsLabelsAreStoredUnderAndWaitsForItsFile() throws {
        let labeler = try #require(ScreenshotLabeler(model: .siglip2, in: data))
        #expect(labeler.revision == "head1|zs1")
        #expect(try labeler.ready() == nil)
        let other = try #require(SearchModel.catalog.first { !$0.isBuiltIn })
        #expect(ScreenshotLabeler(model: other, in: data) == nil)
    }

    @Test func withoutTheGPUOneEncoderTakesTheNeuralEngineAndTheNextTheCPU() {
        #expect(SigLIPBackend(in: data).encoderOrder == [.neuralEngine, .gpu])
        #expect(SigLIPBackend(in: data, usesGPU: false).encoderOrder == [.neuralEngine])
    }
}
