public struct IndexProgress: Sendable, Hashable, Codable {
    public var total: Int
    public var embedded: Int
    public var failed: Int
    /// The photos listed so far that have a coordinate, embedded or not.
    public var located: Int

    public init(total: Int, embedded: Int, failed: Int, located: Int) {
        self.total = total
        self.embedded = embedded
        self.failed = failed
        self.located = located
    }

    public var remaining: Int { max(0, total - embedded - failed) }
    public var isComplete: Bool { remaining == 0 }
}
