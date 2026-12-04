import Foundation

struct AssetRemoval: Sendable {
    static let none = AssetRemoval(removedCount: 0, writeDuration: .zero)

    let removedCount: Int
    let writeDuration: Duration

}
