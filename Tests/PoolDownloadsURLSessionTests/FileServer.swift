import Foundation
import Network
import Synchronization
import Testing

/// A file server on 127.0.0.1 that answers byte ranges, so a download can be cut and carried on, and
/// that a test tells how far to send each path's body.
final class FileServer: Sendable {
    enum Answer: Sendable {
        case whole
        /// Sends this many bytes of the body, then keeps the connection open and sends no more.
        case hold(after: Int)
        /// Sends this many bytes of the body, then closes the connection.
        case cut(after: Int)
        case missing
    }

    struct Request: Sendable {
        var path: String
        var range: String?
    }

    private struct State {
        var bodies: [String: Data] = [:]
        var answers: [String: Answer] = [:]
        var requests: [Request] = []
        var held: [(connection: NWConnection, rest: Data)] = []
        /// Paths answered only once another path's body is held part-way.
        var afterHold: Set<String> = []
        var waitingForHold: [@Sendable () -> Void] = []
        var holds = 0
        var isReleased = false
    }

    private let listener: NWListener
    private let state = Mutex(State())
    private let arrivals = AsyncStream.makeStream(of: Request.self)
    private let sent = AsyncStream.makeStream(of: Void.self)
    let port: UInt16

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    static func start(port: UInt16? = nil) async throws -> FileServer {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        let listener = try NWListener(using: parameters)
        let ready = AsyncStream<UInt16?>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.continuation.yield(listener.port?.rawValue)
            case .failed, .cancelled: ready.continuation.yield(nil)
            default: break
            }
        }
        let holder = Mutex<FileServer?>(nil)
        listener.newConnectionHandler = { connection in holder.withLock { $0 }?.serve(connection) }
        listener.start(queue: .global())
        var bound: UInt16?
        for await value in ready.stream {
            bound = value
            break
        }
        let server = FileServer(listener: listener, port: try #require(bound))
        holder.withLock { $0 = server }
        return server
    }

    func stop() {
        listener.cancel()
        for held in state.withLock({ $0.held }) { held.connection.cancel() }
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)/\(path)")! }

    func serve(_ path: String, _ body: Data, answer: Answer = .whole, afterHold: Bool = false) {
        state.withLock { state in
            state.bodies["/" + path] = body
            state.answers["/" + path] = answer
            if afterHold { state.afterHold.insert("/" + path) } else { state.afterHold.remove("/" + path) }
        }
    }

    var requests: [Request] { state.withLock { $0.requests } }

    /// Returns once `count` requests have arrived since the server started.
    func requests(count: Int) async {
        var seen = 0
        for await _ in arrivals.stream {
            seen += 1
            if seen >= count { break }
        }
    }

    /// Returns once `count` bodies have been sent to their end.
    func closed(count: Int) async {
        var seen = 0
        for await _ in sent.stream {
            seen += 1
            if seen >= count { break }
        }
    }

    private func finish(_ connection: NWConnection, with content: Data) {
        connection.send(content: content, completion: .contentProcessed { [sent] _ in
            connection.cancel()
            sent.continuation.yield()
        })
    }

    /// Sends the rest of every body held part-way, also of one whose first part is still on its way out.
    func release() {
        let held = state.withLock { state in
            state.isReleased = true
            defer { state.held = [] }
            return state.held
        }
        for (connection, rest) in held { finish(connection, with: rest) }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global())
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, done, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                answer(String(decoding: buffer[..<end.lowerBound], as: UTF8.self), on: connection)
            } else if done || error != nil {
                connection.cancel()
            } else {
                read(connection, buffer: buffer)
            }
        }
    }

    private func answer(_ head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        let range = lines.first { $0.lowercased().hasPrefix("range:") }?.split(separator: ":", maxSplits: 1).last
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let request = Request(path: path, range: range)
        let respond: @Sendable () -> Void = { [self] in send(request, on: connection) }
        let now = state.withLock { state in
            state.requests.append(request)
            guard state.afterHold.contains(path), state.holds == 0 else { return true }
            state.waitingForHold.append(respond)
            return false
        }
        arrivals.continuation.yield(request)
        if now { respond() }
    }

    private func send(_ request: Request, on connection: NWConnection) {
        let (body, answer) = state.withLock { ($0.bodies[request.path], $0.answers[request.path] ?? .missing) }
        guard let body, !isMissing(answer) else {
            let head = "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\n"
            return connection.send(content: Data((head + "not found").utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
        // `bytes=N-`, the only form a resumed download asks for.
        let offset = request.range.flatMap { Int($0.dropFirst("bytes=".count).dropLast()) } ?? 0
        let part = body.dropFirst(offset)
        var head = offset > 0
            ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(offset)-\(body.count - 1)/\(body.count)\r\n"
            : "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: application/octet-stream\r\nContent-Length: \(part.count)\r\nAccept-Ranges: bytes\r\n"
        head += "ETag: \"\(body.count)-\(body.first ?? 0)\"\r\nLast-Modified: Tue, 01 Dec 2026 00:00:00 GMT\r\nConnection: close\r\n\r\n"
        switch answer {
        case .whole, .missing:
            finish(connection, with: Data(head.utf8) + part)
        case .cut(let count):
            connection.send(content: Data(head.utf8) + part.prefix(count), completion: .contentProcessed { _ in connection.cancel() })
        case .hold(let count):
            connection.send(content: Data(head.utf8) + part.prefix(count), completion: .contentProcessed { [self] _ in
                let rest = Data(part.dropFirst(count))
                let (waiting, isReleased) = state.withLock { state in
                    if !state.isReleased { state.held.append((connection, rest)) }
                    state.holds += 1
                    defer { state.waitingForHold = [] }
                    return (state.waitingForHold, state.isReleased)
                }
                if isReleased { finish(connection, with: rest) }
                for respond in waiting { respond() }
            })
        }
    }

    private func isMissing(_ answer: Answer) -> Bool {
        if case .missing = answer { return true }
        return false
    }
}
