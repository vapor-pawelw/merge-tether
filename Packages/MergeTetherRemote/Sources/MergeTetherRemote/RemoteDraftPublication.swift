import Foundation

/// Mac-issued choices for this conversation and writer state. Each token identifies one exact draft version.
public struct RemoteDraftPublication: Codable, Equatable, Sendable {
    public static let actionID = "publishSelection"
    public static let confirmationArgument = "confirm-draft-publication"
    // Leave room for escaped quotes and the rest of the encrypted message envelope.
    private static let maximumSelection = RemoteCipher.maximumPayloadBytes / 80

    public struct Draft: Codable, Equatable, Sendable {
        public let id: Int
        public let token: String
        public let selectedByDefault: Bool

        public init(id: Int, token: String, selectedByDefault: Bool) {
            self.id = id; self.token = token; self.selectedByDefault = selectedByDefault
        }
    }

    public let drafts: [Draft]

    public init(drafts: [Draft]) { self.drafts = drafts }

    public func argument(selecting tokens: Set<String>) -> String? {
        let ordered = drafts.map(\.token).filter(tokens.contains)
        guard ordered.count == tokens.count, Self.valid(ordered),
              let data = try? JSONEncoder().encode(ordered) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func selectedIDs(argument: String?) -> [Int]? {
        guard let argument, argument.utf8.count <= Self.maximumSelection * 67 + 2,
              let tokens = try? JSONDecoder().decode([String].self, from: Data(argument.utf8)),
              Self.valid(tokens) else { return nil }
        let selected = Set(tokens)
        let ids = drafts.filter { selected.contains($0.token) }.map(\.id)
        return ids.count == selected.count ? ids : nil
    }

    private static func valid(_ tokens: [String]) -> Bool {
        !tokens.isEmpty && tokens.count <= maximumSelection && Set(tokens).count == tokens.count
            && tokens.allSatisfy { $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    }
}
