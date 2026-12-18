public import Foundation
public import PoolDownloads
public import PoolModels
import Synchronization
internal import SearchEmbeddingKit

/// Pool's SigLIP 2 files, each fetched from its pinned address and checked against the SHA-256 pinned here.
public enum Models: Sendable {
    /// The category-classifier version pinned below; labels from another version are re-made.
    public static let categoryClassifierVersion = 1

    public static func hasCategoryClassifier(in data: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory(in: data).appending(path: "category_classifier.mlmodelc").path)
    }

    /// The files' folder among the models in the data folder `data`.
    public static func directory(in data: URL) -> URL {
        SearchModel.root(in: data).appending(path: "siglip2")
    }

    /// Holds the install's signature once every file is placed and checked.
    private static func completeMarker(in data: URL) -> URL { directory(in: data).appending(path: ".complete-2") }

    /// Every pinned file's path and SHA-256, one per line: what a complete install of these files holds in its mark.
    package static func signature(of pins: [Pin]) -> String {
        pins.map(line).sorted().joined(separator: "\n")
    }

    private static func line(of pin: Pin) -> String { "\(pin.relativePath) \(pin.sha256)" }

    /// The lines of the mark in the folder: none in the empty mark of 0.4, nil where no install ever completed.
    private static func markedLines(in data: URL) -> Set<String>? {
        guard let mark = try? String(contentsOf: completeMarker(in: data), encoding: .utf8) else { return nil }
        return Set(mark.split(separator: "\n").map(String.init))
    }

    /// Whether the folder holds a complete install of this build's files. Apps may share a model folder: one another
    /// build of PoolKit completed, with other files, or one whose file was changed, is not this build's install.
    public static func isInstalled(in data: URL) -> Bool {
        isInstalled(in: data, pins: published)
    }

    /// The mark names every one of `pins`, and each file is there at its pinned size; each was checked against its SHA-256 as it was placed.
    /// The mark may name more: a whole install holds the image model's files for an app that asks for those alone.
    /// An empty mark is what 0.4 wrote over the same files: it counts while every size matches, and the next install writes the list.
    package static func isInstalled(in data: URL, pins: [Pin]) -> Bool {
        guard let marked = markedLines(in: data), marked.isEmpty || marked.isSuperset(of: pins.map(line)) else { return false }
        let folder = directory(in: data)
        return pins.allSatisfy { pin in
            (try? folder.appending(path: pin.relativePath).resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) == pin.byteCount
        }
    }

    /// Points the engine at the installed files once they are this build's install. The engine keeps one list of folders for the whole process.
    public static func activate(in data: URL) throws(ModelError) {
        try activate(in: data, pins: published)
    }

    /// Points the engine at the installed files once an install of `pins` is complete: the image encoder reads only the image model's.
    static func activate(in data: URL, pins: [Pin]) throws(ModelError) {
        guard isInstalled(in: data, pins: pins) else { throw .notInstalled(SearchModel.siglip2.id) }
        ModelAssetSearchPaths.setInstalledDirectories([directory(in: data)])
    }

    /// The image model's files among `pins`: all the image encoder reads, and all an app that searches no text installs.
    package static func imageModel(among pins: [Pin] = published) -> [Pin] {
        pins.filter { $0.relativePath.hasPrefix("siglip2_base_patch16_224_image_batch.mlmodelc/") }
    }

    /// Whether the image model's files are this build's and in place, while the rest of an install may still be on its
    /// way. Sizes first, then checksums: another build's files of the same sizes, left in a shared folder or about to
    /// be replaced by an update, are not this build's image model.
    package static func isImageModelPlaced(in data: URL, pins: [Pin] = published) -> Bool {
        let folder = directory(in: data)
        let files = imageModel(among: pins)
        guard !files.isEmpty else { return false }
        if isInstalled(in: data, pins: files) { return true }
        let sized = files.allSatisfy { pin in
            (try? folder.appending(path: pin.relativePath).resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) == pin.byteCount
        }
        return sized && files.allSatisfy { matches($0, in: folder) }
    }

    /// Each image model file's checksum result, by path and file: asked on every progress report of an install, a file
    /// of the right size that is not this build's is hashed once, not again until another file takes its place.
    private static let checked = Mutex<[String: (file: UInt64, matches: Bool)]>([:])

    private static func matches(_ pin: Pin, in folder: URL) -> Bool {
        let url = folder.appending(path: pin.relativePath)
        guard let file = (try? url.resourceValues(forKeys: [.fileIdentifierKey]))?.fileIdentifier else {
            return (try? Checksum.sha256(of: url)) == pin.sha256
        }
        if let known = checked.withLock({ $0[url.path] }), known.file == file { return known.matches }
        let matches = (try? Checksum.sha256(of: url)) == pin.sha256
        checked.withLock { $0[url.path] = (file, matches) }
        return matches
    }

    /// Points the engine at the folder for the image model's compile alone, once `isImageModelPlaced(in:)` holds: every
    /// other load still goes through `activate`, which refuses until an install of the files it reads is complete.
    static func activateImageModel(in data: URL) {
        ModelAssetSearchPaths.setInstalledDirectories([directory(in: data)])
    }

    /// One file as this build accepts it. The checksum ships with the code, not from the server that holds
    /// the file, so a file changed there is refused; a versioned address keeps working after a newer version.
    package struct Pin: Sendable {
        package let relativePath: String
        package let url: URL
        package let byteCount: Int64
        package let sha256: String

        package init(relativePath: String, url: URL, byteCount: Int64, sha256: String) {
            self.relativePath = relativePath
            self.url = url
            self.byteCount = byteCount
            self.sha256 = sha256
        }
    }

    private static func pin(_ asset: String, _ relativePath: String, _ byteCount: Int64, _ sha256: String) -> Pin {
        Pin(relativePath: relativePath, url: URL(string: "https://models.pool.day/models/\(asset)/1/\(relativePath)")!, byteCount: byteCount, sha256: sha256)
    }

    /// Version 1 of `siglip2-vision`, `siglip2-text-embeds` and `category-classifier`, 376,215,237 bytes in all.
    package static let published: [Pin] = [
        pin("siglip2-vision", "siglip2_base_patch16_224_image_batch.mlmodelc/analytics/coremldata.bin", 243, "21fd7e4f872ee506909cf2eea2226b78f535ef548edda411c43f9877b69725d1"),
        pin("siglip2-vision", "siglip2_base_patch16_224_image_batch.mlmodelc/coremldata.bin", 823, "ba4bdfec6cdc644e86c9b7614ff31c721348aade9df840d5deeb5957346c6e06"),
        pin("siglip2-vision", "siglip2_base_patch16_224_image_batch.mlmodelc/metadata.json", 2_766, "f30ba78118d7d4e2a8a09e4f8a098c90f6de27412e0ae301703fb7683b38f54a"),
        pin("siglip2-vision", "siglip2_base_patch16_224_image_batch.mlmodelc/model.mil", 158_298, "4d6f4c7ca8d8e28a2a1f4f35f4e319d8fc3418c6c19f17a719b593999e0a00cc"),
        pin("siglip2-vision", "siglip2_base_patch16_224_image_batch.mlmodelc/weights/weight.bin", 92_501_504, "906138fa041e6488be9b05b84683b4b918558f39e38e16efe65448b9e3cf0ba1"),
        pin("siglip2-text-embeds", "siglip2_base_patch16_224_text_embeds.mlmodelc/analytics/coremldata.bin", 243, "f25d36b0d848ca641376a011dd1cb590c13e5c0345d2c737315e1f2c601fe5d3"),
        pin("siglip2-text-embeds", "siglip2_base_patch16_224_text_embeds.mlmodelc/coremldata.bin", 581, "c8a7728ae6c833cfd334fbceb5a6c7ecf124343312a1a5db0435e8e6c13e3095"),
        pin("siglip2-text-embeds", "siglip2_base_patch16_224_text_embeds.mlmodelc/metadata.json", 2_322, "1a1fab0f54b4b2d4f30253e2f2bbb8a7812088a7e665fc18478462ac65818821"),
        pin("siglip2-text-embeds", "siglip2_base_patch16_224_text_embeds.mlmodelc/model.mil", 148_520, "c031b7733ba77abc1c00d87a1e997ab69b9c15fe5d70abfbe72df1c01b878c35"),
        pin("siglip2-text-embeds", "siglip2_base_patch16_224_text_embeds.mlmodelc/weights/weight.bin", 85_873_152, "f53ab53e160ce816a706d68facd49c7457000d69701e6300cba89ee6c0bcbd06"),
        pin("siglip2-text-embeds", "siglip2_base_patch16_224_text_token_embedding_int8.bin", 196_608_000, "d0cf997734690622352a6ad678c73fead632da501d4c1a592f6e095cdb29f789"),
        pin("siglip2-text-embeds", "siglip2_base_patch16_224_text_token_embedding_scales.bin", 512_000, "c3884e0b39fca20f4aa2b23560b6b2c42ec6738fe29f2b85e6fbf934769b2d84"),
        pin("category-classifier", "category_classifier.mlmodelc/analytics/coremldata.bin", 243, "b7e66d59fdc4d1da4acc968a94be8428645759169d0a61f481c6b8763713080c"),
        pin("category-classifier", "category_classifier.mlmodelc/coremldata.bin", 732, "939f55ea6afe2b73ee4db6b47a6c06f941882da8676109934fbc313d0abfe4ff"),
        pin("category-classifier", "category_classifier.mlmodelc/metadata.json", 2_247, "325dc3242a47ca7296277fedce45c3875d7abcf79a1f7175a0766a90c8870675"),
        pin("category-classifier", "category_classifier.mlmodelc/model.mil", 3_861, "b36c51eb146f27e74e3aca19c7915801d70149067ccab28d3940cd61227aee43"),
        pin("category-classifier", "category_classifier.mlmodelc/weights/weight.bin", 399_702, "49c76731aca2a38f3b392302782c1eccd0e6a5b0c117f9e0938401e016e2d65e"),
    ]

    public static func install(
        in data: URL, downloader: some Downloader, progress: @Sendable (Int64, Int64) -> Void = { _, _ in },
    ) async throws(ModelError) {
        try await install(in: data, pins: published, downloader: downloader, progress: progress)
    }

    package static func install(
        in data: URL, pins: [Pin], downloader: some Downloader, progress: @Sendable (Int64, Int64) -> Void = { _, _ in },
    ) async throws(ModelError) {
        try await fetch(in: data, pins: pins, downloader: downloader, progress: progress)
        try markComplete(in: data, pins: pins)
    }

    /// Asks for every missing file at once, so a downloader that goes on without the app has them all
    /// in hand, and counts a file's bytes as they arrive when its downloader says. A file is placed only
    /// once its checksum matches, so one placed before a kill is not fetched again, and the first failure
    /// stops the others. The install is not complete until `markComplete(in:)`. A marker that stands is left:
    /// every file is placed whole and checked, and another process may have just written it.
    package static func fetch(
        in data: URL, pins: [Pin], downloader: some Downloader, progress: @Sendable (Int64, Int64) -> Void = { _, _ in },
    ) async throws(ModelError) {
        let total = pins.reduce(0) { $0 + $1.byteCount }
        let folder = directory(in: data)
        let (events, feed) = AsyncStream.makeStream(of: FetchEvent.self)
        var placed: Int64 = 0, arriving = [Int: Int64](), reported: Int64 = -1, left = pins.count
        var failure: ModelError?
        await withTaskGroup(of: Void.self) { group in
            for (index, file) in pins.enumerated() {
                group.addTask {
                    let error = await fetch(file, into: folder, with: downloader) { feed.yield(.received(index, bytes: $0)) }
                    feed.yield(.ended(index, error))
                }
            }
            guard left > 0 else { return }
            for await event in events {
                var ended = false
                switch event {
                case .received(let index, let bytes):
                    arriving[index] = min(max(bytes, 0), pins[index].byteCount)
                case .ended(let index, let error):
                    arriving[index] = nil
                    left -= 1
                    ended = true
                    if let error {
                        failure = failure ?? error
                        group.cancelAll()
                    } else {
                        placed += pins[index].byteCount
                    }
                }
                let done = placed + arriving.values.reduce(0, +)
                // A step of half a percent at least, or a file in place: a transfer reports every few kilobytes.
                if failure == nil, done > reported, ended || done - reported >= total / 200 {
                    reported = done
                    progress(done, total)
                }
                if left == 0 { break }
            }
            // A cancelled task's stream ends early: the files still on their way are not in place.
            if left > 0, failure == nil { failure = .cancelled }
        }
        if let failure { throw failure }
    }

    /// Marks the files `fetch` placed as a complete install of `pins`, in one step: a process reading the mark meanwhile finds the old one or this.
    /// A mark that already names them all stays: in a shared folder, an app that needs the image model alone must not undo another's whole install.
    package static func markComplete(in data: URL, pins: [Pin]) throws(ModelError) {
        if let marked = markedLines(in: data), marked.isSuperset(of: pins.map(line)) { return }
        let marker = completeMarker(in: data)
        do {
            try Data(signature(of: pins).utf8).write(to: marker, options: .atomic)
        } catch {
            throw .unwritable("Could not write \(marker.path): \(error.localizedDescription)")
        }
    }

    private enum FetchEvent: Sendable {
        case received(Int, bytes: Int64)
        case ended(Int, ModelError?)
    }

    /// One file into its place, unless it is there with the pinned hash; nil when it is.
    private static func fetch(
        _ file: Pin, into folder: URL, with downloader: some Downloader, received: @escaping @Sendable (Int64) -> Void,
    ) async -> ModelError? {
        if Task.isCancelled { return .cancelled }
        let fileManager = FileManager.default
        let destination = folder.appending(path: file.relativePath)
        if fileManager.fileExists(atPath: destination.path), (try? Checksum.sha256(of: destination)) == file.sha256 { return nil }
        let downloaded: URL
        let status: Int?
        do throws(DownloadError) {
            (downloaded, status) = try await downloader.download(URLRequest(url: file.url), received: received)
        } catch {
            return ModelError(error)
        }
        // A resumed transfer ends with 206; any other status outside 2xx is the server's error page, not the file.
        if let status, !(200..<300).contains(status) {
            try? fileManager.removeItem(at: downloaded)
            return .downloadFailed("HTTP \(status)")
        }
        guard (try? Checksum.sha256(of: downloaded)) == file.sha256 else {
            try? fileManager.removeItem(at: downloaded)
            return .checksumMismatch(file.relativePath)
        }
        do {
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try replace(destination, with: downloaded)
        } catch {
            try? fileManager.removeItem(at: downloaded)
            return .unwritable(error.localizedDescription)
        }
        return nil
    }

    /// One rename, so another process placing the same checked file at once never finds the place taken or
    /// empty; from another volume the file is copied beside its destination first.
    private static func replace(_ destination: URL, with file: URL) throws {
        if rename(file.path, destination.path) == 0 { return }
        guard errno == EXDEV else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let fileManager = FileManager.default
        let staged = destination.deletingLastPathComponent().appending(path: ".\(destination.lastPathComponent).\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: staged) }
        try fileManager.copyItem(at: file, to: staged)
        guard rename(staged.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try? fileManager.removeItem(at: file)
    }
}

extension ModelError {
    init(_ error: DownloadError) {
        self = switch error {
        case .failed(let reason): .downloadFailed(reason)
        case .cancelled: .cancelled
        }
    }
}
