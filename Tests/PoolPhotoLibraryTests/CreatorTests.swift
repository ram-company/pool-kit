@testable import PoolPhotoLibrary
import PoolSources
import Testing

/// Which app made a photo: only an original that was read and names no app is a final answer.
struct CreatorTests {
    /// A lookup given up on finds no photo, as a deleted one does; it is read again later, not stored as no app.
    @Test func aPhotoTheLookupGaveUpOnIsUnreadNotMadeByNoApp() async {
        let source = LibraryProbeTests.source(access: .denied, available: false)
        let read = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await source.creator(for: "a", network: false)
        }
        #expect(await read.value == .unreadable)
    }
}
