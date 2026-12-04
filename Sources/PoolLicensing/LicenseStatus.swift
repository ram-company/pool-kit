/// What the server said the team's plan is this month. A plan this version does not know keeps its name.
public struct LicensePlan: RawRepresentable, Sendable, Hashable, Codable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// Within the free monthly active devices.
    public static let free = LicensePlan(rawValue: "free")
    /// Past the free tier, without a payment method.
    public static let overFreeTier = LicensePlan(rawValue: "over_free_tier")
    /// Past the free tier, billed.
    public static let billed = LicensePlan(rawValue: "billed")
}

/// What the License Check knows. Whatever it says, search, indexing and models work the same.
public enum LicenseStatus: Sendable, Hashable {
    /// No request is ever made in this process.
    case off(Off)
    /// Not confirmed yet; the next PoolKit work after the due time checks.
    case waiting
    /// The server licensed this install for `month` (UTC, `2026-12`, read from the server's clock).
    case licensed(LicensePlan, month: String)
    /// The key was refused: nothing more is sent until the key changes.
    case refused(Refusal)

    public enum Off: Sendable, Hashable {
        /// `PoolConfig.publishableKey` is nil or blank.
        case noKey
        /// PoolKit was built in the Debug configuration.
        case debugBuild
        case simulator
        /// An XCTest or Swift Testing run.
        case tests
        /// The process is not an app bundle: an app extension, a command-line tool or a daemon with a bundle
        /// identifier of its own (an embedded Info.plist), or one without that names no app with `PoolConfig.appID`.
        /// A tool that runs from inside an `.app` bundle counts as an app.
        case notAnApp
        /// The app identifier this process would send is not one the server accepts: a letter or digit,
        /// then letters, digits, dots and dashes, at most 155 characters. Fix the bundle identifier, or
        /// `PoolConfig.appID` in a process without one; PoolKit logs this once per process.
        case invalidAppID
    }

    public enum Refusal: Sendable, Hashable {
        /// The key is not in a format PoolKit knows; it was never sent.
        case malformedKey
        /// The server does not know the key, or it was revoked (401).
        case invalidKey
        /// The key belongs to another app (403).
        case wrongApp
    }
}
