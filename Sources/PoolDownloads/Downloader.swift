public import Foundation

/// Fetches what an install needs: a file to a temporary place, or a request's answer.
public protocol Downloader: Sendable {
    /// Downloads `request` to a temporary file the caller then owns, with the HTTP status when there is one.
    func download(_ request: URLRequest) async throws(DownloadError) -> (file: URL, status: Int?)
    /// The same download, telling `received` the bytes of the body that have arrived so far, in order; a
    /// download picked up from an earlier run starts at what that run had. One that cannot say calls it never.
    func download(
        _ request: URLRequest, received: @escaping @Sendable (_ bytes: Int64) -> Void,
    ) async throws(DownloadError) -> (file: URL, status: Int?)
    /// Sends `request` and returns its body, with the HTTP status when there is one.
    func data(for request: URLRequest) async throws(DownloadError) -> (data: Data, status: Int?)
    /// Takes the events the system kept for the background session `identifier` while the app was not
    /// running, and returns once each has been handled. False, at once, when the session is not this downloader's.
    func handleBackgroundEvents(for identifier: String) async -> Bool
    /// Whether a download it runs waits for a network it may use, such as one that lost its network part-way:
    /// the answer now, then each change, for as long as the stream is read. One that cannot say finishes at once.
    func waitingForNetwork() -> AsyncStream<Bool>
}

extension Downloader {
    public func download(
        _ request: URLRequest, received: @escaping @Sendable (_ bytes: Int64) -> Void,
    ) async throws(DownloadError) -> (file: URL, status: Int?) {
        try await download(request)
    }

    public func handleBackgroundEvents(for identifier: String) async -> Bool { false }

    public func waitingForNetwork() -> AsyncStream<Bool> { AsyncStream { $0.finish() } }

    public func download(from url: URL) async throws(DownloadError) -> (file: URL, status: Int?) {
        try await download(URLRequest(url: url))
    }
}

/// Which networks a download may use. The standard policy adds no limit to the request's and the session's own.
public struct DownloadPolicy: Sendable, Hashable {
    /// Cellular data, a personal hotspot, or a network the person marked as expensive.
    public var allowsExpensiveNetworks: Bool

    public init(allowsExpensiveNetworks: Bool) {
        self.allowsExpensiveNetworks = allowsExpensiveNetworks
    }

    public static let standard = DownloadPolicy(allowsExpensiveNetworks: true)
}

/// Why a download did not finish.
public enum DownloadError: Error, Sendable, Hashable {
    /// The transfer, or reading what it wrote, failed: the system's reason.
    case failed(String)
    /// The task waiting on it was cancelled.
    case cancelled
}
