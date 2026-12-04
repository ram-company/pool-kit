public import Foundation

/// How a Photos record's content signature is written: its size, and its last edit or revert to the
/// second. The Photos source writes it and the library copies read the edit back, so both use this.
public enum PhotoLibrarySignature: Sendable {
    public static func make(width: Int, height: Int, editDate: Date?) -> String {
        "\(width)x\(height)" + (editDate.map { "@\(Int($0.timeIntervalSince1970))" } ?? "")
    }

    /// The time of the last edit or revert a signature records, to the second; nil for a photo never edited.
    public static func editDate(in signature: String) -> Date? {
        guard let at = signature.firstIndex(of: "@"), let seconds = TimeInterval(signature[signature.index(after: at)...]) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}
