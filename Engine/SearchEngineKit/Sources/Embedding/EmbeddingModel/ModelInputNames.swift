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

    static func sigLIPTextInputNames(from names: [String]) -> (inputIDs: String, attentionMask: String) {
        let inputIDs = selectInputName(
            from: names,
            preferredSubstrings: ["input_ids", "inputids", "ids", "input", "text"],
        ) ?? "input_ids"

        let remainingNames = names.filter { $0 != inputIDs }
        let attentionMask = selectInputName(
            from: remainingNames,
            preferredSubstrings: ["attention_mask", "attentionmask", "mask"],
        ) ?? "attention_mask"

        return (inputIDs, attentionMask)
    }
}
