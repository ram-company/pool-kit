public import Foundation

// MARK: - AutoAlbumQuery

/// One album's matching request: the text the prototype is built from, current
/// membership that is never re-matched, manual members that contribute the
/// centroid, tombstoned identifiers, and the incremental watermark.
public struct AutoAlbumQuery: Sendable {

    public let name: String
    public let description: String?
    public let memberLocalIdentifiers: [String]
    public let prototypeLocalIdentifiers: [String]
    public let excludedLocalIdentifiers: Set<String>
    /// Only candidates indexed after this instant are scanned; `nil` scans the
    /// whole corpus (first backfill or corpus change).
    public let indexedAfter: Date?
    /// Narrows the candidates to the identifiers it accepts; nil scores every embedding. A Jev account's pools match
    /// only the photos that are not Pool media on the device, since the judge reads Pool media alone.
    public let candidateFilter: (@Sendable (String) -> Bool)?
    public let options: AutoAlbumMatchingOptions

    public init(name: String,
                description: String?,
                memberLocalIdentifiers: [String],
                prototypeLocalIdentifiers: [String],
                excludedLocalIdentifiers: Set<String>,
                indexedAfter: Date?,
                candidateFilter: (@Sendable (String) -> Bool)? = nil,
                options: AutoAlbumMatchingOptions = .default) {
        self.name = name
        self.description = description
        self.memberLocalIdentifiers = memberLocalIdentifiers
        self.prototypeLocalIdentifiers = prototypeLocalIdentifiers
        self.excludedLocalIdentifiers = excludedLocalIdentifiers
        self.indexedAfter = indexedAfter
        self.candidateFilter = candidateFilter
        self.options = options
    }
}
