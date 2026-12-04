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
