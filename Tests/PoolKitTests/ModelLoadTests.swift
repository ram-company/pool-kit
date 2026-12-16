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
    private let asked = Mutex(0)
    /// What the encoders see of the index while they load.
    let watch = Mutex<(@Sendable () -> ModelLoad)?>(nil)
    /// Whether the image model's files are placed: until they are, there is nothing to compile.
    let placed = Mutex(true)
    /// Awaited inside a compile, once it has counted.
    let whileCompiling = Mutex<(@Sendable () async -> Void)?>(nil)

    init(base: SlowBackend, failure: ModelError? = nil) {
        self.base = base
        state.withLock { $0.failure = failure }
    }

    var compiles: Int { state.withLock { $0.compiles } }
    /// How often it was asked whether the model needs its compile.
    var asks: Int { asked.withLock { $0 } }
    /// Returns once it was asked again after `asks`: with a compile held open the answer was yes, so the call that
    /// asked has decided what it does about it.
    func asked(after asks: Int) async throws {
        while self.asks == asks { try await Task.sleep(for: .milliseconds(1)) }
    }
    func fail(with failure: ModelError?) { state.withLock { $0.failure = failure } }
    var seenDuringLoad: [ModelLoad] { state.withLock { $0.seenDuringLoad } }

    var imageSide: CGFloat { base.imageSide }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> {
        if let seen = watch.withLock({ $0 })?() { state.withLock { $0.seenDuringLoad.append(seen) } }
        state.withLock { $0.compiled = true }
        return try await base.imageEncoder(units)
    }

    func embed(text: String) async throws(ModelError) -> [Float] { try await base.embed(text: text) }

    func needsImageEncoderCompile() async -> Bool {
        asked.withLock { $0 += 1 }
        return placed.withLock { $0 } && state.withLock { !$0.compiled }
    }

    func compileImageEncoder() async throws(ModelError) {
        let failure = state.withLock { state in
            state.compiles += 1
            return state.failure
        }
        await whileCompiling.withLock { $0 }?()
        if let failure { throw failure }
        state.withLock { $0.compiled = true }
    }
}

/// A backend whose encoder loads count and wait for `release()` whatever cancels them, as a cold Core ML load does.
final class HeldLoadBackend: EmbeddingBackend, Sendable {
    let base: SlowBackend
    private let state = Mutex<(loads: Int, released: Bool, held: [CheckedContinuation<Void, Never>], watchers: [(Int, CheckedContinuation<Void, Never>)])>(
        (0, false, [], []))

    init(base: SlowBackend) { self.base = base }

    var loads: Int { state.withLock { $0.loads } }
    var imageSide: CGFloat { base.imageSide }

    func imageEncoders(count: Int) async throws(ModelError) -> [any ImageEncoding<ModelError>] {
        await withCheckedContinuation { continuation in
            let (released, met) = state.withLock { state in
                state.loads += 1
                let met = state.watchers.filter { $0.0 <= state.loads }.map(\.1)
                state.watchers.removeAll { $0.0 <= state.loads }
                if !state.released { state.held.append(continuation) }
                return (state.released, met)
            }
            met.forEach { $0.resume() }
            if released { continuation.resume() }
        }
        return try await base.imageEncoders(count: count)
    }

    func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { try await base.imageEncoder(units) }
    func embed(text: String) async throws(ModelError) -> [Float] { try await base.embed(text: text) }

    /// Returns once `count` loads have begun.
    func started(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let met = state.withLock { state in
                if state.loads >= count { return true }
                state.watchers.append((count, continuation))
                return false
            }
            if met { continuation.resume() }
        }
    }

    func release() {
        state.withLock { state in
            state.released = true
            defer { state.held.removeAll() }
            return state.held
        }.forEach { $0.resume() }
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

    /// The compile needs only the image model: it starts when those files are placed, while the rest still downloads.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theCompileStartsOnceTheImageModelIsPlacedWhileTheRestDownloads() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = CompilingBackend(base: SlowBackend(delay: .zero, batches: .init()))
        backend.placed.withLock { $0 = false }
        let (installed, install) = AsyncStream.makeStream(of: Void.self)
        // The compile ends only after the install has: prepare() must wait for both.
        backend.whileCompiling.withLock { $0 = { for await _ in installed { break } } }
        let photos = try index(backend)
        let startedBeside = Mutex<[Bool]>([])
        var config = photos.config
        config.installMissing = { _, _, progress in
            progress(10, 100)
            // Nothing to compile yet: only a part of the image model has arrived.
            try? await Task.sleep(for: .milliseconds(20))
            startedBeside.withLock { $0.append(backend.compiles == 1) }
            backend.placed.withLock { $0 = true }
            progress(30, 100)
            // The rest is still on its way: the compile starts without waiting for it.
            let deadline = ContinuousClock.now + .seconds(2)
            while backend.compiles == 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
            startedBeside.withLock { $0.append(backend.compiles == 1) }
            progress(100, 100)
            install.finish()
        }
        let installing = PhotoIndex(config: config)
        try await installing.prepare()
        #expect(startedBeside.withLock { $0 } == [false, true])
        #expect(backend.compiles == 1 && installing.modelLoad == .loaded)
    }

    /// A second load of the model beside the first compiles it twice: calls that overlap wait for the one compile, and
    /// both leave with how it ended.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func overlappingPreparesShareOneCompileAndHowItEnded() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = CompilingBackend(base: SlowBackend(delay: .zero, batches: .init()), failure: .loadFailed("no Neural Engine"))
        let compiling = SlowBackend.Batches(held: true)
        backend.whileCompiling.withLock { $0 = { await compiling.start() } }
        let photos = try index(backend)
        let first = Task { try await photos.prepare() }
        await compiling.firstStarted()
        let asks = backend.asks
        let second = Task { [config = photos.config] in try await PhotoIndex(config: config).prepare() }
        try await backend.asked(after: asks)
        compiling.release()
        try await first.value
        try await second.value
        #expect(backend.compiles == 1)
        guard case .failed(let error) = photos.modelLoad else { Issue.record("modelLoad \(photos.modelLoad)"); return }
        #expect(error.code == "model.load_failed")
        // A compile that failed is not kept: the next call compiles again.
        backend.fail(with: nil)
        try await photos.prepare()
        #expect(backend.compiles == 2 && photos.modelLoad == .loaded)
    }

    /// A call that leaves a compile another call still waits for does not stop it.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aCallThatLeavesASharedCompileLeavesItRunningForTheOther() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = CompilingBackend(base: SlowBackend(delay: .zero, batches: .init()))
        let compiling = SlowBackend.Batches(held: true)
        backend.whileCompiling.withLock { $0 = { await compiling.start() } }
        let photos = try index(backend)
        let first = Task { try await photos.prepare() }
        await compiling.firstStarted()
        let asks = backend.asks
        let second = Task { [config = photos.config] in try await PhotoIndex(config: config).prepare() }
        try await backend.asked(after: asks)
        first.cancel()
        let left = await first.result
        guard case .failure(let error) = left, (error as? PhotoIndexError)?.code == "model.cancelled" else { Issue.record("left with \(left)"); return }
        compiling.release()
        try await second.value
        #expect(backend.compiles == 1 && photos.modelLoad == .loaded)
    }

    /// The load runs on in Core ML when its only caller leaves: a call that comes at once waits for it and starts no second one.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aCallRightAfterTheOnlyCallerLeftWaitsForTheCompileStillRunning() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = CompilingBackend(base: SlowBackend(delay: .zero, batches: .init()))
        let compiling = SlowBackend.Batches(held: true)
        backend.whileCompiling.withLock { $0 = { await compiling.start() } }
        let photos = try index(backend)
        let first = Task { try await photos.prepare() }
        await compiling.firstStarted()
        first.cancel()
        let left = await first.result
        guard case .failure(let error) = left, (error as? PhotoIndexError)?.code == "model.cancelled" else { Issue.record("left with \(left)"); return }
        let asks = backend.asks
        let again = Task { try await photos.prepare() }
        try await backend.asked(after: asks)
        compiling.release()
        try await again.value
        #expect(backend.compiles == 1 && photos.modelLoad == .loaded)
    }

    /// An install that fails beside a compile is the call's error at once: prepare() does not wait for the compile.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anInstallThatFailsBesideACompileIsTheCallsError() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = CompilingBackend(base: SlowBackend(delay: .zero, batches: .init()))
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        defer { release.finish() }
        // The compile runs until the test ends.
        backend.whileCompiling.withLock { $0 = { for await _ in released { break } } }
        var config = try index(backend).config
        config.installMissing = { _, _, progress throws(PhotoIndexError) in
            progress(30, 100)
            let deadline = ContinuousClock.now + .seconds(2)
            while backend.compiles == 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
            throw .model(.downloadFailed("offline"))
        }
        let photos = PhotoIndex(config: config)
        let error = await #expect(throws: PhotoIndexError.self) { try await photos.prepare() }
        #expect(error?.code == "model.download_failed" && backend.compiles == 1)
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

    /// A cold load does not look at cancellation: a pass stopped during it leaves it running, and the next pass takes it
    /// over instead of loading the model a second time beside it.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassAfterOneStoppedDuringItsLoadTakesThatLoadOver() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = HeldLoadBackend(base: SlowBackend(delay: .zero, batches: .init()))
        var config = try writerConfig(directory: directory, count: 4, backend: SlowBackend(delay: .zero, batches: .init()))
        config.makeEmbedding = { _ in backend }
        config.installMissing = nil
        config.resumesUnfinishedWork = false
        let photos = PhotoIndex(config: config)
        let first = Task { try await photos.index() }
        await backend.started(1)
        first.cancel()
        await #expect(throws: PhotoIndexError.self) { try await first.value }
        let waiting = Mutex(false)
        let second = Task {
            try await photos.index(options: config.indexOptions, origin: .app) { status in
                if status == .loadingModel { waiting.withLock { $0 = true } }
            }
        }
        // It waits for its encoders, saying so once a second: by then it has decided where they come from.
        while !waiting.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        backend.release()
        #expect(try await second.value.embedded == 4)
        #expect(backend.loads == 1)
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
