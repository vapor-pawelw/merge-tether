import Foundation

/// The revision binds the editor to the account and request even when its text is empty.
/// The activity ID identifies only the work covered by a restart confirmation.
public struct MRAgentContextSnapshot: Equatable, Sendable, Codable {
    public static let maximumBytes = 16_384

    public let text: String
    public let revision: UUID?
    public let activityID: String?

    public init(text: String, revision: UUID?, activityID: String?) {
        self.text = text
        self.revision = revision
        self.activityID = activityID
    }
}

public enum MRAgentContextDecision: String, Codable, Sendable {
    case apply, saveOnly, restart
}

public enum MRAgentContextResult: Equatable, Sendable {
    case saved, changed, failed, restartFailed
}
