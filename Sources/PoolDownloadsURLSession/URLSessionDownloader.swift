public import Foundation
public import PoolDownloads
import Synchronization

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

    public func download(
        _ request: URLRequest, received: @escaping @Sendable (_ bytes: Int64) -> Void,
    ) async throws(DownloadError) -> (file: URL, status: Int?) {
        if let transfers { return try await transfers.download(request, policy: policy, received: received) }
        let bytes = ReceivedBytes(received)
        let downloaded: (URL, URLResponse)
        do {
            downloaded = try await session.download(for: policy.shaped(request), delegate: bytes)
        } catch {
            await bytes.stop()
            throw Self.failure(error)
        }
        await bytes.stop()
        bytes.reportLast()
        return (downloaded.0, (downloaded.1 as? HTTPURLResponse)?.statusCode)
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

/// The bytes a handed session's download has received. The async `download(for:delegate:)` calls neither a task
/// delegate's `didWriteData` nor moves the task's `progress` until the end (macOS 27.2, a 92 MB file), but the task's
/// `countOfBytesReceived` grows as bytes arrive: this reads it every quarter second until `stop()`.
private final class ReceivedBytes: NSObject, URLSessionTaskDelegate, Sendable {
    private let received: @Sendable (Int64) -> Void
    private let watch = Mutex<(task: URLSessionTask?, reading: Task<Void, Never>?, last: Int64)>((nil, nil, 0))

    init(_ received: @escaping @Sendable (Int64) -> Void) {
        self.received = received
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let reading = Task { [weak self, weak task] in
            while (try? await Task.sleep(for: .milliseconds(250))) != nil, let task {
                self?.report(task.countOfBytesReceived)
            }
        }
        watch.withLock { watch in
            watch.reading?.cancel()
            watch = (task, reading, watch.last)
        }
    }

    /// Returns once the reading has ended, so nothing is reported after the download returns or after `reportLast()`.
    func stop() async {
        let reading = watch.withLock { $0.reading }
        reading?.cancel()
        await reading?.value
    }

    /// The count once the file is whole: the last read may have come before the last bytes.
    func reportLast() {
        if let task = watch.withLock({ $0.task }) { report(task.countOfBytesReceived) }
    }

    /// Each count once, growing.
    private func report(_ bytes: Int64) {
        let isNew = watch.withLock { watch in
            guard bytes > watch.last else { return false }
            watch.last = bytes
            return true
        }
        if isNew { received(bytes) }
    }
}
