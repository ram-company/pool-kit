public import Foundation

public nonisolated struct ClaimedRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let owner: String
    public let attemptCount: Int
    public let contentSignature: String
    public let processingSignature: String
    public let leaseExpiresAt: Date
    /// An earlier claim of this row ended without a result: it failed, was
    /// released, or its lease expired.
    public let resumesPreviousAttempt: Bool

    public init(id: String,
                owner: String,
                attemptCount: Int,
                contentSignature: String,
                processingSignature: String,
                leaseExpiresAt: Date,
                resumesPreviousAttempt: Bool = false) {
        self.id = id
        self.owner = owner
        self.attemptCount = attemptCount
        self.contentSignature = contentSignature
        self.processingSignature = processingSignature
        self.leaseExpiresAt = leaseExpiresAt
        self.resumesPreviousAttempt = resumesPreviousAttempt
    }
}
