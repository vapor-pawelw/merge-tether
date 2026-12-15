import CryptoKit
import Foundation
import MergeTetherRemote
import Observation

/// Local context belongs to a verified account and survives renames, new commits and board filters.
@MainActor @Observable
final class MRAgentContextStore {
    struct Key: Hashable, Codable {
        let provider: CodeHost
        let host: String
        let userID: Int
        let request: ChangeRequestID

        /// Two editors opened on empty cards must still be distinguishable after an account switch.
        var emptyRevision: UUID {
            let identity = "\(provider.rawValue)/\(host)/\(userID)/\(request.projectID)/\(request.iid)"
            return SHA256.hash(data: Data(identity.utf8)).withUnsafeBytes {
                UUID(uuid: $0.loadUnaligned(as: uuid_t.self))
            }
        }
    }

    struct Entry: Codable, Equatable {
        let text: String
        let revision: UUID
    }

    private static let storageKey = "mrAgentContexts"
    private let persistence: DurableSettingsStore
    private var entries: [Key: Entry]

    init(persistence: DurableSettingsStore) {
        self.persistence = persistence
        entries = persistence.load(Self.storageKey, fallback: [:])
    }

    subscript(key: Key) -> Entry? { entries[key] }

    func save(_ text: String, for key: Key) -> Bool {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.utf8.count <= MRAgentContextSnapshot.maximumBytes else { return false }
        guard normalized != (entries[key]?.text ?? "") else { return true }
        var updated = entries
        updated[key] = normalized.isEmpty ? nil : Entry(text: normalized, revision: UUID())
        return persist(updated)
    }

    /// Only a persisted terminal removal retires context. A partial list or temporarily hidden
    /// review can return without a new lifecycle event.
    func retireFinished(in ledger: MergeRequestLifecycleLedger, accounts: [CodeHost: CodeHostAccount]) {
        guard !entries.isEmpty else { return }
        let retired = entries.keys.filter { key in
            guard let account = accounts[key.provider], account.host == key.host, account.userID == key.userID else { return false }
            let target = MRAutomationScope.Target.mergeRequest(host: key.host, username: account.username,
                projectID: key.request.projectID, iid: key.request.iid)
            return ledger.isSuppressed(target) && ledger.request(for: target)?.webURL.requestProvider == key.provider
        }
        guard !retired.isEmpty else { return }
        var updated = entries
        for key in retired { updated[key] = nil }
        _ = persist(updated)
    }

    private func persist(_ updated: [Key: Entry]) -> Bool {
        persistence.preserveCorruptValues()
        guard persistence.save(updated, forKey: Self.storageKey) else { return false }
        guard persistence.synchronize() else {
            persistence.save(entries, forKey: Self.storageKey)
            _ = persistence.synchronize()
            return false
        }
        entries = updated
        return true
    }
}

extension SettingsManager {
    func agentContextText(for target: MRAutomationScope.Target) -> String? {
        agentContextKey(for: target).flatMap { agentContexts[$0]?.text }
    }

    func agentContextRevision(for target: MRAutomationScope.Target) -> UUID? {
        agentContextKey(for: target).flatMap { agentContexts[$0]?.revision }
    }

    func agentContextEditorRevision(for target: MRAutomationScope.Target) -> UUID? {
        agentContextKey(for: target).map { agentContexts[$0]?.revision ?? $0.emptyRevision }
    }

    @discardableResult
    func saveAgentContext(_ text: String, for target: MRAutomationScope.Target) -> Bool {
        guard let key = agentContextKey(for: target), accountReadyForWrites(target),
              !mrLifecycleLedger.isSuppressed(target) else { return false }
        return agentContexts.save(text, for: key)
    }
}
