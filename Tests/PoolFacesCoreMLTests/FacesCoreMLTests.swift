import CoreGraphics
import Foundation
import PoolFaces
@testable import PoolFacesCoreML
import Testing

@Suite struct CoreMLFaceEmbedderTests {
    @Test func aFailedTurnThroughTheModelLeavesThePhotoUnread() {
        let vector = FaceVector(source: "sface", revision: "r1", confidence: nil, values: [1, 0])
        // A face that cannot be embedded is stored without a vector; the photo is read.
        #expect(CoreMLFaceEmbedder.gathered([.vector(vector), .none]) == [vector, nil])
        // A model that could not run says nothing about the face: the whole photo waits for the next pass.
        #expect(CoreMLFaceEmbedder.gathered([.vector(vector), .failed]) == nil)
    }
}
