public import CoreGraphics
import Foundation
package import Vision

/// The five points face models are trained to see in fixed places: both eyes, the nose tip and the
/// mouth's corners, in pixels from the photo's top left, taken from Vision's landmarks.
@_spi(PoolCLI) public struct FacePoints: Sendable {
    /// Left eye, right eye, nose, left mouth corner, right mouth corner, as the photo shows them.
    package var points: [CGPoint]
    package var eyeOpenness: Double?

    /// `roll` is the head's tilt when the caller knows it better than `face` does.
    package init?(_ face: VNFaceObservation, roll: Double? = nil, imageWidth: Double, imageHeight: Double) {
        guard let landmarks = face.landmarks else { return nil }
        let size = CGSize(width: imageWidth, height: imageHeight)
        func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            (region?.pointsInImage(imageSize: size) ?? []).map { CGPoint(x: $0.x, y: imageHeight - $0.y) }
        }
        func centre(_ points: [CGPoint]) -> CGPoint? {
            guard !points.isEmpty else { return nil }
            return CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(points.count), y: points.map(\.y).reduce(0, +) / CGFloat(points.count))
        }
        let leftOutline = points(landmarks.leftEye), rightOutline = points(landmarks.rightEye)
        guard let one = centre(points(landmarks.leftPupil)) ?? centre(leftOutline),
              let other = centre(points(landmarks.rightPupil)) ?? centre(rightOutline) else { return nil }
        // Vision names eyes by the person's own left and right; the template wants them as the upright face shows them.
        let roll = roll ?? face.roll?.doubleValue ?? 0
        let across = CGPoint(x: cos(roll), y: -sin(roll))
        func along(_ point: CGPoint) -> CGFloat { point.x * across.x + point.y * across.y }
        let (leftEye, rightEye) = along(one) <= along(other) ? (one, other) : (other, one)
        let between = CGPoint(x: (leftEye.x + rightEye.x) / 2, y: (leftEye.y + rightEye.y) / 2)
        let crest = points(landmarks.noseCrest)
        let lips = points(landmarks.outerLips)
        guard let nose = crest.max(by: { hypot($0.x - between.x, $0.y - between.y) < hypot($1.x - between.x, $1.y - between.y) }),
              let leftCorner = lips.min(by: { along($0) < along($1) }), let rightCorner = lips.max(by: { along($0) < along($1) }) else { return nil }
        self.points = [leftEye, rightEye, nose, leftCorner, rightCorner]
        let openings = [leftOutline, rightOutline].compactMap(Self.opening)
        eyeOpenness = openings.isEmpty ? nil : openings.reduce(0, +) / Double(openings.count)
    }

    /// An eye outline's height over its width, taking the outline as an ellipse of the same area.
    private static func opening(_ outline: [CGPoint]) -> Double? {
        guard outline.count >= 4 else { return nil }
        var width = 0.0, doubled = 0.0
        for (index, point) in outline.enumerated() {
            let next = outline[(index + 1) % outline.count]
            doubled += Double(point.x * next.y - next.x * point.y)
            for other in outline[(index + 1)...] { width = max(width, Double(hypot(point.x - other.x, point.y - other.y))) }
        }
        guard width > 0 else { return nil }
        return abs(doubled) / 2 / (width * width) * 4 / .pi
    }

    /// Where these points sit in the 112 by 112 crop face models are trained on.
    static let template: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014), CGPoint(x: 56.0252, y: 71.7366),
        CGPoint(x: 41.5493, y: 92.3655), CGPoint(x: 70.7299, y: 92.2041),
    ]

    /// The turn, scale and shift (no mirroring, no shear) that best lays `points` on `template`
    /// scaled to a crop of `side` pixels, both measured from the top left.
    package static func similarity(from points: [CGPoint], side: Int = 112) -> CGAffineTransform? {
        let scale = CGFloat(side) / 112
        let template = FacePoints.template.map { CGPoint(x: $0.x * scale, y: $0.y * scale) }
        guard points.count == template.count, !points.isEmpty else { return nil }
        let count = CGFloat(points.count)
        let from = CGPoint(x: points.map(\.x).reduce(0, +) / count, y: points.map(\.y).reduce(0, +) / count)
        let to = CGPoint(x: template.map(\.x).reduce(0, +) / count, y: template.map(\.y).reduce(0, +) / count)
        var along: CGFloat = 0, across: CGFloat = 0, spread: CGFloat = 0
        for (point, target) in zip(points, template) {
            let px = point.x - from.x, py = point.y - from.y, tx = target.x - to.x, ty = target.y - to.y
            along += px * tx + py * ty
            across += px * ty - py * tx
            spread += px * px + py * py
        }
        guard spread > 0 else { return nil }
        let a = along / spread, b = across / spread
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: to.x - (a * from.x - b * from.y), ty: to.y - (b * from.x + a * from.y))
    }

    /// The face drawn into a square of `side` pixels by `transform`, which maps photo pixels to crop
    /// pixels, both from the top left. Rows come top first, as red, green, blue and one unused byte.
    /// Colours are sRGB, what the models were trained on; `space` keeps a picture's own numbers instead.
    public static func crop(_ image: CGImage, transform: CGAffineTransform, side: Int, space: CGColorSpace? = nil) -> CGContext? {
        guard let space = space ?? CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ) else { return nil }
        context.interpolationQuality = .high
        // Core Graphics counts from the bottom left on both sides of the transform.
        let flipPhoto = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(image.height))
        let flipCrop = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(side))
        context.concatenate(flipPhoto.concatenating(transform).concatenating(flipCrop))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context
    }

    /// The box with a margin, upright, as a picture for people to look at.
    /// `inside` keeps the cut within the photo: a face at the photo's edge is then off centre, and a
    /// face larger than the photo allows gets less room, instead of black where the photo ends.
    public static func portrait(of image: CGImage, box: FaceBox, side: Int, margin: Double = 0.35, inside: Bool = false) -> CGImage? {
        let width = Double(image.width), height = Double(image.height)
        var size = max(box.width * width, box.height * height) * (1 + 2 * margin)
        guard size > 0 else { return nil }
        var centreX = (box.x + box.width / 2) * width, centreY = (box.y + box.height / 2) * height
        if inside {
            size = min(size, width, height)
            centreX = min(max(centreX, size / 2), width - size / 2)
            centreY = min(max(centreY, size / 2), height - size / 2)
        }
        let scale = Double(side) / size
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: Double(side) / 2 - centreX * scale, ty: Double(side) / 2 - centreY * scale)
        return crop(image, transform: transform, side: side)?.makeImage()
    }
}
