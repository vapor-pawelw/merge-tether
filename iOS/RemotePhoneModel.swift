import Foundation
import Observation
import MergeTetherRemote

@MainActor protocol RemotePhoneTransport: AnyObject {
    var onMessage: (@MainActor (RemoteMessage) async -> Void)? { get set }
    var onStatus: (@MainActor (Bool, Bool) -> Void)? { get set }
    func start()
    func stop()
    func send(_ message: RemoteMessage) async throws
}
extension RemoteConnection: RemotePhoneTransport {}

enum RemotePhoneConnectionStatus { case unpaired, connecting, connected, offline, failed }

/// Prepare the visible lane's headings and animation inputs without copying its cards.
struct RemoteLaneRows {
    enum Heading { case manual, inactive, drafts }
    struct Position: Identifiable, Equatable {
        let index: Int
        let id: RemoteCard.ID
        let heading: Heading?
        let dependencies: RemoteMRDependencies?
    }

    private(set) var positions: [Position] = []
    private(set) var inactiveCount = 0
    private(set) var hasAutomation = false
    private(set) var hasPromotedReview = false

    init(cards: [RemoteCard], groupsDrafts: Bool = false) {
        positions.reserveCapacity(cards.count)
        var inManualSection = false
        var addedDraftsHeading = false
        for index in cards.indices {
            let heading: Heading?
            if groupsDrafts {
                let draft = cards[index].boardTraits?.isInactive ?? (cards[index].presentation?.isDraft == true)
                heading = draft && !addedDraftsHeading ? .drafts : nil
                if draft { addedDraftsHeading = true }
            } else {
                let automation = cards[index].orderGroup?.automationEnabled
                // Older Macs only supplied the order group. New reviews can be promoted even when paused.
                let inactive = cards[index].boardTraits?.isInactive ?? (automation == false)
                let manual = automation != nil && !inactive
                if inactive {
                    heading = inactiveCount == 0 ? .inactive : nil
                    inactiveCount += 1
                } else {
                    heading = manual && !inManualSection ? .manual : nil
                }
                if automation == true { hasAutomation = true }
                if automation == false && !inactive { hasPromotedReview = true }
                inManualSection = manual
            }
            positions.append(.init(index: index, id: cards[index].id, heading: heading,
                dependencies: cards[index].dependencies))
        }
    }
}

/// The section menu and the scroll view must agree even while a card changes or its details are loading.
struct RemoteCardSections {
    let drafts: [RemoteDraft]
    let details: RemoteMRDetails?
    let manualReplyURL: URL?
    let recoveryActions: [RemoteAction]
    let actions: [RemoteAction]

    var hasActions: Bool { details?.followUpRecovery != nil || !actions.isEmpty || manualReplyURL != nil }

    init(card: RemoteCard, actionCard: RemoteCard?, details: RemoteMRDetails?) {
        drafts = (actionCard ?? card).drafts
        self.details = card.id.hasPrefix("mr:") ? details : nil
        manualReplyURL = card.manualReplyURL
        let available = actionCard?.actions ?? []
        let recovery = self.details?.followUpRecovery?.orderedActions(in: available) ?? []
        recoveryActions = recovery
        // Draft, header and recovery controls already have their own placement.
        actions = available.filter {
            $0.kind != .deleteDraft && $0.kind != .ignoreReviewFinding && $0.kind != .publishDraft && $0.kind != .setCommentOrigin
                && !$0.kind.isPersonalApproval && $0.kind != .editReviewers && $0.kind != .editCard && !$0.isAuthorFeedbackVerification
                && $0.id != RemoteDraftPublication.actionID && !recovery.contains($0)
        }
    }
}

/// The people sheet outlives its originating row. Only the same request and
/// editing permission on the same Mac session may receive the selection.
struct RemoteApprovalTarget: Identifiable {
    var id: RemoteCard.ID { original.id }
    let reviewerAction: RemoteAction?
    private let original: RemoteCard
    private let account: String
    private let session: UUID

    init?(card: RemoteCard, board: RemoteBoard?) {
        guard let board else { return nil }
        reviewerAction = card.actions.first(where: { $0.kind == .editReviewers })
        original = card
        account = board.account
        session = board.hostSession
    }

    func current(in board: RemoteBoard?) -> RemoteCard? {
        guard let board, board.account == account, board.hostSession == session else { return nil }
        return board.card(id: id) { card in
            guard card.hasSameActionContext(as: original) else { return false }
            guard let reviewerAction else { return true }
            return !board.partial && card.actions.contains(reviewerAction)
        }
    }
}

/// The request button and its draft rows share one eligibility check per snapshot.
struct RemoteDraftRegenerationTargets {
    private let projectID: Int
    private let iid: Int
    private let ids: Set<Int>

    var mergeRequest: DraftRegenerationScope { .mergeRequest(projectID: projectID, iid: iid) }
    var count: Int { ids.count }

    func draft(_ id: Int) -> DraftRegenerationScope? {
        ids.contains(id) ? .draft(projectID: projectID, iid: iid, draftID: id) : nil
    }

    init?(card: RemoteCard) {
        let localID = card.localID
        let parts = localID.split(separator: ":")
        guard card.head != nil, parts.count == 3, parts[0] == "mr",
              let projectID = Int(parts[1]), projectID > 0, let iid = Int(parts[2]), iid > 0,
              localID == "mr:\(projectID):\(iid)" else { return nil }
        var seen = Set<Int>(), eligible = Set<Int>()
        for draft in card.drafts where draft.id > 0 {
            // A duplicate is ambiguous even if only one copy has text.
            if !seen.insert(draft.id).inserted {
                eligible.remove(draft.id)
            } else if !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                eligible.insert(draft.id)
            }
        }
        guard !eligible.isEmpty else { return nil }
        self.projectID = projectID
        self.iid = iid
        ids = eligible
    }
}

@MainActor @Observable final class RemotePhoneModel {
    let relayConfiguration: RemoteRelayConfiguration
    private(set) var relayMismatch = false
    var state = RemotePhoneState()
    var serviceFilter: CodeHost? { state.board?.serviceFilter }

    func selectService(_ provider: CodeHost?) async {
        guard state.pending == nil, !state.isRecoveringCommand,
              let services = state.board?.connectedServices, services.count > 1,
              provider.map(services.contains) != false, provider != serviceFilter else { return }
        await requestBoard(force: true, fromGitLab: false, filter: provider)
    }
    private(set) var avatarThumbnails: [URL: Data] = [:]
    private var avatarSnapshotChallenge: UUID?
    // Keep the Mac's delivery order for cache hints and reuse the same membership check across batches.
    @ObservationIgnored private var boardAvatars: (ordered: [URL], urls: Set<URL>) = ([], [])
    private var detailAvatarURLs: Set<URL> = []
    let detailState = RemoteDetailState()
    private(set) var supportsDetails = false
    private(set) var supportsDetailContext = false
    private(set) var supportsDetailPreviews = false
    private var supportsCachedDetails = false
    private(set) var supportsOriginUpdates = false
    private(set) var supportsDraftRegeneration = false
    /// Draft regeneration accepts only structured style presets from the phone.
    private(set) var supportsDraftRegenerationStyles = false
    private(set) var supportsReviewerBatches = false
    private(set) var supportsBusinessDecisions = false
    @ObservationIgnored private var decisionReads: [UUID: AsyncStream<RemoteBusinessDecisionPage>.Continuation] = [:]
    private(set) var supportsAgentContext = false
    @ObservationIgnored private var agentContextReads: [UUID: AsyncStream<MRAgentContextSnapshot>.Continuation] = [:]
    var boardOrderMoveRejected = false
    private(set) var draftRegenerationLoadFailed = false
    private var draftRegenerationPreviewBatchID: UUID?
    private var draftRegenerationPreviewToken: String?
    private var failedDraftRegenerationPreview: RemoteDraftRegenerationPageRequest?
    private var draftRegenerationPreview: [DraftRegenerationProposal] = []
    @ObservationIgnored private var draftRegenerationRead: DraftRegenerationRead?
    @ObservationIgnored private var draftRegenerationReadTimeout: Task<Void, Never>?
    @ObservationIgnored private var draftRegenerationPoll: Task<Void, Never>?

    private final class DraftRegenerationRead {
        var request: RemoteDraftRegenerationPageRequest
        var challenge = UUID()
        var bytes = Data()
        var expectedBytes: Int?

        init(request: RemoteDraftRegenerationPageRequest) { self.request = request }
    }
    private(set) var isSynchronizingDetails = false
    private(set) var isManuallyRefreshingContent = false
    private var viewedCardID: String?
    private var pendingReviewSeenScope: (session: UUID, account: String)?
    private var issueRefreshCardID: String?
    private var pendingActionPresentation: (id: UUID, card: RemoteCard)?
    private struct CommentOriginContext {
        let card: RemoteCard
        let action: RemoteAction
        let hostSession: UUID
        let account: String

        func belongs(to board: RemoteBoard) -> Bool {
            hostSession == board.hostSession && account == board.account
        }

        func matches(_ other: RemoteCard) -> Bool {
            card.id == other.id && card.url == other.url && card.head == other.head
        }
    }
    private struct CommentOriginEdit {
        let request: RemoteCommentOriginRequest
        let context: CommentOriginContext
    }
    private var viewedCommentOriginContext: CommentOriginContext?
    private var queuedCommentOrigins: [CommentOriginEdit] = []
    private var activeCommentOrigin: CommentOriginEdit?
    private var commentOriginError: (edit: CommentOriginEdit, status: RemoteCommandResult.Status)?

    private var acceptedCardChange: (command: RemoteCommand, choice: RemoteCardChange)?
    var pendingActionCard: RemoteCard? {
        guard let pending = state.pending, pendingActionPresentation?.id == pending.id,
              state.board?.account == pending.account, state.board?.hostSession == pending.hostSession else { return nil }
        return pendingActionPresentation?.card
    }
    func displayedCardChange(for card: RemoteCard) -> RemoteCardChange? {
        guard let edit = acceptedCardChange, edit.command.cardID == card.id,
              state.board?.account == edit.command.account, state.board?.hostSession == edit.command.hostSession else { return nil }
        return edit.choice
    }
    private var needsDetailReload = false
    private var needsLiveDetailReload = false
    private var detailRecoveryAttempts = 0
    @ObservationIgnored private var contentRefresh: Task<Void, Never>?
    var paired = false
    var error = false
    private(set) var pairingRevision = UUID()
    var pairingCandidate: RemotePairing?
    private var pairing: RemotePairing?
    private var connection: (any RemotePhoneTransport)?
    private let savePairing: (RemotePairing) throws -> Void
    private let saveRecovery: (RemoteCommandRecovery) throws -> Void
    private let removeRecovery: () throws -> Void
    private var recovery: RemoteCommandRecovery?
    private static let restoredCommandWindow: TimeInterval = 45
    private var restoredCommand: (id: UUID, deadline: Date)?
    var restoredActionResult: RemoteCommandResult? {
        guard let result = state.result, restoredCommand?.id == result.id else { return nil }
        return result
    }
    var foregroundActionResult: RemoteCommandResult? {
        guard let result = state.result, restoredCommand?.id != result.id else { return nil }
        return result
    }
    var isInboxReadResult: Bool {
        guard let result = state.result, recovery?.command.id == result.id else { return false }
        return recovery?.command.isInboxRead == true
    }
    var isMergeSubmissionResult: Bool {
        guard let result = state.result, recovery?.command.id == result.id else { return false }
        return recovery?.command.isMergeSubmission == true
    }
    var agentContextRestartFailed: Bool {
        guard let result = state.result, recovery?.command.id == result.id else { return false }
        return recovery?.command.isAgentContextChange == true && result.status == .partial
    }
    private var recoveryUnavailable = false
    private var shouldRecoverCommand = false
    private var receiptChallenge: UUID?
    private var receiptRevision: UUID?
    private let makeConnection: (RemotePairing) throws -> any RemotePhoneTransport
    private var connectionRevision = UUID()
    private struct ApprovalConfirmation {
        let id: UUID
        let card: RemoteCard
        let action: RemoteAction
        let hostSession: UUID
        let account: String
        let connectionRevision: UUID
        let state: RemotePhoneState
        let expiresAt: Date
    }
    private var approvalConfirmation: ApprovalConfirmation?
    private(set) var expiredApprovalCardID: String?
    private var lastPersonalApproval: (id: UUID, kind: RemoteActionKind)?
    @ObservationIgnored private var reviewerSearch: (request: RemoteReviewerSearch, read: AsyncStream<RemoteReviewerResults>.Continuation)?
    @ObservationIgnored private var reviewerAvatars: (request: RemoteReviewerSearch, urls: Set<URL>)?

    var completedPersonalApproval: RemoteActionKind? {
        guard let result = state.result else { return nil }
        guard result.status == .completed, let lastPersonalApproval, lastPersonalApproval.id == result.id else {
            return nil
        }
        return lastPersonalApproval.kind
    }

    var showsAutomaticApprovalOffResult: Bool { completedPersonalApproval == .removeApproval }
    private var connectingUntil = Date.distantPast
    private var connectionFailed = false
    private let now: () -> Date
    init(
        relayConfiguration: RemoteRelayConfiguration = .bundled(),
        loadPairing: () throws -> RemotePairing? = { try RemotePairingStore(service: "com.vaporpw.MergeTether.iOS.remote").load() },
        savePairing: @escaping (RemotePairing) throws -> Void = { try RemotePairingStore(service: "com.vaporpw.MergeTether.iOS.remote").save($0) },
        loadRecovery: () throws -> RemoteCommandRecovery? = { try RemoteCommandRecoveryStore(service: "com.vaporpw.MergeTether.iOS.remote").load() },
        saveRecovery: @escaping (RemoteCommandRecovery) throws -> Void = { try RemoteCommandRecoveryStore(service: "com.vaporpw.MergeTether.iOS.remote").save($0) },
        removeRecovery: @escaping () throws -> Void = { try RemoteCommandRecoveryStore(service: "com.vaporpw.MergeTether.iOS.remote").remove() },
        makeConnection: @escaping (RemotePairing) throws -> any RemotePhoneTransport = { try RemoteConnection(pairing: $0, role: .phone) },
        now: @escaping () -> Date = Date.init
    ) {
        self.relayConfiguration = relayConfiguration
        self.savePairing = savePairing; self.makeConnection = makeConnection; self.now = now
        self.saveRecovery = saveRecovery; self.removeRecovery = removeRecovery
        guard relayConfiguration.status == .configured else { bindResultAcknowledgement(); return }
        do {
            let loaded = try loadPairing()
            guard loaded == nil || loaded?.role == .phone else { throw RemoteProtocolError.invalid }
            if let loaded, !relayConfiguration.accepts(origin: loaded.origin) {
                relayMismatch = true; bindResultAcknowledgement(); return
            }
            pairing = loaded; paired = loaded != nil
            if let loaded, let previous = try loadRecovery(), previous.pairingSession == loaded.sessionID {
                recovery = previous; shouldRecoverCommand = true
                restoredCommand = (previous.command.id, now().addingTimeInterval(Self.restoredCommandWindow))
                state.beginCommandRecovery()
            }
        } catch { self.error = true; recoveryUnavailable = true }
        bindResultAcknowledgement()
    }
    func offerPairing(_ raw: String) {
        do {
            guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw RemoteProtocolError.invalid }
            let candidate = try RemotePairing(url: url, now: now())
            guard relayConfiguration.accepts(origin: candidate.origin) else {
                pairingCandidate = nil; relayMismatch = true; error = true; return
            }
            pairingCandidate = candidate; relayMismatch = false; error = false
        } catch { pairingCandidate = nil; self.error = true }
    }
    @discardableResult func acceptPairing() -> Bool {
        guard let pairing = pairingCandidate, pairing.role == .phone, pairing.invitationIsValid(now: now()),
              relayConfiguration.accepts(origin: pairing.origin) else {
            error = true; return false
        }
        do { try savePairing(pairing) } catch { self.error = true; return false }
        disconnect(); detailState.reset(); resetDraftRegenerationConnection()
        self.pairing = pairing; state = RemotePhoneState(); paired = true; error = false
        boardAvatars = ([], [])
        avatarThumbnails.removeAll()
        recovery = nil; restoredCommand = nil; shouldRecoverCommand = false; recoveryUnavailable = false; relayMismatch = false
        bindResultAcknowledgement()
        pairingCandidate = nil; pairingRevision = UUID(); connect()
        // Trust was saved even if the transport cannot start yet.
        return true
    }
    func connectionStatus(now: Date = Date()) -> RemotePhoneConnectionStatus {
        guard paired else { return .unpaired }
        if connectionFailed { return .failed }
        if state.isConnected(now: now) { return .connected }
        if now < connectingUntil { return .connecting }
        return .offline
    }
    /// The earliest instant after `now` at which time alone can change `connectionStatus` or the state's time-derived values.
    func nextConnectionChange(after now: Date) -> Date? {
        [state.nextTimeChange(after: now), connectingUntil > now ? connectingUntil : nil].compactMap { $0 }.min()
    }
    /// An independent board refresh can extend the connection past the current detail read's deadline.
    func nextDetailChange(after now: Date) -> Date? {
        [nextConnectionChange(after: now), detailState.nextTimeChange(after: now)].compactMap { $0 }.min()
    }
    /// Connecting, or connected while a snapshot is still awaited.
    func isLoadingBoard(now: Date = Date()) -> Bool {
        let status = connectionStatus(now: now)
        return status == .connecting || (status == .connected && (state.isRefreshing(now: now) || state.board?.refreshing == true))
    }
    func reconnect() {
        guard paired, connectionStatus(now: now()) != .connecting else { return }
        disconnect(); connect()
    }
    /// App visibility, independent of SwiftUI so the policy can be tested on the host.
    enum ScenePresence { case active, inactive, background }

    /// `.inactive` also covers Control Center, Notification Center, system alerts and the app switcher.
    /// Keep the connection (and any command in flight) until the app really moves to the background.
    func sceneChanged(_ presence: ScenePresence) {
        switch presence {
        case .active: connect()
        case .background: disconnect()
        case .inactive: break
        }
    }

    func refreshWhileActive(sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async {
        let interval = Duration.seconds(25)
        do {
            while !Task.isCancelled {
                // A manual refresh or a reconnect may have renewed the board while the timer was asleep.
                let date = now()
                let next = state.nextRefreshDate
                if next > date {
                    try await sleep(min(interval, .seconds(next.timeIntervalSince(date))))
                } else {
                    // The transport requests the initial board when ready.
                    if connection != nil, connectionStatus(now: date) != .connecting { await refresh() }
                    try await sleep(interval)
                }
            }
        } catch { return }
    }

    func connect() {
        guard connection == nil, let pairing, relayConfiguration.accepts(origin: pairing.origin) else { return }
        connectingUntil = now().addingTimeInterval(45); connectionFailed = false; error = false
        do {
            let connection = try makeConnection(pairing)
            connection.onStatus = { [weak self, weak connection] connected, fatal in
                guard let self, let connection, self.connection === connection else { return }
                if !connected {
                    self.avatarSnapshotChallenge = nil
                    self.acceptedCardChange = nil
                    self.queuedCommentOrigins.removeAll()
                    self.viewedCommentOriginContext = nil
                    self.commentOriginError = nil
                    self.connectionRevision = UUID(); self.cancelApproval(); self.state.disconnected()
                    self.detailState.disconnect(); self.supportsDetails = false; self.supportsOriginUpdates = false
                    self.supportsDetailContext = false; self.supportsDetailPreviews = false; self.supportsCachedDetails = false
                    self.supportsReviewerBatches = false; self.reviewerAvatars = nil; self.pruneAvatarThumbnails()
                    self.resetEditorReads()
                    self.suspendDraftRegenerationReads()
                    self.isSynchronizingDetails = false; self.isManuallyRefreshingContent = false
                    self.contentRefresh?.cancel(); self.contentRefresh = nil
                    self.shouldRecoverCommand = self.recovery != nil
                    self.receiptChallenge = nil; self.receiptRevision = nil
                }
                self.error = fatal; self.connectionFailed = fatal
                if connected {
                    let revision = self.connectionRevision
                    Task { [weak self, weak connection] in
                        guard let self, let connection, self.connection === connection, self.connectionRevision == revision else { return }
                        await self.refresh()
                    }
                }
            }
            connection.onMessage = { [weak self, weak connection] message in
                guard let self, let connection, self.connection === connection else { return }
                if message.type == .hostReady { await self.refresh(force: true); return }
                if message.type == .unavailable {
                    self.queuedCommentOrigins.removeAll()
                    self.state.refreshFailed(); self.error = true; self.connectionFailed = true
                    self.isSynchronizingDetails = false; return
                }
                if message.type == .receiptResult {
                    guard let result = message.result, result.id == self.recovery?.command.id,
                          let challenge = self.receiptChallenge, message.challenge == challenge,
                          self.receiptRevision == self.connectionRevision,
                          self.state.board?.account == self.recovery?.command.account else { return }
                    self.receiptChallenge = nil; self.receiptRevision = nil
                    self.shouldRecoverCommand = result.status == .running
                    if result.status == .running, self.restoredCommand?.id == result.id {
                        self.restoredCommand?.deadline = self.now().addingTimeInterval(Self.restoredCommandWindow)
                        self.state.beginCommandRecovery()
                        return
                    }
                    self.state.recoverResult(result)
                    if result.status != .running {
                        let command = self.recovery?.command
                        await self.finishAction(result)
                        if command?.isDraftRegeneration == true, result.status == .completed || result.status == .partial,
                           self.state.result?.id == result.id {
                            self.state.acknowledgeResult()
                        }
                    }
                    return
                }
                if message.type == .details {
                    guard self.supportsDetails, let board = self.state.board else { return }
                    if let origins = message.detailOrigins {
                        guard self.supportsOriginUpdates, message.detailResponse == nil else { return }
                        self.detailState.receiveOrigins(origins, board: board)
                        return
                    }
                    guard let response = message.detailResponse else { return }
                    guard response.request == self.detailState.pending else { return }
                    if response.isPreview == true {
                        if self.supportsDetailPreviews { self.detailState.receive(response, board: board) }
                        return
                    }
                    if response.status == .changed, self.detailRecoveryAttempts < 2 {
                        self.detailRecoveryAttempts += 1
                        self.detailState.prepareToReload()
                        self.needsDetailReload = true
                        self.needsLiveDetailReload = response.request.cachedOnly != true
                        self.isSynchronizingDetails = true
                        if self.state.pending == nil { await self.refresh(force: true) }
                        return
                    }
                    self.detailState.receive(response, board: board)
                    if response.request == self.detailState.openRequest, response.status == .current {
                        self.detailAvatarURLs = Set(response.details?.avatarThumbnailURLs ?? [])
                        self.pruneAvatarThumbnails()
                    }
                    self.isSynchronizingDetails = false
                    if response.status == .current {
                        self.detailRecoveryAttempts = 0
                        self.pendingReviewSeenScope = nil
                    }
                    if response.request.reviewSeenToken != nil, response.request.matches(board) { await self.refresh() }
                    return
                }
                if message.type == .draftRegenerationPage {
                    guard let page = message.draftRegenerationPage, let challenge = message.challenge else { return }
                    await self.receiveDraftRegenerationPage(page, challenge: challenge)
                    return
                }
                if message.type == .avatarThumbnails {
                    self.receiveAvatarThumbnails(message)
                    return
                }
                if message.type == .businessDecisionPage {
                    guard let id = message.challenge, let read = self.decisionReads.removeValue(forKey: id) else { return }
                    if let page = message.businessDecisionPage { read.yield(page) }
                    read.finish()
                    return
                }
                if message.type == .agentContextResponse {
                    guard let id = message.challenge, let read = self.agentContextReads.removeValue(forKey: id) else { return }
                    if let snapshot = message.agentContext, snapshot.text.utf8.count <= MRAgentContextSnapshot.maximumBytes {
                        read.yield(snapshot)
                    }
                    read.finish()
                    return
                }
                if message.type == .reviewerResults {
                    if let result = message.reviewerResults, let search = self.reviewerSearch, result.id == search.request.id,
                       let board = self.state.board, search.request.matches(board),
                       case .enqueued = search.read.yield(result) {
                        search.read.finish()
                        self.reviewerAvatars = (search.request, Set(result.avatarThumbnailURLs))
                        self.pruneAvatarThumbnails()
                    }
                    return
                }
                let previousBoard = self.state.board
                let accepted = self.state.receive(message, now: self.now())
                if accepted, message.type == .snapshot {
                    if let edit = self.acceptedCardChange, let board = self.state.board,
                       board.account != edit.command.account || board.hostSession != edit.command.hostSession
                        || (!board.partial && self.state.pending?.id != edit.command.id) {
                        self.acceptedCardChange = nil
                    }
                    if let board = self.state.board {
                        if let search = self.reviewerSearch, !search.request.matches(board) {
                            self.finishReviewerSearch()
                        }
                        self.rememberViewedCommentOriginContext(on: board)
                        if board.partial, board.refreshing != true {
                            if let edit = self.queuedCommentOrigins.first, edit.context.belongs(to: board) {
                                self.commentOriginError = (edit, .changed)
                            }
                            self.queuedCommentOrigins.removeAll()
                        }
                    }
                    if let applied = message.boardOrderApplied {
                        self.boardOrderMoveRejected = !applied
                    } else if self.state.board?.hostSession != previousBoard?.hostSession ||
                        self.state.board?.account != previousBoard?.account {
                        self.boardOrderMoveRejected = false
                    }
                    self.avatarSnapshotChallenge = self.state.isConnected(now: self.now()) ? message.challenge : nil
                    let urls = self.state.board?.avatarThumbnailURLs ?? []
                    self.boardAvatars = (urls, Set(urls))
                    if self.state.board?.account != previousBoard?.account, !self.avatarThumbnails.isEmpty {
                        self.avatarThumbnails.removeAll()
                    }
                    if self.state.board?.hostSession != previousBoard?.hostSession ||
                        self.state.board?.account != previousBoard?.account {
                        self.detailAvatarURLs.removeAll()
                    }
                    self.pruneAvatarThumbnails()
                }
                if accepted, message.type == .snapshot, self.state.isConnected(now: self.now()) {
                    self.supportsDetails = message.capabilities?.contains(RemoteMessage.detailsCapability) == true
                    self.supportsDetailContext = self.supportsDetails && message.capabilities?.contains(RemoteMessage.detailContextCapability) == true
                    self.supportsDetailPreviews = self.supportsDetails && message.capabilities?.contains(RemoteMessage.detailPreviewCapability) == true
                    self.supportsCachedDetails = self.supportsDetails && message.capabilities?.contains(RemoteMessage.cachedDetailsCapability) == true
                    self.supportsOriginUpdates = self.supportsDetails && message.capabilities?.contains(RemoteMessage.detailOriginsCapability) == true
                    if self.state.board?.hostSession != previousBoard?.hostSession || self.state.board?.account != previousBoard?.account {
                        self.resetDraftRegenerationConnection()
                        self.resetEditorReads()
                    }
                    self.supportsBusinessDecisions = message.capabilities?.contains(RemoteMessage.businessDecisionsCapability) == true
                    self.supportsAgentContext = message.capabilities?.contains(RemoteMessage.agentContextCapability) == true
                    self.supportsDraftRegeneration = message.capabilities?.contains(RemoteMessage.draftRegenerationCapability) == true
                    self.supportsDraftRegenerationStyles = self.supportsDraftRegeneration
                        && message.capabilities?.contains(RemoteMessage.draftRegenerationStylesCapability) == true
                    self.supportsReviewerBatches = message.capabilities?.contains(RemoteMessage.reviewerBatchCapability) == true
                    await self.synchronizeDraftRegeneration()
                    if let board = self.state.board { self.detailState.update(board: board) }
                    if self.viewedCardID != nil, self.detailState.failure == .changed { self.isSynchronizingDetails = true }
                    self.error = self.recoveryUnavailable; self.connectionFailed = false; self.connectingUntil = .distantPast
                    await self.recoverLastCommand()
                    if self.queuedCommentOrigins.isEmpty {
                        await self.refreshViewedDetails()
                    } else {
                        Task { await self.sendQueuedCommentOrigins() }
                    }
                    // A slow reply can consume most of its lease; renew before the next timer tick.
                    if self.state.needsRefresh(now: self.now()) { await self.refresh() }
                }
                if accepted, message.type == .result, let result = message.result, result.status != .running {
                    await self.finishAction(result)
                }
                if accepted, message.type == .accepted, message.result?.status == .running, let command = self.state.pending {
                    self.detailState.previewCommentChoice(command)
                    if command.isCardChange, let choice = RemoteCardChange(argument: command.argument) {
                        switch choice {
                        case .pin, .automation, .rule, .repository: self.acceptedCardChange = (command, choice)
                        default: break
                        }
                    }
                    if command.isDraftRegeneration, command.actionID == RemoteDraftRegenerationControl.applyID {
                        await self.refresh(fromGitLab: false)
                    }
                }
            }
            self.connection = connection; connection.start()
        } catch { self.error = true; connectionFailed = true }
    }
    func disconnect() {
        let old = connection; connection = nil; connectionRevision = UUID()
        old?.stop(); cancelApproval(); state.disconnected(); connectingUntil = .distantPast
        acceptedCardChange = nil
        queuedCommentOrigins.removeAll()
        viewedCommentOriginContext = nil
        commentOriginError = nil
        avatarSnapshotChallenge = nil
        boardOrderMoveRejected = false
        detailState.disconnect(); supportsDetails = false; supportsOriginUpdates = false
        supportsDetailContext = false; supportsDetailPreviews = false; supportsCachedDetails = false
        supportsReviewerBatches = false; reviewerAvatars = nil; pruneAvatarThumbnails()
        resetEditorReads()
        suspendDraftRegenerationReads()
        isSynchronizingDetails = false; isManuallyRefreshingContent = false
        contentRefresh?.cancel(); contentRefresh = nil
        shouldRecoverCommand = recovery != nil; receiptChallenge = nil; receiptRevision = nil
    }
    func refresh(force: Bool = false, fromGitLab: Bool = false) async {
        let filter = state.isRecoveringCommand ? recovery?.serviceFilter : serviceFilter
        await requestBoard(force: force, fromGitLab: fromGitLab, filter: filter)
    }

    private func requestBoard(force: Bool, fromGitLab: Bool, filter: CodeHost?) async {
        let requestState = state
        let now = now()
        if let restoredCommand, requestState.isRecoveringCommand, now >= restoredCommand.deadline {
            requestState.recoverResult(.init(id: restoredCommand.id, status: .uncertain))
        }
        guard let connection, let challenge = requestState.beginRefresh(force: force || fromGitLab, now: now) else { return }
        do { try await connection.send(.init(type: .hello, challenge: challenge,
            capabilities: [RemoteMessage.commentReviewCapability, RemoteMessage.mergeActionsCapability, RemoteMessage.detailsCapability,
                           RemoteMessage.detailOriginsCapability, RemoteMessage.mrControlsCapability, RemoteMessage.personalApprovalCapability,
                           RemoteMessage.commentOriginCapability, RemoteMessage.markReadyCapability, RemoteMessage.detailPreviewCapability,
                           RemoteMessage.draftRegenerationCapability, RemoteMessage.boardAvatarsCapability,
                           RemoteMessage.detailAvatarsCapability, RemoteMessage.boardOrderCapability,
                           RemoteMessage.reviewerEditingCapability, RemoteMessage.reviewerBatchCapability,
                           RemoteMessage.cardActionsCapability, RemoteMessage.reviewBoardCapability, RemoteMessage.mrBoardActionsCapability,
                           RemoteMessage.draftFindingDismissalCapability, RemoteMessage.agentContextCapability,
                           RemoteMessage.draftSelectionCapability, RemoteMessage.ownHideCapability,
                           RemoteMessage.commentWorkflowsCapability, RemoteMessage.jobRecoveryCapability,
                           RemoteMessage.businessDecisionsCapability],
            refresh: fromGitLab, cachedAvatarURLs: Array(boardAvatars.ordered.lazy
                .filter { self.avatarThumbnails[$0] != nil }.prefix(64)), serviceFilter: filter)) }
        catch {
            guard !Task.isCancelled, self.connection === connection, self.state === requestState else { return }
            if requestState.refreshFailed(challenge: challenge) {
                self.error = true; self.connectionFailed = true; self.isSynchronizingDetails = false
            }
        }
    }

    func moveBoardCard(_ move: RemoteBoardOrderMove) async {
        guard let connection, state.canAct(now: now()), let board = state.board else { return }
        guard board.permitsOrderMove(move) else {
            boardOrderMoveRejected = true
            return
        }
        let requestState = state
        guard let challenge = requestState.beginRefresh(force: true, now: now()) else { return }
        do {
            try await connection.send(.init(type: .boardOrderRequest, challenge: challenge, boardOrderMove: move))
        } catch {
            guard self.connection === connection, state === requestState else { return }
            if requestState.refreshFailed(challenge: challenge) {
                boardOrderMoveRejected = true
                await refresh()
            }
        }
    }

    private func receiveAvatarThumbnails(_ message: RemoteMessage) {
        guard let challenge = message.challenge, let board = state.board, let thumbnails = message.avatarThumbnails,
              thumbnails.count <= RemoteAvatarThumbnail.batchSize else { return }
        let urls: Set<URL>
        if challenge == avatarSnapshotChallenge {
            urls = boardAvatars.urls
        } else if let request = detailState.openRequest, request.id == challenge, request.matches(board),
                  detailState.pending == nil {
            urls = detailAvatarURLs
        } else if let reviewers = reviewerAvatars, reviewers.request.id == challenge, reviewers.request.matches(board) {
            urls = reviewers.urls
        } else { return }
        var updates = [URL: Data]()
        for thumbnail in thumbnails where urls.contains(thumbnail.url) &&
            !thumbnail.jpeg.isEmpty && thumbnail.jpeg.count <= RemoteAvatarThumbnail.maximumBytes {
            updates[thumbnail.url] = thumbnail.jpeg
        }
        guard updates.contains(where: { avatarThumbnails[$0.key] != $0.value }) else { return }
        avatarThumbnails.merge(updates) { _, latest in latest }
    }

    private func pruneAvatarThumbnails() {
        if let reviewers = reviewerAvatars, state.board.map(reviewers.request.matches) != true { reviewerAvatars = nil }
        func isVisible(_ url: URL) -> Bool {
            boardAvatars.urls.contains(url) || detailAvatarURLs.contains(url) || reviewerAvatars?.urls.contains(url) == true
        }
        guard avatarThumbnails.keys.contains(where: { !isVisible($0) }) else { return }
        avatarThumbnails = avatarThumbnails.filter { isVisible($0.key) }
    }
    func refreshContent(fromGitLab: Bool = false) async {
        await refreshManually { model in
            model.prepareDetailsReload()
            await model.refresh(force: true, fromGitLab: fromGitLab)
        }
    }

    func refreshDetailsFromGitLab(card: RemoteCard?) async {
        let status = connectionStatus(now: now())
        if status == .offline || status == .failed {
            if state.pending == nil { reconnect() }
            return
        }
        guard status == .connected, let card else { return }
        if state.board?.partial == true {
            await refreshContent(fromGitLab: true)
            return
        }
        await refreshManually { model in
            _ = model.beginViewingDetails(cardID: card.id)
            model.prepareDetailsReload(fromGitLab: true)
            model.issueRefreshCardID = card.id
            // The header comes from the Mac's board. Update it before reading this MR from GitLab.
            await model.refresh(force: true)
        }
    }

    private func refreshManually(_ operation: @escaping @MainActor (RemotePhoneModel) async -> Void) async {
        if let contentRefresh { await contentRefresh.value; return }
        isManuallyRefreshingContent = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let revision = self.connectionRevision
            let deadline = ContinuousClock.now + .seconds(45)
            await operation(self)
            while !Task.isCancelled, self.connectionRevision == revision, ContinuousClock.now < deadline,
                  self.state.isRefreshing(now: self.now()) || self.detailState.isLoading(now: self.now()) {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            if self.connectionRevision == revision { self.isSynchronizingDetails = false }
        }
        contentRefresh = task
        await task.value
        if !task.isCancelled { contentRefresh = nil; isManuallyRefreshingContent = false }
    }

    private func prepareDetailsReload(fromGitLab: Bool = false) {
        needsDetailReload = viewedCardID != nil
        needsLiveDetailReload = needsDetailReload && fromGitLab
        isSynchronizingDetails = viewedCardID != nil
        detailRecoveryAttempts = 0
        detailState.prepareToReload()
    }

    private func finishAction(_ result: RemoteCommandResult) async {
        shouldRecoverCommand = false
        reconcileDisplayedAction(result)
        if let command = recovery?.command, command.id == result.id,
           let kind = RemoteActionKind(rawValue: command.actionID), kind.isPersonalApproval {
            lastPersonalApproval = (result.id, kind)
        }
        // The open editor displays its own result. Leave recovered and uncertain commands visible.
        if result.status != .uncertain, pendingActionPresentation?.id == result.id,
           let command = recovery?.command, command.id == result.id, command.isBusinessDecisionChange {
            state.acknowledgeResult()
        }
        if result.status == .completed, let command = recovery?.command, command.id == result.id,
           command.isCompletionAcknowledgement || command.isTodoAcknowledgement || command.isInboxRead
                || command.actionID == RemoteAction.reviewSeenID || command.actionID == RemoteAction.commentOriginID {
            state.acknowledgeResult()
        }
        if let edit = activeCommentOrigin, pendingActionPresentation?.id == result.id, result.status != .uncertain {
            if result.status != .completed {
                commentOriginError = (edit, result.status)
                state.acknowledgeResult()
            }
            prepareDetailsReload()
            return
        }
        if let command = recovery?.command, command.id == result.id, command.isDraftRegeneration,
           command.actionID != RemoteDraftRegenerationControl.applyID {
            await refresh(force: true)
            return
        }
        prepareDetailsReload()
        let recheckMerge = isMergeSubmissionResult && (result.status == .changed || result.status == .uncertain)
        await refresh(force: true, fromGitLab: recheckMerge)
    }

    private func reconcileDisplayedAction(_ result: RemoteCommandResult) {
        detailState.finishCommentChoice(result)
        if acceptedCardChange?.command.id == result.id, result.status != .completed { acceptedCardChange = nil }
    }

    private func refreshViewedDetails() async {
        guard supportsDetails, let id = viewedCardID, let card = state.board?.card(id: id) else {
            isSynchronizingDetails = false; return
        }
        await requestDetails(card: card, force: needsDetailReload, fromGitLab: needsLiveDetailReload)
    }

    func activateCard(_ card: RemoteCard, showDetails: () -> Void) async {
        if let action = card.reviewSeenAction {
            await perform(card: card, action: action)
        } else {
            showDetails()
        }
    }

    private func beginViewingDetails(cardID: RemoteCard.ID) -> Bool {
        guard viewedCardID != cardID else { return false }
        viewedCardID = cardID
        detailRecoveryAttempts = 0
        pendingReviewSeenScope = nil
        needsLiveDetailReload = false
        if issueRefreshCardID != cardID { issueRefreshCardID = nil }
        return true
    }

    func requestDetails(card: RemoteCard, force: Bool = false, fromGitLab: Bool? = nil,
                        acknowledgingReview action: RemoteAction? = nil) async {
        guard supportsDetails, let board = state.board,
              board.card(id: card.id) != nil else { return }
        let opening = beginViewingDetails(cardID: card.id)
        rememberViewedCommentOriginContext(on: board)
        // Older Macs only have the original live detail read. Keep it for opening Details.
        let needsCurrentDiscussions = card.actions.contains { $0.kind == .setCommentOrigin }
        let live = needsCurrentDiscussions || (fromGitLab ?? (needsLiveDetailReload || (opening && !supportsCachedDetails)))
        if state.pending != nil || (state.isRefreshing(now: now()) && (needsDetailReload || isManuallyRefreshingContent)) {
            needsDetailReload = true; needsLiveDetailReload = needsLiveDetailReload || live
            isSynchronizingDetails = true; return
        }
        guard live || supportsCachedDetails else {
            needsDetailReload = false; isSynchronizingDetails = false; return
        }
        let retriesSeen = needsDetailReload && detailRecoveryAttempts > 0 && pendingReviewSeenScope != nil
            && pendingReviewSeenScope?.session == board.hostSession && pendingReviewSeenScope?.account == board.account
        let seenToken: String? = if supportsDetailContext, state.canAct(now: now()), !recoveryUnavailable, recovery == nil,
                                    let seen = card.reviewSeenAction, (opening && seen == action) || retriesSeen {
            seen.token
        } else {
            nil
        }
        guard state.isConnected(now: now()), let connection,
              force || detailState.openRequest == nil,
              let request = detailState.begin(card: card, board: board, now: now(), force: force,
                  presentationIndependent: supportsDetailContext, cachedOnly: live ? nil : true,
                  reviewSeenToken: seenToken) else { return }
        if seenToken != nil { pendingReviewSeenScope = (board.hostSession, board.account) }
        needsDetailReload = false; needsLiveDetailReload = false; isSynchronizingDetails = false
        let revision = connectionRevision
        let refreshIssues = live && issueRefreshCardID == card.id
        if refreshIssues { issueRefreshCardID = nil }
        do { try await connection.send(.init(type: .detailRequest, detailRequest: request,
            cachedAvatarURLs: Array(avatarThumbnails.keys.prefix(64)), refreshDetailIssues: refreshIssues ? true : nil)) }
        catch {
            guard self.connection === connection, connectionRevision == revision, let current = state.board else { return }
            detailState.receive(.init(request: request, status: .unavailable), board: current)
        }
    }
    func cancelDetails() {
        let request = detailState.openRequest ?? detailState.pending
        detailState.disconnect()
        detailAvatarURLs.removeAll()
        pruneAvatarThumbnails()
        viewedCardID = nil; viewedCommentOriginContext = nil; needsDetailReload = false; needsLiveDetailReload = false
        pendingReviewSeenScope = nil
        issueRefreshCardID = nil
        isSynchronizingDetails = false; detailRecoveryAttempts = 0
        guard supportsDetails, let request, let connection else { return }
        Task { try? await connection.send(.init(type: .cancelDetails, detailRequest: request)) }
    }
    func prepareApproval(card: RemoteCard, action: RemoteAction) -> UUID? {
        cancelApproval()
        guard connection != nil, !recoveryUnavailable, recovery == nil, action.kind.requiresApprovalConfirmation, card.head != nil,
              state.canAct(now: now()), let board = state.board,
              board.card(id: card.id, matching: { $0.hasSameActionContext(as: card) && $0.actions.contains(action) }) != nil else { return nil }
        let id = UUID()
        approvalConfirmation = .init(id: id, card: card, action: action, hostSession: board.hostSession,
            account: board.account, connectionRevision: connectionRevision, state: state, expiresAt: now().addingTimeInterval(30))
        return id
    }
    func cancelApproval() {
        approvalConfirmation = nil
        expiredApprovalCardID = nil
    }
    func reloadAfterApprovalExpiry(cardID: String) async {
        guard expiredApprovalCardID == cardID else { return }
        cancelApproval()
        await refreshContent()
    }

    func displayedDetails(for card: RemoteCard) -> RemoteMRDetails? {
        guard let board = state.board else { return nil }
        let pending = [activeCommentOrigin].compactMap { $0 } + queuedCommentOrigins
        let choices = pending.filter { $0.context.belongs(to: board) && $0.context.matches(card) }
            .map(\.request)
        return detailState.displayedDetails(for: card, board: board, previewing: choices)
    }

    func commentOriginFailure(for card: RemoteCard) -> RemoteCommandResult.Status? {
        guard let board = state.board, let error = commentOriginError,
              error.edit.context.belongs(to: board), error.edit.context.card.id == card.id else { return nil }
        return error.status
    }

    func commentOriginAction(for card: RemoteCard, now: Date) -> RemoteAction? {
        guard !recoveryUnavailable, recovery == nil, state.canAct(now: now) else { return nil }
        return boundCommentOriginAction(for: card)
    }

    func canChooseCommentOrigin(for card: RemoteCard, now: Date) -> Bool {
        commentOriginContext(for: card, now: now) != nil
    }

    private func rememberViewedCommentOriginContext(on board: RemoteBoard) {
        guard !board.partial else { return }
        guard let viewedCardID else { viewedCommentOriginContext = nil; return }
        viewedCommentOriginContext = board.card(id: viewedCardID).flatMap { card in
            card.actions.first { $0.kind == .setCommentOrigin }.map {
                .init(card: card, action: $0, hostSession: board.hostSession, account: board.account)
            }
        }
    }

    private func commentOriginContext(for card: RemoteCard, now: Date) -> CommentOriginContext? {
        guard let board = state.board else { return nil }
        if let action = commentOriginAction(for: card, now: now) {
            return .init(card: card, action: action, hostSession: board.hostSession, account: board.account)
        }
        let isSaving = activeCommentOrigin != nil && state.pending?.actionID == RemoteAction.commentOriginID
        let isRefreshing = board.partial ? board.refreshing == true : state.isRefreshing(now: now)
        guard !recoveryUnavailable, !state.isRecoveringCommand, state.isConnected(now: now), state.result == nil,
              isSaving || (isRefreshing && state.pending == nil && recovery == nil),
              !board.partial || board.refreshing == true,
              let context = activeCommentOrigin?.context ?? viewedCommentOriginContext,
              context.belongs(to: board), context.matches(card),
              detailState.displayedDetails(for: card, board: board)?.threads?.isEmpty == false,
              board.partial || boundCommentOriginAction(for: card) == context.action else { return nil }
        return context
    }

    private func boundCommentOriginAction(for card: RemoteCard) -> RemoteAction? {
        guard let board = state.board, let action = card.actions.first(where: { $0.kind == .setCommentOrigin }),
              board.card(id: card.id, matching: { $0.hasSameActionContext(as: card) && $0.actions.contains(action) }) != nil,
              detailState.displayedDetails(for: card, board: board)?.threads?.isEmpty == false else { return nil }
        return action
    }

    func setCommentOrigin(_ request: RemoteCommentOriginRequest, card: RemoteCard) async {
        if request.operation == .setThreadPublication,
           state.board?.card(id: card.id)?.agentCommentsDisabled == true { return }
        if request.operation != .set {
            guard let action = commentOriginAction(for: card, now: now()), let argument = request.argument else { return }
            await perform(card: card, action: action, argument: argument)
            return
        }
        guard let board = state.board, let context = commentOriginContext(for: card, now: now()) else { return }
        commentOriginError = nil
        let edit = CommentOriginEdit(request: request, context: context)
        if let last = queuedCommentOrigins.last, last.context.belongs(to: board),
           last.context.matches(context.card), last.context.action == context.action, last.request.notes == request.notes {
            queuedCommentOrigins.removeLast()
        }
        queuedCommentOrigins.append(edit)
        await sendQueuedCommentOrigins()
    }

    private func sendQueuedCommentOrigins() async {
        guard activeCommentOrigin == nil else { return }
        while let edit = queuedCommentOrigins.first, state.canAct(now: now()), !recoveryUnavailable, recovery == nil {
            queuedCommentOrigins.removeFirst()
            guard let board = state.board, edit.context.belongs(to: board) else { continue }
            guard let card = board.card(id: edit.context.card.id, matching: edit.context.matches),
                  let action = commentOriginAction(for: card, now: now()), action == edit.context.action,
                  let argument = edit.request.argument else {
                commentOriginError = (edit, .changed)
                continue
            }
            activeCommentOrigin = edit
            let result = await submitCommand(card: card, action: action, argument: argument)
            activeCommentOrigin = nil

            guard state.result == nil, result?.status == .completed || result?.status == .failed else {
                queuedCommentOrigins.removeAll()
                if result?.status == .changed { await refresh(force: true) }
                return
            }
        }
        if queuedCommentOrigins.isEmpty, needsDetailReload { await refreshViewedDetails() }
    }

    func perform(card: RemoteCard, action: RemoteAction, approvalID: UUID? = nil, argument: String? = nil,
                 onApprovalConfirmed: (() -> Void)? = nil) async {
        if action.kind.requiresApprovalConfirmation {
            let confirmation = approvalConfirmation
            approvalConfirmation = nil
            guard let confirmation, confirmation.id == approvalID, confirmation.card == card, confirmation.action == action,
                  confirmation.state === state, confirmation.connectionRevision == connectionRevision,
                  let board = state.board, board.hostSession == confirmation.hostSession, board.account == confirmation.account else { return }
            guard now() < confirmation.expiresAt else {
                expiredApprovalCardID = card.id
                return
            }
            guard board.card(id: card.id, matching: { $0.hasSameActionContext(as: card) && $0.actions.contains(action) }) != nil else { return }
            onApprovalConfirmed?()
        }
        await submitCommand(card: card, action: action, argument: argument)
    }

    @discardableResult
    private func submitCommand(card: RemoteCard, action: RemoteAction, argument: String?) async -> RemoteCommandResult? {
        let requestState = state, revision = connectionRevision
        guard !recoveryUnavailable, recovery == nil, let pairing, let connection,
              let command = requestState.command(card: card, action: action, argument: argument, now: now()) else { return nil }
        let pending = RemoteCommandRecovery(pairingSession: pairing.sessionID, command: command.receiptIdentity,
                                            serviceFilter: serviceFilter)
        do { try saveRecovery(pending); recovery = pending }
        catch {
            self.error = true
            let result = RemoteCommandResult(id: command.id, status: .failed)
            requestState.recoverResult(result)
            return result
        }
        pendingActionPresentation = (command.id, card)
        var results = requestState.observeCommandResult(command.id, now: { [weak self] in
            self?.now() ?? Date()
        }).makeAsyncIterator()
        defer {
            if pendingActionPresentation?.id == command.id, state.pending?.id != command.id {
                pendingActionPresentation = nil
            }
        }
        do {
            try await connection.send(.init(type: .command, command: command))
        } catch {
            guard self.connection === connection, state === requestState, connectionRevision == revision else { return nil }
            requestState.disconnected(); shouldRecoverCommand = true
            if let result = requestState.result { reconcileDisplayedAction(result) }
            return requestState.result
        }
        guard let result = await results.next(), state === requestState, result.id == command.id else { return nil }
        if result.status == .uncertain {
            shouldRecoverCommand = true
            reconcileDisplayedAction(result)
        }
        return result
    }
    private func finishReviewerSearch() {
        reviewerSearch?.read.finish()
        reviewerSearch = nil
    }

    func searchReviewers(card: RemoteCard, action: RemoteAction, query: String) async throws -> [ReviewerCandidate] {
        try Task.checkCancellation()
        guard state.isConnected(now: now()), let board = state.board, let connection else { throw RemoteProtocolError.invalid }
        let request = RemoteReviewerSearch(board: board, card: card, action: action, query: query)
        guard request.matches(board) else { throw RemoteProtocolError.invalid }
        finishReviewerSearch()
        let (responses, read) = AsyncStream<RemoteReviewerResults>.makeStream(bufferingPolicy: .bufferingOldest(1))
        reviewerSearch = (request, read)
        defer {
            if reviewerSearch?.request.id == request.id { finishReviewerSearch() }
        }
        try await connection.send(.init(type: .reviewerSearch, cachedAvatarURLs: Array(avatarThumbnails.keys.prefix(64)),
            reviewerSearch: request))
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(18)) } catch { return }
            read.finish()
        }
        defer { timeout.cancel() }
        var iterator = responses.makeAsyncIterator()
        let results = await iterator.next()
        try Task.checkCancellation()
        guard reviewerSearch?.request.id == request.id, state.isConnected(now: now()),
              let current = state.board, request.matches(current),
              let candidates = results?.candidates else { throw RemoteProtocolError.invalid }
        return candidates
    }

    func changeReviewers(_ changes: [ReviewerChange], card: RemoteCard, action: RemoteAction) async -> RemoteCommandResult.Status {
        let argument: String?
        if changes.count == 1 {
            argument = changes.first?.argument
        } else {
            guard supportsReviewerBatches else { return .changed }
            argument = ReviewerChange.Batch(changes)?.argument
        }
        guard let argument else { return .failed }
        guard let result = await submitCommand(card: card, action: action, argument: argument) else { return .changed }
        if result.status != .uncertain, state.result?.id == result.id { state.acknowledgeResult() }
        return result.status
    }

    struct HiddenCardNotice: Identifiable {
        let id: UUID
        let title: String
    }

    private(set) var hiddenCardNotice: HiddenCardNotice?

    func dismissHiddenCardNotice(_ id: UUID) {
        if hiddenCardNotice?.id == id { hiddenCardNotice = nil }
    }

    func changeCard(_ change: RemoteCardChange, card: RemoteCard, inSheet: Bool = false) async -> RemoteCommandResult.Status {
        guard let action = card.actions.first(where: { $0.kind == .editCard }),
              let argument = change.argument,
              let result = await submitCommand(card: card, action: action, argument: argument) else { return .changed }
        if change == .remove, result.status == .completed {
            hiddenCardNotice = .init(id: result.id, title: card.title)
            if state.result?.id == result.id { state.acknowledgeResult() }
        } else if inSheet, result.status != .uncertain, state.result?.id == result.id {
            state.acknowledgeResult()
        }
        return result.status
    }

    // MARK: - MR agent context

    private func resetEditorReads() {
        finishReviewerSearch()
        supportsBusinessDecisions = false
        for read in decisionReads.values { read.finish() }
        decisionReads.removeAll()
        supportsAgentContext = false
        for read in agentContextReads.values { read.finish() }
        agentContextReads.removeAll()
    }

    func decisionTarget(for card: RemoteCard) -> RemoteBusinessDecisionTarget? {
        guard supportsBusinessDecisions, let board = state.board, state.canAct(now: now()) else { return nil }
        return .init(board: board, card: card)
    }

    private func decisionPage(_ request: RemoteBusinessDecisionRequest) async -> RemoteBusinessDecisionPage? {
        guard !Task.isCancelled, supportsBusinessDecisions, state.isConnected(now: now()), let connection,
              let board = state.board, request.target.card(in: board) != nil else { return nil }
        let revision = connectionRevision
        let challenge = UUID()
        let (responses, read) = AsyncStream<RemoteBusinessDecisionPage>.makeStream()
        decisionReads[challenge] = read
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            read.finish()
        }
        defer {
            timeout.cancel()
            decisionReads[challenge] = nil
        }
        do {
            try await connection.send(.init(type: .businessDecisionRequest, challenge: challenge, businessDecisionRequest: request))
        } catch { return nil }
        var iterator = responses.makeAsyncIterator()
        guard let page = await iterator.next(), page.request == request, !Task.isCancelled,
              connectionRevision == revision, supportsBusinessDecisions, state.isConnected(now: now()),
              let current = state.board, request.target.card(in: current) != nil else { return nil }
        return page
    }

    func readBusinessDecisions(_ target: RemoteBusinessDecisionTarget, comparisonID: UUID? = nil) async
        -> (status: RemoteBusinessDecisionPage.Status, data: Data?) {
        var contents = Data()
        var digest: String?
        while !Task.isCancelled {
            let request = RemoteBusinessDecisionRequest(target: target, offset: contents.count, comparisonID: comparisonID)
            guard let page = await decisionPage(request) else { return (.changed, nil) }
            guard page.status == .current else { return (page.status, nil) }
            guard page.appending(to: &contents, expectedDigest: digest) else { return (.changed, nil) }
            if contents.count == page.totalBytes { return (.current, contents) }
            digest = page.digest
        }
        return (.changed, nil)
    }

    func applyBusinessDecision(_ change: RemoteBusinessDecisionChange, to target: RemoteBusinessDecisionTarget,
                               revision: String) async -> RemoteCommandResult? {
        guard supportsBusinessDecisions, let board = state.board, let card = target.card(in: board),
              let action = card.businessDecisionAction, action.token == revision, let argument = change.argument,
              let result = await submitCommand(card: card, action: action, argument: argument) else { return nil }
        if result.status != .uncertain, state.result?.id == result.id { state.acknowledgeResult() }
        return result
    }

    func agentContextTarget(for card: RemoteCard) -> RemoteAgentContextTarget? {
        guard supportsAgentContext, let board = state.board, state.isConnected(now: now()) else { return nil }
        return .init(board: board, card: card)
    }

    func readAgentContext(_ target: RemoteAgentContextTarget) async -> MRAgentContextSnapshot? {
        guard supportsAgentContext, state.isConnected(now: now()), let connection,
              let board = state.board, target.card(in: board) != nil else { return nil }
        let revision = connectionRevision
        let challenge = UUID()
        let (responses, read) = AsyncStream<MRAgentContextSnapshot>.makeStream()
        agentContextReads[challenge] = read
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            read.finish()
        }
        defer {
            timeout.cancel()
            agentContextReads[challenge] = nil
        }
        do {
            try await connection.send(.init(type: .agentContextRequest, challenge: challenge, agentContextTarget: target))
        } catch { return nil }
        var responsesIterator = responses.makeAsyncIterator()
        guard let snapshot = await responsesIterator.next(), !Task.isCancelled,
              connectionRevision == revision, supportsAgentContext, state.isConnected(now: now()),
              let current = state.board, target.card(in: current) != nil else { return nil }
        return snapshot
    }

    func applyAgentContext(_ text: String, to target: RemoteAgentContextTarget, expected: MRAgentContextSnapshot,
                           decision: MRAgentContextDecision) async -> MRAgentContextResult {
        guard supportsAgentContext, let board = state.board, let card = target.card(in: board),
              let action = card.agentContextAction else { return .changed }
        let change = RemoteAgentContextChange(text: text, expected: expected, decision: decision)
        guard let argument = change.argument,
              let result = await submitCommand(card: card, action: action, argument: argument) else { return .failed }
        if result.status != .uncertain, state.result?.id == result.id { state.acknowledgeResult() }
        switch result.status {
        case .completed: return .saved
        case .partial: return .restartFailed
        case .changed: return .changed
        default: return .failed
        }
    }

    // Selection only changes the local draft tokens. Sending them still requires canAct and a fresh confirmation.
    var canEditDraftSelection: Bool {
        state.board?.partial == false && state.pending == nil && !state.isRecoveringCommand && state.result?.status != .running
    }

    // MARK: - Draft regeneration

    var draftRegenerationIsAvailable: Bool {
        supportsDraftRegeneration && state.board?.draftRegeneration != nil
            && !recoveryUnavailable && recovery == nil && state.canAct(now: now())
    }

    var draftRegenerationBatch: DraftRegenerationBatch? {
        guard supportsDraftRegeneration, let control = state.board?.draftRegeneration, var batch = control.batch else { return nil }
        if batch.id == draftRegenerationPreviewBatchID,
           batch.phase != .ready || control.previewToken == draftRegenerationPreviewToken {
            batch.proposals = draftRegenerationPreview
        }
        return batch
    }

    var draftRegenerationIsLoading: Bool {
        guard supportsDraftRegeneration, let control = state.board?.draftRegeneration, control.proposalCount > 0,
              let token = control.previewToken else { return false }
        return (control.batch?.id != draftRegenerationPreviewBatchID || token != draftRegenerationPreviewToken)
            && !draftRegenerationLoadFailed
    }

    var draftRegenerationMergeRequestCount: Int { state.board?.draftRegeneration?.mergeRequestCount ?? 0 }

    func draftRegenerationTargets(for cardID: RemoteCard.ID) -> RemoteDraftRegenerationTargets? {
        guard supportsDraftRegeneration, let board = state.board, let control = board.draftRegeneration,
              control.batch == nil, let card = board.card(id: cardID) else { return nil }
        return RemoteDraftRegenerationTargets(card: card)
    }

    func draftRegenerationCount(for scope: DraftRegenerationScope) -> Int {
        guard supportsDraftRegeneration, let board = state.board, let control = board.draftRegeneration else { return 0 }
        switch scope {
        case .all: return control.count
        case .mergeRequest(let projectID, let iid):
            return regenerationTargets(projectID: projectID, iid: iid, board: board)?.count ?? 0
        case .draft(let projectID, let iid, let draftID):
            return regenerationTargets(projectID: projectID, iid: iid, board: board)?.draft(draftID) != nil ? 1 : 0
        }
    }

    // Scopes from the sheet use local IDs. Recheck the latest board before submitting a command.
    private func regenerationTargets(projectID: Int, iid: Int, board: RemoteBoard) -> RemoteDraftRegenerationTargets? {
        let localID = "mr:\(projectID):\(iid)"
        for lane in board.lanes {
            if let index = lane.cards.indices.first(where: { lane.cards[$0].localID == localID }) {
                return RemoteDraftRegenerationTargets(card: lane.cards[index])
            }
        }
        return nil
    }

    func startDraftRegeneration(_ scope: DraftRegenerationScope, style: DraftRegenerationStyle?) async -> Bool {
        let count = draftRegenerationCount(for: scope)
        // A Mac that predates style presets would ignore the field, so never send one it did not announce.
        guard count > 0, style == nil || supportsDraftRegenerationStyles else { return false }
        return await performDraftRegeneration(.start(scope: scope, count: count, instructions: nil, style: style),
                                              kind: .startDraftRegeneration) == .completed
    }

    func applyDraftRegeneration(_ ids: Set<String>, batchID: UUID) async -> RemoteCommandResult.Status {
        guard let batch = draftRegenerationBatch, batch.id == batchID, batch.phase == .ready,
              !ids.isEmpty, ids.isSubset(of: Set(batch.proposals.compactMap { $0.replacement != nil && $0.issue == nil ? $0.id : nil }))
        else { return .changed }
        return await performDraftRegeneration(.apply(batchID: batchID, proposalIDs: ids.sorted()), kind: .applyDraftRegeneration)
    }

    func discardDraftRegeneration(_ batchID: UUID) async -> Bool {
        guard draftRegenerationBatch?.id == batchID else { return false }
        return await performDraftRegeneration(.discard(batchID: batchID), kind: .discardDraftRegeneration) == .completed
    }

    private func performDraftRegeneration(_ operation: RemoteDraftRegenerationOperation,
                                          kind: RemoteActionKind) async -> RemoteCommandResult.Status {
        guard draftRegenerationIsAvailable, let board = state.board, let card = board.draftRegeneration?.card,
              let action = card.actions.first(where: { $0.kind == kind }) else { return .changed }
        guard let argument = operation.argument else { return .limit }
        guard let result = await submitCommand(card: card, action: action, argument: argument) else { return .changed }
        guard state.board?.account == board.account, state.board?.hostSession == board.hostSession else { return .changed }
        if state.result?.id == result.id, result.status != .uncertain, result.status != .running {
            state.acknowledgeResult()
        }
        if result.status == .completed || result.status == .partial
            || (kind == .applyDraftRegeneration && result.status != .uncertain) {
            let deadline = ContinuousClock.now + .seconds(6)
            while state.board?.account == board.account, state.board?.hostSession == board.hostSession,
                  ContinuousClock.now < deadline, state.isRefreshing(now: now()) {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
            }
        }
        return result.status
    }

    func reloadDraftRegeneration() async {
        resetDraftRegenerationPreview()
        if state.isConnected(now: now()) {
            await refresh(fromGitLab: false)
        } else if paired {
            reconnect()
        }
    }

    private func synchronizeDraftRegeneration() async {
        guard supportsDraftRegeneration, let board = state.board, let control = board.draftRegeneration,
              let batch = control.batch else {
            resetDraftRegenerationPreview()
            return
        }
        if batch.phase == .generating || batch.phase == .saving {
            resetDraftRegenerationPreview(keepingBatch: batch.id)
            if draftRegenerationPoll == nil {
                draftRegenerationPoll = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    guard let self else { return }
                    draftRegenerationPoll = nil
                    await refresh(fromGitLab: false)
                }
            }
            return
        }
        draftRegenerationPoll?.cancel(); draftRegenerationPoll = nil
        guard control.proposalCount > 0 else {
            resetDraftRegenerationPreview()
            return
        }
        guard let token = control.previewToken else {
            resetDraftRegenerationPreview()
            draftRegenerationLoadFailed = true
            return
        }
        if batch.id == draftRegenerationPreviewBatchID, token == draftRegenerationPreviewToken { return }
        guard (token != failedDraftRegenerationPreview?.previewToken || batch.id != failedDraftRegenerationPreview?.batchID),
              (token != draftRegenerationRead?.request.previewToken || batch.id != draftRegenerationRead?.request.batchID)
        else { return }
        resetDraftRegenerationPreview(keepingBatch: batch.id)
        let request = RemoteDraftRegenerationPageRequest(hostSession: board.hostSession, account: board.account,
            batchID: batch.id, previewToken: token, offset: 0)
        let read = DraftRegenerationRead(request: request)
        draftRegenerationRead = read
        await requestDraftRegenerationPage(read)
    }

    private func requestDraftRegenerationPage(_ read: DraftRegenerationRead) async {
        guard let connection, let active = draftRegenerationRead, active === read else { return }
        let challenge = UUID()
        read.challenge = challenge
        draftRegenerationReadTimeout?.cancel()
        draftRegenerationReadTimeout = Task { [weak self, weak read] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, let read, draftRegenerationRead === read, read.challenge == challenge else { return }
            failDraftRegenerationPreview()
        }
        do {
            try await connection.send(.init(type: .draftRegenerationRequest, challenge: challenge,
                draftRegenerationRequest: read.request))
        } catch {
            guard draftRegenerationRead === read, read.challenge == challenge else { return }
            failDraftRegenerationPreview()
        }
    }

    private func receiveDraftRegenerationPage(_ page: RemoteDraftRegenerationPage, challenge: UUID) async {
        guard supportsDraftRegeneration, let read = draftRegenerationRead, page.request == read.request,
              challenge == read.challenge, let board = state.board, let control = board.draftRegeneration,
              page.request.hostSession == board.hostSession, page.request.account == board.account,
              page.request.batchID == control.batch?.id, page.request.previewToken == control.previewToken else { return }
        draftRegenerationReadTimeout?.cancel()
        guard let bytes = page.data, page.totalBytes > read.bytes.count,
              page.totalBytes <= RemoteDraftRegenerationPage.maximumBytes,
              read.expectedBytes == nil || read.expectedBytes == page.totalBytes,
              bytes.count == min(RemoteDraftRegenerationPage.pageBytes, page.totalBytes - read.bytes.count) else {
            failDraftRegenerationPreview()
            return
        }
        read.expectedBytes = page.totalBytes
        read.bytes.append(bytes)
        if read.bytes.count == page.totalBytes {
            guard RemoteDraftRegenerationPage.token(read.bytes) == page.request.previewToken,
                  let proposals = try? JSONDecoder().decode([DraftRegenerationProposal].self, from: read.bytes),
                  proposals.count == control.proposalCount, Set(proposals.map(\.id)).count == proposals.count else {
                failDraftRegenerationPreview()
                return
            }
            draftRegenerationPreview = proposals
            draftRegenerationPreviewBatchID = page.request.batchID
            draftRegenerationPreviewToken = page.request.previewToken
            draftRegenerationRead = nil
            draftRegenerationLoadFailed = false
        } else {
            read.request = .init(hostSession: board.hostSession, account: board.account,
                batchID: page.request.batchID, previewToken: page.request.previewToken, offset: read.bytes.count)
            await requestDraftRegenerationPage(read)
        }
    }

    private func failDraftRegenerationPreview() {
        failedDraftRegenerationPreview = draftRegenerationRead?.request
        stopDraftRegenerationRead()
        draftRegenerationLoadFailed = true
    }

    private func resetDraftRegenerationPreview(keepingBatch batchID: UUID? = nil) {
        stopDraftRegenerationRead()
        if batchID == nil || batchID != draftRegenerationPreviewBatchID {
            draftRegenerationPreviewBatchID = nil
            draftRegenerationPreviewToken = nil
            draftRegenerationPreview = []
        }
        failedDraftRegenerationPreview = nil
        draftRegenerationLoadFailed = false
    }

    private func stopDraftRegenerationRead() {
        draftRegenerationReadTimeout?.cancel(); draftRegenerationReadTimeout = nil
        draftRegenerationRead = nil
    }

    private func suspendDraftRegenerationReads() {
        draftRegenerationPoll?.cancel(); draftRegenerationPoll = nil
        stopDraftRegenerationRead()
    }

    private func resetDraftRegenerationConnection() {
        supportsDraftRegeneration = false
        supportsDraftRegenerationStyles = false
        suspendDraftRegenerationReads()
        resetDraftRegenerationPreview()
    }

    private func recoverLastCommand() async {
        guard shouldRecoverCommand, let recovery, let pairing, recovery.pairingSession == pairing.sessionID,
              let connection else { return }
        guard state.board?.account == recovery.command.account else {
            if state.isRecoveringCommand, state.board?.partial == true { return }
            state.recoverResult(.init(id: recovery.command.id, status: .uncertain)); return
        }
        let challenge = UUID(), revision = connectionRevision
        receiptChallenge = challenge; receiptRevision = revision
        do { try await connection.send(.init(type: .receipt, challenge: challenge, command: recovery.command)) }
        catch {
            guard self.connection === connection, connectionRevision == revision, receiptChallenge == challenge else { return }
            self.error = true
        }
    }
    private func bindResultAcknowledgement() {
        state.onResultAcknowledgement = { [weak self] result in
            guard let self, self.recovery?.command.id == result.id else { return }
            guard result.status != .running else { throw RemoteProtocolError.invalid }
            do { try self.removeRecovery() }
            catch { self.error = true; throw error }
            self.recovery = nil; self.restoredCommand = nil; self.shouldRecoverCommand = false
        }
    }

}
