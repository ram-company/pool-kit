@preconcurrency import CoreML
import Foundation
import Synchronization

/// `@unchecked Sendable`: `MLMultiArray` itself is not Sendable, but all
/// access to the buffer list is gated by a `Mutex`, and a checked-out
/// buffer is owned by exactly one caller until `returnBuffer` is called.
final class MLMultiArrayPool: @unchecked Sendable {

    // MARK: Properties

    private let shape: [NSNumber]
    private let dataType: MLMultiArrayDataType
    private let maxRetainedBuffers: Int
    private let buffers = Mutex<[MLMultiArray]>([])

    // MARK: Lifecycle

    init(shape: [NSNumber], dataType: MLMultiArrayDataType, maxRetainedBuffers: Int = 4) {
        self.shape = shape
        self.dataType = dataType
        self.maxRetainedBuffers = maxRetainedBuffers
    }

    // MARK: Functions

    func checkoutBuffer() throws -> MLMultiArray {
        if let buffer = buffers.withLock({ $0.popLast() }) {
            return buffer
        }
        return try MLMultiArray(shape: shape, dataType: dataType)
    }

    func returnBuffer(_ buffer: MLMultiArray) {
        buffers.withLock { buffers in
            guard buffers.count < maxRetainedBuffers else {
                return
            }
            buffers.append(buffer)
        }
    }
}
