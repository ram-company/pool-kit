// MARK: - SearchVectorMath

enum SearchVectorMath {
    static func dot(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard lhs.count == rhs.count else {
            return -Float.infinity
        }
        return VectorCodec.dot(lhs, rhs)
    }
}
