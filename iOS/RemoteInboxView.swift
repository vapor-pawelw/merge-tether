import SwiftUI
import MergeTetherRemote

struct RemoteInboxView: View {
    let cards: [RemoteCard]?
    let onRetry: () -> Void
    let onOpen: (RemoteCard) -> Void
    let onOpenCTA: (RemoteCard, RemoteCardCTA) -> Void
    let model: RemotePhoneModel
    var onRefresh: (() async -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    private var triageCards: [RemoteCard] {
        cards?.filter { $0.id.hasPrefix("mr:") || $0.id.hasPrefix("todo:") } ?? []
    }
    private var jobCards: [RemoteCard] { cards?.filter { $0.id.hasPrefix("job:") } ?? [] }
    private var updateCards: [RemoteCard] { cards?.filter { $0.id.hasPrefix("completion:") } ?? [] }
    private var pendingRead: RemoteCard? {
        guard model.state.pending?.isInboxRead == true else { return nil }
        return model.pendingActionCard
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(.Board.boardInboxButton).font(.title2.weight(.semibold))
                    if let cards {
                        Text(.Board.boardInboxAccessibilityCount(cards.count))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(.Board.boardInboxClose))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            if let control = pendingRead ?? model.state.board?.inboxReadCard, let action = control.actions.first {
                Button {
                    Task { await model.perform(card: control, action: action) }
                } label: {
                    RemoteActionProgressLabel(running: pendingRead != nil) {
                        Label(.Board.boardInboxMarkAllRead, systemImage: "checkmark")
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .modifier(RemoteActionAvailability(state: model.state))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
                .accessibilityIdentifier("remote.inbox.mark-all-read")
            }
            Divider()

            if cards == nil {
                RemoteDeadlineTimeline(nextChange: model.nextConnectionChange(after:)) { now in
                    if model.isLoadingBoard(now: now) {
                        ProgressView()
                            .accessibilityLabel(Text(.Board.boardInitialSync))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        unavailableState
                    }
                }
            } else if cards?.isEmpty == true {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 32, weight: .light)).foregroundStyle(.secondary)
                    Text(.Board.boardInboxEmptyTitle).font(.title3.weight(.medium))
                    Text(.Board.boardInboxEmptyMessage)
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        section(.Board.boardInboxTriage, symbol: "tray.2", cards: triageCards)
                        section(.Board.boardInboxAssistantJobs, symbol: "cpu", cards: jobCards)
                        section(.Board.boardInboxUpdates, symbol: "clock.arrow.circlepath", cards: updateCards)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
                .scrollBounceBehavior(.always, axes: .vertical)
                .refreshable { await onRefresh?() }
            }
        }
        .background(.background)
        .safeAreaInset(edge: .bottom) { RemoteRestoredActionNotice(model: model) }
        .alert(Text(model.resultTitle), isPresented: Binding(
            get: { model.foregroundActionResult != nil },
            set: { if !$0, model.foregroundActionResult != nil { model.state.acknowledgeResult() } }
        )) {
            Button(.Remote.remoteClose) { model.state.acknowledgeResult() }
        }
    }

    private var unavailableState: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32, weight: .light)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(.Board.boardInboxUnavailable).font(.title3.weight(.medium))
            Button(.Board.boardInboxRetry, action: onRetry)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("remote.inbox.retry")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringResource, symbol: String, cards: [RemoteCard]) -> some View {
        if !cards.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: symbol).foregroundStyle(.secondary)
                    Text(title).font(.headline)
                    Text(cards.count, format: .number)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .accessibilityAddTraits(.isHeader)
                ForEach(cards) { card in
                    RemoteCardView(card: card, onOpen: { onOpen(card) },
                        onOpenCTA: { onOpenCTA(card, $0) },
                        actionsModel: model)
                }
            }
        }
    }
}
