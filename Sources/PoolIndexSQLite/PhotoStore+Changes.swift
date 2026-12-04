internal import GRDB
@_spi(PoolCLI) public import PoolIndex
public import PoolSources

extension PhotoStore {
    /// The albums a change may be made to that go by `name`: the one with that id, else every one
    /// with that title. People are not albums here.
    func albums(named name: String) throws(IndexError) -> [AlbumSummary] {
        let albums = try albums().filter { !$0.kind.isPerson }
        let byID = albums.filter { $0.id == name }
        return byID.isEmpty ? albums.filter { $0.title.nameKey == name.nameKey } : byID
    }

    /// The one album `name` means, for a change: unknown and ambiguous names are refused, never guessed.
    @_spi(PoolCLI) public func album(named name: String) throws(IndexError) -> AlbumSummary {
        let matches = try albums(named: name)
        guard let album = matches.first else {
            let titles = try albums().filter { !$0.kind.isPerson }.map(\.title)
            throw .unknownName(.album, name, known: Self.close(name, among: titles))
        }
        guard matches.count == 1 else { throw .ambiguousAlbum(name, ids: matches.map(\.id)) }
        return album
    }

    /// The indexed photos of one album, oldest row first.
    public func photoIDs(inAlbum album: String, source: String) throws(IndexError) -> [String] {
        try read { db in
            try String.fetchAll(db, sql: """
                SELECT photo.localIdentifier FROM album JOIN album_photo ON album_photo.albumID = album.rowid
                JOIN photo ON photo.rowid = album_photo.photoID WHERE album.source = ? AND album.id = ? ORDER BY photo.rowid
                """, arguments: [source, album])
        }
    }

    /// Brings the rows a change touched in line with what the source now holds, so a search right
    /// after it is true without listing the library again. A pass that listed the library before
    /// the change may write the old rows back; the pass the change itself starts corrects them.
    public func project(_ change: LibraryChange, _ outcome: ChangeOutcome, source: String) throws(IndexError) {
        try write { db in
            func forget(_ ids: [String]) throws {
                for id in ids {
                    try db.execute(sql: "DELETE FROM photo WHERE localIdentifier = ? AND source = ?", arguments: [id, source])
                }
            }
            func albumRow(_ id: String) throws -> Int64? {
                try Int64.fetchOne(db, sql: "SELECT rowid FROM album WHERE source = ? AND id = ?", arguments: [source, id])
            }
            func put(_ ids: [String], into album: String) throws {
                guard let row = try albumRow(album) else { return }
                for id in ids {
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO album_photo (albumID, photoID) SELECT ?, rowid FROM photo WHERE localIdentifier = ? AND source = ?",
                        arguments: [row, id, source])
                }
            }
            func take(_ ids: [String], outOf album: String) throws {
                guard let row = try albumRow(album) else { return }
                for id in ids {
                    try db.execute(
                        sql: "DELETE FROM album_photo WHERE albumID = ? AND photoID IN (SELECT rowid FROM photo WHERE localIdentifier = ? AND source = ?)",
                        arguments: [row, id, source])
                }
            }
            // What the source no longer has, or says is already so, is its truth too: the index follows both.
            try forget(outcome.missing)
            let settled = outcome.changed + outcome.unchanged
            switch change {
            case .delete:
                try forget(outcome.changed)
            case .hide(_, let isHidden):
                // Hidden photos are not indexed; one shown again comes back with the next pass.
                if isHidden { try forget(settled) }
            case .favorite(_, let isFavorite):
                for id in settled {
                    try db.execute(sql: "UPDATE photo SET isFavorite = ? WHERE localIdentifier = ? AND source = ?", arguments: [isFavorite, id, source])
                }
            case .createAlbum:
                guard let album = outcome.album else { return }
                try db.execute(
                    sql: "INSERT OR IGNORE INTO album (source, id, title, kind) VALUES (?, ?, ?, ?)",
                    arguments: [source, album.id, album.title, PhotoAlbum.Kind.album.rawValue])
                try put(outcome.changed, into: album.id)
            case .renameAlbum(let album, let title):
                try db.execute(sql: "UPDATE album SET title = ? WHERE source = ? AND id = ?", arguments: [title, source, album])
            case .deleteAlbum(let album):
                try db.execute(sql: "DELETE FROM album WHERE source = ? AND id = ?", arguments: [source, album])
            case .addToAlbum(let album, _):
                try put(settled, into: album)
            case .removeFromAlbum(let album, _):
                try take(settled, outOf: album)
            case .moveBetweenAlbums(let from, let to, _):
                try take(settled, outOf: from)
                try put(outcome.changed, into: to)
            }
        }
        // An event is named by its first photo, so one that lost photos is regrouped.
        switch change {
        case .delete, .hide(_, true): try rebuildEvents()
        default: break
        }
    }
}
