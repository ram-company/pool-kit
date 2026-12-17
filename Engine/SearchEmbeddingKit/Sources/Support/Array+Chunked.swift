import Foundation

package nonisolated extension Array {
    /// Consecutive slices of up to `size` elements, in order. Empty when `size` is not positive.
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else {
            return []
        }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}

// MARK: - KeyedTaskExecutor
