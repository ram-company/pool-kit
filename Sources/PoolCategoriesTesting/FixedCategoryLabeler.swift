@_spi(PoolCLI) public import PoolCategories

/// A labeler with set answers: the label given for each vector, nil for any other, or a failure.
@_spi(PoolCLI) public struct FixedCategoryLabeler: CategoryLabeling {
    public let revision: String
    public let answers: [[Float]: CategoryLabel]
    public let failure: CategoryError?

    public init(revision: String = "fixed1", answers: [[Float]: CategoryLabel] = [:], failure: CategoryError? = nil) {
        self.revision = revision
        self.answers = answers
        self.failure = failure
    }

    public func labels(for vectors: [[Float]]) throws(CategoryError) -> [CategoryLabel?] {
        if let failure { throw failure }
        return vectors.map { answers[$0] }
    }
}
