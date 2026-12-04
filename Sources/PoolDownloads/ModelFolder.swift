public import Foundation

/// How downloaded models are staged and put in place: each attempt builds in a folder of its own, so
/// two installs of one id at once can neither remove nor publish each other's work.
public enum ModelFolder: Sendable {
    /// An install takes minutes, so an attempt folder untouched this long belongs to no live install.
    static let staleAge: TimeInterval = 24 * 60 * 60

    /// Written into a model's folder as the last step of its install, unless the install names its own mark.
    public static let completeMark = ".complete"
    static let attemptMarker = ".partial-"

    /// Whether `name` is an attempt folder exactly as `attempt(for:in:)` names it, for `id` when given.
    /// An id is lowercase, so a name ending in a UUID as written here is never an installed model.
    static func isAttempt(_ name: String, of id: String? = nil) -> Bool {
        guard let marker = name.range(of: attemptMarker, options: .backwards), marker.lowerBound > name.startIndex else { return false }
        let suffix = String(name[marker.upperBound...])
        guard UUID(uuidString: suffix)?.uuidString == suffix else { return false }
        return id.map { String(name[..<marker.lowerBound]) == $0 } ?? true
    }

    /// Whether a folder in a models root is one an install made: an attempt, or a folder holding the
    /// completion mark every install writes last. A manifest alone may be a person's own export; a link is never one.
    public static func isMadeByInstall(_ folder: URL, mark: String = completeMark) -> Bool {
        guard (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.type] as? FileAttributeType == .typeDirectory else { return false }
        return isAttempt(folder.lastPathComponent)
            || (try? FileManager.default.attributesOfItem(atPath: folder.appending(path: mark).path)) != nil
    }

    /// A new attempt's folder; the id's attempts killed before their own cleanup ran are removed.
    public static func attempt(for id: String, in root: URL) -> URL {
        let fileManager = FileManager.default
        let prefix = "\(id)\(attemptMarker)"
        let names = (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where isAttempt(name, of: id) {
            let folder = root.appending(path: name)
            if let newest = newestModification(in: folder), Date.now.timeIntervalSince(newest) > staleAge {
                try? fileManager.removeItem(at: folder)
            }
        }
        return root.appending(path: "\(prefix)\(UUID().uuidString)")
    }

    private static func newestModification(in folder: URL) -> Date? {
        let key = URLResourceKey.contentModificationDateKey
        let own = try? folder.resourceValues(forKeys: [key]).contentModificationDate
        let inside = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [key])?.compactMap { item in
            try? (item as? URL)?.resourceValues(forKeys: [key]).contentModificationDate
        } ?? []
        return ([own].compactMap { $0 } + inside).max()
    }

    /// Puts `staging` in place of `directory` in one step. The completion mark goes into the staged
    /// folder first, so the installed folder is whole at every moment and stays as it was on failure.
    public static func publish(_ staging: URL, to directory: URL, mark: String = completeMark) throws {
        let fileManager = FileManager.default
        try Data().write(to: staging.appending(path: mark), options: .atomic)
        if fileManager.fileExists(atPath: directory.path) {
            _ = try fileManager.replaceItemAt(directory, withItemAt: staging, options: .usingNewMetadataOnly)
        } else {
            try fileManager.moveItem(at: staging, to: directory)
        }
    }
}
