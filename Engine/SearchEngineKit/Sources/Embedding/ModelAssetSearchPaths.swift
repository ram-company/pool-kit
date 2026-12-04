public import Foundation
import Synchronization

// MARK: - ModelAssetSearchPaths

/// Registry of directories holding downloaded model assets. Each directory
/// mirrors the bundle's `ModelAssets/` layout, so a resource at
/// `ModelAssets/<subdirectory>/<name>.<ext>` in the bundle is resolved as
/// `<directory>/<subdirectory>/<name>.<ext>` here. Installed directories win
/// over bundled resources.
public enum ModelAssetSearchPaths {
    private static let installedDirectories = Mutex([URL]())

    static var directories: [URL] {
        installedDirectories.withLock { $0 }
    }

    public static func setInstalledDirectories(_ directories: [URL]) {
        installedDirectories.withLock { $0 = directories }
    }

}
