import Foundation

@MainActor public final class RemoteCommandGate {
    public struct Outcome: Sendable {
        public let status: RemoteCommandResult.Status
        public let message: String?

        public init(_ status: RemoteCommandResult.Status, message: String? = nil) {
            self.status = status; self.message = message
        }
    }

    private let store: RemoteCommandReceiptStore?
    private var snapshot: RemoteCommandReceiptStore.Snapshot?
    private var loaded = false
    private var storageFailed = false
    private var busy = false
    // Pass nil only when deliberately using ephemeral, in-memory receipts.
    public init(store: RemoteCommandReceiptStore?) { self.store = store }
    public func execute(_ command: RemoteCommand, board: RemoteBoard, pairingSession: UUID,
                        accepted: @MainActor () async -> Void = {},
                        operation: @MainActor (RemoteCard, RemoteAction) async -> RemoteCommandResult.Status) async -> RemoteCommandResult {
        await executeReportingOutcome(command, board: board, pairingSession: pairingSession, accepted: accepted) { card, action in
            .init(await operation(card, action))
        }
    }

    public func executeReportingOutcome(_ command: RemoteCommand, board: RemoteBoard, pairingSession: UUID,
                                        accepted: @MainActor () async -> Void = {},
                                        operation: @MainActor (RemoteCard, RemoteAction) async -> Outcome) async -> RemoteCommandResult {
        guard command.hostSession == board.hostSession, command.account == board.account else { return .init(id: command.id, status: .changed) }
        if !loaded {
            do { snapshot = try store?.load(); loaded = true }
            catch { return .init(id: command.id, status: .uncertain) }
        }
        let identity = command.receiptIdentity
        if snapshot?.pairingSession == pairingSession,
           let receipt = snapshot?.receipts.first(where: { $0.command.id == command.id }) {
            return receipt.command == command.receiptIdentity ? receipt.result : .init(id: command.id, status: .changed)
        }
        guard !storageFailed else { return .init(id: command.id, status: .uncertain) }
        guard !busy else { return .init(id: command.id, status: .changed) }
        if snapshot?.pairingSession != pairingSession {
            // Only explicit device-key rotation revokes the old trust namespace.
            // Host reconnects retain results so a phone can recover a lost reply.
            snapshot = .init(pairingSession: pairingSession)
        }
        guard var admission = snapshot else { return .init(id: command.id, status: .uncertain) }
        guard admission.receipts.count < RemoteCommandReceiptStore.maximumReceipts else { return .init(id: command.id, status: .limit) }
        guard !board.partial,
              let card = board.commandCards.first(where: { $0.id == command.cardID }),
              let action = card.commandActions.first(where: { $0.id == command.actionID && $0.token == command.token }),
              !command.isDraftPublicationSelection || card.draftPublication?.selectedIDs(argument: command.argument) != nil
        else { return .init(id: command.id, status: .changed) }
        admission.receipts.append(.init(command: identity, result: .init(id: command.id, status: .running)))
        do { try store?.save(admission) }
        catch { storageFailed = true; return .init(id: command.id, status: .uncertain) }
        snapshot = admission; busy = true
        defer { busy = false }
        await accepted()
        let outcome = await operation(card, action)
        let result = RemoteCommandResult(id: command.id, status: outcome.status, message: outcome.message)
        guard var completion = snapshot,
              let index = completion.receipts.firstIndex(where: { $0.command == identity }) else { return .init(id: command.id, status: .uncertain) }
        completion.receipts[index].result = result
        do { try store?.save(completion); snapshot = completion; return result }
        catch {
            snapshot?.receipts[index].result.status = .uncertain
            storageFailed = true
            return .init(id: command.id, status: .uncertain)
        }
    }
    public func receipt(for command: RemoteCommand, account: String, pairingSession: UUID) -> RemoteCommandResult {
        guard command.account == account else { return .init(id: command.id, status: .changed) }
        if !loaded {
            do { snapshot = try store?.load(); loaded = true }
            catch { return .init(id: command.id, status: .uncertain) }
        }
        guard let snapshot else { return .init(id: command.id, status: .uncertain) }
        guard snapshot.pairingSession == pairingSession else { return .init(id: command.id, status: .changed) }
        guard let receipt = snapshot.receipts.first(where: { $0.command.id == command.id }) else { return .init(id: command.id, status: .uncertain) }
        return receipt.command == command.receiptIdentity ? receipt.result : .init(id: command.id, status: .changed)
    }

}
