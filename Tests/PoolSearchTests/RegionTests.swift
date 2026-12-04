import PoolSearch
import PoolSources
import Testing

@Suite struct RegionTests {
    @Test func circleBoundingBoxContainsTheRadius() throws {
        let center = Coordinate(latitude: 52.52, longitude: 13.405)
        let box = try #require(center.boundingBoxes(meters: 1000).first)
        let east = Coordinate(latitude: 52.52, longitude: box.maxLongitude)
        #expect(abs(center.distance(to: east) - 1000) < 1)
    }

    @Test func coordinatesOffEarthAreRejected() {
        #expect(throws: QueryError.invalidRegion("91.0,0.0 is not on Earth")) { try Coordinate(parsing: "91,0") }
    }
}

@Suite struct BoundingBoxEdgeTests {
    @Test func aCircleAcrossTheAntimeridianSplitsInTwo() {
        let boxes = Coordinate(latitude: 0, longitude: 179.9).boundingBoxes(meters: 50_000)
        #expect(boxes.count == 2)
        #expect(boxes.contains { $0.contains(Coordinate(latitude: 0, longitude: -179.9)) })
        #expect(boxes.contains { $0.contains(Coordinate(latitude: 0, longitude: 179.8)) })
    }

    @Test func aCircleReachingAPoleCoversEveryLongitude() throws {
        let boxes = Coordinate(latitude: 89.5, longitude: 10).boundingBoxes(meters: 100_000)
        // 100 km is 0.8993° of latitude on the mean Earth radius.
        let box = try #require(boxes.first)
        #expect(boxes.count == 1)
        #expect(abs(box.minLatitude - 88.6007) < 1e-4)
        #expect(box.maxLatitude == 90 && box.minLongitude == -180 && box.maxLongitude == 180)
    }
}
