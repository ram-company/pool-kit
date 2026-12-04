import Foundation
import Network
@_spi(PoolCLI) import PoolCategoriesTesting
import PoolDownloadsTesting
@_spi(PoolCLI) import PoolIndexTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolLicensingURLSession
@_spi(PoolCLI) import PoolPeopleTesting
import Synchronization
import Testing

/// PoolKit's License Check end to end: a `PhotoIndex` with a key, the URLSession transport, and a local stand-in for the
/// platform's route that refuses what the real one refuses.
@Suite struct LicenseCheckTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-license-\(UUID().uuidString)")
    /// One of the key format's shared test vectors.
    static let key = "pool_pk_" + "0123456789ABCDEFGHIJKLMNOPQRSTUV" + "1ggZdL"
    static let olderKey = "pk_live_" + String(repeating: "q", count: 16) + String(repeating: "R", count: 16)

    @available(macOS 26, iOS 26, visionOS 26, *) private func index(endpoint: URL, transport: any LicenseTransport = URLSessionLicenseTransport(), key: String? = Self.key)
        -> (photos: PhotoIndex, license: LicenseClient)
    {
        var config = PoolConfig.testing(directory: directory)
        config.photoLibrary = Colours.library(["red": (1, 0, 0), "blue": (0, 0, 1)])
        config.people = InMemoryPeopleStore()
        config.makeEmbedding = { _ in CountingBackend() }
        config.downloader = CannedDownloader()
        config.places = FixedPlaceNames()
        config.textReader = FixedTextReader(text: nil)
        config.makeScreenshotLabeler = { _ in FixedCategoryLabeler() }
        config.makePhotoLabeler = { FixedCategoryLabeler() }
        config.publishableKey = key
        config.licenseTransport = transport
        let license = LicenseClient(
            key: config.publishableKey, directory: directory, transport: config.licenseTransport, environment: { .app("day.pool.example") },
            endpoint: endpoint)
        return (PhotoIndex(config: config, license: license), license)
    }

    @Test(arguments: [LicenseCheckTests.key, LicenseCheckTests.olderKey]) @available(macOS 26, iOS 26, visionOS 26, *)
    func aKeyedAppChecksOnceWithTheContractsBodyAndSearchIsUnchanged(_ key: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = try await StandIn.start()
        defer { server.stop() }
        let (photos, license) = index(endpoint: server.endpoint, key: key)
        #expect(await photos.licenseStatus == .waiting)
        #expect(server.requests.isEmpty)

        #expect(try await photos.index().embedded == 2)
        _ = try await photos.search(text: "blue")
        _ = try await photos.interpret("blue")
        await license.settled()
        #expect(server.requests.count == 1)
        #expect(server.refusals.isEmpty)
        #expect(await photos.licenseStatus == .licensed(.free, month: StandIn.month))

        // Another index on the same folder, as after a relaunch: nothing more this month.
        let (again, relaunched) = index(endpoint: server.endpoint, key: key)
        _ = try await again.search(text: "red")
        await relaunched.settled()
        #expect(server.requests.count == 1)
    }

    /// The server holds the check unanswered; the search returns while the client still waits for it.
    @Test(.timeLimit(.minutes(1))) @available(macOS 26, iOS 26, visionOS 26, *) func searchNeverWaitsForAServerThatHangs() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = try await StandIn.start(hangs: true)
        defer { server.stop() }
        let photos = index(endpoint: server.endpoint).photos
        #expect(try await photos.index().embedded == 2)
        await server.firstRequest()
        _ = try await photos.search(text: "blue")
        #expect(!server.clientGaveUp)
        #expect(await photos.licenseStatus == .waiting)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func withoutAKeyNothingIsSent() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = Refusing()
        let (photos, license) = index(endpoint: LicenseClient.endpoint, transport: transport, key: nil)
        _ = try await photos.index()
        _ = try await photos.search(text: "blue")
        await license.settled()
        #expect(transport.sent.withLock { $0 } == 0)
        #expect(await photos.licenseStatus == .off(.noKey))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theStandardSetupNeverChecksInThisTestRun() async {
        let photos = PhotoIndex(config: {
            var config = PoolConfig.testing(directory: directory)
            config.publishableKey = Self.key
            return config
        }())
        // A Debug build under `swift test`; under `swift test -c release` the runner is no app. Never "no key": the key arrived.
        let status = await photos.licenseStatus
        guard case .off(let reason) = status, reason != .noKey else { Issue.record("The standard setup gave \(status)."); return }
    }
}

/// Counts what it is asked to send and sends nothing.
final class Refusing: LicenseTransport {
    let sent = Mutex(0)

    func send(_ request: URLRequest) async throws(LicenseTransportError) -> LicenseReply {
        sent.withLock { $0 += 1 }
        throw .failed("offline")
    }
}

/// The platform's `POST /api/license/check` as far as a client can see it: JSON only, a `pool_pk_` or `pk_live_` bearer key, a body of
/// exactly `appId` (1 to 155 characters of letters, digits, dots and dashes) and `device` (16 to 128 characters).
final class StandIn: Sendable {
    static var month: String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month], from: Date())
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }

    private let listener: NWListener
    private let hangs: Bool
    private let seen = Mutex<(requests: [String], refusals: [String])>(([], []))
    private let arrivals = AsyncStream.makeStream(of: Void.self)
    let endpoint: URL

    /// Returns once a request has arrived.
    func firstRequest() async {
        for await _ in arrivals.stream { break }
    }

    var requests: [String] { seen.withLock { $0.requests } }
    /// A client closed a connection the stand-in was holding: it stopped waiting for the answer.
    var clientGaveUp: Bool { gaveUp.withLock { $0 } }
    private let gaveUp = Mutex(false)
    var refusals: [String] { seen.withLock { $0.refusals } }

    private init(listener: NWListener, port: UInt16, hangs: Bool) {
        self.listener = listener
        self.hangs = hangs
        endpoint = URL(string: "http://127.0.0.1:\(port)/api/license/check")!
    }

    static func start(hangs: Bool = false) async throws -> StandIn {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let ready = AsyncStream<UInt16?>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.continuation.yield(listener.port?.rawValue)
            case .failed, .cancelled: ready.continuation.yield(nil)
            default: break
            }
        }
        let holder = Mutex<StandIn?>(nil)
        listener.newConnectionHandler = { connection in holder.withLock { $0 }?.serve(connection) }
        listener.start(queue: .global())
        var port: UInt16?
        for await value in ready.stream {
            port = value
            break
        }
        let server = StandIn(listener: listener, port: try #require(port), hangs: hangs)
        holder.withLock { $0 = server }
        return server
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global())
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, done, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.complete(buffer) {
                seen.withLock { $0.requests.append(request.head) }
                arrivals.continuation.yield()
                guard !hangs else { return held(connection) }
                let (status, body) = answer(request)
                if status != 200 { seen.withLock { $0.refusals.append(body) } }
                let date = DateFormatter.http.string(from: Date())
                let head = "HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nDate: \(date)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
            } else if done || error != nil {
                connection.cancel()
            } else {
                read(connection, buffer: buffer)
            }
        }
    }

    /// Reads on until the client closes the connection it is kept waiting on.
    private func held(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [self] _, _, done, error in
            guard done || error != nil else { return held(connection) }
            gaveUp.withLock { $0 = true }
            connection.cancel()
        }
    }

    private static func complete(_ buffer: Data) -> (head: String, body: Data)? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        let length = head.split(separator: "\r\n").compactMap { line -> Int? in
            let parts = line.split(separator: ":", maxSplits: 1)
            return parts.count == 2 && parts[0].lowercased() == "content-length" ? Int(parts[1].trimmingCharacters(in: .whitespaces)) : nil
        }.first ?? 0
        let body = buffer[end.upperBound...]
        return body.count >= length ? (head, Data(body.prefix(length))) : nil
    }

    private func answer(_ request: (head: String, body: Data)) -> (Int, String) {
        let lines = request.head.split(separator: "\r\n").map(String.init)
        func header(_ name: String) -> String? {
            lines.dropFirst().first { $0.lowercased().hasPrefix(name.lowercased() + ":") }.map { String($0.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces) }
        }
        guard lines.first?.hasPrefix("POST /api/license/check ") == true else { return (404, #"{"error":"not_found"}"#) }
        guard header("Content-Type")?.hasPrefix("application/json") == true else { return (415, #"{"error":"unsupported_media_type"}"#) }
        guard let bearer = header("Authorization"), bearer.hasPrefix("Bearer pool_pk_") || bearer.hasPrefix("Bearer pk_live_") else { return (401, #"{"error":"invalid_key"}"#) }
        guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any], Set(object.keys) == ["appId", "device"],
              let appID = object["appId"] as? String, let device = object["device"] as? String,
              (1...155).contains(appID.count), appID.range(of: #"^[A-Za-z0-9][A-Za-z0-9.-]*$"#, options: .regularExpression) != nil,
              (16...128).contains(device.count)
        else { return (400, #"{"error":"invalid_request"}"#) }
        return (200, #"{"licensed":true,"plan":"free"}"#)
    }
}

extension DateFormatter {
    static var http: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }
}
