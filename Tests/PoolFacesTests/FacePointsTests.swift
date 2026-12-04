import CoreGraphics
import Foundation
@_spi(PoolCLI) @testable import PoolFaces
import Testing

@Suite struct FacePointsTests {
    @Test func theFivePointsLandOnTheTemplateAfterATurnAScaleAndAShift() throws {
        let turn = CGAffineTransform(rotationAngle: 0.4).scaledBy(x: 3.5, y: 3.5).concatenating(CGAffineTransform(translationX: 400, y: 250))
        let points = FacePoints.template.map { $0.applying(turn) }
        let back = try #require(FacePoints.similarity(from: points))
        for (point, expected) in zip(points, FacePoints.template) {
            let mapped = point.applying(back)
            #expect(abs(mapped.x - expected.x) < 0.001 && abs(mapped.y - expected.y) < 0.001)
        }
    }

    @Test func aLargerModelInputScalesWhereTheFivePointsLand() throws {
        let turn = CGAffineTransform(rotationAngle: 0.4).scaledBy(x: 3.5, y: 3.5).concatenating(CGAffineTransform(translationX: 400, y: 250))
        let points = FacePoints.template.map { $0.applying(turn) }
        #expect(FacePoints.similarity(from: points, side: 112) == FacePoints.similarity(from: points))
        let back = try #require(FacePoints.similarity(from: points, side: 224))
        for (point, expected) in zip(points, FacePoints.template) {
            let mapped = point.applying(back)
            #expect(abs(mapped.x - 2 * expected.x) < 0.001 && abs(mapped.y - 2 * expected.y) < 0.001)
        }
    }

    @Test func aCropReadsTopRowFirstInRedGreenBlue() throws {
        // A picture whose top half is red and bottom half blue.
        let side = 16
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side / 2))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: side / 2, width: side, height: side / 2))
        let image = try #require(context.makeImage())
        let crop = try #require(FacePoints.crop(image, transform: .identity, side: side))
        let bytes = try #require(crop.data).bindMemory(to: UInt8.self, capacity: side * side * 4)
        #expect(bytes[0] > 200 && bytes[2] < 60)
        let last = (side * side - 1) * 4
        #expect(bytes[last] < 60 && bytes[last + 2] > 200)
    }
}
