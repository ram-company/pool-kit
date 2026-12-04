import Foundation
@_spi(PoolCLI) import PoolLicensing

/// What the last attempt with a key led to, and so when the next may be sent. Times are the device's clock.
enum LicenseState: Codable, Hashable, Sendable {
    /// No attempt with this key yet; `lastAttempt` is the last one with any key.
    case unchecked(lastAttempt: Date?)
    /// Claimed and sent; no reply recorded: in flight, or the process ended first.
    case sent(at: Date)
    /// The server licensed the install for `month`; nothing more is sent before `until`.
    case licensed(plan: LicensePlan, month: String, at: Date, until: Date)
    /// The server refused the key: nothing more is sent with it.
    case refused(reason: Refusal, at: Date)
    /// No usable answer: nothing more is sent before `until`.
    case deferred(at: Date, until: Date)

    enum Refusal: String, Codable, Hashable, Sendable {
        case invalidKey, wrongApp
    }

    /// What happened.
    enum Event: Sendable {
        /// PoolKit did work at `now`.
        case use(now: Date)
        /// The reply to the attempt sent at `at` came at `now`.
        case reply(Reply, at: Date, now: Date)
    }

    /// The server's answer, read.
    enum Reply: Hashable, Sendable {
        case licensed(LicensePlan, serverDate: Date?)
        case refused(Refusal)
        /// Anything else; `retryAfter` is how long the server asked to wait.
        case unavailable(retryAfter: TimeInterval?)
    }

    static let day: TimeInterval = 24 * 60 * 60
    /// A longer `Retry-After` is read as this, so a proxy's mistake cannot stop checks for good.
    static let longestWait: TimeInterval = 30 * day

    /// The one transition: the next state, and whether to send now.
    func next(_ event: Event) -> (state: LicenseState, send: Bool) {
        switch event {
        case .use(let now):
            guard let at = attempt else { return (.sent(at: now), true) }
            if now < at { return (rebased(to: now), false) }
            guard let due, now >= due else { return (self, false) }
            return (.sent(at: now), true)
        case .reply(let reply, let at, let now):
            // Only the attempt this state is waiting on may settle it.
            guard self == .sent(at: at) else { return (self, false) }
            switch reply {
            case .licensed(let plan, let serverDate):
                // The server chose the month when the request reached it, up to a round trip before its Date: across a
                // month's end, the licence is for the earlier month and the next one is checked a day later.
                let answered = serverDate ?? now
                let reached = answered - max(0, now.timeIntervalSince(at))
                let until = now + Self.startOfNextMonth(after: reached).timeIntervalSince(answered)
                return (.licensed(plan: plan, month: Self.month(of: reached), at: at, until: until), false)
            case .refused(let reason):
                return (.refused(reason: reason, at: at), false)
            case .unavailable(let retryAfter):
                let wait = min(max(retryAfter ?? 0, 0), Self.longestWait)
                return (.deferred(at: at, until: max(at + Self.day, now + wait)), false)
            }
        }
    }

    /// The state with a different key: the last attempt still counts toward the day.
    var forNewKey: LicenseState { .unchecked(lastAttempt: attempt) }

    /// When the last attempt was made.
    var attempt: Date? {
        switch self {
        case .unchecked(let last): last
        case .sent(let at), .licensed(_, _, let at, _), .refused(_, let at), .deferred(let at, _): at
        }
    }

    /// The earliest time a use may send again; nil when no use ever will with this key.
    var due: Date? {
        switch self {
        case .unchecked(nil): .distantPast
        case .unchecked(let at?), .sent(let at): at + Self.day
        case .licensed(_, _, let at, let until), .deferred(let at, let until): max(at + Self.day, until)
        case .refused: nil
        }
    }

    var status: LicenseStatus {
        switch self {
        case .unchecked, .sent, .deferred: .waiting
        case .licensed(let plan, let month, _, _): .licensed(plan, month: month)
        case .refused(.invalidKey, _): .refused(.invalidKey)
        case .refused(.wrongApp, _): .refused(.wrongApp)
        }
    }

    /// A clock that moved back: the attempt counts as made now, and every wait starts again from now.
    private func rebased(to now: Date) -> LicenseState {
        switch self {
        case .unchecked: .unchecked(lastAttempt: now)
        case .sent: .sent(at: now)
        case .licensed(let plan, let month, let at, let until): .licensed(plan: plan, month: month, at: now, until: now + until.timeIntervalSince(at))
        case .refused(let reason, _): .refused(reason: reason, at: now)
        case .deferred(let at, let until): .deferred(at: now, until: now + until.timeIntervalSince(at))
        }
    }

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// `2026-12`.
    static func month(of date: Date) -> String {
        let parts = utc.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }

    static func startOfNextMonth(after date: Date) -> Date {
        let start = utc.date(from: utc.dateComponents([.year, .month], from: date)) ?? date
        return utc.date(byAdding: .month, value: 1, to: start) ?? date + day
    }
}

extension LicenseState.Reply {
    /// Reads an HTTP answer by the contract: a 200 that says `licensed`, and a 401 or 403 only with the server's own
    /// error code, since a proxy or a captive portal answers 401 and 403 too.
    init(_ reply: LicenseReply, now: Date) {
        let body = try? JSONDecoder().decode(Body.self, from: reply.body)
        switch (reply.status, body) {
        case (200, let body?) where body.licensed == true && body.plan != nil:
            self = .licensed(LicensePlan(rawValue: body.plan ?? ""), serverDate: reply.header("Date").flatMap(HTTPDate.parse))
        case (401, let body?) where body.error == "invalid_key": self = .refused(.invalidKey)
        case (403, let body?) where body.error == "wrong_app": self = .refused(.wrongApp)
        default: self = .unavailable(retryAfter: reply.header("Retry-After").flatMap { HTTPDate.retryAfter($0, now: now) })
        }
    }

    private struct Body: Decodable {
        var licensed: Bool?
        var plan: String?
        var error: String?
    }
}

/// HTTP dates, `Sun, 06 Nov 1994 08:49:37 GMT`, and `Retry-After`.
enum HTTPDate {
    static func parse(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text.trimmingCharacters(in: .whitespaces))
    }

    /// Seconds, or a date measured from `now`.
    static func retryAfter(_ text: String, now: Date) -> TimeInterval? {
        let text = text.trimmingCharacters(in: .whitespaces)
        if let seconds = Int(text) { return TimeInterval(seconds) }
        return parse(text).map { $0.timeIntervalSince(now) }
    }
}
