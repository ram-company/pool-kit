/// What PoolKit asks of the system to keep work the person started running after they leave the app,
/// with its progress shown under the app's name.
@_spi(PoolCLI) public protocol ContinuedProcessing: Sendable {
    /// The app's bundle id, which task ids are made from; nil outside an app bundle.
    var bundleIdentifier: String? { get }
    /// Starts `request` now and returns its task once the system runs it; throws when the system cannot
    /// start it now or the app's Info.plist does not permit its id.
    func begin(_ request: ContinuedRequest) async throws(SchedulingError) -> any ContinuedTask
}

/// One piece of work the person started, as the system shows it.
@_spi(PoolCLI) public struct ContinuedRequest: Sendable, Hashable {
    /// Unique for each request, under the prefix the app's Info.plist permits with `.*`.
    public var identifier: String
    public var title: String
    public var subtitle: String

    public init(identifier: String, title: String, subtitle: String) {
        self.identifier = identifier
        self.title = title
        self.subtitle = subtitle
    }
}

/// The task the system runs: it expires when the person or the system stops it, and is completed once.
@_spi(PoolCLI) public protocol ContinuedTask: BackgroundWake {
    /// Shows how far the work is, so the system does not take it for stuck.
    func report(completed: Int, total: Int, subtitle: String)
    /// Moves the system's bar by less than one step while the work goes on with nothing new to count,
    /// so the system does not take it for stuck and the person sees the bar where it was.
    func beat()
}

@_spi(PoolCLI) extension BackgroundTaskEntries {
    /// The Info.plist entry a continued task's ids need: the prefix followed by `.*`.
    public static func missing(continuedPrefix prefix: String, in info: [String: Any]) -> SchedulingError? {
        let permitted = info[permittedIdentifiersKey] as? [String] ?? []
        let wildcard = prefix + ".*"
        return permitted.contains(wildcard) ? nil : .missingInfoPlistEntry(key: permittedIdentifiersKey, value: wildcard)
    }
}
