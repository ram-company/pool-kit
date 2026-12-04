public protocol SearchRepresentativeSelecting: Sendable {
    func representativeLocalIdentifiers(from localIdentifiers: [String], limit: Int) async throws -> [String]
}
