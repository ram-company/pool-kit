public import CoreGraphics
public import PoolSources
import Synchronization

/// A thumbnail store with nothing on disk, for tests and previews: what is inserted is held in memory
/// and in a second place that stands in for a file, so a test can tell the two apart.
public final class InMemoryThumbnailStore: ThumbnailStore {
    private struct State {
        var memory = [ThumbnailKey: CGImage]()
        var stored = [ThumbnailKey: CGImage]()
        var policy = ImageMemoryPolicy.normal
    }

    private let state = Mutex(State())

    public init() { }

    /// Every key held, in memory or not.
    public var storedKeys: Set<ThumbnailKey> { state.withLock { Set($0.stored.keys) } }

    public func cached(_ key: ThumbnailKey) -> CGImage? {
        state.withLock { $0.memory[key] }
    }

    public func thumbnail(for key: ThumbnailKey) async -> CGImage? {
        state.withLock { state in
            if let image = state.memory[key] { return image }
            guard let image = state.stored[key] else { return nil }
            if state.policy != .minimal { state.memory[key] = image }
            return image
        }
    }

    public func insert(_ image: CGImage, for key: ThumbnailKey) {
        state.withLock { state in
            state.stored[key] = image
            if state.policy != .minimal { state.memory[key] = image }
        }
    }

    public func keepOnly(_ ids: Set<String>, source: String) async {
        state.withLock { state in
            state.memory = state.memory.filter { $0.key.source != source || ids.contains($0.key.photo) }
            state.stored = state.stored.filter { $0.key.source != source || ids.contains($0.key.photo) }
        }
    }

    public func removeAll(source: String?) async {
        state.withLock { state in
            state.memory = state.memory.filter { source != nil && $0.key.source != source }
            state.stored = state.stored.filter { source != nil && $0.key.source != source }
        }
    }

    public func apply(_ policy: ImageMemoryPolicy) {
        state.withLock { state in
            state.policy = policy
            if policy == .minimal { state.memory = [:] }
        }
    }
}
