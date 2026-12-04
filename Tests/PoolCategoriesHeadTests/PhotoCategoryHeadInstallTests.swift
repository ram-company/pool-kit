import CryptoKit
import Foundation
@_spi(PoolCLI) import PoolCategories
@_spi(PoolCLI) @testable import PoolCategoriesHead
import PoolDownloads
import PoolDownloadsTesting
import Testing

struct PhotoCategoryHeadInstallTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "head-install-\(UUID().uuidString)")
    private let url = URL(string: "https://example.test/photo-categories.json")!

    /// A valid head of two labels over one dimension.
    private let bytes: Data = {
        let weights = [Float16(1), 0, 0, 0].withUnsafeBufferPointer { Data(buffer: $0) }
        return try! JSONSerialization.data(withJSONObject: [
            "revision": 1, "dimension": 1, "labels": ["Food", "Other"], "weights": weights.base64EncodedString(),
        ])
    }()

    private var pin: PhotoCategoryHead.Pin {
        .init(url: url, byteCount: bytes.count, sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
    }

    private var file: URL { folder.appending(path: PhotoCategoryHead.fileName) }

    @Test func theInstallPlacesTheCheckedFileAndTheLoaderReadsIt() async throws {
        let downloader = CannedDownloader([url: .body(bytes)])
        #expect(PhotoCategoryHead.installed(in: folder, pin: pin) == nil)
        try await PhotoCategoryHead.install(in: folder, pin: pin, downloader: downloader)
        #expect(try Data(contentsOf: file) == bytes)
        #expect(PhotoCategoryHead.installed(in: folder, pin: pin)?.labels == ["Food", "Other"])
        try await PhotoCategoryHead.install(in: folder, pin: pin, downloader: downloader)
        #expect(downloader.requests.count == 1)
    }

    @Test func aHeadOfAnotherRevisionIsReplacedAndAFileThatIsNoHeadIsLeftAlone() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let older = try JSONSerialization.data(withJSONObject: [
            "revision": 0, "dimension": 1, "labels": ["Food", "Other"],
            "weights": [Float16](repeating: 0, count: 4).withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString(),
        ])
        try older.write(to: file)
        let replaced = try #require(try file.resourceValues(forKeys: [.fileIdentifierKey]).fileIdentifier)
        #expect(!PhotoCategoryHead.isInstalled(in: folder, pin: pin))
        try await PhotoCategoryHead.install(in: folder, pin: pin, downloader: CannedDownloader([url: .body(bytes)]))
        #expect(try Data(contentsOf: file) == bytes)
        // Readers of the directory know a new head by its file identity, so an install must place a new file.
        let placed = try #require(try file.resourceValues(forKeys: [.fileIdentifierKey]).fileIdentifier)
        #expect(placed != replaced)

        let theirs = Data(#"{"albums":["mine"]}"#.utf8)
        try theirs.write(to: file)
        let downloader = CannedDownloader([url: .body(bytes)])
        await #expect(throws: CategoryError.downloadFailed("\(file.path) is not a photo category head; move it away to install one")) {
            try await PhotoCategoryHead.install(in: folder, pin: pin, downloader: downloader)
        }
        #expect(try Data(contentsOf: file) == theirs)
        #expect(downloader.requests.isEmpty)
    }

    /// Puts another file where the head goes while it downloads.
    private struct Interloper: Downloader {
        let canned: CannedDownloader, file: URL, theirs: Data

        func download(_ request: URLRequest) async throws(DownloadError) -> (file: URL, status: Int?) {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try theirs.write(to: file)
            } catch {
                Issue.record("could not put the other file in place: \(error)")
            }
            return try await canned.download(request)
        }

        func data(for request: URLRequest) async throws(DownloadError) -> (data: Data, status: Int?) {
            try await canned.data(for: request)
        }
    }

    @Test func aFileThatArrivesDuringTheDownloadIsLeftAlone() async throws {
        let theirs = Data(#"{"albums":["mine"]}"#.utf8)
        let downloader = Interloper(canned: CannedDownloader([url: .body(bytes)]), file: file, theirs: theirs)
        await #expect(throws: CategoryError.downloadFailed("\(file.path) is not a photo category head; move it away to install one")) {
            try await PhotoCategoryHead.install(in: folder, pin: pin, downloader: downloader)
        }
        #expect(try Data(contentsOf: file) == theirs)
    }

    @Test func nothingIsPlacedBeforeTheChecksumMatches() async throws {
        let altered = CannedDownloader([url: .body(bytes + Data(" ".utf8))])
        await #expect(throws: CategoryError.downloadFailed("the photo category head failed verification")) {
            try await PhotoCategoryHead.install(in: folder, pin: pin, downloader: altered)
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await #expect(throws: CategoryError.downloadFailed("HTTP 404")) {
            try await PhotoCategoryHead.install(in: folder, pin: pin, downloader: CannedDownloader([url: .body(bytes, status: 404)]))
        }
        await #expect(throws: CategoryError.downloadFailed("offline")) {
            try await PhotoCategoryHead.install(in: folder, pin: pin, downloader: CannedDownloader([url: .failure("offline")]))
        }
        await #expect(throws: CategoryError.cancelled) {
            try await PhotoCategoryHead.install(in: folder, pin: pin, downloader: CannedDownloader([url: .cancellation]))
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))

        // A transfer resumed from where it stopped ends with 206 and the whole file.
        try await PhotoCategoryHead.install(in: folder, pin: pin, downloader: CannedDownloader([url: .body(bytes, status: 206)]))
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func thePublishedPinIsARevisionOfPoolsOwnRepository() {
        let pin = PhotoCategoryHead.published
        #expect(pin.url.host() == "huggingface.co")
        #expect(pin.url.path().hasPrefix("/poolday/pool-photo-categories/resolve/"))
        #expect(pin.url.pathComponents[4].count == 40)
        #expect(pin.url.lastPathComponent == PhotoCategoryHead.fileName)
    }
}
