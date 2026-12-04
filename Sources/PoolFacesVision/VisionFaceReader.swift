public import CoreGraphics
import Foundation
public import PoolFaces
import Synchronization

/// Vision finds the faces and `embedder` gives each its vector: today's reader behind `FaceReading`.
public struct VisionFaceReader: FaceReading {
    public let embedder: any FaceEmbedder

    public init(embedder: any FaceEmbedder) {
        self.embedder = embedder
    }

    public var source: String { embedder.source }
    public var revision: String { embedder.revision }

    @concurrent
    public func faces(in image: CGImage) async throws(FaceModelError) -> [FoundFace] {
        guard await Self.turns.take() else { throw .readFailed("cancelled before Vision could run") }
        defer { Self.turns.give() }
        guard let faces = FaceReader.read(image, embedder: embedder) else { throw .readFailed("Vision or the face model could not run on this photo") }
        return faces
    }

    /// Vision works on the caller's thread and waits on its own locks: with every thread of the shared
    /// pool reading, nothing else ran there, so reads take turns, as many as the cores less four.
    static let turns = Turns(max(2, ProcessInfo.processInfo.activeProcessorCount - 4))
}

/// A fixed number of turns; a task waiting for one gives up when it is cancelled.
final class Turns: Sendable {
    private struct State {
        var free: Int
        var waiters: [(id: Int, continuation: CheckedContinuation<Bool, Never>)] = []
        var nextID = 0
    }

    private let state: Mutex<State>

    init(_ count: Int) {
        state = Mutex(State(free: count))
    }

    /// True once a turn is this task's; false when it was cancelled first.
    func take() async -> Bool {
        if Task.isCancelled { return false }
        let id = state.withLock { state in
            defer { state.nextID += 1 }
            return state.nextID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now: Bool? = state.withLock { state in
                    if state.free > 0 {
                        state.free -= 1
                        return true
                    }
                    if Task.isCancelled { return false }
                    state.waiters.append((id, continuation))
                    return nil
                }
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: index).continuation
            }
            waiter?.resume(returning: false)
        }
    }

    func give() {
        let next = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard !state.waiters.isEmpty else {
                state.free += 1
                return nil
            }
            return state.waiters.removeFirst().continuation
        }
        next?.resume(returning: true)
    }
}
