internal import Accelerate
public import Foundation
internal import PoolProfile

/// The scorers behind the catalog's traits: one linear row per signal over a search model's stored vectors, trained
/// on public images. A signal is one thing a photo may show (`pets.dog`, `travel.style.beach`); each has the bar a
/// photo's score must reach to count, and how often it shows in the libraries of people it holds for and of
/// everyone else.
@_spi(PoolCLI) public struct ProfileHead: Sendable {
    /// Names the head in logs: it changes whenever its weights, bars or rates change.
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
        /// How many captures of a day must show it for the day to count. More than one keeps single photos that pass
        /// the bar by chance from marking days: a library holds many photos a day.
        var photos: Int
        /// The higher bar at which one photo alone makes its day count; nil for a signal whose look-alikes reach
        /// even that bar too often, which always needs `photos` captures.
        var strong: Float?
        /// What is counted: the days that show it, or the weeks. Something kept at home is counted by days; an
        /// outing is counted by weeks, so a trip counts once or twice however many of its days show it.
        var unit: Unit
        /// The share of people it holds for, before any photo is read.
        var prior: Double
        /// The share of its units that show it in a holder's library and in anyone else's, as Beta distributions.
        var holder: Rate
        var other: Rate
    }

    enum Unit: String, Sendable, Hashable, Decodable {
        case day, week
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
        guard file.dimension > 0, file.weights.count == file.signals.count * (file.dimension + 1) * MemoryLayout<Float16>.size else {
            throw .unreadable("The profile head's weights do not match its signals.")
        }
        let values = file.weights.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { Float(raw.loadUnaligned(fromByteOffset: $0 * 2, as: Float16.self)) }
        }
        let sound = file.signals.allSatisfy { signal in
            signal.bar.isFinite && signal.photos >= 1 && signal.prior > 0 && signal.prior < 1 && (signal.strong.map { $0.isFinite && $0 >= signal.bar } ?? true)
                && [signal.holder, signal.other].allSatisfy { $0.a > 0 && $0.b > 0 && $0.a.isFinite && $0.b.isFinite }
        }
        guard sound, values.allSatisfy(\.isFinite), Set(file.signals.map(\.name)).count == file.signals.count else {
            throw .unreadable("The profile head's signals are not in a shape it can answer from.")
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
@_spi(PoolCLI) public enum ProfileHeadError: Error, Sendable, Hashable {
    /// Its file is missing, in a shape this build does not read, or made for another catalog.
    case unreadable(String)
}
