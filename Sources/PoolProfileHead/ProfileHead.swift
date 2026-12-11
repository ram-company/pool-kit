internal import Accelerate
public import Foundation
internal import PoolProfile

/// The scorers behind the catalog's traits: one linear row per signal over a search model's stored vectors, trained
/// on public images. A signal is one thing a photo may show (`pets.dog`, `travel.style.beach`); each has the bar a
/// photo's score must reach to count, and how often it shows in the libraries of people it holds for and of
/// everyone else.
public struct ProfileHead: Sendable {
    /// What its answers were made with: it changes whenever its weights, bars or rates change.
    public let revision: String
    /// The id of the search model whose vectors it scores.
    public let model: String
    let dimension: Int
    let signals: [Signal]
    /// One row of `dimension` weights per signal.
    private let weights: [Float]
    private let biases: [Float]

    struct Signal: Sendable, Hashable, Decodable {
        var name: String
        /// A photo shows the signal when its score is at or over this.
        var bar: Float
        /// How many photos of a day must show it for the day to count.
        var photos: Int
        /// The share of people it holds for, before any photo is read.
        var prior: Double
        /// The share of weeks that show it in a holder's library and in anyone else's, as Beta distributions.
        var holder: Rate
        var other: Rate
    }

    struct Rate: Sendable, Hashable, Decodable {
        var a: Double
        var b: Double
    }

    private struct File: Decodable {
        var revision: Int
        var catalog: String
        var model: String
        var dimension: Int
        var signals: [Signal]
        var weights: Data
    }

    /// Reads a head: its revision, the catalog and model it was trained for, its signals, and Float16 rows of
    /// `dimension` weights and a bias. One made for another catalog, or without a signal the catalog needs, is refused.
    public init(json: Data) throws(ProfileHeadError) {
        let file: File
        do { file = try JSONDecoder().decode(File.self, from: json) } catch { throw .unreadable("The profile head is unreadable: \(error.localizedDescription)") }
        guard file.catalog == ProfileCatalog.current.version else {
            throw .unreadable("The profile head answers catalog \(file.catalog), not \(ProfileCatalog.current.version).")
        }
        let values = file.weights.withUnsafeBytes { raw in raw.bindMemory(to: Float16.self).map(Float.init) }
        guard file.dimension > 0, values.count == file.signals.count * (file.dimension + 1) else {
            throw .unreadable("The profile head's weights do not match its signals.")
        }
        let missing = Set(ProfileRecipe.signals(of: ProfileCatalog.current)).subtracting(file.signals.map(\.name))
        guard missing.isEmpty else { throw .unreadable("The profile head has no scorer for \(missing.sorted().joined(separator: ", ")).") }
        let rows = stride(from: 0, to: values.count, by: file.dimension + 1)
        (revision, model, dimension, signals) = ("profile\(file.revision)", file.model, file.dimension, file.signals)
        weights = rows.flatMap { values[$0..<$0 + file.dimension] }
        biases = rows.map { values[$0 + file.dimension] }
    }

    func index(of signal: String) -> Int? {
        signals.firstIndex { $0.name == signal }
    }

    /// Each signal's score for one stored vector, less its bar: at or over zero, the photo shows it. False, with
    /// `margins` untouched, for a vector of another size.
    func score(_ vector: UnsafeBufferPointer<Float16>, into margins: inout [Float]) -> Bool {
        guard vector.count == dimension, let halves = vector.baseAddress else { return false }
        withUnsafeTemporaryAllocation(of: Float.self, capacity: dimension) { floats in
            var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: halves), height: 1, width: vImagePixelCount(dimension), rowBytes: dimension * 2)
            var destination = vImage_Buffer(data: floats.baseAddress, height: 1, width: vImagePixelCount(dimension), rowBytes: dimension * 4)
            vImageConvert_Planar16FtoPlanarF(&source, &destination, vImage_Flags(kvImageNoFlags))
            vDSP_mmul(weights, 1, floats.baseAddress!, 1, &margins, 1, vDSP_Length(signals.count), 1, vDSP_Length(dimension))
        }
        for index in signals.indices { margins[index] += biases[index] - signals[index].bar }
        return true
    }
}

/// Why a profile head could not be read.
public enum ProfileHeadError: Error, Sendable, Hashable {
    /// Its file is missing, in a shape this build does not read, or made for another catalog.
    case unreadable(String)
}
