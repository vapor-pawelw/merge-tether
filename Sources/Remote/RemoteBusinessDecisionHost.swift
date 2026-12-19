import Foundation
import MergeTetherRemote

extension BusinessDecisionPresentation {
    var phoneRecords: [BusinessDecisionRecord] { pending + saved }

    func phoneSummary(monitor: TodoMonitorService) -> RemoteBusinessDecisions? {
        let all = phoneRecords
        guard !all.isEmpty, let revision = try? RemoteDigest.token(all) else { return nil }
        return .init(revision: revision, state: primary.map { $0.phoneState(monitor) } ?? .history,
            pending: pending.count, total: all.count)
    }

    func phoneDocument(monitor: TodoMonitorService) -> BusinessDecisionDocument? {
        guard let summary = phoneSummary(monitor: monitor), let first = phoneRecords.first,
              let target = monitor.scopeTarget(projectID: first.key.request.projectID, iid: first.key.request.iid,
                  url: first.requestURL) else { return nil }
        let entries = phoneRecords.map { record in
            BusinessDecisionDocument.Entry(id: record.id, question: record.question,
                answer: record.isPending ? nil : record.answer, change: record.change,
                requestURL: record.requestURL, requestLabel: record.requestLabel, noteID: record.noteID,
                excerpt: record.excerpt, canVerify: record.canVerify, isPending: record.isPending,
                isContextOnly: record.isContextOnly, state: record.phoneState(monitor))
        }
        return .init(revision: summary.revision, activityID: monitor.agentActivity(for: target).id, entries: entries)
    }
}

private extension BusinessDecisionRecord {
    @MainActor func phoneState(_ monitor: TodoMonitorService) -> RemoteBusinessDecisions.State {
        if isPending { return needsComparison ? .review : .compare }
        guard let check = deferredCheck else { return .saved }
        if check.requiresRetry { return .paused }
        return monitor.isCheckingDecision(self) ? .checking : .waiting
    }
}

/// Comparisons can take longer than a command receipt. Admit one through the normal write gate,
/// then let the phone read its progress without holding up unrelated commands.
@MainActor final class RemoteBusinessDecisionHost {
    private struct Comparison {
        let id: UUID
        let target: RemoteBusinessDecisionTarget
        var status: RemoteBusinessDecisionPage.Status = .comparing
        var task: Task<Void, Never>?
    }
    private var comparison: Comparison?

    func reset() {
        comparison?.task?.cancel()
        comparison = nil
    }

    private func live(_ target: RemoteBusinessDecisionTarget, board: RemoteBoard,
                      monitor: TodoMonitorService) -> BusinessDecisionPresentation? {
        guard let card = target.card(in: board), CodeHost.service(forCardID: card.id) == monitor.provider,
              let row = monitor.boardSnapshot.own.first(where: {
                  "mr:\($0.id.projectID):\($0.id.iid)" == card.localID && $0.displayRequest?.webURL == card.url
              }) else { return nil }
        let decisions = BusinessDecisionPresentation(row: row, monitor: monitor)
        guard let summary = decisions.phoneSummary(monitor: monitor), summary.revision == card.businessDecisions?.revision
        else { return nil }
        return decisions
    }

    func page(_ request: RemoteBusinessDecisionRequest, board: RemoteBoard,
              monitor: TodoMonitorService) -> RemoteBusinessDecisionPage {
        guard let decisions = live(request.target, board: board, monitor: monitor) else {
            return .init(request: request, status: .changed)
        }
        if let comparisonID = request.comparisonID {
            guard let comparison, comparison.id == comparisonID, comparison.target == request.target else {
                return .init(request: request, status: .changed)
            }
            if comparison.status != .current { return .init(request: request, status: comparison.status) }
        }
        guard let data = try? decisions.phoneDocument(monitor: monitor)?.encoded(),
              let page = RemoteBusinessDecisionPage(request: request, contents: data) else {
            return .init(request: request, status: .failed)
        }
        return page
    }

    func apply(_ command: RemoteCommand, card: RemoteCard, board: RemoteBoard,
               monitor: TodoMonitorService) -> RemoteCommandResult.Status {
        guard command.isBusinessDecisionChange, command.hostSession == board.hostSession,
              command.account == board.account, command.cardID == card.id,
              let target = RemoteBusinessDecisionTarget(board: board, card: card),
              command.token == target.card(in: board)?.businessDecisions?.revision,
              let change = RemoteBusinessDecisionChange(argument: command.argument),
              let decisions = live(target, board: board, monitor: monitor),
              let record = decisions.phoneRecords.first(where: { $0.id == change.recordID })
        else { return .changed }
        do {
            switch change.operation {
            case .remove: try monitor.removeBusinessDecision(record)
            case .retry: try monitor.retryBusinessDecision(record)
            case .save(let option, let detail, let activityID, let restart):
                var selection = BusinessDecision.Selection()
                selection.choice = option.map(BusinessDecision.Selection.Choice.option) ?? .custom
                selection.text = detail ?? ""
                guard let answer = record.newAnswer(for: selection), answer.detail == detail else { return .changed }
                let confirmation = activityID.map { BusinessDecision.Confirmation(activity: .init(id: $0), restart: restart) }
                try monitor.submitBusinessDecision(record, selection: selection, confirmation: confirmation)
            case .compare:
                guard comparison?.status != .comparing, record.needsComparison, record.answer == nil,
                      record.canVerify else { return .changed }
                _ = try BusinessDecisionSubmission(record, settings: monitor.settings, glab: monitor.glab)
                comparison = Comparison(id: command.id, target: target)
                comparison?.task = Task { [weak self] in
                    let status: RemoteBusinessDecisionPage.Status
                    do {
                        _ = try await monitor.requestBusinessOptions(for: record)
                        status = .current
                    } catch BusinessDecisionSubmission.Error.noOptions { status = .noOptions }
                    catch BusinessDecisionSubmission.Error.busy { status = .busy }
                    catch BusinessDecisionSubmission.Error.stale { status = .changed }
                    catch { status = .failed }
                    guard self?.comparison?.id == command.id else { return }
                    self?.comparison?.status = status
                    self?.comparison?.task = nil
                }
            }
            return .completed
        } catch BusinessDecisionSubmission.Error.unavailable { return .failed }
        catch { return .changed }
    }
}
