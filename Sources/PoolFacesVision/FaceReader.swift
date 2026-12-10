internal import Accelerate
public import CoreGraphics
import Foundation
@_spi(PoolCLI) public import PoolFaces
internal import Vision

/// Finds the faces in a photo with Apple Vision's public requests: box, landmarks, pose and capture
/// quality. The identity vector comes from the embedder it is given.
public enum FaceReader: Sendable {
    /// The short side photos are read at: a face 3% of the frame is still 36 px.
    public static let shortSide: CGFloat = 1200
    /// Smaller faces are not stored: there is nothing in them to tell people apart.
    static let minimumPixels = 32
    static let cropSide = 112
    private static let grayColorSpace = CGColorSpaceCreateDeviceGray()

    /// The faces of at least `minimumPixels`, empty when there are none, nil when Vision failed.
    /// Vision works on the calling thread and waits on its own locks, so a host caps how many run at once.
    public static func read(_ image: CGImage, embedder: any FaceEmbedder) -> [FoundFace]? {
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        // Rectangles first: that request is the one documented to give roll, yaw and pitch.
        let rectangles = VNDetectFaceRectanglesRequest()
        guard (try? handler.perform([rectangles])) != nil else { return nil }
        let width = Double(image.width), height = Double(image.height)
        let found = (rectangles.results ?? []).filter { face in
            min(Double(face.boundingBox.width) * width, Double(face.boundingBox.height) * height) >= Double(minimumPixels)
        }
        guard !found.isEmpty else { return [] }

        /// What a later request says about one of `found`: by the observation's id, else by the result
        /// whose box is the same face's (the overlap an anchor needs).
        func answer<Value>(for face: VNFaceObservation, among results: [VNFaceObservation], _ value: (VNFaceObservation) -> Value?) -> Value? {
            func overlap(_ other: VNFaceObservation) -> CGFloat {
                let shared = face.boundingBox.intersection(other.boundingBox)
                guard !shared.isNull else { return 0 }
                let area = shared.width * shared.height
                return area / (face.boundingBox.width * face.boundingBox.height + other.boundingBox.width * other.boundingBox.height - area)
            }
            let match = results.first { $0.uuid == face.uuid } ?? results.max { overlap($0) < overlap($1) }
            guard let match, match.uuid == face.uuid || overlap(match) >= FaceAnchor.minimumOverlap else { return nil }
            return value(match)
        }
        let landmarks = VNDetectFaceLandmarksRequest(), quality = VNDetectFaceCaptureQualityRequest()
        landmarks.inputFaceObservations = found
        quality.inputFaceObservations = found
        let marked: [VNFaceObservation]
        let scored: [VNFaceObservation]
        if (try? handler.perform([landmarks, quality])) != nil {
            marked = landmarks.results ?? []
            scored = quality.results ?? []
        } else {
            marked = (try? handler.perform([landmarks])) != nil ? landmarks.results ?? [] : []
            scored = (try? handler.perform([quality])) != nil ? quality.results ?? [] : []
        }
        // The embedders get faces that carry landmarks and pose together.
        let faces = found.map { face in answer(for: face, among: marked) { $0.landmarks == nil ? nil : $0 } ?? face }
        guard let vectors = embedder.vectors(for: FacePhoto(image: image, handler: handler, faces: faces)) else { return nil }
        return found.enumerated().map { index, face in
            let box = face.boundingBox
            let points = FacePoints(faces[index], roll: face.roll?.doubleValue, imageWidth: width, imageHeight: height)
            return FoundFace(
                // Vision's origin is the bottom left.
                box: FaceBox(x: Double(box.minX), y: Double(1 - box.maxY), width: Double(box.width), height: Double(box.height)),
                pixels: Int(min(Double(box.width) * width, Double(box.height) * height).rounded()),
                quality: answer(for: face, among: scored) { $0.faceCaptureQuality.map(Double.init) },
                roll: face.roll?.doubleValue, yaw: face.yaw?.doubleValue, pitch: face.pitch?.doubleValue,
                sharpness: sharpness(of: image, box: box),
                eyeOpenness: points?.eyeOpenness,
                vector: index < vectors.count ? vectors[index] : nil,
            )
        }
    }

    /// Variance of the Laplacian over the face drawn at one size, in grey: a sharp face has strong edges.
    static func sharpness(of image: CGImage, box: CGRect) -> Double? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let side = cropSide
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
            space: grayColorSpace, bitmapInfo: CGImageAlphaInfo.none.rawValue,
        ) else { return nil }
        context.interpolationQuality = .medium
        let face = CGRect(x: box.minX * width, y: box.minY * height, width: box.width * width, height: box.height * height)
        guard face.width > 0, face.height > 0 else { return nil }
        context.scaleBy(x: CGFloat(side) / face.width, y: CGFloat(side) / face.height)
        context.translateBy(x: -face.minX, y: -face.minY)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: side * side)
        var sum = 0.0, squares = 0.0
        for y in 1..<(side - 1) {
            for x in 1..<(side - 1) {
                let at = y * side + x
                let value = Double(4 * Int(pixels[at]) - Int(pixels[at - 1]) - Int(pixels[at + 1]) - Int(pixels[at - side]) - Int(pixels[at + side]))
                sum += value
                squares += value * value
            }
        }
        let count = Double((side - 2) * (side - 2))
        return squares / count - (sum / count) * (sum / count)
    }
}
