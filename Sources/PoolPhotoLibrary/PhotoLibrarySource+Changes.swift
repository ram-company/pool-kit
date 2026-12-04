import Foundation
internal import Photos
public import PoolSources
internal import Synchronization

extension PhotoLibrarySource {
    public var changeKinds: Set<LibraryChange.Kind> { Set(LibraryChange.Kind.allCases) }

    public func changeableAlbums() async throws(SourceError) -> [ChangeOutcome.Album] {
        try requireFullAccess()
        return await Task { @concurrent in
            var albums = [ChangeOutcome.Album]()
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil).enumerateObjects { album, _, _ in
                albums.append(.init(id: album.localIdentifier, title: album.localizedTitle ?? ""))
            }
            return albums
        }.value
    }

    /// One change block per change, so Photos makes it whole or not at all. For a delete of photos or
    /// of an album the system may ask the person first, and this waits for the answer however long it takes.
    public func apply(_ change: LibraryChange) async throws(ChangeFailure) -> ChangeOutcome {
        do {
            try requireFullAccess()
        } catch {
            guard case .access(let failure) = error else { throw .failed("The Photos library cannot be read.") }
            throw .access(failure)
        }
        return try await Self.perform(change)
    }

    /// Off the caller's actor: the fetches before the change read every photo and album it names.
    /// What the change comes to is `LibraryChange.settled`; this reads the state it needs and makes it so.
    @concurrent
    private static func perform(_ change: LibraryChange) async throws(ChangeFailure) -> ChangeOutcome {
        let found = assets(change.photos)
        var state = LibraryState(present: Set(found.keys))
        func note(_ album: PHAssetCollection) {
            state.titles[album.localIdentifier] = album.localizedTitle ?? ""
            state.members[album.localIdentifier] = members(of: album)
        }
        func settled() -> (outcome: ChangeOutcome, photos: [PHAsset], arriving: [PHAsset]) {
            let (outcome, arriving) = change.settled(against: state)
            return (outcome, outcome.changed.compactMap { found[$0] }, arriving.compactMap { found[$0] })
        }

        switch change {
        case .delete:
            state.shownOnly = Set(found.filter { !$0.value.canPerform(.delete) }.keys)
            let (outcome, photos, _) = settled()
            if !photos.isEmpty { try await commit { PHAssetChangeRequest.deleteAssets(photos as NSArray) } }
            return outcome

        case .favorite(_, let isFavorite):
            state.shownOnly = Set(found.filter { !$0.value.canPerform(.properties) }.keys)
            state.flagged = Set(found.filter(\.value.isFavorite).keys)
            let (outcome, photos, _) = settled()
            if !photos.isEmpty { try await commit { for photo in photos { PHAssetChangeRequest(for: photo).isFavorite = isFavorite } } }
            return outcome

        case .hide(_, let isHidden):
            state.shownOnly = Set(found.filter { !$0.value.canPerform(.properties) }.keys)
            state.flagged = Set(found.filter(\.value.isHidden).keys)
            let (outcome, photos, _) = settled()
            if !photos.isEmpty { try await commit { for photo in photos { PHAssetChangeRequest(for: photo).isHidden = isHidden } } }
            return outcome

        case .createAlbum(let title, _):
            var (outcome, photos, _) = settled()
            let created = Mutex<String?>(nil)
            try await commit {
                let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                if !photos.isEmpty { request.addAssets(photos as NSArray) }
                created.withLock { $0 = request.placeholderForCreatedAssetCollection.localIdentifier }
            }
            guard let id = created.withLock({ $0 }) else { throw .failed("Photos made no album.") }
            outcome.album = .init(id: id, title: title)
            outcome.inverse = [.deleteAlbum(album: id)]
            return outcome

        case .renameAlbum(let id, let title):
            let album = try album(id, allowing: .rename, to: "be renamed")
            note(album)
            let outcome = settled().outcome
            if !outcome.inverse.isEmpty { try await commit(to: [album]) { $0[0].title = title } }
            return outcome

        case .deleteAlbum(let id):
            let album = try album(id, allowing: .delete, to: "be deleted")
            note(album)
            try await commit { PHAssetCollectionChangeRequest.deleteAssetCollections([album] as NSArray) }
            return settled().outcome

        case .addToAlbum(let id, _):
            let album = try album(id, allowing: .addContent, to: "take photos")
            note(album)
            let (outcome, photos, _) = settled()
            if !photos.isEmpty { try await commit(to: [album]) { $0[0].addAssets(photos as NSArray) } }
            return outcome

        case .removeFromAlbum(let id, _):
            let album = try album(id, allowing: .removeContent, to: "give photos up")
            note(album)
            let (outcome, photos, _) = settled()
            if !photos.isEmpty { try await commit(to: [album]) { $0[0].removeAssets(photos as NSArray) } }
            return outcome

        case .moveBetweenAlbums(let from, let to, _):
            guard from != to else { throw .refused("A move needs two different albums.") }
            let source = try album(from, allowing: .removeContent, to: "give photos up")
            let destination = try album(to, allowing: .addContent, to: "take photos")
            note(source)
            note(destination)
            let (outcome, photos, arriving) = settled()
            if !photos.isEmpty {
                try await commit(to: [source, destination]) { requests in
                    requests[0].removeAssets(photos as NSArray)
                    if !arriving.isEmpty { requests[1].addAssets(arriving as NSArray) }
                }
            }
            return outcome
        }
    }

    /// The photos Photos still has of `ids`, hidden ones included.
    private static func assets(_ ids: [String]) -> [String: PHAsset] {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        var found = [String: PHAsset]()
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options).enumerateObjects { asset, _, _ in found[asset.localIdentifier] = asset }
        return found
    }

    /// One of the person's own albums, when Photos lets it be changed this way. Asked first: a change
    /// Photos does not allow raises an Objective-C exception, which Swift cannot catch.
    private static func album(_ id: String, allowing operation: PHCollectionEditOperation, to verb: String) throws(ChangeFailure) -> PHAssetCollection {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw .unknownAlbum(id)
        }
        guard album.assetCollectionType == .album, album.assetCollectionSubtype == .albumRegular, album.canPerform(operation) else {
            throw .refused("Photos does not let the album \"\(album.localizedTitle ?? id)\" \(verb): only an album of your own can.")
        }
        return album
    }

    private static func members(of album: PHAssetCollection) -> [String] {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        var ids = [String]()
        PHAsset.fetchAssets(in: album, options: options).enumerateObjects { asset, _, _ in ids.append(asset.localIdentifier) }
        return ids
    }

    /// A change to albums through their change requests. Photos gives no request for an album it will
    /// not change; then nothing is asked of it and the change fails, never passing as made.
    private static func commit(to albums: [PHAssetCollection], _ changes: @escaping ([PHAssetCollectionChangeRequest]) -> Void) async throws(ChangeFailure) {
        let made = Mutex(false)
        try await commit {
            let requests = albums.compactMap { PHAssetCollectionChangeRequest(for: $0) }
            guard requests.count == albums.count else { return }
            changes(requests)
            made.withLock { $0 = true }
        }
        guard made.withLock({ $0 }) else { throw .refused("Photos gave no way to change the album.") }
    }

    private static func commit(_ changes: @escaping () -> Void) async throws(ChangeFailure) {
        // PhotoKit's objects are not Sendable; the block is the one place they are used, on Photos' own queue.
        nonisolated(unsafe) let changes = changes
        do {
            try await PHPhotoLibrary.shared().performChanges { changes() }
        } catch let error as PHPhotosError where error.code == .userCancelled {
            throw .declined
        } catch let error as CocoaError where error.code == .userCancelled {
            // The same answer, as Foundation's error: which one arrives is Photos' choice.
            throw .declined
        } catch let error as PHPhotosError where error.code == .accessUserDenied {
            throw .access(.denied)
        } catch let error as PHPhotosError where error.code == .accessRestricted {
            throw .access(.restricted)
        } catch {
            throw .failed(error.localizedDescription)
        }
    }
}
