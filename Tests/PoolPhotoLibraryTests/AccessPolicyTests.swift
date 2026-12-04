@testable import PoolPhotoLibrary
import PoolSources
import Testing

@Suite struct AccessPolicyTests {
    @Test func selectedPhotosAreReadButNeitherChangedNorReadThroughInternals() {
        typealias Access = PhotoLibrarySource.Access
        let read: [Access: SourceError.AccessFailure?] = [
            .authorized: nil, .limited: nil, .denied: .denied, .restricted: .restricted, .notDetermined: .notDetermined,
        ]
        let full: [Access: SourceError.AccessFailure?] = [
            .authorized: nil, .limited: .limited, .denied: .denied, .restricted: .restricted, .notDetermined: .notDetermined,
        ]
        for (access, failure) in read { #expect(access.readFailure == failure, "reading under \(access)") }
        for (access, failure) in full { #expect(access.fullAccessFailure == failure, "changing under \(access)") }
    }
}
