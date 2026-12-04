import CoreGraphics
import Foundation
@_spi(PoolCLI) @testable import PoolSources
import Testing

@Suite struct CoordinateTests {
    @Test func distanceBetweenKnownPoints() {
        let lovePark = Coordinate(latitude: 39.9543, longitude: -75.1652)
        let cityHall = Coordinate(latitude: 39.9526, longitude: -75.1635)
        #expect(abs(lovePark.distance(to: cityHall) - 237) < 5)
    }
}

@Suite struct VideoSamplerTests {
    @Test func samplesEveryTwoSecondsWithinBounds() {
        #expect(VideoSampler.times(duration: 1).count == 3)
        #expect(VideoSampler.times(duration: 16).count == 8)
        #expect(VideoSampler.times(duration: 600).count == 16)
        let times = VideoSampler.times(duration: 10)
        #expect(times.first == 0.25 && abs((times.last ?? 0) - 9.75) < 1e-9)
        #expect(zip(times, times.dropFirst()).allSatisfy { $0 < $1 })
    }
}

@Suite struct JobImageSizeTests {
    @Test(arguments: [
        (4032, 3024, 1365.0, 1024.0), (1179, 269, 1179.0, 269.0), (786, 10663, 786.0, 10663.0), (3579, 720, 3579.0, 720.0),
        (1000, 40000, 632.0, 25298.0),
    ])
    func aJobReadsAtItsShortSideWithoutEnlargingAndWithinSixteenMegapixels(width: Int, height: Int, wide: Double, tall: Double) {
        let size = AssetSources.jobTargetSize(width: width, height: height, side: 1024)
        #expect(size == CGSize(width: wide, height: tall))
    }

    @Test(arguments: [
        (4032, 3024, 1365, 1024, true), (4032, 3024, 1229, 922, true), (4032, 3024, 512, 384, false),
        (500, 300, 500, 300, true), (786, 10663, 360, 4883, false),
    ])
    func aSmallerStandInIsNotJobSizedButTheWholeSmallOriginalIs(width: Int, height: Int, imageWidth: Int, imageHeight: Int, expected: Bool) throws {
        let image = try blankImage(width: imageWidth, height: imageHeight)
        #expect(AssetSources.isJobSized(image, width: width, height: height, side: 1024) == expected)
    }
}

func blankImage(width: Int = 8, height: Int = 8) throws -> CGImage {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
    ))
    return try #require(context.makeImage())
}
