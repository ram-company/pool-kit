import Foundation
@testable import PoolDownloads
import Testing

private func temporaryFolder(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "pool-downloads-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct ChecksumTests {
    @Test func aFileHashesToItsPublishedSHA256() throws {
        let folder = try temporaryFolder("hash")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "abc")
        try Data("abc".utf8).write(to: file)
        #expect(try Checksum.sha256(of: file) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func aMissingFileIsAFailureNotAnEmptyHash() throws {
        let folder = try temporaryFolder("missing")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect {
            try Checksum.sha256(of: folder.appending(path: "gone"))
        } throws: { error in
            guard case DownloadError.failed(let reason)? = error as? DownloadError else { return false }
            return !reason.isEmpty
        }
    }
}

@Suite struct ModelFolderTests {
    private func folder(_ url: URL, weights: String, complete: Bool) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(weights.utf8).write(to: url.appending(path: "weights"))
        if complete { try Data().write(to: url.appending(path: ModelFolder.completeMark)) }
    }

    @Test func aSwapLeavesNothingBesideTheInstalledFolder() throws {
        let root = try temporaryFolder("swap")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "model"), staging = root.appending(path: "model.partial-\(UUID().uuidString)")
        try folder(directory, weights: "old", complete: true)
        try folder(staging, weights: "new", complete: false)

        try ModelFolder.publish(staging, to: directory)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["model"])
        #expect(try String(contentsOf: directory.appending(path: "weights"), encoding: .utf8) == "new")
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: ModelFolder.completeMark).path))
    }

    @Test func aNewAttemptRemovesOnlyTheIdsAttemptsOlderThanADay() throws {
        let fileManager = FileManager.default
        let root = try temporaryFolder("attempts")
        defer { try? fileManager.removeItem(at: root) }
        let id = "model"
        func folder(_ name: String, age: TimeInterval) throws -> URL {
            let url = root.appending(path: name)
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            let file = url.appending(path: "weights")
            try Data("x".utf8).write(to: file)
            let date = Date.now.addingTimeInterval(-age)
            try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            return url
        }
        let installed = try folder(id, age: 3 * ModelFolder.staleAge)
        let stale = try folder("\(id).partial-\(UUID().uuidString)", age: ModelFolder.staleAge + 60)
        let recent = try folder("\(id).partial-\(UUID().uuidString)", age: ModelFolder.staleAge - 60)
        let otherID = try folder("\(id)x.partial-\(UUID().uuidString)", age: 3 * ModelFolder.staleAge)
        // A model added before ids containing `.partial` were refused: a lowercase name is an id, not an attempt.
        let namedLikeAnAttempt = try folder("\(id).partial-\(UUID().uuidString.lowercased())", age: 3 * ModelFolder.staleAge)

        _ = ModelFolder.attempt(for: id, in: root)
        #expect(!fileManager.fileExists(atPath: stale.path))
        #expect(fileManager.fileExists(atPath: recent.path))
        #expect(fileManager.fileExists(atPath: otherID.path))
        #expect(fileManager.fileExists(atPath: namedLikeAnAttempt.path))
        #expect(fileManager.fileExists(atPath: installed.path))
    }
}
