import CryptoKit
import Foundation
import PoolDownloadsURLSession
import PoolModels
import PoolModelsSigLIP
import Testing

// Exit tests exist only on macOS: iOS and visionOS give a test no child process.
#if os(macOS)
/// What a Mac and the `pool` tool run: the model install on the session of the process itself. The
/// process is killed with one file placed and one part-way, and the next run finishes the install.
@Suite(.timeLimit(.minutes(1))) struct KilledInstallTests {
    static let small = Data("classifier".utf8)
    static let big = Data((0..<(2 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 17 &+ $0 >> 7) })

    static func pins(port: UInt16) -> [Models.Pin] {
        [("big.bin", big), ("small.bin", small)].map { name, body in
            Models.Pin(
                relativePath: name, url: URL(string: "http://127.0.0.1:\(port)/\(name)")!, byteCount: Int64(body.count),
                sha256: SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined())
        }
    }

    @Test func anInstallKilledPartWayHoldsNoModelAndTheNextRunFinishesIt() async throws {
        let data = FileManager.default.temporaryDirectory.appending(path: "pool-killed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        let server = try await FileServer.start()
        defer { server.stop() }
        // The small file is answered once the big one is part-way, so the kill lands mid-download.
        server.serve("big.bin", Self.big, answer: .hold(after: Self.big.count / 2))
        server.serve("small.bin", Self.small, afterHold: true)
        let port = server.port
        await #expect(processExitsWith: .signal(SIGKILL)) { [port = port as UInt16, data = data as URL] in
            // Progress counts bytes on the way too: the kill waits for the small file to be in place.
            let placed = Models.directory(in: data).appending(path: "small.bin").path
            try await Models.install(in: data, pins: KilledInstallTests.pins(port: port), downloader: URLSessionDownloader()) { _, _ in
                if FileManager.default.fileExists(atPath: placed) { kill(getpid(), SIGKILL) }
            }
        }
        let folder = Models.directory(in: data)
        #expect(!Models.isInstalled(in: data, pins: Self.pins(port: server.port)))
        #expect(throws: ModelError.notInstalled("siglip2")) { try Models.activate(in: data) }
        #expect(try Data(contentsOf: folder.appending(path: "small.bin")) == Self.small)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "big.bin").path))

        server.serve("big.bin", Self.big)
        try await Models.install(in: data, pins: Self.pins(port: server.port), downloader: URLSessionDownloader())
        #expect(Models.isInstalled(in: data, pins: Self.pins(port: server.port)))
        #expect(try Data(contentsOf: folder.appending(path: "big.bin")) == Self.big)
        // The second run asks only for the file that was part-way.
        #expect(server.requests.map(\.path).sorted() == ["/big.bin", "/big.bin", "/small.bin"])
        #expect(server.requests.last?.path == "/big.bin")
    }
}
#endif
