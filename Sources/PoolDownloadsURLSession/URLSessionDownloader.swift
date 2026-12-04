public import Foundation
public import PoolDownloads

/// Downloads through a `URLSession`; a policy narrower than the standard one rides on every request it sends.
public struct URLSessionDownloader: Downloader {
    private let session: URLSession
    /// The background session's download tasks; nil for a session the downloader was handed.
    private let transfers: Transfers?
    public let policy: DownloadPolicy

    /// `session` is the shared one unless a host or a test shapes its own.
    public init(session: URLSession = .shared, policy: DownloadPolicy = .standard) {
        self.session = session
        transfers = nil
        self.policy = policy
    }

    /// A session of its own made from `configuration`, for a protocol stub or a host's settings; not a background
    /// configuration, whose events need a session delegate: `background(identifier:policy:)` makes that one.
    public init(configuration: URLSessionConfiguration, policy: DownloadPolicy = .standard) {
        self.init(session: URLSession(configuration: configuration), policy: policy)
    }

    init(transfers: Transfers, policy: DownloadPolicy = .standard) {
        session = .shared
        self.transfers = transfers
        self.policy = policy
    }

    /// Downloads on the system's background session `identifier` (`URLSessionConfiguration.background(withIdentifier:)`):
    /// they go on while the app is suspended and after the system ends it, and a force-quit by the person
    /// cancels them. A download asked for again joins the one still running, takes the file that finished
    /// meanwhile, or carries on from where a cancelled one stopped when the system kept that. A finished
    /// file waits in the app's Caches folder, under `identifier`. Give the session's events to
    /// `handleBackgroundEvents(for:)` when the system hands them to the app. A process has one session per
    /// identifier, whoever asks. The system makes such a session wait for a network without a word, so
    /// `waitingForNetwork()` says when a download waits for one the policy allows, from its start on. A
    /// request's body (`data(for:)`) comes through the shared session.
    public static func background(identifier: String, policy: DownloadPolicy = .standard) -> URLSessionDownloader {
        URLSessionDownloader(transfers: .background(identifier: identifier, policy: policy), policy: policy)
    }

    public func download(_ request: URLRequest) async throws(DownloadError) -> (file: URL, status: Int?) {
        try await download(request) { _ in }
    }

    /// The handed session downloads in one call and reports no bytes on the way.
    public func download(
        _ request: URLRequest, received: @escaping @Sendable (_ bytes: Int64) -> Void,
    ) async throws(DownloadError) -> (file: URL, status: Int?) {
        if let transfers { return try await transfers.download(request, policy: policy, received: received) }
        do {
            let (file, response) = try await session.download(for: policy.shaped(request))
            return (file, (response as? HTTPURLResponse)?.statusCode)
        } catch {
            throw Self.failure(error)
        }
    }

    public func data(for request: URLRequest) async throws(DownloadError) -> (data: Data, status: Int?) {
        do {
            let (data, response) = try await session.data(for: policy.shaped(request))
            return (data, (response as? HTTPURLResponse)?.statusCode)
        } catch {
            throw Self.failure(error)
        }
    }

    public func handleBackgroundEvents(for identifier: String) async -> Bool {
        await transfers?.handleEvents(for: identifier) ?? false
    }

    /// Only the background session says: a handed session fails a download that loses its network.
    public func waitingForNetwork() -> AsyncStream<Bool> {
        transfers?.waitingForNetwork() ?? AsyncStream { $0.finish() }
    }

    // A transfer cancelled underneath ends with the session's own error, not `CancellationError`.
    static func failure(_ error: any Error) -> DownloadError {
        switch error {
        case is CancellationError, URLError.cancelled: .cancelled
        default: .failed(error.localizedDescription)
        }
    }
}
