import SwiftUI

/// The card and details use the same local questions, including those found by a running worker.
@MainActor struct BusinessDecisionPresentation {
    let records: [BusinessDecisionRecord]
    private let pausedJobIDs: Set<UUID>

    init(row: MergeRequestBoardSnapshot.Row, monitor: TodoMonitorService) {
        let intentJobs = Set(row.intents.compactMap(\.jobID))
        pausedJobIDs = intentJobs.isEmpty ? [] : Set(monitor.assistantHandoffs.compactMap {
            intentJobs.contains($0.id) && $0.pausedForBusinessDecision ? $0.id : nil
        })
        guard row.item.isAuthored, let request = row.displayRequest, request.isOpen,
              let target = monitor.scopeTarget(projectID: row.id.projectID, iid: row.id.iid, url: request.webURL),
              monitor.settings.owns(request, username: target.username) else { records = []; return }
        records = monitor.settings.businessDecisions(for: target).filter { $0.evidence.request.url == request.webURL }
    }

    var pending: [BusinessDecisionRecord] { records.filter(\.isPending) }
    var pendingNoteIDs: Set<Int> { Set(pending.map(\.noteID)) }
    var primary: BusinessDecisionRecord? { pending.first ?? records.first }

    func holds(_ intent: MRTodoIntent) -> Bool {
        guard intent.kind == .followUp else { return false }
        return intent.jobID.map(pausedJobIDs.contains) == true
            || !intent.noteIDs.isEmpty && intent.noteIDs.isSubset(of: pendingNoteIDs)
    }

    func holds(_ job: AssistantAutomationRunner.Handoff) -> Bool {
        job.pausedForBusinessDecision || job.isAuthorFeedback && job.execution?.recovery == nil && !job.selectedFollowUpNotes.isEmpty
            && job.selectedFollowUpNotes.isSubset(of: pendingNoteIDs)
    }

    /// Keep a separate failure, independent fix, pending draft or stop control visible.
    func replaces(_ action: MRHumanAction?) -> Bool {
        guard let action else { return false }
        if action.kind == .feedback, action.action == .reviewFeedback {
            return records.contains { $0.noteID == action.sourceNoteID }
        }
        if let intent = action.retryIntent, holds(intent) { return true }
        return action.kind == .blockedRun && action.retryJob.map(holds) == true
    }
}

struct BusinessDecisionPanel: View {
    let presentation: BusinessDecisionPresentation
    let monitor: TodoMonitorService
    @State private var displayed: BusinessDecisionRecord?

    var body: some View {
        if let first = presentation.primary {
            VStack(alignment: .leading, spacing: 8) {
                BusinessDecisionHeading(pending: first.isPending)
                Text(verbatim: first.cardMessage)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { actions(first) }
                    VStack(alignment: .leading, spacing: 8) { actions(first) }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background((first.isPending ? Color.orange : Color.secondary).opacity(0.08), in: .rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder((first.isPending ? Color.orange : Color.secondary).opacity(0.3))
            }
            .sheet(item: $displayed) { record in
                BusinessDecisionSheet(record: record, requestOptions: {
                    try await monitor.requestBusinessOptions(for: record)
                }) { record, selection in
                    try await monitor.submitBusinessDecision(record, selection: selection)
                }
            }
            .onChange(of: first.key) { displayed = nil }
        }
    }

    @ViewBuilder private func actions(_ first: BusinessDecisionRecord) -> some View {
        Button {
            displayed = first
        } label: {
            Text(first.actionLabel)
        }
        .buttonStyle(.bordered)
        .accessibilityHint(Text(verbatim: first.question.question))
        if presentation.records.count > 1 {
            Menu {
                ForEach(presentation.records) { record in
                    Button { displayed = record } label: {
                        Label { Text(verbatim: record.question.question) } icon: {
                            Image(systemName: record.isPending ? "circle" : "checkmark.circle")
                        }
                    }
                }
            } label: {
                Text(presentation.pending.count > 1
                     ? .BusinessDecisions.decisionCount(presentation.pending.count)
                     : .BusinessDecisions.decisionAll)
            }
            .menuStyle(.borderlessButton).fixedSize()
        }
    }
}

struct BusinessDecisionHeading: View {
    let pending: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Label {
            Text(pending ? .BusinessDecisions.decisionRequired : .BusinessDecisions.decisionSaved)
        } icon: {
            Image(systemName: pending ? "arrow.triangle.branch" : "checkmark.circle.fill")
        }
        .foregroundStyle(pending ? (scheme == .dark ? Color.yellow : Color(red: 0.53, green: 0.28, blue: 0.03)) : Color.primary)
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
    }
}

extension BusinessDecisionRecord {
    var actionLabel: LocalizedStringResource {
        guard isPending else { return .BusinessDecisions.decisionEdit }
        return needsComparison ? .BusinessDecisions.decisionReview : .BusinessDecisions.decisionCompare
    }

    var cardMessage: String {
        if !isPending, let answer { return answer.option?.outcome ?? answer.detail ?? question.question }
        guard let text = question.business?.consequence, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return question.question }
        return text
    }
}
