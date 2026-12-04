import Foundation
@_spi(PoolCLI) import PoolModels
@_spi(PoolCLI) import PoolModelsTesting
import Testing

@Suite struct PoolModelsTests {
    @Test func signaturesAreValuesOfTheModelAlone() {
        #expect(SearchModel.siglip2.signature == SearchModel.siglip2Signature)
        #expect(SearchModel.catalog.dropFirst().map(\.signature) == ["siglip2-so400m-256|coreml|r1", "mobileclip2-s4|coreml|r1", "metaclip2-b16|coreml|r1"])
        let elsewhere = SearchModel(id: "far", name: "Far", summary: "", license: "", licenseURL: nil, source: nil, runtime: .external(signature: "far|remote|8|r1"), revision: 1)
        #expect(elsewhere.signature == "far|remote|8|r1")
        #expect(!elsewhere.runsFromFiles && !elsewhere.isBuiltIn && elsewhere.converter == nil)
        #expect(SearchModel.catalog.compactMap(\.converter) == ["siglip2.py", "mobileclip2.py", "metaclip2.py"])
    }

    @Test func modelsLiveInTheModelsFolderOfTheDataFolder() {
        #expect(SearchModel.root(in: URL(filePath: "/data")) == URL(filePath: "/data/Models"))
    }

    @Test func aFailureAtTheModelKeepsItsCaseAndACancellationStaysOne() {
        #expect(ModelError(loading: ModelError.notInstalled("siglip2")) == .notInstalled("siglip2"))
        #expect(ModelError(loading: CancellationError()) == .cancelled)
        #expect(ModelError(loading: CocoaError(.fileReadCorruptFile)) == .loadFailed(CocoaError(.fileReadCorruptFile).localizedDescription))
    }

    @Test func aPassTakesTheNeuralEngineThenTheGPUThenTheCPU() async throws {
        let backend = FixedEmbedder(imageVector: [1, 0], textVectors: ["cat": [0, 1]])
        #expect(try await backend.imageEncoders(count: 5).count == 3)
        #expect(try await backend.embed(text: "cat") == [0, 1])
        await #expect(throws: ModelError.loadFailed("no vector for dog")) { try await backend.embed(text: "dog") }
    }
}
