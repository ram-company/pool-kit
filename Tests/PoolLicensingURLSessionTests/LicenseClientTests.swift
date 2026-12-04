import Darwin
import Foundation
@_spi(PoolCLI) import PoolLicensing
@_spi(PoolCLI) @testable import PoolLicensingURLSession
import Testing

/// Every network rule of the License Check, through the client, an injected clock and a fake transport.
@Suite struct LicenseClientTests {
    let directory = temporaryDirectory()
    let clock = TestClock(midNovember)
    let lines = Lines()

    func client(
        _ transport: FakeTransport, key: String? = MadeUpKey.first, environment: LicenseEnvironment = .app("day.pool.example")
    ) -> LicenseClient {
        LicenseClient(
            key: key, directory: directory, transport: transport, environment: { environment }, now: { [clock] in clock.now }, log: lines.log)
    }

    func use(_ client: LicenseClient) async {
        client.noteUse()
        await client.settled()
    }

    // MARK: When it never sends

    @Test(arguments: [nil, "", "  \n"])
    func noKeyNeverSends(_ key: String?) async {
        let transport = FakeTransport(FakeTransport.licensed())
        let client = client(transport, key: key, environment: LicenseEnvironment(off: .debugBuild, appID: "day.pool.example"))
        await use(client)
        clock.advance(40 * day)
        await use(client)
        #expect(transport.count == 0)
        #expect(await client.status == .off(.noKey))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: LicenseFile.fileName).path))
    }

    /// The only test with a shipping app and no key, since the warning is once per process.
    @Test func aShippingAppWithoutAKeyWarnsOnceAndSendsNothing() async {
        let transport = FakeTransport(FakeTransport.licensed())
        let reader = client(transport, key: nil)
        #expect(await reader.status == .off(.noKey))
        #expect(lines.all.isEmpty)
        for key in [nil, " "] {
            let client = client(transport, key: key)
            await use(client)
            #expect(await client.status == .off(.noKey))
        }
        #expect(transport.count == 0)
        #expect(lines.all.count == 1)
        #expect(lines.all.first?.contains("publishableKey") == true)
    }

    @Test(arguments: [LicenseStatus.Off.debugBuild, .simulator, .tests, .notAnApp])
    func offProcessesNeverSend(_ reason: LicenseStatus.Off) async {
        let transport = FakeTransport(FakeTransport.licensed())
        let client = client(transport, environment: LicenseEnvironment(off: reason, appID: "day.pool.example"))
        await use(client)
        #expect(transport.count == 0)
        #expect(await client.status == .off(reason))
    }

    @Test func malformedKeyIsRefusedLocallyWithOneRedactedLine() async {
        let transport = FakeTransport(FakeTransport.licensed())
        let text = MadeUpKey.first + "x"
        let client = client(transport, key: text)
        await use(client)
        await use(client)
        #expect(transport.count == 0)
        #expect(await client.status == .refused(.malformedKey))
        #expect(lines.all.count == 1)
        #expect(lines.all.allSatisfy { !$0.contains(text) && !$0.contains(String(repeating: "B", count: 16)) })
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: LicenseFile.fileName).path))
    }

    @Test func anAppIDTheServerRefusesIsSaidOnceAndNeverSent() async {
        let transport = FakeTransport(FakeTransport.licensed())
        let client = client(transport, environment: LicenseEnvironment(off: .invalidAppID, appID: "my tool"))
        await use(client)
        await use(client)
        #expect(transport.count == 0)
        #expect(await client.status == .off(.invalidAppID))
        #expect(lines.all.count == 1)
        #expect(lines.all.first?.contains("appID") == true)
    }

    // MARK: The first request

    @Test func makingTheClientOrReadingItsStatusSendsNothing() async {
        let transport = FakeTransport(FakeTransport.licensed())
        let client = client(transport)
        #expect(await client.status == .waiting)
        #expect(transport.count == 0)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: LicenseFile.fileName).path))
        await use(client)
        #expect(transport.count == 1)
    }

    @Test func noteUseReturnsWhileTheServerHangs() async {
        let transport = FakeTransport(.hang)
        let client = client(transport)
        client.noteUse()
        client.noteUse()
        #expect(await client.status == .waiting)
        transport.release()
        await client.settled()
        #expect(transport.count == 1)
    }

    @Test func requestCarriesExactlyTheContractsFields() async throws {
        let transport = FakeTransport(FakeTransport.licensed())
        await use(client(transport))
        let request = try #require(transport.requests.first)
        #expect(request.url == LicenseClient.endpoint)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(MadeUpKey.first)")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "PoolKit")
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.httpShouldHandleCookies == false)
        let object = try fields(request)
        #expect(Set(object.keys) == ["appId", "device"])
        #expect(object["appId"] == "day.pool.example")
        let device = try #require(object["device"])
        #expect((16...128).contains(device.count))
    }

    @Test func theInstallIDIsMadeOnceAndKept() async throws {
        let transport = FakeTransport(FakeTransport.status(503))
        await use(client(transport))
        clock.advance(day)
        await use(client(transport))
        let devices = try transport.requests.map { request in
            try fields(request)["device"]
        }
        #expect(devices.count == 2)
        #expect(devices[0] == devices[1])
        let file = try String(contentsOf: directory.appending(path: LicenseFile.fileName), encoding: .utf8)
        #expect(!file.contains(MadeUpKey.first))
    }

    @Test(arguments: [(FakeTransport.Answer.failure, "offline"), (FakeTransport.status(500), "HTTP 500")])
    func anAnswerItCannotUseIsLoggedWithItsCauseAndNeverTheKey(_ answer: FakeTransport.Answer, cause: String) async {
        await use(client(FakeTransport(answer)))
        #expect(lines.all.count == 1)
        #expect(lines.all.first?.contains(cause) == true)
        #expect(lines.all.allSatisfy { !$0.contains(MadeUpKey.first) })
    }

    // MARK: How often

    @Test(arguments: [FakeTransport.Answer.failure, FakeTransport.status(500), FakeTransport.status(429), FakeTransport.status(400)])
    func oneAttemptPerRollingDayWhateverTheOutcome(_ answer: FakeTransport.Answer) async {
        let transport = FakeTransport(answer)
        let client = client(transport)
        await use(client)
        clock.advance(day - 1)
        await use(client)
        #expect(transport.count == 1)
        #expect(await client.status == .waiting)
        clock.advance(1)
        await use(client)
        #expect(transport.count == 2)
    }

    @Test func afterALicenceNothingIsSentUntilTheServersMonthChanges() async {
        let transport = FakeTransport(FakeTransport.licensed(date: "Sun, 15 Nov 2026 12:00:00 GMT"))
        let client = client(transport)
        await use(client)
        #expect(await client.status == .licensed(.free, month: "2026-11"))
        clock.advance(2 * day)
        await use(client)
        clock.set(midNovember + 15.5 * day - 1)  // 2026-11-30 23:59:59
        await use(client)
        #expect(transport.count == 1)
        clock.set(midNovember + 15.5 * day)  // 2026-12-01 00:00:00
        await use(client)
        #expect(transport.count == 2)
    }

    @Test func theMonthComesFromTheServersDateNotTheDevice() async {
        clock.set(midNovember + 18 * day)  // the device says 3 December
        let transport = FakeTransport(FakeTransport.licensed("billed", date: "Mon, 30 Nov 2026 23:00:00 GMT"))
        let client = client(transport)
        await use(client)
        #expect(await client.status == .licensed(.billed, month: "2026-11"))
        clock.advance(day - 1)
        await use(client)
        #expect(transport.count == 1)
        clock.advance(1)
        await use(client)
        #expect(transport.count == 2)
    }

    @Test func aPlanThisVersionDoesNotKnowIsStillALicence() async {
        let transport = FakeTransport(FakeTransport.licensed("enterprise", date: "Sun, 15 Nov 2026 12:00:00 GMT"))
        let client = client(transport)
        await use(client)
        #expect(await client.status == .licensed(LicensePlan(rawValue: "enterprise"), month: "2026-11"))
        clock.advance(3 * day)
        await use(client)
        #expect(transport.count == 1)
    }

    @Test(arguments: [(401, "invalid_key", LicenseStatus.Refusal.invalidKey), (403, "wrong_app", .wrongApp)])
    func aRefusedKeyIsNeverSentAgainUntilItChanges(status: Int, code: String, refusal: LicenseStatus.Refusal) async {
        let transport = FakeTransport(FakeTransport.refused(status, code), FakeTransport.licensed())
        let client = client(transport)
        await use(client)
        #expect(await client.status == .refused(refusal))
        clock.advance(2 * day)
        await use(client)
        clock.advance(40 * day)
        await use(client)
        #expect(transport.count == 1)
        #expect(await self.client(transport).status == .refused(refusal))

        let changed = self.client(transport, key: MadeUpKey.second)
        #expect(await changed.status == .waiting)
        await use(changed)
        #expect(transport.count == 2)
        #expect(transport.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer \(MadeUpKey.second)")
        #expect(await changed.status == .licensed(.free, month: "2026-12"))
        // The file now names the new key; the client that was refused still says why it never sends.
        #expect(await client.status == .refused(refusal))
        #expect(lines.all.allSatisfy { !$0.contains(MadeUpKey.first) && !$0.contains(MadeUpKey.second) })
    }

    @Test(.timeLimit(.minutes(1))) func aRefusalThatArrivesAfterAnotherKeyTookTheFileStillHolds() async {
        let transport = FakeTransport(.held(FakeTransport.refused(401, "invalid_key")))
        let refused = client(transport)
        refused.noteUse()
        await transport.firstRequest()
        // Another index of the app, with a new key, claims the file while the first key's answer is on its way.
        let replacement = client(transport, key: MadeUpKey.second)
        await use(replacement)
        transport.release()
        await refused.settled()
        #expect(await refused.status == .refused(.invalidKey))
        clock.advance(2 * day)
        await use(refused)
        #expect(transport.count == 1)
    }

    @Test func aNewKeyStillWaitsADayAfterTheLastAttempt() async {
        let transport = FakeTransport(FakeTransport.refused(401, "invalid_key"))
        await use(client(transport))
        clock.advance(day - 1)
        await use(client(transport, key: MadeUpKey.second))
        #expect(transport.count == 1)
    }

    @Test(arguments: [401, 403])
    func aRefusalWithoutTheServersCodeIsNotARefusal(_ status: Int) async {
        let transport = FakeTransport(.reply(LicenseReply(status: status, body: Data("<html>Sign in to the Wi-Fi</html>".utf8))))
        let client = client(transport)
        await use(client)
        #expect(await client.status == .waiting)
        clock.advance(day)
        await use(client)
        #expect(transport.count == 2)
    }

    @Test(arguments: ["259200", "Wed, 18 Nov 2026 12:00:00 GMT"])
    func retryAfterLongerThanADayIsHonoured(_ retryAfter: String) async {
        let transport = FakeTransport(FakeTransport.status(503, retryAfter: retryAfter))
        let client = client(transport)
        await use(client)
        clock.advance(3 * day - 1)
        await use(client)
        #expect(transport.count == 1)
        clock.advance(1)
        await use(client)
        #expect(transport.count == 2)
    }

    @Test func retryAfterShorterThanADayStillWaitsADay() async {
        let transport = FakeTransport(FakeTransport.status(429, retryAfter: "60"))
        let client = client(transport)
        await use(client)
        clock.advance(day - 1)
        await use(client)
        #expect(transport.count == 1)
    }

    @Test func anEndlessRetryAfterStopsAtThirtyDays() async {
        let transport = FakeTransport(FakeTransport.status(503, retryAfter: "999999999"))
        let client = client(transport)
        await use(client)
        clock.advance(30 * day)
        await use(client)
        #expect(transport.count == 2)
    }

    @Test func aClockMovedBackOnlyDelays() async {
        let transport = FakeTransport(FakeTransport.status(503))
        let client = client(transport)
        await use(client)
        clock.advance(-10 * day)
        await use(client)
        #expect(transport.count == 1)
        clock.advance(day - 1)
        await use(client)
        #expect(transport.count == 1)
        clock.advance(1)
        await use(client)
        #expect(transport.count == 2)
    }

    // MARK: Many callers, many clients, one install

    @Test func usesAtOnceSendOnce() async {
        let transport = FakeTransport(.hang)
        let client = client(transport)
        await withTaskGroup { group in
            for _ in 0..<50 { group.addTask { client.noteUse() } }
        }
        transport.release()
        await client.settled()
        #expect(transport.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func clientsOnOneFolderSendOnceAndShareTheInstall() async throws {
        let transport = FakeTransport(.hang)
        let clients = (0..<8).map { _ in client(transport) }
        await withTaskGroup { group in
            for client in clients { group.addTask { client.noteUse() } }
        }
        await transport.firstRequest()
        transport.release()
        for client in clients { await client.settled() }
        #expect(transport.count == 1)
        clock.advance(day)
        await use(clients[3])
        try #require(transport.count == 2)
        let devices = try transport.requests.map { try fields($0)["device"] }
        #expect(devices[0] != nil && devices[0] == devices[1])
    }

    @Test func anotherCheckerHoldingTheFileMeansNoRequest() async throws {
        let transport = FakeTransport(FakeTransport.licensed())
        let lock = open(directory.appending(path: "license.json.lock").path, O_RDWR | O_CREAT, 0o600)
        #expect(flock(lock, LOCK_EX) == 0)
        let client = client(transport)
        await use(client)
        #expect(transport.count == 0)
        close(lock)
        clock.advance(LicenseClient.busyRetry)
        await use(client)
        #expect(transport.count == 1)
    }

    @Test func aFileItCannotReadIsNeverReplaced() async throws {
        let file = directory.appending(path: LicenseFile.fileName)
        try Data("{\"version\":2}".utf8).write(to: file)
        let transport = FakeTransport(FakeTransport.licensed())
        await use(client(transport))
        #expect(transport.count == 0)
        #expect(try Data(contentsOf: file) == Data("{\"version\":2}".utf8))
    }

    @Test(.timeLimit(.minutes(1))) func aClientThatFoundACheckRunningReadsItsOutcome() async {
        let transport = FakeTransport(.held(FakeTransport.licensed(date: "Sun, 15 Nov 2026 12:00:00 GMT")))
        let first = client(transport)
        let second = client(transport)
        first.noteUse()
        await transport.firstRequest()
        await use(second)
        #expect(await second.status == .waiting)
        transport.release()
        await first.settled()
        #expect(transport.count == 1)
        let firstStatus = await first.status
        #expect(firstStatus == .licensed(.free, month: "2026-11"))
        #expect(await second.status == firstStatus)
    }

    @Test func statusComesFromTheFileWithoutARequest() async {
        let transport = FakeTransport(FakeTransport.licensed(date: "Sun, 15 Nov 2026 12:00:00 GMT"))
        await use(client(transport))
        let later = client(transport)
        #expect(await later.status == .licensed(.free, month: "2026-11"))
        #expect(transport.count == 1)
    }

    @Test func theFileIsExcludedFromBackup() async throws {
        let transport = FakeTransport(FakeTransport.status(503))
        let client = client(transport)
        await use(client)
        clock.advance(day)
        await use(client)
        let values = try directory.appending(path: LicenseFile.fileName).resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }
}
