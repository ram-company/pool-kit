package import CoreMedia

extension Duration {
    /// Below this many seconds a duration's whole seconds fit, and `Duration.seconds(_:)` does not trap.
    package static let secondsLimit = 0x1p63

    /// A length or position read as seconds from outside: a flag, a saved document, a media time, the index.
    /// Nil for what no video length can be: not a number, infinite, negative, or past `secondsLimit`.
    package init?(seconds: Double) {
        guard seconds.isFinite, seconds >= 0, seconds < Self.secondsLimit else { return nil }
        self = .seconds(seconds)
    }

    /// A media time as a duration; nil for an invalid or indefinite time, whose seconds are not a number.
    package init?(_ time: CMTime) {
        self.init(seconds: CMTimeGetSeconds(time))
    }

    /// The duration as a number of seconds, the form JSON documents, saved queries and the index keep.
    package var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}

// Synthesized coding picks these over `Duration`'s own pair only for a single field, in a file that imports
// PoolSources: an array or dictionary of durations still codes as that pair.
extension KeyedEncodingContainer {
    package mutating func encode(_ value: Duration, forKey key: Key) throws {
        try encode(value.seconds, forKey: key)
    }

    package mutating func encodeIfPresent(_ value: Duration?, forKey key: Key) throws {
        try encodeIfPresent(value?.seconds, forKey: key)
    }
}

extension KeyedDecodingContainer {
    package func decode(_ type: Duration.Type, forKey key: Key) throws -> Duration {
        try duration(from: decode(Double.self, forKey: key), forKey: key)
    }

    package func decodeIfPresent(_ type: Duration.Type, forKey key: Key) throws -> Duration? {
        try decodeIfPresent(Double.self, forKey: key).map { seconds in try duration(from: seconds, forKey: key) }
    }

    private func duration(from seconds: Double, forKey key: Key) throws -> Duration {
        guard let duration = Duration(seconds: seconds) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "\(seconds) is not a number of seconds a video can last.")
        }
        return duration
    }
}
