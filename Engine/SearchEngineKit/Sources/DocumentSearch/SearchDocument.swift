public import Foundation

// MARK: - SearchDocument

public struct SearchDocument: Equatable, Identifiable, Sendable {
    public let id: String
    public let sourceID: String?
    public let localIdentifier: String
    public let version: String
    public let title: String?
    public let photoTitle: String?
    public let category: String?
    public let description: String?
    public let interpretedDescription: String?
    public let people: [String]
    public let topics: [String]
    public let memoryType: String?
    public let emotionalWeight: String?
    public let intent: String?
    public let recurringPattern: String?
    public let importedAt: Date?
    public let completedAt: Date?

    public init(id: String,
                sourceID: String? = nil,
                localIdentifier: String,
                version: String,
                title: String? = nil,
                photoTitle: String? = nil,
                category: String? = nil,
                description: String? = nil,
                interpretedDescription: String? = nil,
                people: [String] = [],
                topics: [String] = [],
                memoryType: String? = nil,
                emotionalWeight: String? = nil,
                intent: String? = nil,
                recurringPattern: String? = nil,
                importedAt: Date? = nil,
                completedAt: Date? = nil) {
        self.id = id
        self.sourceID = sourceID
        self.localIdentifier = localIdentifier
        self.version = version
        self.title = title
        self.photoTitle = photoTitle
        self.category = category
        self.description = description
        self.interpretedDescription = interpretedDescription
        self.people = people
        self.topics = topics
        self.memoryType = memoryType
        self.emotionalWeight = emotionalWeight
        self.intent = intent
        self.recurringPattern = recurringPattern
        self.importedAt = importedAt
        self.completedAt = completedAt
    }
}
