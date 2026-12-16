import SwiftUI

struct CommandCenterInboxView: View {
    let monitor: TodoMonitorService
    @Environment(\.dismiss) private var dismiss
    @State private var isMarkingRead = false

    var body: some View {
        let inbox = monitor.connectedBoard.inbox
        VStack(spacing: 0) {
            header(inbox)
            Divider()
            content(inbox)
        }
        .frame(width: 760, height: 700)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            await monitor.observeConnectedDrafts()
        }

    }

    private func header(_ inbox: CommandCenterDisplayFrame.Inbox) -> some View {
        let count = inbox.items.count
        let sessions = monitor.visibleServices.map { ($0, $0.glab.accountRevision) }
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(.Board.boardInboxButton).font(.title2.weight(.semibold))
                    if count > 0 || monitor.connectedBoard.inboxState == .current {
                        Text(count, format: .number)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Text(.Board.boardInboxAccessibilityCount(count)))
                    }
                }
                if let updated = monitor.visibleServices.compactMap(\.lastRefresh).min() {
                    Text(.Board.boardInboxTodosUpdated(updated.formatted(date: .abbreviated, time: .shortened)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isMarkingRead { ProgressView().controlSize(.small) }
            Button(.Board.boardInboxMarkAllRead) {
                isMarkingRead = true
                Task {
                    defer { isMarkingRead = false }
                    for (owner, revision) in sessions where owner.sessionEnabled {
                        let items = inbox.notificationIDs.filter { $0.host == owner.glab.resolvedHost }
                        await owner.markInboxNotificationsRead(items, accountRevision: revision)
                    }
                }
            }
            .disabled(inbox.notificationIDs.isEmpty || isMarkingRead)
            Button { dismiss() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .help(Text(.Board.boardInboxClose))
                .accessibilityLabel(Text(.Board.boardInboxClose))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private func content(_ inbox: CommandCenterDisplayFrame.Inbox) -> some View {
        let refreshState = monitor.connectedBoard.inboxState
        if inbox.items.isEmpty {
            switch refreshState {
            case .syncing:
                ProgressView()
                    .accessibilityLabel(Text(.Board.boardInitialSync))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unavailable:
                refreshWarning(.Board.boardInboxUnavailable)
            case .partial:
                refreshWarning(.Board.boardServicesGithubDraftsFailed)
            case .current:
                emptyState
            }
        } else {
            if refreshState == .unavailable || refreshState == .partial {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(refreshState == .partial ? .Board.boardServicesGithubDraftsFailed : .Board.boardInboxStale)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    retryButton.buttonStyle(.bordered).controlSize(.small)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(.orange.opacity(0.08))
                Divider()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    itemSection(.Board.boardInboxTriage, symbol: "tray.2", items: inbox.triage)
                    itemSection(.Board.boardInboxAssistantJobs, symbol: "cpu", items: inbox.jobs)
                    itemSection(.Board.boardInboxUpdates, symbol: "clock.arrow.circlepath", items: inbox.updates)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
        }
    }

    private var retryButton: some View {
        HStack(spacing: 8) {
            if monitor.visibleServices.contains(where: \.isRefreshingInbox) { ProgressView().controlSize(.small) }
            Button(.Board.boardInboxRetry) { Task { await monitor.refreshConnectedServices() } }
                .disabled(monitor.visibleServices.contains(where: \.isRefreshingInbox))
        }
    }

    private func refreshWarning(_ message: LocalizedStringResource) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(message).font(.title3.weight(.medium))
            retryButton.buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
            Text(.Board.boardInboxEmptyTitle)
                .font(.title3.weight(.medium))
            Text(.Board.boardInboxEmptyMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    @ViewBuilder
    private func itemSection(
        _ title: LocalizedStringResource,
        symbol: String,
        items: [MergeRequestBoardSnapshot.OtherCard]
    ) -> some View {
        if !items.isEmpty {
            LazyVStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: symbol).foregroundStyle(.secondary)
                    Text(title).font(.headline)
                    Text(items.count, format: .number)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .accessibilityAddTraits(.isHeader)

                ForEach(items) { item in
                    card(for: item)
                }
            }
        }
    }

    @ViewBuilder
    private func card(for item: MergeRequestBoardSnapshot.OtherCard) -> some View {
        let monitor = monitor.connections?.monitor(host: item.id.host) ?? monitor
        switch item.content {
        case .completion(let completion):
            BoardMRCompletionCard(completion: completion, monitor: monitor)
        case .hiddenReview(let review, let notice):
            BoardHiddenReviewCard(review: review, notice: notice, monitor: monitor)
        case .proposal(let proposal):
            BoardMRProposalCard(proposal: proposal, monitor: monitor)
        case .todo(let todo):
            BoardTodoRow(todo: todo, monitor: monitor)
        case .job(let job):
            BoardCompactJobCard(handoff: job, monitor: monitor)
        }
    }
}
