import Foundation
public import PoolSources

extension Coordinate {
    /// Parses `lat,lon`.
    public init(parsing text: String) throws(QueryError) {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let latitude = Double(parts[0]), let longitude = Double(parts[1]) else {
            throw .invalidRegion("expected lat,lon, got \(text)")
        }
        try self.init(validating: latitude, longitude)
    }

    public init(validating latitude: Double, _ longitude: Double) throws(QueryError) {
        guard let coordinate = Coordinate(validLatitude: latitude, longitude: longitude) else {
            throw .invalidRegion("\(latitude),\(longitude) is not on Earth")
        }
        self = coordinate
    }

    /// Boxes that together contain every point within `meters` of this one: two when the circle
    /// crosses the antimeridian, every longitude when it reaches a pole.
    public func boundingBoxes(meters: Double) -> [BoundingBox] {
        let dLat = Self.degrees(spanning: meters)
        let minLatitude = latitude - dLat, maxLatitude = latitude + dLat
        if minLatitude <= -90 || maxLatitude >= 90 {
            return [BoundingBox(minLatitude: max(-90, minLatitude), maxLatitude: min(90, maxLatitude), minLongitude: -180, maxLongitude: 180)]
        }
        let dLon = dLat / max(cos(latitude * .pi / 180), 1e-6)
        guard dLon < 180 else {
            return [BoundingBox(minLatitude: minLatitude, maxLatitude: maxLatitude, minLongitude: -180, maxLongitude: 180)]
        }
        let west = longitude - dLon, east = longitude + dLon
        if west < -180 {
            return [
                BoundingBox(minLatitude: minLatitude, maxLatitude: maxLatitude, minLongitude: -180, maxLongitude: east),
                BoundingBox(minLatitude: minLatitude, maxLatitude: maxLatitude, minLongitude: west + 360, maxLongitude: 180),
            ]
        }
        if east > 180 {
            return [
                BoundingBox(minLatitude: minLatitude, maxLatitude: maxLatitude, minLongitude: west, maxLongitude: 180),
                BoundingBox(minLatitude: minLatitude, maxLatitude: maxLatitude, minLongitude: -180, maxLongitude: east - 360),
            ]
        }
        return [BoundingBox(minLatitude: minLatitude, maxLatitude: maxLatitude, minLongitude: west, maxLongitude: east)]
    }
}

public struct BoundingBox: Sendable, Hashable, Codable {
    public var minLatitude: Double
    public var maxLatitude: Double
    public var minLongitude: Double
    public var maxLongitude: Double

    /// Parses `south,west,north,east`.
    public init(parsing text: String) throws(QueryError) {
        let values = text.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard values.count == 4 else { throw .invalidRegion("expected south,west,north,east, got \(text)") }
        guard values[0] <= values[2], values[1] <= values[3] else {
            throw .invalidRegion("south must be below north and west left of east")
        }
        self.init(minLatitude: values[0], maxLatitude: values[2], minLongitude: values[1], maxLongitude: values[3])
    }

    public init(minLatitude: Double, maxLatitude: Double, minLongitude: Double, maxLongitude: Double) {
        self.minLatitude = minLatitude
        self.maxLatitude = maxLatitude
        self.minLongitude = minLongitude
        self.maxLongitude = maxLongitude
    }

    public func contains(_ point: Coordinate) -> Bool {
        (minLatitude...maxLatitude).contains(point.latitude) && (minLongitude...maxLongitude).contains(point.longitude)
    }
}

public struct Area: Sendable, Hashable, Codable {
    public enum Shape: Sendable, Hashable, Codable {
        case circle(center: Coordinate, radius: Double)
        case polygon([Coordinate])
    }

    public var name: String?
    public var shape: Shape
    /// The input feature this area came from; a MultiPoint or MultiPolygon gives several areas.
    public var feature = 0

    public init(name: String? = nil, shape: Shape, feature: Int = 0) {
        self.feature = feature
        self.name = name
        self.shape = shape
    }

    public var boundingBoxes: [BoundingBox] {
        switch shape {
        case .circle(let center, let radius):
            return center.boundingBoxes(meters: radius)
        case .polygon(let points):
            let lats = points.map(\.latitude), lons = points.map(\.longitude)
            return [BoundingBox(
                minLatitude: lats.min() ?? 0, maxLatitude: lats.max() ?? 0,
                minLongitude: lons.min() ?? 0, maxLongitude: lons.max() ?? 0,
            )]
        }
    }

    /// Meters from the area's center when the point is inside, nil when outside.
    public func match(_ point: Coordinate) -> Double? {
        switch shape {
        case .circle(let center, let radius):
            let meters = center.distance(to: point)
            return meters <= radius ? meters : nil
        case .polygon(let points):
            guard Self.polygon(points, contains: point) else { return nil }
            let center = Coordinate(
                latitude: points.map(\.latitude).reduce(0, +) / Double(points.count),
                longitude: points.map(\.longitude).reduce(0, +) / Double(points.count),
            )
            return center.distance(to: point)
        }
    }

    private static func polygon(_ ring: [Coordinate], contains point: Coordinate) -> Bool {
        var inside = false
        var j = ring.count - 1
        for i in ring.indices {
            let a = ring[i], b = ring[j]
            if (a.latitude > point.latitude) != (b.latitude > point.latitude),
               point.longitude < (b.longitude - a.longitude) * (point.latitude - a.latitude) / (b.latitude - a.latitude) + a.longitude {
                inside.toggle()
            }
            j = i
        }
        return inside
    }
}
