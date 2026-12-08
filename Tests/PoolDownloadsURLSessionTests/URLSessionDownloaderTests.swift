import Foundation
import PoolDownloads
import PoolDownloadsURLSession
import Synchronization
import Testing

/// Answers requests to a test's own host inside one ephemeral session, and records what it was sent.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    enum Answer: Sendable {
        case body(Data, status: Int)
        case error(URLError.Code)
        /// Never answers, so the caller can cancel.
        case silence
    }

    struct Seen: Sendable {
        var method: String?
        var body: Data
        var allowsExpensive: Bool
        var allowsCellular: Bool
    }

    private static let answers = Mutex<[String: Answer]>([:])
    private static let seen = Mutex<[String: [Seen]]>([:])

    static func answer(host: String, with answer: Answer) {
        answers.withLock { $0[host] = answer }
    }

    static func seen(host: String) -> [Seen] {
        seen.withLock { $0[host] ?? [] }
    }

    static func session(host: String, answer: Answer, policy: DownloadPolicy = .standard) -> URLSessionDownloader {
        Self.answer(host: host, with: answer)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSessionDownloader(configuration: configuration, policy: policy)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host.map { host in answers.withLock { $0[host] != nil } } ?? false
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable, case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                body.append(buffer, count: count)
            }
            stream.close()
        }
        let entry = Seen(method: request.httpMethod, body: body, allowsExpensive: request.allowsExpensiveNetworkAccess, allowsCellular: request.allowsCellularAccess)
        Self.seen.withLock { $0[host, default: []].append(entry) }
        switch Self.answers.withLock({ $0[host] }) {
        case .body(let data, let status):
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .error(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .silence, nil:
            break
        }
    }

    override func stopLoading() { }
}

@Suite struct URLSessionDownloaderTests {
    @Test func aDownloadLandsInAFileWithItsStatus() async throws {
        let downloader = StubProtocol.session(host: "file.downloads.test", answer: .body(Data("weights".utf8), status: 200))
        let (file, status) = try await downloader.download(from: try #require(URL(string: "https://file.downloads.test/a.bin")))
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(status == 200)
        #expect(try String(contentsOf: file, encoding: .utf8) == "weights")
    }

    /// On a Mac the standard setup downloads on a session of its own: its bytes must reach `prepare()`'s progress too.
    @Test func aHandedSessionSaysItsBytesOnTheWay() async throws {
        let server = try await FileServer.start()
        defer { server.stop() }
        server.serve("weights.bin", TransfersTests.body)
        let heard = Mutex<[Int64]>([])
        let (file, status) = try await URLSessionDownloader(configuration: .ephemeral).download(URLRequest(url: server.url("weights.bin"))) { bytes in
            heard.withLock { $0.append(bytes) }
        }
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(status == 200)
        #expect(heard.withLock { $0.last } == Int64(TransfersTests.body.count) && heard.withLock { $0 == $0.sorted() })
    }

    @Test func aRefusedDownloadReportsItsStatusAndIsNotThrown() async throws {
        let downloader = StubProtocol.session(host: "missing.downloads.test", answer: .body(Data(), status: 404))
        let (file, status) = try await downloader.download(from: try #require(URL(string: "https://missing.downloads.test/a.bin")))
        try? FileManager.default.removeItem(at: file)
        #expect(status == 404)
    }

    @Test func aRequestSendsItsMethodAndBodyAndGetsTheAnswer() async throws {
        let host = "manifest.downloads.test"
        let downloader = StubProtocol.session(host: host, answer: .body(Data(#"{"status":"success"}"#.utf8), status: 200))
        var request = URLRequest(url: try #require(URL(string: "https://\(host)/api/query")))
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"path":"x"}"#.utf8)
        let (data, status) = try await downloader.data(for: request)
        #expect(String(decoding: data, as: UTF8.self) == #"{"status":"success"}"#)
        #expect(status == 200)
        let seen = try #require(StubProtocol.seen(host: host).first)
        #expect(seen.method == "POST" && seen.body == Data(#"{"path":"x"}"#.utf8))
    }

    @Test func aNarrowPolicyRidesOnEveryRequestAndTheStandardOneKeepsTheRequestsOwn() async throws {
        let standard = "standard.downloads.test", thrifty = "thrifty.downloads.test"
        let downloader = StubProtocol.session(host: standard, answer: .body(Data(), status: 200))
        var request = URLRequest(url: try #require(URL(string: "https://\(standard)/")))
        _ = try await downloader.data(for: request)
        request.allowsExpensiveNetworkAccess = false
        request.allowsCellularAccess = false
        _ = try await downloader.data(for: request)
        _ = try await StubProtocol.session(host: thrifty, answer: .body(Data(), status: 200), policy: DownloadPolicy(allowsExpensiveNetworks: false))
            .data(for: URLRequest(url: try #require(URL(string: "https://\(thrifty)/"))))
        #expect(StubProtocol.seen(host: standard).map { [$0.allowsExpensive, $0.allowsCellular] } == [[true, true], [false, false]])
        #expect(StubProtocol.seen(host: thrifty).map { [$0.allowsExpensive, $0.allowsCellular] } == [[false, false]])
    }

    /// URLSession ends a cancelled task's transfer with its own error, not Swift's `CancellationError`.
    @Test func aTransferCancelledUnderneathIsReportedAsCancelled() async throws {
        let downloader = StubProtocol.session(host: "silent.downloads.test", answer: .silence)
        let url = try #require(URL(string: "https://silent.downloads.test/a.bin"))
        let task = Task { () async throws -> Void in _ = try await downloader.download(from: url) }
        let deadline = ContinuousClock.now + .seconds(10)
        while StubProtocol.seen(host: "silent.downloads.test").isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!StubProtocol.seen(host: "silent.downloads.test").isEmpty, "the transfer ended before it reached the stub")
        task.cancel()
        await #expect(throws: DownloadError.cancelled) { try await task.value }
    }

    @Test func aTransportFailureCarriesTheSystemsReason() async throws {
        let downloader = StubProtocol.session(host: "offline.downloads.test", answer: .error(.notConnectedToInternet))
        let url = try #require(URL(string: "https://offline.downloads.test/a.bin"))
        await #expect(throws: DownloadError.failed(URLError(.notConnectedToInternet).localizedDescription)) {
            _ = try await downloader.download(from: url)
        }
    }
}
