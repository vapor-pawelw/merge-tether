import Foundation
import MergeTetherRemote

extension TodoMonitorService {
    struct AgentActivity {
        let worker: UUID?
        let verifications: [UUID]

        var id: String? {
            var ids = verifications.map(\.uuidString)
            if let worker { ids.append(worker.uuidString) }
            return ids.isEmpty ? nil : UserAttentionSnapshot.digest(ids.sorted().joined(separator: "/"))
        }
    }

    func agentContextTarget(for item: MergeRequestAttentionMonitor.Item) -> MRAutomationScope.Target? {
        guard let target = scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url),
              glab.provider == item.url.requestProvider, glab.boardFilter.includes(item.url),
              settings.agentContextKey(for: target)?.provider == glab.provider,
              !settings.mrLifecycleLedger.isSuppressed(target), !settings.ignoredMergeRequests.contains(target)
        else { return nil }
        return target
    }

    func agentActivity(for target: MRAutomationScope.Target) -> AgentActivity {
        // Queued workers pick up the current context when they start.
        let worker = settings.assistantHandoffs.last {
            $0.execution?.state == .running && $0.execution?.cancellationOrigin == nil
                && $0.usesAgentContext && $0.key.work.projectID == target.projectID && $0.key.work.iid == target.iid
                && settings.handoffMatchesAccount($0, host: target.host, username: target.username)
        }
        return .init(worker: worker?.id, verifications: attention.agentContextVerificationIDs(for: target))
    }

    func agentContextText(for item: MergeRequestAttentionMonitor.Item) -> String? {
        agentContextTarget(for: item).flatMap { settings.agentContextText(for: $0) }
    }

    func agentContext(for item: MergeRequestAttentionMonitor.Item) -> MRAgentContextSnapshot? {
        guard let target = agentContextTarget(for: item),
              let revision = settings.agentContextEditorRevision(for: target) else { return nil }
        return .init(text: settings.agentContextText(for: target) ?? "", revision: revision,
                     activityID: agentActivity(for: target).id)
    }

    func applyAgentContext(_ text: String, to item: MergeRequestAttentionMonitor.Item,
                           expected: MRAgentContextSnapshot, decision: MRAgentContextDecision) async -> MRAgentContextResult {
        guard !Task.isCancelled, let target = agentContextTarget(for: item), let revision = expected.revision,
              settings.agentContextEditorRevision(for: target) == revision else { return .changed }
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized != (settings.agentContextText(for: target) ?? "") else { return .saved }
        let activity = agentActivity(for: target)
        if let current = activity.id, decision == .apply || current != expected.activityID { return .changed }
        guard settings.saveAgentContext(normalized, for: target) else { return .failed }
        guard decision == .restart, activity.id != nil else { return .saved }
        return await restartAgentActivity(activity, for: target) { [self] in
            agentContextTarget(for: item) == target
        }.value
    }

    /// Stop the confirmed attempts before returning to the UI. Keep ownership
    /// until the old process has drained, then use normal retry admission.
    func restartAgentActivity(_ activity: AgentActivity, for target: MRAutomationScope.Target,
                              whileCurrent: @escaping @MainActor () -> Bool) -> Task<MRAgentContextResult, Never> {
        let savedRevision = settings.agentContextEditorRevision(for: target)
        let accountRevision = glab.accountRevision
        let stopped = activity.worker.flatMap {
            AssistantAutomationRunner.stopForAgentContext($0, jobCoordinator: reviewJobCoordinator)
        }
        let local = Set(settings.agentContextVerifications.ids(for: target)).intersection(activity.verifications)
        settings.agentContextVerifications.restart(for: target, ids: local)
        let remaining = activity.verifications.filter { !local.contains($0) }
        return Task { [self] in
            guard glab.accountRevision == accountRevision, whileCurrent() else { return .restartFailed }
            let verified = remaining.isEmpty
                ? true : await attention.restartAgentContextVerification(for: target, ids: remaining)
            if let worker = activity.worker {
                guard let stopped, let savedRevision else { return .restartFailed }
                await stopped.value
                guard glab.accountRevision == accountRevision, whileCurrent(),
                      settings.agentContextEditorRevision(for: target) == savedRevision,
                      case .queued = await retryAssistantJob(worker, agentContextRestart: savedRevision)
                else { return .restartFailed }
            }
            return verified ? .saved : .restartFailed
        }
    }
}
