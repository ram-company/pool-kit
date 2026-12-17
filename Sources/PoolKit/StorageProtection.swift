import Darwin
import Foundation
@_spi(PoolCLI) import PoolCategoriesHead
import PoolIndex
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) import PoolPeopleFile
import PoolPlaces
import PoolPlacesGeoNames

/// On iOS and visionOS what PoolKit keeps in the config's directory stays readable and writable while the device is locked,
/// once it has been unlocked after starting: a pass the system starts in the background needs the
/// index, its write-ahead log, the lock and the models, whatever class the host's files default to.
enum StorageProtection {
    /// The directory, so what PoolKit makes there takes its class, and what PoolKit keeps there, files an earlier
    /// version left included. A failure leaves a file as it was.
    static func protect(_ directory: URL) {
        #if os(iOS) || os(visionOS)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        set(directory.path)
        for path in protectedPaths(in: directory) { set(path) }
        #endif
    }

    /// What PoolKit keeps in `directory`, its folders with all they hold: never the host's own files, which may be stricter.
    static func protectedPaths(in directory: URL) -> [String] {
        let manager = FileManager.default
        let people = ((try? manager.contentsOfDirectory(atPath: directory.path)) ?? []).filter(JSONPeopleStore.writes)
        let items = ownedItems(in: directory) + [directory.appending(path: PoolConfig.thumbnailsFolder)] + people.map { directory.appending(path: $0) }
        return items.filter { manager.fileExists(atPath: $0.path) }.flatMap { item in
            let inside = manager.enumerator(atPath: item.path)?.compactMap { ($0 as? String).map { item.appending(path: $0).path } } ?? []
            return [item.path] + inside
        }
    }

    /// The index and what SQLite and the lock make beside it, which a pass may have just made.
    static func protectIndexFiles(of database: URL) {
        #if os(iOS) || os(visionOS)
        for suffix in [""] + PhotoStore.companionSuffixes where FileManager.default.fileExists(atPath: database.path + suffix) {
            set(database.path + suffix)
        }
        #endif
    }

    /// One file PoolKit has just made in the directory.
    static func protectFile(_ path: String) {
        #if os(iOS) || os(visionOS)
        set(path)
        #endif
    }

    /// What PoolKit makes in `directory` and can make again: the index and its companions, the install
    /// lock, the models, the places and the category head, when the file there is PoolKit's pinned head.
    /// Never the directory, which is the host's, nor the people file.
    static func ownedItems(in directory: URL) -> [URL] {
        let database = directory.appending(path: PhotoStore.fileName).path
        let head = PhotoCategoryHead.isInstalled(in: directory) ? [directory.appending(path: PhotoCategoryHead.fileName)] : []
        return ([""] + PhotoStore.companionSuffixes).map { URL(filePath: database + $0) }
            + [URL(filePath: ModelInstallation.lockBase(in: directory).path + IndexLock.suffix)]
            + [SearchModel.root(in: directory), directory.appending(path: Places.folderName)] + head
    }

    /// Keeps what PoolKit owns in `directory` out of device backups, which would carry photo ids and
    /// vectors off the device; called on every open, since a restore or a new file drops the mark.
    static func excludeFromBackup(ownedBy directory: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        for var owned in ownedItems(in: directory) where FileManager.default.fileExists(atPath: owned.path) {
            try? owned.setResourceValues(values)
        }
    }

    #if os(iOS) || os(visionOS)
    private static func set(_ path: String) {
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
    }
    #endif

    /// `error` as the facade's: `.protectedData` when the index's files cannot be opened because the
    /// device has not been unlocked since it started, which leaves every row as it was.
    static func deferral(_ error: IndexError, at database: URL) -> PhotoIndexError {
        isProtected(database.path + IndexLock.suffix) ? .protectedData : .index(error)
    }

    /// Opening a file whose protection class is closed fails with EPERM on iOS and visionOS; a Mac has no such class.
    static func isProtected(_ path: String) -> Bool {
        #if os(iOS) || os(visionOS)
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        if descriptor >= 0 {
            close(descriptor)
            return false
        }
        return errno == EPERM
        #else
        return false
        #endif
    }
}
