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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var pendingRead: RemoteCard? {
        guard model.state.pending?.isInboxRead == true else { return nil }
        return model.pendingActionCard
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            GeometryReader { viewport in
                ScrollView {
                    if let cards, !cards.isEmpty {
                        inbox(cards)
                    } else {
                        placeholder
                            .frame(maxWidth: .infinity, minHeight: viewport.size.height)
                    }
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

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(.Board.boardInboxButton).font(.title2.weight(.semibold))
                if let cards, !cards.isEmpty {
                    Text(cards.count, format: .number)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 12 : 7)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(.Board.boardInboxButton))
            .accessibilityValue(cards.map { Text(.Board.boardInboxAccessibilityCount($0.count)) } ?? Text(verbatim: ""))
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .background(.quaternary, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(.Board.boardInboxClose))
        }
        .padding(.leading, 20)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
    }

    private func inbox(_ cards: [RemoteCard]) -> some View {
        var triage = [RemoteCard](), jobs = [RemoteCard](), updates = [RemoteCard]()
        for card in cards {
            if card.id.hasPrefix("mr:") || card.id.hasPrefix("todo:") { triage.append(card) }
            else if card.id.hasPrefix("job:") { jobs.append(card) }
            else if card.id.hasPrefix("completion:") { updates.append(card) }
        }
        return LazyVStack(alignment: .leading, spacing: 10) {
            if let control = pendingRead ?? model.state.board?.inboxReadCard, let action = control.actions.first {
                Button {
                    Task { await model.perform(card: control, action: action) }
                } label: {
                    RemoteActionProgressLabel(running: pendingRead != nil) {
                        if dynamicTypeSize.isAccessibilitySize {
                            Text(.Board.boardInboxMarkAllRead)
                        } else {
                            Label(.Board.boardInboxMarkAllRead, systemImage: "checkmark")
                        }
                    }
                    .frame(minHeight: 32)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.roundedRectangle(radius: 12))
                .font(.subheadline.weight(.medium))
                .modifier(RemoteActionAvailability(state: model.state))
                .padding(.top, 12)
                .accessibilityIdentifier("remote.inbox.mark-all-read")
            }
            section(.Board.boardInboxTriage, symbol: "tray.2", cards: triage)
            section(.Board.boardInboxAssistantJobs, symbol: "cpu", cards: jobs)
            section(.Board.boardInboxUpdates, symbol: "clock.arrow.circlepath", cards: updates)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringResource, symbol: String, cards: [RemoteCard]) -> some View {
        if !cards.isEmpty {
            Section {
                ForEach(cards) { card in
                    RemoteCardView(card: card, onOpen: { onOpen(card) },
                        onOpenCTA: { onOpenCTA(card, $0) },
                        actionsModel: model)
                }
            } header: {
                HStack(spacing: 8) {
                    if !dynamicTypeSize.isAccessibilitySize {
                        Image(systemName: symbol).foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    Text(title).font(.headline)
                    if cards.count != self.cards?.count {
                        Text(cards.count, format: .number)
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                .padding(.top, 12)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
        }
    }

    @ViewBuilder private var placeholder: some View {
        if cards == nil {
            RemoteDeadlineTimeline(nextChange: model.nextConnectionChange(after:)) { now in
                if model.isLoadingBoard(now: now) {
                    ProgressView().accessibilityLabel(Text(.Board.boardInitialSync))
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 32, weight: .light)).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(.Board.boardInboxUnavailable).font(.title3.weight(.medium))
                        Button(.Board.boardInboxRetry, action: onRetry)
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.roundedRectangle(radius: 12))
                            .accessibilityIdentifier("remote.inbox.retry")
                    }
                    .multilineTextAlignment(.center).padding(24)
                }
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 32, weight: .light)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(.Board.boardInboxEmptyTitle).font(.title3.weight(.medium))
                Text(.Board.boardInboxEmptyMessage).font(.callout).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center).padding(24)
        }
    }
}
