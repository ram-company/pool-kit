import Foundation
@_spi(PoolCLI) import PoolLicensing
import Testing

@Suite struct PublishableKeyTests {
    /// Made up: today's prefix and 32 characters of base64url.
    static let body = "abcdefghijklmnop" + "qrstuvwxyz-_0123"
    static let text = "pk_live_" + PublishableKeyTests.body

    @Test func acceptsTodaysFormatAroundWhitespace() throws {
        let key = try PublishableKey("  \(Self.text)\n")
        #expect(key == (try PublishableKey(Self.text)))
    }

    static let short = String(body.dropLast())
    static let refusals: [(String, PublishableKey.Problem)] = [
        ("", .empty),
        (" \n ", .empty),
        ("sk_live_" + body, .unknownPrefix),
        ("pk_test_" + body, .unknownPrefix),
        ("pk_live_" + short, .malformed),
        ("pk_live_" + body + "x", .malformed),
        ("pk_live_" + short + "=", .malformed),
        ("pk_live_" + short + " ", .malformed),
    ]

    @Test(arguments: refusals)
    func refuses(_ text: String, problem: PublishableKey.Problem) {
        #expect(throws: problem) { try PublishableKey(text) }
    }

    @Test func noDescriptionShowsTheWholeKey() throws {
        let key = try PublishableKey(Self.text)
        var dumped = ""
        dump(key, to: &dumped)
        let shown = [key.description, key.debugDescription, String(describing: key), String(reflecting: key), "\(key)", dumped]
        for text in shown {
            #expect(!text.contains(Self.body))
            #expect(!text.contains(Self.body.dropFirst(2).dropLast(4)))
        }
        #expect(key.description == "pk_live_…0123")
    }

    /// Shared with the server.
    static let vectors = [
        "pool_pk_0123456789ABCDEFGHIJKLMNOPQRSTUV1ggZdL",
        "pool_pk_zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz4W8LJS",
        "pool_pk_000000000000000000000000000000002wjyrI",
    ]

    @Test(arguments: vectors)
    func acceptsTheSharedVectorsAndRefusesEveryOneCharacterChange(_ vector: String) throws {
        let key = try PublishableKey(vector)
        #expect(key.description == "pool_pk_…" + vector.suffix(4))
        let characters = Array(vector)
        for index in characters.indices.dropFirst(8) {
            for replacement in ["0", "z", "_"] where Character(replacement) != characters[index] {
                var changed = characters
                changed[index] = Character(replacement)
                #expect(throws: PublishableKey.Problem.malformed) { try PublishableKey(String(changed)) }
            }
        }
        #expect(throws: PublishableKey.Problem.malformed) { try PublishableKey(String(vector.dropLast())) }
        #expect(throws: PublishableKey.Problem.malformed) { try PublishableKey(vector + "0") }
    }

    @Test func problemsNeverCarryTheText() {
        do throws(PublishableKey.Problem) {
            _ = try PublishableKey("pk_live_" + Self.body + "zz")
            Issue.record("A 34-character body was accepted.")
        } catch {
            #expect(!String(describing: error).contains(Self.body))
            #expect(!error.localizedDescription.contains(Self.body))
        }
    }
}
