import CoreGraphics
import Foundation
@_spi(PoolCLI) import PoolDownloadsTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolModels
import Synchronization
import Testing

/// A backend whose first encoder compiles once, as a Neural Engine load does after an install.
final class CompilingBackend: EmbeddingBackend, Sendable {
    let base: SlowBackend
    private let state = Mutex<(compiled: Bool, compiles: Int, failure: ModelError?, seenDuringLoad: [ModelLoad])>((false, 0, nil, []))
    /// What the encoders see of the index while they load.
    let watch = Mutex<(@Sendable () -> ModelLoad)?>(nil)

    init(base: SlowBackend, failure: ModelError? = nil) {
        self.base = base
        state.withLock { $0.failure = failure }
    }

    var compiles: Int { state.withLock { $0.compiles } }
    var seenDuringLoad: [ModelLoad] { state.withLock { $0.seenDuringLoad } }

    var imageSide: CGFloat { base.imageSide }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        if let seen = watch.withLock({ $0 })?() { state.withLock { $0.seenDuringLoad.append(seen) } }
        state.withLock { $0.compiled = true }
        return try await base.imageEncoder(units)
    }

    func embed(text: String) async throws(ModelError) -> [Float] { try await base.embed(text: text) }

    func needsImageEncoderCompile() async -> Bool { state.withLock { !$0.compiled } }

    func compileImageEncoder() async throws(ModelError) {
        let failure = state.withLock { state in
            state.compiles += 1
            if state.failure == nil { state.compiled = true }
            return state.failure
        }
        if let failure { throw failure }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ModelLoadTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-model-load-\(UUID().uuidString)")

    @available(macOS 26, iOS 26, visionOS 26, *)
    private func index(_ backend: CompilingBackend, count: Int = 0) throws -> PhotoIndex {
        var config = try writerConfig(directory: directory, count: count, backend: SlowBackend(delay: .zero, batches: .init()))
        config.makeEmbedding = { _ in backend }
        config.installMissing = nil
        config.resumesUnfinishedWork = false
        return PhotoIndex(config: config)
    }

    /// The first pass after an install would wait about 30 s for the compile: prepare() does it once, and a later prepare() does not.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func prepareCompilesTheModelOnceAndSaysItIsLoaded() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = CompilingBackend(base: SlowBackend(delay: .zero, batches: .init()))
        let photos = try index(backend)
        #expect(photos.modelLoad == .notLoaded)
        try await photos.prepare()
        #expect(backend.compiles == 1 && photos.modelLoad == .loaded)
        try await photos.prepare()
        #expect(backend.compiles == 1)
    }

    /// A Mac's GPU stand-in still serves a pass whose Neural Engine compile failed: prepare() says so and goes on.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aCompileThatFailsIsSaidAndPrepareStillEndsWell() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = CompilingBackend(base: SlowBackend(delay: .zero, batches: .init()), failure: .loadFailed("no Neural Engine"))
        let photos = try index(backend)
        try await photos.prepare()
        guard case .failed(let error) = photos.modelLoad else { Issue.record("modelLoad \(photos.modelLoad)"); return }
        #expect(error.code == "model.load_failed")
    }

    /// Without prepare(), the pass pays the compile itself, and says so while it loads.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassThatCompilesSaysSoWhileItLoads() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = CompilingBackend(base: SlowBackend(delay: .zero, batches: .init()))
        let photos = try index(backend, count: 4)
        backend.watch.withLock { $0 = { photos.modelLoad } }
        try await photos.index()
        await mainThreadCaughtUp()
        guard case .compiling? = backend.seenDuringLoad.first else { Issue.record("seen \(backend.seenDuringLoad)"); return }
        #expect(photos.modelLoad == .loaded)
    }

    @Test func aCancelledLoadPutsBackWhatCameBefore() {
        let start = Date(timeIntervalSince1970: 0)
        var loads = ModelLoads()
        loads.apply(.finished)
        #expect(loads.now == .notLoaded)
        loads.apply(.started(compiles: true, at: start))
        #expect(loads.now == .compiling(expected: start...start.addingTimeInterval(30)))
        loads.apply(.cancelled)
        #expect(loads.now == .notLoaded)
        #expect(ModelLoad.failed(.model(.loadFailed("a"))) == .failed(.model(.loadFailed("b"))))
    }

    /// prepare()'s compile and a pass's load overlap: the value settles when the last one ends, and one that ended well wins.
    @Test func overlappingLoadsSettleWhenTheLastEnds() {
        let start = Date(timeIntervalSince1970: 0)
        var loads = ModelLoads()
        loads.apply(.started(compiles: true, at: start))
        loads.apply(.started(compiles: false, at: start.addingTimeInterval(5)))
        #expect(loads.now == .compiling(expected: start...start.addingTimeInterval(30)))
        loads.apply(.cancelled)
        #expect(loads.now == .compiling(expected: start...start.addingTimeInterval(30)))
        loads.apply(.finished)
        #expect(loads.now == .loaded)
        loads.apply(.started(compiles: false, at: start))
        loads.apply(.failed(.model(.loadFailed("gone"))))
        guard case .failed = loads.now else { Issue.record("now \(loads.now)"); return }
    }
}
