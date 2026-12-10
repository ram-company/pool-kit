import Foundation
@_spi(PoolCLI) @testable import PoolKit
import PoolIndex
import PoolSearch
import Testing

struct SetupTests {
    /// The model compiles while the library is listed: both stages run at once, and the snapshot says so.
    @Test func runningListsEveryStageAtWorkTogether() {
        let start = Date(timeIntervalSince1970: 0)
        let setup = PhotoIndex.Setup(
            download: .done(totalBytes: 10), model: .compiling(expected: start...start.addingTimeInterval(30)),
            indexing: .readingLibrary(nil), faces: .notStarted, findsFaces: true)
        #expect(setup.running == [.model, .indexing])
        let progress = IndexProgress(total: 4, embedded: 4, failed: 0, located: 0)
        let finished = PhotoIndex.Setup(download: .nothingToFetch, model: .loaded, indexing: .ready(progress), faces: .grouping, findsFaces: true)
        #expect(finished.running == [.faces])
        let held = PhotoIndex.Setup(
            download: .waitingForNetwork(completedBytes: 1, totalBytes: 10), model: .notLoaded, indexing: .paused(.heat, progress),
            faces: .paused(.heat, read: 1, of: 4), findsFaces: true)
        #expect(held.running.isEmpty)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aFreshIndexSaysNothingRuns() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-setup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try writerConfig(directory: directory, count: 0, backend: SlowBackend(delay: .zero, batches: .init()))
        config.resumesUnfinishedWork = false
        let setup = PhotoIndex(config: config).setup
        #expect(setup.running.isEmpty && setup.model == .notLoaded && setup.faces == .notStarted && !setup.findsFaces)
    }
}
