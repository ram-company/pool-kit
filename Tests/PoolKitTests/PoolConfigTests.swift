import Foundation
@_spi(PoolCLI) import PoolCategoriesHead
import PoolDownloadsTesting
@_spi(PoolCLI) @testable import PoolKit
@_spi(PoolCLI) import PoolModelsSigLIP
@_spi(PoolCLI) import PoolPeopleFile
import PoolSourcesTesting
import Synchronization
import Testing

@Suite struct PoolConfigTests {
    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "poolkit-config-\(UUID().uuidString)")
    }

    @Test func aStoredIDNamesThePhotosLibraryOrAFolder() throws {
        let photos = InMemoryAssetSource(id: "photos")
        #expect(try AssetSources.source(id: "photos", photoLibrary: photos).id == "photos")
        let folder = temporaryFolder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = AssetSources.folderIDPrefix + folder.path
        #expect(try AssetSources.source(id: id, photoLibrary: photos).id == AssetSources.folderIDPrefix + folder.resolvingSymlinksInPath().path)
        #expect(throws: SourceError.unknownSource("cloud:x")) { try AssetSources.source(id: "cloud:x", photoLibrary: photos) }
    }

    @Test func withoutAPhotosLibraryItsIDIsUnknown() throws {
        #expect(throws: SourceError.unknownSource("photos")) { try AssetSources.source(id: "photos", photoLibrary: nil) }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func theStandardConfigIsPhotosAPeopleFileInTheFolderAndNoFaceModelYet() throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = PoolConfig.standard(directory: directory)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(config.photoLibrary?.id == "photos")
        #expect((config.people as? JSONPeopleStore)?.url == JSONPeopleStore.fileURL(in: directory))
        #expect(config.faces == nil)
        #expect(config.model == .siglip2)
        let other = try #require(SearchModel.catalog.first { !$0.isBuiltIn })
        #expect(throws: ModelError.invalidArgument("The standard setup runs SigLIP 2 only, not \(other.id).")) { try config.makeEmbedding(other) }
        #expect(!config.places.isInstalled)
        #expect(try config.makeScreenshotLabeler(config.model) == nil)
        #expect(config.makePhotoLabeler() == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func aMacKeepsItsMeasuredDefaultsAndAPhoneIndexesWithOneEncoderAndTheGPUOnlyAsAStandIn() {
        #expect(Platform.mac.indexOptions.encoders == 3 && Platform.mac.gpu == .always && Platform.mac.downloadPolicy == .standard)
        let phone = Platform.phone
        #expect(phone.indexOptions.encoders == 1 && phone.indexOptions.localWorkers == 10 && phone.indexOptions.remoteWorkers == 10)
        #expect(phone.gpu == .standInInForeground && !phone.downloadPolicy.allowsExpensiveNetworks)
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func aConfigBuiltWithoutAnInstallerPreparesNothingAndSaysSoWhenItsFilesAreMissing() async throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let standard = try writerConfig(directory: directory, count: 2, backend: SlowBackend(delay: .zero, batches: .init()))
        let built = PoolConfig(
            directory: directory, photoLibrary: standard.photoLibrary, people: standard.people,
            model: standard.model, makeEmbedding: { model throws(ModelError) in throw .notInstalled(model.id) }, openIndex: standard.openIndex,
            indexOptions: standard.indexOptions, downloader: standard.downloader, places: standard.places, textReader: standard.textReader,
            makeScreenshotLabeler: standard.makeScreenshotLabeler, makePhotoLabeler: standard.makePhotoLabeler)
        #expect(built.installMissing == nil)
        let index = PhotoIndex(config: built)
        try await index.prepare()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        do throws(PhotoIndexError) {
            try await index.index()
            Issue.record("indexed without a model")
        } catch {
            guard case .installsNothing = error else { Issue.record("\(error)"); return }
            #expect(error.code == "model.not_installed")
            #expect(error.suggestion.contains("installs nothing"))
        }
        var installing = built
        installing.installMissing = { _, _, _ in }
        do throws(PhotoIndexError) {
            try await PhotoIndex(config: installing).index()
            Issue.record("indexed without a model")
        } catch {
            guard case .model(.notInstalled) = error else { Issue.record("\(error)"); return }
            #expect(error.suggestion.contains("prepare()"))
        }
    }

    /// A backend made before its files are looked for, as SigLIP's is: loading an encoder or embedding text finds them missing.
    private struct MissingFiles: EmbeddingBackend {
        var imageSide: CGFloat { 16 }
        func imageEncoder(_ units: ComputeUnits) async throws(ModelError) -> any ImageEncoding<ModelError> { throw .notInstalled("siglip2") }
        func embed(text: String) async throws(ModelError) -> [Float] { throw .notInstalled("siglip2") }
    }

    @Test @available(macOS 26, iOS 26, visionOS 26, *) func filesFoundMissingWhenAnEncoderLoadsOrTextIsEmbeddedSayTheConfigInstallsNothing() async throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await PhotoIndex(config: writerConfig(directory: directory, count: 2, backend: SlowBackend(delay: .zero, batches: .init()))).index()
        var config = try writerConfig(directory: directory, count: 3, backend: SlowBackend(delay: .zero, batches: .init()))
        config.makeEmbedding = { _ in MissingFiles() }
        config.installMissing = nil
        let index = PhotoIndex(config: config)
        for call in ["index", "search"] {
            do throws(PhotoIndexError) {
                if call == "index" { try await index.index() } else { _ = try await index.search(text: "red") }
                Issue.record("\(call) ran without the model's files")
            } catch {
                guard case .installsNothing = error else { Issue.record("\(call): \(error)"); continue }
            }
        }
    }

    @Test func theStandardInstallCountsWhatItFetchesAndReportsNothingWhenNothingIsMissing() async throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ["vision.bin": Data("vision".utf8), "text.bin": Data("text".utf8), "head.json": Data("head".utf8)]
        let downloader = CannedDownloader()
        var sums: [String: String] = [:]
        for (name, bytes) in files {
            let url = URL(string: "https://assets.downloads.test/\(name)")!
            downloader.answer(url, with: .body(bytes))
            let file = directory.appendingPathExtension(name)
            try bytes.write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            sums[name] = try Checksum.sha256(of: file)
        }
        func url(_ name: String) -> URL { URL(string: "https://assets.downloads.test/\(name)")! }
        let models = try ["vision.bin", "text.bin"].map { name in
            Models.Pin(relativePath: name, url: url(name), byteCount: Int64(files[name]!.count), sha256: try #require(sums[name]))
        }
        let head = PhotoCategoryHead.Pin(url: url("head.json"), byteCount: files["head.json"]!.count, sha256: try #require(sums["head.json"]))
        let total = Int64(files.values.reduce(0) { $0 + $1.count })
        let heard = Mutex<[(Int64, Int64)]>([])
        let install = { () async throws(PhotoIndexError) in
            heard.withLock { $0 = [] }
            try await PoolConfig.installStandard(in: directory, downloader: downloader, models: models, head: head) { done, all in
                heard.withLock { $0.append((done, all)) }
            }
        }

        try await install()
        let vision = Int64(files["vision.bin"]!.count), text = Int64(files["text.bin"]!.count)
        // The model files arrive together, in any order; the head follows them.
        let counts = heard.withLock { $0.map(\.0) }
        #expect(counts.first == 0 && counts.last == total && counts == counts.sorted())
        #expect(counts.contains(vision + text) && !Set(counts).isDisjoint(with: [vision, text]))
        #expect(heard.withLock { $0.allSatisfy { $0.1 == total } })
        try await install()
        #expect(heard.withLock { $0 }.isEmpty)
        // Only the head missing: its bytes are fetched, so they are counted.
        try FileManager.default.removeItem(at: directory.appending(path: PhotoCategoryHead.fileName))
        try await install()
        let headBytes = Int64(files["head.json"]!.count)
        #expect(heard.withLock { $0.map { [$0.0, $0.1] } } == [[0, headBytes], [headBytes, headBytes]])
    }
}
