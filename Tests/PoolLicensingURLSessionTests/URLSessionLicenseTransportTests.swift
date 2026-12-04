import Foundation
@_spi(PoolCLI) import PoolLicensing
@_spi(PoolCLI) @testable import PoolLicensingURLSession
import Synchronization
import Testing

@Suite(.serialized) struct URLSessionLicenseTransportTests {
    @Test func itsSessionKeepsNoCookiesNoCacheAndWaitsForNothing() {
        let configuration = URLSessionLicenseTransport.shaped(.default)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.httpCookieAcceptPolicy == .never)
        #expect(configuration.urlCache == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(configuration.timeoutIntervalForRequest <= 10)
        #expect(configuration.timeoutIntervalForResource <= 15)
        #expect(configuration.waitsForConnectivity == false)
        #expect(configuration.allowsConstrainedNetworkAccess == false)
    }

    @Test func returnsTheStatusHeadersAndAtMostFourKilobytes() async throws {
        Stub.answer.withLock {
            $0 = (HTTPURLResponse(url: URL(string: "https://example.test/check")!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "120"])!,
                  Data(repeating: 65, count: 64 * 1024), nil)
        }
        let reply = try await transport().send(URLRequest(url: URL(string: "https://example.test/check")!))
        #expect(reply.status == 503)
        #expect(reply.header("retry-after") == "120")
        #expect(reply.body.count <= URLSessionLicenseTransport.largestBody)
    }

    @Test func aRedirectIsNotFollowed() async throws {
        Stub.answer.withLock {
            $0 = (HTTPURLResponse(url: URL(string: "https://example.test/check")!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://elsewhere.test/"])!,
                  Data(), URLRequest(url: URL(string: "https://elsewhere.test/")!))
        }
        Stub.seen.withLock { $0 = [] }
        let reply = try await transport().send(URLRequest(url: URL(string: "https://example.test/check")!))
        #expect(reply.status == 302)
        #expect(Stub.seen.withLock { $0 } == ["example.test"])
    }

    @Test func noAnswerIsATransportFailure() async {
        Stub.answer.withLock { $0 = nil }
        await #expect(throws: LicenseTransportError.self) {
            try await transport().send(URLRequest(url: URL(string: "https://example.test/check")!))
        }
    }

    private func transport() -> URLSessionLicenseTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        return URLSessionLicenseTransport(configuration: configuration)
    }
}

/// Answers every request with `answer`; with a redirect, offers it first.
final class Stub: URLProtocol, @unchecked Sendable {
    static let answer = Mutex<(response: HTTPURLResponse, body: Data, redirect: URLRequest?)?>(nil)
    static let seen = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.withLock { $0.append(request.url?.host() ?? "") }
        guard let answer = Self.answer.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        if let redirect = answer.redirect {
            client?.urlProtocol(self, wasRedirectedTo: redirect, redirectResponse: answer.response)
        }
        client?.urlProtocol(self, didReceive: answer.response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
