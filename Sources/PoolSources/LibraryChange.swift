/// One change to what a source holds, as a value: a host previews it, hands it to the source, and
/// takes it back with the inverse the source answered.
@frozen public enum LibraryChange: Sendable, Hashable {
    /// Out of the library, to wherever the source keeps what was deleted: Photos' Recently Deleted.
    case delete(photos: [String])
    case favorite(photos: [String], isFavorite: Bool)
    case hide(photos: [String], isHidden: Bool)
    /// A new album holding `photos`, which may be none.
    case createAlbum(title: String, photos: [String])
    case renameAlbum(album: String, title: String)
    /// The album goes; its photos stay in the library.
    case deleteAlbum(album: String)
    case addToAlbum(album: String, photos: [String])
    /// Out of the album; the photos stay in the library.
    case removeFromAlbum(album: String, photos: [String])
    /// Out of one album and into another in one step: the photos of `photos` that `from` holds.
    case moveBetweenAlbums(from: String, to: String, photos: [String])

    public enum Kind: String, Sendable, Hashable, CaseIterable {
        case delete, favorite, hide
        case createAlbum = "album.create", renameAlbum = "album.rename", deleteAlbum = "album.delete"
        case addToAlbum = "album.add", removeFromAlbum = "album.remove", moveBetweenAlbums = "album.move"
    }

    public var kind: Kind {
        switch self {
        case .delete: .delete
        case .favorite: .favorite
        case .hide: .hide
        case .createAlbum: .createAlbum
        case .renameAlbum: .renameAlbum
        case .deleteAlbum: .deleteAlbum
        case .addToAlbum: .addToAlbum
        case .removeFromAlbum: .removeFromAlbum
        case .moveBetweenAlbums: .moveBetweenAlbums
        }
    }

    /// The photos the change names; none for a change to an album alone.
    public var photos: [String] {
        switch self {
        case .delete(let photos), .favorite(let photos, _), .hide(let photos, _), .createAlbum(_, let photos),
             .addToAlbum(_, let photos), .removeFromAlbum(_, let photos), .moveBetweenAlbums(_, _, let photos): photos
        case .renameAlbum, .deleteAlbum: []
        }
    }
}

/// What a source did with a change, photo by photo, and how to take it back.
public struct ChangeOutcome: Sendable, Hashable {
    /// An album as a change leaves it, or as it was when the change deleted it.
    public struct Album: Sendable, Hashable, Codable {
        public var id: String
        public var title: String

        public init(id: String, title: String) {
            self.id = id
            self.title = title
        }
    }

    /// The photos the change took effect on.
    public var changed: [String]
    /// The photos that were already so: in the album, a favourite, hidden, not in the album they were to leave.
    public var unchanged: [String]
    /// The photos the source no longer has.
    public var missing: [String]
    /// The photos the source will not change: ones it only shows, such as another person's shared photos.
    public var refused: [String]
    /// The album the change made, renamed, filled or deleted; for a move, the one the photos went into.
    public var album: Album?
    /// The changes that take this one back, in order, built from what actually changed. None when
    /// nothing changed, and for a delete of photos, which only the person takes back, in the source's own app.
    public var inverse: [LibraryChange]

    public init(
        changed: [String] = [], unchanged: [String] = [], missing: [String] = [], refused: [String] = [],
        album: Album? = nil, inverse: [LibraryChange] = [],
    ) {
        self.changed = changed
        self.unchanged = unchanged
        self.missing = missing
        self.refused = refused
        self.album = album
        self.inverse = inverse
    }
}

/// What a source holds that a change depends on, read just before the change is made.
public struct LibraryState: Sendable, Hashable {
    /// Of the photos the change names, the ones the source has.
    public var present: Set<String>
    /// Of those, the ones the source only shows and will not delete or mark.
    public var shownOnly: Set<String>
    /// Of those, the ones that already are what the change sets: favourites, or hidden.
    public var flagged: Set<String>
    /// The members of each album the change names, in the album's order.
    public var members: [String: [String]]
    /// The title of each album the change names.
    public var titles: [String: String]

    public init(
        present: Set<String> = [], shownOnly: Set<String> = [], flagged: Set<String> = [],
        members: [String: [String]] = [:], titles: [String: String] = [:],
    ) {
        self.present = present
        self.shownOnly = shownOnly
        self.flagged = flagged
        self.members = members
        self.titles = titles
    }
}

extension LibraryChange {
    /// What making this change comes to against `state`: `changed` are the photos to act on, and the
    /// inverse takes back exactly those. Every source settles through this, so a fake cannot disagree
    /// with Photos. `arriving` are the photos a move puts into its second album: the ones it did not
    /// hold. A new album's id and the inverse that deletes it are the source's to fill in once it exists.
    public func settled(against state: LibraryState) -> (outcome: ChangeOutcome, arriving: [String]) {
        var seen = Set<String>()
        let asked = photos.filter { seen.insert($0).inserted }
        let present = asked.filter(state.present.contains)
        var outcome = ChangeOutcome(missing: asked.filter { !state.present.contains($0) }), arriving = [String]()
        func album(_ id: String) -> ChangeOutcome.Album { .init(id: id, title: state.titles[id] ?? "") }
        func mark(_ on: Bool, inverse: ([String]) -> LibraryChange) {
            let open = present.filter { !state.shownOnly.contains($0) }
            outcome.refused = present.filter(state.shownOnly.contains)
            outcome.changed = open.filter { state.flagged.contains($0) != on }
            outcome.unchanged = open.filter { state.flagged.contains($0) == on }
            if !outcome.changed.isEmpty { outcome.inverse = [inverse(outcome.changed)] }
        }
        switch self {
        case .delete:
            outcome.changed = present.filter { !state.shownOnly.contains($0) }
            outcome.refused = present.filter(state.shownOnly.contains)
        case .favorite(_, let isFavorite):
            mark(isFavorite) { .favorite(photos: $0, isFavorite: !isFavorite) }
        case .hide(_, let isHidden):
            mark(isHidden) { .hide(photos: $0, isHidden: !isHidden) }
        case .createAlbum:
            outcome.changed = present
        case .renameAlbum(let id, let title):
            outcome.album = .init(id: id, title: title)
            if let previous = state.titles[id], previous != title { outcome.inverse = [.renameAlbum(album: id, title: previous)] }
        case .deleteAlbum(let id):
            outcome.album = album(id)
            outcome.inverse = [.createAlbum(title: state.titles[id] ?? "", photos: state.members[id] ?? [])]
        case .addToAlbum(let id, _):
            let held = Set(state.members[id] ?? [])
            outcome.changed = present.filter { !held.contains($0) }
            outcome.unchanged = present.filter(held.contains)
            outcome.album = album(id)
            if !outcome.changed.isEmpty { outcome.inverse = [.removeFromAlbum(album: id, photos: outcome.changed)] }
        case .removeFromAlbum(let id, _):
            let held = Set(state.members[id] ?? [])
            outcome.changed = present.filter(held.contains)
            outcome.unchanged = present.filter { !held.contains($0) }
            outcome.album = album(id)
            if !outcome.changed.isEmpty { outcome.inverse = [.addToAlbum(album: id, photos: outcome.changed)] }
        case .moveBetweenAlbums(let from, let to, _):
            let leaving = Set(state.members[from] ?? []), there = Set(state.members[to] ?? [])
            outcome.changed = present.filter(leaving.contains)
            outcome.unchanged = present.filter { !leaving.contains($0) }
            arriving = outcome.changed.filter { !there.contains($0) }
            outcome.album = album(to)
            // Back into the first album, and out of the second only the photos the move put there.
            if !outcome.changed.isEmpty { outcome.inverse.append(.addToAlbum(album: from, photos: outcome.changed)) }
            if !arriving.isEmpty { outcome.inverse.append(.removeFromAlbum(album: to, photos: arriving)) }
        }
        return (outcome, arriving)
    }
}

/// Why a source made no change at all.
public enum ChangeFailure: Error, Sendable, Hashable {
    case access(SourceError.AccessFailure)
    /// The source makes no change of this kind.
    case unsupported(LibraryChange.Kind)
    /// The source has no album with this id.
    case unknownAlbum(String)
    /// The source will not make this change to this album; why, as a sentence.
    case refused(String)
    /// The system asked the person whether the source's app may make the change, and the answer was no.
    case declined
    /// The source's own reason, as a sentence.
    case failed(String)
}
