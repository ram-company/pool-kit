import Foundation
@_spi(PoolCLI) import PoolLicensing
@_spi(PoolCLI) @testable import PoolLicensingURLSession
import Testing

@Suite struct LicenseStateTests {
    @Test func aReplyOnlySettlesTheAttemptItAnswers() {
        let at = midNovember
        let newer = LicenseState.sent(at: at + day)
        #expect(newer.next(.reply(.refused(.invalidKey), at: at, now: at + 1)).state == newer)
        let settled = LicenseState.sent(at: at).next(.reply(.refused(.invalidKey), at: at, now: at + 1)).state
        #expect(settled == .refused(reason: .invalidKey, at: at))
    }

    @Test func aLicenceLastsUntilTheServersNextMonth() throws {
        let server = try #require(HTTPDate.parse("Mon, 30 Nov 2026 23:00:00 GMT"))
        let device = midNovember
        let state = LicenseState.sent(at: device).next(.reply(.licensed(.free, serverDate: server), at: device, now: device)).state
        #expect(state == .licensed(plan: .free, month: "2026-11", at: device, until: device + 3600))
        #expect(state.due == device + day)
    }

    @Test func aClockMovedBackKeepsTheWholeWaitFromTheNewNow() {
        let at = midNovember
        let licensed = LicenseState.licensed(plan: .free, month: "2026-11", at: at, until: at + 15 * day)
        let rewound = at - 10 * day
        let (state, send) = licensed.next(.use(now: rewound))
        #expect(!send)
        #expect(state.due == rewound + 15 * day)
    }

    @Test func aReplyAcrossAMonthsEndLicensesTheEarlierMonthAndChecksTheNextADayLater() throws {
        let server = try #require(HTTPDate.parse("Tue, 01 Dec 2026 00:00:01 GMT"))
        let sent = midNovember
        let answered = sent + 3
        let state = LicenseState.sent(at: sent).next(.reply(.licensed(.free, serverDate: server), at: sent, now: answered)).state
        guard case .licensed(_, let month, _, _) = state else { Issue.record("Not licensed: \(state)"); return }
        #expect(month == "2026-11")
        #expect(state.due == sent + day)
    }

    @Test(arguments: [
        ("Thu, 31 Dec 2026 23:59:59 GMT", "2026-12", "Fri, 01 Jan 2027 00:00:00 GMT"),
        ("Sun, 01 Feb 2026 00:00:00 GMT", "2026-02", "Sun, 01 Mar 2026 00:00:00 GMT"),
    ])
    func months(_ date: String, month: String, next: String) throws {
        let date = try #require(HTTPDate.parse(date))
        #expect(LicenseState.month(of: date) == month)
        #expect(LicenseState.startOfNextMonth(after: date) == HTTPDate.parse(next))
    }

    @Test func readsTheContractsAnswers() {
        let now = midNovember
        let ok = LicenseReply(status: 200, headers: ["date": "Sun, 15 Nov 2026 12:00:00 GMT"], body: Data(#"{"licensed":true,"plan":"over_free_tier"}"#.utf8))
        #expect(LicenseState.Reply(ok, now: now) == .licensed(.overFreeTier, serverDate: midNovember))
        let notLicensed = LicenseReply(status: 200, body: Data(#"{"licensed":false,"plan":"free"}"#.utf8))
        #expect(LicenseState.Reply(notLicensed, now: now) == .unavailable(retryAfter: nil))
        let portal = LicenseReply(status: 200, body: Data("<html></html>".utf8))
        #expect(LicenseState.Reply(portal, now: now) == .unavailable(retryAfter: nil))
        let swapped = LicenseReply(status: 401, body: Data(#"{"error":"wrong_app"}"#.utf8))
        #expect(LicenseState.Reply(swapped, now: now) == .unavailable(retryAfter: nil))
    }
}

@Suite struct LicenseEnvironmentTests {
    let app = URL(filePath: "/Applications/Example.app")

    func evaluate(
        debugBuild: Bool = false, simulator: Bool = false, main: URL? = nil, bundleID: String? = "day.pool.example",
        loaded: [URL] = [], variables: [String: String] = [:]
    ) -> LicenseStatus.Off? {
        LicenseEnvironment.evaluate(
            debugBuild: debugBuild, simulator: simulator, mainBundle: main ?? app, bundleID: bundleID, loadedBundles: loaded, variables: variables
        ).off
    }

    @Test func aShippedAppChecks() {
        #expect(evaluate(loaded: [app, URL(filePath: "/Applications/Example.app/Contents/PlugIns/Share.bundle")]) == nil)
    }

    @Test func eachProcessThatNeverChecksSaysWhy() {
        #expect(evaluate(debugBuild: true) == .debugBuild)
        #expect(evaluate(simulator: true) == .simulator)
        #expect(evaluate(loaded: [URL(filePath: "/tmp/AppTests.xctest")]) == .tests)
        #expect(evaluate(variables: ["XCTestConfigurationFilePath": "/tmp/x.xctestconfiguration"]) == .tests)
        #expect(evaluate(main: URL(filePath: "/usr/local/bin")) == .notAnApp)
        #expect(evaluate(main: URL(filePath: "/Applications/Example.app/PlugIns/Widget.appex")) == .notAnApp)
        #expect(evaluate(bundleID: nil) == .notAnApp)
    }

    /// The server's rule for `appId`: a letter or digit, then letters, digits, dots and dashes, 155 at most.
    @Test(arguments: ["my tool", "-tool", ".tool", "tool_1", "tööl", String(repeating: "a", count: 156)])
    func anAppIDTheServerRefusesIsNeverSent(_ appID: String) {
        let tool = LicenseEnvironment.evaluate(
            debugBuild: false, simulator: false, mainBundle: URL(filePath: "/usr/local/bin"), bundleID: nil, override: appID, loadedBundles: [],
            variables: [:])
        #expect(tool.off == .invalidAppID)
        #expect(evaluate(bundleID: appID) == .invalidAppID)
    }

    @Test(arguments: ["a", "Day.Pool.tool-2", String(repeating: "a", count: 155)])
    func anAppIDTheServerAcceptsChecks(_ appID: String) {
        #expect(evaluate(bundleID: appID) == nil)
    }

    @Test func anAppIDGivenWithSpacesAroundItIsSentTrimmedAsTheServerReadsIt() {
        let tool = LicenseEnvironment.evaluate(
            debugBuild: false, simulator: false, mainBundle: URL(filePath: "/usr/local/bin"), bundleID: nil, override: "\u{FEFF} day.pool.tool\n",
            loadedBundles: [], variables: [:])
        #expect(tool == LicenseEnvironment(off: nil, appID: "day.pool.tool"))
    }

    @Test func thisTestRunNeverChecks() {
        #expect(LicenseEnvironment.current().off != nil)
    }

    @Test func theSystemsBundleIdentifierWinsAndTheOverrideNamesOnlyAProcessWithout() {
        let app = LicenseEnvironment.evaluate(
            debugBuild: false, simulator: false, mainBundle: app, bundleID: "Day.Pool.Example", override: "other", loadedBundles: [], variables: [:])
        #expect(app == .app("Day.Pool.Example"))
        let tool = LicenseEnvironment.evaluate(
            debugBuild: false, simulator: false, mainBundle: URL(filePath: "/usr/local/bin"), bundleID: nil, override: "day.pool.tool",
            loadedBundles: [], variables: [:])
        #expect(tool == .app("day.pool.tool"))
        let widget = LicenseEnvironment.evaluate(
            debugBuild: false, simulator: false, mainBundle: URL(filePath: "/A.app/PlugIns/W.appex"), bundleID: nil, override: "day.pool.tool",
            loadedBundles: [], variables: [:])
        #expect(widget.off == .notAnApp)
    }
}
