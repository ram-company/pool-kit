import Foundation
@_spi(PoolCLI) import PoolIndex
import PoolSearch
import Testing

/// The `pool.*` JSON documents hold these summaries: their durations stay a number of seconds under the keys they always had.
@Suite struct DurationCodingTests {
    private func document(_ value: some Encodable) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    @Test func anIndexSummaryKeepsItsDurationsAsSecondsUnderTheirKeys() throws {
        let summary = IndexSummary(
            sync: [:], embedded: 1, failed: 0, unavailable: 0, fromLocal: 1, fromRemote: 0, encoders: 1, duration: .milliseconds(1_500),
            embeddingDuration: .milliseconds(250), progress: IndexProgress(total: 1, embedded: 1, failed: 0, located: 0))
        let json = try document(summary)
        #expect(Set(json.keys) == [
            "sync", "embedded", "failed", "unavailable", "timedOut", "fromLocal", "fromRemote", "encoders", "seconds", "embeddingSeconds",
            "progress", "notAnswering",
        ])
        #expect(json["seconds"] as? Double == 1.5 && json["embeddingSeconds"] as? Double == 0.25)
        #expect(try JSONDecoder().decode(IndexSummary.self, from: JSONEncoder().encode(summary)) == summary)
    }

    @Test func eachJobSummaryKeepsItsDurationAsSecondsUnderItsKey() throws {
        let creators = CreatorSummary(checked: 2, found: 1, unreadable: 0, duration: .milliseconds(500))
        let text = TextSummary(read: 2, withText: 1, unreadable: 0, duration: .seconds(2))
        let faces = FaceSummary(read: 2, faces: 3, unreadable: 0, duration: .milliseconds(1_250), source: "sface", groups: 1)
        #expect(Set(try document(creators).keys) == ["checked", "found", "unreadable", "seconds"])
        #expect(Set(try document(text).keys) == ["read", "withText", "unreadable", "seconds"])
        #expect(Set(try document(faces).keys) == ["read", "faces", "unreadable", "seconds", "source", "groups"])
        #expect(try document(creators)["seconds"] as? Double == 0.5)
        #expect(try document(text)["seconds"] as? Double == 2)
        #expect(try document(faces)["seconds"] as? Double == 1.25)
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        #expect(try decoder.decode(CreatorSummary.self, from: encoder.encode(creators)) == creators)
        #expect(try decoder.decode(TextSummary.self, from: encoder.encode(text)) == text)
        #expect(try decoder.decode(FaceSummary.self, from: encoder.encode(faces)) == faces)
    }
}
