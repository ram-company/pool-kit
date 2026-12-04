package import Foundation
import os
@_spi(PoolCLI) package import PoolLicensing
import Synchronization

/// PoolKit's License Check: reports at most once a day, and once a month after a success, that this app runs on a
/// device, in the background after PoolKit's first work in a process. Without a key, in a Debug build, the Simulator,
/// tests, an app extension or a process that is not an app bundle it never sends; a process without a bundle
/// identifier checks only when the host names its app with `appID`. No outcome changes anything else PoolKit does.
/// `PhotoIndex` makes the one client of an app's process; the outcome lives in `license.json`, and this client only
/// remembers when it may check next.
package final class LicenseClient: Sendable {
    /// `<Application Support>/<bundle id>/PoolKit`: the app's one licence record, however many folders its indexes use,
    /// so two indexes never count one device twice. Nil in a process without a bundle identifier.
    package static var appDirectory: URL? {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        return URL.applicationSupportDirectory.appending(path: bundleID).appending(path: "PoolKit")
    }

    /// Where the check goes.
    package static let endpoint = URL(string: "https://platform.pool.day/api/license/check")!

    /// Reads nothing and sends nothing; the first `noteUse()` decides. The app is the one the system says this process
    /// is; `appID` names it only for a process without a bundle identifier. A blank key is no key.
    package convenience init(key: String?, appID: String? = nil, directory: URL, transport: any LicenseTransport) {
        self.init(key: key, directory: directory, transport: transport, environment: { .current(appID: appID) })
    }

    package init(
        key: String?, directory: URL, transport: any LicenseTransport, environment: @escaping @Sendable () -> LicenseEnvironment,
        now: @escaping @Sendable () -> Date = Date.init, endpoint: URL = LicenseClient.endpoint,
        log: @escaping @Sendable (String) -> Void = LicenseClient.systemLog
    ) {
        self.key = key
        file = LicenseFile(directory: directory)
        self.transport = transport
        self.environment = environment
        self.now = now
        self.endpoint = endpoint
        self.log = log
    }

    private let key: String?
    private let file: LicenseFile
    private let transport: any LicenseTransport
    private let environment: @Sendable () -> LicenseEnvironment
    private let now: @Sendable () -> Date
    private let endpoint: URL
    private let log: @Sendable (String) -> Void
    private let state = Mutex(State())

    /// When this process may check. The outcome itself is the file's: `LicenseState` keeps it and its rules.
    private struct State {
        var gate = Gate.unresolved
    }

    private enum Gate {
        /// Nothing decided yet: the key and the process are read at the first use or status.
        case unresolved
        /// Never sends in this process, for a reason found here without the file; `warns` once work is noted without a
        /// key in a shipping app.
        case closed(LicenseStatus, warns: Bool = false)
        /// A use at or after `after` checks, and so does one before `since`, when the clock moved back, so the file's
        /// times start again from the new now.
        case open(after: Date, since: Date, Ready)
        /// A check runs; uses meanwhile change nothing.
        case busy(Task<Void, Never>, Ready)
        /// The file's state never sends again with this key: the server refused it, as `status` says while the file
        /// cannot be read or names another key.
        case settled(LicenseStatus, Ready)
    }

    private struct Ready: Sendable {
        let key: PublishableKey
        let appID: String
    }

    /// One warning a process about a missing key, and one about an app id, however many clients it makes.
    private static let warnedAboutNoKey = Mutex(false)
    private static let warnedAboutAppID = Mutex(false)

    /// A wait after finding another process or client checking, before looking again.
    static let busyRetry: TimeInterval = 60
    private static let lockAttempts = 40

    /// Says PoolKit is doing work. Returns at once: no I/O, no waiting, no error; a check that is due runs in the background.
    package func noteUse() {
        let now = now()
        state.withLock { state in
            resolve(&state.gate)
            if case .closed(let status, warns: true) = state.gate {
                state.gate = .closed(status)
                if Self.warnedAboutNoKey.withLock({ warned in defer { warned = true }; return !warned }) {
                    log("License Check: no publishable key is set. Production use of PoolKit needs one: create it at platform.pool.day and set PoolConfig.publishableKey. Nothing is sent.")
                }
            }
            guard case .open(let after, let since, let ready) = state.gate, now >= after || now < since else { return }
            // Detached, so the check never takes on the priority of the search or pass that noted the use.
            state.gate = .busy(Task.detached(priority: .utility) { [self] in await check(ready) }, ready)
        }
    }

    /// The last outcome, read without sending anything.
    package var status: LicenseStatus {
        get async { await readStatus() }
    }

    @concurrent private func readStatus() async -> LicenseStatus {
        let known = state.withLock { state -> (closed: LicenseStatus?, ready: Ready?) in
            resolve(&state.gate)
            switch state.gate {
            case .unresolved: return (.waiting, nil)
            case .closed(let status, _): return (status, nil)
            case .open(_, _, let ready), .busy(_, let ready): return (nil, ready)
            case .settled(let refusal, let ready): return (refusal, ready)
            }
        }
        guard let ready = known.ready else { return known.closed ?? .waiting }
        // Another client or process may have checked since this one did.
        guard let record = try? file.read(), record.key == ready.key.fingerprint else { return known.closed ?? .waiting }
        return record.state.status
    }

    /// Waits for a check that runs, for tests.
    package func settled() async {
        let task = state.withLock { state -> Task<Void, Never>? in
            if case .busy(let task, _) = state.gate { return task }
            return nil
        }
        await task?.value
    }

    private func resolve(_ gate: inout Gate) {
        guard case .unresolved = gate else { return }
        guard let key, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // A shipping app is warned, whatever its app id.
            gate = .closed(.off(.noKey), warns: environment().off.map { $0 == .invalidAppID } ?? true)
            return
        }
        let parsed: PublishableKey
        do throws(PublishableKey.Problem) {
            parsed = try PublishableKey(key)
        } catch {
            log("License Check: PoolConfig.publishableKey is not a PoolKit key (\(PublishableKey.redacted(unparsed: key))); nothing is sent.")
            gate = .closed(.refused(.malformedKey))
            return
        }
        let environment = environment()
        if let off = environment.off {
            if off == .invalidAppID, Self.warnedAboutAppID.withLock({ warned in defer { warned = true }; return !warned }) {
                log("License Check: the app identifier is not one the server accepts (letters, digits, dots and dashes, at most 155); fix the bundle identifier, or PoolConfig.appID in a process without one. Nothing is sent.")
            }
            gate = .closed(.off(off))
            return
        }
        gate = .open(after: .distantPast, since: .distantPast, Ready(key: parsed, appID: environment.appID))
    }

    private func check(_ ready: Ready) async {
        let fingerprint = ready.key.fingerprint
        let started = now()
        let claim: (state: LicenseState, send: Bool, install: String)
        do throws(LicenseFile.Failure) {
            claim = try file.update { record in
                let install = record?.install ?? UUID().uuidString.lowercased()
                let state = record.map { $0.key == fingerprint ? $0.state : $0.state.forNewKey } ?? .unchecked(lastAttempt: nil)
                let (next, send) = state.next(.use(now: started))
                return (LicenseRecord(install: install, key: fingerprint, state: next), (next, send, install))
            }
        } catch .busy {
            return finish(ready, state: nil, retry: started + Self.busyRetry)
        } catch {
            log("License Check: cannot use \(LicenseFile.fileName) (\(error)); trying again in a day.")
            return finish(ready, state: nil, retry: started + LicenseState.day)
        }
        guard claim.send else { return finish(ready, state: claim.state, retry: nil) }

        let reply: LicenseState.Reply
        let cause: String
        do throws(LicenseTransportError) {
            let answer = try await transport.send(request(ready, install: claim.install))
            reply = LicenseState.Reply(answer, now: now())
            cause = "HTTP \(answer.status)"
        } catch {
            reply = .unavailable(retryAfter: nil)
            switch error {
            case .failed(let reason): cause = reason
            }
        }
        let answered = now()
        log(Self.line(for: reply, key: ready.key, cause: cause))
        // What the file holds once the reply is recorded: the gate times the next check from it, as `status` reads it.
        var recorded: LicenseState? = claim.state
        for attempt in 0..<Self.lockAttempts {
            do throws(LicenseFile.Failure) {
                recorded = try file.update { record in
                    // Another client may have moved on, with this key or a new one: its record stands.
                    guard let record, record.key == fingerprint else { return (nil, nil) }
                    let next = record.state.next(.reply(reply, at: started, now: answered)).state
                    return (LicenseRecord(install: record.install, key: fingerprint, state: next), next)
                }
                break
            } catch .busy where attempt < Self.lockAttempts - 1 {
                try? await Task.sleep(for: .milliseconds(50))
            } catch {
                log("License Check: cannot record the answer (\(error)).")
                break
            }
        }
        // Under another key the reply is not recorded, but a refusal still holds for this client's key.
        if recorded == nil, case .refused = reply { recorded = claim.state.next(.reply(reply, at: started, now: answered)).state }
        // Unrecorded, the file keeps `.sent`, a day's wait; under another key, this client looks again in a day.
        finish(ready, state: recorded, retry: started + LicenseState.day)
    }

    /// Opens the gate at the state's next due time, or `retry` when the state is not known.
    private func finish(_ ready: Ready, state settled: LicenseState?, retry: Date?) {
        let now = now()
        state.withLock { state in
            let due = settled.map(\.due) ?? retry
            guard let due else {
                state.gate = .settled(settled?.status ?? .waiting, ready)
                return
            }
            state.gate = .open(after: due, since: now, ready)
        }
    }

    private func request(_ ready: Ready, install: String) -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: URLSessionLicenseTransport.timeout)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(ready.key.text)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Fixed, so the system's defaults (app name and build, OS build, the person's languages) stay on the device.
        request.setValue("PoolKit", forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        request.httpBody = try? encoder.encode(Body(appId: ready.appID, device: install))
        return request
    }

    /// Exactly the fields the server accepts.
    struct Body: Codable, Hashable {
        var appId: String
        var device: String
    }

    /// `cause` is the transport's error or the answer's status, never the key, which shows only redacted.
    private static func line(for reply: LicenseState.Reply, key: PublishableKey, cause: String) -> String {
        switch reply {
        case .licensed(let plan, _): "License Check: licensed (\(plan.rawValue))."
        case .refused(.invalidKey): "License Check: the server does not know key \(key), or it was revoked; nothing more is sent with it."
        case .refused(.wrongApp): "License Check: key \(key) belongs to another app; nothing more is sent with it."
        case .unavailable: "License Check: no answer it could use (\(cause)); trying again in a day or more."
        }
    }

    package static let systemLog: @Sendable (String) -> Void = { line in
        Logger(subsystem: "day.pool.kit", category: "license").notice("\(line, privacy: .public)")
    }
}
