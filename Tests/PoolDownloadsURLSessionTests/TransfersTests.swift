import Foundation
import Network
import PoolDownloads
@testable import PoolDownloadsURLSession
import Synchronization
import Testing

/// The delegate-run transfers behind the background downloader, on a session of this process against a
/// file server on 127.0.0.1. A second `Transfers` over the same folder stands for the app started again.
@Suite(.timeLimit(.minutes(1))) struct TransfersTests {
    let staging = FileManager.default.temporaryDirectory.appending(path: "pool-transfers-\(UUID().uuidString)")
    static let body = Data((0..<(2 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })
    static let half = body.count / 2

    private func transfers() -> Transfers {
        Transfers(staging: staging) { .ephemeral }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func aDownloadArrivesWholeAndSaysItsBytesOnTheWay() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let server = try await FileServer.start()
        defer { server.stop() }
        server.serve("weights.bin", Self.body)
        let transfers = transfers()
        defer { transfers.invalidate() }
        let heard = Mutex<[Int64]>([])
        let (file, status) = try await transfers.download(URLRequest(url: server.url("weights.bin")), policy: .standard) { bytes in
            heard.withLock { $0.append(bytes) }
        }
        #expect(status == 200)
        #expect(try Data(contentsOf: file) == Self.body)
        #expect(heard.withLock { $0.last } == Int64(Self.body.count) && heard.withLock { $0 == $0.sorted() })
        // The file is the caller's: nothing waits under the key for a later download.
        #expect(!exists(transfers.staged(Transfers.key(for: server.url("weights.bin")))))
    }

    @Test func aCancelledDownloadLeavesNoFileAndTheNextRunCarriesOnFromItsBytes() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let server = try await FileServer.start()
        defer { server.stop() }
        let url = server.url("weights.bin"), key = Transfers.key(for: url)
        server.serve("weights.bin", Self.body, answer: .hold(after: Self.half))
        let first = transfers()
        let arrived = AsyncStream.makeStream(of: Int64.self)
        let download = Task { try await first.download(URLRequest(url: url), policy: .standard) { arrived.continuation.yield($0) } }
        for await bytes in arrived.stream where bytes > 0 { break }
        download.cancel()
        await #expect(throws: DownloadError.cancelled) { _ = try await download.value }
        #expect(!exists(first.staged(key)))
        #expect(exists(first.resumeData(key)))
        first.invalidate()

        server.serve("weights.bin", Self.body)
        let second = transfers()
        defer { second.invalidate() }
        let (file, status) = try await second.download(URLRequest(url: url), policy: .standard) { _ in }
        #expect(try Data(contentsOf: file) == Self.body)
        #expect(status == 200)
        let range = try #require(server.requests.last?.range)
        #expect(range.hasPrefix("bytes=") && range != "bytes=0-")
        #expect(!exists(second.resumeData(key)))
    }

    @Test func aConnectionCutPartWayFailsWithNoFileAndTheNextDownloadIsWhole() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let server = try await FileServer.start()
        defer { server.stop() }
        let url = server.url("weights.bin"), key = Transfers.key(for: url)
        server.serve("weights.bin", Self.body, answer: .cut(after: Self.half))
        let transfers = transfers()
        defer { transfers.invalidate() }
        await #expect(throws: DownloadError.self) { _ = try await transfers.download(URLRequest(url: url), policy: .standard) { _ in } }
        #expect(!exists(transfers.staged(key)))
        server.serve("weights.bin", Self.body)
        let (file, _) = try await transfers.download(URLRequest(url: url), policy: .standard) { _ in }
        #expect(try Data(contentsOf: file) == Self.body)
    }

    /// What a download that finished while the app was not running leaves: the next run takes it and asks no server.
    @Test func aFileThatFinishedWithNoOneWaitingIsTakenWithoutAskingAgain() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let server = try await FileServer.start()
        defer { server.stop() }
        let url = server.url("weights.bin")
        let transfers = transfers()
        defer { transfers.invalidate() }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Self.body.write(to: transfers.staged(Transfers.key(for: url)))
        let (file, status) = try await transfers.download(URLRequest(url: url), policy: .standard) { _ in }
        #expect(try Data(contentsOf: file) == Self.body && status == 200)
        #expect(server.requests.isEmpty)
        #expect(!exists(transfers.staged(Transfers.key(for: url))))
    }

    @Test func anAnswerThatIsNoFileComesBackWithItsStatusAndIsNotKept() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let server = try await FileServer.start()
        defer { server.stop() }
        let url = server.url("gone.bin")
        let transfers = transfers()
        defer { transfers.invalidate() }
        let (file, status) = try await transfers.download(URLRequest(url: url), policy: .standard) { _ in }
        try? FileManager.default.removeItem(at: file)
        #expect(status == 404)
        #expect(!exists(transfers.staged(Transfers.key(for: url))))
    }

    @Test func twoCallsForOneAddressShareOneTransferAndEachGetsItsOwnFile() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let server = try await FileServer.start()
        defer { server.stop() }
        let url = server.url("weights.bin")
        server.serve("weights.bin", Self.body, answer: .hold(after: Self.half))
        let transfers = transfers()
        defer { transfers.invalidate() }
        let arrived = AsyncStream.makeStream(of: Int64.self), joined = AsyncStream.makeStream(of: Void.self)
        async let one = transfers.download(URLRequest(url: url), policy: .standard) { arrived.continuation.yield($0) }
        for await bytes in arrived.stream where bytes > 0 { break }
        async let two = transfers.download(URLRequest(url: url), policy: .standard) { _ in joined.continuation.yield() }
        for await _ in joined.stream { break }
        server.release()
        let (first, second) = try await (one, two)
        #expect(try Data(contentsOf: first.file) == Self.body && Data(contentsOf: second.file) == Self.body)
        #expect(first.file != second.file)
        #expect(server.requests.count == 1)
    }

    /// The first caller may move its file at once; the others' copies are made before it gets it.
    @Test func aCallerThatMovesItsFileAtOnceLeavesTheOthersTheirCopies() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let server = try await FileServer.start()
        defer { server.stop() }
        let url = server.url("weights.bin")
        server.serve("weights.bin", Self.body, answer: .hold(after: Self.half))
        let transfers = transfers()
        defer { transfers.invalidate() }
        let arrived = AsyncStream.makeStream(of: Int64.self), joined = AsyncStream.makeStream(of: Void.self)
        let first = Task {
            let (file, _) = try await transfers.download(URLRequest(url: url), policy: .standard) { arrived.continuation.yield($0) }
            try FileManager.default.removeItem(at: file)
        }
        for await bytes in arrived.stream where bytes > 0 { break }
        async let second = transfers.download(URLRequest(url: url), policy: .standard) { _ in joined.continuation.yield() }
        for await _ in joined.stream { break }
        server.release()
        try await first.value
        let copy = try await second
        #expect(try Data(contentsOf: copy.file) == Self.body)
    }

    /// A network the test turns on and off, as the system's path would.
    private final class ManualNetwork: Sendable {
        private let state = Mutex((allows: true, changed: [UUID: Changed]()))

        final class Changed: Sendable {
            let run: @Sendable (Bool) -> Void
            init(_ run: @escaping @Sendable (Bool) -> Void) { self.run = run }
        }

        var watch: Transfers.NetworkWatch {
            { [self] changed in
                let id = UUID(), box = Changed(changed)
                let allows = state.withLock { state in
                    state.changed[id] = box
                    return state.allows
                }
                changed(allows)
                return { [self] in state.withLock { _ = $0.changed.removeValue(forKey: id) } }
            }
        }

        var isWatched: Bool { state.withLock { !$0.changed.isEmpty } }

        func set(_ allows: Bool) {
            let watchers = state.withLock { state in
                state.allows = allows
                return Array(state.changed.values)
            }
            for watcher in watchers { watcher.run(allows) }
        }
    }

    @Test func aTransferThatLosesItsNetworkSaysItWaitsUntilOneIsBackAndTheWatchEndsWithItsListener() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let server = try await FileServer.start()
        defer { server.stop() }
        let url = server.url("weights.bin")
        server.serve("weights.bin", Self.body, answer: .hold(after: Self.half))
        let network = ManualNetwork()
        let transfers = Transfers(staging: staging, network: network.watch) { .ephemeral }
        defer { transfers.invalidate() }
        let heard = AsyncStream.makeStream(of: Bool.self)
        let listening = Task {
            for await waiting in transfers.waitingForNetwork() { heard.continuation.yield(waiting) }
        }
        var waits = heard.stream.makeAsyncIterator()
        #expect(await waits.next() == false)
        // With no transfer running, a lost network leaves nothing waiting.
        network.set(false)
        network.set(true)

        let arrived = AsyncStream.makeStream(of: Int64.self)
        let download = Task { try await transfers.download(URLRequest(url: url), policy: .standard) { arrived.continuation.yield($0) } }
        for await bytes in arrived.stream where bytes > 0 { break }
        network.set(false)
        #expect(await waits.next() == true)
        network.set(true)
        #expect(await waits.next() == false)
        network.set(false)
        #expect(await waits.next() == true)
        server.release()
        let (file, _) = try await download.value
        #expect(try Data(contentsOf: file) == Self.body)
        // The transfer ended: nothing waits, whatever the network.
        #expect(await waits.next() == false)

        #expect(network.isWatched)
        listening.cancel()
        await listening.value
        #expect(!network.isWatched)
    }

    /// A listener's cancellation holds its task's lock while it takes the transfers' lock, as the network changes.
    @Test(.timeLimit(.minutes(1))) func listenersThatLeaveAsTheNetworkChangesNeverStopTheTransfers() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let server = try await FileServer.start()
        defer { server.stop() }
        let url = server.url("weights.bin")
        server.serve("weights.bin", Self.body, answer: .hold(after: Self.half))
        let network = ManualNetwork()
        let transfers = Transfers(staging: staging, network: network.watch) { .ephemeral }
        defer { transfers.invalidate() }
        let arrived = AsyncStream.makeStream(of: Int64.self)
        let download = Task { try await transfers.download(URLRequest(url: url), policy: .standard) { arrived.continuation.yield($0) } }
        for await bytes in arrived.stream where bytes > 0 { break }
        let keeper = Task { for await _ in transfers.waitingForNetwork() {} }
        let flipping = Mutex(true)
        let flipper = Thread {
            var allows = false
            while flipping.withLock({ $0 }) {
                network.set(allows)
                allows.toggle()
                usleep(500)
            }
        }
        flipper.start()
        for _ in 0..<2_000 {
            let listener = Task { for await _ in transfers.waitingForNetwork() {} }
            await Task.yield()
            listener.cancel()
            await listener.value
        }
        flipping.withLock { $0 = false }
        keeper.cancel()
        await keeper.value
        server.release()
        _ = try await download.value
    }

    @Test func onlyTheBackgroundSessionSaysItWaitsForANetwork() async {
        for await _ in URLSessionDownloader().waitingForNetwork() { Issue.record("a handed session said it waits") }
        for await _ in Transfers(staging: staging) { .ephemeral }.waitingForNetwork() { Issue.record("transfers that watch no network said they wait") }
    }

    @Test func aDownloadStartsOnlyOnANetworkItsPolicyAllows() {
        let thrifty = DownloadPolicy(allowsExpensiveNetworks: false)
        #expect(Transfers.mayStart(isReachable: true, isExpensive: false, interfaces: [.wifi], under: thrifty))
        // A personal hotspot: reachable without cellular, and expensive.
        #expect(!Transfers.mayStart(isReachable: true, isExpensive: true, interfaces: [.wifi], under: thrifty))
        #expect(Transfers.mayStart(isReachable: true, isExpensive: true, interfaces: [.cellular], under: .standard))
        #expect(!Transfers.mayStart(isReachable: false, isExpensive: false, interfaces: [], under: .standard))
    }

    /// Measured on the phone at the refusal: its default path was expensive and used cellular, with Wi-Fi first
    /// and cellular up behind it, while the path without cellular was satisfied and not expensive.
    @Test func theWiFiOnlyPolicyJudgesThePathWithoutCellular() {
        let thrifty = DownloadPolicy(allowsExpensiveNetworks: false)
        #expect(Transfers.prohibitedInterfaces(under: thrifty) == [.cellular])
        #expect(Transfers.mayStart(isReachable: true, isExpensive: false, interfaces: [.wifi], under: thrifty))
        #expect(Transfers.mayStart(isReachable: true, isExpensive: false, interfaces: [.wiredEthernet], under: thrifty))
        // Cellular alone, unmetered 5G included, leaves no path without cellular.
        #expect(!Transfers.mayStart(isReachable: false, isExpensive: false, interfaces: [], under: thrifty))
        #expect(Transfers.prohibitedInterfaces(under: .standard).isEmpty)
    }

    /// Seen on the phone with Wi-Fi off: cellular and a VPN tunnel (`utun`, type other) were up, and a request
    /// that may use neither cellular nor an expensive network failed as not connected. The tunnel runs over
    /// cellular, so a path left with only the tunnel waits; a tunnel beside Wi-Fi does not hold a download back.
    @Test func aTunnelOverCellularIsNoNetworkTheWiFiOnlyPolicyAllows() {
        let thrifty = DownloadPolicy(allowsExpensiveNetworks: false)
        #expect(!Transfers.mayStart(isReachable: true, isExpensive: false, interfaces: [.other], under: thrifty))
        #expect(Transfers.mayStart(isReachable: true, isExpensive: false, interfaces: [.wifi, .other], under: thrifty))
        #expect(Transfers.mayStart(isReachable: true, isExpensive: false, interfaces: [.other], under: .standard))
    }

    @Test func aNewDownloadOnANetworkItsPolicyLeavesOutWaitsAndSaysSoInsteadOfFailing() async throws {
        defer { try? FileManager.default.removeItem(at: staging) }
        let server = try await FileServer.start()
        defer { server.stop() }
        let url = server.url("weights.bin")
        server.serve("weights.bin", Self.body, answer: .hold(after: 0))
        let network = ManualNetwork()
        network.set(false)
        let transfers = Transfers(staging: staging, network: network.watch) { .ephemeral }
        defer { transfers.invalidate() }
        let heard = AsyncStream.makeStream(of: Bool.self)
        let listening = Task {
            for await waiting in transfers.waitingForNetwork() { heard.continuation.yield(waiting) }
        }
        defer { listening.cancel() }
        var waits = heard.stream.makeAsyncIterator()
        #expect(await waits.next() == false)
        let download = Task { try await transfers.download(URLRequest(url: url), policy: DownloadPolicy(allowsExpensiveNetworks: false)) { _ in } }
        #expect(await waits.next() == true)
        network.set(true)
        #expect(await waits.next() == false)
        server.release()
        let (file, _) = try await download.value
        #expect(try Data(contentsOf: file) == Self.body)
    }

    @Test func theBackgroundSessionIsNotDiscretionaryWakesTheAppAndKeepsThePolicysNetworks() {
        let thrifty = Transfers.backgroundConfiguration(identifier: "app.pool.downloads", policy: DownloadPolicy(allowsExpensiveNetworks: false))
        #expect(thrifty.identifier == "app.pool.downloads")
        #expect(!thrifty.isDiscretionary && thrifty.sessionSendsLaunchEvents)
        #expect(!thrifty.allowsExpensiveNetworkAccess && !thrifty.allowsCellularAccess)
        let standard = Transfers.backgroundConfiguration(identifier: "app.pool.downloads", policy: .standard)
        #expect(standard.allowsExpensiveNetworkAccess && standard.allowsCellularAccess)
    }

    @Test func onlyTheSessionsOwnEventsAreItsToHandle() async {
        let transfers = Transfers(identifier: "app.pool.downloads", staging: staging) { .ephemeral }
        #expect(await URLSessionDownloader(transfers: transfers).handleBackgroundEvents(for: "app.uploads") == false)
        #expect(await URLSessionDownloader().handleBackgroundEvents(for: "app.pool.downloads") == false)
    }
}
