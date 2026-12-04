import Foundation
@testable import PoolKit
import Observation
import Synchronization
import Testing

/// An observer that reads on the main thread while changes come from another one.
@Suite struct MainThreadObserverTests {
    /// Whether one registration's change handler ran.
    final class Registration: Sendable {
        let heard = Mutex(false)
    }

    @MainActor @Test func aMainThreadObserverHearsEveryChangeAfterItsReadAndSoNeverKeepsAStaleValue() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "poolkit-install-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let installation = ModelInstallation(directory: folder)
        let finished = Mutex(false)
        let changes: Int64 = 20_000
        let install = Task.detached {
            try await installation.install(report: { _ in }) { progress throws(PhotoIndexError) in
                for done in 0..<changes { progress(done, changes + 1) }
            }
            finished.withLock { $0 = true }
        }
        var registrations = [(read: ModelDownload, registration: Registration)]()
        while !finished.withLock({ $0 }) {
            let registration = Registration()
            let read = withObservationTracking { installation.download } onChange: { registration.heard.withLock { $0 = true } }
            registrations.append((read, registration))
            // Lets main-thread notifications land between registrations too.
            if registrations.count.isMultiple(of: 64) { await mainThreadCaughtUp() }
        }
        try await install.value
        await mainThreadCaughtUp()
        let last = installation.download
        let missed = registrations.filter { $0.read != last && !$0.registration.heard.withLock { $0 } }
        #expect(missed.isEmpty, "\(missed.count) of \(registrations.count) observers kept a stale value")
    }
}
