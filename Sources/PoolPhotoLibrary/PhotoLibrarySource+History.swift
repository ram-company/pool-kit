public import Foundation
internal import Photos
public import PoolSources

extension PhotoLibrarySource {
    /// Where Photos' history of changes stands now. Only under full access: a selection's history does not
    /// tell which photos the person shares, so a pass under `limited` lists the selection every time.
    public func changePosition() async -> Data? {
        guard library.access() == .authorized else { return nil }
        return await Task { @concurrent in
            Self.position(archived: Self.archived(PHPhotoLibrary.shared().currentChangeToken), fields: .current)
        }.value
    }

    /// The photos Photos' history names since `position`, settled by what the library holds now. Nil when
    /// the history no longer reaches back that far, cannot give a change's details, or was saved by a
    /// listing that read other fields (the system started giving captions, say). An unavailable library
    /// throws, as its listing does: its history is no answer either.
    public func changes(since position: Data) async throws(SourceError) -> SourceChanges? {
        guard library.access() == .authorized else { return nil }
        let isAvailable = library.isAvailable
        return try await Self.listing { stop in
            Self.whileAvailable(isAvailable) { () -> SourceChanges? in
                guard let archived = Self.archived(from: position, fields: .current), let token = Self.token(from: archived),
                    let named = Self.history(since: token, stop: stop) else { return nil }
                let ids = Array(named.ids)
                var current = [PhotoRecord]()
                PHAsset.fetchAssets(withLocalIdentifiers: ids, options: Self.listingOptions()).enumerateObjects { asset, _, halt in
                    if !stop.ends(halt) { current.append(PhotoRecord(asset, stored: nil)) }
                }
                let total = PHAsset.fetchAssets(with: Self.listingOptions()).count
                let end = named.end.map(Self.archived) ?? archived
                return SourceChanges(named: named.ids, current: current, total: total, position: Self.position(archived: end, fields: .current))
            }
        }.get()
    }

    /// The ids the history names after `token`, and the last change's token: the position those changes cover.
    private static func history(since token: PHPersistentChangeToken, stop: ListingStop) -> (ids: Set<String>, end: PHPersistentChangeToken?)? {
        guard let changes = try? PHPhotoLibrary.shared().fetchPersistentChanges(since: token) else { return nil }
        var ids = Set<String>(), end: PHPersistentChangeToken?
        for change in changes {
            guard !stop.isSet, let details = try? change.changeDetails(for: .asset) else { return nil }
            ids.formUnion(details.insertedLocalIdentifiers)
            ids.formUnion(details.updatedLocalIdentifiers)
            ids.formUnion(details.deletedLocalIdentifiers)
            end = change.changeToken
        }
        return (ids, end)
    }

    private static func archived(_ token: PHPersistentChangeToken) -> Data {
        // A token always archives: it is NSSecureCoding and holds no object an archive refuses.
        (try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)) ?? Data()
    }

    private static func token(from archived: Data) -> PHPersistentChangeToken? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: archived)
    }

    /// Which of a photo's fields a listing on this system reads; each system adds to the one before.
    enum ListingFields: UInt8, CaseIterable {
        case beforeOS26 = 1
        /// The file type and the date it joined the library.
        case typeAndAddedDate = 2
        /// Captions, keywords and ratings too.
        case captionsAndRatings = 3

        static var current: Self {
            if #available(macOS 27, iOS 27, visionOS 27, *) { .captionsAndRatings }
            else if #available(macOS 26, iOS 26, visionOS 26, *) { .typeAndAddedDate } else { .beforeOS26 }
        }
    }

    /// A saved position: one byte for the fields its listing read, then the archived token.
    static func position(archived: Data, fields: ListingFields) -> Data {
        Data([fields.rawValue]) + archived
    }

    static func archived(from position: Data, fields: ListingFields) -> Data? {
        guard position.first == fields.rawValue, position.count > 1 else { return nil }
        return position.dropFirst()
    }
}
