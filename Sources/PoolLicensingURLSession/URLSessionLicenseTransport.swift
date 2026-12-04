public import Foundation
@_spi(PoolCLI) public import PoolLicensing

/// Sends the License Check through a session of its own: no cookies, no cache, no redirects, a short timeout, and
/// no request while Low Data Mode is on.
@_spi(PoolCLI) public struct URLSessionLicenseTransport: LicenseTransport {
    static let timeout: TimeInterval = 10
    /// The server's answer is a few dozen bytes; more is not read.
    static let largestBody = 4 * 1024

    private let session: URLSession

    /// The one session every transport made this way shares.
    public init() {
        session = Self.shared
    }

    /// A session made from `configuration` with the same settings laid over it, for a protocol stub in tests.
    package init(configuration: URLSessionConfiguration) {
        session = URLSession(configuration: Self.shaped(configuration))
    }

    private static let shared = URLSession(configuration: shaped(.ephemeral))

    static func shaped(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 5
        configuration.waitsForConnectivity = false
        configuration.allowsConstrainedNetworkAccess = false
        return configuration
    }

    public func send(_ request: URLRequest) async throws(LicenseTransportError) -> LicenseReply {
        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do { (bytes, response) = try await session.bytes(for: request, delegate: RefuseRedirects.shared) } catch { throw .failed(error.localizedDescription) }
        guard let http = response as? HTTPURLResponse else { throw .failed("Not an HTTP answer.") }
        var body = Data()
        do {
            for try await byte in bytes {
                body.append(byte)
                if body.count >= Self.largestBody { break }
            }
        } catch {
            throw .failed(error.localizedDescription)
        }
        var headers: [String: String] = [:]
        for case (let name as String, let value as String) in http.allHeaderFields { headers[name] = value }
        return LicenseReply(status: http.statusCode, headers: headers, body: body)
    }
}

/// The route never redirects: a redirect ends the request with its own 3xx, which the check treats as no answer.
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = RefuseRedirects()

    // The completion-handler form: Swift 6.4.2 crashes emitting the Objective-C thunk of the async one.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
