@_spi(PoolCLI) public import PoolSearch

/// An interpreter for tests: the interpretations it was given, by their text; any other text is understood as nothing.
@_spi(PoolCLI) public struct FixedQueryInterpreter: QueryInterpreting {
    public let interpretations: [String: Interpretation]

    public init(_ interpretations: [Interpretation] = []) {
        self.interpretations = Dictionary(interpretations.map { ($0.text, $0) }, uniquingKeysWith: { _, last in last })
    }

    public func interpret(_ text: String, in context: InterpretationContext) -> Interpretation {
        interpretations[text] ?? Interpretation(literal: text)
    }
}
