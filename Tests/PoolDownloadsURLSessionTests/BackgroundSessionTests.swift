import Foundation
import PoolDownloads
@testable import PoolDownloadsURLSession
import Testing

// Exit tests exist only on macOS: iOS and visionOS give a test no child process.
#if os(macOS)
/// The system's background session itself: the process that started a download is killed, and the next
/// one finds the same transfer under the session's identifier.
@Suite(.timeLimit(.minutes(1))) struct BackgroundSessionTests {
    static let body = Data((0..<(2 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ $0 >> 5) })

    static func transfers(identifier: String, staging: URL) -> Transfers {
        Transfers(identifier: identifier, staging: staging) { .background(withIdentifier: identifier) }
    }

    /// Starts the download in a process of its own and kills it once bytes have arrived; the server holds the rest.
    private func startAndKill(_ server: FileServer, identifier: String, staging: URL) async {
        server.serve("weights.bin", Self.body, answer: .hold(after: Self.body.count / 2))
        let url = server.url("weights.bin")
        await #expect(processExitsWith: .signal(SIGKILL)) { [identifier = identifier as String, staging = staging as URL, url = url as URL] in
            let transfers = BackgroundSessionTests.transfers(identifier: identifier, staging: staging)
            _ = try await transfers.download(URLRequest(url: url), policy: .standard) { bytes in
                if bytes > 0 { kill(getpid(), SIGKILL) }
            }
        }
    }

    @Test func aTransferOutlivesTheProcessThatStartedItAndTheNextProcessJoinsIt() async throws {
        let staging = FileManager.default.temporaryDirectory.appending(path: "pool-background-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        let identifier = "day.pool.tests.downloads.\(UUID().uuidString)"
        let server = try await FileServer.start()
        defer { server.stop() }
        await startAndKill(server, identifier: identifier, staging: staging)

        let transfers = Self.transfers(identifier: identifier, staging: staging)
        defer { transfers.invalidate() }
        let joined = AsyncStream.makeStream(of: Int64.self)
        async let download = transfers.download(URLRequest(url: server.url("weights.bin")), policy: .standard) { joined.continuation.yield($0) }
        // The first count is what the killed process had: the transfer is the same one.
        var first: Int64?
        for await bytes in joined.stream {
            first = bytes
            break
        }
        #expect(try #require(first) > 0)
        server.release()
        let (file, status) = try await download
        #expect(try Data(contentsOf: file) == Self.body)
        #expect(status == 200)
        #expect(server.requests.count == 1)
    }

    /// No one hands the session's events over here: an app that never does loses nothing.
    @Test func aTransferThatFinishedWhileNoProcessRanIsTakenWithoutAskingAgain() async throws {
        let staging = FileManager.default.temporaryDirectory.appending(path: "pool-background-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        let identifier = "day.pool.tests.downloads.\(UUID().uuidString)"
        let server = try await FileServer.start()
        defer { server.stop() }
        await startAndKill(server, identifier: identifier, staging: staging)
        server.release()
        await server.closed(count: 1)

        let transfers = Self.transfers(identifier: identifier, staging: staging)
        defer { transfers.invalidate() }
        let (file, status) = try await transfers.download(URLRequest(url: server.url("weights.bin")), policy: .standard) { _ in }
        #expect(try Data(contentsOf: file) == Self.body)
        #expect(status == 200)
        #expect(server.requests.count == 1)
    }
}
#endif
