import PoolSources

/// What one run of the face job did.
public struct FaceSummary: Sendable, Hashable, Codable {
    /// Photos read for faces in this run.
    public var read: Int
    public var faces: Int
    /// Photos that could not be read now; the next run reads them again.
    public var unreadable: Int
    public var duration: Duration
    /// The model that read them: nil when the run read nothing.
    public var source: String?
    /// Groups of faces once the run grouped them, the people among them included; nil when nothing was grouped.
    public var groups: Int?

    public init(read: Int, faces: Int, unreadable: Int, duration: Duration, source: String?, groups: Int? = nil) {
        self.read = read
        self.faces = faces
        self.unreadable = unreadable
        self.duration = duration
        self.source = source
        self.groups = groups
    }

    private enum CodingKeys: String, CodingKey {
        case read, faces, unreadable, source, groups
        case duration = "seconds"
    }
}
