public import CoreGraphics

/// One thing of the app's own to hold against the person's photos: a product, a place, an article, an option of
/// a quiz. The app brings it as a short text or as a picture.
public struct FitItem: Sendable, Identifiable {
    /// The app's own id for it, which comes back with its fit.
    public let id: String
    public let content: Content

    public enum Content: Sendable {
        /// A few words naming the thing, as a person would search for it: "hiking boots", "espresso machine".
        case text(String)
        /// A picture of the thing.
        case image(CGImage)
    }

    public init(id: String, text: String) {
        self.id = id
        content = .text(text)
    }

    public init(id: String, image: CGImage) {
        self.id = id
        content = .image(image)
    }
}

/// How well an item fits the person, as a word.
@frozen public enum FitLevel: String, Sendable, Hashable, Codable, CaseIterable {
    /// The person's photos show nothing like it: a fit of 0.25 or less.
    case unlikely
    /// The photos do not say either way.
    case unsure
    /// The person's photos show it or things like it on many days: a fit of 0.75 or more.
    case likely

    public init(fit: Double) {
        self = fit >= 0.75 ? .likely : fit <= 0.25 ? .unlikely : .unsure
    }
}
