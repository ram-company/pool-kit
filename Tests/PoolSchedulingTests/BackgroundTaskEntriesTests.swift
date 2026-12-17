import Foundation
@_spi(PoolCLI) import PoolScheduling
@_spi(PoolCLI) import PoolSchedulingTesting
import Testing

@Suite struct BackgroundTaskEntriesTests {
    let task = "com.example.photos.pool.maintenance"

    @Test func theFirstMissingEntryIsNamedWithTheValueItNeeds() {
        #expect(BackgroundTaskEntries.missing(for: task, in: [:]) == .missingInfoPlistEntry(key: "BGTaskSchedulerPermittedIdentifiers", value: task))
        #expect(BackgroundTaskEntries.missing(for: task, in: ["BGTaskSchedulerPermittedIdentifiers": [task]]) == .missingInfoPlistEntry(key: "UIBackgroundModes", value: "processing"))
        #expect(BackgroundTaskEntries.missing(for: task, in: ["BGTaskSchedulerPermittedIdentifiers": [task], "UIBackgroundModes": ["fetch", "processing"]]) == nil)
    }

    /// An app extension has no `UIApplication` to ask for background time, so it gets no scheduler.
    @Test func onlyAnAppBundleRunsBackgroundTasks() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pool-bundles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        func bundle(_ name: String) throws -> Bundle {
            let url = folder.appending(path: name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return try #require(Bundle(url: url))
        }
        #expect(BackgroundTaskEntries.runsBackgroundTasks(in: try bundle("Photos.app")))
        #expect(!BackgroundTaskEntries.runsBackgroundTasks(in: try bundle("Share.appex")))
    }

    @Test func aManualSchedulerRegistersOnceAndWakesExpiresAndCompletesOnce() async throws {
        let scheduler = ManualScheduler.permitting(task)
        let expired = ManualSchedulerFlag()
        try scheduler.register(task) { wake in wake.onExpiry { expired.set() } }
        #expect(throws: SchedulingError.registrationRefused("\(task) is registered already.")) { try scheduler.register(task) { _ in } }
        let wake = try #require(scheduler.wake(task))
        wake.expire()
        #expect(expired.isSet)
        wake.complete(success: false)
        wake.complete(success: true)
        #expect(await wake.completed() == false)
        #expect(wake.completions.first == false)
    }
}

final class ManualSchedulerFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
