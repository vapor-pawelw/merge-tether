import SwiftUI
import MergeTetherRemote

struct RemoteBusinessDecisionButton: View {
    let model: RemotePhoneModel
    let card: RemoteCard
    let summary: RemoteBusinessDecisions
    @State private var target: RemoteBusinessDecisionTarget?

    private var title: LocalizedStringResource {
        if summary.pending > 1 { return .BusinessDecisions.decisionCount(summary.pending) }
        if summary.total > 1 { return .BusinessDecisions.decisionAll }
        switch summary.state {
        case .compare: return .BusinessDecisions.decisionCompare
        case .review: return .BusinessDecisions.decisionReview
        default: return .BusinessDecisions.decisionHistory
        }
    }

    var body: some View {
        Button {
            target = model.decisionTarget(for: card)
        } label: {
            Label {
                Text(title).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: summary.pending > 0 ? "arrow.triangle.branch" : "checkmark.circle")
            }
            .frame(maxWidth: .infinity, minHeight: 30)
        }
        .buttonStyle(.borderedProminent)
        .modifier(RemoteActionAvailability(state: model.state))
        .disabled(!model.supportsBusinessDecisions)
        .accessibilityIdentifier("remote.decisions.\(card.id)")
        .sheet(item: $target) { target in
            RemoteBusinessDecisionsView(model: model, target: target)
        }
    }
}

private struct RemoteBusinessDecisionsView: View {
    typealias Entry = BusinessDecisionDocument.Entry
    let model: RemotePhoneModel
    let target: RemoteBusinessDecisionTarget
    @Environment(\.dismiss) private var dismiss
    @State private var document: BusinessDecisionDocument?
    @State private var editing: Entry?
    @State private var removing: Entry?
    @State private var failure: LocalizedStringResource?
    @State private var working = false

    var body: some View {
        Group {
            if let document, document.entries.count == 1, let first = document.entries.first, first.isPending {
                editor(first)
            } else {
                NavigationStack {
                    if let document {
                        decisions(document)
                            .navigationTitle(Text(document.entries.contains(where: \.isPending)
                                ? .BusinessDecisions.decisionAll : .BusinessDecisions.decisionHistory))
                    } else if let failure {
                        ContentUnavailableView {
                            Label(failure, systemImage: "exclamationmark.triangle")
                        } actions: {
                            Button(.RemoteDetail.remoteDetailReloadDecisions) { Task { await load() } }
                        }
                    } else {
                        ProgressView()
                    }
                }
                .overlay { if working { ProgressView().controlSize(.large) } }
                .interactiveDismissDisabled(working)
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .task { await load() }
        .onChange(of: model.state.board?.cards.first { $0.id == target.cardID }?.businessDecisions) { old, current in
            guard old != current, current != nil, editing == nil, !working,
                  let document, document.entries.count > 1 || document.entries.first?.isPending == false else { return }
            Task { await load() }
        }
        .onChange(of: model.state.board?.hostSession) { _, session in
            if session != target.hostSession { dismiss() }
        }
        .onChange(of: model.state.board?.account) { _, account in
            if account != target.account { dismiss() }
        }
    }

    private func decisions(_ document: BusinessDecisionDocument) -> some View {
        let pending = document.entries.filter(\.isPending)
        let saved = document.entries.filter { !$0.isPending }
        return List {
            if let failure { Text(failure).foregroundStyle(.orange) }
            if !pending.isEmpty {
                Section {
                    ForEach(pending) { entry in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(verbatim: entry.currentQuestion.question).font(.headline)
                            if let impact = entry.currentQuestion.business?.consequence, !impact.isEmpty {
                                Text(verbatim: impact).foregroundStyle(.secondary)
                            }
                            Button(entry.needsComparison ? .BusinessDecisions.decisionReview : .BusinessDecisions.decisionCompare) {
                                editing = entry
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 6)
                    }
                } header: { Text(.BusinessDecisions.decisionRequired) }
            }
            if !saved.isEmpty {
                Section {
                    Text(.BusinessDecisions.decisionHistoryHint).font(.callout).foregroundStyle(.secondary)
                    ForEach(saved) { entry in savedDecision(entry) }
                } header: {
                    if !pending.isEmpty { Text(.BusinessDecisions.decisionHistory) }
                }
            }
        }
        .disabled(working)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(.RemoteDetail.remoteDetailCloseDecisions) { dismiss() }.disabled(working)
            }
        }
        .sheet(item: $editing, onDismiss: { Task { await load() } }) { entry in editor(entry) }
        .alert(Text(.BusinessDecisions.decisionRemoveTitle),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing) { entry in
            Button(.BusinessDecisions.decisionCancel, role: .cancel) {}
            Button(.BusinessDecisions.decisionRemove, role: .destructive) { change(entry, .remove) }
        } message: { entry in
            Text(verbatim: entry.question.question + "\n\n" + String(localized: entry.isContextOnly
                ? .BusinessDecisions.decisionRemoveClosed : .BusinessDecisions.decisionRemoveOpen))
        }
    }

    private func savedDecision(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: entry.question.question).font(.headline)
            if let option = entry.answer?.option {
                Text(verbatim: option.title).fontWeight(.medium)
                Text(verbatim: option.outcome)
                Text(verbatim: option.scope).foregroundStyle(.secondary)
                if let question = option.followUpQuestion { Text(verbatim: question).fontWeight(.medium) }
            }
            if let answer = entry.answer?.detail { Text(verbatim: answer).textSelection(.enabled) }
            if entry.isContextOnly {
                Text(.BusinessDecisions.decisionResolved).font(.callout).foregroundStyle(.secondary)
            }
            switch entry.state {
            case .paused:
                Label(.BusinessDecisions.decisionPaused, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Button(.BusinessDecisions.decisionRetry) { change(entry, .retry) }
                    .buttonStyle(.borderedProminent)
            case .checking: Label(.BusinessDecisions.decisionChecking, systemImage: "hourglass")
            case .waiting: Label(.BusinessDecisions.decisionWaiting, systemImage: "clock")
            default: EmptyView()
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions(entry) }
                VStack(alignment: .leading) { actions(entry) }
            }
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private func actions(_ entry: Entry) -> some View {
        Button(.BusinessDecisions.decisionEdit) { editing = entry }
            .accessibilityIdentifier("remote.decisions.edit")
        Button(.BusinessDecisions.decisionRemove, role: .destructive) { removing = entry }
            .accessibilityIdentifier("remote.decisions.remove")
    }

    private func editor(_ entry: Entry) -> some View {
        BusinessDecisionSheet(record: entry, requestOptions: {
            let comparison = try await perform(.init(recordID: entry.id, operation: .compare))
            let updated = try await read(comparisonID: comparison.id)
            guard let replacement = updated.entries.first(where: { $0.noteID == entry.noteID }),
                  replacement.id != entry.id, replacement.state == .compare else { throw BusinessDecision.SubmissionError.stale }
            document = updated
            await model.refresh(force: true)
            return replacement
        }) { current, selection, confirmation in
            guard let change = current.save(selection, confirmation: confirmation) else {
                throw BusinessDecision.SubmissionError.incomplete
            }
            let latest = try await read()
            guard latest.revision == document?.revision, latest.entries.contains(where: { $0.id == current.id })
            else { throw BusinessDecision.SubmissionError.stale }
            if let id = latest.activityID, confirmation?.activity.id != id { throw BusinessDecision.Activity(id: id) }
            _ = try await perform(change)
        }
    }

    private func read(comparisonID: UUID? = nil) async throws -> BusinessDecisionDocument {
        while !Task.isCancelled {
            let result = await model.readBusinessDecisions(target, comparisonID: comparisonID)
            switch result.status {
            case .current:
                guard let data = result.data else { throw BusinessDecision.SubmissionError.stale }
                return try BusinessDecisionDocument.decode(data, for: target)
            case .comparing where comparisonID != nil:
                try await Task.sleep(for: .seconds(2))
            case .busy: throw BusinessDecision.SubmissionError.busy
            case .noOptions: throw BusinessDecision.SubmissionError.noOptions
            case .failed: throw BusinessDecision.SubmissionError.comparisonUnavailable
            default: throw BusinessDecision.SubmissionError.stale
            }
        }
        throw CancellationError()
    }

    private func load() async {
        failure = nil
        do {
            let updated = try await read()
            if !Task.isCancelled { document = updated }
        } catch {
            if !Task.isCancelled { failure = .RemoteDetail.remoteDetailDecisionReadFailed }
        }
    }

    private func perform(_ change: RemoteBusinessDecisionChange) async throws -> RemoteCommandResult {
        guard let revision = document?.revision,
              let result = await model.applyBusinessDecision(change, to: target, revision: revision)
        else { throw BusinessDecision.SubmissionError.stale }
        switch result.status {
        case .completed: return result
        case .changed: throw BusinessDecision.SubmissionError.stale
        default: throw BusinessDecision.SubmissionError.unavailable
        }
    }

    private func change(_ entry: Entry, _ operation: RemoteBusinessDecisionChange.Operation) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            do {
                _ = try await perform(.init(recordID: entry.id, operation: operation))
                if entry.isContextOnly, document?.entries.count == 1 { dismiss() }
                else { await load() }
            } catch BusinessDecision.SubmissionError.stale { failure = .BusinessDecisions.decisionStale }
            catch { failure = .BusinessDecisions.decisionStoreFailed }
        }
    }
}
