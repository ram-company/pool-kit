import Foundation

extension PhotoIndex {
    /// The background session the standard setup downloads on, on iOS and visionOS: `<bundle id>.pool.downloads`.
    static var backgroundDownloadsIdentifier: String? {
        Bundle.main.bundleIdentifier.map { $0 + ".pool.downloads" }
    }

    /// Takes what the model download did while the app was not running. On iOS and visionOS the standard
    /// setup downloads on a background session, which goes on while the app is suspended and after the
    /// system ends it; the system then wakes the app with that session's identifier. Pass it here, from
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)` or SwiftUI's
    /// `backgroundTask(.urlSession)`, and tell the system you are done when this returns: every finished
    /// file is then kept for the next `prepare()`, which checks and installs it without fetching it again.
    /// False, at once, for a session that is not PoolKit's, which the app handles itself. An app that never
    /// calls it loses nothing: the next `prepare()` takes the same events, later.
    @discardableResult
    @concurrent public func handleBackgroundDownloadEvents(for identifier: String) async -> Bool {
        await config.downloader.handleBackgroundEvents(for: identifier)
    }
}
