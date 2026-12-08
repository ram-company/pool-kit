import CoreGraphics
import Foundation
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolSchedulingTesting
import PoolSourcesTesting
import Synchronization
import Testing
#if canImport(UIKit)
import UIKit
#endif

/// A device whose state a test sets.
final class TestDevice: Sendable {
    private let state: Mutex<DeviceConditions>

    init(lowPower: Bool = false, thermal: PowerConditions.Thermal = .nominal, charging: Bool = false) {
        state = Mutex(DeviceConditions(isLowPowerModeEnabled: lowPower, thermalState: thermal, isCharging: charging))
    }

    var conditions: DeviceConditions { state.withLock { $0 } }
    func set(_ change: (inout DeviceConditions) -> Void) { state.withLock { change(&$0) } }
}

@Suite(.timeLimit(.minutes(1))) struct PowerTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-power-\(UUID().uuidString)")
    let bundle = "com.example.photos\(UUID().uuidString.prefix(8))"
    var task: String { bundle + ".pool.maintenance" }

    @available(macOS 26, iOS 26, visionOS 26, *)
    func config(count: Int = 16, delay: Duration = .zero, batches: SlowBackend.Batches = .init(), device: TestDevice, power: PowerPolicy = .pauseOnLowPower) throws -> PoolConfig {
        var config = try writerConfig(directory: directory, count: count, backend: SlowBackend(delay: delay, batches: batches))
        config.device = { device.conditions }
        config.deviceSampling = .zero
        config.power = power
        return config
    }

    #if canImport(UIKit)
    @Test func theDeviceStreamYieldsWhenTheChargingStateChanges() async {
        let changes = DeviceConditions.changes()
        NotificationCenter.default.post(name: UIDevice.batteryStateDidChangeNotification, object: nil)
        let yielded = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = changes.makeAsyncIterator()
                return await iterator.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(yielded)
    }
    #endif

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func heatPausesAPassBeforeTheModelLoadsAndSearchStillWorks() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = TestDevice()
        try await PhotoIndex(config: try config(count: 8, device: device)).index()
        device.set { $0.thermalState = .serious }
        let batches = SlowBackend.Batches()
        let index = PhotoIndex(config: try config(count: 16, batches: batches, device: device))
        let summary = try await index.index()
        #expect(summary.paused == .heat && summary.embedded == 0)
        #expect(batches.loads == 0)
        guard case .paused(.heat, let progress) = index.status else { Issue.record("status \(index.status)"); return }
        #expect(progress.embedded == 8)
        #expect(try await index.search(text: "photo").matches.count == 8)
        device.set { $0.thermalState = .nominal }
        #expect(try await index.index().embedded == 8)
    }

    /// An app that indexed in Low Power Mode found nothing: the person waits for the pass the app starts, so it runs.
    @Test @available(macOS 26, iOS 26, visionOS 26, *) func lowPowerModeLetsThePassTheAppStartsRun() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = PhotoIndex(config: try config(device: TestDevice(lowPower: true)))
        let summary = try await index.index()
        #expect(summary.paused == nil && summary.embedded == 16)
        guard case .ready = index.status else { Issue.record("status \(index.status)"); return }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func lowPowerModePausesThePassPoolKitStartsItself() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let batches = SlowBackend.Batches()
        let config = try config(batches: batches, device: TestDevice(lowPower: true))
        let summary = try await PhotoIndex(config: config).index(options: config.indexOptions, origin: .poolKit)
        #expect(summary.paused == .lowPower && summary.embedded == 0)
        #expect(batches.loads == 0)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func heatThatArrivesMidPassStopsItAfterTheBatchesInFlight() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = TestDevice()
        let batches = SlowBackend.Batches()
        let count = 400
        let config = try config(count: count, delay: .milliseconds(50), batches: batches, device: device)
        let index = PhotoIndex(config: config)
        let pass = Task { try await index.index() }
        await batches.firstStarted()
        device.set { $0.thermalState = .critical }
        let summary = try await pass.value
        #expect(summary.paused == .heat)
        #expect(summary.embedded > 0 && summary.embedded < count)
        #expect(try committed(config).embedded == summary.embedded)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anAppsRuleSeesThePhotosLeftAfterTheLibraryIsListed() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let batches = SlowBackend.Batches()
        let config = try config(count: 40, batches: batches, device: TestDevice(), power: .custom { $0.remaining > 10 ? .pause : .run })
        let summary = try await PhotoIndex(config: config).index()
        #expect(summary.paused == .byApp && summary.embedded == 0)
        #expect(batches.loads == 0)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func photosThatCannotBeLoadedLeaveTheCountAnAppsRuleSees() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var config = try config(count: 12, device: TestDevice(), power: .custom { (1...10).contains($0.remaining) ? .pause : .run })
        // The two newest photos, read first, have no image: they are stored as failures, which leave nothing to embed.
        var photos = try #require(config.photoLibrary as? SlowListing).base
        photos.images["photo-11"] = nil
        photos.images["photo-10"] = nil
        config.photoLibrary = photos
        config.indexOptions.localWorkers = 1
        let summary = try await PhotoIndex(config: config).index()
        #expect(summary.paused == .byApp)
        #expect(summary.embedded <= 2)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPausedPassLeavesTheCategoriesForAPassThatMayRun() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let asked = Mutex(0)
        var config = try config(device: TestDevice(thermal: .serious))
        let labeler = config.makeScreenshotLabeler
        config.makeScreenshotLabeler = { model throws(ModelError) in
            asked.withLock { $0 += 1 }
            return try labeler(model)
        }
        #expect(try await PhotoIndex(config: config).index().paused == .heat)
        #expect(asked.withLock { $0 } == 0)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPauseStopsTheICloudLaneFromDrainingItsQueue() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = TestDevice()
        let count = 200
        var config = try config(count: count, device: device)
        let fetched = Mutex(0)
        let base = try #require(config.photoLibrary as? SlowListing).base
        config.photoLibrary = CountingCloudSource(base: base) {
            let fetches = fetched.withLock { $0 += 1; return $0 }
            if fetches == 10 { device.set { $0.thermalState = .serious } }
        }
        let summary = try await PhotoIndex(config: config).index()
        #expect(summary.paused == .heat)
        // Those already loading finish; one fetch per iCloud worker at most after the pause.
        #expect(fetched.withLock { $0 } <= 10 + config.indexOptions.remoteWorkers)
        #expect(try committed(config).remaining > 0)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func alwaysIndexesInLowPowerModeAndHeat() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = TestDevice(lowPower: true, thermal: .critical)
        let summary = try await PhotoIndex(config: try config(device: device, power: .unrestricted)).index()
        #expect(summary.paused == nil && summary.embedded == 16)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func onlyWhileChargingAsksEveryWakeForTheChargerAndPausesOnBattery() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try config(device: TestDevice(), power: .onlyWhileCharging)
        config.scheduler = scheduler
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        #expect(scheduler.submitted.last?.requiresExternalPower == true)
        let wake = try #require(scheduler.wake(task))
        _ = await wake.completed()
        #expect(index.lastBackgroundPass?.outcome == .deferred(code: "paused.not_charging"))
        #expect(scheduler.pending[task]?.requiresExternalPower == true)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func anAppsRuleTellsAWakeFromAPassTheAppStarts() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = ManualScheduler.permitting(task, bundleIdentifier: bundle)
        var config = try config(device: TestDevice(), power: .custom { $0.isBackgroundWake ? .pause : .run })
        config.scheduler = scheduler
        let index = PhotoIndex(config: config)
        try index.registerBackgroundTasks()
        try await index.setKeepsCurrent(true)
        let wake = try #require(scheduler.wake(task))
        _ = await wake.completed()
        #expect(index.lastBackgroundPass?.outcome == .deferred(code: "paused.by_app"))
        #expect(try await index.index().embedded == 16)
    }
}

/// Photos only in iCloud, each fetch a little slow and counted.
struct CountingCloudSource: AssetSource {
    let base: InMemoryAssetSource
    let fetched: @Sendable () -> Void

    var id: String { base.id }
    var hasRemoteStore: Bool { true }
    var hasRemoteLane: Bool { true }
    func requireAccess() throws(SourceError) { try base.requireAccess() }
    func assets() async throws(SourceError) -> [PhotoRecord] { try await base.assets() }
    func albums() async throws(SourceError) -> [PhotoAlbum] { try await base.albums() }
    func people() async throws(SourceError) -> [PhotoAlbum]? { try await base.people() }
    func namedFaces() async throws(SourceError) -> [NamedFace]? { try await base.namedFaces() }
    func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { try await base.image(for: asset, longSide: longSide) }

    func indexingImage(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async throws(LoadTimedOut) -> CGImage? {
        guard lane == .remote else { return nil }
        fetched()
        try? await Task.sleep(for: .milliseconds(5))
        return try? await base.image(for: asset, longSide: side)
    }
}
