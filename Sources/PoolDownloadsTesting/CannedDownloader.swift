public import Foundation
public import PoolDownloads
internal import Synchronization

/// Answers each URL with what it was given and records every request, for tests and previews. A
/// download says its body's bytes arrived, once, before it returns.
public final class CannedDownloader: Downloader {
    /// What a URL answers.
    public enum Reply: Sendable, Hashable {
        case body(Data, status: Int = 200)
        case failure(String)
        case cancellation
    }

    private let replies: Mutex<[URL: Reply]>
    private let sent = Mutex<[URLRequest]>([])

    /// A URL with no reply fails as a host that cannot be found would.
    public init(_ replies: [URL: Reply] = [:]) {
        self.replies = Mutex(replies)
    }

    public func answer(_ url: URL, with reply: Reply) {
        replies.withLock { $0[url] = reply }
    }

    /// Every request sent so far, in order.
    public var requests: [URLRequest] { sent.withLock { $0 } }

    public func download(_ request: URLRequest) async throws(DownloadError) -> (file: URL, status: Int?) {
        try await download(request) { _ in }
    }

    public func download(
        _ request: URLRequest, received: @escaping @Sendable (_ bytes: Int64) -> Void,
    ) async throws(DownloadError) -> (file: URL, status: Int?) {
        let (data, status) = try reply(to: request)
        received(Int64(data.count))
        let file = FileManager.default.temporaryDirectory.appending(path: "canned-\(UUID().uuidString)")
        do {
            try data.write(to: file)
        } catch {
            throw .failed(error.localizedDescription)
        }
        return (file, status)
    }

    public func data(for request: URLRequest) async throws(DownloadError) -> (data: Data, status: Int?) {
        try reply(to: request)
    }

    private func reply(to request: URLRequest) throws(DownloadError) -> (Data, Int?) {
        sent.withLock { $0.append(request) }
        switch request.url.flatMap({ url in replies.withLock { $0[url] } }) {
        case .body(let data, let status): return (data, status)
        case .failure(let reason): throw .failed(reason)
        case .cancellation: throw .cancelled
        case nil: throw .failed("A server with the specified hostname could not be found.")
        }
    }
}
