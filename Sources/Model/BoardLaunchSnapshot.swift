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
            let title: LocalizedStringResource
            let destination: RemoteCardCTA.Destination
        }

        struct Decision: Codable, Equatable, Sendable {
            let message: String
            let pending: Bool
            let action: LocalizedStringResource
        }

        struct Approval: Codable, Equatable, Sendable {
            let completed: Int
            let required: Int
            let satisfied: Bool?
            let approvedBy: [Todo.Author]
            let history: MergeRequestReviewHistory
            let dates: [Int: Date]

            init(_ progress: MergeRequestApprovalProgress) {
                completed = progress.completed
                required = progress.required
                satisfied = progress.requirementsSatisfied
                approvedBy = progress.approvedBy
                history = progress.reviewHistory
                dates = progress.approvalDates
            }

            var progress: MergeRequestApprovalProgress? {
                var result = MergeRequestApprovalProgress(completed: completed, required: required, approvedBy: approvedBy)
                result?.requirementsSatisfied = satisfied
                result?.reviewHistory = history
                result?.approvalDates = dates
                return result
            }
        }

        let requestID: ChangeRequestID
        let url: URL
        let title: String
        let author: Todo.Author?
        let assignees: [Todo.Author]
        var isDraft = false
        var finished: MergeRequestFinishedState?
        var status: MRCardPresentation.BoardStatus?
        var mergeStage: MRCardPresentation.MergeStage?
        var review: MRCardPresentation.ReviewSummary?
        var approvalNotice: MRCardPresentation.ReviewSummary?
        var timeline: MRCardPresentation.StepChain?
        var nextStep: MRCardMessage?
        var nextStepExplainsStatus = false
        var pendingDrafts: MRPendingDraftsSummary?
        var chips: [MRCardPresentation.Chip] = []
        var holds: [MREffectivePolicyPresentation.Clause] = []
        var retryMessages: [MRCardMessage] = []
        var confirmationFailure: LocalizedStringResource?
        var intakeNotice: IncomingReviewFilterNotice?
        var waitsForClaim = false
        var draftsInPreparation = false
        var reviewApprovedByViewer = false
        var suggestsApprovalRemoval = false
        var approvedWithOpenFindings = false
        var automaticApprovalOff = false
        var hasAgentContext = false
        var id: URL { url }
        var approval: Approval?
        var reviewers: [Todo.Author]?
        var viewer: String?
        var isOwn = false
        var issues: [RemoteMRIssue] = []
        var dependencies: RemoteMRDependencies?
        var attention: MRCardMessage?
        var primaryAction: Action?
        var decision: Decision?
        var pinned = false
        var isNew = false
        var needsAttention = false
        var group: MRBoardActivity.Group = .regular
        var showsAutomationSection = false
        var boardAutomationEnabled = false
        var automationEnabled: Bool?
        var overridesAutomation = false
        var promotedReview = false
        var hidden = false

        init(requestID: ChangeRequestID, url: URL, title: String, author: Todo.Author? = nil, assignees: [Todo.Author] = []) {
            self.requestID = requestID
            self.url = url
            self.title = title
            self.author = author
            self.assignees = assignees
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
    let reviewingSelected: Bool
    let own: Lane
    let reviewing: Lane
}

actor BoardLaunchSnapshotStore {
    static let shared = BoardLaunchSnapshotStore(directory: InstallationStorage.current.root
        .appending(path: "Board Preview", directoryHint: .isDirectory))
    private static let maximumFileSize = 48 * 1024 * 1024
    private let directory: URL
    private var file: URL { directory.appending(path: "board-v3.plist") }

    init(directory: URL) { self.directory = directory }

    func load() -> BoardLaunchSnapshot? {
        discardLegacyPreviews()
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
        discardLegacyPreviews()
    }

    private func discardLegacyPreviews() {
        for name in ["board-v1.plist", "board-v2.plist"] {
            let old = directory.appending(path: name)
            if (try? old.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                try? FileManager.default.removeItem(at: old)
            }
        }
    }
}
