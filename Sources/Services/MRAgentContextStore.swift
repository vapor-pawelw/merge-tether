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
    private static let decisionsKey = "mrBusinessDecisions"
    private let persistence: DurableSettingsStore
    private var entries: [Key: Entry]
    private var decisions: [Key: [BusinessDecisionRecord]]
    private(set) var externalChanges: [Key: UUID] = [:]

    init(persistence: DurableSettingsStore) {
        self.persistence = persistence
        entries = persistence.load(Self.storageKey, fallback: [:])
        decisions = persistence.load(Self.decisionsKey, fallback: [:])
    }

    subscript(key: Key) -> Entry? { entries[key] }

    func decisions(for key: Key) -> [BusinessDecisionRecord] {
        (decisions[key] ?? []).filter { $0.key == key }
    }

    func deferredDecisions(provider: CodeHost, host: String, userID: Int) -> [BusinessDecisionRecord] {
        decisions.keys.filter { $0.provider == provider && $0.host == host && $0.userID == userID }
            .flatMap { decisions(for: $0) }
            .filter { !$0.isContextOnly && !$0.isPending && $0.deferredCheck?.requiresRetry == false }
    }

    @discardableResult
    func saveDecisions(_ values: [BusinessDecisionRecord], for key: Key, fromAssessment: Bool = false) -> Bool {
        guard values.allSatisfy({ $0.key == key }), Set(values.map(\.noteID)).count == values.count else { return false }
        let sorted = values.sorted { $0.noteID < $1.noteID }
        guard sorted != decisions(for: key) else { return true }
        var updated = decisions
        updated[key] = sorted.isEmpty ? nil : sorted
        guard persist(updated, replacing: &decisions, forKey: Self.decisionsKey) else { return false }
        if !fromAssessment { externalChanges[key] = UUID() }
        return true
    }

    func save(_ text: String, for key: Key) -> Bool {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.utf8.count <= MRAgentContextSnapshot.maximumBytes else { return false }
        guard normalized != (entries[key]?.text ?? "") else { return true }
        var updated = entries
        updated[key] = normalized.isEmpty ? nil : Entry(text: normalized, revision: UUID())
        return persist(updated, replacing: &entries, forKey: Self.storageKey)
    }

    /// Only a persisted terminal removal retires context. A partial list or temporarily hidden
    /// review can return without a new lifecycle event.
    func retireFinished(in ledger: MergeRequestLifecycleLedger, accounts: [CodeHost: CodeHostAccount]) {
        let retired = Set(entries.keys).union(decisions.keys).filter { key in
            guard let account = accounts[key.provider], account.host == key.host, account.userID == key.userID else { return false }
            let target = MRAutomationScope.Target.mergeRequest(host: key.host, username: account.username,
                projectID: key.request.projectID, iid: key.request.iid)
            return ledger.isSuppressed(target) && ledger.request(for: target)?.webURL.requestProvider == key.provider
        }
        guard !retired.isEmpty else { return }
        if !retired.isDisjoint(with: entries.keys) {
            let updated = entries.filter { !retired.contains($0.key) }
            _ = persist(updated, replacing: &entries, forKey: Self.storageKey)
        }
        if !retired.isDisjoint(with: decisions.keys) {
            let updated = decisions.filter { !retired.contains($0.key) }
            _ = persist(updated, replacing: &decisions, forKey: Self.decisionsKey)
        }
    }

    private func persist<Value: Codable>(_ updated: Value, replacing current: inout Value, forKey key: String) -> Bool {
        persistence.preserveCorruptValues()
        guard persistence.save(updated, forKey: key) else { return false }
        guard persistence.synchronize() else {
            persistence.save(current, forKey: key)
            _ = persistence.synchronize()
            return false
        }
        current = updated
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
