public import Foundation

/// Sends the License Check's one request. Replace it to route the request through a host's own networking.
@_spi(PoolCLI) public protocol LicenseTransport: Sendable {
    /// Sends `request` and returns the server's answer, whatever its status.
    func send(_ request: URLRequest) async throws(LicenseTransportError) -> LicenseReply
}

/// An HTTP answer.
@_spi(PoolCLI) public struct LicenseReply: Sendable, Hashable {
    public var status: Int
    /// Header names in lower case.
    public private(set) var headers: [String: String]
    public var body: Data

    /// `headers` are matched without regard to case.
    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        self.body = body
    }

    public func header(_ name: String) -> String? { headers[name.lowercased()] }
}

/// Why no answer came: offline, a timeout, TLS. The check tries again a day later.
@_spi(PoolCLI) public enum LicenseTransportError: Error, Sendable, Hashable {
    /// PoolKit logs this text publicly: never put the request or its headers in it.
    case failed(String)
}
