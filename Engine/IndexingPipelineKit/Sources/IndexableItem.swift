import Foundation

public nonisolated protocol IndexableItem: Sendable, Identifiable where ID == String {
    var contentSignature: String { get }
}
