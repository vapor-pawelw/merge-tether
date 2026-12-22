import SwiftUI
import MergeTetherRemote

struct RemoteBoardView: View {
    @Bindable var model: RemotePhoneModel
    @Environment(CrashReporting.self) private var crashReporting
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var pairingSheet = false
    @State private var selected: RemoteCardSelection?
    @State private var showingInbox = false
    @State private var settingsRoute: RemoteSettingsRoute?
    @State private var pendingSettingsAction: RemoteSettingsAction?
    @State private var pendingInboxCard: RemoteCardSelection?
    @State private var regenerationPresentation: DraftRegenerationPresentation?

    @ViewBuilder private var servicePicker: some View {
        if let services = model.state.board?.connectedServices, services.count > 1 {
            Menu {
                Picker(selection: Binding(get: { model.serviceFilter }, set: { value in
                    Task { await model.selectService(value) }
                })) {
                    Text(.Board.boardServicesAll).tag(CodeHost?.none)
                    ForEach(services) { service in Text(verbatim: service.name).tag(Optional(service)) }
                } label: { Text(.Board.boardServicesFilter) }
            } label: {
                Label {
                    if let name = model.serviceFilter?.name { Text(verbatim: name) }
                    else { Text(.Board.boardServicesFilter) }
                } icon: {
                    Image(systemName: model.serviceFilter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
            }
            .disabled(model.state.pending != nil || model.state.isRecoveringCommand)
            .accessibilityIdentifier("remote.service.filter")
        }
    }

    var body: some View {
        let scrollsBoardNotices = shouldScrollBoardNotices
        NavigationStack {
            Group {
                if !model.paired { RemotePairingView(model: model) }
                else if model.state.board?.connectedServices == [] {
                    VStack {
                        connectionStatus
                        ContentUnavailableView {
                            Label(.Board.boardServicesRemoteSetup, systemImage: "square.grid.2x2")
                        } description: {
                            Text(.Board.boardServicesNoneRemote)
                        } actions: {
                            Button(.Remote.remoteRefresh) { Task { await model.refreshContent() } }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                } else if let board = model.state.board {
                    VStack(alignment: .leading, spacing: 12) {
                        if !scrollsBoardNotices { boardNotices(board) }
                        RemoteLaneBoard(lanes: board.lanes.filter { $0.id != .other }, singleColumn: scrollsBoardNotices,
                            selection: $selected,
                            model: model, hiddenReviews: board.hiddenReviews ?? [], hiddenOwn: board.hiddenOwn ?? [],
                            onRefresh: { await model.refreshContent() }) {
                                if scrollsBoardNotices {
                                    VStack(alignment: .leading, spacing: 12) {
                                        crashPrompt
                                        boardNotices(board)
                                        lastUpdate(board)
                                    }
                                    .padding(.bottom, 12)
                                }
                            }
                        if !scrollsBoardNotices { lastUpdate(board) }
                    }
                } else {
                    RemoteDeadlineTimeline(nextChange: model.nextConnectionChange(after:)) { now in
                        let status = model.connectionStatus(now: now)
                        ContentUnavailableView {
                            Label(status.title, systemImage: status.symbol)
                        } description: {
                            Text(status.help)
                        } actions: {
                            if status == .connecting {
                                ProgressView().accessibilityLabel(Text(.Remote.remoteConnecting))
                            } else {
                                reconnectButton
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                        .accessibilityIdentifier("remote.connection.empty")
                    }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .safeAreaInset(edge: .top, spacing: 0) {
                if !scrollsBoardNotices { crashPrompt }
            }
            .safeAreaInset(edge: .bottom) {
                if model.error && !model.paired { Text(.Remote.remoteError).font(.caption).foregroundStyle(.red).padding() }
                else { RemoteRestoredActionNotice(model: model) }
            }
            .navigationTitle(Text(.Remote.remoteTitle)).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { servicePicker }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if model.paired {
                        if model.state.board?.connectedServices != [] { inboxButton }
                        RemoteBoardRefreshButton(model: model)
                    }
                    Button { settingsRoute = .general } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel(Text(.CrashReporting.crashReportingSettings))
                        .accessibilityIdentifier("remote.settings")
                }
            }
            .alert(Text(.Remote.remotePair), isPresented: Binding(
                get: { model.paired && !pairingSheet && model.pairingCandidate != nil },
                set: { if !$0 { model.pairingCandidate = nil } }
            )) {
                Button(.Remote.remoteConnect) { model.acceptPairing() }
                Button(.Remote.remoteCancel, role: .cancel) { model.pairingCandidate = nil }
            } message: {
                Text(.Remote.remotePairingTrust) + Text(verbatim: "\n" + (model.pairingCandidate?.origin.absoluteString ?? ""))
            }
            .sheet(isPresented: $pairingSheet) {
                RemotePairingView(model: model)
                    .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.height(300), .large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(item: $regenerationPresentation) { model.draftRegenerationSheet($0) }
            .sheet(item: $settingsRoute, onDismiss: handleSettingsAction) { route in
                RemoteSettingsView(model: model, route: route, onAction: { pendingSettingsAction = $0 })
            }
            .task(id: model.hiddenCardNotice?.id) {
                guard let id = model.hiddenCardNotice?.id else { return }
                do { try await Task.sleep(for: .seconds(8)) }
                catch { return }
                model.dismissHiddenCardNotice(id)
            }
            .onChange(of: model.pairingRevision) {
                pairingSheet = false; selected = nil; showingInbox = false; pendingInboxCard = nil
                regenerationPresentation = nil
            }
            .onChange(of: model.state.board?.account) { _, _ in
                selected = nil
                pendingInboxCard = nil
                regenerationPresentation = nil
            }
            .sheet(item: $selected) { selection in
                RemoteCardDetail(model: model, original: selection.card, initialSelection: selection)
                    .presentationDragIndicator(.visible)
            }
            .alert(Text(model.resultTitle), isPresented: Binding(
                get: { selected == nil && !showingInbox && model.foregroundActionResult != nil },
                set: { if !$0, selected == nil, !showingInbox, model.foregroundActionResult != nil { model.state.acknowledgeResult() } }
            )) {
                Button(.Remote.remoteClose) { model.state.acknowledgeResult() }
            } message: {
                if let message = model.foregroundActionResult?.message { Text(verbatim: message) }
                if model.showsAutomaticApprovalOffResult { Text(.Board.boardApprovalsAutomationOff) }
            }
            .alert(Text(.Remote.remoteBoardOrderRejected), isPresented: $model.boardOrderMoveRejected) {
                Button(.Remote.remoteClose, role: .cancel) {}
            } message: {
                Text(.Remote.remoteBoardOrderRejectedHelp)
            }
        }
    }

    // Keep room for the cards even when a consent prompt or an offline message spans several lines.
    private var shouldScrollBoardNotices: Bool {
        guard dynamicTypeSize.isAccessibilitySize || verticalSizeClass == .compact
                || (horizontalSizeClass == .compact && dynamicTypeSize >= .xxLarge),
              model.paired, let board = model.state.board, board.connectedServices != [] else { return false }
        return board.lanes.contains { $0.id != .other }
    }

    @ViewBuilder private var crashPrompt: some View {
        if crashReporting.needsConsent {
            RemoteCrashReportingPrompt(
                onReview: { settingsRoute = .crashReporting },
                onDecline: { crashReporting.setEnabled(false) }
            )
        }
    }

    @ViewBuilder private func boardNotices(_ board: RemoteBoard) -> some View {
        connectionStatus
        if let notice = model.hiddenCardNotice {
            Text(.Board.boardReviewAssignmentHidden(notice.title))
                .font(.subheadline)
                .padding(.horizontal)
        }
        if board.automationPaused == true {
            Text(.Remote.remoteAutomationPaused).font(.caption).foregroundStyle(.orange).padding(.horizontal)
        }
        if board.partial {
            Text(board.refreshing == true ? .Remote.remoteBoardRefreshing : .Remote.remotePartial)
                .font(.caption).foregroundStyle(board.refreshing == true ? Color.secondary : Color.orange).padding(.horizontal)
        }
        if let batch = model.draftRegenerationBatch {
            draftRegenerationStatus(batch)
        }
    }

    @ViewBuilder private func lastUpdate(_ board: RemoteBoard) -> some View {
        if let updated = board.updatedAt {
            HStack {
                if dynamicTypeSize.isAccessibilitySize {
                    Image(systemName: "clock.arrow.circlepath").accessibilityLabel(Text(.Remote.remoteUpdated))
                } else {
                    Text(.Remote.remoteUpdated)
                }
                Text(updated, style: .relative)
            }
            .font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal).padding(.bottom, 4)
            .accessibilityElement(children: .combine)
        }
    }

    private var inboxButton: some View {
        Button { showingInbox = true } label: {
            Image(systemName: "tray")
                .overlay(alignment: .topTrailing) {
                    if let cards = model.state.inboxCards, !cards.isEmpty {
                        Text(cards.count, format: .number)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(.red, in: Capsule())
                            .offset(x: 9, y: -8)
                    }
                }
        }
        .accessibilityLabel(Text(.Board.boardInboxButton))
        .accessibilityValue(model.state.inboxCards.map {
            Text(.Board.boardInboxAccessibilityCount($0.count))
        } ?? Text(verbatim: ""))
        .accessibilityIdentifier("remote.inbox")
        .popover(isPresented: $showingInbox, arrowEdge: .top) {
            RemoteInboxView(cards: model.state.inboxCards,
                onRetry: retryInbox,
                selection: Binding(get: { pendingInboxCard }, set: {
                    pendingInboxCard = $0
                    showingInbox = false
                }),
                model: model,
                onRefresh: { await model.refreshContent() })
            .frame(idealWidth: 520, idealHeight: 680)
            .presentationCompactAdaptation(.sheet)
            .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
            .onDisappear {
                guard let pendingInboxCard else { return }
                selected = pendingInboxCard
                self.pendingInboxCard = nil
            }
        }
    }

    private func handleSettingsAction() {
        defer { pendingSettingsAction = nil }
        switch pendingSettingsAction {
        case .pair: pairingSheet = true
        case .regenerateDrafts: regenerationPresentation = .init(scope: .all)
        case nil: break
        }
    }

    private func draftRegenerationStatus(_ batch: DraftRegenerationBatch) -> some View {
        Button { regenerationPresentation = .init(scope: nil) } label: {
            HStack(spacing: 10) {
                if batch.phase == .generating || batch.phase == .saving {
                    ProgressView().controlSize(.small)
                } else {
                    CodingProviderIcon().foregroundStyle(.tint)
                }
                Text(batch.phase.regenerationTitle)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain).padding(.horizontal)
        .accessibilityIdentifier("draft-regeneration.resume")
    }
    private func retryInbox() {
        if model.connectionStatus() == .connected {
            Task { await model.refreshContent() }
        } else {
            model.reconnect()
        }
    }
    private var reconnectButton: some View {
        Button { model.reconnect() } label: { Label(.Remote.remoteReconnect, systemImage: "arrow.triangle.2.circlepath") }
            .accessibilityIdentifier("remote.reconnect")
    }
    private var connectionStatus: some View {
        RemoteDeadlineTimeline(nextChange: model.nextConnectionChange(after:)) { now in
            let status = model.connectionStatus(now: now)
            let refreshing = model.isLoadingBoard(now: now)
            VStack(alignment: .leading, spacing: 6) {
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
                layout {
                    HStack(spacing: 6) {
                        status.label.accessibilityIdentifier("remote.connection.status")
                        if refreshing {
                            ProgressView().controlSize(.mini).frame(width: 16, height: 16)
                                .accessibilityLabel(Text(.Remote.remoteRefreshData))
                                .accessibilityIdentifier("remote.refresh.progress")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if status == .offline || status == .failed { reconnectButton }
                }
                if status != .connected {
                    Text(.Remote.remoteCachedBoard).foregroundStyle(.secondary)
                    if status != .connecting { Text(status.help).foregroundStyle(.secondary) }
                }
            }
            .font(.caption).padding(.horizontal).padding(.top, 8)
        }
    }
}

private struct RemoteCardCTAButton: View {
    let cta: RemoteCardCTA
    let state: RemotePhoneState
    var action: RemoteAction? = nil
    var running = false
    let onTap: () -> Void

    var body: some View {
        if cta.actionID != nil {
            button.modifier(RemoteActionAvailability(state: state))
        } else { button }
    }

    private var button: some View {
        Button(role: action?.kind == .stopJob ? .destructive : nil, action: onTap) {
            RemoteActionProgressLabel(running: running) {
                RemoteActionLabel(action: action, title: Text(verbatim: cta.title))
                    .multilineTextAlignment(.leading)
            }
        }
    }
}

// TimelineView inside ToolbarItem causes a continuous toolbar preference-update loop.
private struct RemoteBoardRefreshButton: View {
    let model: RemotePhoneModel

    var body: some View {
        RemoteDeadlineTimeline(nextChange: model.nextConnectionChange(after:)) { now in
            Button { Task { await model.refreshContent(fromGitLab: true) } } label: {
                Image(systemName: "arrow.clockwise")
            }
            .accessibilityLabel(Text(.Remote.remoteRefreshGitLabBoard))
            .accessibilityIdentifier("remote.refresh")
            .disabled(model.connectionStatus(now: now) != .connected || model.isManuallyRefreshingContent)
        }
    }
}

extension RemotePhoneModel {
    func draftRegenerationSheet(_ presentation: DraftRegenerationPresentation) -> some View {
        DraftRegenerationSheet(presentation: presentation,
            provider: serviceFilter ?? state.board?.connectedServices?.first ?? .gitLab,
            isAvailable: { self.draftRegenerationIsAvailable && self.state.canAct(now: .now) },
            batch: { self.draftRegenerationBatch }, count: { self.draftRegenerationCount(for: $0) },
            mergeRequestCount: { self.draftRegenerationMergeRequestCount },
            isLoading: { self.draftRegenerationIsLoading }, loadFailed: { self.draftRegenerationLoadFailed },
            reload: { await self.reloadDraftRegeneration() },
            guidanceChoices: supportsDraftRegenerationStyles ? .styles : .none,
            start: { scope, guidance in
                // The phone offers only Mac-defined styles; free-form instructions stay local to the Mac.
                switch guidance {
                case nil: await self.startDraftRegeneration(scope, style: nil)
                case .style(let style)?: await self.startDraftRegeneration(scope, style: style)
                case .instructions?: false
                }
            },
            apply: { await self.applyDraftRegeneration($0, batchID: $1) },
            discard: { await self.discardDraftRegeneration($0) })
    }
}

struct RemoteCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var agentContextEditor: RemoteAgentContextTarget?
    let card: RemoteCard
    let expanded: Bool
    let branches: RemoteDetailBranches?
    let mergeRequestDescription: String?
    let actionsModel: RemotePhoneModel
    private let selection: Binding<RemoteCardSelection?>?
    private let viewer: String?
    private let showsRepositoryService: Bool

    init(card: RemoteCard, expanded: Bool = false, branches: RemoteDetailBranches? = nil,
         mergeRequestDescription: String? = nil, selection: Binding<RemoteCardSelection?>? = nil,
         actionsModel: RemotePhoneModel) {
        self.card = card
        self.expanded = expanded
        self.branches = branches
        self.mergeRequestDescription = mergeRequestDescription
        self.selection = selection
        self.actionsModel = actionsModel
        // A new snapshot timestamp alone shouldn't invalidate the contents of every card.
        self.viewer = card.viewer(in: actionsModel.state.board?.account ?? "")
        self.showsRepositoryService = actionsModel.showsRepositoryService
    }

    private var onOpen: (() -> Void)? {
        guard let selection else { return nil }
        return { selection.wrappedValue = .init(card: card) }
    }
    private var onOpenCTA: ((RemoteCardCTA) -> Void)? {
        guard let selection else { return nil }
        return { selection.wrappedValue = .init(card: card, cta: $0) }
    }
    private var onOpenDiscussion: ((Int?) -> Void)? {
        guard let selection else { return nil }
        return { noteID in
            if let noteID {
                selection.wrappedValue = .init(card: card, quotedNoteID: noteID)
            } else {
                let discussions = RemoteCardCTA(title: String(localized: .AutomationTimeline.viewDiscussions), destination: .discussions)
                selection.wrappedValue = .init(card: card, cta: discussions)
            }
        }
    }
    private var reviewSummary: RemoteReviewSummary? { expanded ? nil : card.presentation?.reviewSummary }
    private var primaryCTA: RemoteCardCTA? { card.primaryCTA.flatMap { $0.duplicatesCardTap ? nil : $0 } }
    private var secondaryCTA: RemoteCardCTA? { card.presentation?.secondaryCTA.flatMap { $0.duplicatesCardTap ? nil : $0 } }
    private var additionalCTAs: [RemoteCardCTA] { (card.presentation?.additionalCTAs ?? []).filter { !$0.duplicatesCardTap } }
    private var statusContext: RemoteCardStatusContext? { card.presentation?.statusContext }
    private var gitLabCheckURL: URL? { statusContext?.checkGitLab == true ? card.url : nil }
    private var trainConflictURL: URL? {
        guard let url = statusContext?.trainConflictNoteURL,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let fragment = parts.fragment, fragment.hasPrefix("note_"),
              let noteID = Int(fragment.dropFirst("note_".count)), noteID > 0 else { return nil }
        parts.fragment = nil
        return parts.url == card.url ? url : nil
    }
    private var inboxUpdateDate: Date? { expanded ? nil : card.completionObservedAt }
    private var isMergeRequestCard: Bool { card.mergeRequestIID != nil || card.id.hasPrefix("mr:") }
    private var isDraft: Bool { card.presentation?.showsDraftStyle == true }
    private var showsDraftStyle: Bool { !expanded && isDraft }
    private var showsReviewApprovalOutline: Bool {
        !expanded && card.boardTraits?.isNew != true && card.presentation?.reviewApprovedByViewer == true
    }
    static let dimmedOpacity = 0.5
    private var surfaceOpacity: Double { showsDraftStyle ? Self.dimmedOpacity : 1 }
    private var draftBadgeTint: Color {
        colorScheme == .dark
            ? Color(red: 0.79, green: 0.70, blue: 0.92)
            : Color(red: 0.38, green: 0.27, blue: 0.52)
    }
    private var acknowledgement: RemoteAction? {
        card.actions.first {
            $0.kind == .markDone && ((card.id.hasPrefix("completion:") && $0.id == "seen")
                || (card.id.hasPrefix("todo:") && $0.id == "markDone"))
        }
    }
    private var inlineApproval: RemoteAction? {
        card.actions.first { $0.kind == .personalApprove && $0.label != nil }
    }
    private var hasCardActions: Bool {
        (reviewSummary == nil && (primaryCTA != nil || inlineApproval != nil)) || secondaryCTA != nil || acknowledgement != nil
            || !additionalCTAs.isEmpty || card.manualReplyURL != nil || card.businessDecisions != nil
    }
    private var activationTitle: LocalizedStringResource {
        card.reviewSeenAction != nil ? .Board.boardReviewAssignmentSeen : .Board.boardDetails
    }
    private var activation: (() -> Void)? {
        guard let onOpen else { return nil }
        return { Task { await actionsModel.activateCard(card, showDetails: onOpen) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if expanded {
                VStack(alignment: .leading, spacing: 16) {
                    expandedHeader.frame(maxWidth: .infinity, alignment: .leading)
                    if !card.detail.isEmpty || hasSupportingInformation {
                        VStack(alignment: .leading, spacing: 8) { informationRows }
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                compactContent
                if selection != nil && hasCardActions {
                    VStack(alignment: .leading, spacing: 8) { cardActions }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.roundedRectangle(radius: 10))
                        .controlSize(.large)
                        .font(.subheadline.weight(.medium))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground).opacity(surfaceOpacity),
                    in: RoundedRectangle(cornerRadius: 16))
        .modifier(RemoteCardInteraction(onActivate: activation, title: activationTitle))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote.card.\(card.id)")
        .sheet(item: $agentContextEditor) { target in
            RemoteAgentContextContent(target: target, model: actionsModel, card: card)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16).strokeBorder(
                showsReviewApprovalOutline ? ApprovalBadgeColor.reviewOutline(in: colorScheme) : .primary.opacity(0.14),
                lineWidth: 1)
                .opacity(surfaceOpacity)
                .allowsHitTesting(false)
        }
        .environment(\.gitLabPersonSourceURL, card.url)
        .environment(\.gitLabViewerUsername, viewer)
    }

    @ViewBuilder
    private var cardActions: some View {
        if let summary = card.businessDecisions {
            RemoteBusinessDecisionButton(model: actionsModel, card: card, summary: summary)
        }
        if let url = card.manualReplyURL {
            Link(destination: url) { Label(.CommentReview.commentReviewOpenFeedback, systemImage: "arrow.up.right.square") }
                .accessibilityIdentifier("remote.open-feedback.\(card.id)")
        }
        if reviewSummary == nil, let cta = primaryCTA { boardCTA(cta, prominent: isMergeRequestCard) }
        if reviewSummary == nil, let action = inlineApproval {
            RemotePersonalApprovalControl(card: card, action: action, model: actionsModel,
                                          dismissOnApproval: false, minimumLabelHeight: nil)
        }
        if let secondary = secondaryCTA {
            if card.id.hasPrefix("completion:"),
               let action = card.actions.first(where: { $0.id == secondary.actionID && $0.kind == .markDone }) {
                Button {
                    Task { await actionsModel.perform(card: card, action: action) }
                } label: {
                    RemoteActionProgressLabel(running: actionsModel.pendingActionCard?.id == card.id
                        && actionsModel.state.pending?.actionID == action.id) {
                        Text(verbatim: secondary.title)
                    }
                }
                .modifier(RemoteActionAvailability(state: actionsModel.state))
            } else {
                RemoteCardCTAButton(cta: secondary, state: actionsModel.state,
                                    action: card.actions.first { $0.id == secondary.actionID }) { onOpenCTA?(secondary) }
                    .accessibilityIdentifier("remote.secondary-cta.\(card.id)")
            }
        }
        ForEach(Array(additionalCTAs.enumerated()), id: \.offset) { _, cta in boardCTA(cta) }
        if let action = acknowledgement {
            let pending = actionsModel.pendingActionCard?.id == card.id ? actionsModel.state.pending : nil
            let todoRead = card.id.hasPrefix("todo:")
            Button {
                Task { await actionsModel.perform(card: card, action: action) }
            } label: {
                RemoteActionProgressLabel(running: pending?.actionID == action.id) {
                    if let label = action.label { Text(verbatim: label) }
                    else { Text(todoRead ? .Board.boardEventMarkRead : .Remote.remoteSeen) }
                }
            }
            .tint(action.label == nil ? Color.secondary : Color.accentColor)
            .modifier(RemoteActionAvailability(state: actionsModel.state))
            .accessibilityIdentifier("remote.\(todoRead ? "mark-read" : "seen").\(card.id)")
        }
    }

    private func boardCTA(_ cta: RemoteCardCTA, prominent: Bool = false) -> some View {
        let pending = actionsModel.pendingActionCard.flatMap { $0.id == card.id ? $0.actions : nil }
        let action = (pending ?? card.actions).first { $0.id == cta.actionID }
        let button = RemoteCardCTAButton(cta: cta, state: actionsModel.state,
            action: action, running: action != nil && pending != nil && actionsModel.state.pending?.actionID == action?.id) {
                if let action, action.id == RemoteAction.finishedSeenID {
                    Task { await actionsModel.perform(card: card, action: action) }
                } else { onOpenCTA?(cta) }
            }
        return Group {
            if prominent, action?.kind != .stopJob, action?.kind != .markDone { button.buttonStyle(.borderedProminent) }
            else { button }
        }
        .accessibilityIdentifier(action?.kind == .finishCommentReview
            ? "remote.finish-comment-review.\(card.id)" : "remote.cta.\(card.id)")
    }

    private func gitLabCheckLink(_ url: URL) -> some View {
        Link(destination: url) { Text(.MergeActions.mergeActionsCheckGitLab) }
            .font(.subheadline).buttonStyle(.bordered)
    }
    @ViewBuilder private var compactContent: some View {
        if isMergeRequestCard {
            mergeRequestIdentity
        } else {
            MRCardMetadataLayout(referenceToTitleSpacing: 11, titleToPeopleSpacing: 6,
                                 keepsBadgesUnderActions: card.presentation?.draftBadge != nil && !showsDraftStyle,
                                 placesTitleBelowActions: true) {
                repositoryReference
                title
                people
                cornerActions
                compactStatusBadges.zIndex(1)
                compactInformationRows
            }
        }
    }

    private var mergeRequestIdentity: some View {
        MRCardMetadataLayout(peopleFirst: true) {
            participants.zIndex(1)
            if expanded {
                HStack {
                    if card.pinned != nil || card.orderGroup?.pinned == true {
                        RemoteCardPinButton(card: card, model: actionsModel)
                    }
                }
                .fixedSize().zIndex(2)
            } else {
                cornerActions
            }
            repositoryReference
            title
            metadataBadges
            if !expanded { compactInformationRows }
        }
    }

    private var metadataBadges: some View {
        StatusFlowLayout(spacing: 8, centerRows: true) {
            approvalBadge
            Group {
                issueBadge
                if !isDraft { draftBadge }
                if !expanded {
                    dependencyBadge
                    newReviewBadge
                }
                if card.hasAgentContext == true {
                    RemoteAgentContextBadge(card: card, model: actionsModel, editor: $agentContextEditor)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .zIndex(1)
    }

    private var cornerActions: some View {
        RemoteCardCornerActions(card: card, model: actionsModel, onOpenAction: onOpenCTA, onShowDetails: onOpen,
            agentContextEditor: $agentContextEditor)
            .fixedSize().zIndex(2)
    }

    private var compactStatusBadges: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            dependencyBadge
            draftBadge
            newReviewBadge
        }
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var dependencyBadge: some View {
        if let dependencies = card.dependencies {
            MRDependencyBadge(dependencies: dependencies, requestURL: card.url)
        }
    }

    @ViewBuilder private var newReviewBadge: some View {
        if card.boardTraits?.isNew == true {
            Text(.Board.boardReviewAssignmentNew)
                .font(.caption.weight(.semibold)).foregroundStyle(.teal)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(.teal.opacity(0.14), in: Capsule())
                .accessibilityIdentifier("remote.review.new.\(card.id)")
        }
    }

    @ViewBuilder private var compactInformationRows: some View {
        informationRows
        if let date = inboxUpdateDate {
            InboxUpdateTimestamp(date: date)
                .layoutValue(key: MRCardContentSpacing.self, value: 16)
        }
    }

    private var expandedHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            mergeRequestIdentity
            if let branches {
                Label { Text(verbatim: branches.source + " → " + branches.target) } icon: {
                    Image(systemName: "arrow.triangle.branch")
                }
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Text(.RemoteDetail.remoteDetailBranches(branches.source, branches.target)))
            }
            MergeRequestDescription(source: mergeRequestDescription, title: .RemoteDetail.remoteDetailDescription,
                expandHint: .RemoteDetail.remoteDetailExpandDescription, collapseHint: .RemoteDetail.remoteDetailCollapseDescription)
        }
    }
    private var repositoryReference: some View {
        RemoteCardReference {
            if !card.project.isEmpty {
                RemoteRepositoryLabel(name: card.repositoryName, path: card.project,
                    service: showsRepositoryService ? card.service : nil)
            }
        } metadata: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if let iid = card.mergeRequestIID {
                    Text(verbatim: "\(card.service.numberPrefix)\(iid)").monospacedDigit().fixedSize()
                }
                if (isMergeRequestCard || expanded) && isDraft { draftBadge }
            }
        }
    }
    @ViewBuilder private var issueBadge: some View {
        if let issues = card.issues, !issues.isEmpty {
            MRIssueTag(issues: issues, mergeRequestURL: card.url)
        }
    }
    private var people: some View {
        HStack(spacing: 0) {
            participants
            Spacer(minLength: 16)
            approvalBadge
        }
    }

    private var participants: some View {
        RemoteCardParticipants(presentation: card.presentation)
    }

    @ViewBuilder
    private var draftBadge: some View {
        if let badge = card.presentation?.draftBadge {
            let tint = statusContext?.finished == .merged ? Color.green : (showsDraftStyle ? draftBadgeTint : .secondary)
            Text(verbatim: badge).fontWeight(.medium).lineLimit(1).minimumScaleFactor(0.75)
                .foregroundStyle(tint)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(tint.opacity(showsDraftStyle ? 0.1 : 0.08), in: Capsule())
        }
    }
    @ViewBuilder
    private var approvalBadge: some View {
        if card.id.hasPrefix("mr:"), statusContext?.finished == nil {
            RemoteApprovalProgressBadge(card: card, model: actionsModel)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
    private var visibleStatus: String? { expanded ? card.visibleStatus : card.boardStatus }
    private var visibleNextStep: String? { expanded ? card.visibleNextStep : card.boardNextStep }
    private var displayedStatus: String? {
        guard card.presentation?.requirements?.isEmpty != false,
              let status = visibleStatus, status != statusContext?.mergeStage?.title,
              trainConflictURL == nil || card.presentation?.working == true || statusContext?.refreshFailureHelp != nil
        else { return nil }
        return status
    }
    private var hasSupportingInformation: Bool {
        reviewSummary != nil || card.presentation?.approvalNotice != nil
            || card.presentation?.requirements?.isEmpty == false || visibleStatus != nil
            || card.presentation?.pendingDrafts != nil || (expanded && card.dependencies != nil)
            || card.presentation?.steps?.isEmpty == false || visibleNextStep != nil
            || !(card.presentation?.chips.isEmpty ?? card.drafts.isEmpty)
            || statusContext?.mergeStage != nil || statusContext?.notices?.isEmpty == false
            || (expanded && gitLabCheckURL != nil)
    }
    private var informationRows: some View {
        let status = displayedStatus
        let timeline = expanded ? nil : card.presentation?.timelineStyle
        let covered = timeline?.replaces ?? []
        let explanation = status != nil && card.presentation?.nextStepExplainsStatus == true
            && card.presentation?.steps?.isEmpty != false ? visibleNextStep : nil
        return Group {
            if let stage = statusContext?.mergeStage, !covered.contains(.mergeStage) {
                mergeStage(stage)
            }
            if let notice = card.presentation?.approvalNotice { MRApprovalNoticeView(notice: notice) }
            if let reviewSummary {
                MRReviewSummaryView(summary: reviewSummary, requestURL: card.url,
                    isApprovalNotice: reviewSummary.kind == .blocker && card.actions.contains {
                        $0.id == primaryCTA?.actionID && $0.kind == .removeApproval
                    },
                    onOpenQuote: { selection?.wrappedValue = .init(card: card, quotedNoteID: $0) }) {
                    if selection != nil, let cta = primaryCTA, reviewSummary.kind == .blocker,
                       let action = card.actions.first(where: { $0.id == cta.actionID && $0.kind == .removeApproval }) {
                        RemotePersonalApprovalControl(card: card, action: action, model: actionsModel,
                                                      dismissOnApproval: false, minimumLabelHeight: nil)
                    } else if selection != nil, let cta = primaryCTA {
                        boardCTA(cta, prominent: reviewSummary.kind == .action)
                    }
                }
                .buttonStyle(.bordered)
            } else if !card.detail.isEmpty, card.detail != trainConflictURL?.absoluteString, !covered.contains(.attention) {
                if card.needsAttention == true {
                    MergeRequestAttentionCallout(message: card.detail)
                        .font((expanded ? Font.callout : .subheadline).weight(.medium))
                        .lineLimit(expanded || dynamicTypeSize >= .xxLarge ? nil : 2)
                        .padding(.bottom, hasSupportingInformation ? 8 : 0)
                } else {
                    Text(verbatim: card.detail)
                        .font(expanded ? .callout : .subheadline)
                        .lineLimit(expanded || dynamicTypeSize >= .xxLarge ? nil : 2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .modifier(MRDetailStatusCard(isPresented: expanded))
                }
            }
            if let requirements = card.presentation?.requirements, !requirements.isEmpty, !covered.contains(.requirements) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(requirements.enumerated()), id: \.offset) { index, line in
                        if index == 0, let message = requirementPeopleMessage {
                            WaitingPeopleLabel(message: message).foregroundStyle(.primary)
                        } else {
                            Label { Text(verbatim: line).foregroundStyle(.primary) } icon: {
                                Image(systemName: "lock").foregroundStyle(.secondary)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.subheadline)
                .modifier(MRDetailStatusCard(isPresented: expanded))
            } else if let status {
                VStack(alignment: .leading, spacing: 4) {
                    statusLine(status)
                    if let explanation { nextStepText(explanation) }
                }
            }
            if let trainConflictURL {
                Link(destination: trainConflictURL) {
                    Label(.MergeActions.mergeActionsTrainRebaseConflict, systemImage: "arrow.triangle.branch")
                }
                .font(.subheadline).foregroundStyle(.orange)
            }
            if let warning = card.draftPreparationWarning {
                Label { Text(verbatim: warning) } icon: { Image(systemName: "pencil.and.list.clipboard") }
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("remote.draft-preparation-warning")
            }
            if let drafts = card.presentation?.pendingDrafts {
                Label {
                    Group {
                        if let message = card.presentation?.pendingDraftsPeopleMessage { PeopleMessageLabel(message: message) }
                        else { Text(verbatim: drafts) }
                    }.foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "text.bubble").foregroundStyle(.secondary)
                }
                .font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            if expanded, let dependencies = card.dependencies { RemoteMRDependencyRow(dependencies: dependencies) }
            if let timeline, let steps = card.presentation?.steps, let current = card.presentation?.currentStep {
                MRCardTimeline(steps: steps, current: current, style: timeline, startedAt: statusContext?.activityStartedAt,
                               onOpenDiscussion: onOpenDiscussion)
                if !covered.contains(.launchReason), let reason = statusContext?.activityDetail {
                    Text(verbatim: reason).font(.caption).foregroundStyle(.secondary)
                } else if let visibleNextStep {
                    nextStepText(visibleNextStep)
                }
            } else if card.presentation?.stepStyle == nil, let steps = card.presentation?.steps, !steps.isEmpty {
                RemoteStepChain(steps: steps, current: card.presentation?.currentStep ?? 0)
                    .font(expanded ? .callout : .caption)
            } else if explanation == nil, let nextStep = visibleNextStep {
                nextStepText(nextStep)
            }
            if let presentation = card.presentation {
                let chips = expanded ? presentation.chips : presentation.boardChips
                let notices = statusContext?.notices ?? []
                if !chips.isEmpty || !notices.isEmpty {
                    StatusFlowLayout(spacing: 5) {
                        ForEach(Array(chips.enumerated()), id: \.offset) { _, chip in statusChip(chip, tint: .secondary) }
                        ForEach(Array(notices.enumerated()), id: \.offset) { _, chip in statusChip(chip, tint: .orange) }
                    }
                }
            } else if !card.drafts.isEmpty, card.presentation?.pendingDrafts == nil {
                Label(.Remote.remoteComments, systemImage: "text.bubble").font(.caption).foregroundStyle(.tint)
            }
            if expanded, let gitLabCheckURL { gitLabCheckLink(gitLabCheckURL) }
        }
    }

    private func nextStepText(_ text: String) -> some View {
        Text(verbatim: text).font(expanded ? .callout : .caption).foregroundStyle(.secondary)
    }

    private func statusLine(_ status: String) -> some View {
        let working = card.presentation?.working == true
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                if working { ProgressView().controlSize(.mini) }
                if let symbol = card.presentation?.statusSymbol {
                    if symbol == "sparkles" || symbol == "sparkle.magnifyingglass" {
                        CodingProviderIcon()
                    } else {
                        Image(systemName: symbol).accessibilityHidden(true)
                    }
                }
                if let message = card.presentation?.statusPeopleMessage {
                    PeopleMessageLabel(message: message)
                } else {
                    activityText(status, since: working ? statusContext?.activityStartedAt : nil)
                }
            }
            if working, let detail = statusContext?.activityDetail {
                Text(verbatim: detail).font(.caption)
            }
            if expanded, let help = statusContext?.refreshFailureHelp {
                Text(verbatim: help).font(.caption).textSelection(.enabled)
            }
        }
        .font(.subheadline).foregroundStyle(.secondary)
        .modifier(MRDetailStatusCard(isPresented: expanded))
    }

    private func activityText(_ status: String, since startedAt: Date?) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: status)
            if let startedAt {
                RemoteDeadlineTimeline(nextChange: actionsModel.nextConnectionChange(after:)) { now in
                    if actionsModel.connectionStatus(now: now) == .connected {
                        Text(startedAt, style: .timer).monospacedDigit()
                    }
                }
            }
        }
    }

    private func mergeStage(_ stage: RemoteCardStatusContext.MergeStage) -> some View {
        let tint: Color = switch stage.kind {
        case .merging: .green
        case .inTrain: .indigo
        case .queued: .blue
        }
        return HStack(spacing: 6) {
            if stage.kind == .merging {
                ProgressView().controlSize(.mini)
                Text(verbatim: stage.title)
            } else {
                Label { Text(verbatim: stage.title) } icon: {
                    Image(systemName: stage.kind == .inTrain ? "tram.fill" : "clock").foregroundStyle(tint)
                }
            }
        }
        .font(.callout.weight(.semibold))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }

    private func statusChip(_ chip: RemoteCardChip, tint: Color) -> some View {
        Label { Text(verbatim: chip.title) } icon: { Image(systemName: chip.symbol) }
            .font(.caption).foregroundStyle(tint)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(tint.opacity(0.08), in: Capsule())
    }
    private var requirementPeopleMessage: RemotePeopleMessage? {
        if let message = card.presentation?.requirementPeopleMessage { return message }
        guard let people = card.presentation?.threadResolutionPeople else { return nil }
        return .init(.AuthorFeedback.authorFeedbackThreadResolutionWait, people: people.map(PersonIdentity.init))
    }
    private var title: some View {
        Text(verbatim: card.title)
            .font(expanded ? .title3.weight(.semibold) : .headline)
            .foregroundStyle(showsDraftStyle ? Color.secondary : Color.primary)
            .lineLimit(expanded || dynamicTypeSize >= .xxLarge ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
    }
}
/// The automation order with the current step emphasised, matching the Mac card.
private struct RemoteStepChain: View {
    let steps: [String]
    let current: Int
    var body: some View {
        steps.enumerated().reduce(Text(verbatim: "")) { text, entry in
            let (index, step) = entry
            let separator = index > 0 ? Text(verbatim: " › ").foregroundStyle(.tertiary) : Text(verbatim: "")
            let word = Text(verbatim: step)
                .fontWeight(index == current ? .semibold : .regular)
                .foregroundStyle(index == current ? AnyShapeStyle(.primary)
                    : index < current ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
            return text + separator + word
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct RemoteCardParticipants: View {
    let presentation: RemoteCardText?
    var showsUnknownAuthor = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        StatusFlowLayout(spacing: 6, centerRows: true) {
            if let presentation, presentation.author != nil {
                PersonLabel(person: .init(name: presentation.author, username: presentation.authorUsername,
                                          avatarURL: presentation.authorAvatarURL),
                            nameLineLimit: dynamicTypeSize >= .xxLarge ? nil : 2, minimumTapSize: 44)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if showsUnknownAuthor {
                PersonAvatar(url: nil, size: 16)
                    .accessibilityLabel(Text(.RemoteDetail.remoteDetailUnknownAuthor))
            }
            if let assignees = presentation?.assignees {
                BoardAssigneesBadge(assignees: assignees.map(PersonIdentity.init))
            }
        }
    }
}

/// Give the repository a full line when large type would squeeze out the number or Draft badge.
struct RemoteCardReference<Repository: View, Metadata: View>: View {
    @ViewBuilder let repository: () -> Repository
    @ViewBuilder let metadata: () -> Metadata

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                repository()
                metadata()
            }
            VStack(alignment: .leading, spacing: 4) {
                repository()
                metadata()
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }
}

private struct RemoteRepositoryLabel: View {
    let name: String
    let path: String
    let service: CodeHost?
    @State private var showingPath = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button { showingPath = true } label: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if let service { CodeHostGlyph(service: service) }
                Text(verbatim: name)
                    .fontWeight(.medium).lineLimit(dynamicTypeSize >= .xxLarge ? nil : 2).truncationMode(.middle)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.tint)
            }
            .cardMetadataHitArea()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(CodeHostGlyph.repositoryAccessibilityLabel(name, service: service))
        .accessibilityHint(Text(.Remote.remoteShowRepositoryPath))
        .popover(isPresented: $showingPath) {
            Text(verbatim: path).font(.callout.monospaced()).textSelection(.enabled)
                .frame(width: 260, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
                .presentationCompactAdaptation(.popover)
        }
    }
}

private struct RemoteMRDependencyRow: View {
    let dependencies: RemoteMRDependencies
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !description.characters.isEmpty {
                Text(description).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice = dependencies.notice {
                Text(verbatim: notice).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private var description: AttributedString {
        var text = AttributedString()
        if let position = dependencies.stackPosition {
            text = AttributedString(String(localized: .MRDependencies.mrDependenciesStackPosition(position)))
        }
        if !dependencies.predecessors.isEmpty {
            if dependencies.stackPosition != nil { text += AttributedString(" · ") }
            text += AttributedString(String(localized: .MRDependencies.mrDependenciesAfter) + " ")
            for (index, predecessor) in dependencies.predecessors.enumerated() {
                if index > 0 { text += AttributedString(", ") }
                var reference = predecessor.reference
                if !predecessor.isCurrent { reference += " (\(String(localized: .MRDependencies.mrDependenciesLastKnown)))" }
                var link = AttributedString(reference)
                link.link = predecessor.url
                text += link
            }
        }
        return text
    }
}

private struct RemoteCardInteraction: ViewModifier {
    let onActivate: (() -> Void)?
    let title: LocalizedStringResource
    @ViewBuilder func body(content: Content) -> some View {
        if let onActivate {
            content.contentShape(Rectangle())
                .onTapGesture(perform: onActivate)
                .accessibilityAction(named: Text(title), onActivate)
        } else { content }
    }
}
