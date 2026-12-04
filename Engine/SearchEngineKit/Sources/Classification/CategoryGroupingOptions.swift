import Foundation

// MARK: - CategoryGroupingOptions

/// Conservative gates deciding which classifier labels are trustworthy enough to
/// surface as an automatic album. Defaults favor precision: a few clean albums
/// beat many noisy ones for the first impression.
public struct CategoryGroupingOptions: Sendable {

    public static let `default` = CategoryGroupingOptions(
        minimumConfidence: 0.5,
        minimumMargin: 0.15,
        excludedCategories: ["Other"],
        minimumAlbumSize: 5,
        agreementMinimumConfidence: 0.3,
    )

    /// Minimum top-1 softmax probability for a photo to join its category album.
    public var minimumConfidence: Float

    /// Minimum top-1 minus top-2 probability - drops ambiguous photos that sit
    /// between two classes even when the top probability looks high.
    public var minimumMargin: Float

    /// Categories never surfaced as albums. "Other" is the catch-all residual;
    /// it is handled later by emergent clustering, not as a named album.
    public var excludedCategories: Set<String>

    /// Minimum member photos before a category becomes an album.
    public var minimumAlbumSize: Int

    /// For the recall path: a photo below the confidence gate is still pulled in
    /// when the head and the SigLIP zero-shot vote agree on the category, as
    /// long as head confidence clears this lower floor (guards against a near-
    /// random head label coinciding with a noisy zero-shot vote).
    public var agreementMinimumConfidence: Float

    public init(minimumConfidence: Float,
                minimumMargin: Float,
                excludedCategories: Set<String>,
                minimumAlbumSize: Int,
                agreementMinimumConfidence: Float) {
        self.minimumConfidence = minimumConfidence
        self.minimumMargin = minimumMargin
        self.excludedCategories = excludedCategories
        self.minimumAlbumSize = minimumAlbumSize
        self.agreementMinimumConfidence = agreementMinimumConfidence
    }
}
