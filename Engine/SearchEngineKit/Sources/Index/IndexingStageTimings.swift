import Foundation
import Synchronization

// MARK: - IndexingStageTimings

/// Running totals of the indexing pipeline's stages, in every build: milliseconds and counts
/// only, never an identifier. Read with `snapshot()` to see which stage limits throughput.
public enum IndexingStageTimings {

    // MARK: Types

    public struct Stage: Sendable, Equatable {
        public var millisecondsPerBatch: Double {
            batches > 0 ? milliseconds / Double(batches) : 0
        }

        public var milliseconds: Double = 0
        public var batches = 0
        public var items = 0

    }

    // MARK: Static Properties

    public static let claim = "claim"
    public static let load = "load"
    public static let pack = "pack"
    public static let embed = "embed"
    public static let write = "write"

    private static let state = Mutex<[String: Stage]>([:])

    // MARK: Static Functions

    public static func snapshot() -> [String: Stage] {
        state.withLock { $0 }
    }

    public static func reset() {
        state.withLock { $0 = [:] }
    }

    static func record(_ stage: String, since start: UInt64, items: Int) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
        state.withLock {
            $0[stage, default: Stage()].milliseconds += ms
            $0[stage, default: Stage()].batches += 1
            $0[stage, default: Stage()].items += items
        }
    }
}
