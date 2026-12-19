import Foundation

/// Only counts, state and an opaque revision travel in background board snapshots.
public struct RemoteBusinessDecisions: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case compare, review, saved, waiting, checking, paused, history }
    public let revision: String
    public let state: State
    public let pending: Int
    public let total: Int

    public init(revision: String, state: State, pending: Int, total: Int) {
        self.revision = revision
        self.state = state
        self.pending = pending
        self.total = total
    }
}

public extension RemoteCard {
    var businessDecisionAction: RemoteAction? {
        guard let summary = businessDecisions, id.hasPrefix("mr:"), summary.total > 0 else { return nil }
        return .init(id: RemoteActionKind.editBusinessDecision.rawValue, kind: .editBusinessDecision, token: summary.revision)
    }
}

/// A sheet can stay open through a refresh, but never move to another account, service or MR.
public struct RemoteBusinessDecisionTarget: Codable, Equatable, Identifiable, Sendable {
    public let hostSession: UUID
    public let account: String
    public let cardID: String
    public let url: URL
    public var id: String { cardID }

    public init?(board: RemoteBoard, card: RemoteCard) {
        guard let url = card.url else { return nil }
        hostSession = board.hostSession
        account = board.account
        cardID = card.id
        self.url = url
        guard self.card(in: board) != nil else { return nil }
    }

    public func card(in board: RemoteBoard) -> RemoteCard? {
        guard !board.partial, hostSession == board.hostSession, account == board.account else { return nil }
        return board.cards.first { $0.id == cardID && $0.url == url && $0.businessDecisionAction != nil }
    }
}

public struct RemoteBusinessDecisionRequest: Codable, Equatable, Sendable {
    public let target: RemoteBusinessDecisionTarget
    public let offset: Int
    /// Read the result of an already accepted comparison. A read never starts an agent.
    public let comparisonID: UUID?

    public init(target: RemoteBusinessDecisionTarget, offset: Int = 0, comparisonID: UUID? = nil) {
        self.target = target
        self.offset = offset
        self.comparisonID = comparisonID
    }
}

/// The shared editor model is encoded only for an explicit, authenticated read.
public struct RemoteBusinessDecisionPage: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case current, comparing, busy, changed, noOptions, failed }
    public static let maximumBytes = 2 * 1_024 * 1_024
    public static let pageBytes = 48 * 1_024
    public let request: RemoteBusinessDecisionRequest
    public let status: Status
    public let data: Data?
    public let totalBytes: Int
    public let digest: String?

    public init(request: RemoteBusinessDecisionRequest, status: Status) {
        self.request = request
        self.status = status
        data = nil
        totalBytes = 0
        digest = nil
    }

    public init?(request: RemoteBusinessDecisionRequest, contents: Data) {
        guard contents.count <= Self.maximumBytes, contents.indices.contains(request.offset),
              request.offset.isMultiple(of: Self.pageBytes), let hash = try? RemoteDigest.token(contents) else { return nil }
        self.request = request
        status = .current
        data = contents.subdata(in: request.offset..<min(request.offset + Self.pageBytes, contents.count))
        totalBytes = contents.count
        digest = hash
    }

    public func appending(to contents: inout Data, expectedDigest: String?) -> Bool {
        guard status == .current, request.offset == contents.count, let digest,
              (contents.isEmpty || digest == expectedDigest), totalBytes <= Self.maximumBytes,
              totalBytes > contents.count, let data, data.count == min(Self.pageBytes, totalBytes - contents.count)
        else { return false }
        contents.append(data)
        return contents.count < totalBytes || (try? RemoteDigest.token(contents)) == digest
    }
}

/// The Mac derives the actual option and its consequences from the exact stored question.
public struct RemoteBusinessDecisionChange: Codable, Equatable, Sendable {
    public enum Operation: Codable, Equatable, Sendable {
        case save(option: Int?, detail: String?, activityID: String?, restart: Bool)
        case remove, retry, compare
    }

    public let recordID: UUID
    public let operation: Operation

    public init(recordID: UUID, operation: Operation) {
        self.recordID = recordID
        self.operation = operation
    }

    private var valid: Bool {
        guard case .save(let option, let detail, let activity, let restart) = operation else { return true }
        if let option, !(0..<4).contains(option) { return false }
        if let detail, detail.count > 2_000 || detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if let activity, activity.isEmpty || activity.utf8.count > 512 { return false }
        return (option != nil || detail != nil) && (!restart || activity != nil)
    }

    private static let maximumArgumentBytes = 32_768
    public var argument: String? {
        guard valid, let data = try? JSONEncoder().encode(self), data.count <= Self.maximumArgumentBytes else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public init?(argument: String?) {
        guard let argument, argument.utf8.count <= Self.maximumArgumentBytes,
              let value = try? JSONDecoder().decode(Self.self, from: Data(argument.utf8)), value.valid else { return nil }
        self = value
    }
}
