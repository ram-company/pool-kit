import Foundation
public import IndexingPipelineKit

extension AssetInfo: IndexableItem {

    public var contentSignature: String {
        let modificationPart = modificationDate.map { String($0.timeIntervalSince1970) } ?? "none"
        let creationPart = creationDate.map { String($0.timeIntervalSince1970) } ?? "none"
        return "\(pixelWidth)x\(pixelHeight)|c=\(creationPart)|m=\(modificationPart)"
    }
}
