import Foundation
@_spi(PoolCLI) import PoolCategoriesHead
import PoolDownloads
import PoolDownloadsTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolModelsSigLIP
import Testing

/// Where the model files live: the config's directory unless the app names a folder of its own, which two of its apps may share.
@Suite struct ModelDirectoryTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "poolkit-models-\(UUID().uuidString)")

    private static func url(_ name: String) -> URL { URL(string: "https://assets.downloads.test/\(name)")! }

    private static func hash(_ bytes: Data) throws -> String {
        let file = FileManager.default.temporaryDirectory.appending(path: "poolkit-hash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)
        return try Checksum.sha256(of: file)
    }

    /// Two model files and the head, with what each address answers.
    private static func pins() throws -> (models: [Models.Pin], head: PhotoCategoryHead.Pin, replies: [URL: CannedDownloader.Reply]) {
        let vision = Data("vision".utf8), text = Data("text".utf8), head = Data("head".utf8)
        let models = [
            Models.Pin(relativePath: "vision.bin", url: url("vision.bin"), byteCount: Int64(vision.count), sha256: try hash(vision)),
            Models.Pin(relativePath: "text.bin", url: url("text.bin"), byteCount: Int64(text.count), sha256: try hash(text)),
        ]
        let headPin = PhotoCategoryHead.Pin(url: url("head.json"), byteCount: head.count, sha256: try hash(head))
        return (models, headPin, [url("vision.bin"): .body(vision), url("text.bin"): .body(text), url("head.json"): .body(head)])
    }

    private func config(_ app: String, models: URL? = nil) -> PoolConfig {
        var config = PoolConfig.standard(directory: root.appending(path: app), modelDirectory: models)
        config.photoLibrary = nil
        config.resumesUnfinishedWork = false
        return config
    }

    @Test func withoutAModelDirectoryTheModelsLiveInTheConfigsDirectory() {
        let config = config("app")
        #expect(config.modelDirectory == config.directory)
    }

    @Test func twoAppsGivenOneModelDirectoryShareItsInstallAndKeepTheirOwnIndexes() {
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appending(path: "shared")
        let one = PhotoIndex(config: config("one", models: models)), other = PhotoIndex(config: config("other", models: models))
        #expect(one.config.modelDirectory == models && one.config.directory == root.appending(path: "one"))
        #expect(one.installation === other.installation)
        #expect(one.writer !== other.writer)
        #expect(PhotoIndex(config: config("third")).installation !== one.installation)
    }

    /// The second app finds the first one's files in the folder it is given and downloads nothing.
    @Test func anInstallAlreadyInTheModelDirectoryIsFoundAndNotFetchedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appending(path: "shared")
        let (pins, head, replies) = try Self.pins()
        let first = CannedDownloader(replies)
        try await PoolConfig.installStandard(in: models, downloader: first, models: pins, head: head) { _, _ in }
        #expect(first.requests.count == 3)
        #expect(Models.isInstalled(in: models, pins: pins) && PhotoCategoryHead.isInstalled(in: models, pin: head))

        let second = CannedDownloader()
        try await PoolConfig.installStandard(in: models, downloader: second, models: pins, head: head) { _, _ in }
        #expect(second.requests.isEmpty)
    }
}
