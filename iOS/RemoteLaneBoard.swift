import SwiftUI
import MergeTetherRemote

private extension RemoteLaneID {
    func fittedTitle(_ count: Int) -> some View {
        let full = countedTitle(count)
        return ViewThatFits(in: .horizontal) {
            full.fixedSize()
            switch self {
            case .own: Text(.Remote.remoteLaneMine(count))
            case .reviewed: Text(.Remote.remoteLaneReviews(count))
            default: full
            }
        }
        .monospacedDigit()
        .accessibilityLabel(full)
    }
}

struct RemoteLaneBoard<Notices: View>: View {
    let lanes: [RemoteLane]
    let singleColumn: Bool
    let onOpen: (RemoteCard) -> Void
    let onOpenCTA: (RemoteCard, RemoteCardCTA) -> Void
    let model: RemotePhoneModel
    let hiddenReviews: [RemoteCard]
    let hiddenOwn: [RemoteCard]
    var onRefresh: (() async -> Void)? = nil
    @ViewBuilder let scrollingNotices: () -> Notices
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var visibleLane: RemoteLaneID?
    @State private var dragSession = BoardDragSession<RemoteBoardOrderMove.Source>()
    @State private var filters: [RemoteLaneID: RemoteBoardLaneFilter] = [:]

    private var supportsReviewBoard: Bool {
        model.state.board?.hiddenReviews != nil || lanes.contains { $0.cards.contains { $0.boardTraits != nil } }
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 700 || singleColumn
            let showsLaneSwitch = compact && lanes.count > 1
            VStack(spacing: 8) {
                if showsLaneSwitch {
                    HStack(spacing: 8) {
                        if let lane = lanes.first(where: { $0.id == visibleLane }) ?? lanes.first {
                            if dynamicTypeSize >= .xxLarge || lanes.count > 2 {
                                lanePicker(lane)
                            } else {
                                laneSwitch
                            }
                            RemoteLaneFilterMenu(lane: lane.id, selection: filter(for: lane.id),
                                supportsReviewBoard: supportsReviewBoard)
                        }
                    }
                    .padding(.horizontal, 16)
                    .fixedSize(horizontal: false, vertical: true)
                }
                GeometryReader { area in
                    laneScroll(size: area.size, compact: compact, showsLaneHeader: !showsLaneSwitch)
                }
            }
        }
        .onChange(of: lanes.map(\.id)) { _, latest in
            if let visibleLane, !latest.contains(visibleLane) { self.visibleLane = latest.first }
        }
        .onChange(of: model.state.board?.account) { _, _ in resetFilters() }
        .onChange(of: supportsReviewBoard) { _, _ in resetFilters() }
    }

    private func resetFilters() {
        filters = [:]
        dragSession.finish()
    }

    private func visibleCount(in lane: RemoteLane) -> Int {
        guard let filter = filters[lane.id], filter.isActive else { return lane.cards.count }
        return lane.cards.count(where: filter.matches)
    }

    private func selectLane(_ lane: RemoteLaneID) {
        withAnimation(reduceMotion ? nil : .default) { visibleLane = lane }
    }

    private func lanePicker(_ current: RemoteLane) -> some View {
        let count = visibleCount(in: current)
        return Menu {
            Picker(selection: Binding(get: { current.id }, set: { selectLane($0) })) {
                ForEach(lanes) { lane in
                    lane.id.countedTitle(visibleCount(in: lane)).tag(lane.id)
                }
            } label: { Text(.Board.boardTitle) }
        } label: {
            HStack(spacing: 8) {
                current.id.fittedTitle(count)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down").imageScale(.small)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .frame(minHeight: 44)
            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        }
        .accessibilityLabel(current.id.countedTitle(count))
        .accessibilityIdentifier("remote.lane.picker")
    }

    private var laneSwitch: some View {
        let selectedLane = visibleLane ?? lanes.first?.id
        return HStack(spacing: 8) {
            ForEach(lanes) { lane in
                let selected = lane.id == selectedLane
                let visibleCount = visibleCount(in: lane)
                Button {
                    selectLane(lane.id)
                } label: {
                    lane.id.countedTitle(visibleCount)
                        .font(.subheadline.weight(selected ? .bold : .medium))
                        .monospacedDigit()
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
                        .background(selected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.07),
                                    in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(lane.id.countedTitle(visibleCount))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("remote.lane.switch.\(lane.id.rawValue)")
            }
        }
    }

    private func filter(for lane: RemoteLaneID) -> Binding<RemoteBoardLaneFilter> {
        Binding(get: { filters[lane] ?? .init() }, set: {
            filters[lane] = $0
            dragSession.finish()
        })
    }

    private func laneScroll(size: CGSize, compact: Bool, showsLaneHeader: Bool) -> some View {
        let contentWidth = max(1, size.width - 32)
        let columnWidth = lanes.count > 1 ? (contentWidth - 14) / 2 : contentWidth
        let laneWidth = compact ? contentWidth : min(540, columnWidth)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 14) {
                ForEach(lanes) { lane in
                    RemoteLaneView(lane: lane, showsHeader: showsLaneHeader, onOpen: onOpen, onOpenCTA: onOpenCTA,
                        model: model, dragSession: dragSession, filter: filter(for: lane.id), supportsReviewBoard: supportsReviewBoard,
                        hiddenCards: lane.id == .own ? hiddenOwn : lane.id == .reviewed ? hiddenReviews : [],
                        onRefresh: onRefresh, scrollingNotices: scrollingNotices)
                        .frame(width: laneWidth, height: max(1, size.height - 12))
                        .id(lane.id)
                }
            }
            .scrollTargetLayout()
            .frame(minWidth: contentWidth)
            .padding(.bottom, 12)
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $visibleLane, anchor: .leading)
    }
}

private struct RemoteLaneView<Notices: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let lane: RemoteLane
    let showsHeader: Bool
    let onOpen: (RemoteCard) -> Void
    let onOpenCTA: (RemoteCard, RemoteCardCTA) -> Void
    let model: RemotePhoneModel
    let dragSession: BoardDragSession<RemoteBoardOrderMove.Source>
    @Binding var filter: RemoteBoardLaneFilter
    let supportsReviewBoard: Bool
    let hiddenCards: [RemoteCard]
    @State private var hiddenExpanded = false
    var onRefresh: (() async -> Void)? = nil
    @ViewBuilder let scrollingNotices: () -> Notices

    var body: some View {
        let cards = filter.isActive ? lane.cards.filter(filter.matches) : lane.cards
        VStack(alignment: .leading, spacing: 16) {
            if showsHeader {
                HStack(spacing: 12) {
                    lane.id.fittedTitle(cards.count).font(.headline)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("remote.lane.header.\(lane.id.rawValue)")
                    RemoteLaneFilterMenu(lane: lane.id, selection: $filter, supportsReviewBoard: supportsReviewBoard)
                }
            }
            GeometryReader { viewport in
                ScrollView(showsIndicators: false) {
                    laneCards(cards)
                        .frame(minHeight: viewport.size.height, alignment: .top)
                        .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.12), value: cards.map(\.dependencies))
                        .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.12), value: cards.map(\.id))
                }
                .scrollBounceBehavior(.always, axes: .vertical)
                .refreshable { await onRefresh?() }
            }
        }
        .padding(14)
        .background(Color.secondary.opacity(0.045), in: RoundedRectangle(cornerRadius: 22))
        .accessibilityIdentifier("remote.lane.\(lane.id.rawValue)")
        .onChange(of: model.state.board?.hostSession) { _, _ in hiddenExpanded = false }
    }

    private func laneCards(_ cards: [RemoteCard]) -> some View {
        let inactiveCount = cards.count(where: isInactive)
        let firstInactive = cards.firstIndex(where: isInactive)
        let manualSection = ManualBoardSection(
            hasAutomation: cards.contains { $0.orderGroup?.automationEnabled == true },
            hasPromotedReview: cards.contains { $0.orderGroup?.automationEnabled == false && !isInactive($0) })
        let cardPositions = positions(in: cards)
        return LazyVStack(spacing: 0) {
            scrollingNotices()
            if cards.isEmpty && (hiddenCards.isEmpty || filter.isActive) {
                Text(filter.isActive ? .Board.boardFiltersEmpty : .Remote.remoteEmpty)
                    .foregroundStyle(.secondary).padding(.top, 30)
            }
            ForEach(cardPositions, id: \.id) { position in
                let index = position.index
                let card = cards[index]
                VStack(spacing: 0) {
                    if index == firstInactive {
                        sectionHeading(.BoardActivity.inactiveSection(inactiveCount), anchor: card)
                    } else if card.orderGroup != nil, !isInactive(card),
                              index == 0 || cards[index - 1].orderGroup == nil || isInactive(cards[index - 1]) {
                        sectionHeading(manualSection.title, anchor: card)
                    }
                    boardCard(card)
                }
            }
            if let last = cards.last, last.orderGroup != nil {
                Spacer(minLength: 16)
                    .frame(maxWidth: .infinity)
                    .modifier(dropTarget(at: last.id, fixedInsertion: .after))
            }
            if !hiddenCards.isEmpty {
                Button {
                    withAnimation(reduceMotion ? nil : .default) { hiddenExpanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: hiddenExpanded ? "chevron.down" : "chevron.right")
                            .accessibilityHidden(true)
                        Text(.BoardActivity.hiddenSection(hiddenCards.count)).monospacedDigit().layoutPriority(1)
                        Rectangle().fill(.secondary.opacity(0.2)).frame(height: 1).accessibilityHidden(true)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
                .accessibilityValue(Text(hiddenExpanded ? .RemoteCardActions.remoteCardActionsSectionExpanded
                    : .RemoteCardActions.remoteCardActionsSectionCollapsed))
                .accessibilityIdentifier("remote.\(lane.id.rawValue).hidden")
                if hiddenExpanded {
                    ForEach(positions(in: hiddenCards), id: \.id) { position in
                        RemoteHiddenReviewCard(card: hiddenCards[position.index], model: model, isOwn: lane.id == .own)
                            .padding(.vertical, 6)
                    }
                }
            }
        }
    }

    private func positions(in cards: [RemoteCard]) -> [(index: Int, id: RemoteCard.ID)] {
        cards.indices.map { (index: $0, id: cards[$0].id) }
    }

    private func isInactive(_ card: RemoteCard) -> Bool {
        card.boardTraits?.isInactive ?? (card.orderGroup?.automationEnabled == false)
    }

    private func sectionHeading(_ title: LocalizedStringResource, anchor: RemoteCard) -> some View {
        Text(title).font(.caption.weight(.medium)).monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
            .padding(.vertical, 6)
            .modifier(dropTarget(at: anchor.id, fixedInsertion: .before))
    }

    @ViewBuilder private func boardCard(_ card: RemoteCard) -> some View {
        let source = model.state.canAct() ? model.state.board?.orderSource(for: card) : nil
        let content = RemoteCardView(card: card, onOpen: { onOpen(card) }, onOpenCTA: { onOpenCTA(card, $0) },
            actionsModel: model)
        if let source {
            content.modifier(RemoteBoardOrderDrag(source: source, session: dragSession))
                .padding(.vertical, 6)
                .modifier(dropTarget(at: card.id))
        } else {
            content.padding(.vertical, 6)
        }
    }

    private func dropTarget(at anchor: String, fixedInsertion: BoardOrderInsertion? = nil) -> BoardInsertionDrop {
        func orderMove(_ insertion: BoardOrderInsertion) -> RemoteBoardOrderMove? {
            guard let source = dragSession.source, model.state.canAct() else { return nil }
            return model.state.board?.orderMove(from: source, beside: anchor, insertion: insertion)
        }
        return .init(type: RemoteBoardOrderDrag.type, fixedInsertion: fixedInsertion, allows: { orderMove($0) != nil }, move: {
            guard let move = orderMove($0) else { return false }
            dragSession.finish()
            Task { await model.moveBoardCard(move) }
            return true
        })
    }
}

private struct RemoteLaneFilterMenu: View {
    let lane: RemoteLaneID
    @Binding var selection: RemoteBoardLaneFilter
    let supportsReviewBoard: Bool

    var body: some View {
        Menu {
            Button(.Board.boardFiltersAll) { selection = .init() }
                .disabled(!selection.isActive)
            Section {
                Toggle(isOn: membership(.needsAttention, in: $selection.cards)) {
                    Text(.CommandCenter.commandCenterStatusAttention)
                }
                if lane == .reviewed, supportsReviewBoard {
                    Toggle(isOn: membership(.new, in: $selection.cards)) { Text(.Board.boardReviewAssignmentNew) }
                }
                Toggle(isOn: membership(.pinned, in: $selection.cards)) { Text(.Board.boardFiltersPinned) }
            } header: { Text(.Board.boardFiltersCards) }
            if supportsReviewBoard {
                Section {
                    Toggle(isOn: membership(.regular, in: $selection.sections)) { Text(.Board.boardFiltersRegular) }
                    Toggle(isOn: membership(.inactive, in: $selection.sections)) { Text(.Board.boardFiltersInactive) }
                } header: { Text(.Board.boardFiltersSections) }
            }
        } label: {
            Image(systemName: selection.isActive
                ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .foregroundStyle(selection.isActive ? Color.accentColor : Color.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .menuActionDismissBehavior(.disabled)
        .accessibilityLabel(Text(.Board.boardFiltersTitle))
        .accessibilityValue(Text(selection.isActive ? .Board.boardFiltersActive : .Board.boardFiltersAll))
        .accessibilityIdentifier("remote.lane.filters.\(lane.rawValue)")
    }

    private func membership<Value: Hashable>(_ value: Value, in values: Binding<Set<Value>>) -> Binding<Bool> {
        Binding {
            values.wrappedValue.contains(value)
        } set: { enabled in
            if enabled { values.wrappedValue.insert(value) }
            else { values.wrappedValue.remove(value) }
        }
    }
}
