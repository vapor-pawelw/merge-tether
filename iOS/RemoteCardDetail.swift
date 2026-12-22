import SwiftUI
import MergeTetherRemote

enum RemoteDetailAnchor: Hashable {
    case destination(RemoteCardCTA.Destination)
    case thread(String)
    case approvals
}

struct RemoteCardDetail: View {
    @Bindable var model: RemotePhoneModel
    let original: RemoteCard
    var initialSelection: RemoteCardSelection? = nil
    @State private var appliedInitialAction = false
    @State private var openedReview = false
    @State private var initialActionChanged = false
    @State private var scrolledToInitialDestination = false
    @State private var visibleQuotedThread: String?
    @State private var scrolledToReply = false
    @State private var confirmation: RemoteAction?
    @State private var confirmationCard: RemoteCard?
    @State private var approvalID: UUID?
    @State private var confirmationAccount = ""
    @State private var workflowConfirmation: RemoteWorkflowConfirmation?
    @State private var selectedDraftTokens: Set<String>?
    @State private var regenerationPresentation: DraftRegenerationPresentation?
    @State private var agentContextEditor: RemoteAgentContextTarget?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var boardCard: RemoteCard? { model.state.board?.card(id: original.id) }
    private var current: RemoteCard { boardCard ?? original }
    private var actionCard: RemoteCard? {
        if let pending = model.pendingActionCard, pending.id == original.id { return pending }
        return boardCard
    }
    private var runningActionID: String? {
        guard model.pendingActionCard?.id == original.id else { return nil }
        return model.state.pending?.actionID
    }
    private func headerCard(_ details: RemoteMRDetails?) -> RemoteCard {
        var card = current
        if model.state.board?.issueTagsOmitted == true { card.issues = details?.issues }
        if let approvals = details?.approvals {
            card.approvals = approvals.progress ?? card.approvals
            card.presentation?.approvalPeople = approvals.people
            card.presentation?.viewerApprovalID = approvals.viewerApprovalID
        }
        return card
    }
    private struct DetailIdentity: Equatable {
        let session: UUID?, account: String?, context: String?, supportsDetails: Bool
    }
    private var detailIdentity: DetailIdentity {
        .init(session: model.state.board?.hostSession, account: model.state.board?.account,
              context: model.supportsDetailContext ? current.detailContextDigest : (try? RemoteDigest.token(current)),
              supportsDetails: model.supportsDetails)
    }

    private func initialAnchor(in details: RemoteMRDetails?, quotedThreadID: String?) -> RemoteDetailAnchor? {
        guard let selection = initialSelection, !selection.needsDetails || details != nil else { return nil }
        if let quotedThreadID { return .thread(quotedThreadID) }
        // A cached preview may arrive without discussions while the live read is still pending.
        if selection.quotedNoteID != nil, !openedReview || model.detailState.pending != nil || model.isSynchronizingDetails {
            return nil
        }
        let inHeader = details?.followUpRecovery == nil && selection.cta?.actionID == feedbackVerification?.id && feedbackVerification != nil
        return .destination(inHeader ? .overview : selection.destination)
    }

    var body: some View {
        let card = current
        let sections = RemoteCardSections(card: card, actionCard: actionCard, details: model.displayedDetails(for: card))
        let shown = sections.details
        let followUpRecovery = shown?.followUpRecovery
        let quotedThreadID = initialSelection?.quotedThreadID(in: shown?.threads)
        let anchor = initialAnchor(in: shown, quotedThreadID: quotedThreadID)
        NavigationStack {
            // Use one-shot jumps for both entry points. Tracking a position can drift as lazy rows are measured.
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    // Give section anchors stable frames while draft, discussion and activity rows load lazily.
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: 10) {
                            RemoteCardView(card: headerCard(shown), expanded: true, branches: shown?.branches,
                                mergeRequestDescription: shown?.description, actionsModel: model)
                            if followUpRecovery == nil, let verification = feedbackVerification {
                                RemoteDetailActionButtons(actions: [verification], runningActionID: runningActionID,
                                    onAction: showConfirmation)
                                    .modifier(RemoteActionAvailability(state: model.state))
                            }
                            if current.id.hasPrefix("mr:") { detailReadStatus(shown) }
                        }
                        .id(RemoteDetailAnchor.destination(.overview))
                        if current.primaryCTA?.destination == .setup {
                            Text(.Remote.remoteSetupOnMac).foregroundStyle(.secondary).id(RemoteDetailAnchor.destination(.setup))
                        } else if !model.isLoadingBoard(),
                                  !current.actions.contains(where: { $0.kind != .setCommentOrigin && $0.kind != .editReviewers && $0.kind != .editCard }),
                                  current.primaryCTA?.destination == .actions {
                            Text(.Remote.remoteCompleteOnMac).foregroundStyle(.secondary)
                        }
                        if initialActionChanged {
                            Text(.Remote.remoteChanged).font(.callout).foregroundStyle(.orange)
                        }
                        if let summary = current.businessDecisions {
                            RemoteBusinessDecisionButton(model: model, card: current, summary: summary)
                        }
                        if !sections.drafts.isEmpty {
                            draftSection(sections)
                        }
                        // Like the Mac detail, the decision and its controls lead; reference sections follow.
                        actionSection(sections).id(RemoteDetailAnchor.destination(.actions))
                        if let shown { detailContent(shown, quotedThreadID: quotedThreadID) }
                    }
                    .frame(maxWidth: 680)
                    .frame(maxWidth: .infinity)
                    .padding(16)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .onPreferenceChange(VisibleQuotedThread.self) { visibleQuotedThread = $0 }
                .task(id: scrolledToInitialDestination ? visibleQuotedThread : nil) {
                    guard scrolledToInitialDestination, !scrolledToReply, let quotedThreadID,
                          visibleQuotedThread == quotedThreadID, let noteID = initialSelection?.quotedNoteID,
                          shown?.threads?.first(where: { $0.id == quotedThreadID })?.notes.first?.id != String(noteID)
                    else { return }
                    proxy.scrollTo(String(noteID), anchor: .top)
                    scrolledToReply = true
                }
                .task(id: anchor) {
                    guard let selection = initialSelection else { return }
                    if !appliedInitialAction {
                        appliedInitialAction = true
                        if selection.cta?.actionID != nil {
                            if model.state.canAct(now: .now), let card = boardCard,
                               let action = selection.action(in: card) {
                                showConfirmation(action)
                            } else { initialActionChanged = true }
                        }
                    }
                    guard !scrolledToInitialDestination, let anchor else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(anchor, anchor: .top)
                    scrolledToInitialDestination = true
                }
                .task(id: detailIdentity) {
                    guard current.id.hasPrefix("mr:") else { return }
                    let seen = openedReview ? nil : initialSelection?.reviewSeenAction
                    let needsComment = !openedReview && initialSelection?.quotedNoteID != nil && quotedThreadID == nil
                    openedReview = true
                    await model.requestDetails(card: current, fromGitLab: needsComment ? true : nil, acknowledgingReview: seen)
                }
                .toolbar { detailToolbar(sections, proxy: proxy) }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    // The reload notice can wait for acknowledgement when both actions need the same space.
                    if let result = model.state.result {
                        RemoteActionResultNotice(model: model, result: result)
                            .accessibilityIdentifier("remote.details.action-result")
                    } else if model.expiredApprovalCardID == original.id {
                        expiredApprovalNotice
                    }
                    if current.id.hasPrefix("mr:"), shown == nil { detailLoadingBanner }
                }
            }
            .navigationTitle(Text(verbatim: current.mergeRequestIID.map {
                current.repositoryName + " · \(current.service.numberPrefix)\($0)"
            } ?? current.title))
            .navigationBarTitleDisplayMode(.inline)
            .alert(Text(confirmationTitle), isPresented: Binding(
                get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
            )) {
                Button(role: confirmation?.kind == .ignoreReviewFinding || confirmation?.kind == .stopJob ? .destructive : nil) {
                    guard let action = confirmation, let card = confirmationCard else { return }
                    let approval = approvalID
                    confirmation = nil; confirmationCard = nil; approvalID = nil
                    Task { await model.perform(card: card, action: action, approvalID: approval) }
                } label: {
                    switch confirmation?.kind {
                    case .ignoreReviewFinding: Text(.CommentReview.commentReviewIgnore)
                    case .reReview, .merge, .enqueueMerge, .claimAssignment: Text(confirmation?.kind.title ?? .Remote.remoteConfirm)
                    case .prepare, .retryJob, .verify:
                        if let label = confirmation?.label {
                            Text(verbatim: label)
                        } else if let cta = confirmationCard?.primaryCTA, cta.actionID == confirmation?.id {
                            Text(verbatim: cta.title)
                        } else {
                            Text(.Remote.remoteConfirm)
                        }
                    default: Text(.Remote.remoteConfirm)
                    }
                }
                Button(.Remote.remoteCancel, role: .cancel) { confirmation = nil; confirmationCard = nil; approvalID = nil; model.cancelApproval() }
            } message: {
                if confirmation?.kind == .approve, let card = confirmationCard {
                    Text(.RemoteSecurity.remoteSecurityApproveHelp)
                        + Text(verbatim: "\n" + card.project + "\n" + card.title + "\n" + (card.url?.absoluteString ?? "") + "\n")
                        + Text(.RemoteSecurity.remoteSecurityCommit) + Text(verbatim: " " + (card.head ?? "") + "\n")
                        + Text(.RemoteSecurity.remoteSecurityAccount) + Text(verbatim: " " + confirmationAccount)
                } else if let text = confirmation?.confirmationText { Text(verbatim: text) }
                else if confirmation?.kind == .reReview { Text(.Remote.remoteReReviewConfirmation) }
                else if confirmation?.kind == .ignoreReviewFinding { Text(.CommentReview.commentReviewIgnoreHelp) }
                else { Text(.Remote.remoteConfirmHelp) }
            }
            .modifier(RemoteApprovalSheets(model: model, detailApprovals: shown?.approvals))
            .sheet(item: $workflowConfirmation) { confirmation in
                RemoteWorkflowConfirmationSheet(confirmation: confirmation) { request, remember in
                    workflowConfirmation = nil
                    acceptWorkflow(request, remember: remember)
                }
            }
            .sheet(item: $regenerationPresentation) { model.draftRegenerationSheet($0) }
            .sheet(item: $agentContextEditor) { target in
                RemoteAgentContextContent(target: target, model: model, card: current)
            }
            .onChange(of: model.state.board?.account) { _, _ in
                regenerationPresentation = nil
                workflowConfirmation = nil
                selectedDraftTokens = []
            }
            .onChange(of: boardCard?.draftPublication, initial: true) { _, publication in
                guard let publication else { return }
                let initial = original.draftPublication?.drafts.filter(\.selectedByDefault).map(\.token) ?? []
                selectedDraftTokens = (selectedDraftTokens ?? Set(initial)).intersection(publication.drafts.map(\.token))
            }
            .onDisappear { model.cancelApproval(); model.cancelDetails() }
            .environment(\.gitLabPersonSourceURL, current.url)
            .environment(\.gitLabViewerUsername, current.viewer(in: model.state.board?.account ?? ""))
        }
    }

    private var confirmationTitle: LocalizedStringResource {
        switch confirmation?.kind {
        case .ignoreReviewFinding: .CommentReview.commentReviewIgnoreTitle
        default: confirmation?.kind.title ?? .Remote.remoteConfirm
        }
    }

    private func detailContent(_ details: RemoteMRDetails, quotedThreadID: String?) -> some View {
        let card = current
        let onRefreshActivity: (() -> Void)?
        if boardCard != nil, model.supportsDetails {
            onRefreshActivity = { refreshActivity() }
        } else { onRefreshActivity = nil }
        return RemoteDeadlineTimeline(nextChange: model.nextDetailChange(after:)) { now in
            let sendCommentChange: (RemoteCommentOriginRequest) -> Void = { request in
                Task { await model.setCommentOrigin(request, card: card) }
            }
            let canChooseOrigin = model.canChooseCommentOrigin(for: card, now: now)
            let onCommentOrigin = model.commentOriginAction(for: card, now: now) == nil ? nil : sendCommentChange
            let reading = activityReadInProgress(at: now)
            RemoteMRDetailContent(details: details, card: card, account: model.state.board?.account ?? "",
                initiallyExpandedThreadID: quotedThreadID,
                personalApproval: card.personalApprovalControl(model: model),
                reviewerEditing: card.reviewerEditing(model: model),
                onRefreshActivity: onRefreshActivity, activityReadInProgress: reading,
                canRefreshActivity: !reading && model.state.pending == nil && model.connectionStatus(now: now) == .connected,
                onCommentOrigin: onCommentOrigin, onChooseCommentOrigin: canChooseOrigin ? sendCommentChange : nil,
                commentEditingNotice: canChooseOrigin ? nil : commentEditingNotice(at: now),
                commentEditingFailure: model.commentOriginFailure(for: card)?.title)
        }
    }

    private func commentEditingNotice(at now: Date) -> LocalizedStringResource? {
        if model.state.result != nil { return nil }
        if model.state.isRecoveringCommand { return .Remote.remoteCheckingPreviousAction }
        if model.state.pending != nil { return .Remote.remoteRunning }
        let connection = model.connectionStatus(now: now)
        if connection != .connected { return connection.help }
        if model.state.board?.refreshing == true { return .Remote.remoteBoardRefreshing }
        if model.state.board?.partial == true { return .Remote.remotePartial }
        if model.state.isRefreshing(now: now) { return .RemoteDetail.remoteDetailLoading }
        return .RemoteDetail.remoteDetailCommentEditingUnavailable
    }

    @ToolbarContentBuilder
    private func detailToolbar(_ sections: RemoteCardSections, proxy: ScrollViewProxy) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { dismiss() } label: { Image(systemName: "xmark") }
                .accessibilityLabel(Text(.Remote.remoteClose))
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if current.id.hasPrefix("mr:") { RemoteDetailRefreshButton(model: model, card: boardCard) }
            sectionMenu(sections) { proxy.scrollTo($0, anchor: .top) }
        }
    }

    private func activityReadInProgress(at now: Date) -> Bool {
        model.isManuallyRefreshingContent || model.isSynchronizingDetails || model.detailState.isLoading(now: now)
    }

    private func refreshActivity() {
        guard !activityReadInProgress(at: .now), let card = boardCard else { return }
        Task { await model.refreshDetailsFromGitLab(card: card) }
    }

    private var detailLoadingBanner: some View {
        RemoteDeadlineTimeline(nextChange: model.nextDetailChange(after:)) { now in
            if boardCard != nil, model.supportsDetails, !model.isManuallyRefreshingContent,
               model.connectionStatus(now: now) == .connected,
               model.isSynchronizingDetails || model.detailState.isLoading(now: now) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(.RemoteDetail.remoteDetailLoading)
                }
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16).padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(.bar)
                .overlay(alignment: .bottom) { Divider() }
                .accessibilityIdentifier("remote.details.loading")
            }
        }
    }

    private var expiredApprovalNotice: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(.RemoteSecurity.remoteSecurityConfirmationExpired, systemImage: "clock.badge.exclamationmark")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("remote.approval.expired")
            Button {
                Task { await model.reloadAfterApprovalExpiry(cardID: original.id) }
            } label: {
                Text(.RemoteSecurity.remoteSecurityReloadCurrentCommit)
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityIdentifier("remote.approval.reload")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }

    private func sectionMenu(_ sections: RemoteCardSections, scrollTo: @escaping (RemoteDetailAnchor) -> Void) -> some View {
        Menu {
            Button(.RemoteDetail.remoteDetailOverview) { scrollTo(.destination(.overview)) }
            if !sections.drafts.isEmpty {
                Button(.RemoteDetail.remoteDetailPendingDrafts) { scrollTo(.destination(.drafts)) }
            }
            if sections.hasActions {
                Button(.RemoteDetail.remoteDetailActions) { scrollTo(.destination(.actions)) }
            }
            if sections.details != nil {
                Button(.RemoteDetail.remoteDetailFeedback) { scrollTo(.destination(.feedback)) }
                Button(.RemoteDetail.remoteDetailDiscussions) { scrollTo(.destination(.discussions)) }
                Button(.RemoteDetail.remoteDetailApprovals) { scrollTo(.approvals) }
                Button(.RemoteDetail.remoteDetailActivity) { scrollTo(.destination(.assistantRuns)) }
            }
            if let boardCard, boardCard.hasAgentContext != nil {
                Divider()
                MRAgentContextMenuButton { agentContextEditor = model.agentContextTarget(for: boardCard) }
                    .disabled(!model.state.canAct() || !model.supportsAgentContext || boardCard.agentContextAction == nil)
            }
            if let url = current.url, ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                Divider()
                Link(destination: url) { Label(.Remote.remoteOpen, systemImage: "arrow.up.right.square") }
            }
        } label: { Image(systemName: "list.bullet") }
        .accessibilityLabel(Text(.RemoteDetail.remoteDetailSections))
        .accessibilityIdentifier("remote.details.sections")
    }

    private func showConfirmation(_ action: RemoteAction) {
        let card = current
        if action.kind == .confirmAIReply || action.kind == .markReplyHuman {
            Task { await model.perform(card: card, action: action) }
            return
        }
        if action.requiresExplicitConfirmation == true || action.suppressibleConfirmationID != nil {
            guard let board = model.state.board else { return }
            let argument = action.id == RemoteActionKind.publish.rawValue && action.requiresExplicitConfirmation == true
                ? RemoteDraftPublication.confirmationArgument : nil
            let request = RemoteWorkflowConfirmation(card: card, action: action, hostSession: board.hostSession,
                account: board.account, argument: argument)
            if request.preferenceID.map({ MRActionConfirmationPreferences().requiresConfirmation(for: $0) }) != false {
                workflowConfirmation = request
            } else {
                acceptWorkflow(request, remember: false)
            }
            return
        }
        model.cancelApproval()
        approvalID = action.kind == .approve ? model.prepareApproval(card: card, action: action) : nil
        guard action.kind != .approve || approvalID != nil else { return }
        confirmationAccount = model.state.board?.account ?? ""
        confirmationCard = card; confirmation = action
    }

    private func acceptWorkflow(_ confirmation: RemoteWorkflowConfirmation, remember: Bool) {
        guard model.state.canAct(now: .now), let board = model.state.board,
              board.hostSession == confirmation.hostSession, board.account == confirmation.account,
              let live = boardCard, live.offers(confirmation.action, shownOn: confirmation.card, argument: confirmation.argument) else {
            initialActionChanged = true
            return
        }
        if let preferenceID = confirmation.preferenceID {
            MRActionConfirmationPreferences().accept(preferenceID, remember: remember)
        }
        Task { await model.perform(card: confirmation.card, action: confirmation.action, argument: confirmation.argument) }
    }

    @ViewBuilder
    private func draftSection(_ sections: RemoteCardSections) -> some View {
        let drafts = sections.drafts
        let details = sections.details
        let actionCard = self.actionCard
        let card = boardCard
        let regeneration = model.draftRegenerationTargets(for: original.id)
        RemoteDeadlineTimeline(nextChange: model.state.nextTimeChange(after:)) { now in
            let canAct = card != nil && model.state.canAct(now: now)
            VStack(alignment: .leading, spacing: 10) {
                draftHeader(count: drafts.count, regeneration: regeneration)
                if let card, let publication = card.draftPublication,
                   let action = card.actions.first(where: { $0.id == RemoteDraftPublication.actionID }) {
                    draftPublicationControls(card: card, publication: publication, action: action, canAct: canAct)
                }
            }
        }
        .id(RemoteDetailAnchor.destination(.drafts))

        LazyVStack(alignment: .leading, spacing: 16) {
            ForEach(drafts) { draft in
                RemoteDeadlineTimeline(nextChange: model.state.nextTimeChange(after:)) { now in
                    let entry = actionCard?.draftPublication?.drafts.first { $0.id == draft.id }
                    RemoteDraftCard(draft: draft,
                        ignoreFindingAction: actionCard?.actions.first { $0.kind == .ignoreReviewFinding && $0.id == "ignoreReviewFinding:\(draft.id)" },
                        publishAction: actionCard?.draftPublication == nil
                            ? actionCard?.actions.first { $0.kind == .publishDraft && $0.id == "publishDraft:\(draft.id)" } : nil,
                        selection: entry.map { entry in
                            Binding(get: { selectedDraftTokens?.contains(entry.token) == true }, set: { enabled in
                                var tokens = selectedDraftTokens ?? []
                                if enabled { tokens.insert(entry.token) }
                                else { tokens.remove(entry.token) }
                                selectedDraftTokens = tokens
                            })
                        },
                        extraContext: details?.draftContexts?[String(draft.id)],
                        proposedSolution: details?.proposedSolutionDraftIDs?.contains(draft.id) == true,
                        replyThread: details?.threads?.first { $0.draftIDs?.contains(draft.id) == true },
                        canAct: card != nil && model.state.canAct(now: now), canSelect: model.canEditDraftSelection,
                        runningActionID: runningActionID,
                        onAction: showConfirmation, onRegenerate: regenerateDraftAction(regeneration?.draft(draft.id)))
                }
            }
        }
    }

    private func draftHeader(count: Int, regeneration: RemoteDraftRegenerationTargets?) -> some View {
        let heading = HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(.RemoteDetail.remoteDetailPendingDrafts).font(.headline)
                .lineLimit(2).minimumScaleFactor(0.85)
            Text(count, format: .number)
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        let help = Label(.RemoteDetail.remoteDetailPendingDraftsHelp, systemImage: "lock")
            .font(.caption).foregroundStyle(.secondary)
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            VStack(alignment: .leading, spacing: 4) {
                heading
                help
            }
            .fixedSize(horizontal: false, vertical: true)
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            draftRegenerationButton(regeneration)
        }
    }

    private func draftPublicationControls(card: RemoteCard, publication: RemoteDraftPublication,
                                          action: RemoteAction, canAct: Bool) -> some View {
        let tokens = selectedDraftTokens ?? []
        let argument = publication.argument(selecting: tokens)
        let selection = Button {
            let visible = Set(card.drafts.map(\.id))
            selectedDraftTokens = tokens.isEmpty
                ? Set(publication.drafts.filter { visible.contains($0.id) }.map(\.token)) : []
        } label: {
            Text(tokens.isEmpty ? .RemoteDetail.remoteDetailSelectAllDrafts : .RemoteDetail.remoteDetailClearDraftSelection)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(tokens.isEmpty ? .RemoteDetail.remoteDetailSelectAllDrafts : .DraftPublication.draftPublicationClearSelection))
        .disabled(!model.canEditDraftSelection)
        .accessibilityIdentifier("remote.toggle-draft-selection")
        let publish = publishSelection(card, action: action, argument: argument, count: tokens.count)
            .disabled(!canAct)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                selection
                Spacer(minLength: 0)
                publish
            }
            VStack(alignment: .leading, spacing: 4) {
                selection
                publish
            }
        }
        .font(.subheadline.weight(.medium))
    }

    private func publishSelection(_ card: RemoteCard, action: RemoteAction, argument: String?, count: Int) -> some View {
        Button {
            guard let board = model.state.board, let argument,
                  let ids = card.draftPublication?.selectedIDs(argument: argument) else { return }
            let warnings = card.drafts.filter { ids.contains($0.id) }.flatMap { $0.publicationWarnings ?? [] }
            workflowConfirmation = .init(card: card, action: action, hostSession: board.hostSession, account: board.account,
                argument: argument, selectionCount: count, warnings: warnings)
        } label: {
            RemoteActionProgressLabel(running: runningActionID == action.id) {
                let title = Text(count == 0 ? .RemoteCardActions.remoteCardActionsPublication
                                            : .DraftPublication.draftPublicationPublishSelected(count))
                Group {
                    if dynamicTypeSize.isAccessibilitySize { title }
                    else { Label { title } icon: { Image(systemName: "paperplane") } }
                }
                .frame(minHeight: 44)
            }
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: 12))
        .disabled(argument == nil)
        .accessibilityIdentifier("remote.publish-selection")
    }

    @ViewBuilder
    private func draftRegenerationButton(_ targets: RemoteDraftRegenerationTargets?) -> some View {
        if let phase = model.draftRegenerationBatch?.phase {
            Button { regenerationPresentation = .init(scope: nil) } label: {
                Label { Text(phase.regenerationTitle) } icon: { CodingProviderIcon() }
                    .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
        } else if let targets {
            Button { regenerationPresentation = .init(scope: targets.mergeRequest) } label: {
                ViewThatFits(in: .horizontal) {
                    Label(.RemoteDetail.remoteDetailRegenerateDrafts, systemImage: "arrow.triangle.2.circlepath")
                    if dynamicTypeSize.isAccessibilitySize {
                        Text(.RemoteDetail.remoteDetailRegenerateDrafts)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                }
                .font(.subheadline.weight(.medium))
                .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(.DraftRegeneration.draftRegenerationMrAction))
            .disabled(!model.draftRegenerationIsAvailable)
            .accessibilityIdentifier("draft-regeneration.merge-request")
        }
    }

    private func regenerateDraftAction(_ scope: DraftRegenerationScope?) -> (() -> Void)? {
        guard let scope else { return nil }
        return {
            guard model.draftRegenerationIsAvailable else { return }
            regenerationPresentation = .init(scope: scope)
        }
    }

    @ViewBuilder
    private func actionSection(_ sections: RemoteCardSections) -> some View {
        if sections.hasActions {
            let recovery = sections.details?.followUpRecovery
            VStack(alignment: .leading, spacing: 12) {
                if let url = sections.manualReplyURL {
                    Link(destination: url) { Label(.CommentReview.commentReviewOpenFeedback, systemImage: "arrow.up.right.square") }
                        .frame(minHeight: 44)
                }
                if let recovery {
                    RemoteFollowUpRecoverySection(recovery: recovery, actions: sections.recoveryActions,
                        runningActionID: runningActionID, state: model.state, onAction: showConfirmation)
                }
                if !sections.actions.isEmpty {
                    if recovery != nil { Divider() }
                    Text(.RemoteDetail.remoteDetailActions).font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    RemoteDetailActionButtons(actions: sections.actions, runningActionID: runningActionID,
                        onAction: { action in
                            if action.id == RemoteAction.reviewSeenID
                                || action.id == RemoteAction.finishedSeenID
                                || (current.id.hasPrefix("completion:") && action.kind == .markDone) {
                                Task { await model.perform(card: current, action: action) }
                            } else { showConfirmation(action) }
                        })
                        .modifier(RemoteActionAvailability(state: model.state))
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private var feedbackVerification: RemoteAction? {
        actionCard?.actions.first(where: \.isAuthorFeedbackVerification)
    }

    private func detailReadStatus(_ loadedDetails: RemoteMRDetails?) -> some View {
        RemoteDeadlineTimeline(nextChange: model.nextDetailChange(after:)) { now in
            VStack(alignment: .leading, spacing: 10) {
                if boardCard == nil {
                    Text(.RemoteDetail.remoteDetailNoLongerCurrent).foregroundStyle(.orange)
                } else if model.connectionStatus(now: now) != .connected {
                    Label(.RemoteDetail.remoteDetailCached, systemImage: "wifi.slash").foregroundStyle(.secondary)
                } else if !model.supportsDetails {
                    Text(.RemoteDetail.remoteDetailUpdateMac).foregroundStyle(.secondary)
                } else if model.state.board?.refreshing == true {
                    Text(.Remote.remoteBoardRefreshing).foregroundStyle(.secondary)
                } else if model.state.board?.partial == true {
                    Text(.Remote.remotePartial).foregroundStyle(.orange)
                } else if loadedDetails == nil {
                    if !model.isSynchronizingDetails, model.detailState.failure != nil || model.detailState.hasTimedOut(now: now) {
                        Text(.RemoteDetail.remoteDetailReadFailed)
                            .foregroundStyle(.orange)
                    }
                }
                if let details = loadedDetails {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            if details.truncated {
                                Text(.RemoteDetail.remoteDetailLimitedPreview).fontWeight(.medium)
                            }
                            HStack(spacing: 4) {
                                Text(.RemoteDetail.remoteDetailChecked)
                                Text(details.checkedAt, style: .relative)
                            }
                            .accessibilityElement(children: .combine)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        if details.truncated, let url = current.url, ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                            Spacer(minLength: 0)
                            Link(destination: url) { Label(.Remote.remoteOpen, systemImage: "arrow.up.right.square") }
                                .font(.footnote.weight(.medium))
                                .frame(minHeight: 44)
                                .accessibilityHint(Text(.RemoteDetail.remoteDetailTruncated))
                        }
                    }
                }
            }.font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct RemoteDetailRefreshButton: View {
    let model: RemotePhoneModel
    let card: RemoteCard?

    var body: some View {
        RemoteDeadlineTimeline(nextChange: model.nextConnectionChange(after:)) { now in
            let status = model.connectionStatus(now: now)
            let canReconnect = status == .offline || status == .failed
            let canRefresh = status == .connected && card != nil && model.supportsDetails
            let loading = model.isManuallyRefreshingContent || status == .connecting
            Button {
                Task { await model.refreshDetailsFromGitLab(card: card) }
            } label: {
                Image(systemName: "arrow.clockwise").opacity(loading ? 0 : 1)
                    .overlay { if loading { ProgressView() } }
            }
            .accessibilityLabel(Text(canReconnect ? .Remote.remoteReconnect : .RemoteDetail.remoteDetailRefresh))
            .accessibilityIdentifier("remote.details.refresh")
            .disabled(loading || model.state.pending != nil || !(canRefresh || canReconnect))
        }
    }
}

/// Re-evaluates `content` only when a time-derived value can change, instead of on a clock.
/// `nextChange` is read while evaluating the body, so observed deadline changes reschedule the wake-up.
struct RemoteDeadlineTimeline<Content: View>: View {
    let nextChange: (Date) -> Date?
    @ViewBuilder let content: (Date) -> Content
    @State private var tick = 0

    var body: some View {
        let _ = tick
        let now = Date()
        let next = nextChange(now)
        content(now).task(id: next) {
            guard let next else { return }
            while !Task.isCancelled, Date() < next {
                do { try await Task.sleep(for: .seconds(max(next.timeIntervalSinceNow, 0.01))) } catch { return }
            }
            guard !Task.isCancelled else { return }
            tick &+= 1
        }
    }
}

struct RemoteActionAvailability: ViewModifier {
    let state: RemotePhoneState
    func body(content: Content) -> some View {
        RemoteDeadlineTimeline(nextChange: state.nextTimeChange(after:)) { now in
            content.disabled(!state.canAct(now: now))
        }
    }
}

private struct RemoteFollowUpRecoverySection: View {
    let recovery: RemoteFollowUpRecovery
    let actions: [RemoteAction]
    let runningActionID: String?
    let state: RemotePhoneState
    let onAction: (RemoteAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(.CommandCenter.commandCenterFollowUpStage).font(.caption).foregroundStyle(.secondary)
            Label {
                Text(recovery.stage == .needsVerification ? .CommandCenter.commandCenterFollowUpNeedsVerification
                    : .MRHumanAction.mrHumanActionFollowUpFailed)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            } icon: {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            }
            if let reason = recovery.reason {
                Text(verbatim: reason).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(actions) { action in
                    if action == actions.first {
                        button(action).buttonStyle(.borderedProminent)
                    } else {
                        button(action).buttonStyle(.bordered)
                    }
                }
            }
            .modifier(RemoteActionAvailability(state: state))
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    Text(.CommandCenter.commandCenterFollowUpComments)
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if recovery.comments.isEmpty {
                        Text(.FeedbackSuggestions.feedbackSuggestionsSourceUnavailable)
                    }
                    ForEach(recovery.comments) { comment in
                        VStack(alignment: .leading, spacing: 4) {
                            if let url = comment.url, ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                                Link(destination: url) {
                                    Text(verbatim: [comment.author, "#\(comment.id)"].compactMap { $0 }.joined(separator: " · "))
                                        .frame(minHeight: 44, alignment: .leading)
                                }.font(.caption.weight(.medium))
                            }
                            if let body = comment.body {
                                Text(verbatim: body).textSelection(.enabled)
                            } else {
                                Text(.FeedbackSuggestions.feedbackSuggestionsSourceUnavailable).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let diagnostics = recovery.diagnostics, !diagnostics.isEmpty {
                        Divider()
                        Text(.AgentExplanation.agentExplanationDiagnostics)
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(verbatim: diagnostics).textSelection(.enabled)
                    }
                }
                .padding(.top, 8)
            } label: {
                let title: LocalizedStringResource = recovery.commentCount.map {
                    .CommandCenter.commandCenterFollowUpDetailsWithCount($0)
                } ?? .CommandCenter.commandCenterFollowUpDetails
                Text(title)
            }
            .font(.callout)
        }
        .accessibilityIdentifier("remote.details.follow-up-recovery")
    }

    private func button(_ action: RemoteAction) -> some View {
        Button { onAction(action) } label: {
            RemoteActionProgressLabel(running: runningActionID == action.id) {
                RemoteActionLabel(action: action, title: Text(action.label ?? String(localized: action.kind.title)), iconSize: 17)
            }
            .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        .accessibilityIdentifier("remote.action.\(action.id)")
    }
}

private struct RemoteDetailActionButtons: View {
    let actions: [RemoteAction]
    let runningActionID: String?
    let onAction: (RemoteAction) -> Void
    @Environment(\.isEnabled) private var isEnabled
    private static let secondaryKinds: Set<RemoteActionKind> = [.ignoreSuggestion, .restoreSuggestion]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(actions.filter { !Self.secondaryKinds.contains($0.kind) }) { action in
                Button(role: action.kind == .stopJob ? .destructive : nil) { onAction(action) } label: {
                    RemoteActionProgressLabel(running: runningActionID == action.id) {
                        RemoteActionLabel(action: action, title: title(action), iconSize: 17)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .accessibilityIdentifier("remote.action.\(action.id)")
            }
            ForEach(actions.filter { Self.secondaryKinds.contains($0.kind) }) { action in
                VStack(alignment: .leading, spacing: 8) {
                    if let label = action.label {
                        Text(verbatim: label).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button { onAction(action) } label: {
                        RemoteActionProgressLabel(running: runningActionID == action.id) {
                            Text(action.kind.title)
                        }
                        .font(.callout.weight(.medium)).frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(isEnabled ? (action.kind == .ignoreSuggestion ? Color.orange : Color.accentColor) : Color.secondary)
                }
                .padding(.vertical, 4)
            }
        }
    }
    private func title(_ action: RemoteAction) -> Text {
        if let label = action.label { Text(verbatim: label) }
        else if action.id == RemoteAction.reviewSeenID { Text(.Board.boardReviewAssignmentSeen) }
        else if action.id == "seen", action.kind == .markDone { Text(.Remote.remoteSeen) }
        else { Text(action.kind.title) }
    }
}

struct RemoteActionProgressLabel<Title: View>: View {
    let running: Bool
    @ViewBuilder var title: () -> Title

    var body: some View {
        ZStack {
            title().opacity(running ? 0 : 1).accessibilityHidden(running)
            if running {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(.Remote.remoteRunning)
                }
                .foregroundStyle(Color.primary)
                .tint(Color.primary)
            }
        }
    }
}
