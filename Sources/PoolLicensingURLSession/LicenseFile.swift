import Darwin
import Foundation

/// The install's License Check record, as `license.json` in PoolKit's folder.
struct LicenseRecord: Codable, Hashable, Sendable {
    static let currentVersion = 1

    var version = Self.currentVersion
    /// The install id: random, made once, the only thing about the device that is sent.
    var install: String
    /// `PublishableKey.fingerprint` of the key `state` belongs to.
    var key: String
    var state: LicenseState
}

/// Reads and changes the record. Every change holds `license.json.lock` and replaces the file in one rename, so two
/// processes or two clients on one folder never both claim an attempt or both make an install id, and a reader
/// never sees half a file.
struct LicenseFile: Sendable {
    static let fileName = "license.json"

    enum Failure: Error, Hashable {
        /// Another process or client holds the lock: it is checking now.
        case busy
        /// The file is there but cannot be read: before the device's first unlock, or a newer version wrote it.
        case unreadable(String)
        case unwritable(String)
    }

    let url: URL

    init(directory: URL) {
        url = directory.appending(path: Self.fileName)
    }

    private var lockURL: URL { url.appendingPathExtension("lock") }

    /// The record without taking the lock; nil when there is none yet.
    func read() throws(Failure) -> LicenseRecord? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            throw .unreadable(error.localizedDescription)
        }
        guard let record = try? JSONDecoder().decode(LicenseRecord.self, from: data), record.version == LicenseRecord.currentVersion else {
            throw .unreadable("\(Self.fileName) is not a record this version reads.")
        }
        return record
    }

    /// Lets `change` decide from the record under the lock, and writes the record it returns when that differs.
    /// Never waits for the lock.
    func update<T>(_ change: (LicenseRecord?) -> (record: LicenseRecord?, result: T)) throws(Failure) -> T {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw .unwritable(error.localizedDescription)
        }
        let lock = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw .unreadable(String(cString: strerror(errno))) }
        defer { close(lock) }
        Self.protect(lockURL)
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw .busy }
            throw .unreadable(String(cString: strerror(errno)))
        }
        let current = try read()
        let (record, result) = change(current)
        if let record, record != current { try write(record) }
        return result
    }

    private func write(_ record: LicenseRecord) throws(Failure) {
        var partial = url.deletingLastPathComponent().appending(path: "\(Self.fileName).\(UUID().uuidString).partial")
        do {
            let data = try JSONEncoder().encode(record)
            let descriptor = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))]) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            // Set on every new file: the rename puts this file, and its attributes, in place of the last.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try partial.setResourceValues(values)
            Self.protect(partial)
            guard rename(partial.path, url.path) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
            }
        } catch {
            unlink(partial.path)
            throw .unwritable(error.localizedDescription)
        }
    }

    /// On iOS and visionOS, readable once the device was unlocked after starting, as the rest of PoolKit's folder: a pass the
    /// system starts while the device is locked may be PoolKit's first work.
    private static func protect(_ file: URL) {
        #if os(iOS) || os(visionOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: file.path)
        #endif
    }
}
