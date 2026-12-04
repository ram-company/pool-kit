import Foundation
import PoolKit
import Testing

/// Carries no availability mark on purpose: it compiles only while the standard setup works from the package's lowest OS versions.
struct FloorTests {
    @Test func theStandardSetupWorksFromThePackagesLowestVersions() {
        let directory = FileManager.default.temporaryDirectory.appending(path: "pool-floor-\(UUID().uuidString)")
        let config = PoolConfig.standard(directory: directory)
        #expect(config.photoLibrary?.id == "photos")
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}
