internal import AVFoundation
public import CoreGraphics
public import Foundation
internal import ImageIO
@_spi(PoolCLI) public import PoolSources
internal import Synchronization
internal import UniformTypeIdentifiers

/// Images and videos under a folder; a photo's id is its absolute path.
/// Directory scans and decoding run off the caller's actor (`@concurrent`), so a host may await them from the main actor.
public struct FolderSource: AssetSource {
    private static let readWidth = 8

    /// How long a listing waits for the folder to open and give its first entry. A local folder opens in
    /// microseconds, a disk waking from sleep or a network share in a few seconds; macOS holds the open
    /// until the person answers its question about a protected folder (Documents, Desktop, Downloads),
    /// which nobody may ever do. Once the folder has answered, the listing takes as long as it needs.
    public static let answerLimit = Duration.seconds(10)

    /// Opens a folder and reads its first entry: the call macOS holds while it asks the person for access.
    typealias Probe = @Sendable (URL) throws(SourceError) -> Void
    typealias Sleep = @Sendable (Duration) async throws -> Void
    /// Opens a listed file and reads its record.
    typealias Read = @Sendable (File, _ source: String) async -> PhotoRecord?

    public let root: URL
    private let answerLimit: Duration
    private let probe: Probe
    private let sleep: Sleep
    private let read: Read
    private final class VerifiedFolders: Sendable {
        let timestamps = Mutex<[String: ContinuousClock.Instant]>([:])
    }

    /// Folders that answered on this instance recently, so reading many files from one folder probes once instead of spawning a thread per file.
    private let answeredFolders = VerifiedFolders()

    private final class LastListing: Sendable {
        let entries = Mutex<[String: (file: File, record: PhotoRecord)]>([:])
    }

    /// The last listing by path: a file that did not change since is not opened again.
    private let lastListing = LastListing()
    public var id: String { AssetSources.folderIDPrefix + root.path }

    /// The id a folder at `path` has as a source, whether or not it is there: what `PhotoQuery.sources` holds.
    public static func id(forPath path: String) -> String {
        AssetSources.folderIDPrefix + URL(filePath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
    }

    public init(root: URL) throws(SourceError) {
        try self.init(root: root, answerLimit: Self.answerLimit, probe: Self.openFirstEntry)
    }

    init(root: URL, answerLimit: Duration, probe: @escaping Probe, sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
         read: @escaping Read = Self.record) throws(SourceError) {
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw .unreadable("\(root.path) is not a folder")
        }
        self.root = root
        self.answerLimit = answerLimit
        self.probe = probe
        self.sleep = sleep
        self.read = read
    }

    public func requireAccess() throws(SourceError) {
        guard FileManager.default.isReadableFile(atPath: root.path) else { throw .unreadable("Cannot read \(root.path)") }
    }

    /// Throws unless the folder can be read and opens within `answerLimit`: `notAnswering` while macOS
    /// holds it, waiting on the person. Unlike `requireAccess()`, it may bring up macOS's question for access.
    @concurrent
    public func requireAnswer() async throws(SourceError) {
        try requireAccess()
        try await Self.answer(root, within: answerLimit, probe: probe, sleep: sleep)
    }

    @concurrent
    public func assets() async throws(SourceError) -> [PhotoRecord] {
        let files = try await files()
        let sourceID = id
        let known = lastListing.entries.withLock(\.self)
        var listed = [String: (file: File, record: PhotoRecord)](minimumCapacity: files.count)
        var changed = [File]()
        for file in files {
            if let held = known[file.url.path], file.isUnchanged(since: held.file) {
                listed[file.url.path] = held
            } else {
                changed.append(file)
            }
        }
        await withTaskGroup(of: (File, PhotoRecord?).self) { group in
            var iterator = changed.makeIterator()
            func addNext() {
                guard let file = iterator.next() else { return }
                group.addTask { [read] in (file, await read(file, sourceID)) }
            }
            for _ in 0..<Self.readWidth { addNext() }
            for await (file, record) in group {
                if let record { listed[file.url.path] = (file, record) }
                addNext()
            }
        }
        // A cancelled read can give a record without its place or date.
        if !Task.isCancelled {
            let kept = listed.filter { Self.isReadInFull($0.value.record, of: $0.value.file) }
            lastListing.entries.withLock { $0 = kept }
        }
        return listed.values.map(\.record)
    }

    /// Reading a video leaves out what it could not load; such a one is opened again next time.
    private static func isReadInFull(_ record: PhotoRecord, of file: File) -> Bool {
        !file.isVideo || (record.location != nil && record.duration != .zero && record.creationDate != file.modified)
    }

    /// Every subfolder is an album of the files under it, titled by its path inside the root.
    @concurrent
    public func albums() async throws(SourceError) -> [PhotoAlbum] {
        var byFolder = [String: [String]]()
        let rootComponents = root.standardizedFileURL.pathComponents.count
        for file in try await files() {
            let folders = file.url.deletingLastPathComponent().standardizedFileURL.pathComponents.dropFirst(rootComponents)
            for depth in folders.indices {
                byFolder[folders[folders.startIndex...depth].joined(separator: "/"), default: []].append(file.url.path)
            }
        }
        return byFolder.map { path, ids in
            PhotoAlbum(id: root.appending(path: path).path, title: path, kind: .folder, photoIDs: ids)
        }
    }

    struct File: Sendable {
        let url: URL
        let type: String
        let isVideo: Bool
        let size: Int
        let modified: Date?
        /// Moves with every write, also one that puts the modification date back.
        let changed: Date?

        func isUnchanged(since last: File) -> Bool {
            changed != nil && changed == last.changed && modified == last.modified && size == last.size && type == last.type
        }
    }

    private func files() async throws(SourceError) -> [File] {
        try await requireAnswer()
        return try listing()
    }

    private func listing() throws(SourceError) -> [File] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentTypeKey, .fileSizeKey, .contentModificationDateKey, .attributeModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants],
        ) else { throw .unreadable("Cannot list \(root.path)") }
        var files = [File]()
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let type = values.contentType else { continue }
            let isVideo = type.conforms(to: .movie)
            guard isVideo || type.conforms(to: .image) else { continue }
            files.append(File(url: url, type: type.identifier, isVideo: isVideo, size: values.fileSize ?? 0, modified: values.contentModificationDate,
                              changed: values.attributeModificationDate))
        }
        return files
    }

    /// Runs `probe` on a thread of its own and waits at most `limit` for it. A blocked `open` cannot be
    /// cancelled, so a probe that does not answer is left behind holding only the folder's URL, and its
    /// late answer is dropped. While it is held, every later wait on that folder joins it: a watching
    /// service lists the folder each pass and must not leave a thread behind each time.
    static func answer(_ root: URL, within limit: Duration, probe: @escaping Probe, sleep: @escaping Sleep) async throws(SourceError) {
        let waiter = UUID()
        var timer: Task<Void, Never>?
        let result = await withCheckedContinuation { continuation in
            let (opening, isNew) = openings.withLock { openings in
                if let held = openings[root.path] { return (held, false) }
                let opening = Opening()
                openings[root.path] = opening
                return (opening, true)
            }
            opening.wait(waiter, continuation)
            if isNew {
                Thread {
                    let result = Result { () throws(SourceError) in try probe(root) }
                    openings.withLock { $0[root.path] = nil }
                    opening.finish(result)
                }.start()
            }
            timer = Task {
                guard (try? await sleep(limit)) != nil else { return }
                opening.giveUp(waiter, .failure(.notAnswering(path: root.path)))
            }
        }
        timer?.cancel()
        try result.get()
    }

    /// The folders being opened now, by path.
    private static let openings = Mutex<[String: Opening]>([:])

    /// One open of a folder and everyone waiting on it, each until its own time limit.
    private final class Opening: Sendable {
        private let state = Mutex<(answer: Result<Void, SourceError>?, waiting: [UUID: CheckedContinuation<Result<Void, SourceError>, Never>])>((nil, [:]))

        func wait(_ waiter: UUID, _ continuation: CheckedContinuation<Result<Void, SourceError>, Never>) {
            let answered = state.withLock { state in
                if state.answer == nil { state.waiting[waiter] = continuation }
                return state.answer
            }
            if let answered { continuation.resume(returning: answered) }
        }

        func giveUp(_ waiter: UUID, _ result: Result<Void, SourceError>) {
            state.withLock { $0.waiting.removeValue(forKey: waiter) }?.resume(returning: result)
        }

        func finish(_ result: Result<Void, SourceError>) {
            let waiting = state.withLock { state in
                state.answer = result
                defer { state.waiting = [:] }
                return state.waiting
            }
            for continuation in waiting.values { continuation.resume(returning: result) }
        }
    }

    /// Opening fails on a folder macOS was told not to let pool read: without this, the listing would
    /// read as empty and the pass would drop every photo of the folder.
    static func openFirstEntry(_ root: URL) throws(SourceError) {
        guard let directory = opendir(root.path) else { throw .unreadable("Cannot read \(root.path): \(String(cString: strerror(errno)))") }
        defer { closedir(directory) }
        errno = 0
        if readdir(directory) == nil, errno != 0 { throw .unreadable("Cannot read \(root.path): \(String(cString: strerror(errno)))") }
    }

    private static func record(_ file: File, source: String) async -> PhotoRecord? {
        let signature = "\(file.size)-\(Int(file.modified?.timeIntervalSince1970 ?? 0))"
        // Nothing is guessed from a file's name: a folder has no record of what is a screenshot.
        let isScreenshot = false
        if file.isVideo {
            let asset = AVURLAsset(url: file.url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
            let oriented = size.applying(transform)
            let duration = (try? await asset.load(.duration)).flatMap(Duration.init) ?? .zero
            let metadata = (try? await asset.load(.commonMetadata)) ?? []
            let created = try? await AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierCreationDate)
                .first?.load(.dateValue)
            let iso6709 = try? await AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierLocation)
                .first?.load(.stringValue)
            let location = iso6709.flatMap(parseISO6709)
            return PhotoRecord(
                id: file.url.path, source: source, contentSignature: signature,
                creationDate: created ?? file.modified, modificationDate: file.modified,
                location: location, kind: .video, isScreenshot: false, isFavorite: false,
                pixelWidth: Int(abs(oriented.width)), pixelHeight: Int(abs(oriented.height)), duration: duration,
                contentType: file.type,
            )
        }
        guard let imageSource = CGImageSourceCreateWithURL(file.url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any] else { return nil }
        var width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        var height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        // EXIF orientations 5 to 8 are rotated a quarter turn.
        if let orientation = properties[kCGImagePropertyOrientation] as? Int, orientation >= 5 { swap(&width, &height) }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let created = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String).flatMap {
            exifDate($0, offset: exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String)
        }
        return PhotoRecord(
            id: file.url.path, source: source, contentSignature: signature,
            creationDate: created ?? file.modified, modificationDate: file.modified,
            location: gps(properties[kCGImagePropertyGPSDictionary] as? [CFString: Any]),
            kind: .photo, isScreenshot: isScreenshot, isFavorite: false,
            pixelWidth: width, pixelHeight: height, duration: .zero,
            contentType: file.type,
        )
    }

    // MARK: Images

    @concurrent
    public func videoFrames(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async -> [VideoFrame] {
        guard lane == .local, asset.kind == .video else { return [] }
        return await VideoSampler.frames(
            from: AVURLAsset(url: URL(filePath: asset.id)), duration: asset.duration,
            width: asset.pixelWidth, height: asset.pixelHeight, side: side,
        )
    }

    @concurrent
    public func videoFrame(for asset: PhotoRecord, at time: Duration, longSide: CGFloat) async -> CGImage? {
        guard (try? await answer(for: asset)) != nil else { return nil }
        return await VideoSampler.frame(at: URL(filePath: asset.id), time: time, longSide: longSide)
    }

    /// Each file's size; a file that is gone or cannot be read now is left out, and so are the files of a
    /// folder macOS has not let this app open yet, which is asked once and not waited for one after another.
    @concurrent
    public func byteSizes(of assets: [PhotoRecord]) async -> [String: Int] {
        let mine = assets.filter { $0.source == id }
        let folders = Dictionary(grouping: mine) { URL(filePath: $0.id).deletingLastPathComponent() }
        let answering = await withTaskGroup(of: (URL, Bool).self) { group in
            for (folder, photos) in folders {
                guard let first = photos.first else { continue }
                group.addTask {
                    do throws(SourceError) { try await answer(for: first); return (folder, true) } catch { return (folder, false) }
                }
            }
            var answering = Set<URL>()
            for await (folder, answers) in group where answers { answering.insert(folder) }
            return answering
        }
        var sizes = [String: Int]()
        for asset in mine where answering.contains(URL(filePath: asset.id).deletingLastPathComponent()) {
            if let size = try? URL(filePath: asset.id).resourceValues(forKeys: [.fileSizeKey]).fileSize { sizes[asset.id] = size }
        }
        return sizes
    }

    @concurrent
    public func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        do throws(SourceError) {
            try await answer(for: asset)
        } catch {
            if case .notAnswering(let path) = error { throw .notAnswering(path: path) }
        }
        let url = URL(filePath: asset.id)
        do {
            _ = try url.checkResourceIsReachable()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            throw .missing
        } catch {
            throw .unreadable(error.localizedDescription)
        }
        if asset.kind == .video {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: longSide, height: longSide)
            let time = CMTime(seconds: min(1, asset.duration.seconds / 2), preferredTimescale: 600)
            do {
                return try await generator.image(at: time).image
            } catch is CancellationError {
                throw .cancelled
            } catch {
                throw .unreadable("No frame could be read from the video: \(error.localizedDescription)")
            }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(longSide.rounded()),
        ]
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) else {
            throw .unreadable("The file could not be read as an image.")
        }
        return image
    }

    /// A folder that does not answer is out of time, not unreadable: a later pass loads the photo.
    @concurrent
    public func indexingImage(for asset: PhotoRecord, side: CGFloat, lane: FetchLane) async throws(LoadTimedOut) -> CGImage? {
        guard lane == .local else { return nil }
        let size = AssetSources.indexingTargetSize(width: asset.pixelWidth, height: asset.pixelHeight, side: side)
        guard size.width > 0 else { return nil }
        do throws(ImageFailure) {
            return try await image(for: asset, longSide: max(size.width, size.height))
        } catch {
            if case .notAnswering = error { throw LoadTimedOut() }
            return nil
        }
    }

    /// Waits at most `answerLimit` for the photo's folder to open, as a listing does: macOS holds a
    /// file's read as long as the folder's, and the folder's files share one wait.
    private func answer(for asset: PhotoRecord) async throws(SourceError) {
        let folder = URL(filePath: asset.id).deletingLastPathComponent()
        let now = ContinuousClock.now
        if let verified = answeredFolders.timestamps.withLock({ $0[folder.path] }), now - verified < .seconds(5) {
            return
        }
        try await Self.answer(folder, within: answerLimit, probe: probe, sleep: sleep)
        answeredFolders.timestamps.withLock { $0[folder.path] = .now }
    }

    // MARK: Metadata parsing

    /// One formatter per format for the whole run: making one costs more than reading a file's metadata.
    private static let exifFormatters = Mutex<(withOffset: DateFormatter, local: DateFormatter)>({
        let withOffset = DateFormatter(), local = DateFormatter()
        for formatter in [withOffset, local] { formatter.locale = Locale(identifier: "en_US_POSIX") }
        withOffset.dateFormat = "yyyy:MM:dd HH:mm:ssxxx"
        local.timeZone = .current
        local.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return (withOffset, local)
    }())

    static func exifDate(_ text: String, offset: String?) -> Date? {
        exifFormatters.withLock { formatters in
            offset.flatMap { formatters.withOffset.date(from: text + $0) } ?? formatters.local.date(from: text)
        }
    }

    static func gps(_ gps: [CFString: Any]?) -> Coordinate? {
        guard let gps, var latitude = gps[kCGImagePropertyGPSLatitude] as? Double,
              var longitude = gps[kCGImagePropertyGPSLongitude] as? Double else { return nil }
        if (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S" { latitude = -latitude }
        if (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W" { longitude = -longitude }
        return Coordinate(validLatitude: latitude, longitude: longitude)
    }

    /// `+39.9543-075.1652+010.000/` as written by iPhone video.
    static func parseISO6709(_ text: String) -> Coordinate? {
        let pattern = /^([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)/
        guard let match = text.firstMatch(of: pattern),
              let latitude = Double(match.1), let longitude = Double(match.2) else { return nil }
        return Coordinate(validLatitude: latitude, longitude: longitude)
    }
}
