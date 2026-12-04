import Foundation
@_spi(PoolCLI) import PoolLicensing
@_spi(PoolCLI) @testable import PoolLicensingURLSession
import Synchronization
import Testing

/// Made-up keys in today's format.
enum MadeUpKey {
    static let first = "pk_live_" + String(repeating: "a", count: 16) + String(repeating: "B", count: 16)
    static let second = "pk_live_" + String(repeating: "c", count: 16) + String(repeating: "D", count: 16)
}

/// A clock a test moves.
final class TestClock: Sendable {
    private let date: Mutex<Date>

    init(_ start: Date) { date = Mutex(start) }

    var now: Date { date.withLock { $0 } }
    func set(_ new: Date) { date.withLock { $0 = new } }
    func advance(_ seconds: TimeInterval) { date.withLock { $0 += seconds } }
}

/// Answers each request with the next scripted reply, or the last one again, and records what it was sent.
final class FakeTransport: LicenseTransport {
    enum Answer: Sendable {
        case reply(LicenseReply)
        case failure
        /// Never answers until the test lets it go.
        case hang
        /// Answers once the test lets it go.
        indirect case held(Answer)
    }

    private let state: Mutex<(answers: [Answer], requests: [URLRequest])>
    private let gate = AsyncStream<Void>.makeStream()
    private let received = AsyncStream<Void>.makeStream()

    init(_ answers: Answer...) { state = Mutex((answers, [])) }

    var requests: [URLRequest] { state.withLock { $0.requests } }
    var count: Int { requests.count }

    func release() { gate.continuation.finish() }

    /// Returns once a request has come in.
    func firstRequest() async {
        for await _ in received.stream { return }
    }

    func send(_ request: URLRequest) async throws(LicenseTransportError) -> LicenseReply {
        let answer = state.withLock { state -> Answer in
            state.requests.append(request)
            received.continuation.yield()
            return state.answers.count > 1 ? state.answers.removeFirst() : state.answers.first ?? .failure
        }
        return try await answering(answer)
    }

    private func answering(_ answer: Answer) async throws(LicenseTransportError) -> LicenseReply {
        switch answer {
        case .reply(let reply): return reply
        case .held(let later):
            for await _ in gate.stream {}
            return try await answering(later)
        case .failure: throw .failed("offline")
        case .hang:
            for await _ in gate.stream {}
            throw .failed("released")
        }
    }

    static func licensed(_ plan: String = "free", date: String? = nil) -> Answer {
        .reply(LicenseReply(status: 200, headers: date.map { ["Date": $0] } ?? [:], body: Data(#"{"licensed":true,"plan":"\#(plan)"}"#.utf8)))
    }

    static func refused(_ status: Int, _ code: String) -> Answer {
        .reply(LicenseReply(status: status, body: Data(#"{"error":"\#(code)","message":"No."}"#.utf8)))
    }

    static func status(_ status: Int, retryAfter: String? = nil) -> Answer {
        .reply(LicenseReply(status: status, headers: retryAfter.map { ["Retry-After": $0] } ?? [:], body: Data(#"{"error":"x"}"#.utf8)))
    }
}

/// Every line the client logged.
final class Lines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    var log: @Sendable (String) -> Void { { [self] line in lines.withLock { $0.append(line) } } }
}

/// A fresh folder per test.
func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "PoolLicensingTests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// 2026-11-15 12:00 UTC.
let midNovember = Date(timeIntervalSince1970: 1_794_744_000)
let day = LicenseState.day

/// The JSON object a request carries.
func fields(_ request: URLRequest) throws -> [String: String] {
    let body = try #require(request.httpBody)
    return try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
}
