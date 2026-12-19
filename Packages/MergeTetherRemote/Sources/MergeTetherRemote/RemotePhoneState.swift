import Foundation
import Observation

@MainActor @Observable public final class RemotePhoneState {
    public private(set) var board: RemoteBoard?
    public private(set) var pending: RemoteCommand?
    public private(set) var result: RemoteCommandResult?
    public private(set) var isRecoveringCommand = false
    @ObservationIgnored public var onResultAcknowledgement: (@MainActor (RemoteCommandResult) throws -> Void)?
    private static let acceptedCommandWindow: TimeInterval = 120
    private var expected: UUID?
    private var pendingUntil: Date = .distantPast
    private var acceptedDraftSave: UUID?
    @ObservationIgnored private var commandResult: AsyncStream<RemoteCommandResult>.Continuation?
    private var challengeUntil: Date = .distantPast
    private var validUntil: Date = .distantPast
    private var connectedUntil: Date = .distantPast
    public init() {}

    /// An absent lane or incomplete snapshot cannot establish that the inbox is empty.
    public var inboxCards: [RemoteCard]? {
        guard let board, let cards = board.lanes.first(where: { $0.id == .other })?.cards,
              !cards.isEmpty || !board.partial else { return nil }
        return cards
    }

    public func beginRefresh(force: Bool = false, now: Date = Date()) -> UUID? {
        guard force || expected == nil || now >= challengeUntil else { return nil }
        if force { validUntil = .distantPast }
        return challenge(now: now)
    }
    public func checkCommandTimeout(now: Date = Date()) {
        if pending != nil && now >= pendingUntil { disconnected() }
    }
    public func observeCommandResult(_ id: UUID, now: @escaping @MainActor () -> Date) -> AsyncStream<RemoteCommandResult> {
        let (stream, continuation) = AsyncStream<RemoteCommandResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard pending?.id == id else {
            continuation.finish()
            return stream
        }
        commandResult = continuation
        let timeout = Task { [weak self] in
            while let self, self.pending?.id == id {
                let delay = max(0, self.pendingUntil.timeIntervalSince(now()))
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard self.pending?.id == id else { return }
                self.checkCommandTimeout(now: now())
            }
        }
        continuation.onTermination = { _ in timeout.cancel() }
        return stream
    }
    public func challenge(now: Date = Date()) -> UUID {
        let keepConnectionVisible = expected == nil && isConnected(now: now)
        let value = UUID(); expected = value; challengeUntil = now.addingTimeInterval(45)
        // The response deadline may retain the status, never permission to write.
        if keepConnectionVisible { connectedUntil = challengeUntil }
        return value
    }
    @discardableResult public func receive(_ message: RemoteMessage, now: Date = Date()) -> Bool {
        switch message.type {
        case .snapshot:
            guard let board = message.board, let expected, message.challenge == expected else { return false }
            self.board = board
            self.expected = nil
            validUntil = challengeUntil
            connectedUntil = challengeUntil
            if now < challengeUntil, now < pendingUntil, let pending, let acceptedDraftSave,
               board.hostSession == pending.hostSession, board.account == pending.account,
               let batch = board.draftRegeneration?.batch, batch.id == acceptedDraftSave, batch.phase == .saving {
                pendingUntil = now.addingTimeInterval(Self.acceptedCommandWindow)
            }
        case .accepted:
            guard message.result?.id == pending?.id, pending != nil else { return false }
            pendingUntil = now.addingTimeInterval(Self.acceptedCommandWindow)
            if let pending, message.result?.status == .running, pending.isDraftRegeneration,
               pending.actionID == RemoteDraftRegenerationControl.applyID,
               let operation = RemoteDraftRegenerationOperation(argument: pending.argument),
               case .apply(let batchID, _) = operation {
                acceptedDraftSave = batchID
            }
        case .result:
            guard let result = message.result, result.id == pending?.id else { return false }
            self.result = result
            if result.status != .running { clearPending() }
        default: return false
        }
        return true
    }
    public func disconnected() {
        refreshFailed()
        if let pending { result = .init(id: pending.id, status: .uncertain); clearPending() }
    }
    /// The earliest instant after `now` at which `isConnected`, `isRefreshing` or `canAct` can flip by time alone.
    public func nextTimeChange(after now: Date) -> Date? {
        [validUntil, connectedUntil, challengeUntil].filter { $0 > now }.min()
    }
    public func isConnected(now: Date = Date()) -> Bool { now < connectedUntil }
    public func isRefreshing(now: Date = Date()) -> Bool { expected != nil && now < challengeUntil }
    /// Renew before the snapshot expires. An outstanding request can only be retried after its own deadline.
    public var nextRefreshDate: Date {
        expected == nil ? validUntil.addingTimeInterval(-20) : challengeUntil
    }
    public func needsRefresh(now: Date = Date()) -> Bool {
        expected == nil && now >= nextRefreshDate
    }
    @discardableResult public func refreshFailed(challenge: UUID? = nil) -> Bool {
        if let challenge, expected != challenge { return false }
        expected = nil; validUntil = .distantPast; connectedUntil = .distantPast
        return true
    }
    public func canAct(now: Date = Date()) -> Bool {
        now < validUntil && board?.partial == false && pending == nil && result == nil && !isRecoveringCommand
    }
    public func command(card: RemoteCard, action: RemoteAction, argument: String? = nil, now: Date = Date()) -> RemoteCommand? {
        guard canAct(now: now), let board,
              board.commandCard(id: card.id, matching: { $0.offers(action, shownOn: card, argument: argument) }) != nil
        else { return nil }
        let command = RemoteCommand(hostSession: board.hostSession, account: board.account, cardID: card.id, actionID: action.id,
                                    token: action.token, argument: argument)
        pending = command; pendingUntil = now.addingTimeInterval(45)
        return command
    }
    public func beginCommandRecovery() {
        guard pending == nil else { return }
        isRecoveringCommand = true
        result = nil
    }
    public func recoverResult(_ result: RemoteCommandResult) {
        guard pending == nil || pending?.id == result.id else { return }
        self.result = result
        isRecoveringCommand = false
        if result.status != .running { clearPending() }
    }
    private func clearPending() {
        pending = nil
        acceptedDraftSave = nil
        if let result { commandResult?.yield(result) }
        commandResult?.finish()
        commandResult = nil
    }
    public func acknowledgeResult() {
        guard let result else { return }
        do { try onResultAcknowledgement?(result) } catch { return }
        self.result = nil
    }
}
