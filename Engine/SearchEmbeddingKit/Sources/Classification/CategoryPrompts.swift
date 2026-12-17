import Foundation

// MARK: - Concept

/// A zero-shot concept: a category (matching a head class, or "Other") with its
/// SigLIP text prompts. The score for a photo is the max cosine across the
/// prompts, so visual variants of one category stay together.
package struct Concept: Sendable {
    package let category: String
    package let prompts: [String]

    package init(category: String, prompts: [String]) {
        self.category = category
        self.prompts = prompts
    }
}

// MARK: - CategoryPrompts

/// Zero-shot concepts used as a second opinion next to the classifier head.
/// Prompts are written for the screenshot/app domain (not natural photos),
/// because SigLIP scores app screenshots poorly against photo-style phrasings.
/// Category names match the head's classes so the two votes compare directly;
/// "Other" is a generic competitor so a photo matching no real category does not
/// win a class by default.
package enum CategoryPrompts {
    /// Bump whenever the prompts below change so already-scored photos get
    /// re-scored with the new prompts on the next pass.
    package static let revision = 1

    package static let concepts: [Concept] = [
        Concept(category: "Music", prompts: [
            "a music streaming app like Spotify",
            "a now playing screen with playback controls and a progress bar",
            "a playlist or list of songs",
            "a music album or artist page with cover art",
        ]),
        Concept(category: "twitter_post", prompts: [
            "a screenshot of a tweet or a post on X",
            "a single social media post with text, likes and replies",
        ]),
        Concept(category: "short_video", prompts: [
            "a full-screen vertical video like TikTok, Reels or Shorts",
            "a short vertical video player with a caption and like and share buttons",
        ]),
        Concept(category: "Article", prompts: [
            "a web page article with paragraphs of text",
            "a news story or blog post",
        ]),
        Concept(category: "Food", prompts: [
            "a food delivery app",
            "a restaurant menu screen",
            "a food ordering screen with dishes and prices",
        ]),
        Concept(category: "Recipe", prompts: [
            "a cooking recipe with ingredients and steps",
            "a recipe page in a cooking app",
        ]),
        Concept(category: "Receipt", prompts: [
            "a purchase receipt or invoice",
            "an order confirmation screen with items and a total price",
        ]),
        Concept(category: "Location", prompts: [
            "a map with a location or route",
            "a place details screen with an address",
        ]),
        Concept(category: "Message", prompts: [
            "a text message conversation",
            "a chat thread with message bubbles",
        ]),
        Concept(category: "Event", prompts: [
            "a calendar event or schedule",
            "an event ticket or booking confirmation",
        ]),
        Concept(category: "Other", prompts: [
            "a phone home screen with app icons",
            "a settings or system configuration screen",
            "a generic app screen",
        ]),
    ]
}
