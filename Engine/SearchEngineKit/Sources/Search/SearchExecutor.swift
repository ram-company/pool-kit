// MARK: - SearchExecutor

/// The execution surface a `SearchRequest` needs. `Index` conforms. Apps
/// should not write new conformers — this protocol exists so DI and unit
/// tests can swap the concrete index without subclassing an actor.
public protocol SearchExecutor: Sendable {
    func execute(_ request: SearchRequest) async throws -> [SearchResult]
}
