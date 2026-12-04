public import Foundation
public import PoolSources

/// Photos grouped into what happened when, the way Photos groups moments: a new event starts
/// after `gap` without photos, or when the next located photo is `jump` from the last located one.
/// An event's id is its first photo's row, so it holds while that photo stays first.
@_spi(PoolCLI) public enum Events: Sendable {
    public static let gap = Duration.seconds(3 * 3600)
    public static let jump = 30_000.0

    public struct Photo: Sendable {
        public let rowID: Int64
        public let date: Double
        public let location: Coordinate?

        public init(rowID: Int64, date: Double, location: Coordinate?) {
            self.rowID = rowID
            self.date = date
            self.location = location
        }
    }

    /// Photos in date order to each one's event id.
    public static func group(_ photos: [Photo]) -> [Int64: Int64] {
        var events = [Int64: Int64]()
        var current: Int64?
        var lastDate = -Double.infinity
        var lastLocation: Coordinate?
        for photo in photos {
            let moved = if let location = photo.location, let lastLocation { location.distance(to: lastLocation) > jump } else { false }
            if current == nil || photo.date - lastDate > gap.seconds || moved { current = photo.rowID }
            events[photo.rowID] = current
            lastDate = photo.date
            if let location = photo.location { lastLocation = location }
        }
        return events
    }
}

@_spi(PoolCLI) public struct EventSummary: Sendable, Hashable, Codable {
    public var id: Int64
    public var start: Date
    public var end: Date
    public var count: Int
    public var latitude: Double?
    public var longitude: Double?
    /// Where most of its photos were taken.
    public var place: String?
    /// The event's first photo.
    public var cover: String

    enum CodingKeys: String, CodingKey { case id, start, end, count = "photos", latitude, longitude, place, cover }

    public init(
        id: Int64, start: Date, end: Date, count: Int, latitude: Double? = nil, longitude: Double? = nil, place: String? = nil, cover: String,
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.count = count
        self.latitude = latitude
        self.longitude = longitude
        self.place = place
        self.cover = cover
    }
}
