import SwiftUI

/// The card and details use the same local questions, including those found by a running worker.
@MainActor struct BusinessDecisionPresentation {
    let records: [BusinessDecisionRecord]
    let saved: [BusinessDecisionRecord]
    private let pausedJobIDs: Set<UUID>

    init(row: MergeRequestBoardSnapshot.Row, monitor: TodoMonitorService) {
        let intentJobs = Set(row.intents.compactMap(\.jobID))
        pausedJobIDs = intentJobs.isEmpty ? [] : Set(monitor.assistantHandoffs.compactMap {
            intentJobs.contains($0.id) && $0.pausedForBusinessDecision ? $0.id : nil
        })
        guard row.item.isAuthored, let request = row.displayRequest, request.isOpen,
              let target = monitor.scopeTarget(projectID: row.id.projectID, iid: row.id.iid, url: request.webURL),
              monitor.settings.owns(request, username: target.username) else { records = []; saved = []; return }
        let all = monitor.settings.storedBusinessDecisions(for: target).filter { $0.evidence.request.url == request.webURL }
        records = all.filter { !$0.isContextOnly }
        saved = all.filter { !$0.isPending }
    }

    var pending: [BusinessDecisionRecord] { records.filter(\.isPending) }
    var pendingNoteIDs: Set<Int> { Set(records.filter(\.holdsWork).map(\.noteID)) }
    var primary: BusinessDecisionRecord? {
        pending.first ?? records.first { $0.deferredCheck?.requiresRetry == true }
            ?? records.first { $0.deferredCheck != nil } ?? records.first
    }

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
    var detailed = false
    @State private var displayed: BusinessDecisionRecord?

    var body: some View {
        if presentation.primary != nil || detailed && !presentation.saved.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                if detailed {
                    ForEach(presentation.pending) { question in card(question) }
                    if !presentation.saved.isEmpty {
                        SavedBusinessDecisions(records: presentation.saved, monitor: monitor) { displayed = $0 }
                    }
                } else if let first = presentation.primary {
                    card(first)
                }
            }
            .sheet(item: $displayed) { record in
                BusinessDecisionSheet(record: record, deferCheck: monitor.willDeferDecision(record), requestOptions: {
                    try await monitor.requestBusinessOptions(for: record)
                }) { record, selection in
                    try await monitor.submitBusinessDecision(record, selection: selection)
                }
            }
            .onChange(of: presentation.primary?.key ?? presentation.saved.first?.key) { displayed = nil }
        }
    }

    private func card(_ first: BusinessDecisionRecord) -> some View {
        let tint = first.isPending ? Color.orange : Color.secondary
        return VStack(alignment: .leading, spacing: 8) {
            BusinessDecisionHeading(pending: first.isPending)
            if detailed {
                Text(verbatim: first.currentQuestion.question).fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Text(verbatim: first.cardMessage)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            DecisionCheckStatus(record: first, monitor: monitor)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { actions(first) }
                VStack(alignment: .leading, spacing: 8) { actions(first) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(tint.opacity(0.3))
        }
    }

    @ViewBuilder private func actions(_ first: BusinessDecisionRecord) -> some View {
        Button {
            displayed = first
        } label: {
            Text(first.actionLabel)
        }
        .buttonStyle(.bordered)
        .accessibilityHint(Text(verbatim: first.currentQuestion.question))
        if !detailed, presentation.records.count > 1 {
            Menu {
                ForEach(presentation.records) { record in
                    Button { displayed = record } label: {
                        Label { Text(verbatim: record.currentQuestion.question) } icon: {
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

private struct DecisionCheckStatus: View {
    let record: BusinessDecisionRecord
    let monitor: TodoMonitorService
    @State private var failure: LocalizedStringResource?

    var body: some View {
        if let check = record.deferredCheck {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if check.requiresRetry {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(.BusinessDecisions.decisionPaused)
                } else if monitor.isCheckingDecision(record) {
                    ProgressView().controlSize(.small)
                    Text(.BusinessDecisions.decisionChecking)
                } else {
                    Image(systemName: "clock")
                    Text(.BusinessDecisions.decisionWaiting)
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if check.requiresRetry {
                Button(.BusinessDecisions.decisionRetry) {
                    do { try monitor.retryBusinessDecision(record) }
                    catch BusinessDecisionSubmission.Error.stale { failure = .BusinessDecisions.decisionStale }
                    catch { failure = .BusinessDecisions.decisionStoreFailed }
                }
                .buttonStyle(.bordered)
                .accessibilityHint(Text(verbatim: record.question.question))
                if let failure { Text(failure).foregroundStyle(.red) }
            }
        }
    }
}

private struct SavedBusinessDecisions: View {
    let records: [BusinessDecisionRecord]
    let monitor: TodoMonitorService
    let edit: (BusinessDecisionRecord) -> Void
    @State private var removing: BusinessDecisionRecord?
    @State private var failure: LocalizedStringResource?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(.BusinessDecisions.decisionHistory)
            } icon: { Image(systemName: "checkmark.circle") }
            .font(.headline).accessibilityAddTraits(.isHeader)
            Text(.BusinessDecisions.decisionHistoryHint).font(.callout).foregroundStyle(.secondary)
            ForEach(records) { record in
                Divider()
                entry(record)
            }
            if let failure {
                Text(failure).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        .onChange(of: records.first?.key) { removing = nil; failure = nil }
        .alert(Text(.BusinessDecisions.decisionRemoveTitle),
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { record in
            Button(.BusinessDecisions.decisionCancel, role: .cancel) { removing = nil }
                .keyboardShortcut(.defaultAction)
            Button(.BusinessDecisions.decisionRemove, role: .destructive) { remove(record) }
        } message: { record in
            Text(verbatim: record.question.question + "\n\n" + String(localized: record.isContextOnly
                ? .BusinessDecisions.decisionRemoveClosed : .BusinessDecisions.decisionRemoveOpen))
        }
    }

    private func entry(_ record: BusinessDecisionRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: record.question.question).font(.headline)
                if let option = record.answer?.option {
                    Text(verbatim: option.title).fontWeight(.medium)
                    Text(verbatim: option.outcome)
                    Text(verbatim: option.scope).foregroundStyle(.secondary)
                    if let question = option.followUpQuestion {
                        Text(verbatim: question).fontWeight(.medium).padding(.top, 3)
                    }
                }
                if let detail = record.answer?.detail { Text(verbatim: detail) }
                if record.isContextOnly {
                    Text(.BusinessDecisions.decisionResolved).font(.caption).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            DecisionCheckStatus(record: record, monitor: monitor)
            ViewThatFits(in: .horizontal) {
                HStack { actions(record) }
                VStack(alignment: .leading) { actions(record) }
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder private func actions(_ record: BusinessDecisionRecord) -> some View {
        Button(.BusinessDecisions.decisionEdit) { failure = nil; edit(record) }
            .accessibilityHint(Text(verbatim: record.question.question))
        Button(.BusinessDecisions.decisionRemove, role: .destructive) { failure = nil; removing = record }
            .accessibilityHint(Text(verbatim: record.question.question))
    }

    private func remove(_ record: BusinessDecisionRecord) {
        do { try monitor.removeBusinessDecision(record) }
        catch BusinessDecisionSubmission.Error.busy { failure = .BusinessDecisions.decisionBusy }
        catch BusinessDecisionSubmission.Error.stale { failure = .BusinessDecisions.decisionStale }
        catch { failure = .BusinessDecisions.decisionStoreFailed }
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
        if hasPreviousQuestionOnly { return currentQuestion.verifiedFacts }
        guard let text = question.business?.consequence, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return question.question }
        return text
    }
}
