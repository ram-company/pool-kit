import Darwin
package import Foundation

/// A small file written whole: a new file under another name, synced, renamed into place, and the folder
/// synced, so a power cut leaves either the old file or the new one. Every record PoolKit keeps as a file is
/// written this way: unfinished work, the background state, the people file and the License Check's record.
package enum DurableFile {
    /// The file that could not be written, and why.
    package struct Failure: Error, Sendable {
        package let reason: String
    }

    /// Writes `data` as `file`, readable on iOS and visionOS once the device was unlocked after starting.
    /// `partial` is the name it is written under first: a writer that holds a lock may reuse one, anyone
    /// else gets a name of its own. `excludedFromBackup` marks the new file, which the rename puts in place.
    package static func write(_ data: Data, to file: URL, partial: URL? = nil, excludedFromBackup: Bool = false) throws(Failure) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var partial = partial ?? URL(filePath: file.path + ".partial-\(UUID().uuidString)")
        unlink(partial.path)
        let descriptor = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure(reason: "Could not write \(file.path): \(String(cString: strerror(errno)))") }
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        let synced = flush(descriptor)
        close(descriptor)
        guard written == data.count, synced == 0 else {
            unlink(partial.path)
            throw Failure(reason: "Could not write \(file.path)")
        }
        if excludedFromBackup {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? partial.setResourceValues(values)
        }
        #if os(iOS) || os(visionOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: partial.path)
        #endif
        guard rename(partial.path, file.path) == 0 else {
            unlink(partial.path)
            throw Failure(reason: "Could not write \(file.path): \(String(cString: strerror(errno)))")
        }
        syncFolder(of: file)
    }

    /// A rename or removal is in the folder: without this a power cut could bring the old entry back.
    package static func syncFolder(of file: URL) {
        let folder = open(file.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        guard folder >= 0 else { return }
        _ = flush(folder)
        close(folder)
    }

    /// `fsync` leaves data in the drive's cache on Apple's systems; `F_FULLFSYNC` asks the drive to write it (fsync(2)).
    private static func flush(_ descriptor: Int32) -> Int32 {
        fcntl(descriptor, F_FULLFSYNC) == 0 ? 0 : fsync(descriptor)
    }
}
