public import CoreGraphics
import Foundation
@_spi(PoolCLI) public import PoolSources
@_spi(PoolCLI) import PoolFaces
@_spi(PoolCLI) import PoolIndex
@_spi(PoolCLI) import PoolSearch
import Synchronization

/// One picture from `PhotoIndex.images(for:fitting:)`.
public struct PictureStep: Sendable {
    public var image: CGImage
    /// A thumbnail smaller than asked, shown while the sharp picture loads.
    public var isDegraded: Bool

    public init(image: CGImage, isDegraded: Bool) {
        self.image = image
        self.isDegraded = isDegraded
    }
}

/// The steps of one picture from `PhotoIndex.images(for:fitting:)`: read it with `for try await`. It ends
/// after the sharp step, or throws the `PhotoIndexError` that kept it from coming; a cancelled loop ends
/// without an error.
public struct PictureSteps: AsyncSequence, Sendable {
    public typealias Element = PictureStep
    public typealias Failure = PhotoIndexError

    typealias Results = AsyncStream<Result<PictureStep, PhotoIndexError>>
    private let stream: Results

    init(_ stream: Results) {
        self.stream = stream
    }

    init(failing error: PhotoIndexError) {
        let (stream, continuation) = Results.makeStream()
        continuation.yield(.failure(error))
        continuation.finish()
        self.init(stream)
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(steps: stream.makeAsyncIterator())
    }

    public struct Iterator: AsyncIteratorProtocol {
        var steps: Results.Iterator

        public mutating func next(isolation actor: isolated (any Actor)? = #isolation) async throws(PhotoIndexError) -> PictureStep? {
            try Self.step(await steps.next(isolation: actor))
        }

        public mutating func next() async throws(PhotoIndexError) -> PictureStep? {
            try await next(isolation: nil)
        }

        /// A cancelled reader ends without an error, even one the stream held before it was cancelled.
        private static func step(_ result: Result<PictureStep, PhotoIndexError>?) throws(PhotoIndexError) -> PictureStep? {
            guard case .failure(let error) = result else { return try result?.get() }
            if Task.isCancelled { return nil }
            throw error
        }
    }
}

// Its stream's iterator may not be read from two tasks at once.
@available(*, unavailable) extension PictureSteps.Iterator: Sendable { }

extension PhotoIndex {
    /// The photo's picture fitted inside `size` pixels, its shape kept and never enlarged: from memory, then
    /// the config's thumbnail store, then the photo's source, storing what it loads. Callers asking for the
    /// same picture at once share one load, which stops when the last of them is cancelled. Works for every
    /// source the config can name; a match's photo is passed as it is. A photo the person no longer shares
    /// throws `picture.missing` and is never served from the store.
    @concurrent public func thumbnail(for photo: PhotoRecord, fitting size: CGSize) async throws(PhotoIndexError) -> CGImage {
        let key = try pictures.key(photo, fitting: size)
        guard await pictures.allows(photo) else { throw .picture(.missing) }
        if let cached = pictures.store.cached(key) { return cached }
        return try await pictures.wait(pictures.join(photo, key: key)).get()
    }

    /// The photo's picture in steps, as a grid shows it: a smaller thumbnail first, marked degraded, then the
    /// picture fitted inside `size` pixels. The smaller one is the stored one, or for a photo never shown, from a
    /// source whose photos can live in a remote store, the copy on this device; it is left out when the sharp
    /// picture comes first. A picture already stored at that size is the only step. Its load starts when the
    /// stream is made and is shared like `thumbnail(for:fitting:)`'s.
    /// The stream ends after the sharp step, or throws what kept it from coming, after any degraded step:
    /// `picture.not_on_device` or `picture.timed_out` to try again later, `picture.missing` for a photo that is
    /// gone or no longer shared, `picture.unreadable`, and `picture.invalid_size` for a size of no pixels.
    /// Cancelling the task that reads it ends the loop without an error and lets go of its load.
    public func images(for photo: PhotoRecord, fitting size: CGSize) -> PictureSteps {
        let pictures = pictures
        let key: ThumbnailKey
        do throws(PhotoIndexError) { key = try pictures.key(photo, fitting: size) } catch { return PictureSteps(failing: error) }
        let ticket = pictures.join(photo, key: key)
        let quick = pictures.store.cached(key) == nil ? pictures.quickKey(for: key) : nil
        let (stream, continuation) = PictureSteps.Results.makeStream()
        let task = Task { @concurrent in
            defer { continuation.finish() }
            await withTaskGroup(of: Result<PictureStep, PhotoIndexError>?.self) { steps in
                if let quick {
                    steps.addTask { await pictures.small(photo, key: quick).map { .success(PictureStep(image: $0, isDegraded: true)) } }
                }
                steps.addTask {
                    switch await pictures.wait(ticket) {
                    case .success(let image):
                        await pictures.allows(photo) ? .success(PictureStep(image: image, isDegraded: false)) : .failure(.picture(.missing))
                    case .failure(let error): .failure(error)
                    }
                }
                var failure: PhotoIndexError?
                for await step in steps {
                    switch step {
                    case .success(let given):
                        continuation.yield(.success(given))
                        // The sharp picture ends the stream: a small one still on its way is dropped.
                        if !given.isDegraded { return steps.cancelAll() }
                    // Held until the small one has come or not: a tile whose sharp picture failed still gets it.
                    case .failure(let error): failure = error
                    case nil: continue
                    }
                }
                if let failure { continuation.yield(.failure(failure)) }
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return PictureSteps(stream)
    }

    /// Loads and stores the thumbnails of photos a grid is about to show, at a low priority, and asks their
    /// source to get them ready. Returns at once; photos already stored or on their way are left as they
    /// are. Nothing is prefetched while `memoryPolicy` is not `.normal`.
    public func prefetchThumbnails(for photos: [PhotoRecord], fitting size: CGSize) {
        pictures.prefetch(photos, fitting: size)
    }

    /// Stops what `prefetchThumbnails(for:fitting:)` started for these photos at this size, as they scroll away.
    /// A load a caller still waits for goes on.
    public func cancelPrefetch(for photos: [PhotoRecord], fitting size: CGSize) {
        pictures.cancelPrefetch(photos, fitting: size)
    }

    /// The photo's average colour, for a tile to show while its picture loads: taken when its thumbnail was
    /// stored, so a grid never shows an empty grey square for a photo it has shown before. Synchronous and
    /// read from memory, for a cell to ask on the main thread. Nil when there is none yet, or when PoolKit
    /// has not checked since the library last changed that the person still shares the photo.
    public func averageColor(of photo: PhotoRecord) -> CGColor? {
        pictures.isKnownShared(photo) ? pictures.store.averageColor(of: photo) : nil
    }

    /// A 48 px square of the photo for a tile in a fast scroll, when the config's store keeps them (PoolKit's
    /// store does only when its limits turn `tinyThumbnails` on) and the square is in memory now. Synchronous,
    /// and nil under the same rule as `averageColor(of:)`.
    public func tinyThumbnail(of photo: PhotoRecord) -> CGImage? {
        pictures.isKnownShared(photo) ? pictures.store.tinyThumbnail(of: photo) : nil
    }

    /// The photo's picture fitted inside `size` pixels when it is in memory now, for a tile coming back on
    /// screen to show at once in place of its colour. Synchronous and never loads: nil when the picture was
    /// not loaded at this size or has left memory, and under the same rule as `averageColor(of:)`.
    public func cachedThumbnail(for photo: PhotoRecord, fitting size: CGSize) -> CGImage? {
        guard pictures.isKnownShared(photo), let key = try? pictures.key(photo, fitting: size) else { return nil }
        return pictures.store.cached(key)
    }

    /// The face's picture for people to look at: a square around `face.box` with a margin, upright and kept inside
    /// the photo (a face at the edge is then off centre), as large as fits `size` without enlarging the photo. The
    /// photo loads once for it and is not stored; a small face in a large photo comes from a picture at most 2,048
    /// pixels long, or four times the side asked for. `picture.missing` for a photo the index no longer holds or the
    /// person no longer shares; `people.invalid` for a box that is not inside the photo.
    @concurrent public func image(of face: PersonFace, fitting size: CGSize) async throws(PhotoIndexError) -> CGImage {
        let side = Double(min(size.width, size.height))
        guard side.isFinite, side >= 1, side <= 100_000 else { throw .invalidPictureSize }
        let box = face.box
        guard [box.x, box.y, box.width, box.height].allSatisfy(\.isFinite), box.width > 0, box.height > 0,
              box.x >= 0, box.y >= 0, box.x + box.width <= 1.000_1, box.y + box.height <= 1.000_1 else {
            throw .people(.invalid("The face's box is not inside its photo."))
        }
        let store = try await readable()
        let held: PhotoRecord?
        do throws(IndexError) { held = try store.records(ids: [face.photo]).first } catch { throw .index(error) }
        guard let photo = held else { throw .picture(.missing) }
        var longSide: Double
        if photo.pixelWidth > 0, photo.pixelHeight > 0 {
            let width = Double(photo.pixelWidth), height = Double(photo.pixelHeight)
            longSide = max(width, height) * min(side / Self.faceSquare(box, width: width, height: height), 1)
        } else {
            // Without the photo's size the box's shorter share is the one the square must cover.
            longSide = side / min(min(box.width, box.height) * (1 + 2 * Self.faceMargin), 1)
        }
        longSide = min(longSide, max(2_048, side * 4))
        let picture = try await pictures.unstored(photo, longSide: longSide.rounded(.up)).get()
        let drawn = Self.faceSquare(box, width: Double(picture.width), height: Double(picture.height))
        guard let portrait = FacePoints.portrait(
            of: picture, box: box, side: max(1, Int(min(side, drawn).rounded())), margin: Self.faceMargin, inside: true,
        ) else { throw .picture(.unreadable("The face could not be drawn.")) }
        return portrait
    }

    /// Room around a face's box on each side, as a share of its longer side.
    private static let faceMargin = 0.35

    /// The side in pixels of the square `FacePoints.portrait` cuts inside a photo of this size.
    private static func faceSquare(_ box: FaceBox, width: Double, height: Double) -> Double {
        min(max(box.width * width, box.height * height) * (1 + 2 * faceMargin), width, height)
    }

    /// How much decoded picture memory is kept beyond what is on screen. `.conserving` keeps a quarter and
    /// stops prefetching and preheating; `.minimal` keeps nothing. Set it from the app's memory warnings
    /// and when it moves to the background. Changing it only frees.
    public var memoryPolicy: ImageMemoryPolicy {
        get { pictures.policy }
        set { pictures.apply(newValue) }
    }
}

/// The pictures of one directory's `PhotoIndex`es: who may see a photo, the loads in flight, the prefetches
/// and the memory policy, with one owner, as the store they share has one memory budget.
/// Its async work runs off the caller's actor: a grid asks from the main actor, and reading a selection or a
/// picture must not run there.
final class Pictures: Sendable {
    private static let all = Mutex<[String: Pictures]>([:])

    /// The pictures of `directory`, the same for every `PhotoIndex` of it in this process; the first one's
    /// store and library are kept.
    static func shared(for directory: URL, store: any ThumbnailStore, library: (any AssetSource)?) -> Pictures {
        let key = directory.standardizedFileURL.resolvingSymlinksInPath().path
        return all.withLock { all in
            if let pictures = all[key] { return pictures }
            let pictures = Pictures(store: store, library: library)
            all[key] = pictures
            return pictures
        }
    }

    /// The side of the small thumbnail stored beside every larger picture, the Pool app's quick tier:
    /// what a grid shows at once while the sharp one loads.
    static let quickSide = 88

    private struct Load {
        let id: UUID
        let task: Task<Void, Never>
        /// Every caller that joined and has not left.
        var waiters: Set<UUID>
        /// The callers waiting now, resumed when the load ends or when each one is cancelled.
        var continuations = [UUID: CheckedContinuation<Result<CGImage, PhotoIndexError>, Never>]()
    }

    /// Loads running by key, and the results of ended loads kept for callers that joined but are not waiting yet.
    private struct Loads {
        var running = [ThumbnailKey: Load]()
        var ended = [UUID: (result: Result<CGImage, PhotoIndexError>, waiters: Set<UUID>)]()
    }

    let store: any ThumbnailStore
    private let library: (any AssetSource)?
    private let loads = Mutex(Loads())
    private let prefetches = Mutex<[ThumbnailKey: (ticket: Ticket, task: Task<Void, Never>)]>([:])
    private let currentPolicy = Mutex(ImageMemoryPolicy.normal)
    /// What the library last said the person shares, and its revision then.
    private let lastRead = Mutex<(revision: Int, readable: Shared)?>(nil)

    private enum Shared: Equatable {
        case all, withheld
        case only(Set<String>)
    }

    init(store: any ThumbnailStore, library: (any AssetSource)?) {
        self.store = store
        self.library = library
    }

    var policy: ImageMemoryPolicy { currentPolicy.withLock { $0 } }

    func key(_ photo: PhotoRecord, fitting size: CGSize) throws(PhotoIndexError) -> ThumbnailKey {
        ThumbnailKey(photo, pixelSide: try Self.side(of: photo, fitting: size), framing: .whole)
    }

    /// The longer side, in whole pixels, of the photo fitted inside a `size` box, its shape kept and never
    /// enlarged; the box's longer side for a photo whose size is not known.
    static func side(of photo: PhotoRecord, fitting size: CGSize) throws(PhotoIndexError) -> Int {
        guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1, max(size.width, size.height) <= 100_000 else {
            throw .invalidPictureSize
        }
        guard photo.pixelWidth > 0, photo.pixelHeight > 0 else { return Int(max(size.width, size.height).rounded(.up)) }
        let width = CGFloat(photo.pixelWidth), height = CGFloat(photo.pixelHeight)
        let scale = min(size.width / width, size.height / height, 1)
        return max(1, Int((max(width, height) * scale).rounded()))
    }

    func quickKey(for key: ThumbnailKey) -> ThumbnailKey? {
        guard key.pixelSide > Self.quickSide else { return nil }
        var quick = key
        quick.pixelSide = Self.quickSide
        return quick
    }

    @concurrent func stored(_ key: ThumbnailKey) async -> CGImage? {
        if let image = store.cached(key) { return image }
        return await store.thumbnail(for: key)
    }

    /// The small thumbnail a tile shows while its sharp picture loads: the stored one, else the copy on this
    /// device from a source whose sharp picture may have to come from a remote store, kept for the next time.
    /// Nil when there is neither, or when the person does not share the photo.
    @concurrent func small(_ photo: PhotoRecord, key: ThumbnailKey) async -> CGImage? {
        guard await allows(photo) else { return nil }
        if let stored = await stored(key) { return await allows(photo) ? stored : nil }
        guard let source = try? AssetSources.source(id: photo.source, photoLibrary: library), source.hasRemoteStore,
              let image = await source.localImage(for: photo, longSide: CGFloat(key.pixelSide)), !Task.isCancelled,
              let small = Self.fitted(image, side: key.pixelSide), await allows(photo) else { return nil }
        if store.cached(key) == nil { store.insert(small, for: key) }
        // A removal that ran between the check and the insert has passed it by: the selection is applied again.
        guard await allows(photo) else {
            await forgetUnshared()
            return nil
        }
        return small
    }

    /// Whether the person shares the photo now; what they no longer share leaves the store. A selection is
    /// read once per revision of the library; full access and a withheld library are read every time, since
    /// losing them may not move the revision.
    @concurrent func allows(_ photo: PhotoRecord) async -> Bool {
        guard let library, photo.source == library.id else { return true }
        let revision = library.changeRevision
        // A selection read at this revision holds while access does: losing access may not move the revision.
        if let known = lastRead.withLock({ $0 }), known.revision == revision, case .only(let ids) = known.readable,
           (try? library.requireAccess()) != nil { return ids.contains(photo.id) }
        let shared: Shared = switch await library.readable() {
        case .all: .all
        case .withheld: .withheld
        case .only(let ids): .only(ids)
        }
        let narrowed = lastRead.withLock { last in
            defer { last = (revision, shared) }
            return last?.readable != shared
        }
        switch shared {
        case .all: return true
        case .withheld: return false
        case .only(let ids):
            if narrowed { await store.keepOnly(ids, source: library.id) }
            return ids.contains(photo.id)
        }
    }

    /// After a pass: the library's photos the index no longer holds, deleted or no longer shared, leave the store.
    @concurrent func keepIndexed(in index: OpenedIndex) async {
        guard let library, let ids = try? index.photoIDs(source: library.id) else { return }
        await store.keepOnly(ids, source: library.id)
    }

    /// Applies the selection the library last gave to the store again.
    @concurrent private func forgetUnshared() async {
        guard let library, case .only(let ids) = lastRead.withLock({ $0?.readable }) else { return }
        await store.keepOnly(ids, source: library.id)
    }

    /// Whether the person shared the photo when the library last answered, as long as it has not changed
    /// since: what a synchronous read may go by.
    func isKnownShared(_ photo: PhotoRecord) -> Bool {
        guard let library, photo.source == library.id else { return true }
        // Memory only: a source's live access check may read the disk (a folder's does). Every async picture call
        // checks access and records a loss here, so a revocation shows at the next one.
        guard let known = lastRead.withLock({ $0 }), known.revision == library.changeRevision else { return false }
        return switch known.readable {
        case .all: true
        case .withheld: false
        case .only(let ids): ids.contains(photo.id)
        }
    }

    /// A caller's share of a load.
    struct Ticket: Sendable {
        let key: ThumbnailKey
        let load: UUID
        let waiter: UUID
    }

    /// Joins the load for `key`, starting it when none runs: one load per key, which every caller shares.
    /// Joining is synchronous, so a caller that joins before another's load ends always shares it; a load that
    /// has ended is never joined.
    func join(_ photo: PhotoRecord, key: ThumbnailKey, priority: TaskPriority? = nil) -> Ticket {
        loads.withLock { loads in
            let waiter = UUID()
            if var load = loads.running[key] {
                load.waiters.insert(waiter)
                loads.running[key] = load
                return Ticket(key: key, load: load.id, waiter: waiter)
            }
            let id = UUID()
            let task = Task(priority: priority) { @concurrent in
                let result = await self.fetch(photo, key: key)
                self.end(key, id, with: result)
            }
            loads.running[key] = Load(id: id, task: task, waiters: [waiter])
            return Ticket(key: key, load: id, waiter: waiter)
        }
    }

    /// The load's result, or `.cancelled` as soon as the caller is cancelled. The load stops when its last
    /// caller leaves.
    @concurrent func wait(_ ticket: Ticket) async -> Result<CGImage, PhotoIndexError> {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now: Result<CGImage, PhotoIndexError>? = loads.withLock { loads in
                    if var load = loads.running[ticket.key], load.id == ticket.load {
                        // Cancelled before it came to wait: it has left already.
                        guard load.waiters.contains(ticket.waiter) else { return .failure(.picture(.cancelled)) }
                        load.continuations[ticket.waiter] = continuation
                        loads.running[ticket.key] = load
                        return nil
                    }
                    guard var ended = loads.ended[ticket.load], ended.waiters.remove(ticket.waiter) != nil else {
                        return .failure(.picture(.cancelled))
                    }
                    loads.ended[ticket.load] = ended.waiters.isEmpty ? nil : ended
                    return ended.result
                }
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: {
            self.leave(ticket)
        }
    }

    private func end(_ key: ThumbnailKey, _ id: UUID, with result: Result<CGImage, PhotoIndexError>) {
        let continuations = loads.withLock { loads -> [CheckedContinuation<Result<CGImage, PhotoIndexError>, Never>] in
            guard let load = loads.running[key], load.id == id else { return [] }
            loads.running[key] = nil
            let notWaiting = load.waiters.subtracting(load.continuations.keys)
            if !notWaiting.isEmpty { loads.ended[id] = (result, notWaiting) }
            return Array(load.continuations.values)
        }
        continuations.forEach { $0.resume(returning: result) }
    }

    private func leave(_ ticket: Ticket) {
        let (continuation, abandoned) = loads.withLock { loads -> (CheckedContinuation<Result<CGImage, PhotoIndexError>, Never>?, Task<Void, Never>?) in
            if var load = loads.running[ticket.key], load.id == ticket.load {
                load.waiters.remove(ticket.waiter)
                let continuation = load.continuations.removeValue(forKey: ticket.waiter)
                loads.running[ticket.key] = load.waiters.isEmpty ? nil : load
                return (continuation, load.waiters.isEmpty ? load.task : nil)
            }
            if var ended = loads.ended[ticket.load] {
                ended.waiters.remove(ticket.waiter)
                loads.ended[ticket.load] = ended.waiters.isEmpty ? nil : ended
            }
            return (nil, nil)
        }
        continuation?.resume(returning: .failure(.picture(.cancelled)))
        abandoned?.cancel()
    }

    /// The picture from the store, else from the photo's source, stored on the way back. Access is checked
    /// before either, and again once the source answers.
    @concurrent private func fetch(_ photo: PhotoRecord, key: ThumbnailKey) async -> Result<CGImage, PhotoIndexError> {
        guard await allows(photo) else { return .failure(.picture(.missing)) }
        // Access may go while the store reads.
        if let stored = await stored(key) { return await allows(photo) ? .success(stored) : .failure(.picture(.missing)) }
        let source: any AssetSource
        do throws(SourceError) { source = try AssetSources.source(id: photo.source, photoLibrary: library) } catch { return .failure(.source(error)) }
        let image: CGImage
        do throws(ImageFailure) { image = try await Self.picture(of: photo, from: source, longSide: CGFloat(key.pixelSide)) } catch { return .failure(.picture(error)) }
        guard !Task.isCancelled else { return .failure(.picture(.cancelled)) }
        guard let fitted = Self.fitted(image, side: key.pixelSide) else { return .failure(.picture(.unreadable("The picture could not be drawn."))) }
        // Access may have gone while the source loaded: a late picture is neither stored nor given.
        guard await allows(photo) else { return .failure(.picture(.missing)) }
        store.insert(fitted, for: key)
        if let quick = quickKey(for: key), store.cached(quick) == nil, let small = Self.fitted(fitted, side: quick.pixelSide) {
            store.insert(small, for: quick)
        }
        // A removal that ran between the check and the insert has passed it by: the selection is applied again.
        guard await allows(photo) else {
            await forgetUnshared()
            return .failure(.picture(.missing))
        }
        return .success(fitted)
    }

    /// The photo's picture about `longSide` long for one use, such as a face's: access is checked before and after
    /// the source answers, as for `fetch`, and nothing is stored.
    @concurrent func unstored(_ photo: PhotoRecord, longSide: CGFloat) async -> Result<CGImage, PhotoIndexError> {
        guard await allows(photo) else { return .failure(.picture(.missing)) }
        let source: any AssetSource
        do throws(SourceError) { source = try AssetSources.source(id: photo.source, photoLibrary: library) } catch { return .failure(.source(error)) }
        let image: CGImage
        do throws(ImageFailure) { image = try await Self.picture(of: photo, from: source, longSide: longSide) } catch { return .failure(.picture(error)) }
        guard !Task.isCancelled else { return .failure(.picture(.cancelled)) }
        return await allows(photo) ? .success(image) : .failure(.picture(.missing))
    }

    /// The copy on this device first: it is the request `startPreheating` prepared, and it never waits on a
    /// network. Only a photo that is not on the device is asked of the remote store.
    private static func picture(of photo: PhotoRecord, from source: any AssetSource, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
        do throws(ImageFailure) {
            return try await source.onDeviceImage(for: photo, longSide: longSide)
        } catch .notOnDevice {
            return try await source.image(for: photo, longSide: longSide)
        }
    }

    func prefetch(_ photos: [PhotoRecord], fitting size: CGSize) {
        guard policy == .normal else { return }
        let preheated = photos.filter { $0.source == library?.id }
        if let side = preheated.compactMap({ try? Self.side(of: $0, fitting: size) }).max() { library?.startPreheating(preheated, longSide: CGFloat(side)) }
        for photo in photos {
            guard let key = try? key(photo, fitting: size), store.cached(key) == nil else { continue }
            prefetches.withLock { running in
                guard running[key] == nil else { return }
                let ticket = join(photo, key: key, priority: .utility)
                running[key] = (ticket, Task(priority: .utility) { @concurrent [self] in
                    _ = await wait(ticket)
                    // A cancelled prefetch was taken out by whoever cancelled it.
                    if !Task.isCancelled { prefetches.withLock { $0[key] = nil } }
                })
            }
        }
    }

    /// Leaves here too: the task leaves only once it runs, and until then the next caller would join its load.
    private func stop(_ prefetch: (ticket: Ticket, task: Task<Void, Never>)) {
        prefetch.task.cancel()
        leave(prefetch.ticket)
    }

    func cancelPrefetch(_ photos: [PhotoRecord], fitting size: CGSize) {
        let keys = photos.compactMap { try? key($0, fitting: size) }
        let cancelled = prefetches.withLock { prefetches in keys.compactMap { prefetches.removeValue(forKey: $0) } }
        cancelled.forEach(stop)
        let preheated = photos.filter { $0.source == library?.id }
        if let side = preheated.compactMap({ try? Self.side(of: $0, fitting: size) }).max() { library?.stopPreheating(preheated, longSide: CGFloat(side)) }
    }

    func apply(_ policy: ImageMemoryPolicy) {
        currentPolicy.withLock { $0 = policy }
        store.apply(policy)
        guard policy != .normal else { return }
        let cancelled = prefetches.withLock { prefetches in
            defer { prefetches = [:] }
            return Array(prefetches.values)
        }
        cancelled.forEach(stop)
        library?.stopPreheating()
    }

    /// `image` with its longer side at most `side` pixels, its shape kept; as it is when it already fits.
    static func fitted(_ image: CGImage, side: Int) -> CGImage? {
        let long = max(image.width, image.height)
        guard long > side else { return image }
        let scale = CGFloat(side) / CGFloat(long)
        let width = max(1, Int((CGFloat(image.width) * scale).rounded())), height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue,
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
