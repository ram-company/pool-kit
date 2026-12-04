import Foundation

/// Shared state isolation for `Embedder`, `CoreMLEmbeddingEngine`, and
/// `InferenceScheduler`. They cooperate on models, buffer pools, and the ANE
/// slot while remaining separate types. Expensive work that must not overlap
/// uses its own synchronization because global actors are reentrant at `await`.
@globalActor
public actor EmbeddingActor {
    public static let shared = EmbeddingActor()
}
