import AppKit
import MergeTetherRemote
import SwiftUI

struct CommandCenterBoardView: View {
    let monitor: TodoMonitorService
    let board: ConnectedBoard
    var refreshState: BoardRefreshState = .current
    @Binding var questionMergeRequest: URL?
    private var dimUnverifiedContent: Bool { refreshState != .current }
    private static let boardLeadingInset: CGFloat = 10
    private static let laneScrollerGutter: CGFloat = 18

    private enum Lane: Hashable {
        case own, reviewing

        var title: LocalizedStringResource {
            self == .own ? .Board.boardLaneOwn : .Board.boardLaneReviewing
        }

        var symbol: String { self == .own ? "arrow.triangle.pull" : "text.magnifyingglass" }

        var cardFilters: [MRBoardLaneFilter.Card] {
            switch self {
            case .own: [.needsAttention, .pinned]
            case .reviewing: [.needsAttention, .new, .pinned]
            }
        }
    }

    private struct Selection: Identifiable {
        let item: MergeRequestAttentionMonitor.Item
        let section: CommandCenterMRDetailSection
        let account: GlabService.AuthedHost?
        var id: URL { item.url }
    }
    struct PreviewSelection: Identifiable {
        enum Detail {
            case cached(isLoading: Bool)
            case live(MergeRequestAttentionMonitor.Item)
        }

        let card: BoardLaunchSnapshot.Card
        let account: BoardLaunchSnapshot.Account
        let section: CommandCenterMRDetailSection
        var id: URL { card.url }

        func detail(refreshState: BoardRefreshState, currentAccount: BoardSourceAccount?,
                    board: @autoclosure () -> MergeRequestBoardSnapshot) -> Detail {
            guard refreshState == .current, let currentAccount, account.matches(currentAccount) else {
                return .cached(isLoading: refreshState == .syncing)
            }
            let current = board()
            let row = (current.own + current.reviewed + current.otherMergeRequests)
                .first { $0.id == card.requestID && $0.displayURL == card.url }
            return row.map { .live($0.item) } ?? .cached(isLoading: false)
        }
    }
    enum LaneEntry: Identifiable {
        enum ID: Hashable {
            case card(MergeRequestAttentionMonitor.Item.ID)
            case hiddenCard(MRAutomationScope.Target, hideID: UUID?)
            case manualSection(ManualBoardSection, startingAt: MergeRequestAttentionMonitor.Item.ID)
            case automationOff, hidden
        }

        case card(MergeRequestBoardSnapshot.Row, startsDrafts: Bool)
        case manualSection(ManualBoardSection, startingAt: MergeRequestAttentionMonitor.Item.ID)
        case automationOff(count: Int, attentionCount: Int)
        case hidden(count: Int)
        case hiddenCard(HiddenReview)

        var id: ID {
            switch self {
            case let .card(row, _): .card(row.id)
            case let .manualSection(section, firstCardID): .manualSection(section, startingAt: firstCardID)
            case .automationOff: .automationOff
            case .hidden: .hidden
            case let .hiddenCard(review): .hiddenCard(review.target, hideID: review.hideID)
            }
        }
    }
    private struct ScopedLaneID: Hashable {
        let entry: LaneEntry.ID
        let url: URL?
    }
    private enum PreviewEntryID: Hashable {
        case card(URL), manualSection(URL), automationOff
    }
    @State private var selected: Selection?
    @State private var previewSelected: PreviewSelection?
    @State private var showingAdd = false
    @State private var compactLane: Lane = .own
    @FocusState private var focusedLane: Lane?
    @State private var laneFilters: [Lane: MRBoardLaneFilter] = [:]
    @State private var expandedHiddenLanes: Set<Lane> = []
    @State private var dragSession = BoardDragSession<BoardCardDrag>()
    @State private var launchSnapshot: BoardLaunchSnapshot?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var launchCards = ObservedPresentationCache<LaunchCards>()

    private struct LaunchCards: Equatable {
        let own: [BoardLaunchSnapshot.Card]
        let reviewing: [BoardLaunchSnapshot.Card]
        let hiddenOwn: [BoardLaunchSnapshot.Card]
        let hiddenReviewing: [BoardLaunchSnapshot.Card]
    }

    private struct Capture: Equatable {
        let accounts: [BoardLaunchSnapshot.Account]
        let cardsRevision: UInt64
        let filter: CodeHost?
        let reviewingSelected: Bool
        let laneFilters: [Lane: MRBoardLaneFilter]
        let expandedHiddenLanes: Set<Lane>
    }

    private func accepts(_ snapshot: BoardLaunchSnapshot) -> Bool {
        guard monitor.settings.onboardingCompleted, snapshot.filter == monitor.settings.codeHostFilter,
              !snapshot.accounts.isEmpty else { return false }
        return snapshot.accounts.allSatisfy { Self.acceptsAccount($0, monitor: monitor) }
    }

    private static func acceptsAccount(_ saved: BoardLaunchSnapshot.Account, monitor: TodoMonitorService) -> Bool {
        guard let owner = monitor.enabledServices.first(where: { $0.provider == saved.provider }),
              owner.glab.resolvedHost == saved.host,
              monitor.settings.boardSources(for: saved.sourceAccount) == saved.sources
        else { return false }
        if let current = owner.glab.boardAccount { return saved.matches(current) }
        let status = owner.glab.authStatus
        return (status == .unknown || status == .authenticated)
            && owner.glab.currentUsername.map { $0 == saved.username } != false
            && owner.lastError != .notAuthenticated && owner.lastError != .cliNotInstalled
    }

    private var cachedBoard: BoardLaunchSnapshot? {
        guard refreshState != .current, let launchSnapshot, accepts(launchSnapshot) else { return nil }
        return launchSnapshot
    }

    private func capture() -> Capture? {
        guard refreshState == .current, monitor.settings.onboardingCompleted else { return nil }
        let owners = monitor.visibleServices
        let records = owners.compactMap { owner -> BoardLaunchSnapshot.Account? in
            guard !owner.isRefreshingInbox, owner.boardRefreshState == .current,
                  let account = owner.glab.boardAccount else { return nil }
            return .init(provider: account.provider, host: account.host, username: account.username,
                         userID: account.userID, sources: monitor.settings.boardSources(for: account))
        }
        guard !records.isEmpty, records.count == owners.count else { return nil }
        return .init(accounts: records, cardsRevision: launchCards.revision, filter: monitor.settings.codeHostFilter,
            reviewingSelected: compactLane == .reviewing, laneFilters: laneFilters,
            expandedHiddenLanes: expandedHiddenLanes)
    }

    private func account(_ owner: TodoMonitorService) -> GlabService.AuthedHost? {
        guard let host = owner.glab.resolvedHost, let username = owner.glab.currentUsername else { return nil }
        return .init(host: host, username: username)
    }

    private func owner(_ row: MergeRequestBoardSnapshot.Row) -> TodoMonitorService {
        monitor.session(for: row.displayURL) ?? monitor
    }

    private var accounts: [GitLabAccountSession] {
        monitor.visibleServices.compactMap { service in
            guard let identity = account(service) else { return nil }
            return .init(host: identity.host, username: identity.username, revision: service.glab.accountRevision)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 900
            let laneCount: CGFloat = compact ? 1 : 2
            let contentWidth = max(320, (geometry.size.width - Self.boardLeadingInset) / laneCount - Self.laneScrollerGutter)
            let capture = capture()
            let detailWidth = max(1, geometry.size.width - 24)
            // Keep the sheet presenter alive when the lanes replace the cached board.
            ZStack {
                HStack(alignment: .top, spacing: 0) {
                    if compact {
                        lane(compactLane, contentWidth: contentWidth, leadingInset: Self.boardLeadingInset, compact: true)
                    } else {
                        lane(.own, contentWidth: contentWidth, leadingInset: Self.boardLeadingInset)
                        lane(.reviewing, contentWidth: contentWidth, leadingInset: 0)
                    }
                }
                .id(cachedBoard == nil ? accounts : [])
                .padding(.vertical, 14)
            }
            .sheet(item: $selected) { selection in
                DetailSheet(section: selection.section, availableWidth: detailWidth) {
                    if let owner = monitor.session(for: selection.item.url), selection.account == account(owner) {
                        CommandCenterMRDetail(item: selection.item, monitor: owner, initialSection: selection.section)
                            .id(selection.id)
                    }
                }
            }
            .sheet(item: $previewSelected) { selection in
                PreviewDetailSheet(selection: selection, monitor: monitor, availableWidth: detailWidth)
            }
            .task(id: capture, priority: .utility) {
                guard let capture else { return }
                await saveLaunchSnapshot(capture)
            }
        }
        .background(Color(white: colorScheme == .dark ? 0.095 : 0.99))
        .sheet(isPresented: $showingAdd) { CommandCenterAddMergeRequestView(monitor: monitor) }
        .onChange(of: questionMergeRequest) { _, url in
            guard let url else { return }
            questionMergeRequest = nil
            if let row = (board.own + board.reviewed + board.otherMergeRequests).first(where: { $0.displayURL == url }) {
                selected = Selection(item: row.item, section: .overview, account: account(owner(row)))
            }
        }
        .onChange(of: accounts) { old, _ in
            selected = nil
            if let previewSelected, !Self.acceptsAccount(previewSelected.account, monitor: monitor) {
                self.previewSelected = nil
            }
            if launchSnapshot.map({ accepts($0) }) != true && (!old.isEmpty || launchSnapshot != nil) {
                laneFilters.removeAll()
                expandedHiddenLanes.removeAll()
            }
            dragSession.finish()
        }
        .onChange(of: refreshState) { _, state in
            if state == .current { launchSnapshot = nil }
        }
        .task {
            guard let snapshot = await BoardLaunchSnapshotStore.shared.load(), refreshState != .current,
                  accepts(snapshot) else { return }
            launchSnapshot = snapshot
            laneFilters = [.own: snapshot.own.filters.selection, .reviewing: snapshot.reviewing.filters.selection]
            expandedHiddenLanes = []
            if snapshot.own.hiddenExpanded { expandedHiddenLanes.insert(.own) }
            if snapshot.reviewing.hiddenExpanded { expandedHiddenLanes.insert(.reviewing) }
            compactLane = snapshot.reviewingSelected ? .reviewing : .own
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if (notification.object as? NSWindow)?.identifier?.rawValue == "main" {
                selected = nil
                previewSelected = nil
            }
        }
        .task(id: monitor.boardServices.map(\.provider)) {
            await monitor.observeConnectedDrafts()
        }
    }

    private struct DetailSheet<Content: View>: View {
        let section: CommandCenterMRDetailSection
        let availableWidth: CGFloat
        @ViewBuilder let content: () -> Content
        @Environment(\.dismiss) private var dismiss
        @State private var detailPopoverPresented = false

        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Text(section.title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    Spacer()
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                        .keyboardShortcut(.cancelAction)
                        .disabled(detailPopoverPresented)
                        .accessibilityLabel(Text(.CommandCenter.commandCenterClose))
                }
                .padding(.horizontal, 20).padding(.vertical, 10)
                Divider()
                content()
            }
            .frame(minWidth: min(700, availableWidth), idealWidth: min(820, availableWidth), maxWidth: availableWidth,
                   minHeight: 600, idealHeight: 780)
            .interactiveDismissDisabled(detailPopoverPresented)
            .onPreferenceChange(BoardDetailPopoverPresentedKey.self) { detailPopoverPresented = $0 }
        }
    }

    private struct PreviewDetailSheet: View {
        let selection: PreviewSelection
        let monitor: TodoMonitorService
        let availableWidth: CGFloat

        var body: some View {
            DetailSheet(section: selection.section, availableWidth: availableWidth) {
                if CommandCenterBoardView.acceptsAccount(selection.account, monitor: monitor),
                   let owner = monitor.session(for: selection.card.url) {
                    switch selection.detail(refreshState: owner.boardRefreshState,
                                            currentAccount: owner.glab.boardAccount, board: owner.boardSnapshot) {
                    case .live(let item):
                        CommandCenterMRDetail(item: item, monitor: owner, initialSection: selection.section)
                            .id(selection.id)
                    case .cached(let isLoading):
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                HStack(spacing: 8) {
                                    if isLoading { ProgressView().controlSize(.small).accessibilityHidden(true) }
                                    Text(isLoading ? .Board.boardLoadingDetails : .Board.boardCurrentDetailsUnavailable)
                                }
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                BoardLaunchCard(card: selection.card)
                                Link(destination: selection.card.url) {
                                    Label(.CommandCenter.commandCenterOpenGitLab, systemImage: "arrow.up.right.square")
                                }
                            }
                            .padding(24)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func card(_ row: MergeRequestBoardSnapshot.Row, removable: Bool,
                                   neighbors: BoardCardDrag.Neighbors?) -> some View {
        let monitor = owner(row)
        let moveButtons: BoardCardMoveButtons? = if let entry = row.manualOrderEntry, let neighbors, monitor.boardRefreshState == .current {
            .init(drag: .init(entry: entry, accountRevision: monitor.glab.accountRevision),
                  neighbors: neighbors, monitor: monitor)
        } else { nil }
        let content = CommandCenterMRCard(row: row, monitor: monitor, allowsRemoval: removable, moveButtons: moveButtons, onAttention: { section in
            selected = Selection(item: row.item, section: section, account: account(owner(row)))
        }, onDetails: {
            selected = Selection(item: row.item, section: .overview, account: account(owner(row)))
        })
        .disabled(monitor.session(for: row.displayURL) == nil)
        .opacity(monitor.boardRefreshState == .current || dimUnverifiedContent ? 1 : 0.6)
        if let drag = moveButtons?.drag {
            content
                .contentShape([.interaction, .dragPreview], RoundedRectangle(cornerRadius: 8))
                .onDrag { dragSession.begin(drag, type: BoardCardDrag.type) }
                .padding(.vertical, 5)
                .modifier(dropTarget(at: drag.entry.target))
        } else {
            content.padding(.vertical, 5)
        }
    }

    private func dropTarget(at anchor: MRAutomationScope.Target, fixedInsertion: BoardOrderInsertion? = nil) -> BoardInsertionDrop {
        func sourceOwner(_ source: BoardCardDrag) -> TodoMonitorService? {
            monitor.visibleServices.first { $0.glab.resolvedHost == source.entry.target.host &&
                $0.glab.currentUsername == source.entry.target.username && $0.glab.accountRevision == source.accountRevision }
        }
        func destination(_ insertion: BoardOrderInsertion) -> MRAutomationScope.Target? {
            guard let source = dragSession.source, sourceOwner(source)?.boardRefreshState == .current else { return nil }
            return source.destination(beside: anchor, insertion: insertion, in: monitor.connectedBoard.manualOrderEntries)
        }
        return .init(type: BoardCardDrag.type, fixedInsertion: fixedInsertion, allows: { destination($0) != nil }, move: {
            guard let source = dragSession.source, let target = destination($0), let owner = sourceOwner(source) else { return false }
            defer { dragSession.finish() }
            return owner.moveBoardCard(source.entry.target, to: target, accountRevision: source.accountRevision)
        })
    }

    static func laneEntries(_ rows: [MergeRequestBoardSnapshot.Row], automationOffExpanded: Bool,
                            hiddenReviews: [HiddenReview] = [], hiddenExpanded: Bool = false,
                            activity: (MergeRequestBoardSnapshot.Row) -> MRBoardActivity.Group,
                            hasHumanAction: (MergeRequestBoardSnapshot.Row) -> Bool) -> [LaneEntry] {
        let grouped = groupedLane(rows, expanded: automationOffExpanded,
            section: .init(hasAutomation: rows.contains { $0.manualOrderEntry?.group.automationEnabled == true },
                           hasPromotedReview: rows.contains { $0.manualOrderEntry?.promotedReview == true }),
            activity: activity, showsAutomation: { $0.manualOrderEntry?.group.activity.grouping == .withoutAutomation },
            needsAttention: { $0.needsAttention && hasHumanAction($0) })
        var entries: [LaneEntry] = grouped.map {
            switch $0 {
            case let .card(row, startsDrafts): .card(row, startsDrafts: startsDrafts)
            case let .manualSection(section, row): .manualSection(section, startingAt: row.id)
            case let .automationOff(count, attentionCount): .automationOff(count: count, attentionCount: attentionCount)
            }
        }
        if !hiddenReviews.isEmpty {
            entries.append(.hidden(count: hiddenReviews.count))
            if hiddenExpanded { entries.append(contentsOf: hiddenReviews.map(LaneEntry.hiddenCard)) }
        }
        return entries
    }

    private enum GroupedLaneEntry<Card> {
        case card(Card, startsDrafts: Bool)
        case manualSection(ManualBoardSection, startingAt: Card)
        case automationOff(count: Int, attentionCount: Int)
    }

    private static func groupedLane<Card>(_ rows: [Card], expanded: Bool, section: ManualBoardSection,
                                         activity: (Card) -> MRBoardActivity.Group, showsAutomation: (Card) -> Bool,
                                         needsAttention: (Card) -> Bool) -> [GroupedLaneEntry<Card>] {
        let groupedRows = rows.map { (row: $0, group: activity($0)) }
        var entries: [GroupedLaneEntry<Card>] = []
        var addedAutomationOffHeader = false
        var previousGroup: MRBoardActivity.Group?
        for (row, group) in groupedRows {
            defer { previousGroup = group }
            if group == .regular, previousGroup != .regular, showsAutomation(row) {
                entries.append(.manualSection(section, startingAt: row))
            }
            if group == .inactive, !addedAutomationOffHeader {
                let inactive = groupedRows.compactMap { $0.group == .inactive ? $0.row : nil }
                entries.append(.automationOff(count: inactive.count, attentionCount: inactive.count(where: needsAttention)))
                addedAutomationOffHeader = true
            }
            guard group != .inactive || expanded else { continue }
            entries.append(.card(row, startsDrafts: group == .drafts && previousGroup != .drafts))
        }
        return entries
    }

    private func laneCards(_ rows: [MergeRequestBoardSnapshot.Row], removable: Bool,
                           automationOffExpanded: Binding<Bool>?, hiddenReviews: [HiddenReview],
                           hiddenExpanded: Binding<Bool>, viewportHeight: CGFloat) -> some View {
        let entries = displayedEntries(rows, removable: removable, automationOffExpanded: automationOffExpanded,
                                       hiddenReviews: hiddenReviews, hiddenExpanded: hiddenExpanded)
        let lastBoardEntry = entries.last { entry in
            switch entry {
            case .hidden, .hiddenCard: false
            default: true
            }
        }
        return VStack(spacing: 0) {
            // A lazy stack can repeatedly place variable-height cards during a layout transaction.
            VStack(alignment: .leading, spacing: 0) {
                laneEntries(entries, removable: removable, automationOffExpanded: automationOffExpanded,
                    hiddenExpanded: hiddenExpanded)
            }
            if case let .card(row, _)? = lastBoardEntry, let target = row.manualOrderEntry?.target {
                Spacer(minLength: 16)
                    .frame(maxWidth: .infinity)
                    .modifier(dropTarget(at: target, fixedInsertion: .after))
            }
        }
        .frame(minHeight: viewportHeight, alignment: .topLeading)
    }

    private func displayedEntries(_ rows: [MergeRequestBoardSnapshot.Row], removable: Bool,
                                  automationOffExpanded: Binding<Bool>?, hiddenReviews: [HiddenReview],
                                  hiddenExpanded: Binding<Bool>) -> [LaneEntry] {
        Self.laneEntries(rows, automationOffExpanded: automationOffExpanded?.wrappedValue ?? true,
            hiddenReviews: hiddenReviews, hiddenExpanded: hiddenExpanded.wrappedValue,
            activity: activity) { row in
            MRCardPresentation(row: row, monitor: owner(row), allowsRemoval: removable).humanAction != nil
        }
    }

    private func saveLaunchSnapshot(_ capture: Capture) async {
        do {
            try await Task.sleep(for: .milliseconds(350))
            let cards = launchCards.value { projectLaunchCards() }
            let snapshot = BoardLaunchSnapshot(accounts: capture.accounts, filter: capture.filter,
                reviewingSelected: capture.reviewingSelected,
                own: launchLane(.own, capture: capture, cards: cards),
                reviewing: launchLane(.reviewing, capture: capture, cards: cards))
            guard accepts(snapshot) else { return }
            try await BoardLaunchSnapshotStore.shared.save(snapshot)
        } catch is CancellationError {
        } catch {
            Log.monitor.debug("Could not save board preview: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func projectLaunchCards() -> LaunchCards {
        // Capture the board and each card's observed presentation inputs together.
        // Changes to an issue badge or a policy notice also invalidate the saved state.
        let current = monitor.connectedBoard
        func hidden(_ lane: Lane) -> [BoardLaunchSnapshot.Card] {
            hiddenReviews(in: lane).map { review in
                BoardLaunchSnapshot.Card(hidden: review,
                    monitor: monitor.connections?.monitor(host: review.target.host) ?? monitor)
            }
        }
        return .init(
            own: current.own.map { .init(row: $0, monitor: owner($0), reviewing: false) },
            reviewing: current.reviewed.map { .init(row: $0, monitor: owner($0), reviewing: true) },
            hiddenOwn: hidden(.own), hiddenReviewing: hidden(.reviewing))
    }

    private func launchLane(_ lane: Lane, capture: Capture, cards: LaunchCards) -> BoardLaunchSnapshot.Lane {
        let reviewing = lane == .reviewing
        return .init(filters: .init(capture.laneFilters[lane] ?? .init()),
            hiddenExpanded: capture.expandedHiddenLanes.contains(lane),
            cards: reviewing ? cards.reviewing : cards.own,
            hidden: reviewing ? cards.hiddenReviewing : cards.hiddenOwn)
    }

    private func laneEntries(_ entries: [LaneEntry], removable: Bool, automationOffExpanded: Binding<Bool>?,
                             hiddenExpanded: Binding<Bool>) -> some View {
        // Keep SwiftUI's identity lookups from copying the full row payload during layout.
        let positions = entries.indices.map { index in
            let scope: URL?
            switch entries[index] {
            case let .card(row, _): scope = row.displayURL
            case .manualSection where entries.indices.contains(index + 1):
                if case let .card(row, _) = entries[index + 1] { scope = row.displayURL } else { scope = nil }
            default: scope = nil
            }
            return (index: index, id: ScopedLaneID(entry: entries[index].id, url: scope))
        }
        let neighbors = BoardCardDrag.neighbors(in: entries.compactMap { entry in
            guard case .card(let row, _) = entry else { return nil }
            return row.manualOrderEntry
        })
        return ForEach(positions, id: \.id) { position in
            laneEntry(entries, index: position.index, removable: removable, automationOffExpanded: automationOffExpanded,
                      hiddenExpanded: hiddenExpanded, neighbors: neighbors)
        }
    }

    @ViewBuilder private func laneEntry(_ entries: [LaneEntry], index: Int, removable: Bool,
                                       automationOffExpanded: Binding<Bool>?, hiddenExpanded: Binding<Bool>,
                                       neighbors: [MRAutomationScope.Target: BoardCardDrag.Neighbors]) -> some View {
        switch entries[index] {
        case let .card(row, startsDrafts):
            VStack(spacing: 10) {
                if startsDrafts {
                    sectionHeading(.DraftMR.sectionTitle)
                        .padding(.top, index == 0 ? 2 : 14)
                        .padding(.horizontal, 4)
                }
                card(row, removable: removable, neighbors: row.manualOrderEntry.flatMap { neighbors[$0.target] })
            }
            .transition(cardTransition)
        case let .manualSection(section, _):
            let heading = sectionHeading(section.title)
                .padding(.top, index == 0 ? 2 : 14)
                .padding(.horizontal, 4)
                .padding(.bottom, 5)
            dropBeforeNextCard(heading, entries: entries, index: index)
        case let .automationOff(count, attentionCount):
            let title = sectionHeading(.BoardActivity.inactiveSection(count), attentionCount: attentionCount)
            let heading = Group {
                if let automationOffExpanded {
                    MRDetailDisclosureButton(isExpanded: automationOffExpanded) { title }
                } else {
                    title
                }
            }
            .foregroundStyle(.secondary)
            .padding(.top, index == 0 ? 2 : 14)
            .padding(.horizontal, 4)
            .padding(.bottom, 5)
            dropBeforeNextCard(heading, entries: entries, index: index)
        case let .hidden(count):
            MRDetailDisclosureButton(isExpanded: hiddenExpanded) {
                sectionHeading(.BoardActivity.hiddenSection(count))
            }
            .foregroundStyle(.secondary)
            .padding(.top, index == 0 ? 2 : 14)
            .padding(.horizontal, 4)
            .padding(.bottom, 5)
        case let .hiddenCard(review):
            BoardHiddenAssignmentCard(review: review,
                monitor: monitor.connections?.monitor(host: review.target.host) ?? monitor, isOwn: !removable)
                .padding(.vertical, 5)
                .transition(cardTransition)
        }
    }

    @ViewBuilder private func dropBeforeNextCard<Heading: View>(_ heading: Heading, entries: [LaneEntry], index: Int) -> some View {
        if entries.indices.contains(index + 1), case let .card(row, _) = entries[index + 1],
           let target = row.manualOrderEntry?.target {
            heading.modifier(dropTarget(at: target, fixedInsertion: .before))
        } else {
            heading
        }
    }

    private func activity(_ row: MergeRequestBoardSnapshot.Row) -> MRBoardActivity.Group {
        owner(row).boardActivityGroup(for: row)
    }

    private func isPinned(_ row: MergeRequestBoardSnapshot.Row) -> Bool {
        let account = account(owner(row))
        guard let pin = BoardCardPin.mergeRequest(host: account?.host, username: account?.username,
            projectID: row.id.projectID, iid: row.id.iid) else { return false }
        return monitor.settings.boardPins.contains(pin)
    }

    private func sectionHeading(_ title: LocalizedStringResource, attentionCount: Int = 0) -> some View {
        HStack(spacing: 10) {
            Text(title).monospacedDigit()
            if attentionCount > 0 {
                Text(verbatim: "·").accessibilityHidden(true)
                Text(.BoardActivity.attentionCount(attentionCount))
                    .foregroundStyle(.orange)
            }
            Rectangle().fill(.secondary.opacity(0.16)).frame(height: 0.5).accessibilityHidden(true)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
    }

    private var cardTransition: AnyTransition {
        reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.98, anchor: .top))
    }

    private func visibleRows(in lane: Lane, matching selection: MRBoardLaneFilter) -> [MergeRequestBoardSnapshot.Row] {
        let allRows = lane == .reviewing ? board.reviewed : board.own
        guard selection.isActive else { return allRows }
        return allRows.filter { row in
            selection.matches(row, activity: activity(row), isPinned: isPinned(row),
                              isNew: lane == .reviewing && owner(row).isNewReviewAssignment(row))
        }
    }

    private func compactLanePicker(selectedCount: Int) -> some View {
        HStack(spacing: 2) {
            ForEach([Lane.own, .reviewing], id: \.self) { candidate in
                let selected = candidate == compactLane
                let filter = laneFilters[candidate] ?? .init()
                let count = selected ? selectedCount : cachedLane(candidate)?.cards.count { $0.matches(filter) }
                    ?? visibleRows(in: candidate, matching: filter).count
                BoardLaneButton(title: candidate.title, count: count, isSelected: selected) {
                    compactLane = candidate
                }
                .focused($focusedLane, equals: candidate)
            }
        }
        .padding(2)
        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
        .fixedSize()
        .onMoveCommand { direction in
            guard direction == .left || direction == .right else { return }
            let leading: MoveCommandDirection = layoutDirection == .leftToRight ? .left : .right
            compactLane = direction == leading ? .own : .reviewing
            focusedLane = compactLane
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.Board.boardTitle))
        .accessibilityIdentifier("command-center.board-lane")
    }

    private func cachedLane(_ lane: Lane) -> BoardLaunchSnapshot.Lane? {
        guard let cachedBoard else { return nil }
        return lane == .reviewing ? cachedBoard.reviewing : cachedBoard.own
    }

    private func hiddenReviews(in lane: Lane) -> [HiddenReview] {
        monitor.visibleServices.flatMap { lane == .reviewing ? $0.hiddenReviewAssignments : $0.hiddenOwnMergeRequests }
    }

    private func previewCards(_ cards: [BoardLaunchSnapshot.Card], hidden: [BoardLaunchSnapshot.Card],
                              automationOffExpanded: Binding<Bool>?, hiddenExpanded: Binding<Bool>) -> some View {
        let entries = Self.groupedLane(cards, expanded: automationOffExpanded?.wrappedValue ?? true,
            section: .init(hasAutomation: cards.contains(where: \.boardAutomationEnabled),
                           hasPromotedReview: cards.contains(where: \.promotedReview)),
            activity: \.group, showsAutomation: \.showsAutomationSection,
            needsAttention: { $0.needsAttention && $0.attention != nil })
        let positions = entries.indices.map { index -> (index: Int, id: PreviewEntryID) in
            let id: PreviewEntryID = switch entries[index] {
            case .card(let card, _): .card(card.url)
            case .manualSection(_, let card): .manualSection(card.url)
            case .automationOff: .automationOff
            }
            return (index, id)
        }
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(positions, id: \.id) { position in
                let index = position.index
                switch entries[index] {
                case let .card(card, startsDrafts):
                    VStack(spacing: 10) {
                        if startsDrafts {
                            sectionHeading(.DraftMR.sectionTitle)
                                .padding(.top, index == 0 ? 2 : 14).padding(.horizontal, 4)
                        }
                        previewCard(card)
                    }
                case let .manualSection(section, _):
                    sectionHeading(section.title)
                        .padding(.top, index == 0 ? 2 : 14).padding(.horizontal, 4).padding(.bottom, 5)
                case let .automationOff(count, attentionCount):
                    Group {
                        if let automationOffExpanded {
                            MRDetailDisclosureButton(isExpanded: automationOffExpanded) {
                                sectionHeading(.BoardActivity.inactiveSection(count), attentionCount: attentionCount)
                            }
                        } else {
                            sectionHeading(.BoardActivity.inactiveSection(count), attentionCount: attentionCount)
                        }
                    }
                    .foregroundStyle(.secondary)
                    .padding(.top, index == 0 ? 2 : 14).padding(.horizontal, 4).padding(.bottom, 5)
                }
            }
            if !hidden.isEmpty {
                MRDetailDisclosureButton(isExpanded: hiddenExpanded) {
                    sectionHeading(.BoardActivity.hiddenSection(hidden.count))
                }
                .foregroundStyle(.secondary)
                .padding(.top, entries.isEmpty ? 2 : 14).padding(.horizontal, 4).padding(.bottom, 5)
                if hiddenExpanded.wrappedValue {
                    ForEach(hidden) { card in previewCard(card) }
                }
            }
        }
        .padding(.vertical, 5).padding(.horizontal, 1)
        .opacity(0.5)
    }

    private func previewCard(_ card: BoardLaunchSnapshot.Card) -> some View {
        BoardLaunchCard(card: card) { section in
            guard let saved = cachedBoard?.accounts.first(where: {
                $0.provider == card.url.requestProvider && card.url.belongsToCodeHost($0.host)
            }) else { return }
            previewSelected = .init(card: card, account: saved, section: section)
        }
        .padding(.vertical, 5)
    }

    private func lane(_ lane: Lane, contentWidth: CGFloat, leadingInset: CGFloat, compact: Bool = false) -> some View {
        let reviewing = lane == .reviewing
        let filter = Binding(get: { laneFilters[lane] ?? .init() }, set: { laneFilters[lane] = $0 })
        let selection = filter.wrappedValue
        let cached = cachedLane(lane)
        let rows = cached == nil ? visibleRows(in: lane, matching: selection) : []
        let cardIDs = rows.map(\.displayURL)
        let hiddenReviews = cached == nil ? hiddenReviews(in: lane) : []
        let savedCards = cached?.cards.filter { $0.matches(selection) } ?? []
        let count = cached == nil ? rows.count : savedCards.count
        let hiddenExpanded = Binding(
            get: { expandedHiddenLanes.contains(lane) },
            set: { expanded in
                if expanded { expandedHiddenLanes.insert(lane) }
                else { expandedHiddenLanes.remove(lane) }
            }
        )
        let settings = monitor.settings
        let expansionKey = reviewing ? \SettingsManager.reviewingAutomationOffExpanded : \SettingsManager.ownAutomationOffExpanded
        let automationOffExpanded = Binding(
            get: { settings[keyPath: expansionKey] },
            set: { expanded in
                settings[keyPath: expansionKey] = expanded
                settings.save()
            }
        )
        let animation: Animation? = reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.12)
        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    if compact {
                        compactLanePicker(selectedCount: count)
                    } else {
                        Label {
                            BoardLaneLabel(title: lane.title, count: count)
                        } icon: { Image(systemName: lane.symbol) }
                        .font(.subheadline.weight(.semibold))
                    }
                    Spacer()
                    HStack(spacing: 0) {
                        BoardLaneFilterButton(selection: filter, cardChoices: lane.cardFilters,
                            grouping: settings.effectiveBoardGrouping)
                        if compact || reviewing {
                            Button { showingAdd = true } label: {
                                BoardCardActionIcon(systemName: "plus")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(Text(.Board.boardAdd))
                            .accessibilityLabel(Text(.Board.boardAdd))
                            .allowsHitTesting(cached == nil)
                        }
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 10)
                Divider()
            }
            .frame(width: contentWidth)
            .padding(.leading, leadingInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            GeometryReader { viewport in
                ScrollView {
                    VStack {
                        if let cached {
                            if savedCards.isEmpty && (cached.hidden.isEmpty || selection.isActive) {
                                emptyLane(lane, filtered: selection.isActive, isPreview: true).opacity(0.5)
                            }
                            previewCards(savedCards, hidden: cached.hidden,
                                automationOffExpanded: selection.isActive ? nil : automationOffExpanded,
                                hiddenExpanded: hiddenExpanded)
                        } else {
                            if refreshState != .syncing, rows.isEmpty && (hiddenReviews.isEmpty || selection.isActive || refreshState != .current) {
                                emptyLane(lane, filtered: selection.isActive && refreshState == .current)
                            }
                            if !rows.isEmpty || !hiddenReviews.isEmpty {
                                laneCards(rows, removable: reviewing,
                                    automationOffExpanded: selection.isActive ? nil : automationOffExpanded,
                                    hiddenReviews: hiddenReviews, hiddenExpanded: hiddenExpanded,
                                    viewportHeight: rows.isEmpty ? 0 : max(0, viewport.size.height - 10))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 5).padding(.horizontal, 1)
                                    .opacity(dimUnverifiedContent ? 0.5 : 1)
                                    .animation(animation, value: cardIDs)
                                    .animation(animation, value: rows.map { $0.item.dependencies })
                                    .animation(animation, value: automationOffExpanded.wrappedValue)
                                    .animation(animation, value: hiddenExpanded.wrappedValue)
                            }
                        }
                    }
                    .frame(width: contentWidth)
                    .padding(.leading, leadingInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .id(lane)
        }
        .frame(width: contentWidth + leadingInset + Self.laneScrollerGutter)
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private func emptyLane(_ lane: Lane, filtered: Bool, isPreview: Bool = false) -> some View {
        let reviewing = lane == .reviewing
        let unavailable = !isPreview && refreshState == .unavailable
        if filtered {
            Text(.Board.boardFiltersEmpty).foregroundStyle(.secondary).padding()
        } else {
            VStack(spacing: 12) {
                ZStack {
                    Circle().fill(Color.secondary.opacity(0.08)).frame(width: 44, height: 44)
                    Image(systemName: unavailable ? "arrow.clockwise" : lane.symbol)
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                }
                VStack(spacing: 6) {
                    Text(unavailable ? .Board.boardEmptyUnavailableTitle :
                        reviewing ? .Board.boardEmptyReviewingTitle : .Board.boardEmptyOwnTitle)
                        .font(.callout.weight(.medium)).foregroundStyle(.primary)
                    Text(unavailable ? .Board.boardEmptyUnavailableDescription :
                        reviewing ? .Board.boardLaneReviewingEmpty : .Board.boardLaneOwnEmpty)
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 24).padding(.vertical, 48)
            .frame(maxWidth: .infinity, minHeight: 210)
            .transition(cardTransition)
        }
    }
}
