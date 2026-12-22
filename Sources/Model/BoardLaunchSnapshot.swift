import Foundation
import MergeTetherRemote

/// A read-only preview of the last complete Mac board, separate from the live catalog and its actions.
struct BoardLaunchSnapshot: Codable, Equatable, Sendable {
    struct Account: Codable, Equatable, Sendable {
        let provider: CodeHost
        let host: String
        let username: String
        let userID: Int
        let sources: BoardSources

        var sourceAccount: BoardSourceAccount {
            .init(provider: provider, host: host, userID: userID, username: username)
        }

        func matches(_ current: BoardSourceAccount) -> Bool {
            sourceAccount == current
        }
    }

    struct Card: Codable, Equatable, Identifiable, Sendable {
        struct Action: Codable, Equatable, Sendable {
            let title: String
            let destination: RemoteCardCTA.Destination
        }

        struct Decision: Codable, Equatable, Sendable {
            let message: String
            let pending: Bool
            let action: String
        }

        struct Approval: Codable, Equatable, Sendable {
            let completed: Int
            let required: Int
            let satisfied: Bool?
            let approvedBy: [Todo.Author]
            let previousApprovers: [Todo.Author]

            init(_ progress: MergeRequestApprovalProgress) {
                completed = progress.completed
                required = progress.required
                satisfied = progress.requirementsSatisfied
                approvedBy = progress.approvedBy
                previousApprovers = progress.participants(reviewers: [])
                    .filter { $0.status == .previouslyApproved }.map(\.author)
            }

            var progress: MergeRequestApprovalProgress? {
                var result = MergeRequestApprovalProgress(completed: completed, required: required, approvedBy: approvedBy)
                result?.requirementsSatisfied = satisfied
                for person in previousApprovers {
                    result?.reviewHistory.activities[person.id] = .init(author: person, previouslyApproved: true)
                }
                return result
            }
        }

        let requestID: ChangeRequestID
        let url: URL
        let title: String
        let text: RemoteCardText
        var id: URL { url }
        var approval: Approval?
        var reviewers: [Todo.Author]?
        var viewer: String?
        var isOwn = false
        var issues: [RemoteMRIssue] = []
        var dependencies: RemoteMRDependencies?
        var attention: String?
        var primaryAction: Action?
        var decision: Decision?
        var pinned = false
        var isNew = false
        var needsAttention = false
        var group: MRBoardActivity.Group = .regular
        var showsAutomationSection = false
        var boardAutomationEnabled = false
        var automationEnabled: Bool?
        var promotedReview = false
        var hidden = false

        init(requestID: ChangeRequestID, url: URL, title: String, text: RemoteCardText) {
            self.requestID = requestID
            self.url = url
            self.title = title
            // Save the step and its counts, but keep the extra comment excerpts on the live board.
            var preview = text
            if let steps = text.stepStyle?.stepDetails {
                preview.stepStyle?.stepDetails = steps.map { step in
                    guard let step, !step.comments.isEmpty else { return step }
                    return .init(title: step.title, explanation: step.explanation, facts: step.facts, showsDiscussions: true)
                }
            }
            self.text = preview
        }

        func matches(_ filter: RemoteBoardLaneFilter) -> Bool {
            filter.matches(needsAttention: needsAttention, isNew: isNew, isPinned: pinned, isInactive: group.isInLowerSection)
        }
    }

    struct Lane: Codable, Equatable, Sendable {
        let filters: Filters
        let hiddenExpanded: Bool
        let cards: [Card]
        let hidden: [Card]
    }

    struct Filters: Codable, Equatable, Sendable {
        let attention: Bool
        let new: Bool
        let pinned: Bool
        let regular: Bool
        let lower: Bool

        init(_ selection: RemoteBoardLaneFilter) {
            attention = selection.cards.contains(.needsAttention)
            new = selection.cards.contains(.new)
            pinned = selection.cards.contains(.pinned)
            regular = selection.sections.contains(.regular)
            lower = selection.sections.contains(.inactive)
        }

        var selection: RemoteBoardLaneFilter {
            var value = RemoteBoardLaneFilter()
            if attention { value.cards.insert(.needsAttention) }
            if new { value.cards.insert(.new) }
            if pinned { value.cards.insert(.pinned) }
            if regular { value.sections.insert(.regular) }
            if lower { value.sections.insert(.inactive) }
            return value
        }
    }

    let accounts: [Account]
    let filter: CodeHost?
    let locale: String
    let reviewingSelected: Bool
    let own: Lane
    let reviewing: Lane
}

actor BoardLaunchSnapshotStore {
    static let shared = BoardLaunchSnapshotStore(directory: InstallationStorage.current.root
        .appending(path: "Board Preview", directoryHint: .isDirectory))
    private static let maximumFileSize = 48 * 1024 * 1024
    private let directory: URL
    private var file: URL { directory.appending(path: "board-v2.plist") }
    private var legacyFile: URL { directory.appending(path: "board-v1.plist") }

    init(directory: URL) { self.directory = directory }

    func load() -> BoardLaunchSnapshot? {
        try? FileManager.default.removeItem(at: legacyFile)
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= Self.maximumFileSize, let bytes = try? Data(contentsOf: file, options: .mappedIfSafe)
        else { return nil }
        return try? PropertyListDecoder().decode(BoardLaunchSnapshot.self, from: bytes)
    }

    func save(_ snapshot: BoardLaunchSnapshot) throws {
        try Task.checkCancellation()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(snapshot)
        guard bytes.count <= Self.maximumFileSize else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Task.checkCancellation()
        try bytes.write(to: file, options: .atomic)
        try? FileManager.default.removeItem(at: legacyFile)
    }
}
