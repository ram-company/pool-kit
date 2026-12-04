import Foundation

struct Token: Sendable {
    enum Kind: Sendable { case word, punct, quote }
    let range: Range<String.Index>
    let text: String
    /// Folded: any case, accents ignored except й; possessive 's removed.
    let key: String
    let kind: Kind
    let capitalized: Bool
    let possessive: Bool
    var isWord: Bool { kind == .word }
    var number: Int? { key.allSatisfy(\.isASCIIDigit) && key.count <= 6 ? Int(key) : nil }
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// Case and accent folding as `Places.key` does it, but keeping й and folding ё to е.
func fold(_ s: some StringProtocol) -> String {
    var out = ""
    for ch in s.lowercased() {
        switch ch {
        case "й": out.append("\u{E000}")
        case "ı": out.append("i")
        case "ß": out.append("ss")
        default: out.append(ch)
        }
    }
    return out.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil).replacingOccurrences(of: "\u{E000}", with: "й")
}

func isCyrillic(_ s: String) -> Bool { s.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) } }

private let quoteCharacters: Set<Character> = ["\"", "“", "”", "„", "«", "»", "‟"]
private let splitPunctuation: Set<Character> = [",", ";", "!", "?", "(", ")", "[", "]", "{", "}", ":", "…", "|"]

func tokenize(_ text: String) -> [Token] {
    var out: [Token] = []
    var start: String.Index?
    func flush(_ end: String.Index) {
        guard let s = start else { return }
        start = nil
        var lo = s, hi = end
        // Trim edge punctuation that belongs to the sentence, not the word.
        while lo < hi, "'’.-".contains(text[lo]) { lo = text.index(after: lo) }
        while lo < hi, "'’.".contains(text[text.index(before: hi)]) { hi = text.index(before: hi) }
        guard lo < hi else { return }
        var word = String(text[lo..<hi])
        var possessive = false
        for suffix in ["'s", "’s"] where word.lowercased().hasSuffix(suffix) && word.count > 2 {
            word.removeLast(2)
            possessive = true
        }
        let capitalized = word.first?.isUppercase ?? false
        out.append(Token(range: lo..<hi, text: word, key: fold(word), kind: .word, capitalized: capitalized, possessive: possessive))
    }
    var i = text.startIndex
    while i < text.endIndex {
        let ch = text[i]
        let next = text.index(after: i)
        if ch.isWhitespace {
            flush(i)
        } else if quoteCharacters.contains(ch) || splitPunctuation.contains(ch) {
            flush(i)
            out.append(Token(range: i..<next, text: String(ch), key: String(ch), kind: quoteCharacters.contains(ch) ? .quote : .punct, capitalized: false, possessive: false))
        } else if start == nil {
            start = i
        }
        i = next
    }
    flush(text.endIndex)
    return out
}
