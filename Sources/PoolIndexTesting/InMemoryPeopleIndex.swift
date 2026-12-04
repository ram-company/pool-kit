import Foundation
public import PoolFaces
@_spi(PoolCLI) public import PoolIndex
public import PoolSources
import Synchronization

/// Faces, their vectors and groups held in memory, as `PeopleIndex` reads them, for tests of people code.
/// A face's photo row is its photo's position in `photos`, counted from 1.
@_spi(PoolCLI) public final class InMemoryPeopleIndex: PeopleIndex, Sendable {
    private struct State {
        var photos: [String] = []
        var faces: [FaceRecord] = []
        var vectors: [Pair: [Int64: [Float]]] = [:]
        var groups: [Int64: Int] = [:]
        var state: [String: String] = [:]
        var namedFaces: [(photoRow: Int64, face: NamedFace)] = []
        var saves = 0
    }

    private struct Pair: Hashable {
        var source: String
        var revision: String
    }

    private let state = Mutex(State())

    public init() { }

    /// Adds a face of `photo` with its vector of `source` at `revision`, and returns its id.
    @discardableResult
    public func add(photo: String, box: FaceBox = FaceBox(x: 0.4, y: 0.4, width: 0.2, height: 0.2), quality: Double = 0.9,
                    vector: [Float], source: String = "made-up", revision: String = "1") -> Int64 {
        state.withLock { state in
            if !state.photos.contains(photo) { state.photos.append(photo) }
            let row = Int64(state.photos.firstIndex(of: photo)! + 1), id = Int64(state.faces.count + 1)
            state.faces.append(FaceRecord(id: id, photoRow: row, photo: photo, box: box, pixels: 200, quality: quality, roll: 0, yaw: 0, pitch: 0))
            state.vectors[Pair(source: source, revision: revision), default: [:]][id] = FaceVector.normalized(vector)
            return id
        }
    }

    /// How many times a grouping was saved.
    public var saves: Int { state.withLock(\.saves) }

    public func faceSource(among sources: [String]) throws(IndexError) -> (source: String, revision: String)? {
        state.withLock { state in
            for source in sources {
                let revisions = state.vectors.filter { $0.key.source == source && !$0.value.isEmpty }
                if let best = revisions.max(by: { ($0.value.count, $0.key.revision) < ($1.value.count, $1.key.revision) }) {
                    return (source, best.key.revision)
                }
            }
            return nil
        }
    }

    public func groupingSource(known: [String], preferring preferred: (source: String, revision: String)?) throws(IndexError) -> (source: String, revision: String)? {
        let stored = state.withLock { state in state.state["source"].flatMap { source in state.state["revision"].map { (source: source, revision: $0) } } }
        let storedCount = stored.map { count($0) } ?? 0
        if let preferred, known.contains(preferred.source) {
            let count = count(preferred)
            if count > 0, count >= storedCount || stored?.source != preferred.source { return preferred }
        }
        if let stored, known.contains(stored.source), storedCount > 0 { return stored }
        return try faceSource(among: known)
    }

    private func count(_ pair: (source: String, revision: String)) -> Int {
        state.withLock { $0.vectors[Pair(source: pair.source, revision: pair.revision)]?.count ?? 0 }
    }

    public func faceFingerprint(source: String, revision: String) throws(IndexError) -> String {
        state.withLock { state in
            let vectors = state.vectors[Pair(source: source, revision: revision)] ?? [:]
            return "\(vectors.count),\(vectors.keys.reduce(0, +));\(state.faces.count),\(state.faces.reduce(0) { $0 + $1.pixels })"
        }
    }

    public func faces(source: String?, revision: String?) throws(IndexError) -> [FaceRecord] {
        state.withLock { state in
            let vectors = source.flatMap { source in revision.flatMap { state.vectors[Pair(source: source, revision: $0)] } } ?? [:]
            return state.faces.map { face in
                var face = face
                face.hasVector = vectors[face.id] != nil
                return face
            }
        }
    }

    public func faceVectorRows(source: String, revision: String, keep: (Int64) -> Bool) throws(IndexError) -> FaceVectorRows {
        let vectors = state.withLock { $0.vectors[Pair(source: source, revision: revision)] ?? [:] }
        let ids = vectors.keys.sorted().filter(keep)
        return FaceVectorRows(ids: ids, dimension: vectors.values.first?.count ?? 0, values: ids.flatMap { vectors[$0]! })
    }

    public func faceGroups() throws(IndexError) -> [Int64: Int] { state.withLock(\.groups) }

    public func saveFaceGroups(_ groups: [Int64: Int], state values: [String: String]) throws(IndexError) {
        state.withLock { state in
            state.groups = groups
            state.state.merge(values) { $1 }
            state.saves += 1
        }
    }

    public func peopleState() throws(IndexError) -> [String: String] { state.withLock(\.state) }

    public func namedFaces() throws(IndexError) -> [(photoRow: Int64, face: NamedFace)] { state.withLock(\.namedFaces) }

    public func namedPeople() throws(IndexError) -> [(id: String, name: String, isOwner: Bool, photoRows: [Int64])] { [] }

    public func photoLabels(kinds: [String]) throws(IndexError) -> [Int64: Set<String>] { [:] }

    public func photoRows(ids: [String]) throws(IndexError) -> [String: Int64] {
        state.withLock { state in
            Dictionary(uniqueKeysWithValues: ids.compactMap { id in state.photos.firstIndex(of: id).map { (id, Int64($0 + 1)) } })
        }
    }

    public func faceProgress() throws(IndexError) -> FaceProgress {
        state.withLock { state in
            FaceProgress(photosRead: state.photos.count, faces: state.faces.count, grouped: state.groups.count, groups: Set(state.groups.values).count)
        }
    }
}
