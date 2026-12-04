import Foundation

struct IndexStateRepair: Sendable {
    static let none = IndexStateRepair(repairedCount: 0, writeDuration: .zero)

    let repairedCount: Int
    let writeDuration: Duration
}
