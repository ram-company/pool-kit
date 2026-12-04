public import CoreGraphics
public import PoolSources
import Synchronization

/// A source that makes every kind of change to photos and albums held in memory, for tests of what
/// a host does with changes. What a change comes to is `LibraryChange.settled`, as it is for Photos.
public final class ChangeableSource: AssetSource {
    public let id: String
    private let state: Mutex<State>

    struct State {
        var photos: [PhotoRecord]
        var albums: [PhotoAlbum]
        var hidden = Set<String>()
        var applied = [LibraryChange]()
        var failure: ChangeFailure?
        var shownOnly = Set<String>()
        var nextAlbum = 1
    }

    public init(id: String = "memory", photos: [PhotoRecord] = [], albums: [PhotoAlbum] = []) {
        self.id = id
        state = Mutex(State(photos: photos, albums: albums))
    }

    /// Every change handed to `apply`, in order, the ones that failed included.
    public var applied: [LibraryChange] { state.withLock { $0.applied } }
    public var albumList: [PhotoAlbum] { state.withLock { $0.albums } }

    /// The next changes fail with this, as a library the person said no to would.
    public func fail(with failure: ChangeFailure?) { state.withLock { $0.failure = failure } }
    /// Photos the source shows but will not delete or mark.
    public func showOnly(_ ids: Set<String>) { state.withLock { $0.shownOnly = ids } }

    public func requireAccess() throws(SourceError) { }
    public func assets() async throws(SourceError) -> [PhotoRecord] { state.withLock { state in state.photos.filter { !state.hidden.contains($0.id) } } }
    public func albums() async throws(SourceError) -> [PhotoAlbum] { albumList }
    public func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage { throw .missing }

    public var changeKinds: Set<LibraryChange.Kind> { Set(LibraryChange.Kind.allCases) }

    public func changeableAlbums() async throws(SourceError) -> [ChangeOutcome.Album] {
        albumList.filter { $0.kind == .album }.map { .init(id: $0.id, title: $0.title) }
    }

    public func apply(_ change: LibraryChange) async throws(ChangeFailure) -> ChangeOutcome {
        let result: Result<ChangeOutcome, ChangeFailure> = state.withLock { state in
            state.applied.append(change)
            if let failure = state.failure { return .failure(failure) }
            return Self.make(change, in: &state)
        }
        return try result.get()
    }

    private static func make(_ change: LibraryChange, in state: inout State) -> Result<ChangeOutcome, ChangeFailure> {
        // As Photos does: a hidden photo is not given out any more, so a change that names it finds it missing.
        var facts = LibraryState(present: Set(state.photos.map(\.id)).subtracting(state.hidden), shownOnly: state.shownOnly)
        var rows = [String: Int]()
        func note(_ album: String) -> ChangeFailure? {
            guard let row = state.albums.firstIndex(where: { $0.id == album }) else { return .unknownAlbum(album) }
            guard state.albums[row].kind == .album else { return .refused("Only an album of your own can be changed.") }
            rows[album] = row
            facts.titles[album] = state.albums[row].title
            facts.members[album] = state.albums[row].photoIDs
            return nil
        }
        switch change {
        case .favorite: facts.flagged = Set(state.photos.filter(\.isFavorite).map(\.id))
        case .hide: facts.flagged = state.hidden
        case .renameAlbum(let album, _), .deleteAlbum(let album), .addToAlbum(let album, _), .removeFromAlbum(let album, _):
            if let failure = note(album) { return .failure(failure) }
        case .moveBetweenAlbums(let from, let to, _):
            guard from != to else { return .failure(.refused("A move needs two different albums.")) }
            if let failure = note(from) ?? note(to) { return .failure(failure) }
        case .delete, .createAlbum: break
        }
        var (outcome, arriving) = change.settled(against: facts)
        let changed = Set(outcome.changed)
        switch change {
        case .delete:
            state.photos.removeAll { changed.contains($0.id) }
            for row in state.albums.indices { state.albums[row].photoIDs.removeAll(where: changed.contains) }
        case .favorite(_, let isFavorite):
            for row in state.photos.indices where changed.contains(state.photos[row].id) { state.photos[row].isFavorite = isFavorite }
        case .hide(_, let isHidden):
            if isHidden { state.hidden.formUnion(changed) } else { state.hidden.subtract(changed) }
        case .createAlbum(let title, _):
            let id = "album-\(state.nextAlbum)"
            state.nextAlbum += 1
            state.albums.append(PhotoAlbum(id: id, title: title, kind: .album, photoIDs: outcome.changed))
            outcome.album = .init(id: id, title: title)
            outcome.inverse = [.deleteAlbum(album: id)]
        case .renameAlbum(let album, let title):
            if let row = rows[album] { state.albums[row].title = title }
        case .deleteAlbum(let album):
            state.albums.removeAll { $0.id == album }
        case .addToAlbum(let album, _):
            if let row = rows[album] { state.albums[row].photoIDs += outcome.changed }
        case .removeFromAlbum(let album, _):
            if let row = rows[album] { state.albums[row].photoIDs.removeAll(where: changed.contains) }
        case .moveBetweenAlbums(let from, let to, _):
            if let row = rows[from] { state.albums[row].photoIDs.removeAll(where: changed.contains) }
            if let row = rows[to] { state.albums[row].photoIDs += arriving }
        }
        return .success(outcome)
    }
}
