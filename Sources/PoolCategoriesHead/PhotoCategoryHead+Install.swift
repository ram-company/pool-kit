public import Foundation
public import PoolCategories
public import PoolDownloads

/// The head's weights are Pool's own, published on Hugging Face and pinned here by revision and SHA-256:
/// fetched once into a folder the host gives, never bundled.
extension PhotoCategoryHead {
    package struct Pin: Sendable {
        package let url: URL
        package let byteCount: Int
        package let sha256: String

        package init(url: URL, byteCount: Int, sha256: String) {
            self.url = url
            self.byteCount = byteCount
            self.sha256 = sha256
        }
    }

    package static let published = Pin(
        url: URL(string: "https://huggingface.co/poolday/pool-photo-categories/resolve/6047d7bf4cdfe997b06c6e54483f12042d5f24a4/photo-categories.json")!,
        byteCount: 37_242,
        sha256: "ba2f3ddbcf05f7759086fd2649ba210b920a5c9fcd7dc904578782b647afe7a8",
    )

    /// The file the install writes into the folder it is given.
    public static let fileName = "photo-categories.json"

    /// Whether `folder` holds the pinned head, byte for byte.
    public static func isInstalled(in folder: URL) -> Bool {
        isInstalled(in: folder, pin: published)
    }

    /// The pinned head in `folder`, or nil when it is not installed there.
    public static func installed(in folder: URL) -> PhotoCategoryHead? {
        installed(in: folder, pin: published)
    }

    /// Fetches the head into `folder` unless it is already there. Nothing is placed before its checksum
    /// matches; a head of another revision standing there is replaced, and a file that is no head is left alone.
    public static func install(in folder: URL, downloader: some Downloader) async throws(CategoryError) {
        try await install(in: folder, pin: published, downloader: downloader)
    }

    package static func isInstalled(in folder: URL, pin: Pin) -> Bool {
        let file = folder.appending(path: fileName)
        guard (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize == pin.byteCount else { return false }
        return (try? Checksum.sha256(of: file)) == pin.sha256
    }

    static func installed(in folder: URL, pin: Pin) -> PhotoCategoryHead? {
        guard isInstalled(in: folder, pin: pin) else { return nil }
        return (try? Data(contentsOf: folder.appending(path: fileName))).flatMap { try? PhotoCategoryHead(json: $0) }
    }

    package static func install(in folder: URL, pin: Pin, downloader: some Downloader) async throws(CategoryError) {
        guard !isInstalled(in: folder, pin: pin) else { return }
        try refuseAnotherFile(in: folder)
        try place(await fetch(pin, downloader: downloader), in: folder)
    }

    /// The head fetched and checked, where its downloader left it: `place(_:in:)` puts it in place, and the caller
    /// removes it otherwise. Nothing in a models folder changes.
    package static func fetch(_ pin: Pin, downloader: some Downloader) async throws(CategoryError) -> URL {
        let fileManager = FileManager.default
        let (downloaded, status): (URL, Int?)
        do throws(DownloadError) { (downloaded, status) = try await downloader.download(from: pin.url) } catch { throw CategoryError(error) }
        do throws(CategoryError) {
            if let status, !(200..<300).contains(status) { throw .downloadFailed("HTTP \(status)") }
            let hash: String
            do throws(DownloadError) { hash = try Checksum.sha256(of: downloaded) } catch { throw CategoryError(error) }
            guard hash == pin.sha256 else { throw .downloadFailed("the photo category head failed verification") }
            if Task.isCancelled { throw .cancelled }
            return downloaded
        } catch {
            try? fileManager.removeItem(at: downloaded)
            throw error
        }
    }

    /// Puts a fetched head in place, unless a file that is no head arrived there meanwhile; the fetched file is removed either way.
    package static func place(_ fetched: URL, in folder: URL) throws(CategoryError) {
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: fetched) }
        try refuseAnotherFile(in: folder)
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            // Written beside its destination and renamed, so another volume or a crash never leaves part of it.
            try Data(contentsOf: fetched).write(to: folder.appending(path: fileName), options: .atomic)
        } catch {
            throw .downloadFailed(error.localizedDescription)
        }
    }

    private static func refuseAnotherFile(in folder: URL) throws(CategoryError) {
        let destination = folder.appending(path: fileName)
        guard FileManager.default.fileExists(atPath: destination.path),
              (try? Data(contentsOf: destination)).flatMap({ try? PhotoCategoryHead(json: $0) }) == nil else { return }
        throw .downloadFailed("\(destination.path) is not a photo category head; move it away to install one")
    }
}

extension CategoryError {
    init(_ error: DownloadError) {
        self = switch error {
        case .failed(let reason): .downloadFailed(reason)
        case .cancelled: .cancelled
        }
    }
}
