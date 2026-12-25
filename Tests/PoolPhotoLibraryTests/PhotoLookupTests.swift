import Foundation
@testable import PoolPhotoLibrary
import PoolSources
import Synchronization
import Testing

/// Looking a photo up in a Photos that has stalled: lookups given up on must not pile up inside it.
@Suite(.timeLimit(.minutes(1))) struct PhotoLookupTests {
    /// A read that blocks its thread until `release()`, as a busy Photos holds `fetchAssets`, counting the reads inside.
    final class StalledPhotos: Sendable {
        private let gate = DispatchSemaphore(value: 0)
        private let state = Mutex((inside: 0, most: 0, calls: 0))

        var most: Int { state.withLock { $0.most } }
        var calls: Int { state.withLock { $0.calls } }

        func read() -> Int {
            state.withLock { state in
                state.inside += 1
                state.calls += 1
                state.most = max(state.most, state.inside)
            }
            gate.wait()
            state.withLock { $0.inside -= 1 }
            return 1
        }

        func release() { for _ in 0..<64 { gate.signal() } }
    }

    static func givenUp(_ photos: StalledPhotos, on lookups: OperationQueue) async {
        await #expect(throws: LoadTimedOut.self) {
            try await PhotoLibrarySource.within(.milliseconds(50)) { await PhotoLibrarySource.lookUp(on: lookups) { photos.read() } }
        }
    }

    /// Waits until every lookup on `lookups` has run or been dropped.
    static func drained(_ lookups: OperationQueue) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                lookups.waitUntilAllOperationsAreFinished()
                continuation.resume()
            }
        }
    }

    @Test func aStalledPhotosHoldsOnlyAFewLookupsHoweverManyAreGivenUp() async {
        let photos = StalledPhotos()
        let lookups = PhotoLibrarySource.makeLookups()
        defer { photos.release() }
        let start = ContinuousClock.now
        for _ in 0..<20 { await Self.givenUp(photos, on: lookups) }
        #expect(ContinuousClock.now - start < .seconds(5))
        try? await Task.sleep(for: .milliseconds(200))
        #expect(photos.most == PhotoLibrarySource.lookupLimit)
    }

    @Test func aLookupGivenUpBeforeItStartsNeverReachesPhotos() async throws {
        let photos = StalledPhotos()
        let lookups = PhotoLibrarySource.makeLookups()
        defer { photos.release() }
        for _ in 0..<10 { await Self.givenUp(photos, on: lookups) }
        let cancelled = Task { await PhotoLibrarySource.lookUp(on: lookups) { photos.read() } }
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        photos.release()
        #expect(await cancelled.value == nil)
        await Self.drained(lookups)
        #expect(photos.calls == PhotoLibrarySource.lookupLimit)
    }

    @Test func aHealthyPhotosAnswersEveryLookup() async {
        let lookups = PhotoLibrarySource.makeLookups()
        let answers = await withTaskGroup(of: Int?.self) { group in
            for index in 0..<200 { group.addTask { await PhotoLibrarySource.lookUp(on: lookups) { index } } }
            return await group.reduce(into: [Int]()) { if let answer = $1 { $0.append(answer) } }
        }
        #expect(answers.sorted() == Array(0..<200))
    }
}
