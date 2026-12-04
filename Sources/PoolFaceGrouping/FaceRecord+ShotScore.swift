import Foundation
public import PoolFaces

extension FaceRecord {
    /// Below this the eyes are taken as closed: open eyes measured 0.14 to 0.41 on portraits.
    public static let closedEyes = 0.12

    /// Nil when the eyes could not be judged: no landmarks, or a face turned too far to see both.
    public var eyesOpen: Bool? {
        guard let eyeOpenness, abs(yaw ?? 0) <= .pi / 6 else { return nil }
        return eyeOpenness >= Self.closedEyes
    }

    /// How good a picture of the person this face is, for covers and sheets: eyes open where that
    /// is known, facing the camera, large, sharp, and Vision's capture quality. It says nothing
    /// about how the photo looks.
    public var shotScore: Double {
        let frontal = max(0, 1 - abs(yaw ?? 0) / (.pi / 4)) * max(0, 1 - abs(pitch ?? 0) / (.pi / 4))
        let size = min(1, Double(pixels) / 320)
        let sharp = min(1, (sharpness ?? 0) / 400)
        let score = 0.3 * (quality ?? 0) + 0.25 * frontal + 0.2 * size + 0.25 * sharp
        return eyesOpen == false ? score * 0.25 : score
    }
}
