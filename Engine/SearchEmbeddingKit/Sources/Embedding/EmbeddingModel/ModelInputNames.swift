import Foundation

// MARK: - ModelInputNames

enum ModelInputNames {
    static func selectInputName(from names: [String], preferredSubstrings: [String]) -> String? {
        for substring in preferredSubstrings {
            if let match = names.first(where: { $0.lowercased().contains(substring) }) {
                return match
            }
        }
        return names.first
    }
}
