import Foundation

// MARK: - AutoAlbumPrompts

/// Text prompts for an album's zero-shot prototype, phrased for the
/// screenshot/app domain like `CategoryPrompts`. The description is the
/// album's matching logic and the name is only a display label, so renames
/// never move the prototype; albums without a description fall back to the
/// name so legacy name-only albums keep matching.
enum AutoAlbumPrompts {

    static func prompts(name: String, description: String?) -> [String] {
        let trimmedDescription = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard trimmedDescription.isEmpty else {
            return [
                trimmedDescription,
                "a screenshot of \(trimmedDescription)",
            ]
        }
        return [
            name,
            "a screenshot of \(name)",
            "a \(name) app screen",
        ]
    }
}
