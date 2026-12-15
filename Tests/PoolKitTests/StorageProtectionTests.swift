import Foundation
@testable import PoolKit
import Testing

@Suite struct StorageProtectionTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "poolkit-backup-\(UUID().uuidString)")

    private func isExcluded(_ url: URL) throws -> Bool {
        try #require(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup)
    }

    @Test func whatPoolKitOwnsIsKeptOutOfBackupsAndTheHostsFolderAndPeopleAreNot() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let owned = StorageProtection.ownedItems(in: directory)
        #expect(Set(owned.map(\.lastPathComponent)) == ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm", "index.sqlite.lock", "index.sqlite.vectors", "index.sqlite.vectors.new", "index.sqlite.vectors.lock", "install.lock", "Models", "Places"])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for url in owned {
            if ["Models", "Places"].contains(url.lastPathComponent) {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try Data().write(to: url)
            }
        }
        let people = directory.appending(path: "people.json")
        try Data().write(to: people)
        // A file of the head's name that is not PoolKit's pinned head is the host's.
        let hostsCategories = directory.appending(path: "photo-categories.json")
        try Data("{}".utf8).write(to: hostsCategories)

        StorageProtection.excludeFromBackup(ownedBy: directory)

        for url in owned { #expect(try isExcluded(url), "\(url.lastPathComponent)") }
        #expect(try !isExcluded(directory))
        #expect(try !isExcluded(people))
        #expect(try !isExcluded(hostsCategories))
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aPassMarksTheIndexOnIOSAndLeavesItAloneOnAMac() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try writerConfig(directory: directory, count: 2, backend: SlowBackend(delay: .zero, batches: .init()))
        try await PhotoIndex(config: config).index()
        let index = directory.appending(path: "index.sqlite")
        #if os(iOS) || os(visionOS)
        #expect(try isExcluded(index))
        #else
        #expect(try !isExcluded(index))
        #endif
        #expect(try !isExcluded(directory))
    }
}
