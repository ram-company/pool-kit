import Accelerate
package import Foundation

// MARK: - VectorCodec

package enum VectorCodec {
    package static func data(from vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { buffer in
            Data(buffer: UnsafeBufferPointer(start: buffer.baseAddress, count: buffer.count))
        }
    }

    package static func vector(from data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.stride
        return data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: Float.self).baseAddress else {
                return []
            }
            return Array(UnsafeBufferPointer(start: baseAddress, count: count))
        }
    }

    package static func normalized(_ vector: [Float]) -> [Float] {
        var copy = vector
        normalizeInPlace(&copy)
        return copy
    }

    package static func normalizeInPlace(_ vector: inout [Float]) {
        guard !vector.isEmpty else {
            return
        }
        var sumSq: Float = 0
        vDSP_svesq(vector, 1, &sumSq, vDSP_Length(vector.count))
        let norm = sqrt(sumSq)
        guard norm > 0 else {
            return
        }
        var divisor = norm
        vector.withUnsafeMutableBufferPointer { buffer in
            vDSP_vsdiv(buffer.baseAddress!, 1, &divisor, buffer.baseAddress!, 1, vDSP_Length(buffer.count))
        }
    }

    package static func dot(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard lhs.count == rhs.count, !lhs.isEmpty else {
            return 0
        }
        var result: Float = 0
        vDSP_dotpr(lhs, 1, rhs, 1, &result, vDSP_Length(lhs.count))
        return result
    }

    package static func normalizedCentroid(of embeddings: [[Float]]) -> [Float]? {
        guard let dimension = embeddings.first?.count, dimension > 0 else {
            return nil
        }
        var sum = [Float](repeating: 0, count: dimension)
        var count = 0
        for embedding in embeddings where embedding.count == dimension {
            vDSP.add(sum, embedding, result: &sum)
            count += 1
        }
        guard count > 0 else {
            return nil
        }
        return normalized(sum)
    }
}
